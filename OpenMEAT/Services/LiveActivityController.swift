import ActivityKit
import CookCore
import CookSession
import Foundation

extension CookActivityAttributes.ContentState {
    /// Pure mapping from a session snapshot — unit tested.
    /// `wallClock` converts the session's timeline to real time (identity except in accelerated demo mode),
    /// because Live Activity timers run on the system clock.
    init(snapshot: SessionSnapshot, unit: TemperatureUnit, wallClock: (Date) -> Date = { $0 }) {
        let probe = snapshot.primaryProbe
        let series = probe.flatMap { snapshot.cook.series[$0.key] }
        let estimate = probe.flatMap { snapshot.estimates[$0.key] }
        let status: String? = switch estimate?.state {
        case .warmingUp: "Calculating…"
        case .stalled: "Stall"
        case .reached: nil  // shown as a count-up from `targetReachedAt`
        case .unavailable: probe?.target == nil ? nil : "No estimate"
        case .estimating, nil: nil
        }
        self.init(
            probeLabel: probe?.label ?? snapshot.cook.title,
            currentCelsius: series?.last?.celsius,
            targetCelsius: probe?.target?.celsius,
            startCelsius: series?.first?.celsius,
            eta: estimate?.state == .estimating ? estimate?.eta.map(wallClock) : nil,
            targetReachedAt: probe.flatMap { snapshot.cook.targetReachedAt($0.key) }.map(wallClock),
            status: status,
            unit: unit.rawValue,
            updatedAt: wallClock(snapshot.latestReadingTime ?? snapshot.now),
            isDataStale: snapshot.isStale,
            isEnded: !snapshot.cook.isActive
        )
    }
}

@MainActor
protocol LiveActivityControlling: AnyObject {
    /// `startedAt` is wall-clock time.
    func start(cookID: UUID, title: String, startedAt: Date, state: CookActivityAttributes.ContentState)
    /// `force` bypasses throttling (background refresh, about to suspend).
    func update(_ state: CookActivityAttributes.ContentState, force: Bool)
    func end(_ state: CookActivityAttributes.ContentState)
    /// Ends activities left behind by a previous process (crash, termination), except the
    /// one for `activeCookID`, which is adopted so updates continue on the same activity.
    func reconcile(activeCookID: UUID?)
    /// Optional push relay for the next `start` (nil = off).
    func configureRelay(_ config: PushRelayConfig?)
    /// The probe the activity shows; the relay polls this channel.
    func setPrimaryChannel(_ key: ChannelKey?)
    /// App foreground/background, so the relay can poll less while the app polls itself.
    func setAppActive(_ isActive: Bool)
}

extension LiveActivityControlling {
    func configureRelay(_ config: PushRelayConfig?) {}
    func setPrimaryChannel(_ key: ChannelKey?) {}
    func setAppActive(_ isActive: Bool) {}
}

/// ActivityKit implementation. Throttles foreground updates (the system coalesces frequent updates anyway).
@MainActor
final class LiveActivityController: LiveActivityControlling {
    private var activityID: String?
    private var currentAttributes: CookActivityAttributes?
    private var lastState: CookActivityAttributes.ContentState?
    private var lastUpdate: Date = .distantPast
    private let minimumInterval: TimeInterval
    private var relayConfig: PushRelayConfig?
    private var relay: PushRelayCoordinator?
    private var primaryChannel: ChannelKey?
    private var tokenTask: Task<Void, Never>?

    init(minimumInterval: TimeInterval = 10) {
        self.minimumInterval = minimumInterval
    }

    /// Updates keep the activity "fresh" this long; past it `context.isStale` flips true and the
    /// Lock Screen shows "tap to refresh" next to the interactive `LiveActivityIntent` button.
    static let staleAfter: TimeInterval = 3 * 60

    func configureRelay(_ config: PushRelayConfig?) {
        relayConfig = config
    }

    func setPrimaryChannel(_ key: ChannelKey?) {
        primaryChannel = key
    }

    func setAppActive(_ isActive: Bool) {
        relay?.setForeground(isActive)
    }

    func start(cookID: UUID, title: String, startedAt: Date, state: CookActivityAttributes.ContentState) {
        let attributes = CookActivityAttributes(cookID: cookID, title: title, startedAt: startedAt)
        currentAttributes = attributes
        if let relayConfig {
            relay = PushRelayCoordinator(config: relayConfig, cookID: cookID)
            Diagnostics.log("LA relay enabled (\(relayConfig.apnsEnvironment))")
        } else {
            relay = nil
        }
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        Diagnostics.log("LA start cook=\(cookID) enabled=\(enabled) existing=\(Activity<CookActivityAttributes>.activities.count)")
        guard enabled else { return }
        reconcile(activeCookID: cookID)
        if let activityID {
            Diagnostics.log("LA adopted existing activity \(activityID)")
            observePushTokens(activityID)
            update(state, force: true)
            return
        }
        requestNewActivity(attributes: attributes, state: state)
    }

    private func requestNewActivity(attributes: CookActivityAttributes, state: CookActivityAttributes.ContentState) {
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(Self.staleAfter))
        do {
            let activity: Activity<CookActivityAttributes>
            do {
                activity = try Activity.request(attributes: attributes, content: content,
                                                pushType: relay == nil ? nil : .token)
            } catch where relay != nil {
                // e.g. a build without the push entitlement: keep the activity, drop the relay.
                Diagnostics.log("LA push-token request failed (\(error)); continuing without relay")
                relay = nil
                activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
            }
            activityID = activity.id
            Diagnostics.log("LA requested \(activity.id) state=\(activity.activityState)")
            observePushTokens(activity.id)
        } catch {
            Diagnostics.log("LA request failed: \(error)")
        }
        lastState = state
        lastUpdate = Date()
    }

    func update(_ state: CookActivityAttributes.ContentState, force: Bool) {
        relay?.update(state: state, channel: primaryChannel)
        // ActivityKit caps a single Live Activity at 8 hours. On long brisket/pork cooks,
        // seamlessly replace an expired activity when the app is active so the Lock Screen
        // keeps showing the cook with its original `startedAt` timer.
        if let currentAttributes, !state.isEnded {
            let live = activityID.flatMap { id in
                Activity<CookActivityAttributes>.activities.first { $0.id == id && $0.activityState == .active }
            }
            if live == nil, ActivityAuthorizationInfo().areActivitiesEnabled {
                if let oldID = activityID {
                    Diagnostics.log("LA replacing expired activity \(oldID)")
                    Task { await Self.dismiss(oldID) }
                    activityID = nil
                }
                requestNewActivity(attributes: currentAttributes, state: state)
                return
            }
        }

        guard let activityID else { return }
        // Always push when the very first real reading replaces an initial "--" placeholder,
        // and always push when `force` is true so `staleDate` is extended even on unchanged temps.
        let replacesInitialPlaceholder = lastState?.currentCelsius == nil && state.currentCelsius != nil
        if !force {
            guard state != lastState else { return }
            guard replacesInitialPlaceholder || Date().timeIntervalSince(lastUpdate) >= minimumInterval else { return }
        }
        lastState = state
        lastUpdate = Date()
        Task { await Self.push(activityID, state, end: false) }
    }

    func end(_ state: CookActivityAttributes.ContentState) {
        currentAttributes = nil
        tokenTask?.cancel()
        tokenTask = nil
        if let relay {
            self.relay = nil
            Task { await relay.end() }
        }
        guard let activityID else { return }
        Diagnostics.log("LA end \(activityID)")
        self.activityID = nil
        lastState = nil
        Task { await Self.push(activityID, state, end: true) }
    }

    func reconcile(activeCookID: UUID?) {
        for activity in Activity<CookActivityAttributes>.activities {
            if let activeCookID, activity.attributes.cookID == activeCookID, activity.activityState == .active {
                activityID = activity.id
            } else {
                let id = activity.id
                Diagnostics.log("LA reconcile: ending stray \(id) for cook \(activity.attributes.cookID) (active cook \(activeCookID?.uuidString ?? "none"))")
                Task { await Self.dismiss(id) }
            }
        }
    }

    /// Forwards the activity's push tokens (initial and rotated) to the relay.
    private func observePushTokens(_ id: String) {
        tokenTask?.cancel()
        guard relay != nil else { return }
        tokenTask = Task { [weak self] in
            await Self.forEachPushToken(of: id) { token in
                self?.relay?.pushTokenChanged(token)
            }
        }
    }

    private nonisolated static func forEachPushToken(of id: String, _ body: @escaping @MainActor (Data) -> Void) async {
        guard let activity = Activity<CookActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        if let token = activity.pushToken { await body(token) }
        for await token in activity.pushTokenUpdates {
            if Task.isCancelled { return }
            await body(token)
        }
    }

    // Activity isn't Sendable, so it's looked up off the main actor by id.
    private nonisolated static func push(_ id: String, _ state: CookActivityAttributes.ContentState, end: Bool) async {
        guard let activity = Activity<CookActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        if end {
            await activity.end(.init(state: state, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(30 * 60)))
        } else {
            await activity.update(.init(state: state, staleDate: Date().addingTimeInterval(staleAfter)))
        }
    }

    private nonisolated static func dismiss(_ id: String) async {
        guard let activity = Activity<CookActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.end(nil, dismissalPolicy: .immediate)
    }
}

/// Records calls instead of talking to ActivityKit (tests; Live Activities disabled).
@MainActor
final class NoLiveActivityController: LiveActivityControlling {
    private(set) var started: [UUID] = []
    private(set) var states: [CookActivityAttributes.ContentState] = []
    private(set) var reconciled: [UUID?] = []
    func start(cookID: UUID, title: String, startedAt: Date, state: CookActivityAttributes.ContentState) {
        started.append(cookID)
        states.append(state)
    }
    func update(_ state: CookActivityAttributes.ContentState, force: Bool) { states.append(state) }
    func end(_ state: CookActivityAttributes.ContentState) { states.append(state) }
    func reconcile(activeCookID: UUID?) { reconciled.append(activeCookID) }
}
