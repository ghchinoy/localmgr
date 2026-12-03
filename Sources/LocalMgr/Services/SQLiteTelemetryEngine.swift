import Foundation
import SQLite3
import CryptoKit

/// Extended telemetry record representing an individual proxy completion event,
/// aligned with OpenTelemetry GenAI Semantic Conventions.
struct ExpandedTelemetryRecord: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var timestamp: Date
    var modelName: String
    var engine: String
    var ttftMs: Double
    var durationMs: Double
    var tps: Double
    var promptTokens: Int
    var completionTokens: Int
    var cachedTokens: Int
    var reasoningTokens: Int
    var activeContextLength: Int
    var interTokenLatencyMs: Double
    var thermalState: String
    var promptContentHash: String?

    var contextUtilizationRatio: Double {
        guard activeContextLength > 0 else { return 0.0 }
        return Double(promptTokens) / Double(activeContextLength)
    }
}

/// Zero-dependency SQLite telemetry storage engine with Write-Ahead Logging (WAL)
/// and automatic migration from legacy `history.jsonl` files.
class SQLiteTelemetryEngine {
    private var db: OpaquePointer?
    private let dbURL: URL

    init(directoryURL: URL) {
        self.dbURL = directoryURL.appendingPathComponent("telemetry.sqlite")
        setupDatabase()
    }

    deinit {
        if let db = db {
            sqlite3_close(db)
        }
    }

    // MARK: - SHA-256 Content Hashing (Privacy-Preserving Redaction)

    /// Computes a 16-character SHA-256 hex string for privacy-preserving
    /// request deduplication and prompt cache hit tracking.
    static func computeContentHash(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(16))
    }

    // MARK: - Database Setup & WAL Mode

    private func setupDatabase() {
        let path = dbURL.path
        if sqlite3_open(path, &db) != SQLITE_OK {
            AppLog.error("Failed to open SQLite telemetry database at \(path)", category: .gateway)
            return
        }

        // Enable Write-Ahead Logging for fast, non-blocking writes during streaming
        exec(sql: "PRAGMA journal_mode = WAL;")
        exec(sql: "PRAGMA synchronous = NORMAL;")

        let createTableSQL = """
        CREATE TABLE IF NOT EXISTS request_telemetry (
            id TEXT PRIMARY KEY,
            timestamp REAL NOT NULL,
            model_name TEXT NOT NULL,
            engine TEXT NOT NULL,
            ttft_ms REAL NOT NULL,
            duration_ms REAL NOT NULL,
            tps REAL NOT NULL,
            prompt_tokens INTEGER NOT NULL,
            completion_tokens INTEGER NOT NULL,
            cached_tokens INTEGER NOT NULL,
            reasoning_tokens INTEGER DEFAULT 0,
            active_context_length INTEGER DEFAULT 8192,
            inter_token_latency_ms REAL DEFAULT 0.0,
            thermal_state TEXT NOT NULL,
            prompt_content_hash TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_telemetry_model_time ON request_telemetry(model_name, timestamp);
        CREATE INDEX IF NOT EXISTS idx_telemetry_timestamp ON request_telemetry(timestamp);
        """

        exec(sql: createTableSQL)
    }

    private func exec(sql: String) {
        var errorMessage: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
            if let err = errorMessage {
                let msg = String(cString: err)
                AppLog.error("SQLite exec error: \(msg)", category: .gateway)
                sqlite3_free(errorMessage)
            }
        }
    }

    // MARK: - Record Insertion

    func insert(_ rec: ExpandedTelemetryRecord) {
        let sql = """
        INSERT OR REPLACE INTO request_telemetry (
            id, timestamp, model_name, engine, ttft_ms, duration_ms, tps,
            prompt_tokens, completion_tokens, cached_tokens, reasoning_tokens,
            active_context_length, inter_token_latency_ms, thermal_state, prompt_content_hash
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """

        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            let idStr = rec.id.uuidString as NSString
            let modelStr = rec.modelName as NSString
            let engineStr = rec.engine as NSString
            let thermalStr = rec.thermalState as NSString

            sqlite3_bind_text(statement, 1, idStr.utf8String, -1, nil)
            sqlite3_bind_double(statement, 2, rec.timestamp.timeIntervalSince1970)
            sqlite3_bind_text(statement, 3, modelStr.utf8String, -1, nil)
            sqlite3_bind_text(statement, 4, engineStr.utf8String, -1, nil)
            sqlite3_bind_double(statement, 5, rec.ttftMs)
            sqlite3_bind_double(statement, 6, rec.durationMs)
            sqlite3_bind_double(statement, 7, rec.tps)
            sqlite3_bind_int64(statement, 8, Int64(rec.promptTokens))
            sqlite3_bind_int64(statement, 9, Int64(rec.completionTokens))
            sqlite3_bind_int64(statement, 10, Int64(rec.cachedTokens))
            sqlite3_bind_int64(statement, 11, Int64(rec.reasoningTokens))
            sqlite3_bind_int64(statement, 12, Int64(rec.activeContextLength))
            sqlite3_bind_double(statement, 13, rec.interTokenLatencyMs)
            sqlite3_bind_text(statement, 14, thermalStr.utf8String, -1, nil)

            if let hash = rec.promptContentHash {
                let hashStr = hash as NSString
                sqlite3_bind_text(statement, 15, hashStr.utf8String, -1, nil)
            } else {
                sqlite3_bind_null(statement, 15)
            }

            if sqlite3_step(statement) != SQLITE_DONE {
                AppLog.error("Failed to insert telemetry record into SQLite", category: .gateway)
            }
        }
        sqlite3_finalize(statement)
    }

    // MARK: - Querying Records

    func fetchAll(limit: Int = 1000) -> [ExpandedTelemetryRecord] {
        let sql = """
        SELECT id, timestamp, model_name, engine, ttft_ms, duration_ms, tps,
               prompt_tokens, completion_tokens, cached_tokens, reasoning_tokens,
               active_context_length, inter_token_latency_ms, thermal_state, prompt_content_hash
        FROM request_telemetry
        ORDER BY timestamp ASC
        LIMIT ?;
        """

        var statement: OpaquePointer?
        var results: [ExpandedTelemetryRecord] = []

        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_int64(statement, 1, Int64(limit))

            while sqlite3_step(statement) == SQLITE_ROW {
                if let rec = parseRow(statement) {
                    results.append(rec)
                }
            }
        }
        sqlite3_finalize(statement)
        return results
    }

    func clearAll() {
        exec(sql: "DELETE FROM request_telemetry;")
    }

    private func parseRow(_ statement: OpaquePointer?) -> ExpandedTelemetryRecord? {
        guard let statement = statement else { return nil }

        guard let idText = sqlite3_column_text(statement, 0),
              let id = UUID(uuidString: String(cString: idText)),
              let modelText = sqlite3_column_text(statement, 2),
              let engineText = sqlite3_column_text(statement, 3),
              let thermalText = sqlite3_column_text(statement, 13) else { return nil }

        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
        let modelName = String(cString: modelText)
        let engine = String(cString: engineText)
        let ttftMs = sqlite3_column_double(statement, 4)
        let durationMs = sqlite3_column_double(statement, 5)
        let tps = sqlite3_column_double(statement, 6)
        let promptTokens = Int(sqlite3_column_int64(statement, 7))
        let completionTokens = Int(sqlite3_column_int64(statement, 8))
        let cachedTokens = Int(sqlite3_column_int64(statement, 9))
        let reasoningTokens = Int(sqlite3_column_int64(statement, 10))
        let activeContextLength = Int(sqlite3_column_int64(statement, 11))
        let interTokenLatencyMs = sqlite3_column_double(statement, 12)
        let thermalState = String(cString: thermalText)

        var promptContentHash: String? = nil
        if let hashText = sqlite3_column_text(statement, 14) {
            promptContentHash = String(cString: hashText)
        }

        return ExpandedTelemetryRecord(
            id: id,
            timestamp: timestamp,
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
            interTokenLatencyMs: interTokenLatencyMs,
            thermalState: thermalState,
            promptContentHash: promptContentHash
        )
    }

    // MARK: - Legacy JSONL Migration Script

    /// Migrates existing legacy `history.jsonl` files into SQLite on initial upgrade,
    /// renaming the legacy JSONL file to `history.jsonl.migrated` upon completion.
    func migrateFromJSONL(jsonlURL: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: jsonlURL.path),
              let content = try? String(contentsOf: jsonlURL, encoding: .utf8) else { return }

        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let decoder = JSONDecoder()
        var migratedCount = 0

        exec(sql: "BEGIN TRANSACTION;")
        for line in lines {
            if let data = line.data(using: .utf8),
               let oldRec = try? decoder.decode(TelemetryRecord.self, from: data) {
                let expanded = ExpandedTelemetryRecord(
                    id: oldRec.id,
                    timestamp: oldRec.timestamp,
                    modelName: oldRec.modelName,
                    engine: oldRec.engine,
                    ttftMs: oldRec.ttftMs,
                    durationMs: oldRec.tps > 0 && oldRec.completionTokens > 0 ? (Double(oldRec.completionTokens) / oldRec.tps) * 1000.0 : 0.0,
                    tps: oldRec.tps,
                    promptTokens: oldRec.promptTokens,
                    completionTokens: oldRec.completionTokens,
                    cachedTokens: oldRec.cachedTokens,
                    reasoningTokens: 0,
                    activeContextLength: 8192,
                    interTokenLatencyMs: oldRec.tps > 0 ? (1000.0 / oldRec.tps) : 0.0,
                    thermalState: oldRec.thermalState,
                    promptContentHash: nil
                )
                insert(expanded)
                migratedCount += 1
            }
        }
        exec(sql: "COMMIT;")

        if migratedCount > 0 {
            AppLog.info("Migrated \(migratedCount) legacy telemetry records from history.jsonl into SQLite database.", category: .gateway)
            let backupURL = jsonlURL.deletingLastPathComponent().appendingPathComponent("history.jsonl.migrated")
            try? fileManager.moveItem(at: jsonlURL, to: backupURL)
        }
    }
}
