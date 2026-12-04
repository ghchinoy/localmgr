import Foundation

enum EngineType: String, CaseIterable, Codable, Identifiable {
    case llamaCpp = "llama.cpp"
    case mlx = "MLX Engine"
    case kokoro = "Kokoro TTS"
    case gemmaCpp = "gemma.cpp"
    case liteRT = "LiteRT Engine"
    case turboFieldfare = "TurboFieldfare"

    var id: String { rawValue }

    var defaultBinaryName: String {
        switch self {
        case .llamaCpp: return "llama-server"
        case .mlx: return "mlx_lm.server"
        case .kokoro: return "kokoro-server"
        case .gemmaCpp: return "gemma"
        case .liteRT: return "litert-lm"
        case .turboFieldfare: return "TurboFieldfareServer"
        }
    }

    var iconName: String {
        switch self {
        case .llamaCpp: return "terminal.fill"
        case .mlx: return "applelogo"
        case .kokoro: return "waveform"
        case .gemmaCpp: return "sparkles"
        case .liteRT: return "cube.transparent.fill"
        case .turboFieldfare: return "bolt.horizontal.circle.fill"
        }
    }
}

enum ModelFormat: String, Codable {
    case gguf = "GGUF"
    case mlx = "MLX Safetensors"
    case onnx = "ONNX Audio"
    case liteRT = "LiteRT (.tflite)"
    case gturbo = "TurboFieldfare (.gturbo)"
    case unknown = "Unknown"
}

/// Metadata parsed from a TurboFieldfare `.gturbo/manifest.json` (`GTurboManifestV1`),
/// used for resident-RAM fit scoring (instead of raw on-disk pack size) and
/// companion `*.vision.gturbo` pack wiring (`localmgr-xoj.1`).
struct TurboFieldfareMetadata: Codable, Hashable, Sendable {
    let modelID: String
    let numLayers: Int
    let expertsPerLayer: Int
    let expertStrideBytes: Int64
    let residentCoreBytes: Int64
    let visionPackURL: URL?
    let fileCount: Int
}

struct MemoryPressureBreakdown {
    let weightsRAMBytes: Int64
    let kvCacheRAMBytes: Int64
    let totalRequiredBytes: Int64

    var formattedWeights: String {
        weightsRAMBytes.formatted(.byteCount(style: .file))
    }

    var formattedKVCache: String {
        kvCacheRAMBytes.formatted(.byteCount(style: .file))
    }

    var formattedTotal: String {
        totalRequiredBytes.formatted(.byteCount(style: .file))
    }
}

struct ModelItem: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let fileURL: URL
    let format: ModelFormat
    let sizeBytes: Int64
    let engineType: EngineType
    var quantization: String?
    var contextLength: Int?
    var layerCount: Int?
    var headCountKV: Int?
    var chatTemplate: String?

    /// Graduated compatibility signal (see `CompatibilityTier`), distinct
    /// from `EngineType`/`ModelFormat` (which say what LocalMgr *thinks*
    /// this file is) -- this says how confident LocalMgr is that the
    /// assigned engine will actually run it correctly. Defaults to
    /// `.verified` for model kinds that don't yet have a classifier wired
    /// up (LiteRT, ONNX/Kokoro) rather than under-classifying them as
    /// unverified with no justification.
    var compatibilityTier: CompatibilityTier = .verified
    var compatibilityMessage: String = "No specific compatibility concerns detected."
    var compatibilityRecommendedAction: String?
    var turboFieldfareMetadata: TurboFieldfareMetadata?

    var sizeFormatted: String {
        sizeBytes.formatted(.byteCount(style: .file))
    }

    /// The `"model"` field value that the backing engine subprocess expects
    /// on its `/v1/chat/completions` endpoint:
    /// - `mlx_lm.server` requires the full local directory path (`fileURL.path`);
    ///   passing a bare folder name causes `huggingface_hub` to treat it as a
    ///   remote repo ID and fail with 404/500 (localmgr-8nn, localmgr-glp).
    /// - `litert-lm` requires the hyphenated model ID passed to `litert-lm import`
    ///   (localmgr-190).
    /// - `llama-server` and others accept `name`.
    var engineModelIdentifier: String {
        switch engineType {
        case .mlx:
            return fileURL.path
        case .liteRT:
            return name.replacingOccurrences(of: " ", with: "-")
        case .turboFieldfare:
            return turboFieldfareMetadata?.modelID ?? name
        default:
            return name
        }
    }

    func memoryPressure(forContextLength ctx: Int = 8192, expertCacheSlots: Int = 16) -> MemoryPressureBreakdown {
        let weights: Int64
        if format == .gturbo, let meta = turboFieldfareMetadata {
            // TurboFieldfare streams routed experts from SSD via Metal 4, so resident RAM
            // is resident_core + (slots * expertStride * routedLayers), NOT on-disk sizeBytes.
            let residentCore = meta.residentCoreBytes > 0 ? meta.residentCoreBytes : 1_449_551_462 // ~1.35 GiB
            let stride = meta.expertStrideBytes > 0 ? meta.expertStrideBytes : 3_523_215          // ~3.36 MiB
            let layers = Int64(meta.numLayers > 0 ? meta.numLayers : (layerCount ?? 30))
            weights = residentCore + (Int64(max(1, expertCacheSlots)) * stride * layers)
        } else {
            weights = sizeBytes
        }
        // FP16/FP8 KV Cache estimation per token:
        // bytes_per_token ≈ 2 (K&V) * 2 (bytes in FP16) * layerCount * headCountKV * head_dim (128 default)
        let layers = Int64(layerCount ?? 32)
        let kvHeads = Int64(headCountKV ?? 8)
        let bytesPerToken = 4 * layers * kvHeads * 128
        let kvCacheSize = bytesPerToken * Int64(ctx)
        let total = weights + kvCacheSize
        return MemoryPressureBreakdown(weightsRAMBytes: weights, kvCacheRAMBytes: kvCacheSize, totalRequiredBytes: total)
    }
}
