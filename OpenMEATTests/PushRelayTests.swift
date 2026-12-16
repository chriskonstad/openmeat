import CookCore
import Foundation
import Testing
@testable import OpenMEAT

/// Fake relay: records requests and answers like `relay/src/index.ts`.
private final class FakeRelay: @unchecked Sendable {
    struct Call {
        var method: String
        var path: String
        var auth: String?
        var body: [String: Any]
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    var putStatus = 200

    var calls: [Call] { lock.withLock { _calls } }

    func handle(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let call = Call(method: request.httpMethod ?? "GET", path: request.url?.path() ?? "",
                        auth: request.value(forHTTPHeaderField: "Authorization"), body: body)
        let status: Int = lock.withLock {
            _calls.append(call)
            switch call.method {
            case "POST": return 201
            case "PUT": return putStatus
            default: return 204
            }
        }
        let data = status == 201
            ? try! JSONSerialization.data(withJSONObject: ["id": "r\(calls.count)", "secret": "s\(calls.count)"])
            : Data("{}".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }
}

@MainActor
@Suite("Push relay coordinator", .serialized)
struct PushRelayCoordinatorTests {
    let meat = ChannelKey(deviceSerial: "RFX-GW", channel: "0")
    let config = PushRelayConfig(baseURL: URL(string: "https://relay.test")!, thermoworksAPIKey: "twk_test",
                                 bundleID: "org.openmeat.OpenMEAT", apnsEnvironment: "development")

    private func defaults() -> UserDefaults {
        let name = "PushRelayTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func state(eta: Date? = nil, celsius: Double = 70) -> CookActivityAttributes.ContentState {
        .init(probeLabel: "Brisket", currentCelsius: celsius, targetCelsius: 95, startCelsius: 5, eta: eta,
              targetReachedAt: nil, status: nil, unit: "F", updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func settle(_ relay: FakeRelay, count: Int) async {
        for _ in 0..<200 where relay.calls.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Let any trailing tasks run so "no extra call" assertions are meaningful.
        try? await Task.sleep(for: .milliseconds(20))
    }

    private func make(_ relay: FakeRelay, cookID: UUID = UUID(), defaults: UserDefaults, now: @escaping () -> Date = Date.init) -> PushRelayCoordinator {
        PushRelayCoordinator(config: config, cookID: cookID, defaults: defaults, now: now) { request in
            relay.handle(request)
        }
    }

    @Test func registersOnceTokenChannelAndStateAreKnown() async throws {
        let relay = FakeRelay()
        let coordinator = make(relay, defaults: defaults())
        coordinator.update(state: state(), channel: meat)
        await settle(relay, count: 1)
        #expect(relay.calls.isEmpty) // no token yet

        coordinator.pushTokenChanged(Data([0xAB, 0xCD]))
        await settle(relay, count: 1)
        let post = try #require(relay.calls.first)
        #expect(post.method == "POST")
        #expect(post.path == "/v1/activities")
        #expect(post.body["pushToken"] as? String == "abcd")
        #expect(post.body["thermoworksApiKey"] as? String == "twk_test")
        #expect(post.body["apnsEnvironment"] as? String == "development")
        #expect((post.body["channel"] as? [String: String]) == ["deviceSerial": "RFX-GW", "number": "0"])
        let sentState = try #require(post.body["state"] as? [String: Any])
        // ActivityKit's encoding: dates as seconds since 2001.
        #expect(sentState["updatedAt"] as? Double == Date(timeIntervalSince1970: 1_800_000_000).timeIntervalSinceReferenceDate)
        #expect(post.body["pollSeconds"] as? Int == PushRelayCoordinator.foregroundPollSeconds)
        #expect(coordinator.registration?.id == "r1")
    }

    @Test func sendsStateOnlyWhenTheETAMovesOrPeriodically() async throws {
        let relay = FakeRelay()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinator = make(relay, defaults: defaults(), now: { now })
        let eta = now.addingTimeInterval(3600)
        coordinator.pushTokenChanged(Data([1]))
        coordinator.update(state: state(eta: eta), channel: meat)
        await settle(relay, count: 1)
        #expect(relay.calls.count == 1)

        // Temperature-only change: the relay tracks temperature itself.
        coordinator.update(state: state(eta: eta.addingTimeInterval(30), celsius: 71), channel: meat)
        await settle(relay, count: 2)
        #expect(relay.calls.count == 1)

        // ETA moved by 5 minutes → PUT with bearer secret.
        coordinator.update(state: state(eta: eta.addingTimeInterval(300)), channel: meat)
        await settle(relay, count: 2)
        let put = try #require(relay.calls.last)
        #expect(put.method == "PUT")
        #expect(put.path == "/v1/activities/r1")
        #expect(put.auth == "Bearer s1")
        #expect(put.body["state"] != nil)
        #expect(put.body["pushToken"] == nil)

        // Periodic refresh even without changes.
        now = now.addingTimeInterval(PushRelayCoordinator.stateRefreshInterval)
        coordinator.update(state: state(eta: eta.addingTimeInterval(300)), channel: meat)
        await settle(relay, count: 3)
        #expect(relay.calls.count == 3)
    }

    @Test func rotatedTokenIsSentAndForegroundChangesCadence() async throws {
        let relay = FakeRelay()
        let coordinator = make(relay, defaults: defaults())
        coordinator.pushTokenChanged(Data([1]))
        coordinator.update(state: state(), channel: meat)
        await settle(relay, count: 1)

        coordinator.pushTokenChanged(Data([2]))
        await settle(relay, count: 2)
        #expect(relay.calls.last?.body["pushToken"] as? String == "02")

        coordinator.setForeground(false)
        await settle(relay, count: 3)
        #expect(relay.calls.last?.body["pollSeconds"] as? Int == PushRelayCoordinator.backgroundPollSeconds)
    }

    @Test func reRegistersWhenTheRelayForgotUs() async throws {
        let relay = FakeRelay()
        let coordinator = make(relay, defaults: defaults())
        coordinator.pushTokenChanged(Data([1]))
        coordinator.update(state: state(), channel: meat)
        await settle(relay, count: 1)
        relay.putStatus = 404
        coordinator.pushTokenChanged(Data([2]))
        await settle(relay, count: 3)
        #expect(relay.calls.map(\.method) == ["POST", "PUT", "POST"])
        #expect(coordinator.registration?.id == "r3")
    }

    @Test func endDeletesAndSurvivesRelaunchForTheSameCook() async throws {
        let relay = FakeRelay()
        let store = defaults()
        let cookID = UUID()
        let first = make(relay, cookID: cookID, defaults: store)
        first.pushTokenChanged(Data([1]))
        first.update(state: state(), channel: meat)
        await settle(relay, count: 1)

        // Relaunch: same cook adopts the registration instead of registering again.
        let second = make(relay, cookID: cookID, defaults: store)
        #expect(second.registration?.id == "r1")

        await second.end()
        #expect(relay.calls.last?.method == "DELETE")
        #expect(relay.calls.last?.auth == "Bearer s1")
        #expect(make(relay, cookID: cookID, defaults: store).registration == nil)
    }

    @Test func aDifferentCookCleansUpTheOldRegistration() async throws {
        let relay = FakeRelay()
        let store = defaults()
        let old = make(relay, defaults: store)
        old.pushTokenChanged(Data([1]))
        old.update(state: state(), channel: meat)
        await settle(relay, count: 1)

        let next = make(relay, defaults: store)
        await settle(relay, count: 2)
        #expect(next.registration == nil)
        #expect(relay.calls.last?.method == "DELETE")
    }
}

@Suite("Push relay settings")
struct PushRelaySettingsTests {
    @Test @MainActor func onlyHTTPSOrLocalhostURLsAreAccepted() {
        let name = "PushRelaySettings-\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: name)!)
        #expect(settings.pushRelayBaseURL == nil)
        settings.pushRelayURL = " https://relay.example.workers.dev "
        #expect(settings.pushRelayBaseURL?.host() == "relay.example.workers.dev")
        settings.pushRelayURL = "http://relay.example.com"
        #expect(settings.pushRelayBaseURL == nil)
        settings.pushRelayURL = "http://localhost:8787"
        #expect(settings.pushRelayBaseURL != nil)
        UserDefaults().removePersistentDomain(forName: name)
    }

    @Test func simulatorBuildsDefaultToProductionWithoutAProfile() {
        #expect(PushRelayConfig.currentAPNsEnvironment(bundle: Bundle(for: BundleToken.self)) == "production")
    }
}

private final class BundleToken {}
