import CookCore
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings
    @State private var summaries: [CookSummary] = []
    @State private var allFinishedCooks: [Cook] = []
    @State private var scoreboard: [HorizonError] = []

    var body: some View {
        NavigationStack {
            Group {
                if summaries.isEmpty {
                    ContentUnavailableView("No cooks yet", systemImage: "flame",
                                           description: Text("Finished cooks show up here."))
                        .accessibilityIdentifier(AccessibilityID.History.empty)
                } else {
                    List {
                        if !scoreboard.isEmpty {
                            Section {
                                HorizonErrorStrip(horizons: scoreboard, showsCount: true)
                                    .padding(.vertical, 4)
                            } header: {
                                Text("ETA accuracy, all cooks")
                            } footer: {
                                Text("Average error of finish-time predictions made that long before each probe actually hit its target, and whether they ran early or late. The number is how many probe-cooks contributed.")
                            }
                            .accessibilityIdentifier(AccessibilityID.History.accuracyScoreboard)
                        }
                        Section {
                            ForEach(summaries) { summary in
                                NavigationLink(value: summary.id) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(summary.title).font(.headline)
                                        HStack {
                                            Text(summary.startedAt.formatted(date: .abbreviated, time: .shortened))
                                            if let end = summary.endedAt {
                                                Text("· \(Formatting.duration(end.timeIntervalSince(summary.startedAt)))")
                                            }
                                            if let peak = summary.peakCelsius {
                                                Text("· peak \(Temperature(celsius: peak).formatted(settings.unit))")
                                            }
                                        }
                                        .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .accessibilityIdentifier(AccessibilityID.History.row(summary.title))
                            }
                            .onDelete { offsets in
                                let ids = offsets.map { summaries[$0].id }
                                Task {
                                    for id in ids { try? await model.store.delete(id: id) }
                                    await reload()
                                }
                            }
                        }
                    }
                    .accessibilityIdentifier(AccessibilityID.History.list)
                }
            }
            .navigationTitle("History")
            .toolbar {
                if !allFinishedCooks.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Menu("Export Dataset", systemImage: "square.and.arrow.up") {
                            ShareLink(
                                item: ExportFile.predictionsCSV(cooks: allFinishedCooks, filename: "openmeat-predictions.csv", unit: settings.unit),
                                preview: SharePreview("openmeat-predictions.csv")
                            ) {
                                Label("All Predictions / Training CSV", systemImage: "chart.line.uptrend.xyaxis")
                            }
                            if let jsonFile = ExportFile.cooksJSON(cooks: allFinishedCooks, filename: "openmeat-cooks.json") {
                                ShareLink(item: jsonFile, preview: SharePreview("openmeat-cooks.json")) {
                                    Label("All Cooks (JSON)", systemImage: "curlybraces")
                                }
                            }
                        }
                        .accessibilityIdentifier(AccessibilityID.History.exportDataset)
                    }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                CookDetailView(id: id)
            }
            .task(id: model.activeCook == nil) { await reload() }
            .refreshable { await reload() }
        }
    }

    private func reload() async {
        // The active cook is persisted too; only list finished cooks.
        let finished = ((try? await model.store.summaries()) ?? []).filter { $0.endedAt != nil }
        summaries = finished
        var loaded: [Cook] = []
        for summary in finished {
            if let cook = try? await model.store.load(id: summary.id) {
                loaded.append(cook)
            }
        }
        allFinishedCooks = loaded
        scoreboard = PredictionAnalysis.horizonErrors(across: loaded)
    }
}

struct CookDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings
    let id: UUID
    @State private var cook: Cook?
    @State private var chartMode: CookChartMode = .temperature

    var body: some View {
        ScrollView {
            if let cook {
                VStack(alignment: .leading, spacing: 16) {
                    Text("\(cook.startedAt.formatted(date: .long, time: .shortened)) · \(Formatting.duration(cook.duration(asOf: cook.startedAt)))")
                        .foregroundStyle(.secondary)
                    if cook.hasPredictionHistoryOrTarget {
                        Picker("Chart", selection: $chartMode) {
                            ForEach(CookChartMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier(AccessibilityID.Live.chartMode)
                    }
                    if chartMode == .prediction && cook.hasPredictionHistoryOrTarget {
                        PredictionChartView(cook: cook, unit: settings.unit, now: cook.endedAt ?? cook.startedAt, isLive: false)
                            .frame(height: 320)
                            .accessibilityIdentifier(AccessibilityID.History.detailChart)
                    } else {
                        CookChartView(cook: cook, estimates: [:], unit: settings.unit, now: cook.endedAt ?? cook.startedAt, isLive: false)
                            .frame(height: 320)
                            .accessibilityIdentifier(AccessibilityID.History.detailChart)
                    }
                    PredictionAccuracySection(cook: cook, unit: settings.unit)
                    Text("Notes").font(.headline)
                    NoteList(notes: cook.notes, startedAt: cook.startedAt)
                }
                .padding()
            } else {
                ProgressView()
            }
        }
        .navigationTitle(cook?.title ?? "")
        .toolbar {
            if let cook {
                let stem = ExportFile.safeFilename(cook.title)
                Menu("Export", systemImage: "square.and.arrow.up") {
                    ShareLink(
                        item: ExportFile.readingsCSV(cook: cook, filename: "\(stem).csv", unit: settings.unit),
                        preview: SharePreview("\(stem).csv")
                    ) {
                        Label("Temperatures & Notes (CSV)", systemImage: "tablecells")
                    }
                    if cook.hasPredictionHistoryOrTarget {
                        ShareLink(
                            item: ExportFile.predictionsCSV(cooks: [cook], filename: "\(stem)-predictions.csv", unit: settings.unit),
                            preview: SharePreview("\(stem)-predictions.csv")
                        ) {
                            Label("Predictions / Training Data (CSV)", systemImage: "chart.line.uptrend.xyaxis")
                        }
                    }
                    if let jsonFile = ExportFile.cookJSON(cook: cook, filename: "\(stem).json") {
                        ShareLink(item: jsonFile, preview: SharePreview("\(stem).json")) {
                            Label("Full Cook Data (JSON)", systemImage: "curlybraces")
                        }
                    }
                }
                .accessibilityIdentifier(AccessibilityID.History.export)
            }
        }
        .task { cook = try? await model.store.load(id: id) }
    }
}

/// File-backed `Transferable` wrapper so Share Sheet exports actual named `.csv` and `.json` files.
struct ExportFile: Transferable, Sendable {
    var filename: String
    var data: Data
    var contentType: UTType

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .data) { $0.data }
            .suggestedFileName { $0.filename }
    }

    static func safeFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "cook" : cleaned
    }

    static func readingsCSV(cook: Cook, filename: String, unit: TemperatureUnit) -> ExportFile {
        ExportFile(filename: filename, data: Data(CookExporter.csv(cook, unit: unit).utf8), contentType: .commaSeparatedText)
    }

    static func predictionsCSV(cooks: [Cook], filename: String, unit: TemperatureUnit) -> ExportFile {
        ExportFile(filename: filename, data: Data(CookExporter.predictionsCSV(cooks, unit: unit).utf8), contentType: .commaSeparatedText)
    }

    static func cookJSON(cook: Cook, filename: String) -> ExportFile? {
        guard let data = try? CookExporter.json(cook) else { return nil }
        return ExportFile(filename: filename, data: data, contentType: .json)
    }

    static func cooksJSON(cooks: [Cook], filename: String) -> ExportFile? {
        guard let data = try? CookExporter.json(cooks) else { return nil }
        return ExportFile(filename: filename, data: data, contentType: .json)
    }
}
