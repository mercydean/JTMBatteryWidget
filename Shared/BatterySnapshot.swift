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

/// 锂电池实时快照，供主 App 与桌面/锁屏小组件共享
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

    /// JTM 黄金锂电 72V 20Ah (24S 磷酸铁锂) 演示样本
    static func demoSample(soc: Int = 86, charging: Bool = false) -> BatterySnapshot {
        let baseCell = 3.22 + (Double(soc) / 100.0) * 0.14
        let cells: [Double] = (0..<24).map { idx in
            let offset = Double((idx % 5) - 2) * 0.002
            return ((baseCell + offset) * 1000).rounded() / 1000.0
        }
        let totalV = cells.reduce(0, +)
        return BatterySnapshot(
            soc: soc,
            voltage: (totalV * 100).rounded() / 100.0,
            current: charging ? 4.8 : -0.0,
            remainingAh: (20.0 * Double(soc) / 100.0 * 100).rounded() / 100.0,
            nominalAh: 20.0,
            cycleCount: 18,
            temperatures: [26.4, 25.9],
            cellCount: 24,
            cellVoltages: cells,
            chargeMosOn: true,
            dischargeMosOn: true,
            protectionMask: 0,
            deviceName: "JTM-72V20Ah (演示)",
            updatedAt: Date(),
            isDemoData: true
        )
    }
}

/// 用户配置（存储于 App Group，供主 App 与小组件共享）
struct BatteryUserSettings: Codable, Equatable {
    var displayName: String = "JTM黄金锂电"
    var fullRangeKm: Double = 65.0
    var savedPeripheralUUID: String? = nil
    var savedPeripheralName: String? = nil
}
