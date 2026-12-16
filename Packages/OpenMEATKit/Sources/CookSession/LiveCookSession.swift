import CookCore
import Foundation
import os
import ThermoWorksCloud

/// Everything the UI, Live Activity and notification layers need at a point in time.
public struct SessionSnapshot: Sendable, Equatable {
    public var cook: Cook
    /// Only for internal probes that have a target.
    public var estimates: [ChannelKey: Estimate]
    /// Smoothed °C/min for every meat probe, targeted or not.
    public var rates: [ChannelKey: Double] = [:]
    public var staleChannels: Set<ChannelKey>
    /// Latest contact timestamp (`lastSeen` or `lastTelemetrySaved`) observed per channel.
    public var lastContact: [ChannelKey: Date] = [:]
    /// Battery/signal for the cook's devices plus the gateway, keyed by serial.
    public var devices: [String: DeviceHealth]
    public var lastPoll: Date?
    public var lastError: String?
    public var now: Date

    public init(cook: Cook, estimates: [ChannelKey: Estimate] = [:], staleChannels: Set<ChannelKey> = [],
                lastContact: [ChannelKey: Date] = [:], devices: [String: DeviceHealth] = [:],
                lastPoll: Date? = nil, lastError: String? = nil, now: Date) {
        self.cook = cook
        self.estimates = estimates
        self.staleChannels = staleChannels
        self.lastContact = lastContact
        self.devices = devices
        self.lastPoll = lastPoll
        self.lastError = lastError
        self.now = now
    }

    public func estimate(_ key: ChannelKey) -> Estimate? { estimates[key] }

    /// Time of the newest reading or confirmed probe check-in from any channel —
    /// "how fresh is what I'm looking at".
    public var latestReadingTime: Date? {
        cook.probes.compactMap { probe in
            [cook.series[probe.key]?.last?.time, lastContact[probe.key]].compactMap { $0 }.max()
        }.max()
    }

    /// True when no channel has reported recently (gateway offline, app was suspended, network down).
    public var isStale: Bool {
        !cook.probes.isEmpty && cook.probes.allSatisfy { staleChannels.contains($0.key) }
    }

    /// The probe to feature (Live Activity, compact UI): soonest ETA, else first targeted, else first internal.
    public var primaryProbe: CookProbe? {
        let internals = cook.probes.filter { $0.role == .internal }
        let withETA = internals.compactMap { p in estimates[p.key]?.eta.map { (p, $0) } }
        if let soonest = withETA.min(by: { $0.1 < $1.1 }) { return soonest.0 }
        return internals.first { $0.target != nil } ?? internals.first
    }
}

/// Owns an active cook: polls ThermoWorks, records samples & ETA predictions, runs estimators, persists, publishes snapshots.
public actor LiveCookSession {
    public typealias EstimatorFactory = @Sendable () -> any DoneTimeEstimator

    public struct Options: Sendable {
        /// Real-time duration between polls.
        public var pollInterval: Duration = .seconds(15)
        /// A channel with no reading or check-in for this long (in `TimeSource` time) is stale.
        public var staleAfter: TimeInterval = 180
        /// Ambient readings older than this (relative to the probe reading) aren't used for estimates.
        public var ambientMaxAge: TimeInterval = 120
        /// When ThermoWorks Cloud advances `lastSeen` on a heartbeat without advancing
        /// `lastTelemetrySaved` (e.g. steady temperature inside `temperatureDeltaTrigger`), record
        /// a steady-state sample after this much time has elapsed since the last sample.
        public var steadyHeartbeatSampleInterval: TimeInterval = 60
        /// Persist after this many poll cycles that recorded new samples.
        public var saveEveryPolls: Int = 4
        /// Re-read device documents (battery, signal) this often on multi-endpoint services, in `TimeSource` time.
        public var deviceRefreshInterval: TimeInterval = 5 * 60

        public init() {}
    }

    public private(set) var cook: Cook
    private let service: any ThermoWorksService
    private let store: (any CookStore)?
    private let time: any TimeSource
    private var options: Options
    private let makeEstimator: EstimatorFactory

    private var estimators: [ChannelKey: any DoneTimeEstimator] = [:]
    private var lastTelemetry: [ChannelKey: Date] = [:]
    /// Latest `channel.lastSeen` seen from the cloud, used to detect genuine new probe heartbeats.
    private var lastObservedSeen: [ChannelKey: Date] = [:]
    /// Latest confirmed contact (`max(lastSampleTime, lastSeen)`) per channel.
    private var lastContact: [ChannelKey: Date] = [:]
    private var lastPoll: Date?
    private var lastPollContinuous: ContinuousClock.Instant?
    private var lastError: String?
    private var retryDelayOverride: Duration?
    private var devices: [String: DeviceHealth] = [:]
    private var lastDeviceRefresh: Date?
    private var pollsSinceSave = 0
    private var pollTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var inFlightPoll: Task<SessionSnapshot, Never>?
    private var continuations: [UUID: AsyncStream<SessionSnapshot>.Continuation] = [:]

    public init(
        cook: Cook,
        service: any ThermoWorksService,
        store: (any CookStore)?,
        timeSource: any TimeSource,
        options: Options = Options(),
        makeEstimator: @escaping EstimatorFactory = { NewtonEWMAEstimator() }
    ) {
        self.cook = cook
        self.service = service
        self.store = store
        self.time = timeSource
        self.options = options
        self.makeEstimator = makeEstimator
        // Resuming a cook (e.g. after relaunch): rebuild estimator state from recorded samples.
        estimators = Self.estimators(for: cook, make: makeEstimator, ambientMaxAge: options.ambientMaxAge)
        for (key, samples) in cook.series {
            if let lastTime = samples.last?.time {
                lastTelemetry[key] = lastTime
                lastContact[key] = lastTime
            }
        }
    }

    // MARK: Observation

    public func snapshot() -> SessionSnapshot {
        let now = time.now
        var estimates: [ChannelKey: Estimate] = [:]
        for probe in cook.probes where probe.role == .internal {
            guard let target = probe.target, let estimator = estimators[probe.key] else { continue }
            estimates[probe.key] = estimator.estimate(target: target, now: now)
        }
        var rates: [ChannelKey: Double] = [:]
        for (key, estimator) in estimators {
            rates[key] = estimator.celsiusPerMinute
        }
        let stale = Set(cook.probes.map(\.key).filter { key in
            let latest = [cook.series[key]?.last?.time, lastContact[key]].compactMap { $0 }.max()
            guard let latest else { return lastPoll != nil }
            return now.timeIntervalSince(latest) > options.staleAfter
        })
        var snapshot = SessionSnapshot(
            cook: cook,
            estimates: estimates,
            staleChannels: stale,
            lastContact: lastContact,
            devices: devices,
            lastPoll: lastPoll,
            lastError: lastError,
            now: now
        )
        snapshot.rates = rates
        return snapshot
    }

    /// Emits the current snapshot immediately, then after every change.
    public func snapshots() -> AsyncStream<SessionSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        continuation.yield(snapshot())
        return stream
    }

    private func removeContinuation(_ id: UUID) { continuations[id] = nil }

    private func publish() {
        let snap = snapshot()
        for continuation in continuations.values { continuation.yield(snap) }
    }

    // MARK: Polling

    public func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                guard !Task.isCancelled else { break }
                await self.sleepUntilNextPoll()
            }
        }
    }

    public func stop() {
        sleepTask?.cancel()
        sleepTask = nil
        pollTask?.cancel()
        pollTask = nil
    }

    /// Updates the polling cadence live (e.g. when the user changes Settings during a cook)
    /// and wakes any longer sleep so faster intervals take effect right away.
    public func setPollInterval(_ interval: Duration, staleAfter: TimeInterval? = nil) {
        options.pollInterval = interval
        if let staleAfter { options.staleAfter = staleAfter }
        sleepTask?.cancel()
    }

    private func sleepUntilNextPoll() async {
        let targetDelay: Duration = if let retry = retryDelayOverride {
            max(options.pollInterval, retry)
        } else if let lastInstant = lastPollContinuous {
            max(.zero, options.pollInterval - (ContinuousClock.now - lastInstant))
        } else {
            options.pollInterval
        }
        guard targetDelay > .zero else { return }
        let waiter = Task<Void, Never> {
            _ = try? await Task.sleep(for: targetDelay)
        }
        sleepTask = waiter
        await waiter.value
        if sleepTask == waiter {
            sleepTask = nil
        }
    }

    /// One poll cycle, coalesced so overlapping foreground/pull-to-refresh/timer wakes share
    /// a single network request and reset the next scheduled poll delay.
    @discardableResult
    public func pollOnce() async -> SessionSnapshot {
        if let existing = inFlightPoll {
            return await existing.value
        }
        // Wake the timer sleep if an external refresh triggered this poll early.
        sleepTask?.cancel()
        let task = Task { await self.performPoll() }
        inFlightPoll = task
        let result = await task.value
        inFlightPoll = nil
        return result
    }

    private func performPoll() async -> SessionSnapshot {
        let refs = cook.probes.map { TWChannelRef(deviceSerial: $0.key.deviceSerial, number: $0.key.channel) }
        let now = time.now
        let devicesDue = lastDeviceRefresh.map { now.timeIntervalSince($0) >= options.deviceRefreshInterval } ?? true
        do {
            let polled = try await service.poll(channels: refs, includeDevices: devicesDue)
            ingest(polled.channels)
            if let fetchedDevices = polled.devices {
                applyDevices(fetchedDevices, at: time.now)
            }
            lastError = nil
            retryDelayOverride = nil
        } catch {
            lastError = error.localizedDescription
            if case ThermoWorksError.rateLimited(let retryAfter) = error {
                retryDelayOverride = .seconds(max(retryAfter ?? APIKeyAccount.serverCacheSeconds, 5))
            } else {
                retryDelayOverride = nil
                // On multi-endpoint services, still attempt device refresh if due so behaviour stays consistent.
                if devicesDue, let fetchedDevices = try? await service.devices() {
                    applyDevices(fetchedDevices, at: time.now)
                }
            }
        }
        lastPoll = time.now
        lastPollContinuous = ContinuousClock.now
        publish()
        return snapshot()
    }

    private func applyDevices(_ fetched: [TWDevice], at now: Date) {
        lastDeviceRefresh = now
        let serials = Set(cook.probes.map(\.key.deviceSerial))
        devices = Dictionary(uniqueKeysWithValues: fetched
            .filter { serials.contains($0.serial) || $0.isGateway }
            .map { ($0.serial, DeviceHealth(device: $0)) })
    }

    func ingest(_ channels: [TWChannel]) {
        let now = time.now
        var updated: [ChannelKey] = []
        var contactAdvanced = false
        for channel in channels {
            let key = channel.key
            guard cook.probe(key) != nil, let temperature = channel.temperature else { continue }

            let previousSeen = lastObservedSeen[key]
            if let seen = channel.lastSeen, seen > (previousSeen ?? .distantPast) {
                lastObservedSeen[key] = seen
            }
            let latestContact = [channel.lastTelemetrySaved, channel.lastSeen].compactMap { $0 }.max()
            if let latestContact, latestContact > (lastContact[key] ?? .distantPast) {
                lastContact[key] = latestContact
                contactAdvanced = true
            }

            let telemetryTime = channel.lastTelemetrySaved ?? channel.lastSeen ?? now
            let previousSampleTime = lastTelemetry[key]

            let sampleTimeToRecord: Date?
            if previousSampleTime == nil || telemetryTime > previousSampleTime! {
                sampleTimeToRecord = telemetryTime
            } else if let prevTime = previousSampleTime,
                      let seen = channel.lastSeen,
                      seen > (previousSeen ?? .distantPast),
                      seen.timeIntervalSince(prevTime) >= options.steadyHeartbeatSampleInterval,
                      channel.status?.uppercased() != "OFFLINE" {
                // ThermoWorks Cloud updates `lastSeen` on every 30–60 s heartbeat, while
                // `lastTelemetrySaved` can lag 5+ minutes during slow climbs or stalls when the
                // delta stays inside `temperatureDeltaTrigger` (1.5 °F). Record confirmed
                // steady-state heartbeats once a full minute has elapsed so the chart, estimator
                // (stall detection), and freshness stay live.
                sampleTimeToRecord = seen
            } else {
                sampleTimeToRecord = nil
            }

            if let sampleTime = sampleTimeToRecord,
               cook.append(Sample(time: sampleTime, celsius: temperature.celsius), to: key) {
                lastTelemetry[key] = sampleTime
                if sampleTime > (lastContact[key] ?? .distantPast) {
                    lastContact[key] = sampleTime
                }
                updated.append(key)
            }
        }
        // Estimators & prediction tracking run after all samples so paired ambient readings from
        // this poll are available.
        for key in updated {
            guard let probe = cook.probe(key), probe.role == .internal, let sample = cook.series[key]?.last else { continue }
            let input = Self.input(for: sample, ambientKey: probe.pairedAmbient, in: cook, maxAge: options.ambientMaxAge)
            estimators[key, default: makeEstimator()].ingest(input)
            if let target = probe.target, let estimator = estimators[key] {
                let estimate = estimator.estimate(target: target, now: sample.time)
                let prediction = PredictionSample(
                    time: sample.time,
                    targetCelsius: target.celsius,
                    probeCelsius: input.probeCelsius,
                    ambientCelsius: input.ambientCelsius,
                    estimate: estimate
                )
                Self.logPrediction(prediction, previous: cook.predictions[key]?.last, probe: probe.label)
                cook.appendPrediction(prediction, to: key)
            }
        }
        if !updated.isEmpty {
            pollsSinceSave += 1
            if pollsSinceSave >= options.saveEveryPolls { persistSoon() }
        } else if contactAdvanced {
            // Freshness moved forward even without a new sample; snapshot() will reflect it.
        }
    }

    private static let predictionLog = Logger(subsystem: "org.openmeat", category: "prediction")

    /// Logs state changes and ETA jumps of 5+ minutes (filter Console.app on category "prediction").
    private static func logPrediction(_ p: PredictionSample, previous: PredictionSample?, probe: String) {
        let etaText = p.eta.map { $0.formatted(date: .omitted, time: .standard) } ?? "-"
        let rate = p.celsiusPerMinute.map { String(format: "%.3f", $0) } ?? "-"
        let k = p.k.map { String(format: "%.3g", $0) } ?? "-"
        let summary = "probe=\(String(format: "%.1f", p.probeCelsius))C target=\(String(format: "%.1f", p.targetCelsius))C rate=\(rate)C/min k=\(k) conf=\(String(format: "%.2f", p.confidence)) eta=\(etaText)"
        if previous?.state != p.state {
            predictionLog.info("\(probe, privacy: .public) \(previous?.state.rawValue ?? "none", privacy: .public) -> \(p.state.rawValue, privacy: .public) \(summary, privacy: .public)")
        } else if let old = previous?.eta, let new = p.eta, abs(new.timeIntervalSince(old)) >= 5 * 60 {
            let shift = Int(new.timeIntervalSince(old) / 60)
            predictionLog.info("\(probe, privacy: .public) ETA shifted \(shift, privacy: .public)m \(summary, privacy: .public)")
        } else {
            predictionLog.debug("\(probe, privacy: .public) \(summary, privacy: .public)")
        }
    }

    private static func estimators(for cook: Cook, make: EstimatorFactory, ambientMaxAge: TimeInterval) -> [ChannelKey: any DoneTimeEstimator] {
        var result: [ChannelKey: any DoneTimeEstimator] = [:]
        for probe in cook.probes where probe.role == .internal {
            var estimator = make()
            for sample in cook.series[probe.key] ?? [] {
                estimator.ingest(input(for: sample, ambientKey: probe.pairedAmbient, in: cook, maxAge: ambientMaxAge))
            }
            result[probe.key] = estimator
        }
        return result
    }

    private func rebuildEstimators() {
        estimators = Self.estimators(for: cook, make: makeEstimator, ambientMaxAge: options.ambientMaxAge)
    }

    private static func input(for sample: Sample, ambientKey: ChannelKey?, in cook: Cook, maxAge: TimeInterval) -> EstimatorInput {
        // Most recent ambient reading at or before the probe reading.
        let ambient = ambientKey.flatMap { key in
            cook.series[key]?.last { $0.time <= sample.time && sample.time.timeIntervalSince($0.time) <= maxAge }
        }
        return EstimatorInput(time: sample.time, probeCelsius: sample.celsius, ambientCelsius: ambient?.celsius)
    }

    // MARK: Mutations

    public func setTarget(_ target: Temperature?, for key: ChannelKey) {
        guard let index = cook.probes.firstIndex(where: { $0.key == key }) else { return }
        cook.probes[index].target = target
        if let target, cook.probes[index].role == .internal {
            if (cook.predictions[key]?.isEmpty ?? true), !(cook.series[key]?.isEmpty ?? true) {
                // First target set mid-cook: backfill how the ETA evolved up to now.
                cook.predictions[key] = PredictionAnalysis.replay(
                    cook: cook,
                    for: key,
                    target: target,
                    ambientMaxAge: options.ambientMaxAge,
                    makeEstimator: makeEstimator
                )
            } else if let sample = cook.series[key]?.last, let estimator = estimators[key] {
                let input = Self.input(for: sample, ambientKey: cook.probes[index].pairedAmbient, in: cook, maxAge: options.ambientMaxAge)
                let stamp = max(sample.time, cook.predictions[key]?.last?.time ?? sample.time)
                let estimate = estimator.estimate(target: target, now: stamp)
                cook.appendPrediction(
                    PredictionSample(
                        time: stamp,
                        targetCelsius: target.celsius,
                        probeCelsius: input.probeCelsius,
                        ambientCelsius: input.ambientCelsius,
                        estimate: estimate
                    ),
                    to: key
                )
            }
        }
        persistSoon()
        publish()
    }

    /// Changes a channel's role mid-cook and re-pairs ambients. Existing series keep their colors.
    public func setRole(_ role: ProbeRole, for key: ChannelKey) {
        guard let index = cook.probes.firstIndex(where: { $0.key == key }), cook.probes[index].role != role else { return }
        let previous = cook.probes
        cook.probes[index].role = role
        if role != .internal { cook.probes[index].target = nil }
        cook.probes = ProbeDiscovery.pairAndColor(cook.probes, preservingColorsOf: previous)
        rebuildEstimators()
        persistSoon()
        publish()
    }

    /// Show or hide a multi-sensor probe's individual sensors (their readings are always recorded).
    public func setShowsSensors(_ shows: Bool, for key: ChannelKey) {
        guard let index = cook.probes.firstIndex(where: { $0.key == key }) else { return }
        cook.probes[index].showsSensors = shows
        persistSoon()
        publish()
    }

    public func setLabel(_ label: String, for key: ChannelKey) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = cook.probes.firstIndex(where: { $0.key == key }) else { return }
        cook.probes[index].label = trimmed
        persistSoon()
        publish()
    }

    @discardableResult
    public func addNote(_ text: String, at date: Date? = nil, isQuickNote: Bool = false) -> CookNote {
        let note = CookNote(time: date ?? time.now, text: text, isQuickNote: isQuickNote)
        cook.notes.append(note)
        cook.notes.sort { $0.time < $1.time }
        persistSoon()
        publish()
        return note
    }

    public func deleteNote(id: UUID) {
        cook.notes.removeAll { $0.id == id }
        persistSoon()
        publish()
    }

    public func setTitle(_ title: String) {
        cook.title = title
        persistSoon()
        publish()
    }

    public func setAlmostDoneLeadTime(_ lead: TimeInterval?) {
        cook.almostDoneLeadTime = lead
        persistSoon()
        publish()
    }

    /// Stops polling, stamps the end time, saves, and finishes all snapshot streams.
    public func end() async throws -> Cook {
        stop()
        cook.endedAt = time.now
        await flushSaves()
        try await store?.save(cook)
        publish()
        for continuation in continuations.values { continuation.finish() }
        continuations.removeAll()
        return cook
    }

    public func save() async throws {
        pollsSinceSave = 0
        try await store?.save(cook)
    }

    private var saveChain: Task<Void, Never>?

    /// Saves in the background, chained so writes land in order.
    private func persistSoon() {
        pollsSinceSave = 0
        guard let store else { return }
        let cook = cook
        let previous = saveChain
        saveChain = Task {
            await previous?.value
            try? await store.save(cook)
        }
    }

    /// Waits for queued background saves (tests, app backgrounding).
    public func flushSaves() async {
        await saveChain?.value
    }
}
