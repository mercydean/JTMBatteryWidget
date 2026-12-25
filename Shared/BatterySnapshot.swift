import Foundation
import SwiftUI

@inline(__always)
func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

@inline(__always)
func LF(_ key: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), arguments: args)
}

/// 电池充放电状态
enum BatteryChargeState: String, Codable, Equatable {
    case charging
    case discharging
    case idle

    var displayText: String {
        switch self {
        case .charging: return L("充电中")
        case .discharging: return L("骑行放电")
        case .idle: return L("待机")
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

/// 速度区间划分（适配 72V 电动摩托/电摩真实工况）
enum SpeedBand: String, Codable, CaseIterable, Identifiable {
    case idle      // 0 - 5 km/h（等红灯/怠速/推车）
    case low       // 5 - 25 km/h（低速巡航/拥堵）
    case medium    // 25 - 45 km/h（中速通勤）
    case high      // 45 - 65 km/h（高速骑行）
    case sprint    // 65+ km/h（极速冲刺）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .idle: return L("怠速/等灯")
        case .low: return L("低速巡航")
        case .medium: return L("中速通勤")
        case .high: return L("高速骑行")
        case .sprint: return L("极速冲刺")
        }
    }

    var rangeText: String {
        switch self {
        case .idle: return "0-5 km/h"
        case .low: return "5-25 km/h"
        case .medium: return "25-45 km/h"
        case .high: return "45-65 km/h"
        case .sprint: return "65+ km/h"
        }
    }

    /// 72V 电摩物理风阻先验能耗 (Wh/km)，用于在对应速度段样本不足时平滑过渡
    var physicalPriorWhPerKm: Double {
        switch self {
        case .idle: return 38.0
        case .low: return 24.0
        case .medium: return 34.0
        case .high: return 49.0
        case .sprint: return 68.0
        }
    }

    static func classify(speedKmh: Double) -> SpeedBand {
        switch speedKmh {
        case ..<5.0: return .idle
        case 5.0..<25.0: return .low
        case 25.0..<45.0: return .medium
        case 45.0..<65.0: return .high
        default: return .sprint
        }
    }
}

/// 单个速度区间的骑行时长、里程与能耗统计
struct SpeedBandStats: Codable, Equatable {
    var durationSeconds: Double = 0
    var distanceKm: Double = 0
    var energyWh: Double = 0

    var whPerKm: Double? {
        guard distanceKm >= 0.05 else { return nil }
        return energyWh / distanceKm
    }

    var avgSpeedKmh: Double {
        guard durationSeconds > 1 else { return 0 }
        return distanceKm / (durationSeconds / 3600.0)
    }
}

/// 单次骑行行程记录（含分速度段统计、消耗电量与均速）
struct RideTripRecord: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var startedAt: Date
    var updatedAt: Date
    var distanceKm: Double = 0
    var movingSeconds: Double = 0
    var totalSeconds: Double = 0
    var consumedWh: Double = 0
    var consumedAh: Double = 0
    var regenWh: Double = 0
    var startSOC: Double
    var endSOC: Double
    var maxSpeedKmh: Double = 0
    var speedBands: [String: SpeedBandStats] = [:]

    var netConsumedWh: Double {
        max(0, consumedWh - regenWh)
    }

    var socUsed: Double {
        max(0, startSOC - endSOC)
    }

    var avgSpeedKmh: Double {
        guard movingSeconds >= 5 else { return 0 }
        return distanceKm / (movingSeconds / 3600.0)
    }

    var whPerKm: Double? {
        guard distanceKm >= 0.15, netConsumedWh > 0.5 else { return nil }
        return netConsumedWh / distanceKm
    }

    var kmPerPercent: Double? {
        guard distanceKm >= 0.3, socUsed >= 0.3 else { return nil }
        return distanceKm / socUsed
    }

    func stats(for band: SpeedBand) -> SpeedBandStats {
        speedBands[band.rawValue] ?? SpeedBandStats()
    }

    /// 格式化骑行时长
    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return LF("%lld小时%02lld分", h, m)
        } else if m > 0 {
            return LF("%lld分%02lld秒", m, s)
        } else {
            return LF("%lld秒", s)
        }
    }
}

/// 单速度段的持久化学习参数
struct SpeedBandLearnedStat: Codable, Equatable {
    var trackedKm: Double = 0
    var trackedWh: Double = 0
    var ewmaWhPerKm: Double

    init(trackedKm: Double = 0, trackedWh: Double = 0, ewmaWhPerKm: Double) {
        self.trackedKm = trackedKm
        self.trackedWh = trackedWh
        self.ewmaWhPerKm = ewmaWhPerKm
    }
}

/// 续航工况场景估算（供 App 展示“不同速度分别还能跑多远”）
struct RangeScenarioEstimate: Identifiable, Equatable {
    let band: SpeedBand
    let whPerKm: Double
    let rangeKm: Int
    let isLearned: Bool

    var id: String { band.rawValue }
}

/// 自学习能耗与续航模型（持久化于共享容器，彻底免去手动输入续航）
struct LearnedEfficiencyProfile: Codable, Equatable {
    static let defaultPriorWhPerKm: Double = 38.0
    static let minReasonableWhPerKm: Double = 10.0
    static let maxReasonableWhPerKm: Double = 140.0

    var totalTrackedKm: Double = 0
    var totalTrackedWh: Double = 0
    var ewmaWhPerKm: Double = LearnedEfficiencyProfile.defaultPriorWhPerKm
    var speedBandLearned: [String: SpeedBandLearnedStat] = [:]
    var recentTrips: [RideTripRecord] = []
    var lastCalibratedAt: Date? = nil

    /// 吸收一段有效 GPS + BMS 能耗增量（仅在电池真实放电且所有已绑定电池在线时调用）
    mutating func ingestSegment(distanceKm: Double, energyWh: Double, band: SpeedBand) {
        guard distanceKm > 0.002, energyWh >= 0 else { return }

        totalTrackedKm += distanceKm
        totalTrackedWh += energyWh

        // 仅在有效骑行段（非怠速）更新每公里能耗模型
        guard band != .idle else { return }

        let segmentWhPerKm = min(Self.maxReasonableWhPerKm, max(Self.minReasonableWhPerKm, energyWh / distanceKm))

        // 贝叶斯平滑：前 1.5km 从物理先验快速收敛到真实实测值；之后按约 25km 半衰期指数平滑适应近期习惯与季节温度
        let priorEquivalentKm = 1.5
        if totalTrackedKm <= 12.0 {
            let blendedWh = totalTrackedWh + Self.defaultPriorWhPerKm * priorEquivalentKm
            let blendedKm = totalTrackedKm + priorEquivalentKm
            ewmaWhPerKm = min(Self.maxReasonableWhPerKm, max(Self.minReasonableWhPerKm, blendedWh / blendedKm))
        } else {
            let alpha = min(0.25, distanceKm / 25.0)
            ewmaWhPerKm = ewmaWhPerKm * (1.0 - alpha) + segmentWhPerKm * alpha
        }

        var bandStat = speedBandLearned[band.rawValue] ?? SpeedBandLearnedStat(ewmaWhPerKm: band.physicalPriorWhPerKm)
        bandStat.trackedKm += distanceKm
        bandStat.trackedWh += energyWh
        if bandStat.trackedKm <= 6.0 {
            let bWh = bandStat.trackedWh + band.physicalPriorWhPerKm * 0.8
            let bKm = bandStat.trackedKm + 0.8
            bandStat.ewmaWhPerKm = min(Self.maxReasonableWhPerKm, max(Self.minReasonableWhPerKm, bWh / bKm))
        } else {
            let bAlpha = min(0.30, distanceKm / 12.0)
            bandStat.ewmaWhPerKm = bandStat.ewmaWhPerKm * (1.0 - bAlpha) + segmentWhPerKm * bAlpha
        }
        speedBandLearned[band.rawValue] = bandStat
        lastCalibratedAt = Date()
    }

    /// 归档已完成的单次行程（保留最近 20 条）
    mutating func archiveTrip(_ trip: RideTripRecord) {
        guard trip.distanceKm >= 0.1 || trip.consumedWh >= 2.0 else { return }
        if let idx = recentTrips.firstIndex(where: { $0.id == trip.id }) {
            recentTrips[idx] = trip
        } else {
            recentTrips.insert(trip, at: 0)
        }
        if recentTrips.count > 20 {
            recentTrips.removeLast(recentTrips.count - 20)
        }
    }

    /// 计算当前工况下的有效能耗 (Wh/km)
    func effectiveWhPerKm(currentSpeedKmh: Double? = nil, activeTrip: RideTripRecord? = nil) -> Double {
        let baseRate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, ewmaWhPerKm))

        // 如果正在骑行（速度 > 6 km/h），结合当前速度段实测能耗 + 本次行程实测能耗 + 长期学习值
        if let speed = currentSpeedKmh, speed >= 6.0 {
            let band = SpeedBand.classify(speedKmh: speed)
            var liveRate = baseRate

            if let bandStat = speedBandLearned[band.rawValue], bandStat.trackedKm >= 0.3 {
                liveRate = 0.60 * bandStat.ewmaWhPerKm + 0.40 * baseRate
            } else if let tripRate = activeTrip?.whPerKm, let tripKm = activeTrip?.distanceKm, tripKm >= 0.4 {
                let tripWeight = min(0.65, tripKm / 3.0)
                liveRate = tripWeight * tripRate + (1.0 - tripWeight) * baseRate
            } else if totalTrackedKm >= 0.5 {
                // 根据当前速度相对中速的物理风阻比例动态微调
                let ratio = band.physicalPriorWhPerKm / SpeedBand.medium.physicalPriorWhPerKm
                liveRate = baseRate * (0.45 + 0.55 * ratio)
            }
            return max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, liveRate))
        }

        // 停车/小组件展示：直接使用自学习综合平均能耗（若本次行程刚跑了 >= 1km，轻度融合）
        if let tripRate = activeTrip?.whPerKm, let tripKm = activeTrip?.distanceKm, tripKm >= 1.0, totalTrackedKm < 15.0 {
            return max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, 0.5 * tripRate + 0.5 * baseRate))
        }
        return baseRate
    }

    /// 自动估算剩余可行驶里程 (km)
    func estimatedRangeKm(remainingWh: Double, currentSpeedKmh: Double? = nil, activeTrip: RideTripRecord? = nil) -> Int {
        guard remainingWh > 1.0 else { return 0 }
        let rate = effectiveWhPerKm(currentSpeedKmh: currentSpeedKmh, activeTrip: activeTrip)
        return max(0, Int((remainingWh / rate).rounded()))
    }

    /// 自动估算满电总续航 (km)
    func estimatedFullRangeKm(nominalWh: Double) -> Int {
        guard nominalWh > 1.0 else { return 0 }
        let rate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, ewmaWhPerKm))
        return max(0, Int((nominalWh / rate).rounded()))
    }

    /// 生成低速/中速/高速三档真实续航估算
    func scenarioRanges(remainingWh: Double) -> [RangeScenarioEstimate] {
        let targets: [SpeedBand] = [.low, .medium, .high]
        let scale = ewmaWhPerKm / Self.defaultPriorWhPerKm
        return targets.map { band in
            if let learned = speedBandLearned[band.rawValue], learned.trackedKm >= 0.4 {
                let rate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, learned.ewmaWhPerKm))
                let km = remainingWh > 1 ? max(0, Int((remainingWh / rate).rounded())) : 0
                return RangeScenarioEstimate(band: band, whPerKm: rate, rangeKm: km, isLearned: true)
            } else {
                let rate = max(Self.minReasonableWhPerKm, min(Self.maxReasonableWhPerKm, band.physicalPriorWhPerKm * scale))
                let km = remainingWh > 1 ? max(0, Int((remainingWh / rate).rounded())) : 0
                return RangeScenarioEstimate(band: band, whPerKm: rate, rangeKm: km, isLearned: false)
            }
        }
    }

    var calibrationLabel: String {
        if totalTrackedKm < 0.3 {
            return L("物理模型估算（骑行后自动校准）")
        } else if totalTrackedKm < 5.0 {
            return LF("自学习校准中（已采 %.1f km）", totalTrackedKm)
        } else {
            return LF("已精准校准（实测 %.1f km）", totalTrackedKm)
        }
    }

    var isCalibrated: Bool {
        totalTrackedKm >= 0.3
    }
}

/// 软件电量计与 GPS 续航实时输出（写入 MultiBatteryState，主 App 与小组件共用）
struct FuelGaugeSnapshot: Codable, Equatable {
    /// 软件电量计精确剩余电量 (0.0...100.0%，0.1% 分辨率)
    var preciseSOC: Double
    /// 剩余可用能量 (Wh，基于电芯平台标称电压，不受瞬间加速压降干扰)
    var remainingWh: Double
    /// 满电总标称能量 (Wh)
    var nominalWh: Double
    /// 本次上电/运行期间软件积分实耗能量 (Wh)
    var sessionConsumedWh: Double
    /// 本次上电/运行期间软件积分实耗容量 (Ah)
    var sessionConsumedAh: Double
    /// 本次上电/运行期间充电/回充能量 (Wh)
    var sessionChargedWh: Double
    /// 自动计算的预计剩余续航 (km)
    var estimatedRangeKm: Int
    /// 自动计算的满电参考续航 (km)
    var learnedFullRangeKm: Int
    /// 当前采用的能耗系数 (Wh/km)
    var effectiveWhPerKm: Double
    /// 累计已用于校准的 GPS 里程 (km)
    var calibrationKm: Double
    /// 校准状态文案
    var calibrationLabel: String
    /// 当前 GPS 车速 (km/h)
    var currentSpeedKmh: Double
    /// 是否处于骑行状态
    var isRiding: Bool
    /// 当前实时行程（若正在骑行或刚停车未归档）
    var activeTrip: RideTripRecord?
    /// 预计按当前功率还可骑行分钟数（仅骑行放电时有效）
    var estimatedRemainingMinutes: Int?
}

/// 单块锂电池（或合并后的电池组）实时快照，供主 App 与桌面/锁屏小组件共享
struct BatterySnapshot: Codable, Equatable {
    /// 剩余电量百分比 (0...100)
    var soc: Int
    /// 软件电量计高精度剩余电量 (0.0...100.0%，兼容旧数据可为 nil)
    var preciseSOC: Double? = nil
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

    /// 精确电量百分比（优先返回软件电量计 0.1% 精度值）
    var displayPreciseSOC: Double {
        if let preciseSOC {
            return max(0.0, min(100.0, preciseSOC))
        }
        if nominalAh > 0, remainingAh >= 0, remainingAh <= nominalAh * 1.05 {
            return max(0.0, min(100.0, (remainingAh / nominalAh) * 100.0))
        }
        return Double(max(0, min(100, soc)))
    }

    /// 单块磷酸铁锂标称平台总电压（24串 = 76.8V，自动适配实际串数）
    var nominalPlatformVoltage: Double {
        let cells = cellCount > 0 ? cellCount : (cellVoltages.isEmpty ? 24 : cellVoltages.count)
        return Double(cells) * 3.20
    }

    /// 剩余能量 (Wh)
    var estimatedRemainingWh: Double {
        max(0, remainingAh) * nominalPlatformVoltage
    }

    /// 满电标称总能量 (Wh)
    var estimatedNominalWh: Double {
        (nominalAh > 0 ? nominalAh : 20.0) * nominalPlatformVoltage
    }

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

    /// 兜底物理续航估算 (km)，优先使用 FuelGaugeSnapshot.estimatedRangeKm
    func fallbackEstimatedRangeKm(whPerKm: Double = LearnedEfficiencyProfile.defaultPriorWhPerKm) -> Int {
        let rate = max(LearnedEfficiencyProfile.minReasonableWhPerKm, whPerKm)
        return max(0, Int((estimatedRemainingWh / rate).rounded()))
    }

    /// 保护告警中文列表
    var protectionAlerts: [String] {
        let flags: [(UInt16, String)] = [
            (1 << 0, L("单体过压")),
            (1 << 1, L("单体欠压")),
            (1 << 2, L("整组过压")),
            (1 << 3, L("整组欠压")),
            (1 << 4, L("充电过温")),
            (1 << 5, L("充电低温")),
            (1 << 6, L("放电过温")),
            (1 << 7, L("放电低温")),
            (1 << 8, L("充电过流")),
            (1 << 9, L("放电过流")),
            (1 << 10, L("短路保护")),
            (1 << 11, L("前端IC异常")),
            (1 << 12, L("软件锁定MOS"))
        ]
        return flags.compactMap { (protectionMask & $0.0) != 0 ? $0.1 : nil }
    }

    /// 电量颜色（采用 iOS 原生语义色，自动适配浅色/深色模式与小组件）
    var accentColor: Color {
        if chargeState == .charging {
            return .cyan
        }
        switch soc {
        case 50...100:
            return .green
        case 20..<50:
            return .orange
        default:
            return .red
        }
    }

    /// 多电池演示样本（通用锂电池组）
    static func demoSample(
        soc: Int = 86,
        charging: Bool = false,
        deviceName: String = "锂电池 #1 (演示)",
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
            preciseSOC: Double(soc),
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

/// 支持的锂电池保护板通信协议类型
enum BMSProtocolType: String, Codable, CaseIterable, Equatable {
    case jbd   // 嘉佰达 / 小象电动 (0xDD 0xA5 ...)
    case daly  // 达锂 / 通用 0xA5 协议
    case jk    // 极空 JK-BMS (0xAA 0x55 0x90 0xEB ...)

    var displayName: String {
        switch self {
        case .jbd: return L("嘉佰达 JBD")
        case .daly: return L("达锂 Daly")
        case .jk: return L("极空 JK")
        }
    }
}

/// 已绑定的蓝牙电池记录（支持双电池/多电池与多品牌保护板）
struct BoundBatteryDevice: Codable, Identifiable, Equatable {
    /// CBPeripheral.identifier.uuidString
    var id: String
    /// 蓝牙广播名称（例如 YD580608A8）
    var name: String
    /// 用户自定义别名（例如 电池1 / 主电）
    var alias: String? = nil
    /// 已发现的主服务 UUID（如 FF00 / 6E400001 / FFE0 / FFF0），重连定向提速
    var preferredServiceUUID: String? = nil
    /// 自动探测并锁定的保护板协议类型
    var preferredProtocol: BMSProtocolType? = nil
    /// 绑定时间
    var addedAt: Date = Date()

    var displayLabel: String {
        if let alias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alias.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return name
    }

    var compactLabel: String {
        let label = displayLabel
        if label.count <= 8 { return label }
        return "···\(label.suffix(4))"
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
        if trimmed.count <= 8 { return trimmed }
        return "···\(trimmed.suffix(4))"
    }
}

/// 多电池合并状态（主 App 写入共享存储，小组件直接读取并展示合并电量与自学习续航）
struct MultiBatteryState: Codable, Equatable {
    var packs: [BatteryPackRecord]
    var updatedAt: Date
    /// 软件电量计 + GPS 自学习续航输出（兼容旧数据可为 nil）
    var fuelGauge: FuelGaugeSnapshot? = nil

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

    /// 预计剩余续航 (km)：优先采用 GPS 自学习软件电量计结果，否则用物理能量模型
    var autoEstimatedRangeKm: Int {
        if let fg = fuelGauge {
            return fg.estimatedRangeKm
        }
        return mergedSnapshot?.fallbackEstimatedRangeKm() ?? 0
    }

    /// 精确合并 SOC (0.1% 精度)
    var displayPreciseSOC: Double {
        if let fg = fuelGauge {
            return fg.preciseSOC
        }
        return mergedSnapshot?.displayPreciseSOC ?? 0
    }

    /// 多电池间电压差 (V)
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

    /// 计算合并后的总电量快照
    var mergedSnapshot: BatterySnapshot? {
        guard !packs.isEmpty else { return nil }
        if packs.count == 1, let only = packs.first {
            var snap = only.snapshot
            snap.deviceName = only.displayName
            if let fg = fuelGauge {
                snap.preciseSOC = fg.preciseSOC
                snap.soc = Int(fg.preciseSOC.rounded())
            }
            return snap
        }

        let now = Date()
        let livePacks = packs.filter { $0.isConnected || now.timeIntervalSince($0.snapshot.updatedAt) <= 90 }
        let activeForInstant = livePacks.isEmpty ? packs : livePacks

        // 容量加权合并高精度 SOC
        let totalWeight = packs.reduce(0.0) { acc, pack in
            acc + (pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0)
        }
        let weightedPreciseSOC = packs.reduce(0.0) { acc, pack in
            let w = pack.snapshot.nominalAh > 0 ? pack.snapshot.nominalAh : 20.0
            return acc + pack.snapshot.displayPreciseSOC * w
        }
        let computedPreciseSOC = totalWeight > 0 ? (weightedPreciseSOC / totalWeight) : 0.0
        let finalPreciseSOC = fuelGauge?.preciseSOC ?? computedPreciseSOC
        let mergedSOC = Int(finalPreciseSOC.rounded())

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
            preciseSOC: max(0.0, min(100.0, (finalPreciseSOC * 10).rounded() / 10.0)),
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

    /// 双电池合并演示样本（含软件电量计 + GPS 分速能耗演示）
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
        let avgSOC = Double(soc1 + soc2) / 2.0
        let nominalWh = 40.0 * 76.8
        let remainingWh = nominalWh * (avgSOC / 100.0)
        let whPerKm = 34.5
        let demoTrip = RideTripRecord(
            startedAt: now.addingTimeInterval(-1420),
            updatedAt: now,
            distanceKm: 13.6,
            movingSeconds: 1240,
            totalSeconds: 1420,
            consumedWh: 469.2,
            consumedAh: 6.11,
            regenWh: 0,
            startSOC: min(100, avgSOC + 14.0),
            endSOC: avgSOC,
            maxSpeedKmh: 58.4,
            speedBands: [
                SpeedBand.idle.rawValue: SpeedBandStats(durationSeconds: 180, distanceKm: 0.05, energyWh: 4.2),
                SpeedBand.low.rawValue: SpeedBandStats(durationSeconds: 260, distanceKm: 1.35, energyWh: 32.0),
                SpeedBand.medium.rawValue: SpeedBandStats(durationSeconds: 620, distanceKm: 6.80, energyWh: 215.0),
                SpeedBand.high.rawValue: SpeedBandStats(durationSeconds: 360, distanceKm: 5.40, energyWh: 218.0)
            ]
        )
        let fg = FuelGaugeSnapshot(
            preciseSOC: avgSOC,
            remainingWh: remainingWh,
            nominalWh: nominalWh,
            sessionConsumedWh: 469.2,
            sessionConsumedAh: 6.11,
            sessionChargedWh: 0,
            estimatedRangeKm: Int((remainingWh / whPerKm).rounded()),
            learnedFullRangeKm: Int((nominalWh / whPerKm).rounded()),
            effectiveWhPerKm: whPerKm,
            calibrationKm: 13.6,
            calibrationLabel: "演示数据 · 34.5 Wh/km",
            currentSpeedKmh: charging ? 0 : 38.2,
            isRiding: !charging,
            activeTrip: demoTrip,
            estimatedRemainingMinutes: charging ? nil : 118
        )
        return MultiBatteryState(packs: [p1, p2], updatedAt: now, fuelGauge: fg)
    }
}

/// 用户配置（存储于共享容器，供主 App 与小组件共享）
struct BatteryUserSettings: Codable, Equatable {
    static let defaultPlaceholderNames: Set<String> = [
        "", "JTM黄金锂电", "我的电池组", "电池组", "電池組", "电车电池组", "電車電池組", "EV Battery", "Battery Pack"
    ]

    var displayName: String = ""
    /// 已废弃的手动续航字段（仅保留解码兼容性，不再需要用户手动输入）
    var fullRangeKm: Double = 80.0
    /// 已绑定的蓝牙电池列表（支持双电池/多电池自动重连与合并显示）
    var boundDevices: [BoundBatteryDevice] = []
    /// 兼容旧版本的单设备字段
    var savedPeripheralUUID: String? = nil
    var savedPeripheralName: String? = nil

    /// 随系统语言自动适配的显示名称（用户未自定义时自动按简/繁/英显示）
    var localizedDisplayName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.defaultPlaceholderNames.contains(trimmed) {
            return L("电车电池组")
        }
        return trimmed
    }

    enum CodingKeys: String, CodingKey {
        case displayName
        case fullRangeKm
        case boundDevices
        case savedPeripheralUUID
        case savedPeripheralName
    }

    init(
        displayName: String = "",
        fullRangeKm: Double = 80.0,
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
        let rawName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        self.displayName = Self.defaultPlaceholderNames.contains(rawName) ? "" : rawName
        self.fullRangeKm = try container.decodeIfPresent(Double.self, forKey: .fullRangeKm) ?? 80.0
        self.savedPeripheralUUID = try container.decodeIfPresent(String.self, forKey: .savedPeripheralUUID)
        self.savedPeripheralName = try container.decodeIfPresent(String.self, forKey: .savedPeripheralName)
        var devices = try container.decodeIfPresent([BoundBatteryDevice].self, forKey: .boundDevices) ?? []

        if devices.isEmpty, let legacyID = savedPeripheralUUID, !legacyID.isEmpty {
            devices.append(
                BoundBatteryDevice(
                    id: legacyID,
                    name: savedPeripheralName ?? "锂电池",
                    alias: nil,
                    preferredServiceUUID: nil,
                    preferredProtocol: nil,
                    addedAt: Date()
                )
            )
        }
        self.boundDevices = devices
    }
}
