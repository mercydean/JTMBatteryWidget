import ActivityKit
import BackgroundTasks
import SwiftUI
import UIKit
import WidgetKit

/// 捕获手动上划杀后台（applicationWillTerminate），同步立即清除灵动岛与锁屏实时活动
final class AppLifecycleDelegate: NSObject, UIApplicationDelegate {
    func applicationWillTerminate(_ application: UIApplication) {
        let activities = Activity<BatteryLiveActivityAttributes>.activities
        guard !activities.isEmpty else { return }

        DiagnosticTraceStore.shared.record(.lifecycle, level: .info, "检测到手动划掉后台，同步清除 \(activities.count) 个灵动岛/锁屏实时活动")

        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 1.5)
    }
}

@main
struct JTMBatteryApp: App {
    @UIApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @StateObject private var bleManager = BLEBatteryManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bleManager)
                .environmentObject(bleManager.rideTelemetry)
                .environmentObject(bleManager.liveActivity)
                .environmentObject(bleManager.alertManager)
                .environmentObject(DiagnosticTraceStore.shared)
                .onOpenURL { url in
                    if url.scheme == "jtmbattery" {
                        bleManager.requestImmediateSync()
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        bleManager.handleScenePhaseChange(isActive: true)
                    case .background:
                        bleManager.handleScenePhaseChange(isActive: false)
                    default:
                        break
                    }
                }
        }
        .backgroundTask(.appRefresh(BLEBatteryManager.backgroundRefreshTaskID)) {
            await MainActor.run {
                bleManager.scheduleBackgroundRefresh()
                bleManager.requestImmediateSync()
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await MainActor.run {
                if let state = bleManager.multiState {
                    SharedBatteryStore.shared.saveMultiState(state)
                    WidgetCenter.shared.reloadAllTimelines()
                    let anyOnline = state.packs.contains(where: { $0.isConnected })
                    bleManager.liveActivity.sync(
                        multiState: state,
                        displayName: bleManager.settings.localizedDisplayName,
                        isAnyPackConnected: anyOnline,
                        isInForeground: false
                    )
                }
            }
        }
    }
}
