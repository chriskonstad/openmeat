#if canImport(ActivityKit) && canImport(AppIntents)
import AppIntents
import Foundation

/// Interactive Lock Screen / Dynamic Island refresh action.
///
/// Compiled into both `OpenMEAT` and `OpenMEATWidgets`: iOS routes `LiveActivityIntent` execution
/// to the main app process in the background (`openAppWhenRun` defaults to `false`), polling
/// ThermoWorks Cloud and updating the Live Activity without unlocking into the app.
struct RefreshCookActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Refresh Cook Readings"
    static let description = IntentDescription("Fetches the latest probe temperatures and updates the Live Activity.")

    @MainActor
    static var handler: (@MainActor () async -> Void)?

    @MainActor
    func perform() async throws -> some IntentResult {
        await Self.handler?()
        return .result()
    }
}
#endif
