import BackgroundTasks
import SwiftUI
import WidgetKit

@main
struct JTMBatteryApp: App {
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
                        displayName: bleManager.settings.displayName,
                        isAnyPackConnected: anyOnline,
                        isInForeground: false
                    )
                }
            }
        }
    }
}
