import AppKit
import CryptoKit
import Foundation

/// Release metadata published at `releases/latest.json` on Hugging Face
/// (`anemll/anemll-agent-coreai`) alongside each notarized DMG.
struct AppReleaseInfo: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let version: String
    let build: Int
    let tag: String?
    let publishedAt: String?
    let dmgURL: String
    let sha256: String?
    let bytes: Int64?
    let notes: String?
    // Optional ANEMLL Forge metadata (bundled inside the Host DMG or standalone DMG)
    let forgeVersion: String?
    let forgeBuild: Int?
    let forgeDmgURL: String?
    let forgeSha256: String?
    let forgeBytes: Int64?

    var displayVersion: String { "v\(version) (b\(build))" }
    var displayForgeVersion: String {
        guard let fv = forgeVersion, !fv.isEmpty else { return "0.2.6" }
        return fv
    }
}

/// Checks Hugging Face (`anemll/anemll-agent-coreai/releases/latest.json`) for newer
/// notarized Host and ANEMLL Forge builds, downloads the DMG with live progress, verifies
/// SHA-256 + Apple Developer ID signature (`ARRY5366Y3`), stages an atomic replacement
/// (preserving macOS permissions and downloaded models), and relaunches cleanly.
@MainActor
final class AppUpdater: NSObject, ObservableObject {
    static let shared = AppUpdater()

    static let manifestURLString = "https://huggingface.co/anemll/anemll-agent-coreai/resolve/main/releases/latest.json"
    static let releasesPageURLString = "https://huggingface.co/anemll/anemll-agent-coreai/tree/main/releases"
    static let expectedTeamID = "ARRY5366Y3"

    enum State: Equatable {
        case idle
        case checking
        case upToDate(version: String, build: Int)
        case available(AppReleaseInfo)
        case forgeAvailable(AppReleaseInfo)
        case downloading(AppReleaseInfo, progress: Double, writtenBytes: Int64, totalBytes: Int64)
        case downloadingForge(AppReleaseInfo, progress: Double, writtenBytes: Int64, totalBytes: Int64)
        case verifying(String)
        case installing(String)
        case forgeInstalled(version: String)
        case manualInstall(AppReleaseInfo, message: String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastCheckedAt: Date? = nil
    @Published private(set) var dismissedBuild: Int? = nil
    @Published private(set) var dismissedForgeVersion: String? = nil

    private var downloadDelegate: UpdateDownloadDelegate?
    private var downloadSession: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var activeTask: Task<Void, Never>?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    var currentBundleID: String {
        Bundle.main.bundleIdentifier ?? "com.anemll.AnemllAgentHost"
    }

    var currentForgeVersion: (version: String, build: Int) {
        if let appURL = VoiceModelPaths.resolveForgeAppBundle(),
           let info = VoiceModelPaths.appBundleVersion(at: appURL) {
            return info
        }
        return ("0.0.0", 0)
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .downloadingForge, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    var isBannerVisible: Bool {
        switch state {
        case .idle:
            return false
        case .available(let info):
            return dismissedBuild != info.build
        case .forgeAvailable(let info):
            return dismissedForgeVersion != info.displayForgeVersion
        default:
            return true
        }
    }

    func dismissBanner() {
        switch state {
        case .available(let info):
            dismissedBuild = info.build
        case .forgeAvailable(let info):
            dismissedForgeVersion = info.displayForgeVersion
        case .upToDate, .failed, .manualInstall, .forgeInstalled:
            state = .idle
        default:
            break
        }
    }

    func openReleasesPage() {
        if let url = URL(string: Self.releasesPageURLString) {
            NSWorkspace.shared.open(url)
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        downloadDelegate = nil
        activeTask?.cancel()
        activeTask = nil
        switch state {
        case .downloading(let info, _, _, _):
            state = .available(info)
        case .downloadingForge:
            state = .idle
        default:
            state = .idle
        }
    }

    private func fetchLatestRelease() async throws -> AppReleaseInfo {
        let cacheBust = Int(Date().timeIntervalSince1970)
        guard let url = URL(string: "\(Self.manifestURLString)?t=\(cacheBust)") else {
            throw UpdaterError.message("Invalid update manifest URL.")
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
        req.setValue("AnemllAgentHost/\(currentVersion) (b\(currentBuild))", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw UpdaterError.message("Unexpected response from Hugging Face.")
        }
        guard http.statusCode == 200 else {
            throw UpdaterError.message("Update check returned HTTP \(http.statusCode).")
        }
        return try JSONDecoder().decode(AppReleaseInfo.self, from: data)
    }

    private func isForgeNewer(_ release: AppReleaseInfo) -> Bool {
        guard let remoteFV = release.forgeVersion, !remoteFV.isEmpty else { return false }
        let remoteFB = release.forgeBuild ?? 0
        let cur = currentForgeVersion
        return Self.isNewer(remoteVersion: remoteFV, remoteBuild: remoteFB,
                            currentVersion: cur.version, currentBuild: cur.build)
    }

    /// Checks Hugging Face `releases/latest.json` for a newer Host or ANEMLL Forge build.
    /// On manual checks (`quiet == false`), also refreshes `models.json` to detect updated model weights.
    func checkForUpdates(quiet: Bool = false) async {
        guard !isBusy else { return }
        if !quiet {
            dismissedBuild = nil
            dismissedForgeVersion = nil
            state = .checking
            let manifestURL = ModelManager.shared.manifestURLString
            if !manifestURL.isEmpty {
                Task { await ModelManager.shared.loadManifest(from: manifestURL) }
            }
        }
        do {
            let release = try await fetchLatestRelease()
            lastCheckedAt = Date()
            if Self.isNewer(remoteVersion: release.version, remoteBuild: release.build,
                            currentVersion: currentVersion, currentBuild: currentBuild) {
                if !quiet { dismissedBuild = nil }
                state = .available(release)
                CCTrace.event("updater.available", ["remote_build": release.build, "current_build": currentBuild])
            } else if isForgeNewer(release) {
                if !quiet { dismissedForgeVersion = nil }
                state = .forgeAvailable(release)
                CCTrace.event("updater.forge_available", ["build": release.forgeBuild ?? 0])
            } else {
                state = quiet ? .idle : .upToDate(version: currentVersion, build: currentBuild)
                CCTrace.event("updater.up_to_date", ["build": currentBuild])
            }
        } catch {
            if !quiet {
                state = .failed("Could not check Hugging Face: \(error.localizedDescription)")
            }
        }
    }

    /// Downloads and reinstalls/updates `AnemllForgeMac.app` directly from Hugging Face
    /// (uses standalone `forgeDmgURL` if published, otherwise extracts the verified bundled
    /// `AnemllForgeMac.app` from the latest `AnemllAgentHost` DMG) without quitting the Host app.
    func reinstallOrUpdateForge(from knownRelease: AppReleaseInfo? = nil) async {
        guard !isBusy else { return }
        state = .checking
        do {
            let release: AppReleaseInfo
            if let knownRelease {
                release = knownRelease
            } else {
                release = try await fetchLatestRelease()
            }
            let targetURLString = (release.forgeDmgURL?.isEmpty == false) ? release.forgeDmgURL! : release.dmgURL
            let expectedSha = (release.forgeDmgURL?.isEmpty == false) ? release.forgeSha256 : release.sha256
            let expectedBytes = (release.forgeDmgURL?.isEmpty == false) ? (release.forgeBytes ?? 0) : (release.bytes ?? 0)
            guard let url = URL(string: targetURLString) else {
                state = .failed("Invalid Forge download URL in release manifest.")
                return
            }
            state = .downloadingForge(release, progress: 0, writtenBytes: 0, totalBytes: expectedBytes)
            CCTrace.event("updater.forge_download_start")

            startDownload(
                url: url,
                onProgress: { [weak self] written, total in
                    guard let self else { return }
                    let denom = total > 0 ? total : expectedBytes
                    let frac = denom > 0 ? min(1.0, Double(written) / Double(denom)) : 0
                    self.state = .downloadingForge(release, progress: frac, writtenBytes: written, totalBytes: denom)
                },
                onComplete: { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let dmgURL):
                        self.verifyAndInstallForge(release: release, dmgURL: dmgURL, expectedSha: expectedSha)
                    case .failure(let error):
                        if (error as NSError).code == NSURLErrorCancelled {
                            self.state = .idle
                        } else {
                            self.state = .failed("Forge download failed: \(error.localizedDescription)")
                        }
                    }
                }
            )
        } catch {
            state = .failed("Could not check Hugging Face for Forge: \(error.localizedDescription)")
        }
    }

    /// Downloads the release DMG from Hugging Face, verifies SHA-256 and Developer ID signature,
    /// stages the replacement Host + bundled Forge app bundle, and swaps + relaunches cleanly.
    func startUpdate(_ release: AppReleaseInfo) {
        guard !isBusy else { return }
        guard let url = URL(string: release.dmgURL) else {
            state = .failed("Invalid download URL in release manifest.")
            return
        }
        let expectedTotal = release.bytes ?? 0
        state = .downloading(release, progress: 0, writtenBytes: 0, totalBytes: expectedTotal)
        CCTrace.event("updater.download_start", ["build": release.build])

        startDownload(
            url: url,
            onProgress: { [weak self] written, total in
                guard let self else { return }
                let denom = total > 0 ? total : expectedTotal
                let fraction = denom > 0 ? min(1.0, Double(written) / Double(denom)) : 0
                self.state = .downloading(release, progress: fraction, writtenBytes: written, totalBytes: denom)
            },
            onComplete: { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let dmgURL):
                    self.verifyAndInstallHost(release: release, dmgURL: dmgURL)
                case .failure(let error):
                    if (error as NSError).code == NSURLErrorCancelled {
                        self.state = .available(release)
                    } else {
                        self.state = .failed("Download failed: \(error.localizedDescription)")
                    }
                }
            }
        )
    }

    private func startDownload(
        url: URL,
        onProgress: @escaping @MainActor (Int64, Int64) -> Void,
        onComplete: @escaping @MainActor (Result<URL, Error>) -> Void
    ) {
        let delegate = UpdateDownloadDelegate(
            onProgress: { written, total in
                Task { @MainActor in onProgress(written, total) }
            },
            onFinished: { [weak self] result in
                Task { @MainActor [weak self] in
                    self?.downloadTask = nil
                    self?.downloadSession?.finishTasksAndInvalidate()
                    self?.downloadSession = nil
                    self?.downloadDelegate = nil
                    onComplete(result)
                }
            }
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        req.setValue("AnemllAgentHost/\(currentVersion) (b\(currentBuild))", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        self.downloadDelegate = delegate
        self.downloadSession = session
        self.downloadTask = task
        task.resume()
    }

    private func verifyAndInstallForge(release: AppReleaseInfo, dmgURL: URL, expectedSha: String?) {
        state = .verifying("Verifying ANEMLL Forge signature…")
        let destAppURL = VoiceModelPaths.userInstalledForgeAppURL

        activeTask = Task { [weak self] in
            let portOnline = await ModelManager.shared.forgeSupervisor.probeLocalPort()
            let wasRunning = ModelManager.shared.forgeSupervisor.isRunning || portOnline
            if wasRunning {
                ModelManager.shared.forgeSupervisor.stop(userRequested: false)
            }
            do {
                let installedVersion = try await Task.detached(priority: .userInitiated) {
                    try Self.performForgeVerificationAndInstall(
                        dmgURL: dmgURL,
                        expectedSha: expectedSha,
                        destAppURL: destAppURL
                    )
                }.value

                guard let self else { return }
                self.state = .forgeInstalled(version: installedVersion)
                CCTrace.event("updater.forge_installed")
                if wasRunning {
                    ModelManager.shared.forgeSupervisor.startBundledForgeAppServer()
                }
            } catch {
                guard let self else { return }
                self.state = .failed(error.localizedDescription)
                CCTrace.event("updater.forge_failed")
            }
        }
    }

    private func verifyAndInstallHost(release: AppReleaseInfo, dmgURL: URL) {
        state = .verifying("Verifying Apple Developer ID signature…")
        let bundleID = currentBundleID
        let currentAppURL = Bundle.main.bundleURL
        let currentPID = ProcessInfo.processInfo.processIdentifier

        activeTask = Task { [weak self] in
            let portOnline = await ModelManager.shared.forgeSupervisor.probeLocalPort()
            let forgeWasRunning = ModelManager.shared.forgeSupervisor.isRunning || portOnline
            do {
                let outcome = try await Task.detached(priority: .userInitiated) {
                    try Self.performHostVerificationAndStage(
                        release: release,
                        dmgURL: dmgURL,
                        expectedBundleID: bundleID,
                        currentAppURL: currentAppURL,
                        currentPID: currentPID
                    )
                }.value

                guard let self else { return }
                switch outcome {
                case .staged(let targetAppURL, let stagedAppURL, let savedDmgURL):
                    self.state = .installing("Installing \(release.displayVersion) & restarting…")
                    CCTrace.event("updater.install_relaunch", ["build": release.build, "resume_forge": forgeWasRunning ? 1 : 0])
                    if forgeWasRunning {
                        UserDefaults.standard.set(true, forKey: ManagedForgeSupervisor.resumeAfterUpdateKey)
                        UserDefaults.standard.set(true, forKey: ManagedForgeSupervisor.autoStartKey)
                        UserDefaults.standard.synchronize()
                    }
                    ModelManager.shared.forgeSupervisor.stop(userRequested: false)
                    try Self.launchSwapHelperAndQuit(
                        pid: currentPID,
                        targetAppURL: targetAppURL,
                        stagedAppURL: stagedAppURL,
                        dmgURL: savedDmgURL
                    )
                case .manualDMG(let savedDmgURL, let reason):
                    NSWorkspace.shared.open(savedDmgURL)
                    self.state = .manualInstall(release, message: reason)
                }
            } catch {
                guard let self else { return }
                self.state = .failed(error.localizedDescription)
                CCTrace.event("updater.failed", ["build": release.build])
            }
        }
    }

    private enum StageOutcome: Sendable {
        case staged(targetAppURL: URL, stagedAppURL: URL, dmgURL: URL)
        case manualDMG(dmgURL: URL, reason: String)
    }

    private nonisolated static func validateDownloadedDMG(_ dmgURL: URL, expectedSha: String?) throws {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: dmgURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 1_000_000 else {
            throw UpdaterError.message("Downloaded file is too small (\(size) bytes) — expected a DMG.")
        }
        if let fh = try? FileHandle(forReadingFrom: dmgURL) {
            let head = fh.readData(ofLength: 64)
            try? fh.close()
            if let text = String(data: head, encoding: .utf8)?.lowercased(),
               text.contains("<html") || text.contains("<!doctype") {
                throw UpdaterError.message("Hugging Face returned HTML instead of the DMG.")
            }
        }
        if let expectedHash = expectedSha?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expectedHash.isEmpty {
            let actualHash = try sha256File(dmgURL)
            guard actualHash == expectedHash else {
                try? fm.removeItem(at: dmgURL)
                throw UpdaterError.message("SHA-256 checksum mismatch. Update aborted for safety.")
            }
        }
    }

    private nonisolated static func verifySignedApp(_ appURL: URL, expectedBundleID: String?) throws {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String else {
            throw UpdaterError.message("Missing Info.plist inside downloaded app.")
        }
        if let expectedBundleID, bundleID != expectedBundleID {
            throw UpdaterError.message("Bundle identifier mismatch inside downloaded DMG.")
        }
        let verifyRes = runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        guard verifyRes.status == 0 else {
            throw UpdaterError.message("Code signature verification failed: \(verifyRes.output)")
        }
        let infoRes = runProcess("/usr/bin/codesign", ["-dvv", appURL.path])
        guard infoRes.status == 0, infoRes.output.contains("TeamIdentifier=\(expectedTeamID)") else {
            throw UpdaterError.message("Signing team verification failed (expected Anemll LLC \(expectedTeamID)).")
        }
    }

    private nonisolated static func performForgeVerificationAndInstall(
        dmgURL: URL,
        expectedSha: String?,
        destAppURL: URL
    ) throws -> String {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dmgURL) }
        try validateDownloadedDMG(dmgURL, expectedSha: expectedSha)

        let mountDir = fm.temporaryDirectory.appendingPathComponent("anemll-forge-mnt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
        var attached = false
        defer {
            if attached {
                _ = runProcess("/usr/bin/hdiutil", ["detach", mountDir.path, "-quiet", "-force"])
            }
            try? fm.removeItem(at: mountDir)
        }

        let attachRes = runProcess("/usr/bin/hdiutil", ["attach", dmgURL.path, "-mountpoint", mountDir.path, "-nobrowse", "-readonly", "-quiet"])
        guard attachRes.status == 0 else {
            throw UpdaterError.message("Could not mount downloaded DMG: \(attachRes.output)")
        }
        attached = true

        // Support either a standalone Forge DMG or the bundled helper inside AnemllAgentHost.app.
        let candidates = [
            mountDir.appendingPathComponent("AnemllForgeMac.app", isDirectory: true),
            mountDir.appendingPathComponent("AnemllAgentHost.app/Contents/Helpers/AnemllForgeMac.app", isDirectory: true),
        ]
        guard let mountedForge = candidates.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("Contents/MacOS/AnemllForgeMac").path) }) else {
            throw UpdaterError.message("Downloaded DMG does not contain AnemllForgeMac.app.")
        }

        try verifySignedApp(mountedForge, expectedBundleID: "com.anemll.forge")

        let installedVer = VoiceModelPaths.appBundleVersion(at: mountedForge)?.version ?? "0.2.6"

        // Terminate any running AnemllForgeMac helper so replacement is clean.
        _ = runProcess("/usr/bin/pkill", ["-f", "AnemllAgentHost/Helpers/AnemllForgeMac.app"])
        _ = runProcess("/usr/bin/pkill", ["-f", "AnemllAgentHost.app/Contents/Helpers/AnemllForgeMac.app"])
        Thread.sleep(forTimeInterval: 0.3)

        let helpersDir = destAppURL.deletingLastPathComponent()
        try fm.createDirectory(at: helpersDir, withIntermediateDirectories: true)
        let staged = helpersDir.appendingPathComponent(".AnemllForgeMac-staging-\(UUID().uuidString).app", isDirectory: true)
        let backup = helpersDir.appendingPathComponent(".AnemllForgeMac-backup-\(UUID().uuidString).app", isDirectory: true)
        try? fm.removeItem(at: staged)
        let dittoRes = runProcess("/usr/bin/ditto", [mountedForge.path, staged.path])
        guard dittoRes.status == 0 else {
            try? fm.removeItem(at: staged)
            throw UpdaterError.message("Could not copy ANEMLL Forge: \(dittoRes.output)")
        }

        if fm.fileExists(atPath: destAppURL.path) {
            try fm.moveItem(at: destAppURL, to: backup)
        }
        do {
            try fm.moveItem(at: staged, to: destAppURL)
            try? fm.removeItem(at: backup)
        } catch {
            if fm.fileExists(atPath: backup.path) {
                try? fm.moveItem(at: backup, to: destAppURL)
            }
            try? fm.removeItem(at: staged)
            throw error
        }
        _ = runProcess("/usr/bin/xattr", ["-dr", "com.apple.quarantine", destAppURL.path])
        return installedVer
    }

    private nonisolated static func performHostVerificationAndStage(
        release: AppReleaseInfo,
        dmgURL: URL,
        expectedBundleID: String,
        currentAppURL: URL,
        currentPID: pid_t
    ) throws -> StageOutcome {
        let fm = FileManager.default
        try validateDownloadedDMG(dmgURL, expectedSha: release.sha256)

        let mountDir = fm.temporaryDirectory.appendingPathComponent("anemll-update-mnt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
        var attached = false
        defer {
            if attached {
                _ = runProcess("/usr/bin/hdiutil", ["detach", mountDir.path, "-quiet", "-force"])
            }
            try? fm.removeItem(at: mountDir)
        }

        let attachRes = runProcess("/usr/bin/hdiutil", ["attach", dmgURL.path, "-mountpoint", mountDir.path, "-nobrowse", "-readonly", "-quiet"])
        guard attachRes.status == 0 else {
            throw UpdaterError.message("Could not mount downloaded DMG: \(attachRes.output)")
        }
        attached = true

        let mountedApp = mountDir.appendingPathComponent("AnemllAgentHost.app", isDirectory: true)
        guard fm.fileExists(atPath: mountedApp.path) else {
            throw UpdaterError.message("Downloaded DMG does not contain AnemllAgentHost.app.")
        }

        try verifySignedApp(mountedApp, expectedBundleID: expectedBundleID)

        let currentPath = currentAppURL.path
        let targetAppURL: URL
        if currentPath.hasPrefix("/Volumes/") || currentPath.contains("/DerivedData/") || currentPath.contains("/build/") {
            targetAppURL = URL(fileURLWithPath: "/Applications/AnemllAgentHost.app", isDirectory: true)
        } else {
            targetAppURL = currentAppURL
        }
        let targetDir = targetAppURL.deletingLastPathComponent()

        guard fm.isWritableFile(atPath: targetDir.path) else {
            return .manualDMG(
                dmgURL: dmgURL,
                reason: "Verified DMG opened in Finder — drag AnemllAgentHost into Applications to complete the update."
            )
        }

        let stagedAppURL = targetDir.appendingPathComponent(".AnemllAgentHost-update-\(currentPID).app", isDirectory: true)
        try? fm.removeItem(at: stagedAppURL)
        let dittoRes = runProcess("/usr/bin/ditto", [mountedApp.path, stagedAppURL.path])
        guard dittoRes.status == 0 else {
            try? fm.removeItem(at: stagedAppURL)
            throw UpdaterError.message("Could not stage updated app: \(dittoRes.output)")
        }

        return .staged(targetAppURL: targetAppURL, stagedAppURL: stagedAppURL, dmgURL: dmgURL)
    }

    private static func launchSwapHelperAndQuit(
        pid: pid_t,
        targetAppURL: URL,
        stagedAppURL: URL,
        dmgURL: URL
    ) throws {
        let script = """
        PID="$1"
        TARGET="$2"
        STAGED="$3"
        DMG="$4"
        BACKUP="${TARGET}.old.$$"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
            sleep 0.25
            i=$((i + 1))
        done
        # Ensure any bundled Forge helper launched from the old bundle exits before swapping
        pkill -f "${TARGET}/Contents/Helpers/AnemllForgeMac.app" 2>/dev/null || true
        sleep 0.2
        if [ -e "$TARGET" ]; then
            mv "$TARGET" "$BACKUP" || exit 1
        fi
        if mv "$STAGED" "$TARGET"; then
            rm -rf "$BACKUP"
        else
            [ -e "$BACKUP" ] && mv "$BACKUP" "$TARGET"
            exit 1
        fi
        rm -f "$DMG"
        xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
        open "$TARGET"
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "anemll-updater", String(pid), targetAppURL.path, stagedAppURL.path, dmgURL.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.terminate(nil)
        }
    }

    private nonisolated static func sha256File(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func runProcess(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (proc.terminationStatus, out)
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    static func isNewer(remoteVersion: String, remoteBuild: Int, currentVersion: String, currentBuild: Int) -> Bool {
        let rParts = remoteVersion.split(separator: ".").map { Int($0) ?? 0 }
        let cParts = currentVersion.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(rParts.count, cParts.count)
        for i in 0..<count {
            let r = i < rParts.count ? rParts[i] : 0
            let c = i < cParts.count ? cParts[i] : 0
            if r != c { return r > c }
        }
        return remoteBuild > currentBuild
    }

    private enum UpdaterError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let m) = self { return m }
            return nil
        }
    }
}

private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let onFinished: @Sendable (Result<URL, Error>) -> Void
    private var completed = false

    init(
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onFinished: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        self.onProgress = onProgress
        self.onFinished = onFinished
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard !completed else { return }
        completed = true
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            onFinished(.failure(NSError(domain: "AppUpdater", code: http.statusCode,
                                        userInfo: [NSLocalizedDescriptionKey: "Hugging Face returned HTTP \(http.statusCode)."])))
            return
        }
        do {
            let fm = FileManager.default
            let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
                .appendingPathComponent("com.anemll.AnemllAgentHost/updates", isDirectory: true)
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let dest = cacheDir.appendingPathComponent("AnemllAgentHost-update-\(UUID().uuidString).dmg")
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: location, to: dest)
            onFinished(.success(dest))
        } catch {
            onFinished(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !completed else { return }
        if let error {
            completed = true
            onFinished(.failure(error))
        }
    }
}
