import CookCore
import Foundation

/// Where and as whom to register with the optional push relay (`relay/` in the repo).
struct PushRelayConfig: Equatable {
    var baseURL: URL
    var thermoworksAPIKey: String
    var bundleID: String
    var apnsEnvironment: String

    /// The APNs environment this build's push tokens belong to. Development-signed builds embed a
    /// provisioning profile with `aps-environment = development`; App Store / TestFlight builds
    /// have no embedded profile and use production.
    static func currentAPNsEnvironment(bundle: Bundle = .main) -> String {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              let plistData = String(text[start.lowerBound..<end.upperBound]).data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let env = entitlements["aps-environment"] as? String
        else { return "production" }
        return env
    }
}

/// Talks to the relay and keeps one registration per cook in sync with the Live Activity:
/// registers when a push token and a primary probe are known, sends the app's fresher state
/// (the relay can't run the estimator, so ETA comes from here), and deletes it when the cook ends.
@MainActor
final class PushRelayCoordinator {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    struct Registration: Codable, Equatable {
        var cookID: UUID
        var id: String
        var secret: String
        var channel: ChannelKey
    }

    private let config: PushRelayConfig
    private let cookID: UUID
    private let send: Send
    private let defaults: UserDefaults
    private let now: () -> Date

    private var pushToken: String?
    private var channel: ChannelKey?
    private var state: CookActivityAttributes.ContentState?
    private(set) var registration: Registration?
    private var lastSentState: CookActivityAttributes.ContentState?
    private var lastSentAt: Date = .distantPast
    private var foreground = true
    private var inFlight = false
    /// The relay hasn't seen the current push token yet.
    private var tokenDirty = false
    private var ended = false

    /// Relay poll cadence. While the app is open it polls ThermoWorks itself, so the relay slows
    /// down to leave room under the key's rate limit (free keys: 4 requests/min).
    static let foregroundPollSeconds = 60
    static let backgroundPollSeconds = 30
    /// Re-send state at least this often, and whenever the ETA moves by more than `etaTolerance`.
    static let stateRefreshInterval: TimeInterval = 5 * 60
    static let etaTolerance: TimeInterval = 60

    private static let storageKey = "pushRelay.registration"

    init(config: PushRelayConfig, cookID: UUID, defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         send: @escaping Send = { request in
             let (data, response) = try await URLSession.shared.data(for: request)
             return (data, response as! HTTPURLResponse)
         }) {
        self.config = config
        self.cookID = cookID
        self.send = send
        self.defaults = defaults
        self.now = now
        // Adopt the registration from before a relaunch if it belongs to this cook.
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(Registration.self, from: data) {
            if saved.cookID == cookID {
                registration = saved
                channel = saved.channel
            } else {
                Task { [send, config] in await Self.delete(saved, config: config, send: send) }
                defaults.removeObject(forKey: Self.storageKey)
            }
        }
    }

    // MARK: Inputs

    func pushTokenChanged(_ token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        guard hex != pushToken else { return }
        pushToken = hex
        tokenDirty = true
        Diagnostics.log("Relay push token updated")
        Task { await sync() }
    }

    func update(state: CookActivityAttributes.ContentState, channel: ChannelKey?) {
        self.state = state
        if let channel, channel != self.channel {
            self.channel = channel
            Task { await reregisterForNewChannel() }
            return
        }
        Task { await sync() }
    }

    func setForeground(_ isForeground: Bool) {
        guard isForeground != foreground else { return }
        foreground = isForeground
        guard let registration else { return }
        Task { _ = await put(registration, body: ["pollSeconds": pollSeconds]) }
    }

    func end() async {
        ended = true
        guard let registration else { return }
        self.registration = nil
        defaults.removeObject(forKey: Self.storageKey)
        await Self.delete(registration, config: config, send: send)
    }

    // MARK: Sync

    private var pollSeconds: Int { foreground ? Self.foregroundPollSeconds : Self.backgroundPollSeconds }

    private func sync() async {
        guard !ended, !inFlight, let pushToken, let state, let channel else { return }
        inFlight = true
        defer { inFlight = false }

        guard let registration else {
            await register(token: pushToken, state: state, channel: channel)
            return
        }
        var body: [String: Any] = [:]
        let sendsToken = tokenDirty
        if sendsToken { body["pushToken"] = pushToken }
        if shouldSendState(state), let encoded = Self.jsonObject(state) { body["state"] = encoded }
        guard !body.isEmpty else { return }
        body["pollSeconds"] = pollSeconds
        let status = await put(registration, body: body)
        if status == 200 {
            if sendsToken, self.pushToken == pushToken { tokenDirty = false }
            if body["state"] != nil { markSent(state) }
        } else if status == 404 || status == 401 {
            // The relay forgot us (expired, token rejected, redeployed): start over.
            forget()
            await register(token: pushToken, state: state, channel: channel)
        }
    }

    private func shouldSendState(_ state: CookActivityAttributes.ContentState) -> Bool {
        guard let last = lastSentState else { return true }
        if now().timeIntervalSince(lastSentAt) >= Self.stateRefreshInterval { return true }
        if last.targetCelsius != state.targetCelsius || last.probeLabel != state.probeLabel
            || last.unit != state.unit || last.status != state.status
            || last.targetReachedAt != state.targetReachedAt || last.isEnded != state.isEnded {
            return true
        }
        switch (last.eta, state.eta) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a.timeIntervalSince(b)) > Self.etaTolerance
        default: return true
        }
    }

    private func markSent(_ state: CookActivityAttributes.ContentState) {
        lastSentState = state
        lastSentAt = now()
    }

    private func reregisterForNewChannel() async {
        if let registration {
            forget()
            await Self.delete(registration, config: config, send: send)
        }
        await sync()
    }

    private func forget() {
        registration = nil
        lastSentState = nil
        defaults.removeObject(forKey: Self.storageKey)
    }

    private func register(token: String, state: CookActivityAttributes.ContentState, channel: ChannelKey) async {
        guard let encodedState = Self.jsonObject(state) else { return }
        let body: [String: Any] = [
            "pushToken": token,
            "apnsEnvironment": config.apnsEnvironment,
            "thermoworksApiKey": config.thermoworksAPIKey,
            "channel": ["deviceSerial": channel.deviceSerial, "number": channel.channel],
            "bundleID": config.bundleID,
            "state": encodedState,
            "pollSeconds": pollSeconds,
        ]
        var request = URLRequest(url: config.baseURL.appending(path: "v1/activities"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await send(request)
            guard response.statusCode == 201,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = json["id"] as? String, let secret = json["secret"] as? String else {
                let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                Diagnostics.log("Relay register failed: HTTP \(response.statusCode) \(reason ?? "")")
                return
            }
            guard !ended else {
                await Self.delete(Registration(cookID: cookID, id: id, secret: secret, channel: channel), config: config, send: send)
                return
            }
            let registration = Registration(cookID: cookID, id: id, secret: secret, channel: channel)
            self.registration = registration
            if let data = try? JSONEncoder().encode(registration) {
                defaults.set(data, forKey: Self.storageKey)
            }
            markSent(state)
            if pushToken == token { tokenDirty = false }
            Diagnostics.log("Relay registered \(id)")
        } catch {
            Diagnostics.log("Relay register error: \(error.localizedDescription)")
        }
    }

    private func put(_ registration: Registration, body: [String: Any]) async -> Int? {
        var request = URLRequest(url: config.baseURL.appending(path: "v1/activities/\(registration.id)"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(registration.secret)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (_, response) = try await send(request)
            if response.statusCode != 200 { Diagnostics.log("Relay update: HTTP \(response.statusCode)") }
            return response.statusCode
        } catch {
            Diagnostics.log("Relay update error: \(error.localizedDescription)")
            return nil
        }
    }

    private static func delete(_ registration: Registration, config: PushRelayConfig, send: Send) async {
        var request = URLRequest(url: config.baseURL.appending(path: "v1/activities/\(registration.id)"))
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(registration.secret)", forHTTPHeaderField: "Authorization")
        _ = try? await send(request)
    }

    /// Encoded exactly as ActivityKit decodes push content-state (default `JSONEncoder`, so dates
    /// are seconds since 2001-01-01).
    static func jsonObject(_ state: CookActivityAttributes.ContentState) -> Any? {
        guard let data = try? JSONEncoder().encode(state) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}
