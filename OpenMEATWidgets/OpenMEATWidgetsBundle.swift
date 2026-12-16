import AppIntents
import SwiftUI
import WidgetKit

@main
struct OpenMEATWidgetsBundle: WidgetBundle {
    var body: some Widget {
        CookLiveActivityWidget()
        RefreshCookControlWidget()
    }
}

/// iOS 18+ Control Center / Lock Screen control to refresh the active cook without opening the app.
struct RefreshCookControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "org.openmeat.OpenMEAT.refreshControl") {
            ControlWidgetButton(action: RefreshCookActivityIntent()) {
                Label("Refresh Cook", systemImage: "flame.fill")
            }
        }
        .displayName("Refresh Cook")
        .description("Polls ThermoWorks Cloud and updates the active Live Activity.")
    }
}
