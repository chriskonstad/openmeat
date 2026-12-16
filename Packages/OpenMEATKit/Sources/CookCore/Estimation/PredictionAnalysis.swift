import Foundation

/// How a probe's predicted finish time has moved over a recent window during a cook.
public struct PredictionDrift: Sendable, Equatable {
    /// Positive when the predicted finish time moved later; negative when it pulled earlier.
    public var deltaSeconds: TimeInterval
    /// Actual span between the reference prediction and the current prediction.
    public var windowSeconds: TimeInterval
    public var previousETA: Date
    public var currentETA: Date

    public init(deltaSeconds: TimeInterval, windowSeconds: TimeInterval, previousETA: Date, currentETA: Date) {
        self.deltaSeconds = deltaSeconds
        self.windowSeconds = windowSeconds
        self.previousETA = previousETA
        self.currentETA = currentETA
    }
}

/// Post-hoc accuracy summary for a probe's done-time predictions against when it actually finished.
public struct PredictionAccuracy: Sendable, Equatable {
    public var estimateCount: Int
    public var firstEstimateTime: Date?
    public var initialETA: Date?
    /// `initialETA - actualReachedAt` (negative = predicted too early, positive = predicted too late).
    public var initialErrorSeconds: TimeInterval?
    /// Mean `|eta - actualReachedAt|` across all `.estimating` samples up to `actualReachedAt`.
    public var overallMAESeconds: TimeInterval?
    /// Mean signed `eta - actualReachedAt` (positive = estimator runs late on average).
    public var biasSeconds: TimeInterval?
    /// Mean `|eta - actualReachedAt|` over the second half of `[firstEstimateTime, actualReachedAt]`.
    public var secondHalfMAESeconds: TimeInterval?
    /// Mean `|eta - actualReachedAt|` in the final 30 minutes before `actualReachedAt`.
    public var final30MinMAESeconds: TimeInterval?
    /// Total time observed in `.stalled`.
    public var stallDurationSeconds: TimeInterval
    public var actualReachedAt: Date?

    public init(
        estimateCount: Int,
        firstEstimateTime: Date? = nil,
        initialETA: Date? = nil,
        initialErrorSeconds: TimeInterval? = nil,
        overallMAESeconds: TimeInterval? = nil,
        biasSeconds: TimeInterval? = nil,
        secondHalfMAESeconds: TimeInterval? = nil,
        final30MinMAESeconds: TimeInterval? = nil,
        stallDurationSeconds: TimeInterval = 0,
        actualReachedAt: Date? = nil
    ) {
        self.estimateCount = estimateCount
        self.firstEstimateTime = firstEstimateTime
        self.initialETA = initialETA
        self.initialErrorSeconds = initialErrorSeconds
        self.overallMAESeconds = overallMAESeconds
        self.biasSeconds = biasSeconds
        self.secondHalfMAESeconds = secondHalfMAESeconds
        self.final30MinMAESeconds = final30MinMAESeconds
        self.stallDurationSeconds = stallDurationSeconds
        self.actualReachedAt = actualReachedAt
    }
}

/// One prediction scored against the actual finish: how far out it was made and how wrong it was.
public struct PredictionErrorPoint: Sendable, Equatable {
    public var time: Date
    /// `actualReachedAt - time`: how long before the real finish this prediction was made.
    public var actualRemainingSeconds: TimeInterval
    /// `eta - actualReachedAt` (negative = predicted too early, positive = predicted too late).
    public var errorSeconds: TimeInterval

    public init(time: Date, actualRemainingSeconds: TimeInterval, errorSeconds: TimeInterval) {
        self.time = time
        self.actualRemainingSeconds = actualRemainingSeconds
        self.errorSeconds = errorSeconds
    }
}

/// Error statistics for predictions made at roughly the same distance from the finish.
public struct HorizonError: Sendable, Equatable, Identifiable {
    public var id: TimeInterval { horizonSeconds }
    /// Nominal time-to-finish this bucket represents (e.g. 3600 = "1 hour out").
    public var horizonSeconds: TimeInterval
    /// Number of predictions (or, aggregated, probe-cooks) contributing.
    public var count: Int
    /// Mean signed error; positive = predictions run late, negative = early.
    public var biasSeconds: TimeInterval
    /// Mean absolute error.
    public var maeSeconds: TimeInterval

    public init(horizonSeconds: TimeInterval, count: Int, biasSeconds: TimeInterval, maeSeconds: TimeInterval) {
        self.horizonSeconds = horizonSeconds
        self.count = count
        self.biasSeconds = biasSeconds
        self.maeSeconds = maeSeconds
    }
}

public enum PredictionAnalysis {
    /// Horizons reported by `horizonErrors`: 4h, 2h, 1h, 30m and 15m before the finish.
    public static let defaultHorizons: [TimeInterval] = [4 * 3600, 2 * 3600, 3600, 30 * 60, 15 * 60]

    /// Scores every `.estimating` prediction made before `actualReachedAt`, oldest first.
    public static func errorCurve(of samples: [PredictionSample], actualReachedAt: Date) -> [PredictionErrorPoint] {
        samples.compactMap { sample in
            guard sample.state == .estimating, let eta = sample.eta, sample.time <= actualReachedAt else { return nil }
            return PredictionErrorPoint(
                time: sample.time,
                actualRemainingSeconds: actualReachedAt.timeIntervalSince(sample.time),
                errorSeconds: eta.timeIntervalSince(actualReachedAt)
            )
        }
    }

    /// Bias and MAE of predictions made near each horizon (within ±`tolerance` of it, default
    /// a quarter of the horizon). Horizons with no predictions are omitted.
    public static func horizonErrors(
        of samples: [PredictionSample],
        actualReachedAt: Date,
        horizons: [TimeInterval] = defaultHorizons,
        tolerance: ((TimeInterval) -> TimeInterval)? = nil
    ) -> [HorizonError] {
        let curve = errorCurve(of: samples, actualReachedAt: actualReachedAt)
        return horizons.compactMap { horizon in
            let width = tolerance?(horizon) ?? horizon / 4
            let errors = curve
                .filter { abs($0.actualRemainingSeconds - horizon) <= width }
                .map(\.errorSeconds)
            guard !errors.isEmpty else { return nil }
            let n = Double(errors.count)
            return HorizonError(
                horizonSeconds: horizon,
                count: errors.count,
                biasSeconds: errors.reduce(0, +) / n,
                maeSeconds: errors.map(abs).reduce(0, +) / n
            )
        }
    }

    /// Averages per-probe horizon errors across cooks, weighting each probe-cook equally so one
    /// long cook with many polls doesn't dominate. `count` is the number of probe-cooks.
    public static func aggregateHorizonErrors(_ perProbe: [[HorizonError]]) -> [HorizonError] {
        let grouped = Dictionary(grouping: perProbe.flatMap { $0 }, by: \.horizonSeconds)
        return grouped.keys.sorted(by: >).compactMap { horizon in
            guard let items = grouped[horizon], !items.isEmpty else { return nil }
            let n = Double(items.count)
            return HorizonError(
                horizonSeconds: horizon,
                count: items.count,
                biasSeconds: items.map(\.biasSeconds).reduce(0, +) / n,
                maeSeconds: items.map(\.maeSeconds).reduce(0, +) / n
            )
        }
    }

    /// Horizon errors for every finished internal probe in `cooks` (the tuning scoreboard).
    public static func horizonErrors(across cooks: [Cook], horizons: [TimeInterval] = defaultHorizons) -> [HorizonError] {
        var perProbe: [[HorizonError]] = []
        for cook in cooks {
            for probe in cook.probes where probe.role == .internal {
                guard let reached = cook.targetReachedAt(probe.key) else { continue }
                let errors = horizonErrors(of: cook.effectivePredictions(for: probe.key), actualReachedAt: reached, horizons: horizons)
                if !errors.isEmpty { perProbe.append(errors) }
            }
        }
        return aggregateHorizonErrors(perProbe)
    }

    /// Computes how the latest `.estimating` prediction shifted compared to ~`lookback` earlier
    /// (falling back to the earliest available estimate once at least `minSpan` of estimates exist).
    public static func drift(
        in samples: [PredictionSample],
        lookback: TimeInterval = 15 * 60,
        minSpan: TimeInterval = 60
    ) -> PredictionDrift? {
        guard let latest = samples.last,
              latest.state == .estimating,
              let currentETA = latest.eta else { return nil }
        // Only compare predictions made against the same target temperature.
        let matching = samples.filter {
            $0.state == .estimating && $0.eta != nil && abs($0.targetCelsius - latest.targetCelsius) < 0.01
        }
        guard matching.count >= 2 else { return nil }

        let anchorTargetTime = latest.time.addingTimeInterval(-lookback)
        // Prefer the latest sample at or before `latest.time - lookback`, else the earliest matching sample.
        let reference = matching.last { $0.time <= anchorTargetTime } ?? matching.first!
        let span = latest.time.timeIntervalSince(reference.time)
        guard span >= minSpan, let previousETA = reference.eta else { return nil }
        return PredictionDrift(
            deltaSeconds: currentETA.timeIntervalSince(previousETA),
            windowSeconds: span,
            previousETA: previousETA,
            currentETA: currentETA
        )
    }

    /// Evaluates a series of predictions against the actual target crossing time (if reached).
    public static func accuracy(of samples: [PredictionSample], actualReachedAt: Date?) -> PredictionAccuracy {
        var stallDuration: TimeInterval = 0
        if samples.count >= 2 {
            for (prev, next) in zip(samples, samples.dropFirst()) where prev.state == .stalled {
                // Cap single-step gap contribution so a multi-hour app suspension doesn't inflate stall time.
                stallDuration += min(max(0, next.time.timeIntervalSince(prev.time)), 15 * 60)
            }
        }

        let valid = samples.filter { sample in
            guard sample.state == .estimating, sample.eta != nil else { return false }
            if let actualReachedAt { return sample.time <= actualReachedAt }
            return true
        }

        guard let first = valid.first, let firstETA = first.eta else {
            return PredictionAccuracy(estimateCount: 0, stallDurationSeconds: stallDuration, actualReachedAt: actualReachedAt)
        }

        guard let actualReachedAt else {
            return PredictionAccuracy(
                estimateCount: valid.count,
                firstEstimateTime: first.time,
                initialETA: firstETA,
                stallDurationSeconds: stallDuration,
                actualReachedAt: nil
            )
        }

        let initialError = firstETA.timeIntervalSince(actualReachedAt)
        let errors = valid.compactMap { s in s.eta.map { abs($0.timeIntervalSince(actualReachedAt)) } }
        let overallMAE = errors.isEmpty ? nil : errors.reduce(0, +) / Double(errors.count)
        let signed = valid.compactMap { s in s.eta.map { $0.timeIntervalSince(actualReachedAt) } }
        let bias = signed.isEmpty ? nil : signed.reduce(0, +) / Double(signed.count)

        let midpoint = first.time.addingTimeInterval(actualReachedAt.timeIntervalSince(first.time) / 2)
        let secondHalf = valid.filter { $0.time >= midpoint }.compactMap { s in
            s.eta.map { abs($0.timeIntervalSince(actualReachedAt)) }
        }
        let secondHalfMAE = secondHalf.isEmpty ? nil : secondHalf.reduce(0, +) / Double(secondHalf.count)

        let finalCutoff = actualReachedAt.addingTimeInterval(-30 * 60)
        let finalWindow = valid.filter { $0.time >= finalCutoff }.compactMap { s in
            s.eta.map { abs($0.timeIntervalSince(actualReachedAt)) }
        }
        let finalMAE = finalWindow.isEmpty ? nil : finalWindow.reduce(0, +) / Double(finalWindow.count)

        return PredictionAccuracy(
            estimateCount: valid.count,
            firstEstimateTime: first.time,
            initialETA: firstETA,
            initialErrorSeconds: initialError,
            overallMAESeconds: overallMAE,
            biasSeconds: bias,
            secondHalfMAESeconds: secondHalfMAE,
            final30MinMAESeconds: finalMAE,
            stallDurationSeconds: stallDuration,
            actualReachedAt: actualReachedAt
        )
    }

    /// Replays a probe's recorded temperature samples through an estimator to build a prediction
    /// timeline (used when a target is first set mid-cook, or when viewing cooks recorded before
    /// live prediction tracking existed).
    public static func replay(
        cook: Cook,
        for key: ChannelKey,
        target overrideTarget: Temperature? = nil,
        ambientMaxAge: TimeInterval = 120,
        makeEstimator: () -> any DoneTimeEstimator = { NewtonEWMAEstimator() }
    ) -> [PredictionSample] {
        guard let probe = cook.probe(key),
              probe.role == .internal,
              let target = overrideTarget ?? probe.target,
              let samples = cook.series[key],
              !samples.isEmpty else { return [] }

        let ambientSamples = probe.pairedAmbient.flatMap { cook.series[$0] } ?? []
        var ambientCursor = 0
        var estimator = makeEstimator()
        var output: [PredictionSample] = []
        output.reserveCapacity(samples.count)

        for sample in samples {
            while ambientCursor + 1 < ambientSamples.count,
                  ambientSamples[ambientCursor + 1].time <= sample.time {
                ambientCursor += 1
            }
            let ambient: Double? = if !ambientSamples.isEmpty,
                                      ambientSamples[ambientCursor].time <= sample.time,
                                      sample.time.timeIntervalSince(ambientSamples[ambientCursor].time) <= ambientMaxAge {
                ambientSamples[ambientCursor].celsius
            } else {
                nil
            }
            estimator.ingest(EstimatorInput(time: sample.time, probeCelsius: sample.celsius, ambientCelsius: ambient))
            let estimate = estimator.estimate(target: target, now: sample.time)
            output.append(PredictionSample(
                time: sample.time,
                targetCelsius: target.celsius,
                probeCelsius: sample.celsius,
                ambientCelsius: ambient,
                estimate: estimate
            ))
        }
        return output
    }
}

public extension Cook {
    /// Recorded predictions for `key`, falling back to a deterministic replay for older cooks
    /// that had a target set before `predictions` were persisted.
    func effectivePredictions(
        for key: ChannelKey,
        makeEstimator: () -> any DoneTimeEstimator = { NewtonEWMAEstimator() }
    ) -> [PredictionSample] {
        if let recorded = predictions[key], !recorded.isEmpty {
            return recorded
        }
        return PredictionAnalysis.replay(cook: self, for: key, makeEstimator: makeEstimator)
    }

    /// True when at least one visible internal probe has a target or recorded prediction history.
    var hasPredictionHistoryOrTarget: Bool {
        visibleProbes.contains { probe in
            probe.role == .internal && (probe.target != nil || !(predictions[probe.key]?.isEmpty ?? true))
        }
    }
}
