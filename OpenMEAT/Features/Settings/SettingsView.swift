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
                    TextField("https://openmeat-relay.example.workers.dev", text: $settings.pushRelayURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier(AccessibilityID.Settings.pushRelay)
                    if !settings.pushRelayURL.isEmpty && settings.pushRelayBaseURL == nil {
                        Text("Enter an https:// URL.").font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("Lock Screen push relay (optional)")
                } footer: {
                    Text("A relay you host (see relay/README.md in the OpenMEAT repo) polls ThermoWorks while the app is suspended and pushes updates to the Live Activity. It receives your ThermoWorks API key and the activity's push token, keeps them only until the cook ends, and never shares them. Takes effect on the next cook.")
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
                Section {
                    LabeledContent("Version", value: Self.appVersion)
                        .accessibilityIdentifier(AccessibilityID.Settings.version)
                } footer: {
                    Text("OpenMEAT · Not affiliated with ThermoWorks.")
                }
            }
            .navigationTitle("Settings")
        }
    }

    /// "1.1 (2612161030)": marketing version plus build number, so TestFlight builds are distinguishable.
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
