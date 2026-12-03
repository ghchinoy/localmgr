import Foundation
import Combine

struct TelemetryRecord: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var timestamp: Date
    var modelName: String
    var engine: String
    var ttftMs: Double
    var tps: Double
    var promptTokens: Int
    var completionTokens: Int
    var cachedTokens: Int
    var thermalState: String
}

struct ModelTelemetrySummary: Identifiable {
    var id: String { modelName }
    var modelName: String
    var totalRequests: Int
    var totalTokens: Int
    var avgTTFT: Double
    var avgTPS: Double
    var avgKVHitRate: Double
}

@MainActor
class TelemetryStore: ObservableObject {
    @Published var records: [TelemetryRecord] = []
    @Published var expandedRecords: [ExpandedTelemetryRecord] = []
    @Published var modelSummaries: [String: ModelTelemetrySummary] = [:]
    @Published var recommendations: [ParameterRecommendation] = []

    private let fileManager = FileManager.default
    private var sqliteEngine: SQLiteTelemetryEngine?
    private let parameterAdvisor = ParameterAdvisor()

    private var telemetryDirURL: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("LocalMgr/Telemetry", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var legacyJSONLURL: URL {
        return telemetryDirURL.appendingPathComponent("history.jsonl")
    }

    init() {
        let dir = telemetryDirURL
        let engine = SQLiteTelemetryEngine(directoryURL: dir)
        self.sqliteEngine = engine
        
        // Migrate legacy history.jsonl if present on first boot
        engine.migrateFromJSONL(jsonlURL: legacyJSONLURL)
        
        loadHistory()
    }

    // MARK: - Expanded Telemetry Recording (OTel GenAI Aligned)

    func recordExpanded(
        modelName: String,
        engine: String,
        ttftMs: Double,
        durationMs: Double,
        promptTokens: Int,
        completionTokens: Int,
        cachedTokens: Int,
        reasoningTokens: Int = 0,
        activeContextLength: Int = 8192,
        thermalState: String,
        promptText: String? = nil
    ) {
        let tps = (durationMs > 0 && completionTokens > 0) ? (Double(completionTokens) / (durationMs / 1000.0)) : 0.0
        let itlMs = (durationMs > 0 && completionTokens > 1) ? ((durationMs - ttftMs) / Double(completionTokens - 1)) : 0.0
        let contentHash = promptText.map { SQLiteTelemetryEngine.computeContentHash($0) }

        let expRec = ExpandedTelemetryRecord(
            timestamp: Date(),
            modelName: modelName,
            engine: engine,
            ttftMs: ttftMs,
            durationMs: durationMs,
            tps: tps,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cachedTokens: cachedTokens,
            reasoningTokens: reasoningTokens,
            activeContextLength: activeContextLength,
            interTokenLatencyMs: max(0.0, itlMs),
            thermalState: thermalState,
            promptContentHash: contentHash
        )

        let legacyRec = TelemetryRecord(
            id: expRec.id,
            timestamp: expRec.timestamp,
            modelName: expRec.modelName,
            engine: expRec.engine,
            ttftMs: expRec.ttftMs,
            tps: expRec.tps,
            promptTokens: expRec.promptTokens,
            completionTokens: expRec.completionTokens,
            cachedTokens: expRec.cachedTokens,
            thermalState: expRec.thermalState
        )

        records.append(legacyRec)
        expandedRecords.append(expRec)
        recomputeSummaries()
        sqliteEngine?.insert(expRec)
    }

    // Legacy overload for backwards compatibility
    func record(
        modelName: String,
        engine: String,
        ttftMs: Double,
        durationMs: Double,
        promptTokens: Int,
        completionTokens: Int,
        cachedTokens: Int,
        thermalState: String
    ) {
        recordExpanded(
            modelName: modelName,
            engine: engine,
            ttftMs: ttftMs,
            durationMs: durationMs,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cachedTokens: cachedTokens,
            reasoningTokens: 0,
            activeContextLength: 8192,
            thermalState: thermalState,
            promptText: nil
        )
    }

    func clearHistory() {
        records.removeAll()
        expandedRecords.removeAll()
        modelSummaries.removeAll()
        recommendations.removeAll()
        sqliteEngine?.clearAll()
    }

    private func recomputeSummaries() {
        var dict: [String: [TelemetryRecord]] = [:]
        for rec in records {
            dict[rec.modelName, default: []].append(rec)
        }

        var newSummaries: [String: ModelTelemetrySummary] = [:]
        for (name, recs) in dict {
            let totalReqs = recs.count
            let totalToks = recs.reduce(0) { $0 + $1.promptTokens + $1.completionTokens }
            let validTTFT = recs.filter { $0.ttftMs > 0 }
            let avgTTFT = validTTFT.isEmpty ? 0.0 : validTTFT.reduce(0.0) { $0 + $1.ttftMs } / Double(validTTFT.count)
            let validTPS = recs.filter { $0.tps > 0 }
            let avgTPS = validTPS.isEmpty ? 0.0 : validTPS.reduce(0.0) { $0 + $1.tps } / Double(validTPS.count)
            
            let totalPrompt = recs.reduce(0) { $0 + max(1, $1.promptTokens) }
            let totalCached = recs.reduce(0) { $0 + $1.cachedTokens }
            let avgKV = Double(totalCached) / Double(totalPrompt) * 100.0

            newSummaries[name] = ModelTelemetrySummary(
                modelName: name,
                totalRequests: totalReqs,
                totalTokens: totalToks,
                avgTTFT: avgTTFT,
                avgTPS: avgTPS,
                avgKVHitRate: avgKV
            )
        }
        modelSummaries = newSummaries

        // Run Parameter Advisor analysis on expanded telemetry history
        parameterAdvisor.analyze(records: expandedRecords)
        self.recommendations = parameterAdvisor.recommendations
    }

    private func loadHistory() {
        guard let engine = sqliteEngine else { return }
        let loaded = engine.fetchAll(limit: 5000)
        self.expandedRecords = loaded
        self.records = loaded.map {
            TelemetryRecord(
                id: $0.id,
                timestamp: $0.timestamp,
                modelName: $0.modelName,
                engine: $0.engine,
                ttftMs: $0.ttftMs,
                tps: $0.tps,
                promptTokens: $0.promptTokens,
                completionTokens: $0.completionTokens,
                cachedTokens: $0.cachedTokens,
                thermalState: $0.thermalState
            )
        }
        recomputeSummaries()
    }
}
