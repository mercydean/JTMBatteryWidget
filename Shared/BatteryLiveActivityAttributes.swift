import ActivityKit
import Foundation

/// 灵动岛与锁屏实时活动共享数据模型（主 App 与 Widget Extension 共用）
struct BatteryLiveActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// 高精度合并电量 (0.0...100.0%)
        var preciseSOC: Double
        /// 自学习预计剩余里程 (km)
        var estimatedRangeKm: Int
        /// 实时总功率 (W)，负数放电、正数充电
        var powerWatts: Double
        /// 平均/总电压 (V)
        var voltage: Double
        /// 合并电流 (A)
        var current: Double
        /// 当前 GPS 车速 (km/h)
        var speedKmh: Double
        /// 是否处于充电状态
        var isCharging: Bool
        /// 是否至少有一块电池在线
        var isConnected: Bool
        /// 参与合并的电池数量
        var packCount: Int
        /// 电池 1 电量 (%)
        var pack1SOC: Int?
        /// 电池 2 电量 (%)
        var pack2SOC: Int?
        /// 是否触发低电报警 (< 阈值，默认 15%)
        var isLowBattery: Bool
        /// 最近更新时间
        var updatedAt: Date

        var roundedSOC: Int {
            max(0, min(100, Int(preciseSOC.rounded())))
        }

        var absPowerWatts: Int {
            Int(abs(powerWatts).rounded())
        }

        /// 紧凑功率文案（用于灵动岛紧凑态，如 640W / 1.2kW）
        var compactPowerText: String {
            let w = abs(powerWatts)
            if w >= 1000 {
                return String(format: "%.1fkW", w / 1000.0)
            }
            return "\(Int(w.rounded()))W"
        }

        var statusLabel: String {
            if !isConnected { return L("自动重连中") }
            if isCharging { return L("充电中") }
            if isLowBattery { return L("电量不足") }
            if speedKmh >= 3.0 || current < -1.0 { return L("骑行中") }
            return L("待机在线")
        }
    }

    /// 静态标题（例如 JTM黄金锂电）
    var displayName: String
}
