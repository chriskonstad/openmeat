import Foundation

/// Accessibility identifiers shared by the app and UI tests, so tests never depend on copy.
enum AccessibilityID {
    static func deviceBattery(_ serial: String) -> String { "battery.\(serial)" }

    enum Login {
        static let apiKey = "login.apiKey"
        static let connect = "login.connect"
        static let demo = "login.demo"
        static let error = "login.error"
    }

    enum StartCook {
        static let title = "startCook.title"
        static let start = "startCook.start"
        static let refresh = "startCook.refresh"
        static func probeToggle(_ key: String) -> String { "startCook.probe.\(key)" }
        static func role(_ key: String) -> String { "startCook.role.\(key)" }
        static func rename(_ key: String) -> String { "startCook.rename.\(key)" }
        static let batteryWarning = "startCook.batteryWarning"
        static func connection(_ serial: String) -> String { "startCook.connection.\(serial)" }
        static func showSensors(_ key: String) -> String { "startCook.showSensors.\(key)" }
    }

    enum Live {
        static let screen = "live.screen"
        static let elapsed = "live.elapsed"
        static let endCook = "live.endCook"
        static let confirmEnd = "live.confirmEnd"
        static let cancelEnd = "live.cancelEnd"
        static let chart = "live.chart"
        static let chartMode = "live.chart.mode"
        static let predictionChart = "live.predictionChart"
        static let jumpToLive = "live.jumpToLive"
        static let chartReadout = "live.chart.readout"
        static let lastUpdated = "live.lastUpdated"
        static let batteryWarning = "live.batteryWarning"
        static func showSensors(_ key: String) -> String { "live.probe.\(key).showSensors" }
        static func sensorValues(_ key: String) -> String { "live.probe.\(key).sensors" }
        static let noteDetail = "live.chart.noteDetail"
        static let chartAxisMode = "live.chart.axisMode"
        static func readoutValue(_ key: String) -> String { "live.chart.readout.\(key)" }
        static func probeCard(_ key: String) -> String { "live.probe.\(key)" }
        static func probeTemp(_ key: String) -> String { "live.probe.\(key).temp" }
        static func targetButton(_ key: String) -> String { "live.probe.\(key).target" }
        static func eta(_ key: String) -> String { "live.probe.\(key).eta" }
        static func etaDrift(_ key: String) -> String { "live.probe.\(key).etaDrift" }
        static func legendChip(_ key: String) -> String { "live.legend.\(key)" }
    }

    enum Target {
        static let picker = "target.picker"
        static let value = "target.value"
        static let increment = "target.increment"
        static let decrement = "target.decrement"
        static let save = "target.save"
        static let clear = "target.clear"
        static func preset(_ id: String) -> String { "target.preset.\(id)" }
    }

    enum Notes {
        static let addButton = "notes.add"
        static let field = "notes.field"
        static let save = "notes.save"
        static let list = "notes.list"
        static func quick(_ text: String) -> String { "notes.quick.\(text)" }
    }

    enum Tabs {
        static let live = "tab.live"
        static let history = "tab.history"
        static let settings = "tab.settings"
    }

    enum History {
        static let list = "history.list"
        static let empty = "history.empty"
        static func row(_ id: String) -> String { "history.row.\(id)" }
        static let detailChart = "history.detail.chart"
        static let accuracySummary = "history.detail.accuracy"
        static let accuracyScoreboard = "history.accuracyScoreboard"
        static let export = "history.detail.export"
        static let exportDataset = "history.exportDataset"
    }

    enum Settings {
        static let unit = "settings.unit"
        static let leadTime = "settings.leadTime"
        static let leadTimeValue = "settings.leadTime.value"
        static let liveActivities = "settings.liveActivities"
        static let pushRelay = "settings.pushRelay"
        static let keepScreenOn = "settings.keepScreenOn"
        static let pollInterval = "settings.pollInterval"
        static let signOut = "settings.signOut"
        static let version = "settings.version"
    }
}
