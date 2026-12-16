import CookCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            Form {
                Section("Display") {
                    Picker("Units", selection: $settings.unit) {
                        Text("°F").tag(TemperatureUnit.fahrenheit)
                        Text("°C").tag(TemperatureUnit.celsius)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier(AccessibilityID.Settings.unit)
                }
                Section {
                    Stepper(value: $settings.almostDoneLeadMinutes, in: AppSettings.leadMinutesRange) {
                        LabeledContent("Almost-done alert", value: "\(settings.almostDoneLeadMinutes) min before")
                            .accessibilityIdentifier(AccessibilityID.Settings.leadTimeValue)
                    }
                    .accessibilityIdentifier(AccessibilityID.Settings.leadTime)
                    Toggle("Live Activity", isOn: $settings.liveActivitiesEnabled)
                        .accessibilityIdentifier(AccessibilityID.Settings.liveActivities)
                } header: {
                    Text("Alerts")
                } footer: {
                    Text("Alerts are based on the estimated time to target and may fire early or late.")
                }
                Section {
                    Toggle("Keep screen on during a cook", isOn: $settings.keepScreenOn)
                        .accessibilityIdentifier(AccessibilityID.Settings.keepScreenOn)
                } header: {
                    Text("Background")
                } footer: {
                    Text("With OpenMEAT open, readings update continuously. When locked, iOS suspends background polling between system wakes — tap the ↻ button right on the Live Activity to pull fresh readings on the Lock Screen.")
                }
                Section {
                    let floor = model.minimumPollIntervalSeconds
                    let options = AppSettings.pollIntervalOptions.filter {
                        $0 >= floor || $0 == settings.pollIntervalSeconds
                    }
                    Picker("Refresh every", selection: Binding(
                        get: { settings.pollIntervalSeconds },
                        set: { settings.setUserPollInterval($0) }
                    )) {
                        ForEach(options, id: \.self) { Text("\(Int($0)) s").tag($0) }
                    }
                    .accessibilityIdentifier(AccessibilityID.Settings.pollInterval)
                } header: {
                    Text("Data")
                } footer: {
                    if let note = model.apiRateLimitNote {
                        Text(note)
                    }
                }
                Section {
                    if model.isDemo {
                        LabeledContent("Mode", value: "Demo (simulated)")
                    }
                    Button(model.isDemo ? "Exit demo" : "Sign out", role: .destructive) {
                        Task { await model.signOut() }
                    }
                    .accessibilityIdentifier(AccessibilityID.Settings.signOut)
                }
                Section {} footer: {
                    Text("OpenMEAT \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") · Not affiliated with ThermoWorks.")
                }
            }
            .navigationTitle("Settings")
        }
    }
}
