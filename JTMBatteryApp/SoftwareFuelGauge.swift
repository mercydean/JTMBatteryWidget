import Foundation

/// 高精度软件库仑 & 能量电量计（梯形数值积分 + 硬件库仑计融合防漂移）
///
/// 工作原理：
/// 1. 在采样间隔 <= 15s 时，对相邻两次 (V, I) 读数做梯形积分计算精确 ΔAh 与 ΔWh；
/// 2. 间隔 > 15s（如锁屏/暂离）时，用 BMS 硬件 0.01Ah 库仑计差值做间隙补偿，不丢后台耗电；
/// 3. 将积分得到的精细剩余 Ah 与硬件 remainingAh 柔和融合，既实现 0.1% 平滑分辨率又杜绝长期漂移；
/// 4. 剩余可用能量 (Wh) 基于电芯标称平台电压 (串数 × 3.20V) 计算，避免大电流急加速压降导致续航抖动。
final class SoftwareFuelGauge {
    struct EnergyDelta {
        let dischargedWh: Double
        let dischargedAh: Double
        let chargedWh: Double
        let chargedAh: Double
        let dtSeconds: Double
        let packPreciseSOC: Double
        let packPreciseRemainingAh: Double
    }

    private struct PackState {
        var lastTimestamp: Date
        var lastVoltage: Double
        var lastCurrent: Double
        var lastHardwareRemainingAh: Double
        var preciseRemainingAh: Double
        var nominalAh: Double
        var cellCount: Int
        var hardwareSOC: Int

        var platformVoltage: Double {
            Double(cellCount > 0 ? cellCount : 24) * 3.20
        }

        var preciseSOC: Double {
            guard nominalAh > 0 else { return Double(max(0, min(100, hardwareSOC))) }
            return max(0.0, min(100.0, (preciseRemainingAh / nominalAh) * 100.0))
        }

        var remainingWh: Double {
            max(0.0, preciseRemainingAh) * platformVoltage
        }

        var nominalWh: Double {
            max(1.0, nominalAh) * platformVoltage
        }
    }

    private var packStates: [String: PackState] = [:]

    /// 本次运行/骑行会话累计软件积分实耗与回充
    private(set) var sessionConsumedWh: Double = 0
    private(set) var sessionConsumedAh: Double = 0
    private(set) var sessionChargedWh: Double = 0
    private(set) var sessionChargedAh: Double = 0

    /// 吸收单块电池的一次最新 BMS 0x03 采样，返回精确能耗增量与 0.1% 电量
    func ingest(
        packID: String,
        info: JBDProtocol.BasicInfo,
        fallbackCellCount: Int,
        timestamp: Date = Date()
    ) -> EnergyDelta {
        let nominal = info.nominalAh > 0 ? info.nominalAh : 20.0
        let cells = info.cellCount > 0 ? info.cellCount : (fallbackCellCount > 0 ? fallbackCellCount : 24)
        let hwRemAh = max(0.0, min(nominal * 1.05, info.remainingAh))

        guard var prev = packStates[packID] else {
            let initial = PackState(
                lastTimestamp: timestamp,
                lastVoltage: info.voltage,
                lastCurrent: info.current,
                lastHardwareRemainingAh: hwRemAh,
                preciseRemainingAh: hwRemAh,
                nominalAh: nominal,
                cellCount: cells,
                hardwareSOC: info.soc
            )
            packStates[packID] = initial
            return EnergyDelta(
                dischargedWh: 0,
                dischargedAh: 0,
                chargedWh: 0,
                chargedAh: 0,
                dtSeconds: 0,
                packPreciseSOC: initial.preciseSOC,
                packPreciseRemainingAh: initial.preciseRemainingAh
            )
        }

        let dt = timestamp.timeIntervalSince(prev.lastTimestamp)
        var deltaAh: Double = 0
        var deltaWh: Double = 0

        if dt > 0.05 && dt <= 15.0 {
            // 梯形数值积分（电流正数为充电，负数为放电）
            let avgCurrent = 0.5 * (prev.lastCurrent + info.current)
            let pPrev = prev.lastVoltage * prev.lastCurrent
            let pNow = info.voltage * info.current
            let avgPower = 0.5 * (pPrev + pNow)

            deltaAh = avgCurrent * (dt / 3600.0)
            deltaWh = avgPower * (dt / 3600.0)

            var nextPreciseAh = prev.preciseRemainingAh + deltaAh

            // 与 BMS 0.01Ah 硬件库仑计融合校正，防止长期积分漂移
            let hwDiff = hwRemAh - nextPreciseAh
            if abs(hwDiff) > 0.18 {
                // 发生满充重置或保护板重新校准时，直接对齐硬件读数
                nextPreciseAh = hwRemAh
            } else if abs(hwRemAh - prev.lastHardwareRemainingAh) >= 0.005 {
                // 硬件 0.01Ah 发生步进时，柔和拉向硬件值
                nextPreciseAh = nextPreciseAh * 0.65 + hwRemAh * 0.35
            }
            prev.preciseRemainingAh = max(0.0, min(nominal * 1.05, nextPreciseAh))
        } else if dt > 15.0 {
            // 断连或后台休眠间隙：用硬件库仑计差值补全消耗/充电量
            let hwDeltaAh = hwRemAh - prev.lastHardwareRemainingAh
            if abs(hwDeltaAh) <= nominal {
                let avgV = 0.5 * (prev.lastVoltage + info.voltage)
                deltaAh = hwDeltaAh
                deltaWh = hwDeltaAh * (avgV > 20 ? avgV : prev.platformVoltage)
            }
            prev.preciseRemainingAh = hwRemAh
        }

        prev.lastTimestamp = timestamp
        prev.lastVoltage = info.voltage
        prev.lastCurrent = info.current
        prev.lastHardwareRemainingAh = hwRemAh
        prev.nominalAh = nominal
        prev.cellCount = cells
        prev.hardwareSOC = info.soc
        packStates[packID] = prev

        var dischargedWh: Double = 0
        var dischargedAh: Double = 0
        var chargedWh: Double = 0
        var chargedAh: Double = 0

        if deltaWh < 0 {
            dischargedWh = -deltaWh
            dischargedAh = max(0, -deltaAh)
            sessionConsumedWh += dischargedWh
            sessionConsumedAh += dischargedAh
        } else if deltaWh > 0 {
            chargedWh = deltaWh
            chargedAh = max(0, deltaAh)
            sessionChargedWh += chargedWh
            sessionChargedAh += chargedAh
        }

        return EnergyDelta(
            dischargedWh: dischargedWh,
            dischargedAh: dischargedAh,
            chargedWh: chargedWh,
            chargedAh: chargedAh,
            dtSeconds: max(0, dt),
            packPreciseSOC: prev.preciseSOC,
            packPreciseRemainingAh: prev.preciseRemainingAh
        )
    }

    func removePack(packID: String) {
        packStates.removeValue(forKey: packID)
    }

    func resetSessionCounters() {
        sessionConsumedWh = 0
        sessionConsumedAh = 0
        sessionChargedWh = 0
        sessionChargedAh = 0
    }

    /// 结合当前所有已持久化电池快照，汇总合并高精度 SOC (0.1%)、剩余 Wh 与总标称 Wh
    func combinedTotals(packs: [BatteryPackRecord]) -> (preciseSOC: Double, remainingWh: Double, nominalWh: Double) {
        guard !packs.isEmpty else { return (0, 0, 0) }

        var totalRemWh: Double = 0
        var totalNomWh: Double = 0
        var weightedSOC: Double = 0
        var totalWeight: Double = 0

        for pack in packs {
            if let live = packStates[pack.id] {
                totalRemWh += live.remainingWh
                totalNomWh += live.nominalWh
                weightedSOC += live.preciseSOC * live.nominalAh
                totalWeight += live.nominalAh
            } else {
                let snap = pack.snapshot
                let nomAh = snap.nominalAh > 0 ? snap.nominalAh : 20.0
                totalRemWh += snap.estimatedRemainingWh
                totalNomWh += snap.estimatedNominalWh
                weightedSOC += snap.displayPreciseSOC * nomAh
                totalWeight += nomAh
            }
        }

        let mergedSOC = totalWeight > 0 ? (weightedSOC / totalWeight) : 0
        let roundedSOC = max(0.0, min(100.0, (mergedSOC * 10.0).rounded() / 10.0))
        return (roundedSOC, totalRemWh, totalNomWh)
    }
}
