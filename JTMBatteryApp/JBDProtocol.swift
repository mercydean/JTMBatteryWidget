import Foundation

/// 嘉佰达 (JBD / 小象电动 Xiaoxiang) BMS 蓝牙二进制协议解析器
enum JBDProtocol {
    // 标准嘉佰达 BLE GATT UUID
    static let primaryServiceUUID = "FF00"
    static let notifyCharacteristicUUID = "FF01"
    static let writeCharacteristicUUID = "FF02"

    // 常见 OEM 变体备选 Service UUID
    static let fallbackServiceUUIDs = ["FF00", "FFE0", "FFF0"]

    enum Command: UInt8 {
        case basicInfo = 0x03
        case cellVoltages = 0x04
        case hardwareVersion = 0x05
    }

    /// 构造标准读取请求帧：DD A5 <cmd> 00 <cs_hi> <cs_lo> 77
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

    /// 0x03 基本信息解析结果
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

    /// 解析 0x03 基本信息帧负载
    static func parseBasicInfo(payload: Data) -> BasicInfo? {
        // 标准负载至少 23 字节（不含温度探头）
        guard payload.count >= 23 else { return nil }

        let rawVoltage = readUInt16(payload, at: 0)
        let rawCurrent = Int16(bitPattern: readUInt16(payload, at: 2))
        let rawRemCap = readUInt16(payload, at: 4)
        let rawNomCap = readUInt16(payload, at: 6)
        let cycles = Int(readUInt16(payload, at: 8))
        // bytes 10..11: production date
        // bytes 12..15: balance status low/high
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

    /// 解析 0x04 单体电芯电压帧负载（单位：mV -> V）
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

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let hi = UInt16(data[data.startIndex + offset])
        let lo = UInt16(data[data.startIndex + offset + 1])
        return (hi << 8) | lo
    }
}

/// 蓝牙分包重组器（BLE 默认 MTU 为 20 字节，JBD 响应通常分 2~3 包到达）
final class JBDFrameAssembler {
    private var buffer = Data()

    func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    func append(_ chunk: Data) -> [JBDProtocol.Frame] {
        buffer.append(chunk)
        var frames: [JBDProtocol.Frame] = []

        while !buffer.isEmpty {
            // 寻找起始字节 0xDD
            guard let startIndex = buffer.firstIndex(of: 0xDD) else {
                buffer.removeAll(keepingCapacity: true)
                break
            }

            if startIndex > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<startIndex)
            }

            // 至少需要 4 字节头部：DD <cmd> <status> <len>
            guard buffer.count >= 4 else { break }

            let cmd = buffer[buffer.startIndex + 1]
            let status = buffer[buffer.startIndex + 2]
            let payloadLength = Int(buffer[buffer.startIndex + 3])

            // 保护上限，防止误识别随机字节为帧头
            if payloadLength > 140 {
                buffer.removeFirst()
                continue
            }

            let totalLength = 4 + payloadLength + 3 // header(4) + payload + checksum(2) + end(1)
            guard buffer.count >= totalLength else {
                // 等待后续分包
                break
            }

            let frameEndIndex = buffer.startIndex + totalLength
            let candidate = Data(buffer[buffer.startIndex..<frameEndIndex])

            let endByte = candidate[candidate.count - 1]
            let expectedCS = (UInt16(candidate[candidate.count - 3]) << 8) | UInt16(candidate[candidate.count - 2])
            let checksumSlice = candidate[2..<(4 + payloadLength)]
            let actualCS = JBDProtocol.computeChecksum(bytes: checksumSlice)

            if endByte == 0x77 && expectedCS == actualCS {
                let payload = Data(candidate[4..<(4 + payloadLength)])
                frames.append(
                    JBDProtocol.Frame(
                        command: cmd,
                        status: status,
                        payload: payload,
                        rawData: candidate
                    )
                )
                buffer.removeSubrange(buffer.startIndex..<frameEndIndex)
            } else {
                // 校验失败，丢弃当前 0xDD 重新同步
                buffer.removeFirst()
            }
        }

        // 防止缓冲区无限增长
        if buffer.count > 512 {
            buffer.removeAll(keepingCapacity: true)
        }

        return frames
    }
}
