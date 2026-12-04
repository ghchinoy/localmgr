import Foundation
import Combine

struct EngineComponentStatus: Identifiable {
    let id = UUID()
    let engineType: EngineType
    var isInstalled: Bool
    var resolvedPath: String?
    var versionString: String?
    var installHint: String
    var installedVersion: String?
    var latestVersion: String?
    var updateAvailable: Bool = false

    /// The individual `DiagnosticCheck`s backing this engine's readiness
    /// state -- currently a binary-discoverability check, with room to grow
    /// (e.g. a version-probe or "binary executes successfully" check) since
    /// each is independently a `DiagnosticCheck`.
    var checks: [DiagnosticCheck] = []
}

@MainActor
class EngineReadinessService: ObservableObject {
    @Published var statuses: [EngineType: EngineComponentStatus] = [:]
    @Published var hfInstalled: Bool = false
    @Published var hfPath: String?
    @Published var turboFieldfareCapabilities: TurboFieldfareCapabilities = .stockDefault

    /// Every `DiagnosticCheck` currently known to this service (all engines
    /// plus the Hugging Face CLI check), flattened for consumption by a
    /// unified diagnostics surface (see `DiagnosticsView`).
    var allChecks: [DiagnosticCheck] {
        EngineType.allCases.flatMap { statuses[$0]?.checks ?? [] } + (hfCheck.map { [$0] } ?? [])
    }

    private var hfCheck: DiagnosticCheck?
    private weak var appSettings: AppSettings?
    private var upstreamService: UpstreamEngineVersionService?
    private var cancellables = Set<AnyCancellable>()

    init() {
        // Readiness probing is triggered once from configure(settings:upstreamService:)
        // to avoid redundant synchronous filesystem scans before frame 1.
    }

    /// Injects `AppSettings` so `refreshReadiness()` can skip engines the
    /// user has disabled (see `AppSettings.isEngineEnabled(_:)`). Mirrors
    /// `BackendRunnerManager.configure(settings:)`. `init()`'s own
    /// refreshReadiness() call runs before any settings are attached (and
    /// so conservatively checks all 5 engines); calling `configure`
    /// immediately re-runs `refreshReadiness()` so the disabled-engine
    /// gating takes effect from the very first render rather than only
    /// after a manual refresh.
    func configure(settings: AppSettings, upstreamService: UpstreamEngineVersionService) {
        self.appSettings = settings
        self.upstreamService = upstreamService
        
        upstreamService.$latestVersions
            .sink { [weak self] latest in
                guard let self = self else { return }
                Task { @MainActor in
                    self.updateUpgradeAlerts(with: latest)
                }
            }
            .store(in: &cancellables)
            
        refreshReadiness()
        
        Task {
            await upstreamService.checkLatestVersions()
        }
    }

    func isReady(for engine: EngineType) -> Bool {
        statuses[engine]?.isInstalled ?? false
    }

    func status(for engine: EngineType) -> EngineComponentStatus {
        if let s = statuses[engine] {
            return s
        }
        return EngineComponentStatus(engineType: engine, isInstalled: false, installHint: "Check installation")
    }

    func refreshReadiness() {
        for engine in EngineType.allCases {
            // Disabled engines (e.g. Kokoro/gemma.cpp by default, see
            // AppSettings.isEngineEnabled) are omitted from `statuses`
            // entirely -- not given a `.fail` check -- so they don't show
            // up as permanently "Missing" in the sidebar Component
            // Readiness list or DiagnosticsView's Health Checks section.
            // `appSettings == nil` (before `configure(settings:)` has run)
            // conservatively checks every engine, matching prior behavior.
            if let appSettings, !appSettings.isEngineEnabled(engine) {
                statuses.removeValue(forKey: engine)
                continue
            }

            var path: String?
            if engine == .liteRT {
                path = findBinaryPath(name: "litert-lm") ?? findBinaryPath(name: "litert-benchmark")
            } else {
                path = findBinaryPath(name: engine.defaultBinaryName)
            }

            let checkID = "engine.\(engine.rawValue).binaryPresent"
            let expected = "\(engine.defaultBinaryName) discoverable on PATH or in a known LocalMgr install directory"
            let installCommand = installCommand(for: engine)

            if let resolved = path {
                let check = DiagnosticCheck(
                    id: checkID,
                    status: .pass,
                    observed: "Found at \(resolved)",
                    expected: expected
                )
                statuses[engine] = EngineComponentStatus(
                    engineType: engine,
                    isInstalled: true,
                    resolvedPath: resolved,
                    versionString: "Available",
                    installHint: "Installed at \(resolved)",
                    checks: [check]
                )
            } else {
                let hint = installHint(for: engine)
                let check = DiagnosticCheck(
                    id: checkID,
                    status: .fail,
                    observed: "Not found on PATH or in any known install directory",
                    expected: expected,
                    fix: hint,
                    command: installCommand
                )
                statuses[engine] = EngineComponentStatus(
                    engineType: engine,
                    isInstalled: false,
                    resolvedPath: nil,
                    versionString: nil,
                    installHint: hint,
                    checks: [check]
                )
            }
        }

        if let path = findBinaryPath(name: "hf") ?? findBinaryPath(name: "huggingface-cli") {
            hfInstalled = true
            hfPath = path
            hfCheck = DiagnosticCheck(id: "hub.cli.present", status: .pass, observed: "Found at \(path)", expected: "hf or huggingface-cli discoverable on PATH")
        } else {
            hfInstalled = false
            hfPath = nil
            hfCheck = DiagnosticCheck(
                id: "hub.cli.present",
                status: .warn,
                observed: "Not found on PATH",
                expected: "hf or huggingface-cli discoverable on PATH",
                fix: "The Hugging Face CLI is optional (LocalMgr's built-in Hub Discovery downloader works without it), but installing it enables `huggingface-cli login` for gated-repo authentication.",
                command: "uv tool install huggingface_hub"
            )
        }
        
        triggerVersionProbing()
    }

    func triggerVersionProbing() {
        Task {
            for (engine, status) in statuses {
                guard let resolvedPath = status.resolvedPath else { continue }
                
                var version: String? = nil
                switch engine {
                case .llamaCpp:
                    version = await LocalEngineVersionProber.probeLlamaCpp(resolvedPath: resolvedPath)
                case .mlx:
                    version = await LocalEngineVersionProber.probeMLX(resolvedPath: resolvedPath)
                case .liteRT:
                    version = await LocalEngineVersionProber.probeLiteRT(resolvedPath: resolvedPath)
                case .turboFieldfare:
                    let caps = await Self.probeTurboFieldfareCapabilities(resolvedPath: resolvedPath)
                    self.turboFieldfareCapabilities = caps
                    version = caps.supports128Slots ? "Metal 4 (128-slot)" : "Metal 4"
                default:
                    break
                }
                
                if let v = version {
                    statuses[engine]?.installedVersion = v
                    statuses[engine]?.versionString = "v\(v)"
                    if let latest = upstreamService?.latestVersions {
                        updateUpgradeAlerts(with: latest)
                    }
                }
            }
            objectWillChange.send()
        }
    }

    func updateUpgradeAlerts(with latest: [EngineType: String]) {
        for (engine, latestVer) in latest {
            guard var status = statuses[engine],
                  let installedVer = status.installedVersion else { continue }
            
            status.latestVersion = latestVer
            if SemanticVersionComparator.isOutdated(installed: installedVer, latest: latestVer) {
                status.updateAvailable = true
                status.versionString = "v\(installedVer) (⚠️ Update Available: v\(latestVer))"
                
                if var check = status.checks.first {
                    check.observed = "Found v\(installedVer) at \(status.resolvedPath ?? ""). A newer version is available: v\(latestVer)."
                    check.fix = "Upgrade via: \(status.engineType == .llamaCpp ? "brew upgrade llama.cpp" : (status.engineType == .mlx ? "uv tool upgrade mlx-lm" : "uv tool upgrade ai-edge-litert"))"
                    status.checks = [check]
                }
            } else {
                status.updateAvailable = false
                status.versionString = "v\(installedVer) (Latest)"
            }
            statuses[engine] = status
        }
        objectWillChange.send()
    }

    private func installHint(for engine: EngineType) -> String {
        switch engine {
        case .llamaCpp: return "Install via: brew install llama.cpp"
        case .mlx: return "Install via: pip install mlx-lm or uv tool install mlx-lm"
        case .kokoro: return "Install Kokoro server binary or place in App Support"
        case .gemmaCpp: return "Compile gemma.cpp binary and place in App Support"
        case .liteRT: return "Install via: uv tool install ai-edge-litert or pip install ai-edge-litert"
        case .turboFieldfare: return "Build drumih/turbo-fieldfare (macOS 26+ / Metal 4) and place TurboFieldfareServer in PATH or Application Support/LocalMgr/Engines/"
        }
    }

    private func installCommand(for engine: EngineType) -> String? {
        switch engine {
        case .llamaCpp: return "brew install llama.cpp"
        case .mlx: return "uv tool install mlx-lm"
        case .liteRT: return "uv tool install ai-edge-litert"
        case .kokoro, .gemmaCpp, .turboFieldfare: return nil
        }
    }

    private func findBinaryPath(name: String) -> String? {
        return EngineProbe.resolveBinaryPath(name: name)
    }

    /// Runs `TurboFieldfareServer --help` off-main to detect supported CLI flags
    /// (stock vs. fork capabilities) so LocalMgr never passes unsupported flags.
    private static func probeTurboFieldfareCapabilities(resolvedPath: String) async -> TurboFieldfareCapabilities {
        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: resolvedPath)
            process.arguments = ["--help"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let output = String(decoding: data, as: UTF8.self)
                return TurboFieldfareCapabilities.parse(helpOutput: output)
            } catch {
                return .stockDefault
            }
        }.value
    }
}

/// Capabilities probed once from `TurboFieldfareServer --help` so LocalMgr safely
/// distinguishes stock `drumih/turbo-fieldfare` binaries from forks supporting
/// 128 expert-cache slots or `--prefill-chunk-tokens`.
struct TurboFieldfareCapabilities: Equatable, Sendable {
    let supports128Slots: Bool
    let supportsPrefillChunkTokens: Bool
    let supportsEarlyExpertRead: Bool
    let supportsModelID: Bool

    static let stockDefault = TurboFieldfareCapabilities(
        supports128Slots: false,
        supportsPrefillChunkTokens: false,
        supportsEarlyExpertRead: false,
        supportsModelID: true
    )

    static func parse(helpOutput: String) -> TurboFieldfareCapabilities {
        let has128 = helpOutput.contains("--expert-cache-slots") && helpOutput.contains("128")
        let hasPrefillChunk = helpOutput.contains("--prefill-chunk-tokens")
        let hasEarlyRead = helpOutput.contains("--early-expert-read")
        let hasModelID = helpOutput.contains("--model-id")
        return TurboFieldfareCapabilities(
            supports128Slots: has128,
            supportsPrefillChunkTokens: hasPrefillChunk,
            supportsEarlyExpertRead: hasEarlyRead,
            supportsModelID: hasModelID
        )
    }
}
