import CookSession
import Foundation
import Testing
import ThermoWorksCloud

/// Hits the real ThermoWorks Cloud Integrations API. Skipped unless an API key is in the environment:
///
///     THERMOWORKS_API_KEY=twk_… swift test --filter LiveCloudSmokeTests
///
/// Create a read-only key in ThermoWorks Cloud → Account → Integrations.
/// Read-only. Never runs in CI by default.
enum LiveCredentials {
    static var apiKey: String? {
        let env = ProcessInfo.processInfo.environment
        guard let apiKey = env["THERMOWORKS_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else { return nil }
        return apiKey
    }
}

@Suite("Live cloud smoke test", .enabled(if: LiveCredentials.apiKey != nil, "set THERMOWORKS_API_KEY"))
struct LiveCloudSmokeTests {

    @Test func connectAndReadChannels() async throws {
        let apiKey = try #require(LiveCredentials.apiKey)
        let (service, account) = try await APIKeyThermoWorksService.connect(apiKey: apiKey)
        #expect(account.recommendedPollSeconds > 0)
        let user = try await service.currentUser()
        #expect(user.accountID != nil)

        let devices = try await ProbeDiscovery.discover(using: service)
        for device in devices {
            print("[smoke] \(device.device.type ?? "?") \(device.device.serial) \(device.device.label ?? ""): "
                + device.channels.map { "#\($0.ref.number) \($0.type ?? "?")/\($0.label ?? "?")=\($0.value ?? .nan)\($0.units ?? "")" }
                .joined(separator: ", "))
        }
        if let first = devices.first(where: { !$0.channels.isEmpty }) {
            let polled = try await service.channels(first.channels.map(\.ref))
            #expect(polled.count == first.channels.count)
        }
    }
}
