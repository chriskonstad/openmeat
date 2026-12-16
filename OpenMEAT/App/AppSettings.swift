import CookCore
import Foundation
import Observation

/// User preferences, persisted in UserDefaults.
@MainActor @Observable
final class AppSettings {
    private let defaults: UserDefaults

    var unit: TemperatureUnit {
        didSet { defaults.set(unit.rawValue, forKey: Keys.unit) }
    }
    /// "Almost done" lead time, minutes. Default 5.
    var almostDoneLeadMinutes: Int {
        didSet { defaults.set(almostDoneLeadMinutes, forKey: Keys.lead) }
    }
    var pollIntervalSeconds: Double {
        didSet { defaults.set(pollIntervalSeconds, forKey: Keys.poll) }
    }
    /// True once the user explicitly picks an interval in Settings (distinguishes user preference
    /// from an account rate-limit floor applied automatically on sign-in/restore).
    private(set) var isPollIntervalUserChosen: Bool {
        didSet { defaults.set(isPollIntervalUserChosen, forKey: Keys.pollUserChosen) }
    }
    var liveActivitiesEnabled: Bool {
        didSet { defaults.set(liveActivitiesEnabled, forKey: Keys.liveActivities) }
    }
    var quickNotes: [String] {
        didSet { defaults.set(quickNotes, forKey: Keys.quickNotes) }
    }
    /// Keep the display awake while a cook is open in the foreground (live data, no background limits).
    var keepScreenOn: Bool {
        didSet { defaults.set(keepScreenOn, forKey: Keys.keepScreenOn) }
    }
    /// Chart X axis: clock time or time since the cook started.
    var chartShowsElapsedTime: Bool {
        didSet { defaults.set(chartShowsElapsedTime, forKey: Keys.chartElapsed) }
    }

    /// Optional self-hosted push relay (see relay/README.md). Empty = off. When set, the app hands
    /// the relay its ThermoWorks API key and the Live Activity push token so the Lock Screen keeps
    /// updating while the app is suspended.
    var pushRelayURL: String {
        didSet { defaults.set(pushRelayURL, forKey: Keys.pushRelay) }
    }
    /// The relay URL if it is a valid https URL (http allowed for localhost while developing).
    var pushRelayBaseURL: URL? {
        let trimmed = pushRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let host = url.host(), !host.isEmpty else { return nil }
        if url.scheme == "https" { return url }
        if url.scheme == "http", host == "localhost" || host == "127.0.0.1" { return url }
        return nil
    }

    var almostDoneLeadTime: TimeInterval { TimeInterval(almostDoneLeadMinutes * 60) }

    static let leadMinutesRange = 1...60
    static let defaultPollIntervalSeconds: Double = 15
    static let pollIntervalOptions: [Double] = [5, 10, 15, 20, 30, 60]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        unit = TemperatureUnit(code: defaults.string(forKey: Keys.unit)) ?? .fahrenheit
        almostDoneLeadMinutes = defaults.object(forKey: Keys.lead) as? Int ?? 5
        pollIntervalSeconds = defaults.object(forKey: Keys.poll) as? Double ?? Self.defaultPollIntervalSeconds
        isPollIntervalUserChosen = defaults.bool(forKey: Keys.pollUserChosen)
        liveActivitiesEnabled = defaults.object(forKey: Keys.liveActivities) as? Bool ?? true
        quickNotes = defaults.stringArray(forKey: Keys.quickNotes) ?? QuickNotes.defaults
        keepScreenOn = defaults.object(forKey: Keys.keepScreenOn) as? Bool ?? true
        chartShowsElapsedTime = defaults.bool(forKey: Keys.chartElapsed)
        pushRelayURL = defaults.string(forKey: Keys.pushRelay) ?? ""
    }

    func setUserPollInterval(_ seconds: Double) {
        isPollIntervalUserChosen = true
        pollIntervalSeconds = seconds
    }

    /// Applies an account's minimum sustainable poll floor without overwriting an explicit slower
    /// user choice, and migrates automatic 60 s defaults down when a lower floor is safe.
    func applyMinimumPollInterval(_ floor: Double) {
        let base = isPollIntervalUserChosen ? pollIntervalSeconds : Self.defaultPollIntervalSeconds
        let clamped = max(base, floor)
        if pollIntervalSeconds != clamped {
            pollIntervalSeconds = clamped
        }
    }

    func reset() {
        let allKeys = [
            Keys.unit, Keys.lead, Keys.poll, Keys.pollUserChosen,
            Keys.liveActivities, Keys.quickNotes, Keys.keepScreenOn, Keys.chartElapsed, Keys.pushRelay,
        ]
        for key in allKeys {
            defaults.removeObject(forKey: key)
        }
        let fresh = AppSettings(defaults: defaults)
        unit = fresh.unit
        almostDoneLeadMinutes = fresh.almostDoneLeadMinutes
        pollIntervalSeconds = fresh.pollIntervalSeconds
        isPollIntervalUserChosen = fresh.isPollIntervalUserChosen
        liveActivitiesEnabled = fresh.liveActivitiesEnabled
        quickNotes = fresh.quickNotes
        keepScreenOn = fresh.keepScreenOn
        chartShowsElapsedTime = fresh.chartShowsElapsedTime
        pushRelayURL = fresh.pushRelayURL
        // The didSets above re-wrote defaults; clear again so "unset" means "use the default".
        for key in allKeys {
            defaults.removeObject(forKey: key)
        }
    }

    private enum Keys {
        static let unit = "settings.unit"
        static let lead = "settings.almostDoneLeadMinutes"
        static let poll = "settings.pollIntervalSeconds"
        static let pollUserChosen = "settings.pollIntervalUserChosen"
        static let liveActivities = "settings.liveActivities"
        static let quickNotes = "settings.quickNotes"
        static let keepScreenOn = "settings.keepScreenOn"
        static let chartElapsed = "settings.chartShowsElapsedTime"
        static let pushRelay = "settings.pushRelayURL"
    }
}
