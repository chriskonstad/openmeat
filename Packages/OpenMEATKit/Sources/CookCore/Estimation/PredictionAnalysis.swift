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
        self.secondHalfMAESeconds = secondHalfMAESeconds
        self.final30MinMAESeconds = final30MinMAESeconds
        self.stallDurationSeconds = stallDurationSeconds
        self.actualReachedAt = actualReachedAt
    }
}

public enum PredictionAnalysis {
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
