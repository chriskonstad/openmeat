import Foundation
import Testing
@testable import CookCore

@Suite("Prediction tracking, analysis, and export")
struct PredictionAnalysisTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let meat = ChannelKey(deviceSerial: "RFX-1", channel: "0")
    let pit = ChannelKey(deviceSerial: "RFX-GW", channel: "1")

    @Test func legacyCookWithoutPredictionsFieldDecodesCleanly() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "title": "Legacy Brisket",
          "startedAt": 0,
          "probes": [],
          "notes": [],
          "series": {}
        }
        """
        let cook = try JSONDecoder().decode(Cook.self, from: Data(json.utf8))
        #expect(cook.title == "Legacy Brisket")
        #expect(cook.predictions.isEmpty)
    }

    @Test func driftDetectsLaterAndSoonerShifts() throws {
        let target = Temperature(fahrenheit: 203).celsius
        let samples = [
            PredictionSample(time: t0, targetCelsius: target, probeCelsius: 60, state: .estimating,
                             eta: t0.addingTimeInterval(3600)),
            PredictionSample(time: t0.addingTimeInterval(10 * 60), targetCelsius: target, probeCelsius: 63, state: .estimating,
                             eta: t0.addingTimeInterval(4200)),
            PredictionSample(time: t0.addingTimeInterval(20 * 60), targetCelsius: target, probeCelsius: 65, state: .estimating,
                             eta: t0.addingTimeInterval(4800)),
        ]
        let drift = try #require(PredictionAnalysis.drift(in: samples, lookback: 15 * 60))
        // Latest is t0+20m (eta t0+4800); latest at or before t0+5m is t0 (eta t0+3600) → +1200s over 20m.
        #expect(abs(drift.deltaSeconds - 1200) < 0.001)
        #expect(abs(drift.windowSeconds - 20 * 60) < 0.001)
    }

    @Test func accuracyComputesInitialErrorSecondHalfMAEAndStallTime() {
        let target = Temperature(fahrenheit: 203).celsius
        let actual = t0.addingTimeInterval(4 * 3600)
        let samples = [
            // t0+30m: predicted 1h early (-3600s)
            PredictionSample(time: t0.addingTimeInterval(1800), targetCelsius: target, probeCelsius: 55,
                             state: .estimating, eta: actual.addingTimeInterval(-3600)),
            // t0+60m..t0+90m: stalled for 30m
            PredictionSample(time: t0.addingTimeInterval(3600), targetCelsius: target, probeCelsius: 70,
                             state: .stalled),
            PredictionSample(time: t0.addingTimeInterval(4200), targetCelsius: target, probeCelsius: 70.1,
                             state: .stalled),
            PredictionSample(time: t0.addingTimeInterval(4800), targetCelsius: target, probeCelsius: 70.2,
                             state: .estimating, eta: actual.addingTimeInterval(-1200)),
            // Second half (>= t0 + 2h15m): off by 300s, then 60s in final 30m
            PredictionSample(time: t0.addingTimeInterval(3 * 3600), targetCelsius: target, probeCelsius: 85,
                             state: .estimating, eta: actual.addingTimeInterval(-300)),
            PredictionSample(time: actual.addingTimeInterval(-600), targetCelsius: target, probeCelsius: 93,
                             state: .estimating, eta: actual.addingTimeInterval(60)),
        ]

        let summary = PredictionAnalysis.accuracy(of: samples, actualReachedAt: actual)
        #expect(summary.estimateCount == 4)
        #expect(summary.initialErrorSeconds == -3600)
        #expect(summary.stallDurationSeconds == 1200)
        #expect(summary.secondHalfMAESeconds == 180) // (300 + 60) / 2
        #expect(summary.final30MinMAESeconds == 60)
    }

    @Test func replayAndPredictionsCSVIncludeFeaturesAndGroundTruthError() {
        var cook = Cook(title: "Pork Butt", startedAt: t0, probes: [
            CookProbe(key: meat, label: "Butt", role: .internal, target: Temperature(celsius: 80), pairedAmbient: pit),
            CookProbe(key: pit, label: "Pit", role: .ambient),
        ])
        // Synthetic heating curve crossing 80 °C around 35 min.
        for minute in 0...40 {
            let time = t0.addingTimeInterval(Double(minute) * 60)
            let temp = 100 - 70 * exp(-0.036 * Double(minute))
            cook.append(Sample(time: time, celsius: temp), to: meat)
            cook.append(Sample(time: time, celsius: 100), to: pit)
        }

        let replayed = cook.effectivePredictions(for: meat)
        #expect(replayed.count == 41)
        #expect(replayed.contains { $0.state == .estimating && $0.eta != nil })
        #expect(replayed.last?.state == .reached)

        let csv = CookExporter.predictionsCSV(cook, unit: .celsius)
        let lines = csv.split(separator: "\n").map(String.init)
        #expect(lines.first?.contains("predicted_remaining_s,actual_reached_at,actual_remaining_s,error_s") == true)
        #expect(lines.count == 42)
        // Rows where state == estimating have a numeric error_s against actual_reached_at.
        let estimatingRows = lines.dropFirst().filter { $0.contains(",estimating,") }
        #expect(!estimatingRows.isEmpty)
    }
}
