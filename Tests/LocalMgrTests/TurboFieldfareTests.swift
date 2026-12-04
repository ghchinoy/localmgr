import XCTest
import Darwin
@testable import LocalMgr

final class TurboFieldfareTests: XCTestCase {

    // MARK: - .gturbo Discovery, Symlinks & Vision Pairing (localmgr-xoj.1)

    func testScanFoldersDiscoversGTurboAndPairsSiblingVisionPack() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("localmgr-gturbo-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempRoot) }

        let vaultDir = tempRoot.appendingPathComponent("vault")
        let storageDir = tempRoot.appendingPathComponent("storage")
        let realPackDir = storageDir.appendingPathComponent("gemma-4-26b-a4b-it.gturbo")
        let visionPackDir = vaultDir.appendingPathComponent("gemma-4-26b-a4b-it.vision.gturbo")

        try fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: realPackDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: visionPackDir, withIntermediateDirectories: true)

        let manifestJSON = """
        {
          "magic": "GTURBO",
          "versionMajor": 1,
          "versionMinor": 0,
          "flags": {},
          "modelID": "gemma-4-26b-a4b-it",
          "arch": {
            "numLayers": 30,
            "numKVHeads": 8,
            "numFullKVHeads": 2,
            "numExperts": 128
          },
          "quant": {
            "routedExpert": {
              "weightBits": 4
            }
          },
          "files": {
            "core.bin": { "size": 1449551462, "sha256": "abc" },
            "experts_layer_00.bin": { "size": 450000000, "sha256": "def" }
          },
          "expertsPerLayer": 128,
          "numLayers": 30,
          "expertStride": 3523215
        }
        """
        try manifestJSON.data(using: .utf8)!.write(to: realPackDir.appendingPathComponent("manifest.json"))
        try Data(repeating: 0xAA, count: 4096).write(to: realPackDir.appendingPathComponent("core.bin"))

        // Companion vision pack manifest
        let visionManifest = #"{"magic":"GTURBO_VISION","versionMajor":1}"#
        try visionManifest.data(using: .utf8)!.write(to: visionPackDir.appendingPathComponent("manifest.json"))

        // Symlink text pack into vault (BYOF symlink vault pattern)
        let symlinkedPack = vaultDir.appendingPathComponent("gemma-4-26b-a4b-it.gturbo")
        try fm.createSymbolicLink(at: symlinkedPack, withDestinationURL: realPackDir)

        let scanned = ModelCatalogService.scanFolders([vaultDir])

        // Vision pack must NOT be listed as a standalone runnable model
        XCTAssertEqual(scanned.count, 1)
        let model = try XCTUnwrap(scanned.first)
        XCTAssertEqual(model.format, .gturbo)
        XCTAssertEqual(model.engineType, .turboFieldfare)
        XCTAssertEqual(model.name, "gemma-4-26b-a4b-it")
        XCTAssertEqual(model.engineModelIdentifier, "gemma-4-26b-a4b-it")
        XCTAssertEqual(model.quantization, "GTURBO-4bit")
        XCTAssertEqual(model.compatibilityTier, .verified)
        XCTAssertEqual(model.layerCount, 30)
        XCTAssertEqual(model.headCountKV, 8)

        let meta = try XCTUnwrap(model.turboFieldfareMetadata)
        XCTAssertEqual(meta.expertsPerLayer, 128)
        XCTAssertEqual(meta.expertStrideBytes, 3_523_215)
        XCTAssertEqual(meta.residentCoreBytes, 1_449_551_462)
        XCTAssertEqual(meta.fileCount, 2)
        XCTAssertEqual(meta.visionPackURL?.lastPathComponent, "gemma-4-26b-a4b-it.vision.gturbo")
    }

    func testInvalidGTurboMagicClassifiesAsUnparseable() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("localmgr-gturbo-bad-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempRoot) }

        let badPack = tempRoot.appendingPathComponent("corrupt.gturbo")
        try fm.createDirectory(at: badPack, withIntermediateDirectories: true)
        try #"{"magic":"NOT_GTURBO","modelID":"bad"}"#.data(using: .utf8)!
            .write(to: badPack.appendingPathComponent("manifest.json"))

        let scanned = ModelCatalogService.scanFolders([tempRoot])
        let model = try XCTUnwrap(scanned.first)
        XCTAssertEqual(model.compatibilityTier, .unparseable)
    }

    // MARK: - Resident-RAM Predictive Fit Score (localmgr-xoj.1)

    func testGTurboMemoryPressureUsesResidentCorePlusExpertCacheNotDiskSize() {
        let meta = TurboFieldfareMetadata(
            modelID: "gemma-4-26b-a4b-it",
            numLayers: 30,
            expertsPerLayer: 128,
            expertStrideBytes: 3_523_215, // ~3.36 MiB
            residentCoreBytes: 1_449_551_462, // ~1.35 GiB
            visionPackURL: nil,
            fileCount: 37
        )
        let model = ModelItem(
            name: "gemma-4-26b-a4b-it",
            fileURL: URL(fileURLWithPath: "/tmp/gemma-4-26b-a4b-it.gturbo"),
            format: .gturbo,
            sizeBytes: 14_280_000_000, // 13.3 GiB on disk
            engineType: .turboFieldfare,
            quantization: "GTURBO-4bit",
            contextLength: 16384,
            layerCount: 30,
            headCountKV: 2,
            turboFieldfareMetadata: meta
        )

        // At slots=16, resident weights should be ~1.35 GiB + (16 * 3.36 MiB * 30) ≈ 3.14 GB (< 4 GB), NOT 14.3 GB!
        let breakdown16 = model.memoryPressure(forContextLength: 8192, expertCacheSlots: 16)
        XCTAssertLessThan(breakdown16.totalRequiredBytes, 5_000_000_000)
        XCTAssertGreaterThan(breakdown16.weightsRAMBytes, 2_500_000_000)

        // At slots=128, resident weights scale with expert cache slots (~14.9 GB)
        let breakdown128 = model.memoryPressure(forContextLength: 8192, expertCacheSlots: 128)
        XCTAssertGreaterThan(breakdown128.weightsRAMBytes, breakdown16.weightsRAMBytes * 3)
    }

    // MARK: - HardwareAutoTuner & --help Capability Probing (localmgr-xoj.2)

    func testCapabilitiesParseDetectsStockVsForkFlags() {
        let forkHelp = """
        usage: TurboFieldfareServer --model <completed .gturbo directory> [options]
          --model-id <id>
          --expert-cache-slots <n>   Expert-cache slots: 8, 16, 24, 32, 64, or 128 (default 16).
          --prefill-chunk-tokens <n|auto>
          --early-expert-read <s>    off or router
        """
        let forkCaps = TurboFieldfareCapabilities.parse(helpOutput: forkHelp)
        XCTAssertTrue(forkCaps.supports128Slots)
        XCTAssertTrue(forkCaps.supportsPrefillChunkTokens)
        XCTAssertTrue(forkCaps.supportsEarlyExpertRead)
        XCTAssertTrue(forkCaps.supportsModelID)

        let stockHelp = """
        usage: TurboFieldfareServer --model <dir> [options]
          --model-id <id>
          --expert-cache-slots <n>   Expert-cache slots: 8, 16, 24, or 32 (default 16).
        """
        let stockCaps = TurboFieldfareCapabilities.parse(helpOutput: stockHelp)
        XCTAssertFalse(stockCaps.supports128Slots)
        XCTAssertFalse(stockCaps.supportsPrefillChunkTokens)
        XCTAssertFalse(stockCaps.supportsEarlyExpertRead)
        XCTAssertTrue(stockCaps.supportsModelID)
    }

    func testHardwareAutoTunerTurboFieldfareRulesAcrossRAMAndChipTiers() {
        let fullCaps = TurboFieldfareCapabilities(
            supports128Slots: true,
            supportsPrefillChunkTokens: true,
            supportsEarlyExpertRead: true,
            supportsModelID: true
        )
        let gb: Int64 = 1_073_741_824

        // 8 GB M2 -> slots 16, early-expert-read router
        let m2Flags = HardwareAutoTuner.turboFieldfareFlags(
            physicalMemoryBytes: 8 * gb,
            chipTier: .m2,
            requestedContext: 10_000, // snaps to 8192
            capabilities: fullCaps
        )
        XCTAssertEqual(m2Flags, ["--max-context", "8192", "--expert-cache-slots", "16", "--early-expert-read", "router"])

        // 16 GB M5 -> slots 16, early-expert-read off
        let m5Flags = HardwareAutoTuner.turboFieldfareFlags(
            physicalMemoryBytes: 16 * gb,
            chipTier: .m5,
            requestedContext: 16384,
            capabilities: fullCaps
        )
        XCTAssertEqual(m5Flags, ["--max-context", "16384", "--expert-cache-slots", "16", "--early-expert-read", "off"])

        // 32 GB M4 (fork) -> slots 128 + prefill-chunk-tokens 256
        let m4ForkFlags = HardwareAutoTuner.turboFieldfareFlags(
            physicalMemoryBytes: 32 * gb,
            chipTier: .m4,
            requestedContext: 32768,
            capabilities: fullCaps
        )
        XCTAssertEqual(m4ForkFlags, ["--max-context", "32768", "--expert-cache-slots", "128", "--prefill-chunk-tokens", "256"])

        // 32 GB M4 (stock) -> slots 32, no unsupported prefill-chunk-tokens flag
        let m4StockFlags = HardwareAutoTuner.turboFieldfareFlags(
            physicalMemoryBytes: 32 * gb,
            chipTier: .m4,
            requestedContext: 32768,
            capabilities: .stockDefault
        )
        XCTAssertEqual(m4StockFlags, ["--max-context", "32768", "--expert-cache-slots", "32"])
    }

    // MARK: - Darwin proc_pid_rusage phys_footprint (localmgr-xoj.2)

    func testDarwinProcessFootprintReturnsNonZeroForCurrentProcess() throws {
        let usage = try XCTUnwrap(SystemMonitorService.processFootprint(pid: getpid()))
        XCTAssertGreaterThan(usage.physFootprintBytes, 0)
    }
}
