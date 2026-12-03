import XCTest
@testable import LocalMgr

final class TelemetryEngineTests: XCTestCase {
    var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testSHA256ContentHashDeterministic() {
        let hash1 = SQLiteTelemetryEngine.computeContentHash("Hello, LocalMgr!")
        let hash2 = SQLiteTelemetryEngine.computeContentHash("Hello, LocalMgr!")
        let hash3 = SQLiteTelemetryEngine.computeContentHash("Different prompt text")

        XCTAssertEqual(hash1.count, 16)
        XCTAssertEqual(hash1, hash2, "Identical prompts must produce identical SHA-256 content hashes")
        XCTAssertNotEqual(hash1, hash3, "Different prompts must produce distinct hashes")
    }

    func testSQLiteDatabaseCRUD() {
        let engine = SQLiteTelemetryEngine(directoryURL: tempDir)

        let rec = ExpandedTelemetryRecord(
            id: UUID(),
            timestamp: Date(),
            modelName: "gemma-4-E4B-it-Q4_K_M",
            engine: "llama.cpp",
            ttftMs: 250.0,
            durationMs: 1250.0,
            tps: 40.0,
            promptTokens: 4000,
            completionTokens: 50,
            cachedTokens: 1000,
            reasoningTokens: 10,
            activeContextLength: 8192,
            interTokenLatencyMs: 25.0,
            thermalState: "Nominal",
            promptContentHash: "a1b2c3d4e5f67890"
        )

        engine.insert(rec)

        let fetched = engine.fetchAll()
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched.first?.modelName, "gemma-4-E4B-it-Q4_K_M")
        XCTAssertEqual(fetched.first?.promptTokens, 4000)
        XCTAssertEqual(fetched.first?.promptContentHash, "a1b2c3d4e5f67890")

        engine.clearAll()
        XCTAssertTrue(engine.fetchAll().isEmpty, "Database should be empty after clearAll()")
    }

    func testJSONLMigrationScript() {
        let jsonlURL = tempDir.appendingPathComponent("history.jsonl")
        let sampleJSONL = """
        {"id":"11111111-2222-3333-4444-555555555555","timestamp":1786250000,"modelName":"test-model","engine":"llama.cpp","ttftMs":100.0,"tps":20.0,"promptTokens":500,"completionTokens":100,"cachedTokens":50,"thermalState":"Nominal"}
        """
        try? sampleJSONL.write(to: jsonlURL, atomically: true, encoding: .utf8)

        let engine = SQLiteTelemetryEngine(directoryURL: tempDir)
        engine.migrateFromJSONL(jsonlURL: jsonlURL)

        let fetched = engine.fetchAll()
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched.first?.modelName, "test-model")
        XCTAssertEqual(fetched.first?.promptTokens, 500)

        XCTAssertFalse(FileManager.default.fileExists(atPath: jsonlURL.path), "Original history.jsonl should be moved after migration")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("history.jsonl.migrated").path))
    }

    @MainActor
    func testParameterAdvisorDetectsContextSaturation() {
        let advisor = ParameterAdvisor()

        let rec1 = ExpandedTelemetryRecord(
            id: UUID(),
            timestamp: Date(),
            modelName: "gemma-4-E4B-it-Q4_K_M",
            engine: "llama.cpp",
            ttftMs: 500.0,
            durationMs: 2000.0,
            tps: 30.0,
            promptTokens: 7500,
            completionTokens: 60,
            cachedTokens: 0,
            reasoningTokens: 0,
            activeContextLength: 8192,
            interTokenLatencyMs: 30.0,
            thermalState: "Nominal",
            promptContentHash: "hash1"
        )

        advisor.analyze(records: [rec1])

        XCTAssertEqual(advisor.recommendations.count, 1)
        XCTAssertEqual(advisor.recommendations.first?.category, .contextLength)
        XCTAssertTrue(advisor.recommendations.first?.title.contains("High Context Saturation") == true)
        XCTAssertTrue(advisor.recommendations.first?.suggestedAction.contains("Increase Default Context Length") == true)
    }
}
