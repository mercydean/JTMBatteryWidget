import ActivityKit
import Foundation

/// 灵动岛与锁屏实时活动管理器（ActivityKit）
///
/// 关键机制：
/// 1. 蓝牙连接且 App 在前台时自动启动灵动岛（iOS 规定仅前台可发起 Activity.request）；
/// 2. 切入后台后保持灵动岛常驻，每当蓝牙/GPS 在后台唤醒时通过 activity.update 实时推送最新电量、剩余里程与功率；
/// 3. 离开车辆全部电池蓝牙断开（宽限 8 秒防射频瞬断抖动）后立即关闭灵动岛与锁屏实时活动；手动开关随时可用。
final class LiveActivityManager: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var areActivitiesEnabled: Bool = false
    @Published private(set) var lastStatusMessage: String = L("未启动")

    private var currentActivity: Activity<BatteryLiveActivityAttributes>?
    private var lastUpdateSentAt: Date = .distantPast
    private var lastSentState: BatteryLiveActivityAttributes.ContentState?
    private var pendingStartOnForeground: Bool = false
    private var disconnectAutoEndWork: DispatchWorkItem?

    private let trace = DiagnosticTraceStore.shared

    init() {
        refreshAuthorizationStatus()
        recoverExistingActivity()
    }

    func refreshAuthorizationStatus() {
        areActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
    }

    private func recoverExistingActivity() {
        let existing = Activity<BatteryLiveActivityAttributes>.activities
        if let first = existing.first {
            currentActivity = first
            isRunning = true
            lastStatusMessage = "已接管运行中的灵动岛"
            trace.record(.liveActivity, level: .info, "恢复已运行的灵动岛实例 (id=\(first.id))")
            // 清理可能多余的旧实例
            for extra in existing.dropFirst() {
                Task { await extra.end(nil, dismissalPolicy: .immediate) }
            }
        }
    }

    /// 根据最新多电池快照自动拉起或刷新灵动岛（支持后台更新）
    func sync(
        multiState: MultiBatteryState?,
        displayName: String,
        isAnyPackConnected: Bool,
        isInForeground: Bool,
        forceStart: Bool = false
    ) {
        refreshAuthorizationStatus()

        guard let multiState, let merged = multiState.mergedSnapshot else {
            return
        }

        let fg = multiState.fuelGauge
        let preciseSOC = multiState.displayPreciseSOC
        let threshold = trace.lowBatteryAlertThreshold
        let isLow = threshold > 0 && preciseSOC <= Double(threshold) && merged.chargeState != .charging

        let contentState = BatteryLiveActivityAttributes.ContentState(
            preciseSOC: preciseSOC,
            estimatedRangeKm: multiState.autoEstimatedRangeKm,
            powerWatts: merged.powerWatts,
            voltage: merged.voltage,
            current: merged.current,
            speedKmh: fg?.currentSpeedKmh ?? 0,
            isCharging: merged.chargeState == .charging,
            isConnected: isAnyPackConnected || multiState.isDemoData,
            packCount: multiState.packs.count,
            pack1SOC: multiState.packs.first.map { Int($0.snapshot.displayPreciseSOC.rounded()) },
            pack2SOC: multiState.packs.count >= 2 ? Int(multiState.packs[1].snapshot.displayPreciseSOC.rounded()) : nil,
            isLowBattery: isLow,
            updatedAt: Date()
        )

        // 若有电池在线，取消断连自动结束倒计时；若全部电池断开（离开车辆），18 秒防抖后自动关闭灵动岛与锁屏实时活动
        if isAnyPackConnected || multiState.isDemoData {
            disconnectAutoEndWork?.cancel()
            disconnectAutoEndWork = nil
        } else {
            scheduleDisconnectAutoEnd(graceSeconds: 18.0, reason: "离开车辆蓝牙已断开，自动关闭灵动岛")
        }

        // 1. 若灵动岛已在运行 -> 前台与后台均可直接更新！
        if let activity = currentActivity, activity.activityState == .active {
            updateIfNeeded(activity: activity, state: contentState, isInForeground: isInForeground, force: forceStart)
            return
        } else {
            currentActivity = nil
            isRunning = false
        }

        // 2. 尚未启动 -> 检查是否应拉起新的灵动岛
        guard forceStart || trace.autoStartLiveActivity else { return }
        guard forceStart || isAnyPackConnected || multiState.isDemoData else { return }

        guard areActivitiesEnabled else {
            lastStatusMessage = "系统未开启实时活动权限（请在 iOS 设置开启）"
            trace.record(.liveActivity, level: .warn, "无法启动灵动岛：系统实时活动权限关闭")
            return
        }

        guard isInForeground else {
            if !pendingStartOnForeground {
                pendingStartOnForeground = true
                lastStatusMessage = "等待回到前台自动拉起灵动岛"
                trace.record(.liveActivity, level: .info, "后台不可首次创建灵动岛，已标记回到前台后自动开启")
            }
            return
        }

        startActivity(displayName: displayName, state: contentState)
    }

    /// 全部已绑定电池断开时调用：若 8 秒内未重连成功则自动关闭灵动岛和锁屏实时活动（兼容后台短唤醒窗口）
    func scheduleDisconnectAutoEnd(graceSeconds: TimeInterval = 8.0, reason: String = "离开车辆蓝牙已断开，自动关闭灵动岛") {
        let hasLive = isRunning || !Activity<BatteryLiveActivityAttributes>.activities.isEmpty
        guard hasLive else { return }
        if graceSeconds <= 0.1 {
            stopAll(reason: reason)
            return
        }
        guard disconnectAutoEndWork == nil else { return }
        trace.record(.liveActivity, level: .info, "全部电池已断开，\(Int(graceSeconds))s 后若未重连将自动关闭灵动岛")
        let work = DispatchWorkItem { [weak self] in
            self?.stopAll(reason: reason)
        }
        disconnectAutoEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + graceSeconds, execute: work)
    }

    func cancelDisconnectAutoEnd() {
        if disconnectAutoEndWork != nil {
            disconnectAutoEndWork?.cancel()
            disconnectAutoEndWork = nil
        }
    }

    func handleReturnToForeground(multiState: MultiBatteryState?, displayName: String, isAnyPackConnected: Bool) {
        if !isAnyPackConnected && multiState?.isDemoData != true {
            if isRunning || !Activity<BatteryLiveActivityAttributes>.activities.isEmpty {
                scheduleDisconnectAutoEnd(graceSeconds: 18.0, reason: "回到前台且蓝牙未连接，自动关闭灵动岛")
            }
            return
        }
        cancelDisconnectAutoEnd()
        if pendingStartOnForeground || (trace.autoStartLiveActivity && isAnyPackConnected && !isRunning) {
            pendingStartOnForeground = false
            sync(
                multiState: multiState,
                displayName: displayName,
                isAnyPackConnected: isAnyPackConnected,
                isInForeground: true,
                forceStart: false
            )
        }
    }

    func stopAll(reason: String = "用户手动关闭") {
        disconnectAutoEndWork?.cancel()
        disconnectAutoEndWork = nil
        pendingStartOnForeground = false

        let allActivities = Activity<BatteryLiveActivityAttributes>.activities
        currentActivity = nil
        isRunning = false
        lastSentState = nil
        lastStatusMessage = "已关闭"
        trace.record(.liveActivity, level: .info, "结束灵动岛（\(reason)，共 \(allActivities.count) 个）")

        Task {
            for activity in allActivities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    // MARK: - Private Helpers

    private func startActivity(displayName: String, state: BatteryLiveActivityAttributes.ContentState) {
        let attributes = BatteryLiveActivityAttributes(displayName: displayName)
        let content = ActivityContent(
            state: state,
            staleDate: Date().addingTimeInterval(30 * 60)
        )
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            currentActivity = activity
            isRunning = true
            lastUpdateSentAt = Date()
            lastSentState = state
            lastStatusMessage = "灵动岛运行中（\(String(format: "%.1f%%", state.preciseSOC)) · \(state.estimatedRangeKm)km）"
            trace.record(.liveActivity, level: .info, "灵动岛启动成功 id=\(activity.id) SOC=\(String(format: "%.1f", state.preciseSOC))% range=\(state.estimatedRangeKm)km power=\(state.absPowerWatts)W")
        } catch {
            lastStatusMessage = "启动失败：\(error.localizedDescription)"
            trace.record(.liveActivity, level: .error, "灵动岛启动失败: \(error.localizedDescription)")
        }
    }

    private func updateIfNeeded(
        activity: Activity<BatteryLiveActivityAttributes>,
        state: BatteryLiveActivityAttributes.ContentState,
        isInForeground: Bool,
        force: Bool
    ) {
        let now = Date()
        let minInterval: TimeInterval = isInForeground ? 2.0 : 5.0
        let elapsed = now.timeIntervalSince(lastUpdateSentAt)

        let meaningfulChange: Bool = {
            guard let prev = lastSentState else { return true }
            if abs(prev.preciseSOC - state.preciseSOC) >= 0.1 { return true }
            if prev.estimatedRangeKm != state.estimatedRangeKm { return true }
            if abs(prev.absPowerWatts - state.absPowerWatts) >= 25 { return true }
            if prev.isConnected != state.isConnected || prev.isCharging != state.isCharging || prev.isLowBattery != state.isLowBattery {
                return true
            }
            return elapsed >= (isInForeground ? 10.0 : 30.0)
        }()

        guard force || (elapsed >= minInterval && meaningfulChange) else { return }

        lastUpdateSentAt = now
        lastSentState = state
        lastStatusMessage = "灵动岛已同步（\(String(format: "%.1f%%", state.preciseSOC)) · \(state.estimatedRangeKm)km · \(state.compactPowerText)）"

        let content = ActivityContent(
            state: state,
            staleDate: now.addingTimeInterval(30 * 60)
        )
        Task {
            await activity.update(content)
        }
        trace.record(.liveActivity, level: .debug, "刷新灵动岛 (\(isInForeground ? "FG" : "BG")): \(String(format: "%.1f", state.preciseSOC))% / \(state.estimatedRangeKm)km / \(state.compactPowerText)")
    }
}
