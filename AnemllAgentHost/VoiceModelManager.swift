import AppKit
import CryptoKit
import Darwin
import Foundation

/// Planner deployment modes exposed in the First-Run Onboarding & Models Setup wizard:
/// - `coreAIOnly`: 100% local Core AI (Whisper + Gemma 4 E2B Vision/Planner + EmbeddingGemma 2)
/// - `managedForge` (Option B): Background managed Qwen 35B ANEMLL Forge server (per-platform RAM tier)
/// - `externalForge` (Option A): User-installed local or LAN ANEMLL Forge server
/// - `customAPI`: Optional OpenAI-compatible URL API
enum PlannerSetupMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case coreAIOnly = "core_ai_only"
    case managedForge = "managed_forge"
    case externalForge = "external_forge"
    case customAPI = "custom_api"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .coreAIOnly: return "Core AI Only (Gemma 4 E2B · Offline)"
        case .managedForge: return "Built-In ANEMLL Forge (Managed Background)"
        case .externalForge: return "ANEMLL Forge (Local or LAN)"
        case .customAPI: return "Custom OpenAI-Compatible URL API"
        }
    }

    var subtitle: String {
        switch self {
        case .coreAIOnly:
            return "Runs 100% on Apple Neural Engine (~3–4 GB RAM) using the Core AI Pack you just installed."
        case .managedForge:
            return "Downloads and manages an Apple Silicon ANEMLL Forge server in the background automatically."
        case .externalForge:
            return "Connect to ANEMLL Forge on this Mac or over LAN (supports Qwen4-35B-A3B, Qwen3.8-27B & Bonsai 2.5-27B)."
        case .customAPI:
            return "Optional escape hatch for OpenAI, Gemini, OpenRouter, Ollama, or LM Studio."
        }
    }
}

struct ModelFileEntry: Codable, Equatable, Sendable {
    let relativePath: String
    let url: String
    let sha256: String
    let bytes: Int64
}

struct ModelPackage: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case coreAI = "core_ai"
        case forge = "forge"
    }

    let id: String
    let name: String
    let summary: String
    let kind: Kind
    let required: Bool
    let minRAMGB: Int
    let totalBytes: Int64
    let installSubpath: String
    let requiredFiles: [String]
    let files: [ModelFileEntry]
    // Optional metadata for multi-platform Forge variants (M1..M6, RAM footprint, quant, ctx).
    var quantization: String? = nil
    var contextLength: String? = nil
    var estimatedRAMGB: Double? = nil
    var supportedChips: [String]? = nil

    var specBadge: String {
        var parts: [String] = []
        if let q = quantization, !q.isEmpty { parts.append(q) }
        if let ctx = contextLength, !ctx.isEmpty { parts.append("\(ctx) ctx") }
        if let ram = estimatedRAMGB { parts.append(String(format: "~%.1f GB RAM", ram)) }
        return parts.joined(separator: " · ")
    }
}

struct ModelManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let releaseTag: String
    let forgeDownloadURL: String
    let packages: [ModelPackage]

    static let defaultForgeDownloadURL = "https://github.com/Anemll/anemll-forge/tree/qwen4-35B"
    static let defaultForgeWeightsURL = "https://huggingface.co/anemll/Qwen4-35B-A3B-CoreAI-ANE"
    static let defaultManifestURL = "https://huggingface.co/anemll/anemll-agent-coreai/resolve/main/models.json"

    /// Built-in default manifest describing the Apple Core AI pack.
    /// Actual download URLs and SHA-256 digests are loaded from `models.json`
    /// hosted on Hugging Face (`anemll/anemll-agent-coreai`) or via `--models-manifest <url>`.
    static let builtIn = ModelManifest(
        schemaVersion: 1,
        releaseTag: "0.5.2",
        forgeDownloadURL: defaultForgeDownloadURL,
        packages: [
            ModelPackage(
                id: "whisper-small-en",
                name: "Whisper Small EN (Core AI)",
                summary: "Local speech recognition on Apple Neural Engine + GPU",
                kind: .coreAI,
                required: true,
                minRAMGB: 16,
                totalBytes: 484_000_000,
                installSubpath: "WhisperSmallEN",
                requiredFiles: ["encode.aimodel/main.mlirb", "decode.aimodel/main.mlirb", "mel.bin", "vocabulary.json"],
                files: [],
                quantization: "Core AI ANE",
                estimatedRAMGB: 0.7,
                supportedChips: ["M1", "M2", "M3", "M4", "M5", "M6"]
            ),
            ModelPackage(
                id: "gemma-4-e2b-vision",
                name: "Gemma 4 E2B + Vision (Core AI)",
                summary: "Local visual inspection (locate + describe) and offline agent planner",
                kind: .coreAI,
                required: true,
                minRAMGB: 16,
                totalBytes: 2_790_000_000,
                installSubpath: "ForgeE2B",
                requiredFiles: ["tokenizer.model", "layers.npy", "tree8.aimodel/main.mlirb", "drafter.aimodel/main.mlirb"],
                files: [],
                quantization: "Core AI ANE",
                estimatedRAMGB: 2.8,
                supportedChips: ["M1", "M2", "M3", "M4", "M5", "M6"]
            ),
            ModelPackage(
                id: "embedding-gemma-2",
                name: "EmbeddingGemma 2 (Core AI)",
                summary: "Local semantic retrieval for controls, apps, and session memory",
                kind: .coreAI,
                required: true,
                minRAMGB: 16,
                totalBytes: 564_000_000,
                installSubpath: "EmbeddingGemma2",
                requiredFiles: ["ane/host/tokenizer.model", "ane/host/embed_tokens.safetensors", "ane/text_embeds_s320/text_embeds_s320.aimodel/main.mlirb"],
                files: [],
                quantization: "Core AI ANE",
                estimatedRAMGB: 0.8,
                supportedChips: ["M1", "M2", "M3", "M4", "M5", "M6"]
            ),
            ModelPackage(
                id: "jeff-v4",
                name: "Jeff v4 Hierarchical (Core AI)",
                summary: "Fast ~67 ms target selector on ANE (slim bundle, no base safetensors)",
                kind: .coreAI,
                required: false,
                minRAMGB: 16,
                totalBytes: 1_530_000_000,
                installSubpath: "JeffV4",
                requiredFiles: ["tokenizer.json", "decision_config.json", "embed_tokens_fp16.npy", "coreai/manifest.json"],
                files: [],
                quantization: "Core AI ANE",
                estimatedRAMGB: 1.1,
                supportedChips: ["M1", "M2", "M3", "M4", "M5", "M6"]
            ),
        ]
    )
}

struct HardwareProfile: Equatable, Sendable {
    let chipBrand: String      // e.g. "Apple M5", "Apple M4 Max"
    let chipFamily: String     // e.g. "M1", "M2", "M3", "M4", "M5", "M6"
    let chipTier: String       // "Base" | "Pro" | "Max" | "Ultra"
    let physicalRAMGB: Int
    let freeDiskBytes: Int64
    let macOSMajor: Int

    var supportsManagedQwen35B: Bool { physicalRAMGB >= 24 }
    var supportsCoreAI: Bool { macOSMajor >= 27 }

    var recommendedPlannerMode: PlannerSetupMode {
        supportsManagedQwen35B ? .externalForge : .coreAIOnly
    }

    func recommendedPlannerMode(for manifest: ModelManifest) -> PlannerSetupMode {
        let hasDownloadableForge = manifest.packages.contains { $0.kind == .forge && !$0.files.isEmpty && supports(package: $0) }
        if hasDownloadableForge && supportsManagedQwen35B {
            return .managedForge
        }
        return supportsManagedQwen35B ? .externalForge : .coreAIOnly
    }

    var freeDiskGBString: String {
        let gb = Double(freeDiskBytes) / 1_073_741_824.0
        return String(format: "%.1f GB free", gb)
    }

    var summaryLine: String {
        "\(chipBrand) · \(physicalRAMGB) GB RAM · \(freeDiskGBString) · macOS \(macOSMajor)"
    }

    func supports(package: ModelPackage) -> Bool {
        if let chips = package.supportedChips, !chips.isEmpty, chipFamily != "Unknown" {
            if !chips.contains(chipFamily) { return false }
        }
        return physicalRAMGB >= package.minRAMGB
    }

    /// Selects the lowest-swap recommended Forge tier for this Mac's chip and RAM:
    /// - <24 GB -> nil (use Core AI Only or external LAN Forge)
    /// - 24..36 GB -> Compact (~11.5 GB RAM) so multitasking stays swap-free
    /// - 48 GB -> Balanced (~17.5 GB RAM)
    /// - 64 GB+ -> Max (~24.5 GB RAM)
    func recommendedForgePackage(in manifest: ModelManifest) -> ModelPackage? {
        let eligible = manifest.packages.filter { $0.kind == .forge && supports(package: $0) }
        guard !eligible.isEmpty else { return nil }
        let targetMaxRAM: Double = {
            if physicalRAMGB >= 64 { return 30.0 }
            if physicalRAMGB >= 48 { return 20.0 }
            return 14.0
        }()
        let comfortable = eligible.filter { ($0.estimatedRAMGB ?? Double($0.minRAMGB)) <= targetMaxRAM }
        if let best = comfortable.max(by: { ($0.estimatedRAMGB ?? 0) < ($1.estimatedRAMGB ?? 0) }) {
            return best
        }
        return eligible.min(by: { ($0.estimatedRAMGB ?? Double($0.minRAMGB)) < ($1.estimatedRAMGB ?? Double($1.minRAMGB)) })
    }

    static func parseChip(_ brand: String) -> (family: String, tier: String) {
        let lower = brand.lowercased()
        let family: String = {
            for gen in ["m6", "m5", "m4", "m3", "m2", "m1"] {
                if lower.contains(gen) { return gen.uppercased() }
            }
            return "Unknown"
        }()
        let tier: String = {
            if lower.contains("ultra") { return "Ultra" }
            if lower.contains("max") { return "Max" }
            if lower.contains("pro") { return "Pro" }
            return "Base"
        }()
        return (family, tier)
    }

    static func detect(
        ramBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        macOSMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        chipBrandOverride: String? = nil,
        diskURL: URL = VoiceModelPaths.appSupportRoot
    ) -> HardwareProfile {
        let brand = chipBrandOverride ?? readSysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        let parsed = parseChip(brand)
        let ramGB = max(1, Int((Double(ramBytes) / 1_073_741_824.0).rounded()))
        let free: Int64 = {
            let probe = FileManager.default.fileExists(atPath: diskURL.path) ? diskURL : FileManager.default.homeDirectoryForCurrentUser
            if let vals = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let cap = vals.volumeAvailableCapacityForImportantUsage {
                return cap
            }
            return 0
        }()
        return HardwareProfile(
            chipBrand: brand,
            chipFamily: parsed.family,
            chipTier: parsed.tier,
            physicalRAMGB: ramGB,
            freeDiskBytes: free,
            macOSMajor: macOSMajor
        )
    }

    private static func readSysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let s = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}

/// Pure-Swift streaming SHA-256 verifier (never loads multi-GB model files into RAM).
enum ModelChecksum {
    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1_048_576 // 1 MiB
        while true {
            let data = try handle.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verify(fileURL: URL, expectedSHA256: String) -> Bool {
        let clean = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return true }
        guard let actual = try? sha256Hex(of: fileURL) else { return false }
        return actual == clean
    }
}

/// Real byte-progress streaming downloader with stall detection and `resumeData` capture.
private final class StreamingFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let stallTimeoutSeconds: Double
    private let onProgress: @Sendable (Int64, Int64, Double, Int?) -> Void
    private let onStall: @Sendable (Bool) -> Void
    private let onResumeData: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var completedTempURL: URL?
    private var startedAt = ContinuousClock.now
    private var lastActivity = ContinuousClock.now
    private var isStalled = false
    private var stallAborted = false
    private var watchdogTask: Task<Void, Never>?

    init(
        stallTimeoutSeconds: Double = 20.0,
        onProgress: @escaping @Sendable (Int64, Int64, Double, Int?) -> Void,
        onStall: @escaping @Sendable (Bool) -> Void = { _ in },
        onResumeData: @escaping @Sendable (Data) -> Void = { _ in }
    ) {
        self.stallTimeoutSeconds = max(0.3, stallTimeoutSeconds)
        self.onProgress = onProgress
        self.onStall = onStall
        self.onResumeData = onResumeData
        super.init()
    }

    func download(from url: URL, resumeData: Data? = nil) async throws -> (URL, URLResponse) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForRequest = max(15, stallTimeoutSeconds * 2)
        cfg.timeoutIntervalForResource = 7200
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        let now = ContinuousClock.now
        lock.withLock {
            startedAt = now
            lastActivity = now
            isStalled = false
            stallAborted = false
        }
        startWatchdog()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock {
                    self.session = s
                    self.continuation = cont
                    let task: URLSessionDownloadTask
                    if let resumeData, !resumeData.isEmpty {
                        task = s.downloadTask(withResumeData: resumeData)
                    } else {
                        task = s.downloadTask(with: url)
                    }
                    self.downloadTask = task
                    task.resume()
                }
            }
        } onCancel: {
            let t = self.lock.withLock { self.downloadTask }
            t?.cancel(byProducingResumeData: { data in
                if let data, !data.isEmpty {
                    self.onResumeData(data)
                }
            })
        }
    }

    private func startWatchdog() {
        let timeout = stallTimeoutSeconds
        let pollMs = timeout < 3.0 ? 200 : 1000
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(pollMs))
                guard let self, !Task.isCancelled else { return }
                let (elapsedIdle, alreadyStalled, activeTask): (Double, Bool, URLSessionDownloadTask?) = self.lock.withLock {
                    let dur = ContinuousClock.now - self.lastActivity
                    let secs = Double(dur.components.seconds) + Double(dur.components.attoseconds) / 1e18
                    return (secs, self.isStalled, self.downloadTask)
                }
                guard let activeTask else { return }
                if elapsedIdle >= timeout && !alreadyStalled {
                    self.lock.withLock { self.isStalled = true }
                    self.onStall(true)
                }
                // If still zero bytes after 2× stall timeout, capture resumeData & fail cleanly so Retry can resume.
                if elapsedIdle >= timeout * 2.0 {
                    self.lock.withLock { self.stallAborted = true }
                    activeTask.cancel(byProducingResumeData: { data in
                        if let data, !data.isEmpty {
                            self.onResumeData(data)
                        }
                    })
                    return
                }
            }
        }
        lock.withLock { watchdogTask = task }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = ContinuousClock.now
        let (elapsedSecs, wasStalled): (Double, Bool) = lock.withLock {
            let was = isStalled
            isStalled = false
            lastActivity = now
            let dur = now - startedAt
            let secs = max(0.05, Double(dur.components.seconds) + Double(dur.components.attoseconds) / 1e18)
            return (secs, was)
        }
        if wasStalled { onStall(false) }
        let speed = Double(totalBytesWritten) / elapsedSecs
        let eta: Int? = (totalBytesExpectedToWrite > totalBytesWritten && speed > 1024)
            ? Int(Double(totalBytesExpectedToWrite - totalBytesWritten) / speed)
            : nil
        onProgress(totalBytesWritten, totalBytesExpectedToWrite, speed, eta)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let preserved = FileManager.default.temporaryDirectory
            .appendingPathComponent("anemll-dl-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: preserved)
            lock.withLock { completedTempURL = preserved }
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let nsErr = error as NSError?,
           let data = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !data.isEmpty {
            onResumeData(data)
        }
        if let error {
            let wasStallAbort = lock.withLock { stallAborted }
            if wasStallAbort {
                finish(with: .failure(VoiceFailure("Download stalled (no data received). Click Retry to resume.")))
            } else {
                finish(with: .failure(error))
            }
            return
        }
        guard let url = lock.withLock({ completedTempURL }), let resp = task.response else {
            finish(with: .failure(VoiceFailure("Download finished without temporary file.")))
            return
        }
        finish(with: .success((url, resp)))
    }

    private func finish(with result: Result<(URL, URLResponse), Error>) {
        let (cont, sess, wd): (CheckedContinuation<(URL, URLResponse), Error>?, URLSession?, Task<Void, Never>?) = lock.withLock {
            let c = continuation
            let s = session
            let w = watchdogTask
            continuation = nil
            session = nil
            downloadTask = nil
            watchdogTask = nil
            return (c, s, w)
        }
        wd?.cancel()
        sess?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }
}

/// Manages a loopback-only background `anemll-forge` process for Option B (Managed Qwen 35B).
/// Never leaves orphan processes behind: terminates cleanly on idle unload, stop, or app exit.
@MainActor
final class ManagedForgeSupervisor: ObservableObject {
    enum State: Equatable {
        case stopped
        case starting
        case running(pid: Int32)
        case unavailable(String)

        var label: String {
            switch self {
            case .stopped: return "Stopped"
            case .starting: return "Starting Qwen 35B…"
            case .running(let pid): return "Running (PID \(pid))"
            case .unavailable(let reason): return reason
            }
        }
    }

    @Published private(set) var state: State = .stopped
    @Published var idleUnloadEnabled: Bool = true
    @Published var idleUnloadMinutes: Int = 10
    private var process: Process?
    private var healthTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    let port: Int
    let customModelsRoot: URL?

    init(port: Int = 8081, customModelsRoot: URL? = nil) {
        self.port = port
        self.customModelsRoot = customModelsRoot
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// RAM-tuned launch arguments for the bundled `AnemllForgeMac 0.2.6` server
    /// using the qualified Qwen4-35B-A3B IQ2_S profile (loopback-only, no sleep block).
    static func forgeAppServerArguments(port: Int, physicalRAMGB: Int, headlessServer: Bool) -> [String] {
        let ramGB: String
        let pinExperts: String
        let maxCtx: String
        if physicalRAMGB >= 96 {
            ramGB = "24.0"
            pinExperts = "YES"
            maxCtx = "65536"
        } else if physicalRAMGB >= 48 {
            ramGB = "12.0"
            pinExperts = "YES"
            maxCtx = "32768"
        } else {
            ramGB = "4.25"
            pinExperts = "NO"
            maxCtx = "16384"
        }
        var args: [String] = []
        if headlessServer {
            args.append("-server")
        }
        args.append(contentsOf: [
            "-q4_server_mode_enabled", "YES",
            "-q4_server_port", String(port),
            "-q4_server_lan_v2", "NO",
            "-q4_server_prevent_sleep", "NO",
            "-q4_ane_target_total_ram_gb", ramGB,
            "-q4_pin_expert_cache_v2", pinExperts,
            "-q4_ane_max_ctx", maxCtx,
        ])
        return args
    }

    static let autoStartKey = "cc.forgeServerAutoStart"
    static let resumeAfterUpdateKey = "cc.resumeForgeAfterUpdate"

    @Published private(set) var externalPortOnline: Bool = false
    @Published private(set) var isExternalCompiling: Bool = false
    @Published private(set) var warmingSeconds: Int = 0
    @Published private(set) var outdatedForge: VoiceModelPaths.OutdatedForgeFinding? = nil
    @Published private(set) var upgradingOutdatedForge: Bool = false
    @Published private(set) var upgradeForgeNotice: String? = nil

    var isWarmingUp: Bool {
        !isLocalServerActive && (isStarting || isExternalCompiling)
    }

    var warmingStatusLabel: String {
        if warmingSeconds >= 5 {
            return "Compiling cache / loading… (\(warmingSeconds)s)"
        }
        return "Compiling cache / loading…"
    }

    func refreshOutdatedForge() {
        outdatedForge = VoiceModelPaths.detectOutdatedForge()
    }

    /// Stops any outdated pre-0.2.6 ANEMLL Forge, replaces it with our verified bundled v0.2.6
    /// when writable (or launches bundled v0.2.6 directly), and starts the local :8081 server.
    func upgradeOutdatedForgeToBundled(hardware: HardwareProfile = HardwareProfile.detect()) async {
        guard !upgradingOutdatedForge else { return }
        upgradingOutdatedForge = true
        upgradeForgeNotice = nil
        defer {
            upgradingOutdatedForge = false
            refreshOutdatedForge()
        }

        let finding = VoiceModelPaths.detectOutdatedForge()
        // Terminate any running pre-0.2.6 Forge instances cleanly.
        for app in runningForgeApps() {
            if let url = app.bundleURL, let info = VoiceModelPaths.appBundleVersion(at: url),
               !VoiceModelPaths.isForgeVersionSupported(info.version) {
                app.terminate()
            }
        }
        try? await Task.sleep(for: .milliseconds(500))

        guard let sourceV026 = VoiceModelPaths.resolveForgeAppBundle(),
              let srcInfo = VoiceModelPaths.appBundleVersion(at: sourceV026),
              VoiceModelPaths.isForgeVersionSupported(srcInfo.version) else {
            #if !COMMAND_PANEL_TESTS
            await AppUpdater.shared.reinstallOrUpdateForge()
            #endif
            return
        }

        if let finding {
            let oldURL = URL(fileURLWithPath: finding.path, isDirectory: true)
            let parentDir = oldURL.deletingLastPathComponent()
            let fm = FileManager.default
            if oldURL.standardizedFileURL != sourceV026.standardizedFileURL,
               fm.isWritableFile(atPath: parentDir.path),
               fm.isDeletableFile(atPath: oldURL.path) {
                let staged = parentDir.appendingPathComponent(".AnemllForge-upgrade-\(UUID().uuidString).app", isDirectory: true)
                let copy = Process()
                copy.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                copy.arguments = [sourceV026.path, staged.path]
                copy.standardOutput = FileHandle.nullDevice
                copy.standardError = FileHandle.nullDevice
                try? copy.run()
                copy.waitUntilExit()
                if copy.terminationStatus == 0 {
                    var trashedURL: NSURL?
                    do {
                        if fm.fileExists(atPath: oldURL.path) {
                            try fm.trashItem(at: oldURL, resultingItemURL: &trashedURL)
                        }
                        try fm.moveItem(at: staged, to: oldURL)
                        let unq = Process()
                        unq.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
                        unq.arguments = ["-dr", "com.apple.quarantine", oldURL.path]
                        unq.standardOutput = FileHandle.nullDevice
                        unq.standardError = FileHandle.nullDevice
                        try? unq.run()
                        unq.waitUntilExit()
                        upgradeForgeNotice = "Upgraded \(oldURL.lastPathComponent) from v\(finding.version) to v\(srcInfo.version)."
                    } catch {
                        if let trashed = trashedURL as URL?, fm.fileExists(atPath: trashed.path), !fm.fileExists(atPath: oldURL.path) {
                            try? fm.moveItem(at: trashed, to: oldURL)
                        }
                        try? fm.removeItem(at: staged)
                        upgradeForgeNotice = "Using bundled Forge v\(srcInfo.version). Remove old v\(finding.version) at \(oldURL.path) manually."
                    }
                }
            } else {
                upgradeForgeNotice = "Using bundled Forge v\(srcInfo.version). Please move old v\(finding.version) (\(oldURL.lastPathComponent)) to Trash."
            }
        }
        startBundledForgeAppServer(hardware: hardware)
    }

    var hasBundledForgeApp: Bool {
        VoiceModelPaths.resolveForgeAppBundle() != nil
    }

    var isLocalServerActive: Bool {
        isRunning || externalPortOnline
    }

    var isStarting: Bool {
        if case .starting = state { return true }
        return false
    }

    private enum LocalForgeProbe {
        case ready
        case loading
        case offline
    }

    /// Queries `/health` first (which returns `{"status":"loading"}` while Forge compiles its
    /// ANE/visual cache and `{"status":"ok"}` once ready), falling back to `/v1/models`.
    private static func probeForgeEndpoint(port: Int) async -> LocalForgeProbe {
        if let healthURL = URL(string: "http://127.0.0.1:\(port)/health") {
            let req = URLRequest(url: healthURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 1.5)
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let status = (obj["status"] as? String)?.lowercased() {
                    if status == "loading" || status == "compiling" || status == "warming" || status == "starting" {
                        return .loading
                    }
                    if status == "ok" || status == "ready" {
                        return .ready
                    }
                }
                return .ready
            }
        }
        if let modelsURL = URL(string: "http://127.0.0.1:\(port)/v1/models") {
            let req = URLRequest(url: modelsURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 1.5)
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let list = obj["data"] as? [Any], !list.isEmpty {
                    return .ready
                }
            }
        }
        return .offline
    }

    /// Probes `127.0.0.1:<port>` (`/health` and `/v1/models`) to detect whether a local Forge server
    /// is ready, actively loading/compiling its ANE/visual cache, or offline.
    func probeLocalPort() async -> Bool {
        let probe = await Self.probeForgeEndpoint(port: port)
        switch probe {
        case .ready:
            externalPortOnline = true
            isExternalCompiling = false
            warmingSeconds = 0
            return true
        case .loading:
            externalPortOnline = false
            if process == nil {
                isExternalCompiling = true
                pollExternalHealth()
            }
            return false
        case .offline:
            externalPortOnline = false
            let forgeAlive = !runningSupportedForgeApps().isEmpty
            if forgeAlive && process == nil {
                isExternalCompiling = true
                pollExternalHealth()
            } else if !forgeAlive {
                isExternalCompiling = false
                if !isStarting { warmingSeconds = 0 }
            }
            return false
        }
    }

    /// Returns any currently running `AnemllForgeMac` (`com.anemll.forge`) apps.
    private func runningForgeApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            !app.isTerminated && (
                app.bundleIdentifier?.lowercased() == "com.anemll.forge" ||
                app.executableURL?.lastPathComponent == "AnemllForgeMac"
            )
        }
    }

    private func runningSupportedForgeApps() -> [NSRunningApplication] {
        runningForgeApps().filter { app in
            guard let url = app.bundleURL, let info = VoiceModelPaths.appBundleVersion(at: url) else {
                return true
            }
            return VoiceModelPaths.isForgeVersionSupported(info.version)
        }
    }

    /// Starts the bundled/installed `AnemllForgeMac` directly in `-server` mode on loopback port 8081.
    /// Never spawns a second competing copy if an `AnemllForgeMac` instance is already running.
    func startBundledForgeAppServer(hardware: HardwareProfile = HardwareProfile.detect()) {
        UserDefaults.standard.set(true, forKey: Self.autoStartKey)
        guard process == nil else { return }
        let existing = runningSupportedForgeApps()
        if !existing.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let up = await self.probeLocalPort()
                if !up && !self.isExternalCompiling {
                    // Existing GUI Forge instance is open but its server isn't listening or compiling;
                    // bring it forward rather than spawning a duplicate copy that fights over RAM/port.
                    existing.first?.unhide()
                    existing.first?.activate(options: [.activateAllWindows])
                }
            }
            return
        }
        guard let appURL = VoiceModelPaths.resolveForgeAppBundle() else {
            state = .unavailable("ANEMLL Forge not found")
            return
        }
        let binURL = appURL.appendingPathComponent("Contents/MacOS/AnemllForgeMac")
        state = .starting
        let proc = Process()
        proc.executableURL = binURL
        proc.arguments = Self.forgeAppServerArguments(
            port: port,
            physicalRAMGB: hardware.physicalRAMGB,
            headlessServer: true
        )
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.process = nil
                self.healthTask?.cancel()
                self.healthTask = nil
                self.idleTask?.cancel()
                self.idleTask = nil
                self.externalPortOnline = false
                if case .stopped = self.state { return }
                self.state = .stopped
                CCTrace.event("forge.managed_exit")
            }
        }
        do {
            try proc.run()
            process = proc
            CCTrace.event("forge.managed_start", ["pid": Int(proc.processIdentifier), "port": port])
            pollHealth(pid: proc.processIdentifier)
        } catch {
            process = nil
            state = .unavailable("Launch failed")
            CCTrace.event("forge.managed_error")
        }
    }

    /// Opens the bundled/installed `AnemllForgeMac 0.2.6` UI while enforcing a single instance:
    /// 1) If a GUI `AnemllForgeMac` is already running, unhide & activate it (never spawns a duplicate).
    /// 2) If only our headless `-server` subprocess is running, stop it cleanly first so `:8081`
    ///    and RAM are freed, then open one GUI instance with server mode enabled.
    /// 3) Otherwise launch a single GUI instance (without `-n`).
    func openBundledForgeAppUI(hardware: HardwareProfile = HardwareProfile.detect()) -> Bool {
        let managedPID = process?.processIdentifier
        let existingGUI = runningSupportedForgeApps().filter { $0.processIdentifier != managedPID }
        if let guiApp = existingGUI.first {
            guiApp.unhide()
            guiApp.activate(options: [.activateAllWindows])
            return true
        }
        guard let appURL = VoiceModelPaths.resolveForgeAppBundle() else { return false }
        let launchArgs = [appURL.path, "--args"] + Self.forgeAppServerArguments(
            port: port,
            physicalRAMGB: hardware.physicalRAMGB,
            headlessServer: false
        )
        if managedPID != nil {
            // Hand off cleanly from headless `-server` to single GUI instance with server mode on.
            stop(userRequested: false)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = launchArgs
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try? proc.run()
                self?.isExternalCompiling = true
                self?.pollExternalHealth()
            }
            return true
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = launchArgs
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            isExternalCompiling = true
            pollExternalHealth()
            return true
        } catch {
            return false
        }
    }

    func startIfInstalled(preferredSubpath: String? = nil) {
        guard process == nil else { return }
        guard let resolved = VoiceModelPaths.resolveManagedForge(
            preferredSubpath: preferredSubpath,
            customModelsRoot: customModelsRoot
        ) else {
            state = .unavailable("Not installed")
            return
        }
        state = .starting
        let proc = Process()
        proc.executableURL = resolved.binary
        proc.arguments = [
            "serve",
            "--model", resolved.modelDir.path,
            "--host", "127.0.0.1",
            "--port", String(port),
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.process = nil
                self.healthTask?.cancel()
                self.healthTask = nil
                self.idleTask?.cancel()
                self.idleTask = nil
                if case .stopped = self.state { return }
                self.state = .stopped
                CCTrace.event("forge.managed_exit")
            }
        }
        do {
            try proc.run()
            process = proc
            CCTrace.event("forge.managed_start", ["pid": Int(proc.processIdentifier), "port": port])
            pollHealth(pid: proc.processIdentifier)
        } catch {
            process = nil
            state = .unavailable("Launch failed")
            CCTrace.event("forge.managed_error")
        }
    }

    func touchActivity() {
        guard isRunning, idleUnloadEnabled, idleUnloadMinutes > 0 else { return }
        idleTask?.cancel()
        let mins = idleUnloadMinutes
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(mins * 60))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.stop()
                CCTrace.event("forge.managed_idle_unload", ["mins": mins])
            }
        }
    }

    func stop(userRequested: Bool = true) {
        if userRequested {
            UserDefaults.standard.set(false, forKey: Self.autoStartKey)
            UserDefaults.standard.removeObject(forKey: Self.resumeAfterUpdateKey)
        }
        healthTask?.cancel()
        healthTask = nil
        idleTask?.cancel()
        idleTask = nil
        state = .stopped
        let wasExternalActive = externalPortOnline || isExternalCompiling
        externalPortOnline = false
        isExternalCompiling = false
        warmingSeconds = 0
        if let proc = process {
            process = nil
            if proc.isRunning {
                proc.terminate()
            }
        } else if userRequested && wasExternalActive {
            // Stop an externally-opened local AnemllForgeMac instance on user request.
            let killProc = Process()
            killProc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            killProc.arguments = ["-x", "AnemllForgeMac"]
            killProc.standardOutput = FileHandle.nullDevice
            killProc.standardError = FileHandle.nullDevice
            try? killProc.run()
        }
        CCTrace.event("forge.managed_stop", ["user": userRequested ? 1 : 0])
    }

    private func pollHealth(pid: Int32) {
        healthTask?.cancel()
        warmingSeconds = 0
        let targetPort = port
        healthTask = Task { [weak self] in
            let started = ContinuousClock.now
            // First-run ANE/visual pyramid cache compilation can take 1–5+ minutes on cold caches.
            for _ in 0..<600 {
                if Task.isCancelled { return }
                let stillRunning = await MainActor.run { self?.process?.processIdentifier == pid && (self?.process?.isRunning ?? false) }
                if !stillRunning { return }
                let probe = await Self.probeForgeEndpoint(port: targetPort)
                if probe == .ready {
                    await MainActor.run {
                        guard let self, self.process?.processIdentifier == pid else { return }
                        self.externalPortOnline = true
                        self.isExternalCompiling = false
                        self.warmingSeconds = 0
                        self.state = .running(pid: pid)
                        self.touchActivity()
                        CCTrace.event("forge.managed_ready", ["pid": Int(pid)])
                    }
                    return
                }
                let elapsed = Int((ContinuousClock.now - started).components.seconds)
                await MainActor.run {
                    if self?.process?.processIdentifier == pid {
                        self?.warmingSeconds = elapsed
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Background watcher while an external/GUI `AnemllForgeMac` process is alive and compiling
    /// its ANE/visual cache before `:8081/health` reports `"status": "ok"` (up to 10 minutes).
    private func pollExternalHealth() {
        guard process == nil else { return }
        if healthTask != nil && isExternalCompiling { return }
        healthTask?.cancel()
        warmingSeconds = 0
        let targetPort = port
        healthTask = Task { [weak self] in
            let started = ContinuousClock.now
            for _ in 0..<300 {
                if Task.isCancelled { return }
                let probe = await Self.probeForgeEndpoint(port: targetPort)
                if probe == .ready {
                    await MainActor.run {
                        guard let self else { return }
                        self.externalPortOnline = true
                        self.isExternalCompiling = false
                        self.warmingSeconds = 0
                        self.healthTask = nil
                    }
                    return
                }
                let elapsed = Int((ContinuousClock.now - started).components.seconds)
                let stillAlive = await MainActor.run { () -> Bool in
                    guard let self else { return false }
                    if self.runningSupportedForgeApps().isEmpty && probe == .offline {
                        self.isExternalCompiling = false
                        self.warmingSeconds = 0
                        self.healthTask = nil
                        return false
                    }
                    self.warmingSeconds = elapsed
                    return true
                }
                if !stillAlive { return }
                try? await Task.sleep(for: .seconds(2))
            }
            await MainActor.run {
                self?.isExternalCompiling = false
                self?.healthTask = nil
            }
        }
    }
}

/// First-run & ongoing Core AI + Managed Qwen 35B Model Manager.
/// Handles chip/RAM detection, unified path inspection, streaming SHA-256 downloads,
/// hot-reload notification, and Option A / Option B planner configuration.
@MainActor
final class ModelManager: ObservableObject {
    enum PackageStatus: Equatable {
        case installed(bytes: Int64, path: URL)
        case missing
        case downloading(progress: Double, detail: String, bytesPerSec: Double = 0, etaSeconds: Int? = nil, stalled: Bool = false)
        case verifying
        case failed(String)

        var isInstalled: Bool {
            if case .installed = self { return true }
            return false
        }

        var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }

        var isStalled: Bool {
            if case .downloading(_, _, _, _, let s) = self { return s }
            return false
        }
    }

    struct OverallDownloadSummary: Equatable {
        let downloadedBytes: Int64
        let totalBytes: Int64
        let progress: Double
        let speedBytesPerSec: Double
        let etaSeconds: Int?
        let stalled: Bool
    }

    static let shared = ModelManager()
    private static let modeKey = "cc.plannerSetupMode"
    private static let manifestURLKey = "cc.modelsManifestURL"
    private static let externalForgeURLKey = "cc.externalForgeURL"
    private static let forgeVariantKey = "cc.selectedForgeVariant"
    private static let onboardingCompletedKey = "cc.onboardingCompleted"
    private static let includeJeffKey = "cc.includeJeffV4"
    private static let licensesAcceptedKey = "cc.modelLicensesAccepted"
    static let diskHeadroomBytes: Int64 = 2_147_483_648 // 2 GB safety headroom

    @Published private(set) var hardware: HardwareProfile
    @Published private(set) var manifest: ModelManifest = .builtIn
    @Published private(set) var statuses: [String: PackageStatus] = [:]
    @Published private(set) var outdatedPackages: [String: Int64] = [:]
    private static let hashesFileName = ".anemll-hashes.json"
    @Published var includeJeffV4: Bool = true {
        didSet { if persistDefaults { UserDefaults.standard.set(includeJeffV4, forKey: Self.includeJeffKey) } }
    }
    @Published var licensesAccepted: Bool = true {
        didSet { if persistDefaults { UserDefaults.standard.set(licensesAccepted, forKey: Self.licensesAcceptedKey) } }
    }
    @Published var plannerMode: PlannerSetupMode {
        didSet { if persistDefaults { UserDefaults.standard.set(plannerMode.rawValue, forKey: Self.modeKey) } }
    }
    @Published var selectedForgePackageID: String {
        didSet { if persistDefaults { UserDefaults.standard.set(selectedForgePackageID, forKey: Self.forgeVariantKey) } }
    }
    @Published var manifestURLString: String {
        didSet { if persistDefaults { UserDefaults.standard.set(manifestURLString, forKey: Self.manifestURLKey) } }
    }
    @Published var externalForgeURL: String {
        didSet { if persistDefaults { UserDefaults.standard.set(externalForgeURL, forKey: Self.externalForgeURLKey) } }
    }
    @Published var onboardingCompleted: Bool {
        didSet { if persistDefaults { UserDefaults.standard.set(onboardingCompleted, forKey: Self.onboardingCompletedKey) } }
    }
    @Published private(set) var lastNotice: String?

    let customModelsRoot: URL?
    let persistDefaults: Bool
    let forgeSupervisor: ManagedForgeSupervisor
    var stallTimeoutSeconds: Double = 20.0
    var onModelsUpdated: (() -> Void)?
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var resumeDataByURL: [String: Data] = [:]

    init(customModelsRoot: URL? = nil, forgePort: Int = 8081, persistDefaults: Bool = true) {
        self.customModelsRoot = customModelsRoot
        self.persistDefaults = persistDefaults
        self.forgeSupervisor = ManagedForgeSupervisor(port: forgePort, customModelsRoot: customModelsRoot)
        let hw = HardwareProfile.detect()
        self.hardware = hw
        if persistDefaults,
           let raw = UserDefaults.standard.string(forKey: Self.modeKey),
           let saved = PlannerSetupMode(rawValue: raw) {
            self.plannerMode = (saved == .managedForge && !ModelManifest.builtIn.packages.contains { $0.kind == .forge && !$0.files.isEmpty })
                ? .externalForge
                : saved
        } else {
            self.plannerMode = hw.recommendedPlannerMode
        }
        let defaultVariant = hw.recommendedForgePackage(in: .builtIn)?.id ?? "qwen-35b-compact"
        if persistDefaults, let savedVariant = UserDefaults.standard.string(forKey: Self.forgeVariantKey), !savedVariant.isEmpty {
            self.selectedForgePackageID = savedVariant
        } else {
            self.selectedForgePackageID = defaultVariant
        }
        self.manifestURLString = persistDefaults
            ? (UserDefaults.standard.string(forKey: Self.manifestURLKey) ?? ModelManifest.defaultManifestURL)
            : ""
        self.externalForgeURL = persistDefaults ? (UserDefaults.standard.string(forKey: Self.externalForgeURLKey) ?? "http://127.0.0.1:8081") : "http://127.0.0.1:8081"
        self.onboardingCompleted = persistDefaults ? UserDefaults.standard.bool(forKey: Self.onboardingCompletedKey) : false
        self.includeJeffV4 = persistDefaults
            ? (UserDefaults.standard.object(forKey: Self.includeJeffKey) as? Bool ?? true)
            : true
        self.licensesAccepted = persistDefaults
            ? (UserDefaults.standard.object(forKey: Self.licensesAcceptedKey) as? Bool ?? true)
            : true
        refreshStatuses()
    }

    var modelsRoot: URL {
        customModelsRoot ?? VoiceModelPaths.modelsRoot
    }

    var requiredCoreAIReady: Bool {
        manifest.packages
            .filter { $0.kind == .coreAI && $0.required }
            .allSatisfy { statuses[$0.id]?.isInstalled == true }
    }

    var missingRequiredCount: Int {
        manifest.packages
            .filter { $0.kind == .coreAI && $0.required }
            .filter { statuses[$0.id]?.isInstalled != true }
            .count
    }

    var forgePackages: [ModelPackage] {
        manifest.packages.filter { $0.kind == .forge }
    }

    var downloadableForgePackages: [ModelPackage] {
        forgePackages.filter { !$0.files.isEmpty }
    }

    var availablePlannerModes: [PlannerSetupMode] {
        if downloadableForgePackages.isEmpty {
            return [.externalForge, .coreAIOnly, .customAPI]
        }
        return [.managedForge, .externalForge, .coreAIOnly, .customAPI]
    }

    var selectedForgePackage: ModelPackage? {
        forgePackages.first(where: { $0.id == selectedForgePackageID })
            ?? hardware.recommendedForgePackage(in: manifest)
            ?? forgePackages.first
    }

    var isDownloadingAny: Bool {
        !downloadTasks.isEmpty
    }

    /// Packages selected for one-click "Download & Install Everything":
    /// all required Core AI models + optional Jeff v4 (if toggled on) + selected Forge variant (when downloadable).
    var selectedInstallPackages: [ModelPackage] {
        var list = manifest.packages.filter { $0.kind == .coreAI && ($0.required || (includeJeffV4 && $0.id == "jeff-v4")) }
        if plannerMode == .managedForge, let forgePkg = selectedForgePackage, !forgePkg.files.isEmpty {
            list.append(forgePkg)
        }
        return list
    }

    /// Remaining download bytes for packages in `selectedInstallPackages` not yet installed.
    var pendingDownloadBytes: Int64 {
        selectedInstallPackages
            .filter { statuses[$0.id]?.isInstalled != true }
            .reduce(Int64(0)) { $0 + max(Int64(0), $1.totalBytes) }
    }

    /// Positive byte shortfall if free disk space is insufficient for `pendingDownloadBytes` + 2 GB safety headroom.
    func diskSpaceShortfallBytes(freeBytes: Int64? = nil) -> Int64 {
        let needed = pendingDownloadBytes
        guard needed > 0 else { return 0 }
        let available = freeBytes ?? hardware.freeDiskBytes
        guard available > 0 else { return 0 }
        let requiredWithHeadroom = needed + Self.diskHeadroomBytes
        return max(Int64(0), requiredWithHeadroom - available)
    }

    var hasFailedOrStalled: Bool {
        statuses.values.contains { $0.isFailed || $0.isStalled }
    }

    var anyStalled: Bool {
        statuses.values.contains { $0.isStalled }
    }

    func outdatedBytes(for id: String) -> Int64 {
        outdatedPackages[id] ?? 0
    }

    var outdatedPackageList: [ModelPackage] {
        manifest.packages.filter { (outdatedPackages[$0.id] ?? 0) > 0 }
    }

    var totalOutdatedBytes: Int64 {
        outdatedPackages.values.reduce(0, +)
    }

    func updateAllOutdated() {
        for pkg in outdatedPackageList where !pkg.files.isEmpty {
            downloadPackage(pkg)
        }
    }

    var overallDownloadSummary: OverallDownloadSummary? {
        guard isDownloadingAny else { return nil }
        var totalBytes: Int64 = 0
        var downloadedBytes: Int64 = 0
        var speed: Double = 0
        var stalled = false
        for pkg in manifest.packages {
            guard let st = statuses[pkg.id] else { continue }
            switch st {
            case .downloading(let prog, _, let bps, _, let isSt):
                totalBytes += max(Int64(1), pkg.totalBytes)
                downloadedBytes += Int64(Double(max(Int64(1), pkg.totalBytes)) * prog)
                speed += bps
                if isSt { stalled = true }
            case .verifying:
                totalBytes += max(Int64(1), pkg.totalBytes)
                downloadedBytes += max(Int64(1), pkg.totalBytes)
            default:
                break
            }
        }
        guard totalBytes > 0 else { return nil }
        let prog = min(1.0, Double(downloadedBytes) / Double(totalBytes))
        let eta: Int? = speed > 1024 ? Int(Double(max(Int64(0), totalBytes - downloadedBytes)) / speed) : nil
        return OverallDownloadSummary(
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
            progress: prog,
            speedBytesPerSec: speed,
            etaSeconds: eta,
            stalled: stalled
        )
    }

    func downloadAllSelected() {
        for pkg in selectedInstallPackages where statuses[pkg.id]?.isInstalled != true && !pkg.files.isEmpty {
            downloadPackage(pkg)
        }
    }

    func retryFailed() {
        for pkg in manifest.packages {
            guard let st = statuses[pkg.id] else { continue }
            if st.isFailed || st.isStalled {
                cancelDownload(id: pkg.id)
                downloadPackage(pkg)
            }
        }
    }

    func refreshStatuses() {
        hardware = HardwareProfile.detect()
        var next = statuses
        for pkg in manifest.packages {
            if case .downloading = next[pkg.id] { continue }
            if case .verifying = next[pkg.id] { continue }
            if let existing = installedDirectory(for: pkg) {
                let bytes = VoiceModelPaths.directoryBytes(at: existing)
                next[pkg.id] = .installed(bytes: bytes > 0 ? bytes : pkg.totalBytes, path: existing)
            } else {
                next[pkg.id] = .missing
            }
        }
        statuses = next
    }

    func installedDirectory(for pkg: ModelPackage) -> URL? {
        let fm = FileManager.default
        if let customRoot = customModelsRoot {
            let dir = customRoot.appendingPathComponent(pkg.installSubpath, isDirectory: true)
            return pkg.requiredFiles.allSatisfy { fm.isReadableFile(atPath: dir.appendingPathComponent($0).path) } ? dir : nil
        }
        switch pkg.id {
        case "whisper-small-en":
            let dir = VoiceModelPaths.resolveWhisperRoot(fm: fm)
            return pkg.requiredFiles.allSatisfy { fm.isReadableFile(atPath: dir.appendingPathComponent($0).path) } ? dir : nil
        case "gemma-4-e2b-vision":
            let dir = VoiceModelPaths.resolveGemmaVisionRoot(fm: fm)
            return pkg.requiredFiles.allSatisfy { fm.isReadableFile(atPath: dir.appendingPathComponent($0).path) } ? dir : nil
        case "embedding-gemma-2":
            let dir = VoiceModelPaths.resolveEmbeddingsRoot(fm: fm)
            return pkg.requiredFiles.allSatisfy { fm.isReadableFile(atPath: dir.appendingPathComponent($0).path) } ? dir : nil
        case "jeff-v4":
            return VoiceModelPaths.resolveJeffPaths(fm: fm)?.buildDir
        default:
            if pkg.kind == .forge {
                let dir = modelsRoot.appendingPathComponent(pkg.installSubpath, isDirectory: true)
                return pkg.requiredFiles.allSatisfy { fm.isReadableFile(atPath: dir.appendingPathComponent($0).path) } ? dir : nil
            }
            let dir = modelsRoot.appendingPathComponent(pkg.installSubpath, isDirectory: true)
            return pkg.requiredFiles.allSatisfy { fm.isReadableFile(atPath: dir.appendingPathComponent($0).path) } ? dir : nil
        }
    }

    func loadManifest(from urlString: String) async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let baseURL = URL(string: trimmed), ["https", "http", "file"].contains(baseURL.scheme?.lowercased()) else {
            lastNotice = "Enter a valid https://, http://, or file:// models.json manifest URL."
            return
        }
        let fetchURL: URL
        if baseURL.scheme?.lowercased() == "https" || baseURL.scheme?.lowercased() == "http" {
            let sep = trimmed.contains("?") ? "&" : "?"
            fetchURL = URL(string: "\(trimmed)\(sep)t=\(Int(Date().timeIntervalSince1970))") ?? baseURL
        } else {
            fetchURL = baseURL
        }
        var req = URLRequest(url: fetchURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let decoded = try JSONDecoder().decode(ModelManifest.self, from: data)
            manifest = decoded
            manifestURLString = trimmed
            if plannerMode == .managedForge && downloadableForgePackages.isEmpty {
                plannerMode = .externalForge
            }
            if !decoded.packages.contains(where: { $0.id == selectedForgePackageID }),
               let rec = hardware.recommendedForgePackage(in: decoded) {
                selectedForgePackageID = rec.id
            }
            lastNotice = "Loaded manifest \(decoded.releaseTag) (\(decoded.packages.count) packages)."
            refreshStatuses()
            await verifyInstalledWeightsAgainstManifest()
        } catch {
            lastNotice = "Failed to load manifest: \(error.localizedDescription)"
        }
    }

    /// Compares every installed package inside `modelsRoot` against the SHA-256 digests in
    /// `manifest.packages`, flagging any package whose on-disk weights differ (e.g. Jeff v3 → v4)
    /// along with the exact delta byte size needed to update.
    func verifyInstalledWeightsAgainstManifest() async {
        let packages = manifest.packages.filter { !$0.files.isEmpty }
        let root = modelsRoot
        let currentStatuses = statuses

        let found: [String: Int64] = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var outdated: [String: Int64] = [:]
            for pkg in packages {
                if case .downloading = currentStatuses[pkg.id] { continue }
                if case .verifying = currentStatuses[pkg.id] { continue }
                let destRoot = root.appendingPathComponent(pkg.installSubpath, isDirectory: true)
                // Only check packages actually installed inside our managed models folder
                // (never flag dev-only local ~/Models/... overrides).
                guard pkg.requiredFiles.allSatisfy({ fm.isReadableFile(atPath: destRoot.appendingPathComponent($0).path) }) else {
                    continue
                }
                let receiptURL = destRoot.appendingPathComponent(Self.hashesFileName)
                if let receiptData = try? Data(contentsOf: receiptURL),
                   let saved = try? JSONDecoder().decode([String: String].self, from: receiptData) {
                    var fastMismatch = false
                    for entry in pkg.files {
                        let expected = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let fileURL = destRoot.appendingPathComponent(entry.relativePath)
                        if saved[entry.relativePath]?.lowercased() != expected || !fm.fileExists(atPath: fileURL.path) {
                            fastMismatch = true
                            break
                        }
                    }
                    if !fastMismatch { continue }
                }

                var deltaBytes: Int64 = 0
                var verifiedMap: [String: String] = [:]
                for entry in pkg.files {
                    let expected = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let fileURL = destRoot.appendingPathComponent(entry.relativePath)
                    let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
                    if fm.fileExists(atPath: fileURL.path),
                       (entry.bytes <= 0 || size == entry.bytes),
                       ModelChecksum.verify(fileURL: fileURL, expectedSHA256: expected) {
                        verifiedMap[entry.relativePath] = expected
                    } else {
                        deltaBytes += max(Int64(1), entry.bytes)
                    }
                }
                if deltaBytes == 0 {
                    if let data = try? JSONEncoder().encode(verifiedMap) {
                        try? data.write(to: receiptURL, options: .atomic)
                    }
                } else {
                    outdated[pkg.id] = deltaBytes
                }
            }
            return outdated
        }.value

        outdatedPackages = found
        if !found.isEmpty {
            CCTrace.event("models.outdated", ["count": found.count, "mb": Int(found.values.reduce(0, +) / 1_048_576)])
        }
    }

    /// Probes an external Option A ANEMLL Forge server (`/health` or `/v1/models`).
    func testExternalForge(urlString: String) async -> (ok: Bool, message: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let healthURL = URL(string: trimmed + "/health"),
              ["http", "https"].contains(healthURL.scheme?.lowercased()) else {
            return (false, "Enter a valid http:// or https:// Forge URL.")
        }
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 3.0
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                externalForgeURL = trimmed
                return (true, "Connected to ANEMLL Forge at \(trimmed)")
            }
            return (false, "Server responded with unexpected status.")
        } catch {
            return (false, "Unreachable: \(error.localizedDescription)")
        }
    }

    func downloadRequiredCoreAI() {
        for pkg in manifest.packages where pkg.kind == .coreAI && pkg.required {
            if statuses[pkg.id]?.isInstalled != true {
                downloadPackage(pkg)
            }
        }
    }

    /// Downloads, SHA-256 verifies, and atomically installs `pkg` (returns when finished).
    @discardableResult
    func downloadPackageAndWait(_ pkg: ModelPackage) async -> PackageStatus {
        downloadPackage(pkg)
        if let task = downloadTasks[pkg.id] {
            await task.value
        }
        return statuses[pkg.id] ?? .missing
    }

    func downloadPackage(_ pkg: ModelPackage) {
        guard downloadTasks[pkg.id] == nil else { return }
        guard !pkg.files.isEmpty else {
            statuses[pkg.id] = .failed("Configure a models.json manifest URL first.")
            return
        }
        let effectiveDownloadBytes = outdatedPackages[pkg.id] ?? pkg.totalBytes
        let needed = effectiveDownloadBytes + Self.diskHeadroomBytes
        if customModelsRoot == nil && hardware.freeDiskBytes > 0 && hardware.freeDiskBytes < needed {
            let needGB = String(format: "%.1f GB", Double(needed) / 1_073_741_824.0)
            let availGB = String(format: "%.1f GB", Double(hardware.freeDiskBytes) / 1_073_741_824.0)
            statuses[pkg.id] = .failed("Not enough disk space: need \(needGB) free, only \(availGB) available.")
            return
        }
        statuses[pkg.id] = .downloading(progress: 0, detail: "Checking existing files…")
        let targetRoot = modelsRoot
        let stallTimeout = stallTimeoutSeconds
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.downloadTasks[pkg.id] = nil }
            let fm = FileManager.default
            let destRoot = targetRoot.appendingPathComponent(pkg.installSubpath, isDirectory: true)
            let stagingRoot = targetRoot.appendingPathComponent(".\(pkg.installSubpath).staging-\(UUID().uuidString.prefix(6))", isDirectory: true)
            do {
                try? fm.removeItem(at: stagingRoot)
                try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

                // Delta reuse: clone any already-installed files whose SHA-256 matches the new
                // manifest directly into staging (zero-copy APFS clone), downloading only changed files.
                let partition: (reused: [ModelFileEntry], toDownload: [ModelFileEntry]) = await Task.detached(priority: .utility) {
                    var reused: [ModelFileEntry] = []
                    var toDownload: [ModelFileEntry] = []
                    let localFM = FileManager.default
                    for entry in pkg.files {
                        let existing = destRoot.appendingPathComponent(entry.relativePath)
                        let size = (try? localFM.attributesOfItem(atPath: existing.path)[.size] as? NSNumber)?.int64Value ?? -1
                        if localFM.fileExists(atPath: existing.path),
                           (entry.bytes <= 0 || size == entry.bytes),
                           ModelChecksum.verify(fileURL: existing, expectedSHA256: entry.sha256) {
                            reused.append(entry)
                        } else {
                            toDownload.append(entry)
                        }
                    }
                    return (reused, toDownload)
                }.value

                for entry in partition.reused {
                    try Task.checkCancellation()
                    let src = destRoot.appendingPathComponent(entry.relativePath)
                    let dst = stagingRoot.appendingPathComponent(entry.relativePath)
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                    try fm.copyItem(at: src, to: dst)
                }

                let downloadFiles = partition.toDownload
                let totalExpectedBytes = max(Int64(1), downloadFiles.reduce(Int64(0)) { $0 + max(Int64(1), $1.bytes) })
                var completedBytes: Int64 = 0
                for (index, entry) in downloadFiles.enumerated() {
                    try Task.checkCancellation()
                    guard let fileURL = URL(string: entry.url) else {
                        throw VoiceFailure("Invalid download URL for \(entry.relativePath).")
                    }
                    let baseBytes = completedBytes
                    let fileLabel = (entry.relativePath as NSString).lastPathComponent
                    let fileIdx = index + 1
                    let totalFiles = downloadFiles.count
                    self.statuses[pkg.id] = .downloading(
                        progress: min(0.99, Double(baseBytes) / Double(totalExpectedBytes)),
                        detail: "\(fileLabel) (\(fileIdx)/\(totalFiles))…"
                    )
                    let savedResume = self.resumeDataByURL[entry.url]
                    let downloader = StreamingFileDownloader(
                        stallTimeoutSeconds: stallTimeout,
                        onProgress: { [weak self] written, expected, speed, fileETA in
                            let denom = max(totalExpectedBytes, baseBytes + max(written, expected))
                            let curBytes = baseBytes + written
                            let frac = min(0.99, Double(curBytes) / Double(max(Int64(1), denom)))
                            let pkgETA: Int? = speed > 1024 ? Int(Double(max(Int64(0), denom - curBytes)) / speed) : fileETA
                            var parts = ["\(fileLabel) (\(fileIdx)/\(totalFiles))", "\(Self.formatBytes(curBytes)) / \(Self.formatBytes(denom))"]
                            if speed > 1024 { parts.append(Self.formatSpeed(speed)) }
                            if let eta = pkgETA { parts.append(Self.formatETA(eta)) }
                            let detail = parts.joined(separator: " · ")
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                if case .downloading = self.statuses[pkg.id] {
                                    self.statuses[pkg.id] = .downloading(progress: frac, detail: detail, bytesPerSec: speed, etaSeconds: pkgETA, stalled: false)
                                }
                            }
                        },
                        onStall: { [weak self] stalled in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                if case .downloading(let prog, let detail, _, _, _) = self.statuses[pkg.id] {
                                    let msg = stalled ? "Stalled — waiting for server (click Retry to resume)" : detail
                                    self.statuses[pkg.id] = .downloading(progress: prog, detail: msg, bytesPerSec: 0, etaSeconds: nil, stalled: stalled)
                                }
                            }
                        },
                        onResumeData: { [weak self] data in
                            Task { @MainActor [weak self] in
                                self?.resumeDataByURL[entry.url] = data
                            }
                        }
                    )
                    let (tmpURL, resp) = try await downloader.download(from: fileURL, resumeData: savedResume)
                    self.resumeDataByURL.removeValue(forKey: entry.url)
                    if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        try? fm.removeItem(at: tmpURL)
                        throw VoiceFailure("HTTP \(http.statusCode) downloading \(entry.relativePath).")
                    }
                    self.statuses[pkg.id] = .verifying
                    let verified = await Task.detached(priority: .utility) {
                        ModelChecksum.verify(fileURL: tmpURL, expectedSHA256: entry.sha256)
                    }.value
                    guard verified else {
                        try? fm.removeItem(at: tmpURL)
                        throw VoiceFailure("SHA-256 mismatch for \(entry.relativePath). Click Retry.")
                    }
                    let target = stagingRoot.appendingPathComponent(entry.relativePath)
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                    try fm.moveItem(at: tmpURL, to: target)
                    if fileLabel == "anemll-forge" {
                        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
                    }
                    completedBytes += max(Int64(1), entry.bytes)
                }
                var receipt: [String: String] = [:]
                for entry in pkg.files {
                    receipt[entry.relativePath] = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
                if let receiptData = try? JSONEncoder().encode(receipt) {
                    try? receiptData.write(to: stagingRoot.appendingPathComponent(Self.hashesFileName), options: .atomic)
                }
                if fm.fileExists(atPath: destRoot.path) { try fm.removeItem(at: destRoot) }
                try fm.moveItem(at: stagingRoot, to: destRoot)
                let size = VoiceModelPaths.directoryBytes(at: destRoot)
                self.outdatedPackages.removeValue(forKey: pkg.id)
                self.statuses[pkg.id] = .installed(bytes: size, path: destRoot)
                CCTrace.event("models.installed", ["files": pkg.files.count, "reused": partition.reused.count, "mb": Int(size / 1_048_576)])
                self.onModelsUpdated?()
            } catch is CancellationError {
                try? fm.removeItem(at: stagingRoot)
                self.refreshStatuses()
            } catch {
                try? fm.removeItem(at: stagingRoot)
                self.statuses[pkg.id] = .failed(error.localizedDescription)
            }
        }
        downloadTasks[pkg.id] = task
    }

    func cancelDownload(id: String) {
        downloadTasks[id]?.cancel()
        downloadTasks[id] = nil
    }

    func shutdown() {
        for task in downloadTasks.values { task.cancel() }
        downloadTasks.removeAll()
        forgeSupervisor.stop(userRequested: false)
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 1.0 { return String(format: "%.2f GB", gb) }
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 1.0 { return String(format: "%.0f MB", mb) }
        let kb = Double(bytes) / 1024.0
        return String(format: "%.0f KB", max(1.0, kb))
    }

    nonisolated static func formatSpeed(_ bytesPerSec: Double) -> String {
        let mbps = bytesPerSec / 1_048_576.0
        if mbps >= 1.0 { return String(format: "%.1f MB/s", mbps) }
        return String(format: "%.0f KB/s", max(1.0, bytesPerSec / 1024.0))
    }

    nonisolated static func formatETA(_ seconds: Int) -> String {
        let s = max(1, seconds)
        if s < 60 { return "~\(s)s left" }
        let mins = s / 60
        let rem = s % 60
        if mins < 60 { return rem == 0 ? "~\(mins)m left" : "~\(mins)m \(rem)s left" }
        let hrs = mins / 60
        return "~\(hrs)h \(mins % 60)m left"
    }

    /// Upfront time estimate shown BEFORE clicking Download so users know what to expect.
    nonisolated static func estimatedTimeSummary(bytes: Int64) -> String {
        guard bytes > 0 else { return "Nothing to download" }
        let fastSec = max(5, Int(Double(bytes) / (62.5 * 1_048_576.0)))  // ~500 Mbps
        let medSec = max(10, Int(Double(bytes) / (12.5 * 1_048_576.0)))  // ~100 Mbps
        func shortTime(_ sec: Int) -> String {
            if sec < 60 { return "\(sec)s" }
            let m = max(1, (sec + 30) / 60)
            return "\(m) min"
        }
        return "\(formatBytes(bytes)) · ~\(shortTime(fastSec)) at 500 Mbps / ~\(shortTime(medSec)) at 100 Mbps"
    }
}
