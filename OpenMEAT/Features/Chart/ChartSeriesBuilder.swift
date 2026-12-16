import CookCore
import Foundation

struct ChartPoint: Identifiable, Hashable {
    var id: Date { time }
    var time: Date
    /// In the display unit.
    var value: Double
}

struct ChartSeries: Identifiable, Hashable {
    var id: ChannelKey { key }
    var key: ChannelKey
    var label: String
    var role: ProbeRole
    var colorIndex: Int
    var target: Double?
    var points: [ChartPoint]
}

/// Pure chart data preparation (downsampling, visibility, scrub lookups). Unit tested.
enum ChartSeriesBuilder {
    /// Series for visible probes, LTTB-downsampled to `maxPointsPerSeries` within `window` (plus one
    /// point either side so lines run to the edges).
    static func series(for cook: Cook, unit: TemperatureUnit, hidden: Set<ChannelKey> = [],
                       window: ClosedRange<Date>? = nil, maxPointsPerSeries: Int = 600) -> [ChartSeries] {
        cook.visibleProbes.filter { !hidden.contains($0.key) }.map { probe in
            var samples = cook.series[probe.key] ?? []
            if let window {
                let lower = samples.lastIndex { $0.time < window.lowerBound } ?? samples.startIndex
                let upper = samples.firstIndex { $0.time > window.upperBound }.map { $0 + 1 } ?? samples.endIndex
                samples = lower < upper ? Array(samples[lower..<upper]) : []
            }
            let reduced = LTTB.downsample(samples, to: maxPointsPerSeries)
            return ChartSeries(
                key: probe.key, label: probe.label, role: probe.role, colorIndex: probe.colorIndex,
                target: probe.target?.value(in: unit),
                points: reduced.map { ChartPoint(time: $0.time, value: $0.temperature.value(in: unit)) })
        }
    }

    /// Most recent value at or before `time` (for the scrub tooltip), or nil if before the first point.
    static func value(at time: Date, in series: ChartSeries) -> Double? {
        let points = series.points
        var low = 0, high = points.count - 1, found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if points[mid].time <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found.map { points[$0].value }
    }

    /// Full-resolution lookup: most recent sample at or before `time`.
    static func sample(at time: Date, in samples: [Sample]) -> Sample? {
        var low = 0, high = samples.count - 1, found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if samples[mid].time <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found.map { samples[$0] }
    }

    /// The note closest to `time`, if within `tolerance` seconds (scrubbing near a marker).
    static func note(near time: Date, in notes: [CookNote], tolerance: TimeInterval) -> CookNote? {
        notes.map { ($0, abs($0.time.timeIntervalSince(time))) }
            .filter { $0.1 <= tolerance }
            .min { $0.1 < $1.1 }?.0
    }

    /// Tick spacing giving ~4–6 labels across the visible window.
    static func tickStride(visibleLength: TimeInterval) -> TimeInterval {
        let candidates: [TimeInterval] = [5, 10, 15, 30, 60, 120, 180, 240, 360, 720].map { $0 * 60 }
        return candidates.first { visibleLength / $0 <= 6 } ?? candidates.last!
    }

    /// Tick dates across the whole scrollable domain. Clock mode aligns to round clock times
    /// (10:00, 10:15…); elapsed mode aligns to the cook start (+0, +15m…).
    static func axisTicks(from start: Date, to end: Date, visibleLength: TimeInterval, alignedToStart: Bool,
                          calendar: Calendar = .current) -> [Date] {
        guard end > start else { return [] }
        let stride = tickStride(visibleLength: visibleLength)
        var first: Date
        if alignedToStart {
            first = start
        } else {
            // Align to multiples of the stride within the local day.
            let dayStart = calendar.startOfDay(for: start)
            let offset = start.timeIntervalSince(dayStart)
            first = dayStart.addingTimeInterval((offset / stride).rounded(.up) * stride)
        }
        var ticks: [Date] = []
        while first <= end, ticks.count < 2_000 {
            ticks.append(first)
            first = first.addingTimeInterval(stride)
        }
        return ticks
    }

    /// Y domain covering visible values and targets, padded, never narrower than `minimumSpan`.
    static func yDomain(_ series: [ChartSeries], minimumSpan: Double = 20) -> ClosedRange<Double> {
        let values = series.flatMap { $0.points.map(\.value) + ($0.target.map { [$0] } ?? []) }
        guard let lo = values.min(), let hi = values.max() else { return 0...100 }
        let pad = max((hi - lo) * 0.08, 2)
        var domain = (lo - pad)...(hi + pad)
        if domain.upperBound - domain.lowerBound < minimumSpan {
            let mid = (lo + hi) / 2
            domain = (mid - minimumSpan / 2)...(mid + minimumSpan / 2)
        }
        return domain
    }

    /// Clamps a requested visible length (seconds) to [10 min, whole cook].
    static func clampVisibleLength(_ length: TimeInterval, cookDuration: TimeInterval) -> TimeInterval {
        let maxLength = max(cookDuration, 10 * 60)
        return min(max(length, 10 * 60), maxLength)
    }
}

// MARK: - Prediction (ETA over time) chart series

struct PredictionSegment: Identifiable, Hashable {
    var id: String
    var points: [ChartPoint]
}

struct PredictionStallSpan: Identifiable, Hashable {
    var id: String
    var start: Date
    var end: Date
}

struct PredictionChartSeries: Identifiable, Hashable {
    var id: ChannelKey { key }
    var key: ChannelKey
    var label: String
    var colorIndex: Int
    var target: Temperature?
    /// Contiguous `.estimating` runs. Values are predicted finish offset in seconds since `cook.startedAt`.
    var segments: [PredictionSegment]
    /// Detected `.stalled` spans so the chart explains gaps in the ETA curve.
    var stallSpans: [PredictionStallSpan]
    /// Actual target crossing offset in seconds since `cook.startedAt`, when reached.
    var actualFinishOffset: Double?
    /// Latest point across all segments, if any.
    var latestPoint: ChartPoint? { segments.last?.points.last }
}

/// Pure preparation for the ETA-over-time chart (finish time vs. when the prediction was made).
enum PredictionSeriesBuilder {
    static func series(
        for cook: Cook,
        hidden: Set<ChannelKey> = [],
        window: ClosedRange<Date>? = nil,
        maxPointsPerSeries: Int = 500
    ) -> [PredictionChartSeries] {
        let start = cook.startedAt
        return cook.visibleProbes
            .filter { $0.role == .internal && !hidden.contains($0.key) }
            .compactMap { probe in
                var samples = cook.effectivePredictions(for: probe.key)
                guard !samples.isEmpty || probe.target != nil else { return nil }
                if let window, !samples.isEmpty {
                    let lower = samples.lastIndex { $0.time < window.lowerBound } ?? samples.startIndex
                    let upper = samples.firstIndex { $0.time > window.upperBound }.map { $0 + 1 } ?? samples.endIndex
                    samples = lower < upper ? Array(samples[lower..<upper]) : []
                }

                // Split `.estimating` points into contiguous segments (broken by stall / unavailable / target change).
                var rawSegments: [[Sample]] = []
                var currentRun: [Sample] = []
                var previousTarget: Double?

                var stallSpans: [PredictionStallSpan] = []
                var stallStart: Date?
                var stallLast: Date?

                for sample in samples {
                    if sample.state == .stalled {
                        stallStart = stallStart ?? sample.time
                        stallLast = sample.time
                    } else if let sStart = stallStart {
                        let sEnd = max(sample.time, stallLast ?? sStart)
                        if sEnd > sStart {
                            stallSpans.append(PredictionStallSpan(
                                id: "\(probe.key)-\(sStart.timeIntervalSince1970)",
                                start: sStart,
                                end: sEnd
                            ))
                        }
                        stallStart = nil
                        stallLast = nil
                    }

                    if sample.state == .estimating, let eta = sample.eta {
                        if let prevTarget = previousTarget, abs(prevTarget - sample.targetCelsius) > 0.01, !currentRun.isEmpty {
                            rawSegments.append(currentRun)
                            currentRun = []
                        }
                        previousTarget = sample.targetCelsius
                        // Reuse `Sample` (time, scalar) so LTTB downsampling works directly on ETA offsets.
                        currentRun.append(Sample(time: sample.time, celsius: eta.timeIntervalSince(start)))
                    } else if !currentRun.isEmpty {
                        rawSegments.append(currentRun)
                        currentRun = []
                    }
                }
                if !currentRun.isEmpty {
                    rawSegments.append(currentRun)
                }
                if let sStart = stallStart, let sLast = stallLast, sLast > sStart {
                    stallSpans.append(PredictionStallSpan(
                        id: "\(probe.key)-\(sStart.timeIntervalSince1970)",
                        start: sStart,
                        end: sLast
                    ))
                }

                let budgetPerSegment = max(20, maxPointsPerSeries / max(rawSegments.count, 1))
                let segments = rawSegments.enumerated().map { index, run in
                    let reduced = LTTB.downsample(run, to: budgetPerSegment)
                    return PredictionSegment(
                        id: "\(probe.key)-seg-\(index)",
                        points: reduced.map { ChartPoint(time: $0.time, value: $0.celsius) }
                    )
                }

                let actualOffset = cook.targetReachedAt(probe.key)?.timeIntervalSince(start)
                return PredictionChartSeries(
                    key: probe.key,
                    label: probe.label,
                    colorIndex: probe.colorIndex,
                    target: probe.target,
                    segments: segments,
                    stallSpans: stallSpans,
                    actualFinishOffset: actualOffset
                )
            }
    }

    /// Binary search: latest `PredictionSample` at or before `time`.
    static func prediction(at time: Date, in samples: [PredictionSample]) -> PredictionSample? {
        var low = 0, high = samples.count - 1, found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if samples[mid].time <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found.map { samples[$0] }
    }

    /// Y domain (in seconds since `cook.startedAt`) covering all visible ETA trajectories and actual
    /// finish lines, padded and never narrower than 30 minutes.
    static func yDomain(_ series: [PredictionChartSeries], minimumSpan: TimeInterval = 30 * 60) -> ClosedRange<Double> {
        let values = series.flatMap { s in
            s.segments.flatMap { $0.points.map(\.value) } + (s.actualFinishOffset.map { [$0] } ?? [])
        }
        guard let lo = values.min(), let hi = values.max() else { return 0...(2 * 3600) }
        let pad = max((hi - lo) * 0.1, 5 * 60)
        var domain = max(0, lo - pad)...(hi + pad)
        if domain.upperBound - domain.lowerBound < minimumSpan {
            let mid = (lo + hi) / 2
            let lower = max(0, mid - minimumSpan / 2)
            domain = lower...(lower + minimumSpan)
        }
        return domain
    }

    /// Aligned Y-axis tick values (seconds since `cook.startedAt`) for ~4–5 labels.
    static func yTicks(
        domain: ClosedRange<Double>,
        startedAt: Date,
        alignedToStart: Bool,
        calendar: Calendar = .current
    ) -> [Double] {
        let span = domain.upperBound - domain.lowerBound
        guard span > 0 else { return [] }
        let stride = ChartSeriesBuilder.tickStride(visibleLength: span)
        var ticks: [Double] = []
        if alignedToStart {
            var current = (domain.lowerBound / stride).rounded(.up) * stride
            while current <= domain.upperBound, ticks.count < 20 {
                ticks.append(current)
                current += stride
            }
        } else {
            let loDate = startedAt.addingTimeInterval(domain.lowerBound)
            let hiDate = startedAt.addingTimeInterval(domain.upperBound)
            let dayStart = calendar.startOfDay(for: loDate)
            let offset = loDate.timeIntervalSince(dayStart)
            var current = dayStart.addingTimeInterval((offset / stride).rounded(.up) * stride)
            while current <= hiDate, ticks.count < 20 {
                ticks.append(current.timeIntervalSince(startedAt))
                current = current.addingTimeInterval(stride)
            }
        }
        return ticks
    }
}
