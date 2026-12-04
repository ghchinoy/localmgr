import SwiftUI

struct ModelInspectorView: View {
    let model: ModelItem
    @EnvironmentObject var runner: BackendRunnerManager
    @EnvironmentObject var monitor: SystemMonitorService
    @EnvironmentObject var readiness: EngineReadinessService
    @EnvironmentObject var settings: AppSettings

    @State private var selectedTab: Int = 0
    @State private var contextLengthSlider: Double = 8192

    /// Drives the on-demand "Auto-Tune (Measured)" run (localmgr-jhj.11).
    @StateObject private var autoTune = AutoTuneCoordinator()

    /// 3-state badge (see `ModelListView.swift`): `.ready`, `.missing`
    /// (binary not installed), or `.disabled` (turned off in Settings).
    var engineBadgeState: EngineReadinessBadgeState {
        engineReadinessBadgeState(for: model.engineType, settings: settings, readiness: readiness)
    }

    /// Whether the "Start Runner" action should be permitted -- only in the
    /// `.ready` state. Kept as a separate boolean (rather than inlining
    /// `engineBadgeState == .ready` at each call site) since this is the
    /// specific gate the Start button and idle-state checks both need.
    var isEngineReady: Bool {
        engineBadgeState == .ready
    }

    var st: EngineComponentStatus {
        readiness.status(for: model.engineType)
    }

    var breakdown: MemoryPressureBreakdown {
        let slots = HardwareAutoTuner.recommendedTurboFieldfareSlots(physicalMemoryBytes: monitor.totalRAMBytes)
        return model.memoryPressure(forContextLength: Int(contextLengthSlider), expertCacheSlots: slots)
    }

    var fitScore: MemoryFitScore {
        monitor.calculateFitScore(for: model, contextLength: Int(contextLengthSlider))
    }

    var compatibilityColor: Color {
        switch model.compatibilityTier {
        case .verified: return .green
        case .recognizedUnverified: return .orange
        case .unrecognizedArchitecture: return .orange
        case .unparseable: return .red
        }
    }

    /// Whether an Auto-Tune (Measured) run is currently in progress.
    var isAutoTuneRunning: Bool {
        if case .running = autoTune.phase { return true }
        return false
    }

    /// Before/after result (or progress/error) card for Auto-Tune (Measured)
    /// (localmgr-jhj.11). Renders nothing while idle.
    @ViewBuilder
    var autoTuneResultCard: some View {
        switch autoTune.phase {
        case .idle:
            EmptyView()
        case .running(let msg):
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text(msg).font(.subheadline)
                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.12))
            .cornerRadius(8)
        case .unsupported(let msg), .failed(let msg):
            HStack(spacing: 12) {
                Image(systemName: "info.circle.fill").foregroundColor(.secondary).font(.title3)
                Text(msg).font(.subheadline)
                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.12))
            .cornerRadius(8)
        case .done:
            if let outcome = autoTune.outcome {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: outcome.improved ? "bolt.fill" : "checkmark.seal")
                            .foregroundColor(outcome.improved ? .green : .secondary)
                            .font(.title2)
                        Text(outcome.headline)
                            .font(.headline)
                        Spacer()
                    }
                    if !outcome.servedFromCache {
                        HStack(spacing: 24) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Before (heuristic default)").font(.caption).foregroundColor(.secondary)
                                Text(String(format: "%.1f tok/s", outcome.baselineTPS)).font(.title3.bold())
                            }
                            Image(systemName: "arrow.right").foregroundColor(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("After (\(outcome.winnerLabel))").font(.caption).foregroundColor(.secondary)
                                Text(String(format: "%.1f tok/s", outcome.winnerTPS))
                                    .font(.title3.bold())
                                    .foregroundColor(outcome.improved ? .green : .primary)
                            }
                        }
                    }
                    Text("Context length held at \(outcome.contextLength) tokens (your setting was not changed).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((outcome.improved ? Color.green : Color.secondary).opacity(0.12))
                .cornerRadius(8)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.name)
                        .font(.largeTitle.bold())
                    HStack(spacing: 8) {
                        Text("Engine: \(model.engineType.rawValue) • Format: \(model.format.rawValue)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Label(model.compatibilityTier.badgeLabel, systemImage: model.compatibilityTier.symbolName)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(compatibilityColor.opacity(0.15))
                            .foregroundColor(compatibilityColor)
                            .cornerRadius(4)
                            .help("Compatibility tier: how confident LocalMgr is that this file's architecture is a verified combination with \(model.engineType.rawValue).")
                    }
                }
                Spacer()

                // Auto-Tune (Measured): opt-in empirical benchmark (localmgr-jhj.11).
                if EmpiricalTuner.isTunable(model.engineType) {
                    Button(action: {
                        Task { await autoTune.runTune(for: model, contextLength: settings.defaultContextLength) }
                    }) {
                        Label("Auto-Tune (Measured)", systemImage: "gauge.with.dots.needle.67percent")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isEngineReady || isAutoTuneRunning)
                    .help("Benchmark real throughput for candidate engine configurations on this machine and prove any speedup before adopting it. Never changes your Default Context Length.")
                }

                if runner.activeModel?.id == model.id && (runner.status == .running || runner.status == .starting) {
                    Button(action: { runner.stopCurrent() }) {
                        Label("Stop Runner", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button(action: { runner.startModel(model) }) {
                        Label("Start Runner", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(!isEngineReady)
                }
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(10)

            autoTuneResultCard

            if runner.activeModel?.id == model.id, let phase = runner.startupPhase {
                HStack(spacing: 12) {
                    switch phase {
                    case .failed:
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundColor(.red)
                            .font(.title3)
                    case .ready:
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.title3)
                    default:
                        ProgressView()
                            .controlSize(.small)
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text(phase.description)
                            .font(.subheadline.bold())
                        if case .failed = phase {
                            Text("Check the Live Logs tab below for output details.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.12))
                .cornerRadius(8)
            }

            switch engineBadgeState {
            case .ready:
                EmptyView()
            case .missing:
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("Prerequisite Missing: \(model.engineType.defaultBinaryName) is not installed on this machine. \(st.installHint)")
                        .font(.subheadline)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.15))
                .cornerRadius(8)
            case .disabled:
                HStack {
                    Image(systemName: "power.circle.fill")
                        .foregroundColor(.secondary)
                    Text("Engine Disabled: \(model.engineType.rawValue) is turned off in Settings → Hardware & Engines. Enable it there to run this model.")
                        .font(.subheadline)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.12))
                .cornerRadius(8)
            }

            // Compatibility-tier notice: distinct from the engine-readiness
            // banner above -- that answers "is the engine binary installed
            // at all", this answers "how confident is LocalMgr that this
            // specific file's architecture is a combination it has
            // verified with that engine". Only shown for non-verified
            // tiers so a fully-verified model shows no extra chrome.
            if model.compatibilityTier.isConcerning {
                HStack(alignment: .top) {
                    Image(systemName: model.compatibilityTier.symbolName)
                        .foregroundColor(compatibilityColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(model.compatibilityTier.badgeLabel): \(model.compatibilityMessage)")
                            .font(.subheadline)
                        if let action = model.compatibilityRecommendedAction {
                            Text(action)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(compatibilityColor.opacity(0.12))
                .cornerRadius(8)
            }

            // Precise Memory Pressure Card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "memorychip")
                        .font(.title2)
                    VStack(alignment: .leading) {
                        Text("Precise Memory Pressure & Fit Prediction")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(fitScore.rawValue)
                            .font(.headline)
                    }
                    Spacer()
                    Text("Available RAM: \(monitor.shortMemorySummary)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }

                Divider()

                HStack(spacing: 20) {
                    VStack(alignment: .leading) {
                        Text(model.format == .gturbo ? "Resident Weights + Cache" : "Model Weights")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(breakdown.formattedWeights)
                            .font(.subheadline.bold())
                    }
                    VStack(alignment: .leading) {
                        Text("KV Cache (\(Int(contextLengthSlider)) ctx)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(breakdown.formattedKVCache)
                            .font(.subheadline.bold())
                    }
                    VStack(alignment: .leading) {
                        Text("Total Estimated RAM/VRAM")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(breakdown.formattedTotal)
                            .font(.subheadline.bold())
                            .foregroundColor(fitScore == .thrashing ? .red : .primary)
                    }
                    if runner.activeModel?.id == model.id && monitor.activeEngineFootprintBytes > 0 {
                        VStack(alignment: .leading) {
                            Text("Live phys_footprint")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(Int64(clamping: monitor.activeEngineFootprintBytes).formatted(.byteCount(style: .file)))
                                .font(.subheadline.bold().monospacedDigit())
                                .foregroundColor(.accentColor)
                        }
                        if monitor.activeEngineDiskReadBytes > 0 {
                            VStack(alignment: .leading) {
                                Text("SSD Read")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                Text(Int64(clamping: monitor.activeEngineDiskReadBytes).formatted(.byteCount(style: .file)))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .padding()
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)

            // Tabs
            Picker("Inspector Tab", selection: $selectedTab) {
                Text("Configuration & Info").tag(0)
                Text("Live Logs").tag(1)
                Text("Quick Test Ping").tag(2)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            if selectedTab == 0 {
                Form {
                    Section(header: Text("Context & Execution Parameters")) {
                        VStack(alignment: .leading) {
                            Text("Target Context Length: \(Int(contextLengthSlider)) tokens")
                            Slider(value: $contextLengthSlider, in: 2048...65536, step: 2048)
                        }
                    }

                    Section(header: Text("Model File Details")) {
                        LabeledContent("File Path", value: model.fileURL.path)
                        LabeledContent("Size", value: model.sizeFormatted)
                        LabeledContent("Chat Template", value: model.chatTemplate ?? "Auto-Detected")
                        if let ctx = model.contextLength {
                            LabeledContent("Default Context Length", value: "\(ctx) tokens")
                        }
                    }

                    Section(header: Text("Runner Settings (Port: \(String(runner.port)))")) {
                        Stepper("Port: \(String(runner.port))", value: $runner.port, in: 1024...65535)
                    }
                }
                .formStyle(.grouped)
            } else if selectedTab == 1 {
                ScrollView {
                    if runner.activeModel?.id == model.id || runner.lastRunModelID == model.id {
                        Text(runner.logOutput.isEmpty ? "No logs generated yet. Waiting for stdout/stderr..." : runner.logOutput)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "pause.circle.fill")
                                    .foregroundColor(.secondary)
                                Text("This model is currently stopped.")
                                    .font(.headline)
                            }
                            Text("The live logs pane displays terminal output for the active or last run engine session. Click 'Start Runner' at the top right to start \(model.name) and stream its stdout/stderr.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .background(Color(NSColor.textBackgroundColor))
                .cornerRadius(8)
            } else {
                QuickTestView(model: model)
            }

            Spacer()
        }
        .padding()
    }
}

struct QuickTestView: View {
    let model: ModelItem
    @EnvironmentObject var runner: BackendRunnerManager
    @State private var promptText: String = "Hello! Please confirm you are working in one sentence."

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if runner.activeModel?.id != model.id || runner.status != .running {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Start this model runner above to send a quick verification ping.")
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.12))
                .cornerRadius(8)
            } else {
                Text("Verify Model Readiness")
                    .font(.headline)
                Text("Send a lightweight 256-token verification ping directly to port \(String(runner.port)) to confirm weights initialized properly before connecting external IDEs.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack {
                    TextField("Test Prompt", text: $promptText)
                        .textFieldStyle(.roundedBorder)
                    Button(action: {
                        runner.sendTestPing(modelName: model.engineModelIdentifier, promptText: promptText)
                    }) {
                        if runner.isPinging {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Send Ping", systemImage: "paperplane.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(runner.isPinging || promptText.isEmpty)
                }

                if !runner.lastPingResponse.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Model Response:")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)
                        ScrollView {
                            Text(runner.lastPingResponse)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding()
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(8)
                }
            }
        }
        .padding(.vertical, 8)
    }
}
