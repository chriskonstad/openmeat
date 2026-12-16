import Foundation

public enum CookExporter {
    /// Long-format CSV: `timestamp,elapsed_s,probe,role,temp_<unit>,note` plus `note` rows, then
    /// the done-time prediction made at that reading for internal probes with a target:
    /// `target_<unit>,eta_state,eta,predicted_remaining_s`.
    public static func csv(_ cook: Cook, unit: TemperatureUnit) -> String {
        let iso = Date.ISO8601FormatStyle()
        let u = unit.rawValue
        var rows = ["timestamp,elapsed_s,probe,role,temp_\(u),note,target_\(u),eta_state,eta,predicted_remaining_s"]
        var events: [(Date, String)] = []
        for probe in cook.probes {
            let predictions: [Date: PredictionSample] = probe.role == .internal
                ? Dictionary(cook.effectivePredictions(for: probe.key).map { ($0.time, $0) }, uniquingKeysWith: { _, last in last })
                : [:]
            for sample in cook.series[probe.key] ?? [] {
                let value = formatTemp(sample.temperature, unit: unit)
                var prediction = ",,,"
                if let p = predictions[sample.time] {
                    let eta = p.eta.map { $0.formatted(iso) } ?? ""
                    let remaining = p.eta.map { String(Int(max(0, $0.timeIntervalSince(p.time)).rounded())) } ?? ""
                    prediction = "\(formatTemp(p.targetTemperature, unit: unit)),\(p.state.rawValue),\(eta),\(remaining)"
                }
                events.append((sample.time, "\(escape(probe.label)),\(probe.role.rawValue),\(value),,\(prediction)"))
            }
        }
        for note in cook.notes {
            events.append((note.time, ",,,\(escape(note.text)),,,,"))
        }
        for (time, rest) in events.sorted(by: { $0.0 < $1.0 }) {
            let elapsed = Int(time.timeIntervalSince(cook.startedAt))
            rows.append("\(time.formatted(iso)),\(elapsed),\(rest)")
        }
        return rows.joined(separator: "\n") + "\n"
    }

    /// Flat ML/analysis CSV of done-time predictions and ground-truth errors for one cook.
    public static func predictionsCSV(_ cook: Cook, unit: TemperatureUnit) -> String {
        predictionsCSV([cook], unit: unit)
    }

    /// Flat ML/analysis CSV of done-time predictions across multiple cooks (training dataset export).
    public static func predictionsCSV(_ cooks: [Cook], unit: TemperatureUnit) -> String {
        let iso = Date.ISO8601FormatStyle()
        let u = unit.rawValue
        var rows = [
            "cook_id,cook_title,timestamp,elapsed_s,probe,channel_key,probe_temp_\(u),ambient_temp_\(u),target_temp_\(u),state,method,eta,predicted_remaining_s,actual_reached_at,actual_remaining_s,error_s,rate_per_min_\(u),k_per_s,confidence"
        ]

        for cook in cooks.sorted(by: { $0.startedAt < $1.startedAt }) {
            for probe in cook.probes where probe.role == .internal {
                let samples = cook.effectivePredictions(for: probe.key)
                guard !samples.isEmpty else { continue }
                // Match each prediction against the first time the probe reached that prediction's target.
                let probeSeries = cook.series[probe.key] ?? []
                for p in samples {
                    let elapsed = Int(p.time.timeIntervalSince(cook.startedAt).rounded())
                    let probeTemp = formatTemp(p.probeTemperature, unit: unit)
                    let ambientTemp = p.ambientTemperature.map { formatTemp($0, unit: unit) } ?? ""
                    let targetTemp = formatTemp(p.targetTemperature, unit: unit)
                    let method = p.method?.rawValue ?? ""
                    let etaText = p.eta.map { $0.formatted(iso) } ?? ""
                    let predRemaining = p.eta.map { String(Int(max(0, $0.timeIntervalSince(p.time)).rounded())) } ?? ""

                    let actualReached = probeSeries.first { $0.celsius >= p.targetCelsius }?.time
                    let actualReachedText = actualReached.map { $0.formatted(iso) } ?? ""
                    let actualRemaining = actualReached.map {
                        String(Int(max(0, $0.timeIntervalSince(p.time)).rounded()))
                    } ?? ""
                    // Signed error: positive = predicted too late, negative = predicted too early.
                    let errorSeconds: String = if let eta = p.eta, let actualReached {
                        String(Int(eta.timeIntervalSince(actualReached).rounded()))
                    } else {
                        ""
                    }

                    let rate = p.celsiusPerMinute.map {
                        Temperature.deltaCelsius($0, in: unit)
                            .formatted(.number.precision(.fractionLength(3)).grouping(.never))
                    } ?? ""
                    let k = p.k.map { String(format: "%.7g", $0) } ?? ""
                    let conf = p.confidence.formatted(.number.precision(.fractionLength(3)).grouping(.never))

                    rows.append([
                        cook.id.uuidString,
                        escape(cook.title),
                        p.time.formatted(iso),
                        String(elapsed),
                        escape(probe.label),
                        escape(probe.key.description),
                        probeTemp,
                        ambientTemp,
                        targetTemp,
                        p.state.rawValue,
                        method,
                        etaText,
                        predRemaining,
                        actualReachedText,
                        actualRemaining,
                        errorSeconds,
                        rate,
                        k,
                        conf,
                    ].joined(separator: ","))
                }
            }
        }
        return rows.joined(separator: "\n") + "\n"
    }

    public static func json(_ cook: Cook) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(cook)
    }

    public static func json(_ cooks: [Cook]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(cooks)
    }

    private static func formatTemp(_ temp: Temperature, unit: TemperatureUnit) -> String {
        temp.value(in: unit).formatted(.number.precision(.fractionLength(1)).grouping(.never))
    }

    private static func escape(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
