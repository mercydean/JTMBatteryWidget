import Foundation
import SwiftUI

/// 电池充放电状态
enum BatteryChargeState: String, Codable, Equatable {
    case charging
    case discharging
    case idle

    var displayText: String {
        switch self {
        case .charging: return "充电中"
        case .discharging: return "骑行放电"
        case .idle: return "待机"
        }
    }

    var symbolName: String {
        switch self {
        case .charging: return "bolt.fill"
        case .discharging: return "bicycle"
        case .idle: return "pause.circle.fill"
        }
    }
}

/// 单块锂电池（或合并后的电池组）实时快照，供主 App 与桌面/锁屏小组件共享
struct BatterySnapshot: Codable, Equatable {
    /// 剩余电量百分比 (0...100)
    var soc: Int
    /// 总电压 (V)，72V 24串铁锂满电约 84~87.6V，标称 76.8V
    var voltage: Double
    /// 电流 (A)，正数为充电，负数为放电
    var current: Double
    /// 剩余容量 (Ah)
    var remainingAh: Double
    /// 标称容量 (Ah)
    var nominalAh: Double
    /// 循环次数
    var cycleCount: Int
    /// NTC 温度探头读数 (°C)
    var temperatures: [Double]
    /// 串数（72V铁锂通常为24串）
    var cellCount: Int
    /// 单体电芯电压 (V)
    var cellVoltages: [Double]
    /// 充电 MOS 开关状态
    var chargeMosOn: Bool
    /// 放电 MOS 开关状态
    var dischargeMosOn: Bool
    /// JBD 保护状态位掩码
    var protectionMask: UInt16
    /// 蓝牙设备名称
    var deviceName: String
    /// 数据更新时间
    var updatedAt: Date
    /// 是否为演示模拟数据
    var isDemoData: Bool
    /// 关联的蓝牙外设 UUID（兼容旧版本 JSON，允许为 nil）
    var peripheralUUID: String? = nil

    /// 实时功率 (W)
    var powerWatts: Double {
        voltage * current
    }

    /// 充放电状态
    var chargeState: BatteryChargeState {
        if current > 0.15 {
            return .charging
        } else if current < -0.15 {
            return .discharging
        } else {
            return .idle
        }
    }

    /// 最高温度 (°C)
    var maxTemperature: Double? {
        temperatures.max()
    }

    /// 单体最高电压 (V)
    var maxCellVoltage: Double? {
        cellVoltages.max()
    }

    /// 单体最低电压 (V)
    var minCellVoltage: Double? {
        cellVoltages.min()
    }

    /// 单体压差 (mV)
    var cellDiffMillivolts: Int? {
        guard let maxV = maxCellVoltage, let minV = minCellVoltage else { return nil }
        return Int(((maxV - minV) * 1000.0).rounded())
    }

    /// 预估剩余续航 (km)
    func estimatedRangeKm(fullRangeKm: Double) -> Int {
        let clampedSOC = max(0, min(100, soc))
        return Int((fullRangeKm * Double(clampedSOC) / 100.0).rounded())
    }

    /// 保护告警中文列表
    var protectionAlerts: [String] {
        let flags: [(UInt16, String)] = [
            (1 << 0, "单体过压"),
            (1 << 1, "单体欠压"),
            (1 << 2, "整组过压"),
            (1 << 3, "整组欠压"),
            (1 << 4, "充电过温"),
            (1 << 5, "充电低温"),
            (1 << 6, "放电过温"),
            (1 << 7, "放电低温"),
            (1 << 8, "充电过流"),
            (1 << 9, "放电过流"),
            (1 << 10, "短路保护"),
            (1 << 11, "前端IC异常"),
            (1 << 12, "软件锁定MOS")
        ]
        return flags.compactMap { (protectionMask & $0.0) != 0 ? $0.1 : nil }
    }

    /// 电量颜色（用于 App 与 Widget 统一视觉）
    var accentColor: Color {
        if chargeState == .charging {
            return Color(red: 0.20, green: 0.78, blue: 0.95)
        }
        switch soc {
        case 50...100:
            return Color(red: 0.22, green: 0.80, blue: 0.45)
        case 20..<50:
            return Color(red: 0.95, green: 0.72, blue: 0.22)
        default:
            return Color(red: 0.95, green: 0.30, blue: 0.28)
        }
    }

    /// JTM 黄金锂电 72V 20Ah (24S 磷酸铁锂) 单块演示样本
    static func demoSample(
        soc: Int = 86,
        charging: Bool = false,
        deviceName: String = "JTM-72V20Ah (演示)",
        peripheralUUID: String? = "demo-pack-1"
    ) -> BatterySnapshot {
        let baseCell = 3.22 + (Double(soc) / 100.0) * 0.14
        let cells: [Double] = (0..<24).map { idx in
            let offset = Double((idx % 5) - 2) * 0.002
            return ((baseCell + offset) * 1000).rounded() / 1000.0
        }
        let totalV = cells.reduce(0, +)
        return BatterySnapshot(
            soc: soc,
            voltage: (totalV * 100).rounded() / 100.0,
            current: charging ? 4.8 : 0.0,
            remainingAh: (20.0 * Double(soc) / 100.0 * 100).rounded() / 100.0,
            nominalAh: 20.0,
            cycleCount: 18,
            temperatures: [26.4, 25.9],
            cellCount: 24,
            cellVoltages: cells,
            chargeMosOn: true,
            dischargeMosOn: true,
            protectionMask: 0,
            deviceName: deviceName,
            updatedAt: Date(),
            isDemoData: true,
            peripheralUUID: peripheralUUID
        )
    }
}

/// 已绑定的蓝牙电池记录（支持双电池/多电池）
struct BoundBatteryDevice: Codable, Identifiable, Equatable {
    /// CBPeripheral.identifier.uuidString
    var id: String
    /// 蓝牙广播名称（例如 YD580608A8）
    var name: String
    /// 用户自定义别名（例如 电池1 / 主电）
    var alias: String? = nil
    /// 已发现的嘉佰达主服务 UUID（如 FF00 / FFE0），下次重连定向发现可提速 3~5 倍
    var preferredServiceUUID: String? = nil
    /// 绑定时间
    var addedAt: Date = Date()

    var displayLabel: String {
        if let alias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alias.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return name
    }

    /// 紧凑短标签（用于小组件分电池展示，例如 "YD5806" 或自定义别名）
    var compactLabel: String {
        let label = displayLabel
        if label.count <= 6 { return label }
        return String(label.prefix(6))
    }
}

/// 单块电池的持久化状态记录（用于多电池合并与分块展示）
struct BatteryPackRecord: Codable, Identifiable, Equatable {
    var id: String
    var displayName: String
    var snapshot: BatterySnapshot
    var isConnected: Bool

    var compactLabel: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 6 { return trimmed }
        return String(trimmed.prefix(6))
    }
}

/// 多电池合并状态（主 App 写入共享存储，小组件直接读取并展示合并电量）
struct MultiBatteryState: Codable, Equatable {
    var packs: [BatteryPackRecord]
    var updatedAt: Date

    var totalCount: Int {
        packs.count
    }

    var onlineCount: Int {
        packs.filter { $0.isConnected }.count
    }

    var isMultiPack: Bool {
        packs.count > 1
    }

    var isDemoData: Bool {
        !packs.isEmpty && packs.allSatisfy { $0.snapshot.isDemoData }
    }

    /// 多电池间电压差 (V)，并联双电池接入前用于判断均衡情况
    var packVoltageSpread: Double? {
        guard packs.count >= 2 else { return nil }
        let voltages = packs.map { $0.snapshot.voltage }.filter { $0 > 0 }
        guard let maxV = voltages.max(), let minV = voltages.min() else { return nil }
        return ((maxV - minV) * 100).rounded() / 100.0
    }

    /// 保护告警汇总（带电池名称前缀）
    var labeledProtectionAlerts: [String] {
        if packs.count <= 1 {
            return packs.first?.snapshot.protectionAlerts ?? []
        }
        return packs.flatMap { pack in
            pack.snapshot.protectionAlerts.map { "[\(pack.displayName)] \($0)" }
        }
    }

    /// 计算合并后的总电量快照：
    /// - 电量 SOC：按各块标称容量 (Ah) 加权平均，避免虚标超过 100%
    /// - 剩余容量 / 标称容量：多块电池求和（如 20Ah + 20Ah = 40Ah）
    /// - 实时电流 / 功率：优先汇总在线或 90 秒内更新的电池电流（防止离线旧电流污染实时值）
    /// - 总电压：并联电池母线电压取平均（优先在线/新鲜数据）
    /// - 温度：汇总所有探头（maxTemperature 即全车最高温）
    var mergedSnapshot: BatterySnapshot? {
        guard !packs.isEmpty else { return nil }
        if packs.count == 1, let only = packs.first {
            var snap = only.snapshot
            snap.deviceName = only.displayName
            return snap
        }

        let now = Date()
        let livePacks = packs.filter { $0.isConnected || now.timeIntervalSince($0.snapshot.updatedAt) <= 90 }
        let activeForInstant = livePacks.isEmpty ? packs : livePacks

        // 容量加权合并 SOC
        let totalWeight = packs.reduce(0.0) { acc, pack in
            acc + (pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0)
        }
        let weightedSOC = packs.reduce(0.0) { acc, pack in
            let w = pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0
            return acc + Double(max(0, min(100, pack.snapshot.soc))) * w
        }
        let mergedSOC = totalWeight > 0 ? Int((weightedSOC / totalWeight).rounded()) : 0

        let totalRemainingAh = packs.reduce(0.0) { $0 + $1.snapshot.remainingAh }
        let totalNominalAh = packs.reduce(0.0) { acc, pack in
            acc + (pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0)
        }

        let validVoltages = activeForInstant.map { $0.snapshot.voltage }.filter { $0 > 0 }
        let avgVoltage = validVoltages.isEmpty
            ? 0.0
            : validVoltages.reduce(0, +) / Double(validVoltages.count)

        let totalCurrent = activeForInstant.reduce(0.0) { $0 + $1.snapshot.current }
        let maxCycle = packs.map { $0.snapshot.cycleCount }.max() ?? 0
        let allTemps = packs.flatMap { $0.snapshot.temperatures }
        let maxCells = packs.map { $0.snapshot.cellCount }.max() ?? 24
        let allChargeMosOn = packs.allSatisfy { $0.snapshot.chargeMosOn }
        let allDischargeMosOn = packs.allSatisfy { $0.snapshot.dischargeMosOn }
        let combinedProtection = packs.reduce(UInt16(0)) { $0 | $1.snapshot.protectionMask }
        let latestUpdate = packs.map { $0.snapshot.updatedAt }.max() ?? updatedAt
        let names = packs.map { $0.displayName }.joined(separator: " + ")

        return BatterySnapshot(
            soc: max(0, min(100, mergedSOC)),
            voltage: (avgVoltage * 100).rounded() / 100.0,
            current: (totalCurrent * 100).rounded() / 100.0,
            remainingAh: (totalRemainingAh * 100).rounded() / 100.0,
            nominalAh: (totalNominalAh * 100).rounded() / 100.0,
            cycleCount: maxCycle,
            temperatures: allTemps,
            cellCount: maxCells,
            cellVoltages: [],
            chargeMosOn: allChargeMosOn,
            dischargeMosOn: allDischargeMosOn,
            protectionMask: combinedProtection,
            deviceName: names,
            updatedAt: latestUpdate,
            isDemoData: isDemoData,
            peripheralUUID: nil
        )
    }

    /// 双电池合并演示样本
    static func demoDualSample(soc1: Int = 88, soc2: Int = 84, charging: Bool = false) -> MultiBatteryState {
        let now = Date()
        let p1 = BatteryPackRecord(
            id: "demo-pack-1",
            displayName: "电池1 (演示)",
            snapshot: BatterySnapshot.demoSample(
                soc: soc1,
                charging: charging,
                deviceName: "YD580608A8 (演示)",
                peripheralUUID: "demo-pack-1"
            ),
            isConnected: true
        )
        let p2 = BatteryPackRecord(
            id: "demo-pack-2",
            displayName: "电池2 (演示)",
            snapshot: BatterySnapshot.demoSample(
                soc: soc2,
                charging: charging,
                deviceName: "YD57291C53 (演示)",
                peripheralUUID: "demo-pack-2"
            ),
            isConnected: true
        )
        return MultiBatteryState(packs: [p1, p2], updatedAt: now)
    }
}

/// 用户配置（存储于共享容器，供主 App 与小组件共享）
struct BatteryUserSettings: Codable, Equatable {
    var displayName: String = "JTM黄金锂电"
    var fullRangeKm: Double = 65.0
    /// 已绑定的蓝牙电池列表（支持双电池/多电池自动重连与合并显示）
    var boundDevices: [BoundBatteryDevice] = []
    /// 兼容旧版本的单设备字段
    var savedPeripheralUUID: String? = nil
    var savedPeripheralName: String? = nil

    enum CodingKeys: String, CodingKey {
        case displayName
        case fullRangeKm
        case boundDevices
        case savedPeripheralUUID
        case savedPeripheralName
    }

    init(
        displayName: String = "JTM黄金锂电",
        fullRangeKm: Double = 65.0,
        boundDevices: [BoundBatteryDevice] = [],
        savedPeripheralUUID: String? = nil,
        savedPeripheralName: String? = nil
    ) {
        self.displayName = displayName
        self.fullRangeKm = fullRangeKm
        self.boundDevices = boundDevices
        self.savedPeripheralUUID = savedPeripheralUUID
        self.savedPeripheralName = savedPeripheralName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? "JTM黄金锂电"
        self.fullRangeKm = try container.decodeIfPresent(Double.self, forKey: .fullRangeKm) ?? 65.0
        self.savedPeripheralUUID = try container.decodeIfPresent(String.self, forKey: .savedPeripheralUUID)
        self.savedPeripheralName = try container.decodeIfPresent(String.self, forKey: .savedPeripheralName)
        var devices = try container.decodeIfPresent([BoundBatteryDevice].self, forKey: .boundDevices) ?? []

        // 自动迁移旧版单设备绑定记录到 boundDevices
        if devices.isEmpty, let legacyID = savedPeripheralUUID, !legacyID.isEmpty {
            devices.append(
                BoundBatteryDevice(
                    id: legacyID,
                    name: savedPeripheralName ?? "JTM电池",
                    alias: nil,
                    addedAt: Date()
                )
            )
        }
        self.boundDevices = devices
    }
}
