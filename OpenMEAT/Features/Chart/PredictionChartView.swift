import Charts
import CookCore
import SwiftUI

enum CookChartMode: String, CaseIterable, Identifiable {
    case temperature
    case prediction

    var id: String { rawValue }
    var title: String {
        switch self {
        case .temperature: "Temperature"
        case .prediction: "Finish ETA"
        }
    }
}

/// Interactive done-time prediction chart:
/// - X axis: cook timeline (when each prediction was made), scrollable, zoomable, scrubbable
/// - Y axis: predicted finish time (clock time or total cook duration) — a flat horizontal line
///   means a steady prediction; climbing means the finish time is slipping later (e.g. stall)
/// - dashed horizontal reference line at the actual finish time once a probe reaches target
/// - shaded vertical bands where a stall was detected, plus note flags along the top
struct PredictionChartView: View {
    @Environment(AppSettings.self) private var settings
    let cook: Cook
    let unit: TemperatureUnit
    let now: Date
    let isLive: Bool

    @State private var hidden: Set<ChannelKey> = []
    @State private var visibleLength: TimeInterval = 30 * 60
    @State private var fitAll = true
    @State private var followLive = true
    @State private var scrollPosition: Date = .distantPast
    @State private var programmaticScroll = false
    @State private var selectedTime: Date?
    @State private var focusedNoteID: UUID?
    @State private var plotWidth: CGFloat = 300
    @State private var pinchBase: TimeInterval?

    private var start: Date { cook.startedAt }
    private var end: Date { max(cook.endedAt ?? now, start.addingTimeInterval(60)) }
    private var duration: TimeInterval { end.timeIntervalSince(start) }
    private var effectiveLength: TimeInterval {
        fitAll ? duration : ChartSeriesBuilder.clampVisibleLength(visibleLength, cookDuration: duration)
    }
    private var trailingPad: TimeInterval { effectiveLength * 0.03 }
    private var domainEnd: Date { end.addingTimeInterval(trailingPad) }
    private var liveEdge: Date { max(start, domainEnd.addingTimeInterval(-effectiveLength)) }

    var body: some View {
        let margin = effectiveLength
        let window = scrollPosition.addingTimeInterval(-margin)...scrollPosition.addingTimeInterval(effectiveLength + margin)
        let series = PredictionSeriesBuilder.series(for: cook, hidden: hidden, window: window)
        let hasAnyEstimates = series.contains { !$0.segments.isEmpty }
        VStack(alignment: .leading, spacing: 8) {
            PredictionChartReadout(
                cook: cook,
                unit: unit,
                selectedTime: selectedTime,
                isLive: isLive,
                elapsed: settings.chartShowsElapsedTime,
                note: shownNote,
                isNotePinned: focusedNoteID != nil,
                onDismissNote: { focusedNoteID = nil },
                hidden: $hidden
            )
            if hasAnyEstimates {
                chart(series)
            } else {
                ContentUnavailableView(
                    "Warming up estimate",
                    systemImage: "hourglass",
                    description: Text("Predicted finish times appear here after ~10 minutes of readings once a target is set.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background.secondary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onAppear {
            // Default to the whole cook so the full ETA trajectory is visible immediately.
            fitAll = true
            jumpToLive()
        }
        .onChange(of: now) {
            if followLive { jumpToLive() }
        }
        .onChange(of: scrollPosition) { _, newValue in
            if programmaticScroll {
                programmaticScroll = false
                return
            }
            followLive = newValue >= liveEdge.addingTimeInterval(-effectiveLength * 0.02)
        }
    }

    private var notePositions: [(CookNote, CGFloat)] {
        let visibleStart = max(scrollPosition, start)
        return cook.notes.map { note in
            (note, CGFloat(note.time.timeIntervalSince(visibleStart) / max(effectiveLength, 1)) * plotWidth)
        }
    }

    private var noteRows: [UUID: Int] {
        Dictionary(uniqueKeysWithValues: NoteFlagLayout.place(notePositions, plotWidth: plotWidth).map { ($0.note.id, $0.row) })
    }

    private var shownNote: CookNote? {
        if let focusedNoteID, let note = cook.notes.first(where: { $0.id == focusedNoteID }) { return note }
        guard let selectedTime else { return nil }
        return ChartSeriesBuilder.note(near: selectedTime, in: cook.notes, tolerance: effectiveLength * 0.03)
    }

    private func jumpToLive() {
        followLive = true
        let target = liveEdge
        guard abs(target.timeIntervalSince(scrollPosition)) > 0.5 else { return }
        programmaticScroll = true
        scrollPosition = target
    }

    private func chart(_ series: [PredictionChartSeries]) -> some View {
        let xTicks = ChartSeriesBuilder.axisTicks(
            from: start,
            to: domainEnd,
            visibleLength: effectiveLength,
            alignedToStart: settings.chartShowsElapsedTime
        )
        let yDomain = PredictionSeriesBuilder.yDomain(series)
        let yTicks = PredictionSeriesBuilder.yTicks(
            domain: yDomain,
            startedAt: start,
            alignedToStart: settings.chartShowsElapsedTime
        )

        return Chart {
            ForEach(series) { s in
                let color = ProbePalette.color(s.colorIndex)
                ForEach(s.stallSpans) { span in
                    RectangleMark(
                        xStart: .value("Stall start", span.start),
                        xEnd: .value("Stall end", span.end),
                        yStart: .value("Min", yDomain.lowerBound),
                        yEnd: .value("Max", yDomain.upperBound)
                    )
                    .foregroundStyle(color.opacity(0.08))
                }
                if let actual = s.actualFinishOffset {
                    RuleMark(y: .value("Actual finish", actual))
                        .foregroundStyle(color.opacity(0.65))
                        .lineStyle(StrokeStyle(lineWidth: 1.25, dash: [4, 3]))
                }
                ForEach(s.segments) { segment in
                    ForEach(segment.points) { point in
                        LineMark(
                            x: .value("Time", point.time),
                            y: .value("Predicted finish", point.value),
                            series: .value("Segment", segment.id)
                        )
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: 2.5))
                        .interpolationMethod(.monotone)
                    }
                }
                if let last = s.latestPoint {
                    PointMark(x: .value("Time", last.time), y: .value("Predicted finish", last.value))
                        .symbol {
                            Circle()
                                .fill(color)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                        }
                }
            }
            ForEach(cook.notes) { note in
                let isFocused = note.id == shownNote?.id
                RuleMark(x: .value("Note", note.time))
                    .foregroundStyle(.primary.opacity(isFocused ? 0.7 : 0.3))
                    .lineStyle(StrokeStyle(lineWidth: isFocused ? 1.5 : 1, dash: [3, 3]))
                    .annotation(position: .overlay, alignment: .top, spacing: 0,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        NoteFlag(text: note.text, isFocused: isFocused)
                            .offset(y: CGFloat(noteRows[note.id] ?? 0) * 22)
                    }
            }
            if let selectedTime {
                RuleMark(x: .value("Selected", selectedTime))
                    .foregroundStyle(.primary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartYScale(domain: yDomain)
        .chartXScale(domain: start...max(domainEnd, start.addingTimeInterval(effectiveLength)))
        .chartScrollableAxes(.horizontal)
        .chartXVisibleDomain(length: effectiveLength)
        .chartScrollPosition(x: $scrollPosition)
        .chartXSelection(value: $selectedTime)
        .chartXAxis {
            AxisMarks(values: xTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisTick()
                if let date = value.as(Date.self), isLabelSafelyVisible(date) {
                    AxisValueLabel {
                        Text(xAxisLabel(date)).font(.caption2.monospacedDigit())
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: yTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel {
                    if let offset = value.as(Double.self) {
                        Text(yAxisLabel(offset)).font(.caption2.monospacedDigit())
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            plotWidth = max(width - 56, 100)
        }
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    let base = pinchBase ?? effectiveLength
                    pinchBase = base
                    fitAll = false
                    visibleLength = ChartSeriesBuilder.clampVisibleLength(base / value.magnification, cookDuration: duration)
                    if followLive { jumpToLive() }
                }
                .onEnded { _ in pinchBase = nil }
        )
        .onTapGesture(count: 2) {
            fitAll.toggle()
            if !fitAll { visibleLength = 30 * 60 }
            jumpToLive()
        }
        .simultaneousGesture(SpatialTapGesture(count: 1, coordinateSpace: .local).onEnded { value in
            let hit = NoteFlagLayout.hit(x: value.location.x, positions: notePositions, tolerance: 26)
            focusedNoteID = hit.map { $0.id == focusedNoteID ? nil : $0.id } ?? nil
        })
        .overlay(alignment: .topTrailing) {
            if isLive, !followLive {
                Button("Live", systemImage: "forward.end.fill") { jumpToLive() }
                    .font(.caption.bold())
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func isLabelSafelyVisible(_ date: Date) -> Bool {
        let visibleStart = max(scrollPosition, start)
        let inset = effectiveLength * 0.09
        let visibleEnd = min(visibleStart.addingTimeInterval(effectiveLength), domainEnd)
        return date >= visibleStart.addingTimeInterval(inset) && date <= visibleEnd.addingTimeInterval(-inset)
    }

    private func xAxisLabel(_ date: Date) -> String {
        if settings.chartShowsElapsedTime {
            return Formatting.elapsedAxis(date.timeIntervalSince(start))
        }
        return date.formatted(.dateTime.hour(.defaultDigits(amPM: .narrow)).minute())
    }

    private func yAxisLabel(_ offsetSeconds: Double) -> String {
        if settings.chartShowsElapsedTime {
            return "+" + Formatting.elapsedAxis(offsetSeconds)
        }
        return start.addingTimeInterval(offsetSeconds)
            .formatted(.dateTime.hour(.defaultDigits(amPM: .narrow)).minute())
    }
}

private struct PredictionChartReadout: View {
    @Environment(AppSettings.self) private var settings
    let cook: Cook
    let unit: TemperatureUnit
    let selectedTime: Date?
    let isLive: Bool
    let elapsed: Bool
    let note: CookNote?
    let isNotePinned: Bool
    let onDismissNote: () -> Void
    @Binding var hidden: Set<ChannelKey>

    private var targetedProbes: [CookProbe] {
        cook.visibleProbes.filter { probe in
            probe.role == .internal && (probe.target != nil || !(cook.predictions[probe.key]?.isEmpty ?? true))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let note {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "note.text")
                    Text(timeLabel(note.time)).monospacedDigit().foregroundStyle(.secondary)
                    Text(note.text).fontWeight(.semibold).frame(maxWidth: .infinity, alignment: .leading)
                    if isNotePinned {
                        Button("Close note", systemImage: "xmark.circle.fill", action: onDismissNote)
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(alignment: .firstTextBaseline) {
                if let selectedTime {
                    Text("Predicted finish as of " + timeLabel(selectedTime))
                        .font(.caption.monospacedDigit().weight(.semibold))
                } else {
                    Text("Flat = steady ETA · Rising = slipping later · Dashed = actual finish")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer()
                @Bindable var settings = settings
                Picker("Axis", selection: $settings.chartShowsElapsedTime) {
                    Text("Clock").tag(false)
                    Text("Elapsed").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .controlSize(.mini)
            }
            FlowLayout(spacing: 6) {
                ForEach(targetedProbes) { probe in
                    chip(probe)
                }
            }
        }
    }

    private func timeLabel(_ time: Date) -> String {
        let clock = time.formatted(date: .omitted, time: .shortened)
        let since = "+" + Formatting.duration(time.timeIntervalSince(cook.startedAt))
        return elapsed ? "\(since) · \(clock)" : "\(clock) · \(since)"
    }

    private func chip(_ probe: CookProbe) -> some View {
        let isHidden = hidden.contains(probe.key)
        let samples = cook.effectivePredictions(for: probe.key)
        let sample = selectedTime.map { PredictionSeriesBuilder.prediction(at: $0, in: samples) } ?? samples.last
        let actual = cook.targetReachedAt(probe.key)

        let etaText: String = switch sample?.state {
        case .estimating:
            if let eta = sample?.eta {
                elapsed
                    ? "+" + Formatting.duration(eta.timeIntervalSince(cook.startedAt))
                    : eta.formatted(date: .omitted, time: .shortened)
            } else {
                "—"
            }
        case .stalled: "Stall"
        case .warmingUp: "Warming up"
        case .reached: "Done"
        case .unavailable, nil: "—"
        }

        let detailText: String? = if let eta = sample?.eta, sample?.state == .estimating, let actual {
            "(\(Formatting.predictionError(eta.timeIntervalSince(actual))))"
        } else if selectedTime == nil, let drift = PredictionAnalysis.drift(in: samples) {
            "(\(Formatting.etaDrift(drift)))"
        } else {
            nil
        }

        return Button {
            if isHidden { hidden.remove(probe.key) } else { hidden.insert(probe.key) }
        } label: {
            HStack(spacing: 5) {
                ProbeSwatch(colorIndex: probe.colorIndex, role: probe.role)
                Text(probe.label).foregroundStyle(.secondary)
                Text(etaText).monospacedDigit().fontWeight(.medium)
                if let detailText {
                    Text(detailText).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .opacity(isHidden ? 0.35 : 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.background.secondary, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Per-probe estimator evaluation summary for History Detail (and finished probes).
struct PredictionAccuracySection: View {
    let cook: Cook
    let unit: TemperatureUnit

    private struct Row {
        var probe: CookProbe
        var accuracy: PredictionAccuracy
        var curve: [PredictionErrorPoint]
        var horizons: [HorizonError]
    }

    private var rows: [Row] {
        cook.probes
            .filter { $0.role == .internal }
            .compactMap { probe in
                let samples = cook.effectivePredictions(for: probe.key)
                guard !samples.isEmpty else { return nil }
                let reached = cook.targetReachedAt(probe.key)
                let accuracy = PredictionAnalysis.accuracy(of: samples, actualReachedAt: reached)
                guard accuracy.estimateCount > 0 || accuracy.stallDurationSeconds > 0 else { return nil }
                let curve = reached.map { PredictionAnalysis.errorCurve(of: samples, actualReachedAt: $0) } ?? []
                let horizons = reached.map { PredictionAnalysis.horizonErrors(of: samples, actualReachedAt: $0) } ?? []
                return Row(probe: probe, accuracy: accuracy, curve: curve, horizons: horizons)
            }
    }

    var body: some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Estimator Accuracy").font(.headline)
                ForEach(rows, id: \.probe.key) { item in
                    card(item)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(AccessibilityID.History.accuracySummary)
        }
    }

    private func card(_ row: Row) -> some View {
        let probe = row.probe
        let accuracy = row.accuracy
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                ProbeSwatch(colorIndex: probe.colorIndex, role: probe.role)
                Text(probe.label).font(.subheadline.weight(.semibold))
                if let target = probe.target {
                    Text("→ \(target.formatted(unit))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let actual = accuracy.actualReachedAt {
                    Text("Finished \(actual.formatted(date: .omitted, time: .shortened))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Target not reached")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            FlowLayout(spacing: 12) {
                if let initialError = accuracy.initialErrorSeconds {
                    metric("First ETA", Formatting.predictionError(initialError))
                } else if let initialETA = accuracy.initialETA {
                    metric("First ETA", initialETA.formatted(date: .omitted, time: .shortened))
                }
                if let overall = accuracy.overallMAESeconds {
                    metric("Avg error", "±\(Formatting.duration(overall))")
                }
                if let bias = accuracy.biasSeconds {
                    metric("Bias", Formatting.predictionError(bias))
                }
                if let secondHalf = accuracy.secondHalfMAESeconds {
                    metric("2nd-half MAE", "±\(Formatting.duration(secondHalf))")
                }
                if let final30 = accuracy.final30MinMAESeconds {
                    metric("Last 30m MAE", "±\(Formatting.duration(final30))")
                }
                if accuracy.stallDurationSeconds >= 60 {
                    metric("Stall time", Formatting.duration(accuracy.stallDurationSeconds))
                }
                metric("Predictions", "\(accuracy.estimateCount)")
            }
            if !row.horizons.isEmpty {
                HorizonErrorStrip(horizons: row.horizons)
            }
            if row.curve.count >= 2 {
                PredictionErrorChart(curve: row.curve, colorIndex: probe.colorIndex)
                    .frame(height: 150)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit().weight(.semibold))
        }
    }
}


/// Signed ETA error (y) against how long before the real finish each prediction was made (x).
/// The ideal estimator hugs the zero line and converges toward it as the finish approaches.
struct PredictionErrorChart: View {
    let curve: [PredictionErrorPoint]
    let colorIndex: Int

    var body: some View {
        let color = ProbePalette.color(colorIndex)
        let points = Self.thinned(curve, maxPoints: 300)
        VStack(alignment: .leading, spacing: 4) {
            Text("ETA error vs. time to finish")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Chart {
                RuleMark(y: .value("On time", 0))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                    AreaMark(
                        x: .value("Before finish", -point.actualRemainingSeconds / 60),
                        yStart: .value("Zero", 0),
                        yEnd: .value("Error", point.errorSeconds / 60)
                    )
                    .foregroundStyle(color.opacity(0.15))
                    LineMark(
                        x: .value("Before finish", -point.actualRemainingSeconds / 60),
                        y: .value("Error", point.errorSeconds / 60)
                    )
                    .foregroundStyle(color)
                    .interpolationMethod(.monotone)
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let minutes = value.as(Double.self) {
                            Text(minutes >= 0 ? "done" : "-\(Formatting.duration(-minutes * 60))")
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let minutes = value.as(Double.self) {
                            Text(minutes == 0 ? "0" : "\(minutes > 0 ? "+" : "-")\(Formatting.duration(abs(minutes) * 60))")
                        }
                    }
                }
            }
            Text("Above zero = predicted too late · below = too early")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("ETA error chart")
    }

    /// Even stride decimation keeping the final point (the error right before the finish).
    static func thinned(_ curve: [PredictionErrorPoint], maxPoints: Int) -> [PredictionErrorPoint] {
        guard curve.count > maxPoints, maxPoints >= 2 else { return curve }
        let step = Double(curve.count - 1) / Double(maxPoints - 1)
        return (0..<maxPoints).map { curve[Int((Double($0) * step).rounded())] }
    }
}

/// "How wrong were we at 2h / 1h / 30m / 15m out" chips.
struct HorizonErrorStrip: View {
    let horizons: [HorizonError]
    var showsCount = false

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(horizons) { h in
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(Formatting.duration(h.horizonSeconds)) out\(showsCount ? " · \(h.count)" : "")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("±\(Formatting.duration(h.maeSeconds))")
                        .font(.caption.monospacedDigit().weight(.semibold))
                    Text(Formatting.predictionError(h.biasSeconds))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.background.tertiary, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}
