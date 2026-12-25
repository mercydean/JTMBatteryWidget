import SwiftUI

@main
struct JTMBatteryApp: App {
    @StateObject private var bleManager = BLEBatteryManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bleManager)
                .preferredColorScheme(.dark)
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
    }
}
