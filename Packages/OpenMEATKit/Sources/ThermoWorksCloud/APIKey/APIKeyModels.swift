import Foundation

/// Response shapes for the official ThermoWorks Cloud Integrations API
/// (`GET /v1/me`, `GET /v1/devices`).
/// Docs: https://cloud.thermoworks.com/api/docs/
///
/// Unlike the Firebase documents this API replaces, everything is plain JSON: numbers are
/// numbers, missing fields decode as nil, and unknown fields are ignored. All date strings are
/// parsed leniently (see `FirestoreTimestamp`).

// MARK: - Account

/// Key details and limits from `GET /v1/me`.
public struct APIKeyAccount: Sendable, Equatable, Codable {
    public var accountID: String?
    public var keyID: String?
    public var keyName: String?
    public var scopes: [String]
    /// Null when the key can see every device.
    public var deviceIDs: [String]?
    public var apiTier: String?
    public var perMinute: Int?
    public var perDay: Int?
    /// How often the API suggests polling. Devices report about once a minute.
    public var recommendedPollSeconds: Int

    /// ThermoWorks caches `/v1/devices` responses for 15 seconds.
    public static let serverCacheSeconds = 15

    /// Fastest sustainable single-request poll interval for this key's rate limits.
    ///
    /// Free keys allow 4 requests/min and 3,000/day: reserving 1 request/min of headroom for
    /// manual refreshes yields 20 s (3/min) rather than the coarse 60 s recommendation, catching
    /// 30 s gateway updates and avoiding 2+ minute phase lag. Keys without rate-limit metadata
    /// fall back to `recommendedPollSeconds`.
    public var minimumPollSeconds: Int {
        guard let perMinute, perMinute > 0 else {
            return max(1, recommendedPollSeconds)
        }
        let sustainablePerMinute = max(1, perMinute > 1 ? perMinute - 1 : 1)
        let fromMinute = Int(ceil(60.0 / Double(sustainablePerMinute)))
        let fromDay: Int = if let perDay, perDay > 0 {
            Int(ceil((16.0 * 3600.0) / Double(perDay)))
        } else {
            0
        }
        return max(Self.serverCacheSeconds, fromMinute, fromDay)
    }

    public init(
        accountID: String? = nil, keyID: String? = nil, keyName: String? = nil,
        scopes: [String] = [], deviceIDs: [String]? = nil, apiTier: String? = nil,
        perMinute: Int? = nil, perDay: Int? = nil, recommendedPollSeconds: Int = 60
    ) {
        self.accountID = accountID
        self.keyID = keyID
        self.keyName = keyName
        self.scopes = scopes
        self.deviceIDs = deviceIDs
        self.apiTier = apiTier
        self.perMinute = perMinute
        self.perDay = perDay
        self.recommendedPollSeconds = recommendedPollSeconds
    }

    private struct KeyBody: Decodable {
        var id: String?
        var name: String?
        var scopes: [String]?
        var deviceIds: [String]?
    }
    private struct PlanBody: Decodable {
        var id: String?
        var apiTier: String?
    }
    private struct RateBody: Decodable {
        var perMinute: Int?
        var perDay: Int?
    }
    private enum CodingKeys: String, CodingKey {
        case accountId, apiKey, plan, rateLimit, recommendedPollSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try c.decodeIfPresent(String.self, forKey: .accountId)
        let key = try c.decodeIfPresent(KeyBody.self, forKey: .apiKey)
        keyID = key?.id
        keyName = key?.name
        scopes = key?.scopes ?? []
        deviceIDs = key?.deviceIds
        let plan = try c.decodeIfPresent(PlanBody.self, forKey: .plan)
        apiTier = plan?.apiTier
        let rate = try c.decodeIfPresent(RateBody.self, forKey: .rateLimit)
        perMinute = rate?.perMinute
        perDay = rate?.perDay
        recommendedPollSeconds = try c.decodeIfPresent(Int.self, forKey: .recommendedPollSeconds) ?? 60
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(accountID, forKey: .accountId)
        if keyID != nil || keyName != nil || !scopes.isEmpty || deviceIDs != nil {
            var key = c.nestedContainer(keyedBy: KeyKeys.self, forKey: .apiKey)
            try key.encodeIfPresent(keyID, forKey: .id)
            try key.encodeIfPresent(keyName, forKey: .name)
            if !scopes.isEmpty { try key.encode(scopes, forKey: .scopes) }
            try key.encodeIfPresent(deviceIDs, forKey: .deviceIds)
        }
        if apiTier != nil {
            var plan = c.nestedContainer(keyedBy: PlanKeys.self, forKey: .plan)
            try plan.encodeIfPresent(apiTier, forKey: .apiTier)
        }
        if perMinute != nil || perDay != nil {
            var rate = c.nestedContainer(keyedBy: RateKeys.self, forKey: .rateLimit)
            try rate.encodeIfPresent(perMinute, forKey: .perMinute)
            try rate.encodeIfPresent(perDay, forKey: .perDay)
        }
        try c.encode(recommendedPollSeconds, forKey: .recommendedPollSeconds)
    }

    private enum KeyKeys: String, CodingKey { case id, name, scopes, deviceIds }
    private enum PlanKeys: String, CodingKey { case apiTier }
    private enum RateKeys: String, CodingKey { case perMinute, perDay }
}

// MARK: - Devices

/// `GET /v1/devices`: every device visible to the key, with all of its channels.
public struct APIKeyDevicesResponse: Sendable, Equatable, Decodable {
    public var generatedAt: Date?
    public var devices: [APIKeyDevice]

    private enum CodingKeys: String, CodingKey { case generatedAt, devices }

    public init(generatedAt: Date? = nil, devices: [APIKeyDevice] = []) {
        self.generatedAt = generatedAt
        self.devices = devices
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try c.decodeIfPresent(String.self, forKey: .generatedAt).flatMap(FirestoreTimestamp.parse)
        devices = try c.decodeIfPresent([APIKeyDevice].self, forKey: .devices) ?? []
    }
}

public struct APIKeyDevice: Sendable, Equatable, Decodable {
    public var id: String
    public var serial: String?
    public var label: String?
    /// Model name, e.g. `"rfx meat"`, `"rfx gateway"`, `"node"`.
    public var model: String?
    /// Device family, e.g. `"rfx"`, `"datalogger"`.
    public var type: String?
    public var battery: Double?
    public var batteryState: String?
    public var wifiSignal: Double?
    public var gatewaySignal: Double?
    public var lastSeen: String?
    public var nextExpectedConnection: String?
    public var transmitIntervalSeconds: Double?
    public var channels: [APIKeyChannel]

    private enum CodingKeys: String, CodingKey {
        case id, serial, label, model, type, battery, batteryState
        case wifiSignal, gatewaySignal, lastSeen, nextExpectedConnection, transmitIntervalSeconds, channels
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        serial = try c.decodeIfPresent(String.self, forKey: .serial)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        battery = try c.decodeIfPresent(Double.self, forKey: .battery)
        batteryState = try c.decodeIfPresent(String.self, forKey: .batteryState)
        wifiSignal = try c.decodeIfPresent(Double.self, forKey: .wifiSignal)
        gatewaySignal = try c.decodeIfPresent(Double.self, forKey: .gatewaySignal)
        lastSeen = try c.decodeIfPresent(String.self, forKey: .lastSeen)
        nextExpectedConnection = try c.decodeIfPresent(String.self, forKey: .nextExpectedConnection)
        transmitIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .transmitIntervalSeconds)
        channels = try c.decodeIfPresent([APIKeyChannel].self, forKey: .channels) ?? []
    }
}

public struct APIKeyChannel: Sendable, Equatable, Decodable {
    public var id: String
    public var number: Int?
    public var label: String?
    public var type: String?
    public var value: Double?
    public var units: String?
    public var status: String?
    public var alarmHigh: APIKeyAlarm?
    public var alarmLow: APIKeyAlarm?
    public var lastTelemetrySaved: String?
    public var lastSeen: String?

    private enum CodingKeys: String, CodingKey {
        case id, number, label, type, value, units, status
        case alarmHigh, alarmLow, lastTelemetrySaved, lastSeen
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        // The vendor schema types this as integer-or-null, but tolerate a numeric string too.
        if let n = try? c.decodeIfPresent(Int.self, forKey: .number) {
            number = n
        } else {
            number = try c.decodeIfPresent(String.self, forKey: .number).flatMap(Int.init)
        }
        label = try c.decodeIfPresent(String.self, forKey: .label)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        value = try c.decodeIfPresent(Double.self, forKey: .value)
        units = try c.decodeIfPresent(String.self, forKey: .units)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        alarmHigh = try c.decodeIfPresent(APIKeyAlarm.self, forKey: .alarmHigh)
        alarmLow = try c.decodeIfPresent(APIKeyAlarm.self, forKey: .alarmLow)
        lastTelemetrySaved = try c.decodeIfPresent(String.self, forKey: .lastTelemetrySaved)
        lastSeen = try c.decodeIfPresent(String.self, forKey: .lastSeen)
    }
}

public struct APIKeyAlarm: Sendable, Equatable, Decodable {
    public var enabled: Bool?
    public var value: Double?
    public var alarming: Bool?
}

// MARK: - Mapping to the shared domain model

public extension APIKeyDevice {
    /// `serial` is null for some devices; fall back to `id` so every device has a stable key.
    var serialOrID: String {
        (serial?.isEmpty == false ? serial : nil) ?? id
    }

    func makeDevice() -> TWDevice {
        let serial = serialOrID
        return TWDevice(
            serial: serial,
            label: label.flatMap { $0.isEmpty ? nil : $0 },
            type: type,
            model: model,
            accountID: nil, // key-scoped reads need no account lookup
            battery: battery.map { Int($0.rounded()) },
            batteryState: batteryState,
            signalStrength: (gatewaySignal ?? wifiSignal).map { Int($0.rounded()) },
            status: nil,
            lastSeen: lastSeen.flatMap(FirestoreTimestamp.parse),
            transmitInterval: transmitIntervalSeconds,
            sessionStart: nil
        )
    }

    func makeChannels() -> [TWChannel] {
        let serial = serialOrID
        return channels.map { $0.makeChannel(deviceSerial: serial) }
    }
}

public extension APIKeyChannel {
    /// Channel references use the numeric channel when present, else the channel id
    /// (RFX channels arrive as both, e.g. `number: 0` / `id: "0"`).
    var refNumber: String {
        number.map(String.init) ?? id
    }

    func makeChannel(deviceSerial: String) -> TWChannel {
        TWChannel(
            ref: TWChannelRef(deviceSerial: deviceSerial, number: refNumber),
            // Unset labels arrive as "".
            label: label.flatMap { $0.isEmpty ? nil : $0 },
            type: type,
            value: value,
            units: units,
            status: status,
            lastSeen: lastSeen.flatMap(FirestoreTimestamp.parse),
            lastTelemetrySaved: lastTelemetrySaved.flatMap(FirestoreTimestamp.parse),
            alarmHigh: alarmHigh.map {
                TWAlarm(enabled: $0.enabled, alarming: $0.alarming, value: $0.value, units: units)
            },
            alarmLow: alarmLow.map {
                TWAlarm(enabled: $0.enabled, alarming: $0.alarming, value: $0.value, units: units)
            }
        )
    }
}
