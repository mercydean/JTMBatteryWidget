import Foundation
import UIKit
import UserNotifications

/// 低电量紧急报警通知管理器（支持 < 15% 一级时效性预警 + < 8% 二次危急预警 + 迟滞防抖）
final class BatteryAlertManager: NSObject, ObservableObject {
    static let backgroundConnectNotificationID = "ev_battery_bg_connected_prompt"

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var lastAlertDescription: String? = nil

    private var hasAlertedLow: Bool = false
    private var hasAlertedCritical: Bool = false
    private var hasNotifiedBackgroundConnect: Bool = false
    private var pendingBackgroundClearWork: DispatchWorkItem?

    private let trace = DiagnosticTraceStore.shared

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                self?.authorizationStatus = settings.authorizationStatus
            }
        }
    }

    func requestPermissionIfNeeded(completion: ((Bool) -> Void)? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            DispatchQueue.main.async {
                self?.refreshAuthorizationStatus()
                if let error {
                    self?.trace.record(.alert, level: .error, "请求通知权限失败: \(error.localizedDescription)")
                } else {
                    self?.trace.record(.alert, level: .info, "系统通知权限结果: \(granted ? "已允许" : "已拒绝")")
                }
                completion?(granted)
            }
        }
    }

    /// 每次高精度电量更新后评估是否触发低电紧急通知
    func evaluate(
        preciseSOC: Double,
        estimatedRangeKm: Int,
        voltage: Double,
        isCharging: Bool,
        isDemoData: Bool
    ) {
        guard !isDemoData else { return }
        let threshold = trace.lowBatteryAlertThreshold
        guard threshold > 0 else { return }

        // 充电中不报警，并在回充超过阈值 +3% 后重置报警状态
        let resetThreshold = Double(threshold) + 3.0
        if preciseSOC >= resetThreshold {
            if hasAlertedLow {
                hasAlertedLow = false
                trace.record(.alert, level: .info, "电量回升至 \(String(format: "%.1f", preciseSOC))%，已重置低电预警")
            }
        }
        if preciseSOC >= 11.0 && hasAlertedCritical {
            hasAlertedCritical = false
        }

        guard !isCharging else { return }

        // 一级紧急预警（默认 <= 15%）
        if preciseSOC <= Double(threshold) && !hasAlertedLow {
            hasAlertedLow = true
            let title = LF("⚠️ 电池电量不足 %lld%%（当前 %.1f%%）", threshold, preciseSOC)
            let body = LF("预计剩余里程仅约 %lld km（%.1fV），请尽快寻找充电点或规划返程。", estimatedRangeKm, voltage)
            deliverUrgentNotification(id: "jtm_low_battery_tier1", title: title, body: body)
        }

        // 二级危急预警（<= 8%）
        if preciseSOC <= 8.0 && !hasAlertedCritical {
            hasAlertedCritical = true
            let title = LF("🚨 电池电量严重不足（%.1f%%）", preciseSOC)
            let body = LF("预计仅剩约 %lld km（%.1fV），随时可能欠压断电，请立即充电！", estimatedRangeKm, voltage)
            deliverUrgentNotification(id: "jtm_low_battery_tier2", title: title, body: body)
        }
    }

    /// 调试用：一键发送低电紧急测试通知
    func sendTestAlert(currentSOC: Double, rangeKm: Int) {
        requestPermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastAlertDescription = L("未获通知权限，请在系统设置开启")
                return
            }
            let title = LF("⚠️ [测试] 电量不足 15%%（模拟 %.1f%%）", min(14.5, currentSOC))
            let body = LF("预计剩余里程约 %lld km。低于阈值会自动推送提醒。", max(1, rangeKm))
            self.deliverUrgentNotification(id: "jtm_low_battery_test_\(Int(Date().timeIntervalSince1970))", title: title, body: body)
        }
    }

    func resetAlertLatch() {
        hasAlertedLow = false
        hasAlertedCritical = false
        trace.record(.alert, level: .info, "已手动重置低电报警锁存状态")
    }

    /// 后台靠近车辆自动连上且灵动岛未开启时，发送一条静音轻提示通知（显示电量与续航，点一下立刻进前台拉起灵动岛）
    func notifyBackgroundConnectedIfNeeded(
        preciseSOC: Double,
        estimatedRangeKm: Int,
        voltage: Double,
        isCharging: Bool
    ) {
        cancelScheduledBackgroundConnectClear()
        guard !hasNotifiedBackgroundConnect else { return }
        guard authorizationStatus == .authorized || authorizationStatus == .provisional else { return }

        hasNotifiedBackgroundConnect = true
        let title = isCharging
            ? LF("电车充电中 · %.1f%%", preciseSOC)
            : LF("电车已连接 · %.1f%%", preciseSOC)
        let body = LF("预计续航约 %lld km（%.1fV），轻点显示灵动岛", estimatedRangeKm, voltage)

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
        content.interruptionLevel = .active
        content.relevanceScore = 0.8

        let request = UNNotificationRequest(
            identifier: Self.backgroundConnectNotificationID,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            DispatchQueue.main.async {
                if let error {
                    self?.trace.record(.alert, level: .error, "发送后台连接提示失败: \(error.localizedDescription)")
                } else {
                    self?.trace.record(.alert, level: .info, "后台自动连上，已发轻提示通知（轻点拉起灵动岛）: \(title)")
                }
            }
        }
    }

    func cancelScheduledBackgroundConnectClear() {
        pendingBackgroundClearWork?.cancel()
        pendingBackgroundClearWork = nil
    }

    /// 离开车辆全部电池断开时，延迟（或立即）自动撤回后台连接通知并重置锁存，确保下次走近时再次提醒
    func scheduleClearBackgroundConnectNotification(after seconds: TimeInterval) {
        if seconds <= 0.1 {
            clearBackgroundConnectNotification(resetLatch: true)
            return
        }
        guard pendingBackgroundClearWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.clearBackgroundConnectNotification(resetLatch: true)
        }
        pendingBackgroundClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func clearBackgroundConnectNotification(resetLatch: Bool) {
        cancelScheduledBackgroundConnectClear()
        if resetLatch {
            hasNotifiedBackgroundConnect = false
        }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [Self.backgroundConnectNotificationID])
        center.removePendingNotificationRequests(withIdentifiers: [Self.backgroundConnectNotificationID])
    }

    private func deliverUrgentNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.relevanceScore = 1.0

        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            DispatchQueue.main.async {
                if let error {
                    self?.trace.record(.alert, level: .error, "发送紧急通知失败: \(error.localizedDescription)")
                } else {
                    self?.lastAlertDescription = "\(title) (\(Date().formatted(.dateTime.hour().minute().second())))"
                    self?.trace.record(.alert, level: .warn, "已推送紧急时效通知: \(title) | \(body)")
                    let haptic = UINotificationFeedbackGenerator()
                    haptic.notificationOccurred(.error)
                }
            }
        }
    }
}

extension BatteryAlertManager: UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.identifier == Self.backgroundConnectNotificationID {
            completionHandler([])
            return
        }
        completionHandler([.banner, .sound, .list])
    }
}
