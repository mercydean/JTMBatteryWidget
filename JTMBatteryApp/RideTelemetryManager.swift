import CoreLocation
import Foundation
import SwiftUI

/// GPS 骑行记录、速度区间耗电分析与自学习续航估算管理器
///
/// 核心保障：
/// 1. 仅在电池在线且处于真实放电状态时才将 GPS 里程纳入能耗自学习，杜绝坐汽车/地铁污染续航；
/// 2. 多电池并联时，仅在全部已绑定电池同时在线时更新能耗模型，避免漏采一块电流导致续航虚高；
/// 3. 骑行时自动拉起高精度 GPS，停车超 2 分钟自动休眠 GPS 省电，停车超 5 分钟或开始充电自动归档行程。
final class RideTelemetryManager: NSObject, ObservableObject {
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var isTrackingGPS: Bool = false
    @Published var currentSpeedKmh: Double = 0
    @Published var gpsAccuracyMeters: Double? = nil
    @Published var activeTrip: RideTripRecord? = nil
    @Published var efficiencyProfile: LearnedEfficiencyProfile

    private let locationManager = CLLocationManager()
    private var lastValidLocation: CLLocation?
    private var lastLocationTimestamp: Date?
    private var lastTripClockTickAt: Date?
    private var lastMovementAt: Date?
    private var lastDischargingAt: Date?
    private var smoothedDischargeWatts: Double = 0

    /// 自上一段有效 GPS 移动以来累计的电池耗电量（用于与下一段真实位移精确配对计算 Wh/km）
    private var pendingCalibrationWh: Double = 0
    private var lastProfilePersistKm: Double = 0
    private var latestTotalCurrent: Double = 0
    private var latestAllBoundOnline: Bool = false
    private var latestAnyPackOnline: Bool = false
    private var latestPreciseSOC: Double = 0
    private var isManualRidePinned: Bool = false

    /// 供外层在行程/速度变化时同步刷新 UI 与小组件
    var onTelemetryUpdated: (() -> Void)?

    override init() {
        let loaded = SharedBatteryStore.shared.loadEfficiencyProfile()
        self.efficiencyProfile = loaded
        self.lastProfilePersistKm = loaded.totalTrackedKm
        super.init()

        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5.0
        locationManager.activityType = .otherNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
        self.authorizationStatus = locationManager.authorizationStatus
    }

    // MARK: - Public Controls

    var hasLocationPermission: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    var isActivelyRiding: Bool {
        if currentSpeedKmh >= 3.0 { return true }
        if let lastMove = lastMovementAt, Date().timeIntervalSince(lastMove) <= 20.0 { return true }
        if latestTotalCurrent < -1.5 { return true }
        return false
    }

    func requestLocationPermission() {
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            // 请求始终允许以支持锁屏后台骑行 GPS 采样
            locationManager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    func startTripManually() {
        isManualRidePinned = true
        if !hasLocationPermission {
            requestLocationPermission()
        }
        startGPSIfAuthorized()
        ensureActiveTrip(startSOC: latestPreciseSOC)
        onTelemetryUpdated?()
    }

    func endCurrentTrip() {
        isManualRidePinned = false
        archiveAndClearActiveTrip()
        stopGPS()
        onTelemetryUpdated?()
    }

    func resetLearnedProfile() {
        efficiencyProfile = LearnedEfficiencyProfile()
        lastProfilePersistKm = 0
        pendingCalibrationWh = 0
        SharedBatteryStore.shared.clearEfficiencyProfile()
        onTelemetryUpdated?()
    }

    // MARK: - BMS Energy Integration Hook

    /// 每次 BLEBatteryManager 完成一次软件电量计采样后调用
    func ingestBatterySample(
        dischargedWh: Double,
        dischargedAh: Double,
        chargedWh: Double,
        dtSeconds: Double,
        totalCurrent: Double,
        totalPowerWatts: Double,
        mergedPreciseSOC: Double,
        anyPackOnline: Bool,
        allBoundOnline: Bool
    ) {
        let now = Date()
        latestTotalCurrent = totalCurrent
        latestAnyPackOnline = anyPackOnline
        latestAllBoundOnline = allBoundOnline
        latestPreciseSOC = mergedPreciseSOC

        // 平滑放电功率（用于计算“按当前功率还能骑多久”）
        if totalPowerWatts < -20.0 {
            let absW = -totalPowerWatts
            smoothedDischargeWatts = smoothedDischargeWatts == 0
                ? absW
                : (smoothedDischargeWatts * 0.75 + absW * 0.25)
            lastDischargingAt = now
        } else if totalCurrent > 0.8 {
            smoothedDischargeWatts = 0
        }

        // 开始充电时，自动归档之前的骑行行程并停止 GPS 省电
        if totalCurrent > 1.2 {
            if activeTrip != nil {
                archiveAndClearActiveTrip()
            }
            if !isManualRidePinned {
                stopGPS()
            }
            pendingCalibrationWh = 0
            return
        }

        // 检测到真实放电（拧电门/骑行）：自动启动 GPS 追踪与行程记录，完全无需手动操作
        if totalCurrent < -1.5 && hasLocationPermission && !isTrackingGPS {
            startGPSIfAuthorized()
        }

        if totalCurrent < -1.5 || currentSpeedKmh >= 3.0 {
            ensureActiveTrip(startSOC: mergedPreciseSOC)
        }

        // 将本次软件积分实耗 Wh/Ah 记入当前行程与对应速度区间
        if var trip = activeTrip {
            trip.updatedAt = now
            trip.endSOC = mergedPreciseSOC
            trip.consumedWh += dischargedWh
            trip.consumedAh += dischargedAh
            if chargedWh > 0 && currentSpeedKmh >= 2.0 {
                trip.regenWh += chargedWh
            }

            let clockDt: Double
            if let lastTick = lastTripClockTickAt {
                clockDt = max(0, min(15.0, now.timeIntervalSince(lastTick)))
            } else {
                clockDt = 0
            }
            lastTripClockTickAt = now

            trip.totalSeconds += clockDt
            let band = SpeedBand.classify(speedKmh: currentSpeedKmh)
            var stats = trip.speedBands[band.rawValue] ?? SpeedBandStats()
            stats.energyWh += dischargedWh
            // 仅在 GPS 未移动（怠速/等灯）时按全局墙钟累计时长，避免双电池并发双倍计时
            if band == .idle && clockDt > 0 {
                stats.durationSeconds += clockDt
            }
            trip.speedBands[band.rawValue] = stats

            activeTrip = trip
        }

        // 仅当全部已绑定电池在线时，将消耗的 Wh 计入待配对校准池（避免单块离线造成半电流误学习）
        if allBoundOnline && dischargedWh > 0 {
            pendingCalibrationWh += dischargedWh
        } else if !allBoundOnline {
            pendingCalibrationWh = 0
        }

        // 停车超时自动休眠 GPS（2 分钟无移动且无放电）与自动归档行程（5 分钟）
        checkIdleAutoSleep(now: now)
    }

    // MARK: - Build Combined FuelGaugeSnapshot for App & Widgets

    func buildFuelGaugeSnapshot(
        gauge: SoftwareFuelGauge,
        mergedPreciseSOC: Double,
        totalRemainingWh: Double,
        totalNominalWh: Double
    ) -> FuelGaugeSnapshot {
        let speedForModel: Double? = isActivelyRiding ? currentSpeedKmh : nil
        let effectiveRate = efficiencyProfile.effectiveWhPerKm(
            currentSpeedKmh: speedForModel,
            activeTrip: activeTrip
        )
        let remainingKm = efficiencyProfile.estimatedRangeKm(
            remainingWh: totalRemainingWh,
            currentSpeedKmh: speedForModel,
            activeTrip: activeTrip
        )
        let fullKm = efficiencyProfile.estimatedFullRangeKm(nominalWh: totalNominalWh)

        var estMinutes: Int? = nil
        if isActivelyRiding && smoothedDischargeWatts >= 40.0 && totalRemainingWh > 1.0 {
            let hours = totalRemainingWh / smoothedDischargeWatts
            estMinutes = max(1, min(999, Int((hours * 60.0).rounded())))
        }

        return FuelGaugeSnapshot(
            preciseSOC: mergedPreciseSOC,
            remainingWh: (totalRemainingWh * 10).rounded() / 10.0,
            nominalWh: (totalNominalWh * 10).rounded() / 10.0,
            sessionConsumedWh: (gauge.sessionConsumedWh * 10).rounded() / 10.0,
            sessionConsumedAh: (gauge.sessionConsumedAh * 100).rounded() / 100.0,
            sessionChargedWh: (gauge.sessionChargedWh * 10).rounded() / 10.0,
            estimatedRangeKm: remainingKm,
            learnedFullRangeKm: fullKm,
            effectiveWhPerKm: (effectiveRate * 10).rounded() / 10.0,
            calibrationKm: (efficiencyProfile.totalTrackedKm * 10).rounded() / 10.0,
            calibrationLabel: efficiencyProfile.calibrationLabel,
            currentSpeedKmh: (currentSpeedKmh * 10).rounded() / 10.0,
            isRiding: isActivelyRiding,
            activeTrip: activeTrip,
            estimatedRemainingMinutes: estMinutes
        )
    }

    // MARK: - Private GPS Lifecycle

    private func startGPSIfAuthorized() {
        guard hasLocationPermission else { return }
        if authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
        if !isTrackingGPS {
            lastValidLocation = nil
            lastLocationTimestamp = nil
            locationManager.startUpdatingLocation()
            isTrackingGPS = true
            DiagnosticTraceStore.shared.record(.gps, level: .info, "启动高精度 GPS 骑行采样")
        }
    }

    private func stopGPS() {
        if isTrackingGPS {
            locationManager.stopUpdatingLocation()
            isTrackingGPS = false
            DiagnosticTraceStore.shared.record(.gps, level: .info, "GPS 已休眠省电")
        }
        currentSpeedKmh = 0
        lastValidLocation = nil
        lastLocationTimestamp = nil
    }

    private func ensureActiveTrip(startSOC: Double) {
        if activeTrip == nil {
            let now = Date()
            lastTripClockTickAt = now
            activeTrip = RideTripRecord(
                startedAt: now,
                updatedAt: now,
                startSOC: startSOC,
                endSOC: startSOC
            )
        }
    }

    private func archiveAndClearActiveTrip() {
        guard let trip = activeTrip else { return }
        efficiencyProfile.archiveTrip(trip)
        SharedBatteryStore.shared.saveEfficiencyProfile(efficiencyProfile)
        lastProfilePersistKm = efficiencyProfile.totalTrackedKm
        activeTrip = nil
        lastTripClockTickAt = nil
        pendingCalibrationWh = 0
    }

    private func checkIdleAutoSleep(now: Date) {
        let lastActive = [lastMovementAt, lastDischargingAt].compactMap { $0 }.max()
        guard let lastActive else { return }
        let idleTime = now.timeIntervalSince(lastActive)

        if idleTime > 120.0 && isTrackingGPS && !isManualRidePinned {
            stopGPS()
        }
        if idleTime > 300.0 && activeTrip != nil && !isManualRidePinned {
            archiveAndClearActiveTrip()
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension RideTelemetryManager: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if hasLocationPermission && (latestTotalCurrent < -1.5 || isManualRidePinned) {
            startGPSIfAuthorized()
        }
        onTelemetryUpdated?()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        for location in locations {
            processLocation(location)
        }
    }

    private func processLocation(_ location: CLLocation) {
        let now = location.timestamp
        // 丢弃过期缓存点与低精度飘点（> 35m 精度误差）
        guard abs(now.timeIntervalSinceNow) <= 15.0 else { return }
        guard location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= 35.0 else { return }

        gpsAccuracyMeters = location.horizontalAccuracy

        // 优先使用多普勒瞬时车速（比两点距离除时间更平滑准确）
        var speedKmh: Double = 0
        if location.speed >= 0 {
            speedKmh = location.speed * 3.6
        } else if let prev = lastValidLocation {
            let dt = now.timeIntervalSince(prev.timestamp)
            if dt > 0.3 {
                speedKmh = (location.distance(from: prev) / dt) * 3.6
            }
        }

        // 过滤明显 GPS 跳变与静止漂移
        if speedKmh > 130.0 { return }
        if speedKmh < 1.2 { speedKmh = 0 }
        currentSpeedKmh = speedKmh

        defer {
            lastValidLocation = location
            lastLocationTimestamp = now
        }

        guard let prev = lastValidLocation else { return }
        let dt = now.timeIntervalSince(prev.timestamp)
        guard dt > 0.2 && dt <= 20.0 else { return }

        let meters = location.distance(from: prev)
        let impliedSpeedKmh = (meters / dt) * 3.6
        guard impliedSpeedKmh <= 130.0 else { return }

        // 静态防漂移阈值：距离小于精度误差一半且速度极低时视为原地未动
        let jitterFloor = max(3.0, min(12.0, location.horizontalAccuracy * 0.45))
        guard meters >= jitterFloor && (speedKmh >= 1.8 || impliedSpeedKmh >= 2.5) else {
            return
        }

        // 防污染守卫：若未连电池，或车速 > 8km/h 但电池毫无放电（说明人在坐汽车/地铁），绝不计入电动车行程与能耗！
        let batteryActivelyPowering = latestAnyPackOnline && (
            latestTotalCurrent < -0.5 ||
            (lastDischargingAt.map { Date().timeIntervalSince($0) <= 25.0 } ?? false)
        )
        if !batteryActivelyPowering && speedKmh > 8.0 && !isManualRidePinned {
            pendingCalibrationWh = 0
            DiagnosticTraceStore.shared.record(.gps, level: .debug, "防污染拦截：车速 \(String(format: "%.1f", speedKmh))km/h 但电池未放电，忽略该段位移")
            return
        }

        let segmentKm = meters / 1000.0
        let effectiveSpeed = speedKmh > 0 ? speedKmh : impliedSpeedKmh
        let band = SpeedBand.classify(speedKmh: effectiveSpeed)
        lastMovementAt = Date()

        ensureActiveTrip(startSOC: latestPreciseSOC)
        if var trip = activeTrip {
            trip.updatedAt = Date()
            trip.distanceKm += segmentKm
            trip.movingSeconds += dt
            trip.maxSpeedKmh = max(trip.maxSpeedKmh, effectiveSpeed)

            var stats = trip.speedBands[band.rawValue] ?? SpeedBandStats()
            stats.distanceKm += segmentKm
            stats.durationSeconds += dt
            trip.speedBands[band.rawValue] = stats
            activeTrip = trip
        }

        // 当全部已绑定电池在线且正在供电时，把本段真实位移与对应软件积分 Wh 送入自学习续航模型
        if latestAllBoundOnline && batteryActivelyPowering && pendingCalibrationWh > 0.05 {
            let energyForSegment = pendingCalibrationWh
            pendingCalibrationWh = 0
            efficiencyProfile.ingestSegment(
                distanceKm: segmentKm,
                energyWh: energyForSegment,
                band: band
            )
            DiagnosticTraceStore.shared.record(.gps, level: .debug, "吸收骑行段：+\(String(format: "%.3f", segmentKm))km / \(String(format: "%.2f", energyForSegment))Wh [\(band.title)] -> 模型=\(String(format: "%.1f", efficiencyProfile.ewmaWhPerKm))Wh/km")

            // 每累积 0.25 km 自动落盘一次学习模型，防强杀丢数据
            if efficiencyProfile.totalTrackedKm - lastProfilePersistKm >= 0.25 {
                SharedBatteryStore.shared.saveEfficiencyProfile(efficiencyProfile)
                lastProfilePersistKm = efficiencyProfile.totalTrackedKm
            }
        }

        onTelemetryUpdated?()
    }
}
