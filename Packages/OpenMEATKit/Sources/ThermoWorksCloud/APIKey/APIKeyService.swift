import Foundation

/// Read-only client for the official ThermoWorks Cloud Integrations API.
/// Docs: https://cloud.thermoworks.com/api/docs/
///
/// Personal API keys are created in the web app under Account → Integrations and sent as
/// `Authorization: Bearer <key>`. Keys are read-only and key-scoped: `GET /v1/devices` returns
/// every visible device with all of its channels in one request, so discovery and polling are each
/// a single call (conditional on `ETag`; unchanged data answers `304 Not Modified`).
///
/// Concurrent callers coalesce onto the in-flight `/v1/devices` request, and `429 Retry-After`
/// windows are respected locally so callers don't extend rate-limit penalties.
public final class APIKeyThermoWorksService: ThermoWorksService {
    /// Production US endpoint. ThermoWorks documents per-region bases; override for other regions.
    public static let defaultBaseURL = URL(string: "https://api.cloud.thermoworks.com")!

    private let apiKey: String
    private let baseURL: URL
    public let account: APIKeyAccount
    private let http: any HTTPClient
    private let now: @Sendable () -> Date
    private let coordinator = FetchCoordinator()

    public var recommendedPollSeconds: Int { account.recommendedPollSeconds }
    public var minimumPollSeconds: Int { account.minimumPollSeconds }

    public init(
        apiKey: String,
        account: APIKeyAccount,
        baseURL: URL = defaultBaseURL,
        http: any HTTPClient = URLSessionHTTPClient(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.apiKey = apiKey
        self.account = account
        self.baseURL = baseURL
        self.http = http
        self.now = now
    }

    /// Validates the key against `GET /v1/me` and returns a ready service plus the key details.
    public static func connect(
        apiKey: String,
        baseURL: URL = defaultBaseURL,
        http: any HTTPClient = URLSessionHTTPClient(),
        now: @escaping @Sendable () -> Date = Date.init
    ) async throws -> (service: APIKeyThermoWorksService, account: APIKeyAccount) {
        let probe = APIKeyThermoWorksService(apiKey: apiKey, account: APIKeyAccount(), baseURL: baseURL, http: http, now: now)
        let account: APIKeyAccount = try await probe.get(path: "v1/me")
        return (APIKeyThermoWorksService(apiKey: apiKey, account: account, baseURL: baseURL, http: http, now: now), account)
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
        return Self.sortedChannels(of: device)
    }

    public func channels(_ refs: [TWChannelRef]) async throws -> [TWChannel] {
        guard !refs.isEmpty else { return [] }
        let wanted = Set(refs.map { "\($0.deviceSerial)\n\($0.number)" })
        let devices = try await latestDevices()
        return devices.flatMap { device in
            device.makeChannels().filter { wanted.contains("\($0.ref.deviceSerial)\n\($0.ref.number)") }
        }
    }

    /// Single `GET /v1/devices` request for all devices and all channels (instead of `1 + N` calls).
    public func devicesWithChannels() async throws -> [TWDeviceWithChannels] {
        let devices = try await latestDevices()
        return devices.map { device in
            TWDeviceWithChannels(device: device.makeDevice(), channels: Self.sortedChannels(of: device))
        }
    }

    /// Single `GET /v1/devices` request returning both the polled channels and fresh device health.
    public func poll(channels refs: [TWChannelRef], includeDevices: Bool) async throws -> TWPolledSnapshot {
        guard !refs.isEmpty || includeDevices else {
            return TWPolledSnapshot(channels: [], devices: nil)
        }
        let wanted = Set(refs.map { "\($0.deviceSerial)\n\($0.number)" })
        let devices = try await latestDevices()
        let filteredChannels = refs.isEmpty ? [] : devices.flatMap { device in
            device.makeChannels().filter { wanted.contains("\($0.ref.deviceSerial)\n\($0.ref.number)") }
        }
        return TWPolledSnapshot(channels: filteredChannels, devices: devices.map { $0.makeDevice() })
    }

    private static func sortedChannels(of device: APIKeyDevice) -> [TWChannel] {
        device.makeChannels().sorted {
            $0.ref.number.localizedStandardCompare($1.ref.number) == .orderedAscending
        }
    }

    // MARK: Requests

    /// One conditional `GET /v1/devices`, coalescing concurrent callers and reusing the cached
    /// snapshot on `304 Not Modified`.
    private func latestDevices() async throws -> [APIKeyDevice] {
        try await coordinator.fetch(now: now()) { [http, baseURL, apiKey, now] etag in
            let request = Self.makeRequest("GET", baseURL: baseURL, path: "v1/devices", apiKey: apiKey, etag: etag)
            let (data, response) = try await http.send(request)
            switch response.statusCode {
            case 200:
                let envelope: APIKeyDevicesResponse
                do {
                    envelope = try JSONDecoder().decode(APIKeyDevicesResponse.self, from: data)
                } catch {
                    throw ThermoWorksError.decoding(String(describing: error))
                }
                return .updated(envelope.devices, etag: response.value(forHTTPHeaderField: "ETag"))
            case 304:
                return .notModified
            default:
                let error = Self.mapError(status: response.statusCode, data: data, response: response, now: now())
                throw error
            }
        }
    }

    private func get<T: Decodable>(path: String) async throws -> T {
        let request = Self.makeRequest("GET", baseURL: baseURL, path: path, apiKey: apiKey)
        let (data, response) = try await http.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.mapError(status: response.statusCode, data: data, response: response, now: now())
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ThermoWorksError.decoding(String(describing: error))
        }
    }

    private static func makeRequest(_ method: String, baseURL: URL, path: String, apiKey: String, etag: String? = nil) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        // Always hit the origin so URLCache never interferes with manual If-None-Match / 304 handling.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Never in the URL: keys in query strings are rejected and should be revoked.
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        return request
    }

    private static func mapError(status: Int, data: Data, response: HTTPURLResponse, now: Date) -> ThermoWorksError {
        if status == 429 {
            return .rateLimited(retryAfter: parseRetryAfter(response: response, now: now))
        }
        if status == 401 || status == 403,
           let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data) {
            switch envelope.error.code {
            case "invalid_api_key", "expired_api_key", "insufficient_scope":
                return .invalidAPIKey(envelope.error.message)
            case "rate_limited":
                return .rateLimited(retryAfter: parseRetryAfter(response: response, now: now))
            default:
                break
            }
        }
        return .http(status: status, body: String(decoding: data, as: UTF8.self))
    }

    private static func parseRetryAfter(response: HTTPURLResponse, now: Date) -> Int? {
        if let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) {
            return max(1, retry)
        }
        if let resetEpoch = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init) {
            let delta = Int(ceil(Date(timeIntervalSince1970: resetEpoch).timeIntervalSince(now)))
            if delta > 0 { return delta }
        }
        return nil
    }
}

private actor FetchCoordinator {
    enum Outcome: Sendable {
        case updated([APIKeyDevice], etag: String?)
        case notModified
    }

    private var devices: [APIKeyDevice] = []
    private var etag: String?
    private var rateLimitedUntil: Date?
    private var inFlight: Task<[APIKeyDevice], any Error>?

    func fetch(now: Date, perform: @escaping @Sendable (String?) async throws -> Outcome) async throws -> [APIKeyDevice] {
        if let existing = inFlight {
            return try await existing.value
        }
        if let until = rateLimitedUntil {
            let remaining = until.timeIntervalSince(now)
            if remaining > 0 {
                throw ThermoWorksError.rateLimited(retryAfter: max(1, Int(ceil(remaining))))
            }
            rateLimitedUntil = nil
        }

        let currentETag = etag
        let cachedDevices = devices
        let task = Task<[APIKeyDevice], any Error> {
            switch try await perform(currentETag) {
            case .updated(let updated, let newETag):
                return await updated.withETag(newETag, into: self)
            case .notModified:
                return cachedDevices
            }
        }
        inFlight = task
        do {
            let result = try await task.value
            inFlight = nil
            return result
        } catch {
            inFlight = nil
            if case ThermoWorksError.rateLimited(let retryAfter) = error {
                let wait = TimeInterval(max(retryAfter ?? APIKeyAccount.serverCacheSeconds, 1))
                rateLimitedUntil = now.addingTimeInterval(wait)
            }
            throw error
        }
    }

    fileprivate func store(devices: [APIKeyDevice], etag: String?) {
        self.devices = devices
        self.etag = etag
    }
}

private extension Array where Element == APIKeyDevice {
    func withETag(_ etag: String?, into coordinator: FetchCoordinator) async -> [APIKeyDevice] {
        await coordinator.store(devices: self, etag: etag)
        return self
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
