import SwiftUI
import WidgetKit

@main
struct JTMBatteryWidgetBundle: WidgetBundle {
    var body: some Widget {
        JTMBatteryWidget()
        BatteryLiveActivityWidget()
    }
}
