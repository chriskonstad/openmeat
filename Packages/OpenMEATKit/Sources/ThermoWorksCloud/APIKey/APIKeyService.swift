import Foundation
import Synchronization

/// Read-only client for the official ThermoWorks Cloud Integrations API.
/// Docs: https://cloud.thermoworks.com/api/docs/
///
/// Personal API keys are created in the web app under Account → Integrations and sent as
/// `Authorization: Bearer <key>`. Keys are read-only and key-scoped: `GET /v1/devices` returns
/// every visible device with all of its channels in one request, so polling is a single call
/// (conditional on `ETag`; unchanged data answers `304 Not Modified`).
///
/// This replaced password sign-in after ThermoWorks began enforcing Firebase App Check on the
/// password grant, which rejects non-SDK clients with HTTP 401 before credentials are checked.
public final class APIKeyThermoWorksService: ThermoWorksService {
    /// Production US endpoint. ThermoWorks documents per-region bases; override for other regions.
    public static let defaultBaseURL = URL(string: "https://api.cloud.thermoworks.com")!

    private struct State: Sendable {
        var devices: [APIKeyDevice] = []
        var etag: String?
    }

    private let apiKey: String
    private let baseURL: URL
    private let account: APIKeyAccount
    private let http: any HTTPClient
    private let state = Mutex(State())

    public var recommendedPollSeconds: Int { account.recommendedPollSeconds }

    public init(
        apiKey: String,
        account: APIKeyAccount,
        baseURL: URL = defaultBaseURL,
        http: any HTTPClient = URLSessionHTTPClient()
    ) {
        self.apiKey = apiKey
        self.account = account
        self.baseURL = baseURL
        self.http = http
    }

    /// Validates the key against `GET /v1/me` and returns a ready service plus the key details.
    public static func connect(
        apiKey: String,
        baseURL: URL = defaultBaseURL,
        http: any HTTPClient = URLSessionHTTPClient()
    ) async throws -> (service: APIKeyThermoWorksService, account: APIKeyAccount) {
        let probe = APIKeyThermoWorksService(apiKey: apiKey, account: APIKeyAccount(), baseURL: baseURL, http: http)
        let account: APIKeyAccount = try await probe.get(path: "v1/me")
        return (APIKeyThermoWorksService(apiKey: apiKey, account: account, baseURL: baseURL, http: http), account)
    }

    // MARK: ThermoWorksService

    public func currentUser() async throws -> TWUser {
        TWUser(uid: account.accountID ?? account.keyID ?? "api-key",
               accountID: account.accountID,
               displayName: account.keyName)
    }

    public func devices() async throws -> [TWDevice] {
        try await latestDevices().map { $0.makeDevice() }
    }

    public func channels(forDevice serial: String) async throws -> [TWChannel] {
        let devices = try await latestDevices()
        guard let device = devices.first(where: { $0.serialOrID == serial }) else {
            throw ThermoWorksError.notFound("Device \(serial)")
        }
        return device.makeChannels().sorted {
            $0.ref.number.localizedStandardCompare($1.ref.number) == .orderedAscending
        }
    }

    public func channels(_ refs: [TWChannelRef]) async throws -> [TWChannel] {
        guard !refs.isEmpty else { return [] }
        let wanted = Set(refs.map { "\($0.deviceSerial)\n\($0.number)" })
        let devices = try await latestDevices()
        return devices.flatMap { device in
            device.makeChannels().filter { wanted.contains("\($0.ref.deviceSerial)\n\($0.ref.number)") }
        }
    }

    // MARK: Requests

    /// One conditional `GET /v1/devices`, reusing the cached snapshot on `304 Not Modified`.
    private func latestDevices() async throws -> [APIKeyDevice] {
        let etag = state.withLock { $0.etag }
        let request = try authorized("GET", path: "v1/devices", etag: etag)
        let (data, response) = try await http.send(request)
        switch response.statusCode {
        case 200:
            let envelope: APIKeyDevicesResponse
            do {
                envelope = try JSONDecoder().decode(APIKeyDevicesResponse.self, from: data)
            } catch {
                throw ThermoWorksError.decoding(String(describing: error))
            }
            let etag = response.value(forHTTPHeaderField: "ETag")
            state.withLock {
                $0.devices = envelope.devices
                $0.etag = etag
            }
            return envelope.devices
        case 304:
            return state.withLock { $0.devices }
        default:
            throw mapError(status: response.statusCode, data: data, response: response)
        }
    }

    private func get<T: Decodable>(path: String) async throws -> T {
        let (data, response) = try await http.send(authorized("GET", path: path))
        guard (200..<300).contains(response.statusCode) else {
            throw mapError(status: response.statusCode, data: data, response: response)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ThermoWorksError.decoding(String(describing: error))
        }
    }

    private func authorized(_ method: String, path: String, etag: String? = nil) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Never in the URL: keys in query strings are rejected and should be revoked.
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        return request
    }

    private func mapError(status: Int, data: Data, response: HTTPURLResponse) -> ThermoWorksError {
        if status == 429 {
            return .rateLimited(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        }
        if status == 401 || status == 403,
           let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data) {
            switch envelope.error.code {
            case "invalid_api_key", "expired_api_key", "insufficient_scope":
                return .invalidAPIKey(envelope.error.message)
            case "rate_limited":
                return .rateLimited(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
            default:
                break
            }
        }
        return .http(status: status, body: String(decoding: data, as: UTF8.self))
    }
}

/// `{error: {code, message}}` envelope used by the Integrations API.
struct APIErrorEnvelope: Decodable {
    struct Body: Decodable {
        let code: String
        let message: String
    }
    let error: Body
}
