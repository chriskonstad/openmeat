import Foundation
import Synchronization
import Testing
import ThermoWorksMock
@testable import ThermoWorksCloud

@Suite("Integrations API key client")
struct APIKeyServiceTests {
    private func stub() -> StubHTTPClient {
        let stub = StubHTTPClient()
        stub.on("GET", "/v1/me", .fixture("api_me"))
        stub.on("GET", "/v1/devices", .fixture("api_devices", headers: ["ETag": "W/\"test-etag\""]))
        return stub
    }

    private func connect(_ stub: StubHTTPClient) async throws -> APIKeyThermoWorksService {
        try await APIKeyThermoWorksService.connect(apiKey: "twk_test", http: stub).service
    }

    @Test func connectValidatesKeyWithBearerAuth() async throws {
        let stub = stub()
        let (_, account) = try await APIKeyThermoWorksService.connect(apiKey: "twk_test", http: stub)

        #expect(account.accountID == "test-account-id")
        #expect(account.keyName == "OpenMEAT")
        #expect(account.scopes == ["read:devices"])
        #expect(account.apiTier == "free")
        #expect(account.recommendedPollSeconds == 60)

        let request = try #require(stub.requests(matching: "/v1/me").first)
        let authorization = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(authorization.hasPrefix("Bearer "))
        #expect(request.url?.query() == nil) // keys must never travel in the URL
    }

    @Test func rejectedKeyMapsToInvalidAPIKey() async throws {
        let stub = StubHTTPClient()
        stub.on("GET", "/v1/me", .json(#"{"error":{"code":"invalid_api_key","message":"bad"}}"#, status: 401))
        await #expect(throws: ThermoWorksError.invalidAPIKey("bad")) {
            try await APIKeyThermoWorksService.connect(apiKey: "twk_bad", http: stub)
        }
    }

    @Test func expiredKeyMapsToInvalidAPIKey() async throws {
        let stub = StubHTTPClient()
        stub.on("GET", "/v1/me", .json(#"{"error":{"code":"expired_api_key","message":"rotated"}}"#, status: 401))
        await #expect(throws: ThermoWorksError.invalidAPIKey("rotated")) {
            try await APIKeyThermoWorksService.connect(apiKey: "twk_old", http: stub)
        }
    }

    @Test func rateLimitedCarriesRetryAfter() async throws {
        let stub = StubHTTPClient()
        stub.on("GET", "/v1/me",
                .json(#"{"error":{"code":"rate_limited","message":"slow"}}"#, status: 429, headers: ["Retry-After": "45"]))
        await #expect(throws: ThermoWorksError.rateLimited(retryAfter: 45)) {
            try await APIKeyThermoWorksService.connect(apiKey: "twk_test", http: stub)
        }
    }

    @Test func devicesMapGatewayAndMeat() async throws {
        let service = try await connect(stub())
        let devices = try await service.devices().sorted { $0.serial < $1.serial }

        #expect(devices.map(\.serial) == ["RFX-GW-1", "RFX-MEAT-1"])
        let gateway = devices[0]
        #expect(gateway.label == "Gateway")
        #expect(gateway.type == "rfx")
        #expect(gateway.model == "rfx gateway")
        #expect(gateway.isGateway)
        #expect(gateway.battery == 82)
        #expect(gateway.signalStrength == -41) // Wi-Fi, no gateway hop of its own
        #expect(gateway.transmitInterval == 30)

        let meat = devices[1]
        #expect(meat.model == "rfx meat")
        #expect(meat.isRFX)
        #expect(!meat.isGateway)
        #expect(meat.signalStrength == -66) // gateway RSSI wins over Wi-Fi
        #expect(meat.lastSeen == FirestoreTimestamp.parse("2026-11-04T14:12:10.000Z"))
    }

    @Test func channelsUseNumbersAndParseReadings() async throws {
        let service = try await connect(stub())
        let channels = try await service.channels(forDevice: "RFX-MEAT-1")

        #expect(channels.map(\.ref.number) == ["0", "1", "2"])
        let core = try #require(channels.first { $0.isComputed })
        #expect(core.type == "computed")
        #expect(core.value == 151.3)
        #expect(core.units == "F")
        #expect(core.lastTelemetrySaved == FirestoreTimestamp.parse("2026-11-04T14:11:50.000Z"))

        let tip = try #require(channels.first { $0.ref.number == "1" })
        #expect(tip.label == "Tip")
        #expect(tip.isProbeSensor)
        // Unset labels arrive as "" and map to nil, like the Firestore client.
        #expect(channels.first { $0.ref.number == "2" }?.label == nil)

        let ambient = try #require(await service.channels(forDevice: "RFX-GW-1").first)
        #expect(ambient.label == nil)
        #expect(ambient.type == "Pro-Series")
        #expect(ambient.alarmHigh == nil)
    }

    @Test func unknownDeviceIsNotFound() async throws {
        let service = try await connect(stub())
        await #expect(throws: ThermoWorksError.notFound("Device NOPE")) {
            try await service.channels(forDevice: "NOPE")
        }
    }

    @Test func channelsFilterToRequestedRefs() async throws {
        let service = try await connect(stub())
        let found = try await service.channels([
            TWChannelRef(deviceSerial: "RFX-MEAT-1", number: "0"),
            TWChannelRef(deviceSerial: "RFX-GW-1", number: "1"),
        ])
        #expect(Set(found.map(\.ref)) == Set([
            TWChannelRef(deviceSerial: "RFX-MEAT-1", number: "0"),
            TWChannelRef(deviceSerial: "RFX-GW-1", number: "1"),
        ]))
        #expect(try await service.channels([]).isEmpty)
    }

    @Test func etag304ReusesCachedSnapshot() async throws {
        let stub = StubHTTPClient()
        stub.on("GET", "/v1/me", .fixture("api_me"))
        stub.on("GET", "/v1/devices",
                .fixture("api_devices", headers: ["ETag": "W/\"test-etag\""]),
                .json("", status: 304))
        let service = try await connect(stub)

        let first = try await service.devices()
        #expect(first.count == 2)
        let second = try await service.devices()
        #expect(second == first)

        let polls = stub.requests(matching: "/v1/devices")
        #expect(polls.count == 2)
        #expect(polls[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(polls[1].value(forHTTPHeaderField: "If-None-Match") == "W/\"test-etag\"")
    }

    @Test func currentUserMapsAccount() async throws {
        let service = try await connect(stub())
        let user = try await service.currentUser()
        #expect(user.uid == "test-account-id")
        #expect(user.accountID == "test-account-id")
        #expect(user.displayName == "OpenMEAT")
    }

    @Test func minimumPollSecondsUsesRateLimitsWithHeadroom() {
        let free = APIKeyAccount(perMinute: 4, perDay: 3000, recommendedPollSeconds: 60)
        #expect(free.minimumPollSeconds == 20)

        let paid = APIKeyAccount(perMinute: 60, perDay: 50_000, recommendedPollSeconds: 60)
        #expect(paid.minimumPollSeconds == 15)

        let unknown = APIKeyAccount(recommendedPollSeconds: 60)
        #expect(unknown.minimumPollSeconds == 60)
    }

    @Test func devicesWithChannelsAndPollEachUseOneRequest() async throws {
        let stub = stub()
        let service = try await connect(stub)

        let discovered = try await service.devicesWithChannels()
        #expect(discovered.count == 2)
        #expect(stub.requests(matching: "/v1/devices").count == 1)
        #expect(stub.requests(matching: "/v1/devices").first?.cachePolicy == .reloadIgnoringLocalCacheData)

        let polled = try await service.poll(
            channels: [TWChannelRef(deviceSerial: "RFX-MEAT-1", number: "0")],
            includeDevices: true
        )
        #expect(polled.channels.count == 1)
        #expect(polled.devices?.count == 2)
        #expect(stub.requests(matching: "/v1/devices").count == 2)
    }

    @Test func rateLimitCooldownRespectsRetryAfterBeforeHittingNetworkAgain() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let stub = StubHTTPClient()
        stub.on("GET", "/v1/me", .fixture("api_me"))
        stub.on("GET", "/v1/devices",
                .json(#"{"error":{"code":"rate_limited","message":"slow down"}}"#, status: 429, headers: ["Retry-After": "30"]),
                .fixture("api_devices"))
        let (service, _) = try await APIKeyThermoWorksService.connect(apiKey: "twk_test", http: stub, now: { clock.withLock { $0 } })

        await #expect(throws: ThermoWorksError.rateLimited(retryAfter: 30)) {
            _ = try await service.devices()
        }
        #expect(stub.requests(matching: "/v1/devices").count == 1)

        // 10s later: still inside local cooldown, no extra HTTP request sent.
        clock.withLock { $0 = $0.addingTimeInterval(10) }
        await #expect(throws: ThermoWorksError.rateLimited(retryAfter: 20)) {
            _ = try await service.devices()
        }
        #expect(stub.requests(matching: "/v1/devices").count == 1)

        // After Retry-After elapses: resumes polling normally.
        clock.withLock { $0 = $0.addingTimeInterval(25) }
        let recovered = try await service.devices()
        #expect(recovered.count == 2)
        #expect(stub.requests(matching: "/v1/devices").count == 2)
    }
}
