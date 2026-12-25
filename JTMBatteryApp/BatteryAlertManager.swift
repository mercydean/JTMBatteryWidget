import Foundation
import UIKit
import UserNotifications

/// 低电量紧急报警通知管理器（支持 < 15% 一级时效性预警 + < 8% 二次危急预警 + 迟滞防抖）
final class BatteryAlertManager: NSObject, ObservableObject {
    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var lastAlertDescription: String? = nil

    private var hasAlertedLow: Bool = false
    private var hasAlertedCritical: Bool = false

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
            let title = "⚠️ 电池电量不足 \(threshold)%（当前 \(String(format: "%.1f", preciseSOC))%）"
            let body = "预计剩余里程仅约 \(estimatedRangeKm) km（\(String(format: "%.1f", voltage))V），请尽快寻找充电点或规划返程。"
            deliverUrgentNotification(id: "jtm_low_battery_tier1", title: title, body: body)
        }

        // 二级危急预警（<= 8%）
        if preciseSOC <= 8.0 && !hasAlertedCritical {
            hasAlertedCritical = true
            let title = "🚨 电池电量严重不足（\(String(format: "%.1f", preciseSOC))%）"
            let body = "预计仅剩约 \(estimatedRangeKm) km（\(String(format: "%.1f", voltage))V），随时可能欠压断电，请立即充电！"
            deliverUrgentNotification(id: "jtm_low_battery_tier2", title: title, body: body)
        }
    }

    /// 调试用：一键发送低电紧急测试通知
    func sendTestAlert(currentSOC: Double, rangeKm: Int) {
        requestPermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastAlertDescription = "未获通知权限，请在系统设置开启"
                return
            }
            let title = "⚠️ [测试] 电量不足 15%（模拟 \(String(format: "%.1f", min(14.5, currentSOC)))%）"
            let body = "预计剩余里程约 \(max(1, rangeKm)) km。此为时效性紧急报警测试，实际低于阈值会自动推送并响铃。"
            self.deliverUrgentNotification(id: "jtm_low_battery_test_\(Int(Date().timeIntervalSince1970))", title: title, body: body)
        }
    }

    func resetAlertLatch() {
        hasAlertedLow = false
        hasAlertedCritical = false
        trace.record(.alert, level: .info, "已手动重置低电报警锁存状态")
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
        completionHandler([.banner, .sound, .list])
    }
}
