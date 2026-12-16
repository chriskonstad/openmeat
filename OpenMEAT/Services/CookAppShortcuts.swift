import AppIntents

/// Exposes background cook refresh to Apple Shortcuts, Siri, and the Action Button.
struct CookAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshCookActivityIntent(),
            phrases: [
                "Refresh cook in \(.applicationName)",
                "Update probe temperatures in \(.applicationName)",
            ],
            shortTitle: "Refresh Cook",
            systemImageName: "arrow.clockwise"
        )
    }
}
