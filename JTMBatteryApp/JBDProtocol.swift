import Foundation

/// 多品牌锂电池保护板协议解析引擎（原生支持嘉佰达 JBD、达锂 Daly、极空 JK-BMS 及 Nordic UART 透传）
enum JBDProtocol {
    // 标准嘉佰达 BLE GATT UUID
    static let primaryServiceUUID = "FF00"
    static let notifyCharacteristicUUID = "FF01"
    static let writeCharacteristicUUID = "FF02"

    // Nordic UART Service (NUS) — 广泛用于新款 YD / 达锂 / 极空 / 定制锂电蓝牙模块
    static let nordicUARTServiceUUID = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    static let nordicUARTWriteUUID = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
    static let nordicUARTNotifyUUID = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

    // 全部主流 BMS 蓝牙透传服务 UUID（按优先级排序）
    static let fallbackServiceUUIDs = [
        "FF00",
        "6E400001-B5A3-F393-E0A9-E50E24DCCA9E",
        "FFE0",
        "FFF0"
    ]

    enum Command: UInt8 {
        case basicInfo = 0x03
        case cellVoltages = 0x04
        case hardwareVersion = 0x05
    }

    /// 构造嘉佰达标准读取请求帧：DD A5 <cmd> 00 <cs_hi> <cs_lo> 77
    static func buildReadCommand(_ command: Command) -> Data {
        let cmdByte = command.rawValue
        let lengthByte: UInt8 = 0x00
        let checksum = computeChecksum(bytes: [cmdByte, lengthByte])
        let hi = UInt8((checksum >> 8) & 0xFF)
        let lo = UInt8(checksum & 0xFF)
        return Data([0xDD, 0xA5, cmdByte, lengthByte, hi, lo, 0x77])
    }

    /// 嘉佰达 16 位补码校验和：(~sum + 1) & 0xFFFF
    static func computeChecksum<S: Sequence>(bytes: S) -> UInt16 where S.Element == UInt8 {
        var sum: UInt32 = 0
        for byte in bytes {
            sum += UInt32(byte)
        }
        return UInt16((0x10000 - (sum & 0xFFFF)) & 0xFFFF)
    }

    /// 统一解析后的电池基础遥测结构（供 JBD / Daly / JK 共用）
    struct BasicInfo {
        let voltage: Double
        let current: Double
        let remainingAh: Double
        let nominalAh: Double
        let cycleCount: Int
        let protectionMask: UInt16
        let softwareVersion: UInt8
        let soc: Int
        let chargeMosOn: Bool
        let dischargeMosOn: Bool
        let cellCount: Int
        let temperatures: [Double]
    }

    struct Frame {
        let command: UInt8
        let status: UInt8
        let payload: Data
        let rawData: Data
    }

    /// 解析嘉佰达 0x03 基本信息帧负载
    static func parseBasicInfo(payload: Data) -> BasicInfo? {
        guard payload.count >= 23 else { return nil }

        let rawVoltage = readUInt16(payload, at: 0)
        let rawCurrent = Int16(bitPattern: readUInt16(payload, at: 2))
        let rawRemCap = readUInt16(payload, at: 4)
        let rawNomCap = readUInt16(payload, at: 6)
        let cycles = Int(readUInt16(payload, at: 8))
        let protectionMask = readUInt16(payload, at: 16)
        let base = payload.startIndex
        let swVersion = payload[base + 18]
        let rsoc = min(100, max(0, Int(payload[base + 19])))
        let mosStatus = payload[base + 20]
        let cellCount = Int(payload[base + 21])
        let ntcCount = Int(payload[base + 22])

        var temps: [Double] = []
        for idx in 0..<ntcCount {
            let offset = 23 + idx * 2
            guard offset + 1 < payload.count else { break }
            let rawK = readUInt16(payload, at: offset)
            let celsius = (Double(rawK) - 2731.0) / 10.0
            if celsius > -50.0 && celsius < 130.0 {
                temps.append((celsius * 10).rounded() / 10.0)
            }
        }

        return BasicInfo(
            voltage: Double(rawVoltage) / 100.0,
            current: Double(rawCurrent) / 100.0,
            remainingAh: Double(rawRemCap) / 100.0,
            nominalAh: Double(rawNomCap) / 100.0,
            cycleCount: cycles,
            protectionMask: protectionMask,
            softwareVersion: swVersion,
            soc: rsoc,
            chargeMosOn: (mosStatus & 0x01) != 0,
            dischargeMosOn: (mosStatus & 0x02) != 0,
            cellCount: cellCount,
            temperatures: temps
        )
    }

    /// 解析嘉佰达 0x04 单体电芯电压帧负载（单位：mV -> V）
    static func parseCellVoltages(payload: Data) -> [Double] {
        let count = payload.count / 2
        var voltages: [Double] = []
        voltages.reserveCapacity(count)
        for idx in 0..<count {
            let rawMv = readUInt16(payload, at: idx * 2)
            voltages.append(Double(rawMv) / 1000.0)
        }
        return voltages
    }

    static func hexString(from data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let hi = UInt16(data[data.startIndex + offset])
        let lo = UInt16(data[data.startIndex + offset + 1])
        return (hi << 8) | lo
    }

    static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let lo = UInt16(data[data.startIndex + offset])
        let hi = UInt16(data[data.startIndex + offset + 1])
        return (hi << 8) | lo
    }

    static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }
}

/// 嘉佰达蓝牙分包重组器（自动静默过滤半双工单线 UART 的 TX 回显帧 DD A5 ... 77）
final class JBDFrameAssembler {
    private var buffer = Data()

    func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    func append(_ chunk: Data) -> (frames: [JBDProtocol.Frame], droppedEchoes: Int) {
        // 兼容部分嘉佰达/定制 BMS 连接后自动主动推送的 206B 封装帧（55 AA 00 11 + 完整 JBD 0x03/0x04 负载 + 16位校验 + 0x77）
        // 严格校验 16-bit JBD checksum 与 0x77 帧尾，0ms 秒出实时电量，彻底省去首包 3.8s 超时等待！
        if chunk.count >= 43,
           chunk[chunk.startIndex] == 0x55,
           chunk[chunk.startIndex + 1] == 0xAA,
           chunk[chunk.startIndex + 2] == 0x00,
           chunk[chunk.startIndex + 3] == 0x11 {
            let b = chunk.startIndex
            // 1) 尝试提取 36B 基本信息负载 (0x03, len=0x24)
            if chunk[b + 42] == 0x77 {
                let payload = Data(chunk[(b + 4)..<(b + 40)])
                let expectedCS = (UInt16(chunk[b + 40]) << 8) | UInt16(chunk[b + 41])
                var csInput = Data([0x00, 0x24])
                csInput.append(payload)
                if JBDProtocol.computeChecksum(bytes: csInput) == expectedCS {
                    return ([JBDProtocol.Frame(command: 0x03, status: 0x00, payload: payload, rawData: chunk)], 0)
                }
            }
            // 2) 尝试提取 48B 单体电芯负载 (0x04, len=0x30)
            if chunk.count >= 55, chunk[b + 54] == 0x77 {
                let payload = Data(chunk[(b + 4)..<(b + 52)])
                let expectedCS = (UInt16(chunk[b + 52]) << 8) | UInt16(chunk[b + 53])
                var csInput = Data([0x00, 0x30])
                csInput.append(payload)
                if JBDProtocol.computeChecksum(bytes: csInput) == expectedCS {
                    return ([JBDProtocol.Frame(command: 0x04, status: 0x00, payload: payload, rawData: chunk)], 0)
                }
            }
            // 非标准载荷的 55 AA 00 11 帧直接丢弃，避免尾部字节干扰 0xDD 帧头搜索
            return ([], 0)
        }

        buffer.append(chunk)
        var frames: [JBDProtocol.Frame] = []
        var droppedEchoes = 0

        while !buffer.isEmpty {
            guard let startIndex = buffer.firstIndex(of: 0xDD) else {
                buffer.removeAll(keepingCapacity: true)
                break
            }

            if startIndex > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<startIndex)
            }

            guard buffer.count >= 4 else { break }

            let byte1 = buffer[buffer.startIndex + 1]
            let byte2 = buffer[buffer.startIndex + 2]
            let payloadLength = Int(buffer[buffer.startIndex + 3])

            if payloadLength > 140 {
                buffer.removeFirst()
                continue
            }

            let totalLength = 4 + payloadLength + 3
            guard buffer.count >= totalLength else {
                break
            }

            let frameEndIndex = buffer.startIndex + totalLength
            let candidate = Data(buffer[buffer.startIndex..<frameEndIndex])

            let endByte = candidate[candidate.count - 1]
            let expectedCS = (UInt16(candidate[candidate.count - 3]) << 8) | UInt16(candidate[candidate.count - 2])
            let checksumSlice = candidate[2..<(4 + payloadLength)]
            let actualCS = JBDProtocol.computeChecksum(bytes: checksumSlice)

            if endByte == 0x77 && expectedCS == actualCS {
                buffer.removeSubrange(buffer.startIndex..<frameEndIndex)
                // 过滤半双工单线/NUS 串口的主机 TX 请求回显（0xA5 读请求 / 0x5A 写请求），不误报 BMS 错误码！
                if byte1 == 0xA5 || byte1 == 0x5A {
                    droppedEchoes += 1
                    continue
                }
                let payload = Data(candidate[4..<(4 + payloadLength)])
                frames.append(
                    JBDProtocol.Frame(
                        command: byte1,
                        status: byte2,
                        payload: payload,
                        rawData: candidate
                    )
                )
            } else {
                buffer.removeFirst()
            }
        }

        if buffer.count > 512 {
            buffer.removeAll(keepingCapacity: true)
        }

        return (frames, droppedEchoes)
    }
}

// MARK: - 达锂 Daly BMS 协议解析器 (0xA5 40/80/01 ...)

enum DalyProtocol {
    enum Command: UInt8 {
        case socVoltageCurrent = 0x90
        case minMaxTemp = 0x92
        case mosAndCapacity = 0x93
        case statusInfo = 0x94
        case cellVoltages = 0x95
    }

    static func buildReadCommand(_ cmd: Command, hostAddress: UInt8 = 0x40) -> Data {
        var bytes: [UInt8] = [0xA5, hostAddress, cmd.rawValue, 0x08, 0, 0, 0, 0, 0, 0, 0, 0]
        let sum = bytes.reduce(0) { ($0 + Int($1)) & 0xFF }
        bytes.append(UInt8(sum))
        return Data(bytes)
    }

    struct Frame {
        let command: UInt8
        let payload: Data // 8 bytes
        let rawData: Data
    }
}

final class DalyFrameAssembler {
    private var buffer = Data()

    func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    func append(_ chunk: Data) -> [DalyProtocol.Frame] {
        buffer.append(chunk)
        var frames: [DalyProtocol.Frame] = []

        while buffer.count >= 13 {
            guard let start = buffer.firstIndex(of: 0xA5) else {
                buffer.removeAll(keepingCapacity: true)
                break
            }
            if start > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<start)
            }
            guard buffer.count >= 13 else { break }

            let addr = buffer[buffer.startIndex + 1]
            let cmd = buffer[buffer.startIndex + 2]
            let len = buffer[buffer.startIndex + 3]

            // 响应地址为 0x01（过滤主机发出的 0x40 / 0x80 回显）
            if len == 0x08 {
                let candidate = Data(buffer[buffer.startIndex..<(buffer.startIndex + 13)])
                let expectedSum = UInt8(candidate.prefix(12).reduce(0) { ($0 + Int($1)) & 0xFF })
                if expectedSum == candidate[12] {
                    buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + 13))
                    if addr == 0x01 {
                        frames.append(DalyProtocol.Frame(command: cmd, payload: Data(candidate[4..<12]), rawData: candidate))
                    }
                    continue
                }
            }
            buffer.removeFirst()
        }

        if buffer.count > 256 {
            buffer.removeAll(keepingCapacity: true)
        }
        return frames
    }
}

// MARK: - 极空 JK-BMS BLE02 协议解析器 (AA 55 90 EB ...)

enum JKProtocol {
    /// 读取电芯与实时遥测帧命令 (0x96)
    static func buildCellInfoCommand() -> Data {
        var bytes: [UInt8] = [
            0xAA, 0x55, 0x90, 0xEB, 0x96, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        ]
        let crc = UInt8(bytes.reduce(0) { ($0 + Int($1)) & 0xFF })
        bytes.append(crc)
        return Data(bytes)
    }

    struct ParsedCellInfo {
        let basicInfo: JBDProtocol.BasicInfo
        let cellVoltages: [Double]
    }
}

final class JKFrameAssembler {
    private var buffer = Data()

    func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    func append(_ chunk: Data) -> [JKProtocol.ParsedCellInfo] {
        buffer.append(chunk)
        var results: [JKProtocol.ParsedCellInfo] = []
        let header = Data([0x55, 0xAA, 0xEB, 0x90])

        while buffer.count >= 300 {
            guard let range = buffer.range(of: header) else {
                if buffer.count > 600 { buffer.removeAll(keepingCapacity: true) }
                break
            }
            if range.lowerBound > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<range.lowerBound)
            }
            guard buffer.count >= 300 else { break }

            let frame = Data(buffer[buffer.startIndex..<(buffer.startIndex + 300)])
            let frameType = frame[4]
            let crc = UInt8(frame.prefix(299).reduce(0) { ($0 + Int($1)) & 0xFF })
            if crc == frame[299] {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + 300))
                if frameType == 0x02, let parsed = parseCellInfoFrame(frame) {
                    results.append(parsed)
                }
            } else {
                buffer.removeFirst()
            }
        }
        return results
    }

    private func parseCellInfoFrame(_ frame: Data) -> JKProtocol.ParsedCellInfo? {
        guard frame.count >= 220 else { return nil }

        // 单体电压从 offset 6 开始，最多 32 串，每串 2 字节小端 mV
        var cells: [Double] = []
        for idx in 0..<32 {
            let mv = JBDProtocol.readUInt16LE(frame, at: 6 + idx * 2)
            if mv > 500 && mv < 5000 {
                cells.append(Double(mv) / 1000.0)
            }
        }

        // JK BLE02 标准布局（兼容主流硬件版本）
        let rawVoltage = JBDProtocol.readUInt32LE(frame, at: 150)
        let rawCurrent = Int32(bitPattern: JBDProtocol.readUInt32LE(frame, at: 158))
        let voltage = Double(rawVoltage) / 1000.0
        let current = Double(rawCurrent) / 1000.0

        let t1 = Double(Int16(bitPattern: JBDProtocol.readUInt16LE(frame, at: 162))) / 10.0
        let t2 = Double(Int16(bitPattern: JBDProtocol.readUInt16LE(frame, at: 164))) / 10.0
        let temps = [t1, t2].filter { $0 > -50 && $0 < 130 }

        let soc = min(100, max(0, Int(frame[173])))
        let remAh = Double(JBDProtocol.readUInt32LE(frame, at: 174)) / 1000.0
        let nomAh = Double(JBDProtocol.readUInt32LE(frame, at: 178)) / 1000.0
        let cycles = Int(JBDProtocol.readUInt32LE(frame, at: 182))
        let chargeMos = frame[198] != 0
        let dischargeMos = frame[199] != 0

        guard voltage > 10.0 && voltage < 200.0 else { return nil }

        let basic = JBDProtocol.BasicInfo(
            voltage: (voltage * 100).rounded() / 100.0,
            current: (current * 100).rounded() / 100.0,
            remainingAh: (remAh * 100).rounded() / 100.0,
            nominalAh: nomAh > 0 ? (nomAh * 100).rounded() / 100.0 : 20.0,
            cycleCount: cycles,
            protectionMask: 0,
            softwareVersion: 0,
            soc: soc,
            chargeMosOn: chargeMos,
            dischargeMosOn: dischargeMos,
            cellCount: cells.count,
            temperatures: temps
        )
        return JKProtocol.ParsedCellInfo(basicInfo: basic, cellVoltages: cells)
    }
}
