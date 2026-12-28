#if canImport(AppKit)
import AppKit
#endif
import Combine
import CryptoKit
import Darwin
import Foundation

/// Lightweight Apple Silicon chip detection for safe Core AI compute-unit defaults.
enum CoreAIHardware {
    static let cpuBrand: String = {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }()

    /// Apple M1 / M1 Pro / M1 Max / M1 Ultra (H13G/H13C ANE).
    static var isAppleM1Family: Bool {
        cpuBrand.contains("Apple M1")
    }
}

/// Tracks in-process Core AI model loads so first-run ANE cache compilation (>2 s)
/// is clearly surfaced in the UI instead of appearing frozen.
@MainActor
final class CoreAIWarmupMonitor: ObservableObject {
    static let shared = CoreAIWarmupMonitor()

    @Published private(set) var activeModel: String?
    @Published private(set) var elapsedSeconds: Int = 0

    private var activeLoads: [UUID: (name: String, started: Date)] = [:]
    private var tickTask: Task<Void, Never>?

    var isCompilingCache: Bool {
        activeModel != nil && elapsedSeconds >= 2
    }

    var statusLabel: String? {
        guard let model = activeModel, elapsedSeconds >= 2 else { return nil }
        return "Compiling \(model) cache… (\(elapsedSeconds)s)"
    }

    nonisolated static func begin(_ modelName: String) -> UUID {
        let token = UUID()
        let started = Date()
        Task { @MainActor in
            CoreAIWarmupMonitor.shared.registerLoad(token: token, name: modelName, started: started)
        }
        return token
    }

    nonisolated static func end(_ token: UUID) {
        Task { @MainActor in
            CoreAIWarmupMonitor.shared.finishLoad(token: token)
        }
    }

    private func registerLoad(token: UUID, name: String, started: Date) {
        activeLoads[token] = (name, started)
        refreshPublished()
        if tickTask == nil {
            tickTask = Task { @MainActor [weak self] in
                while let self, !self.activeLoads.isEmpty, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self.refreshPublished()
                }
                self?.tickTask = nil
            }
        }
    }

    private func finishLoad(token: UUID) {
        activeLoads.removeValue(forKey: token)
        refreshPublished()
        if activeLoads.isEmpty {
            tickTask?.cancel()
            tickTask = nil
        }
    }

    private func refreshPublished() {
        guard let oldest = activeLoads.values.min(by: { $0.started < $1.started }) else {
            activeModel = nil
            elapsedSeconds = 0
            return
        }
        activeModel = oldest.name
        elapsedSeconds = max(0, Int(Date().timeIntervalSince(oldest.started)))
    }
}

/// Unified on-disk model path resolver for all Core AI models and Managed ANEMLL Forge.
/// Checks `~/Library/Application Support/AnemllAgentHost/Models/<name>` first (the
/// consumer installer target), then seamlessly falls back to existing dev locations
/// so current developer setups continue working with zero migration friction.
enum VoiceModelPaths {
    static var appSupportRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AnemllAgentHost", isDirectory: true)
    }

    static var modelsRoot: URL {
        appSupportRoot.appendingPathComponent("Models", isDirectory: true)
    }

    static var whisperInstallDir: URL {
        modelsRoot.appendingPathComponent("WhisperSmallEN", isDirectory: true)
    }

    static var gemmaVisionInstallDir: URL {
        modelsRoot.appendingPathComponent("ForgeE2B", isDirectory: true)
    }

    static var embeddingsInstallDir: URL {
        modelsRoot.appendingPathComponent("EmbeddingGemma2", isDirectory: true)
    }

    static var jeffV4InstallDir: URL {
        modelsRoot.appendingPathComponent("JeffV4", isDirectory: true)
    }

    static var managedForgeInstallDir: URL {
        modelsRoot.appendingPathComponent("Qwen35BCompact", isDirectory: true)
    }

    static let forgeVariantSubpaths = [
        "Qwen35BCompact",
        "Qwen35BBalanced",
        "Qwen35BMax",
        "Qwen35BForge",
    ]

    /// Resolve Whisper Small EN (Core AI): unified Models dir -> legacy App Support dir.
    static func resolveWhisperRoot(fm: FileManager = .default, customModelsRoot: URL? = nil) -> URL {
        let required = ["encode.aimodel/main.mlirb", "decode.aimodel/main.mlirb", "mel.bin", "vocabulary.json"]
        let primary = (customModelsRoot ?? modelsRoot).appendingPathComponent("WhisperSmallEN", isDirectory: true)
        var candidates = [primary]
        if customModelsRoot == nil {
            candidates.append(appSupportRoot.appendingPathComponent("WhisperSmallEN", isDirectory: true))
        }
        return firstValid(candidates, required: required, fm: fm) ?? primary
    }

    /// Resolve Gemma 4 E2B + Vision (Core AI): unified Models dir -> legacy App Support dir.
    static func resolveGemmaVisionRoot(fm: FileManager = .default, customModelsRoot: URL? = nil) -> URL {
        let required = ["tokenizer.model", "layers.npy", "tree8.aimodel/main.mlirb", "drafter.aimodel/main.mlirb"]
        let primary = (customModelsRoot ?? modelsRoot).appendingPathComponent("ForgeE2B", isDirectory: true)
        var candidates = [primary]
        if customModelsRoot == nil {
            candidates.append(appSupportRoot.appendingPathComponent("ForgeE2B", isDirectory: true))
        }
        return firstValid(candidates, required: required, fm: fm) ?? primary
    }

    /// Resolve EmbeddingGemma 2 (Core AI): unified Models dir -> legacy ~/.anemll-embeddings dir.
    static func resolveEmbeddingsRoot(fm: FileManager = .default, customModelsRoot: URL? = nil) -> URL {
        let required = [
            "ane/host/tokenizer.model",
            "ane/host/embed_tokens.safetensors",
            "ane/text_embeds_s320/text_embeds_s320.aimodel/main.mlirb",
        ]
        let primary = (customModelsRoot ?? modelsRoot).appendingPathComponent("EmbeddingGemma2", isDirectory: true)
        var candidates = [primary]
        if customModelsRoot == nil {
            candidates.append(fm.homeDirectoryForCurrentUser.appendingPathComponent(".anemll-embeddings", isDirectory: true))
        }
        return firstValid(candidates, required: required, fm: fm) ?? primary
    }

    /// Resolve Jeff v4/v3 Core AI paths. Supports a single slim self-contained folder
    /// (`Models/JeffV4` containing `coreai/manifest.json` + `tokenizer.json` +
    /// `decision_config.json` + `embed_tokens_fp16.npy`, omitting the unused 1.6 GB
    /// `model.safetensors`), as well as split dev paths (`~/Models/jeff-ane` + `~/Models/jeff-coreai`).
    /// Verified Jeff adapter capability tier so host routing can distinguish
    /// balanced V4 weights (`v4-balanced-e3-s0`, safe on widths 1..5) from legacy
    /// unbalanced V4 / V3 weights and fall back cleanly when balanced weights are absent.
    enum JeffAdapterCapability: String, Equatable, Sendable {
        case v2
        case v3
        case v4Unbalanced = "v4_unbalanced"
        case v4Balanced = "v4_balanced"

        var isBalancedV4: Bool { self == .v4Balanced }
    }

    /// Known verified SHA-256 digests of balanced V4 `readout.safetensors` weights.
    static let knownBalancedV4ReadoutSHA256: Set<String> = [
        "f7e42ff239cc58520502281eb300c0bb8c4939756557f5c1343080badbd1eb57"
    ]

    /// Deterministically identifies whether a resolved Jeff Core AI package is balanced V4.
    /// Checks (1) resolved symlink paths, (2) `manifest.json` convert source path / tier tag,
    /// and (3) `readout.safetensors` SHA-256 against verified balanced digests.
    static func jeffAdapterCapability(
        modelDir: URL,
        buildDir: URL,
        adapterVersion: Int,
        fm: FileManager = .default
    ) -> JeffAdapterCapability {
        if adapterVersion <= 2 { return .v2 }
        if adapterVersion == 3 { return .v3 }
        let resolvedBuild = buildDir.resolvingSymlinksInPath().path.lowercased()
        let resolvedModel = modelDir.resolvingSymlinksInPath().path.lowercased()
        if resolvedBuild.contains("balanced") || resolvedModel.contains("balanced") {
            return .v4Balanced
        }
        let manifestURL = buildDir.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: manifestURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let tier = (obj["adapter_tier"] as? String)?.lowercased(), tier.contains("balanced") {
                return .v4Balanced
            }
            if let convert = obj["convert"] as? [String: Any],
               let src = (convert["model"] as? String)?.lowercased(),
               src.contains("balanced") {
                return .v4Balanced
            }
        }
        let readoutCandidates = [
            modelDir.appendingPathComponent("readout.safetensors"),
            buildDir.deletingLastPathComponent().appendingPathComponent("model/readout.safetensors"),
        ]
        for url in readoutCandidates where fm.isReadableFile(atPath: url.path) {
            if let data = try? Data(contentsOf: url) {
                let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                if knownBalancedV4ReadoutSHA256.contains(hex) {
                    return .v4Balanced
                }
            }
        }
        return .v4Unbalanced
    }

    static func isBalancedJeffV4Installed(
        pinV3: Bool = CommandLine.arguments.contains("--jeff-v3"),
        env: [String: String] = ProcessInfo.processInfo.environment,
        fm: FileManager = .default,
        customUnifiedRoot: URL? = nil
    ) -> Bool {
        guard let found = resolveJeffPaths(pinV3: pinV3, env: env, fm: fm, customUnifiedRoot: customUnifiedRoot) else {
            return false
        }
        return jeffAdapterCapability(modelDir: found.modelDir, buildDir: found.buildDir, adapterVersion: found.adapterVersion, fm: fm).isBalancedV4
    }

    static func resolveJeffPaths(
        pinV3: Bool = CommandLine.arguments.contains("--jeff-v3"),
        env: [String: String] = ProcessInfo.processInfo.environment,
        fm: FileManager = .default,
        customUnifiedRoot: URL? = nil
    ) -> (modelDir: URL, buildDir: URL, adapterVersion: Int)? {
        let modelFiles = ["tokenizer.json", "decision_config.json", "embed_tokens_fp16.npy"]
        let unified = customUnifiedRoot ?? jeffV4InstallDir
        let unifiedCoreAI = unified.appendingPathComponent("coreai", isDirectory: true)
        if !pinV3,
           env["JEFF_MODEL"] == nil, env["JEFF_BUILD"] == nil,
           modelFiles.allSatisfy({ fm.isReadableFile(atPath: unified.appendingPathComponent($0).path) }),
           fm.isReadableFile(atPath: unifiedCoreAI.appendingPathComponent("manifest.json").path) {
            return (unified, unifiedCoreAI, 4)
        }
        if customUnifiedRoot != nil { return nil }

        let home = fm.homeDirectoryForCurrentUser
        let modelCandidates: [URL] = [
            env["JEFF_MODEL"].map { URL(fileURLWithPath: $0) },
            unified,
            appSupportRoot.appendingPathComponent("JeffModel", isDirectory: true),
            home.appendingPathComponent("Models/jeff-coreai/adapters/macos-v4/model", isDirectory: true),
            home.appendingPathComponent("Models/jeff-coreai/adapters/macos-v4-balanced-e3-s0/model", isDirectory: true),
            home.appendingPathComponent("Models/jeff-ane/base/model", isDirectory: true),
        ].compactMap { $0 }
        guard let modelDir = firstValid(modelCandidates, required: modelFiles, fm: fm) else { return nil }

        var buildCandidates: [(URL, Int)] = []
        if let customBuild = env["JEFF_BUILD"] {
            let ver = customBuild.lowercased().contains("v4") ? 4 : 3
            buildCandidates.append((URL(fileURLWithPath: customBuild), ver))
        }
        if !pinV3 {
            buildCandidates.append((unifiedCoreAI, 4))
            buildCandidates.append((appSupportRoot.appendingPathComponent("JeffBuild", isDirectory: true), 4))
            buildCandidates.append((home.appendingPathComponent("Models/jeff-coreai/adapters/macos-v4/coreai", isDirectory: true), 4))
            buildCandidates.append((home.appendingPathComponent("Models/jeff-coreai/adapters/macos-v4-balanced-e3-s0/coreai", isDirectory: true), 4))
            buildCandidates.append((home.appendingPathComponent("Models/jeff-coreai/adapters/macos-v4-e3-s0/coreai", isDirectory: true), 4))
        }
        buildCandidates.append((home.appendingPathComponent("Models/jeff-coreai/adapters/macos-v3/coreai", isDirectory: true), 3))
        buildCandidates.append((home.appendingPathComponent("Models/jeff-coreai/adapters/macos-v2/coreai", isDirectory: true), 2))
        guard let (buildDir, ver) = buildCandidates.first(where: { dir, _ in
            fm.isReadableFile(atPath: dir.appendingPathComponent("manifest.json").path)
        }) else { return nil }
        return (modelDir, buildDir, ver)
    }

    /// Directory for user-reinstalled/updated helper apps (e.g. `AnemllForgeMac.app`).
    static var userHelpersRoot: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("AnemllAgentHost/Helpers", isDirectory: true)
    }

    static var userInstalledForgeAppURL: URL {
        userHelpersRoot.appendingPathComponent("AnemllForgeMac.app", isDirectory: true)
    }

    static var bundledForgeAppURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AnemllForgeMac.app", isDirectory: true)
    }

    /// Reads `(CFBundleShortVersionString, CFBundleVersion)` from an `.app` bundle's Info.plist.
    static func appBundleVersion(at appURL: URL) -> (version: String, build: Int)? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String else {
            return nil
        }
        let build = Int(plist["CFBundleVersion"] as? String ?? "0") ?? 0
        return (version, build)
    }

    private static func compareVersions(_ lhs: (String, Int), _ rhs: (String, Int)) -> Int {
        let lParts = lhs.0.split(separator: ".").map { Int($0) ?? 0 }
        let rParts = rhs.0.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(lParts.count, rParts.count)
        for i in 0..<count {
            let l = i < lParts.count ? lParts[i] : 0
            let r = i < rParts.count ? rParts[i] : 0
            if l != r { return l > r ? 1 : -1 }
        }
        if lhs.1 != rhs.1 { return lhs.1 > rhs.1 ? 1 : -1 }
        return 0
    }

    /// Locate the newest valid `AnemllForgeMac` app bundle: prefers whichever of the user-updated
    /// override (`~/Library/Application Support/AnemllAgentHost/Helpers/AnemllForgeMac.app`) or
    /// the host-bundled `Contents/Helpers/AnemllForgeMac.app` is newer (ties favor user-reinstalled),
    /// then falls back to `/Applications/AnemllForgeMac*.app`.
    static func resolveForgeAppBundle(fm: FileManager = .default) -> URL? {
        func isValid(_ url: URL) -> Bool {
            fm.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS/AnemllForgeMac").path)
        }
        let userApp = userInstalledForgeAppURL
        let bundledApp = bundledForgeAppURL
        let hasUser = isValid(userApp)
        let hasBundled = isValid(bundledApp)
        if hasUser && hasBundled {
            if let uv = appBundleVersion(at: userApp), let bv = appBundleVersion(at: bundledApp) {
                return compareVersions(uv, bv) >= 0 ? userApp : bundledApp
            }
            return userApp
        }
        if hasUser { return userApp }
        if hasBundled { return bundledApp }

        let fallbacks: [URL] = [
            URL(fileURLWithPath: "/Applications/AnemllForgeMac-0.2.6.app", isDirectory: true),
            URL(fileURLWithPath: "/Applications/AnemllForgeMac.app", isDirectory: true),
        ]
        return fallbacks.first(where: isValid)
    }

    static let minimumRequiredForgeVersion = "0.2.6"

    struct OutdatedForgeFinding: Equatable, Sendable {
        let version: String
        let path: String
        let isRunning: Bool
    }

    static func isForgeVersionSupported(_ version: String) -> Bool {
        compareVersions((version, 0), (minimumRequiredForgeVersion, 0)) >= 0
    }

    /// Detects an outdated pre-0.2.6 `AnemllForgeMac` app that would actually affect this Mac:
    /// 1) Always alerts if a currently running Forge process is `< 0.2.6`.
    /// 2) If Forge is not running, only alerts if `resolveForgeAppBundle()` itself (the bundle
    ///    `AnemllAgentHost` would launch) is `< 0.2.6` — never nags about unused stopped copies
    ///    in `/Applications` when bundled `v0.2.6+` is ready.
    static func detectOutdatedForge(fm: FileManager = .default) -> OutdatedForgeFinding? {
        #if canImport(AppKit)
        // 1) Check currently running Forge processes first (highest priority).
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            let bid = app.bundleIdentifier?.lowercased() ?? ""
            let exe = app.executableURL?.lastPathComponent.lowercased() ?? ""
            guard bid == "com.anemll.forge" || exe.contains("anemllforge") else { continue }
            if let bundleURL = app.bundleURL, let info = appBundleVersion(at: bundleURL),
               !isForgeVersionSupported(info.version) {
                return OutdatedForgeFinding(version: info.version, path: bundleURL.path, isRunning: true)
            }
        }
        #endif
        // 2) Only flag an unrunning bundle if it is the active bundle AnemllAgentHost would launch.
        if let activeURL = resolveForgeAppBundle(fm: fm),
           let info = appBundleVersion(at: activeURL),
           !isForgeVersionSupported(info.version) {
            return OutdatedForgeFinding(version: info.version, path: activeURL.path, isRunning: false)
        }
        return nil
    }

    static func installedForgeVersionString() -> String {
        guard let appURL = resolveForgeAppBundle(),
              let v = appBundleVersion(at: appURL) else {
            return "0.2.6"
        }
        return v.version
    }

    /// Resolve a managed local `anemll-forge` server binary + model folder for Option B.
    /// Checks `preferredSubpath` first, then scans all known Forge variant folders.
    static func resolveManagedForge(
        preferredSubpath: String? = nil,
        customModelsRoot: URL? = nil,
        fm: FileManager = .default
    ) -> (binary: URL, modelDir: URL, subpath: String)? {
        let root = customModelsRoot ?? modelsRoot
        var subpaths: [String] = []
        if let preferredSubpath, !preferredSubpath.isEmpty { subpaths.append(preferredSubpath) }
        for s in forgeVariantSubpaths where !subpaths.contains(s) { subpaths.append(s) }

        let sharedBins: [URL] = customModelsRoot != nil ? [] : [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/anemll-forge"),
            URL(fileURLWithPath: "/usr/local/bin/anemll-forge"),
            URL(fileURLWithPath: "/opt/homebrew/bin/anemll-forge"),
        ]

        for sub in subpaths {
            let base = root.appendingPathComponent(sub, isDirectory: true)
            let binCandidates = [base.appendingPathComponent("anemll-forge")] + sharedBins
            guard let bin = binCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else { continue }
            for dir in [base.appendingPathComponent("model", isDirectory: true), base] {
                if fm.isReadableFile(atPath: dir.appendingPathComponent("config.json").path)
                    || fm.isReadableFile(atPath: dir.appendingPathComponent("meta.yaml").path) {
                    return (bin, dir, sub)
                }
            }
        }
        return nil
    }

    static func directoryBytes(at url: URL, fm: FileManager = .default) -> Int64 {
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true, let size = vals.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    private static func firstValid(_ dirs: [URL], required: [String], fm: FileManager) -> URL? {
        dirs.first { dir in
            required.allSatisfy { fm.isReadableFile(atPath: dir.appendingPathComponent($0).path) }
        }
    }
}
