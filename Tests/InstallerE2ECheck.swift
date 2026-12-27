// Real local HTTP End-to-End test for ANEMLL ModelManager, streaming SHA-256
// verification, atomic staging install, tampered-file rejection, hot-reload callback,
// Option B ManagedForgeSupervisor (/health lifecycle + clean shutdown), and Option A probe.
//
// Build & run:
//   xcrun swiftc -swift-version 5 -D COMMAND_PANEL_TESTS -module-cache-path build/cc-modules \
//     AnemllAgentHost/Voice*.swift Tests/InstallerE2ECheck.swift -o build/installer-e2e-check && \
//     build/installer-e2e-check
import Foundation

@main @MainActor
struct InstallerE2ECheck {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("anemll-installer-e2e-\(UUID().uuidString)", isDirectory: true)
        let serveDir = root.appendingPathComponent("www", isDirectory: true)
        let installRoot = root.appendingPathComponent("Models", isDirectory: true)
        try fm.createDirectory(at: serveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: installRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let httpPort = 18941
        let forgePort = 18942

        // 1) Create realistic downloadable files on the local HTTP server.
        func writeServed(_ rel: String, data: Data) throws -> ModelFileEntry {
            let url = serveDir.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            let sha = try ModelChecksum.sha256Hex(of: url)
            return ModelFileEntry(
                relativePath: rel,
                url: "http://127.0.0.1:\(httpPort)/\(rel)",
                sha256: sha,
                bytes: Int64(data.count)
            )
        }

        // Core AI Whisper test payload (256 KB to exercise streaming progress)
        let bigBlob = Data(repeating: 0x5A, count: 262_144)
        let whisperFiles = [
            try writeServed("whisper/encode.aimodel/main.mlirb", data: bigBlob),
            try writeServed("whisper/decode.aimodel/main.mlirb", data: bigBlob),
            try writeServed("whisper/mel.bin", data: Data(repeating: 0x11, count: 4096)),
            try writeServed("whisper/vocabulary.json", data: Data("{\"ok\":true}".utf8)),
        ].map {
            ModelFileEntry(
                relativePath: $0.relativePath.replacingOccurrences(of: "whisper/", with: ""),
                url: $0.url,
                sha256: $0.sha256,
                bytes: $0.bytes
            )
        }

        // Real executable mock `anemll-forge` script that serves GET /health -> 200 OK on --port
        let forgeScript = """
        #!/usr/bin/env python3
        import http.server, socketserver, sys
        port = 8081
        for i, a in enumerate(sys.argv):
            if a == "--port" and i + 1 < len(sys.argv):
                port = int(sys.argv[i + 1])
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"status":"ok","model":"qwen-35b-compact"}')
            def log_message(self, *args): pass
        socketserver.TCPServer.allow_reuse_address = True
        with socketserver.TCPServer(("127.0.0.1", port), H) as httpd:
            httpd.serve_forever()
        """
        let forgeBinEntry = try writeServed("forge/anemll-forge", data: Data(forgeScript.utf8))
        let forgeCfgEntry = try writeServed("forge/config.json", data: Data("{\"model_type\":\"qwen3_moe\"}".utf8))
        let forgeFiles = [
            ModelFileEntry(relativePath: "anemll-forge", url: forgeBinEntry.url, sha256: forgeBinEntry.sha256, bytes: forgeBinEntry.bytes),
            ModelFileEntry(relativePath: "config.json", url: forgeCfgEntry.url, sha256: forgeCfgEntry.sha256, bytes: forgeCfgEntry.bytes),
        ]

        // Intentionally tampered SHA-256 package
        let tamperedEntry = try writeServed("tampered/weights.bin", data: Data("corrupted-payload".utf8))
        let badEntry = ModelFileEntry(
            relativePath: "weights.bin",
            url: tamperedEntry.url,
            sha256: String(repeating: "f", count: 64),
            bytes: tamperedEntry.bytes
        )

        let manifest = ModelManifest(
            schemaVersion: 1,
            releaseTag: "0.5.2-e2e",
            forgeDownloadURL: ModelManifest.defaultForgeDownloadURL,
            packages: [
                ModelPackage(
                    id: "whisper-small-en",
                    name: "Whisper Small EN (Core AI)",
                    summary: "E2E test Whisper",
                    kind: .coreAI,
                    required: true,
                    minRAMGB: 16,
                    totalBytes: whisperFiles.reduce(0) { $0 + $1.bytes },
                    installSubpath: "WhisperSmallEN",
                    requiredFiles: ["encode.aimodel/main.mlirb", "decode.aimodel/main.mlirb", "mel.bin", "vocabulary.json"],
                    files: whisperFiles,
                    quantization: "Core AI ANE",
                    estimatedRAMGB: 0.7,
                    supportedChips: ["M1", "M2", "M3", "M4", "M5", "M6"]
                ),
                ModelPackage(
                    id: "qwen-35b-compact",
                    name: "Qwen 35B-A3B Compact · Low-RAM",
                    summary: "E2E test Managed Forge",
                    kind: .forge,
                    required: false,
                    minRAMGB: 24,
                    totalBytes: forgeFiles.reduce(0) { $0 + $1.bytes },
                    installSubpath: "Qwen35BCompact",
                    requiredFiles: ["anemll-forge", "config.json"],
                    files: forgeFiles,
                    quantization: "2.5-bit Bonsai",
                    contextLength: "32K",
                    estimatedRAMGB: 11.5,
                    supportedChips: ["M1", "M2", "M3", "M4", "M5", "M6"]
                ),
                ModelPackage(
                    id: "tampered-test",
                    name: "Tampered Package",
                    summary: "Must be rejected by SHA-256 check",
                    kind: .coreAI,
                    required: false,
                    minRAMGB: 16,
                    totalBytes: badEntry.bytes,
                    installSubpath: "TamperedTest",
                    requiredFiles: ["weights.bin"],
                    files: [badEntry]
                ),
            ]
        )
        let manifestData = try JSONEncoder().encode(manifest)
        try manifestData.write(to: serveDir.appendingPathComponent("models.json"))

        // 2) Launch local HTTP server serving `serveDir` PLUS a `/stalled` route that hangs to verify stall detection!
        let httpServerScript = """
        import http.server, socketserver, sys, time
        port = int(sys.argv[1])
        root = sys.argv[2]
        class H(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *a, **kw):
                super().__init__(*a, directory=root, **kw)
            def do_GET(self):
                if self.path.startswith("/stalled"):
                    self.send_response(200)
                    self.send_header("Content-Length", "1048576")
                    self.end_headers()
                    self.wfile.flush()
                    time.sleep(10)
                    return
                super().do_GET()
            def log_message(self, *args): pass
        class ReusableTCP(socketserver.ThreadingMixIn, socketserver.TCPServer):
            allow_reuse_address = True
            daemon_threads = True
        with ReusableTCP(("127.0.0.1", port), H) as httpd:
            httpd.serve_forever()
        """
        let serverScriptURL = root.appendingPathComponent("serve.py")
        try Data(httpServerScript.utf8).write(to: serverScriptURL)
        let serverProc = Process()
        serverProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        serverProc.arguments = [serverScriptURL.path, String(httpPort), serveDir.path]
        serverProc.standardOutput = FileHandle.nullDevice
        serverProc.standardError = FileHandle.nullDevice
        try serverProc.run()
        defer { if serverProc.isRunning { serverProc.terminate() } }

        // Wait up to 3s for HTTP server to accept connections
        var serverReady = false
        for _ in 0..<30 {
            if let (_, resp) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(httpPort)/models.json")!),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                serverReady = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(serverReady, "Local HTTP manifest server failed to start")

        // 3) Exercise real ModelManager over HTTP into isolated temp Models dir.
        let manager = ModelManager(customModelsRoot: installRoot, forgePort: forgePort, persistDefaults: false)
        defer { manager.shutdown() }
        print("Detected hardware: \(manager.hardware.summaryLine)")
        precondition(manager.hardware.physicalRAMGB >= 8 && manager.hardware.chipFamily != "Unknown",
                     "Expected real Apple Silicon chip detection, got \(manager.hardware)")

        var hotReloadCount = 0
        manager.onModelsUpdated = { hotReloadCount += 1 }

        await manager.loadManifest(from: "http://127.0.0.1:\(httpPort)/models.json")
        precondition(manager.manifest.releaseTag == "0.5.2-e2e" && manager.manifest.packages.count == 3,
                     "Manifest failed to load: \(manager.lastNotice ?? "nil")")
        precondition(!manager.requiredCoreAIReady, "Fresh install root must report required Core AI missing")

        // 4) Download & SHA-256 verify Whisper Core AI package
        let whisperPkg = manager.manifest.packages.first { $0.id == "whisper-small-en" }!
        let whisperStatus = await manager.downloadPackageAndWait(whisperPkg)
        guard case .installed(let wBytes, let wPath) = whisperStatus else {
            preconditionFailure("Whisper download failed: \(whisperStatus)")
        }
        precondition(wBytes > 500_000 && wPath == installRoot.appendingPathComponent("WhisperSmallEN"),
                     "Unexpected Whisper installed bytes/path: \(wBytes) @ \(wPath)")
        precondition(manager.requiredCoreAIReady && hotReloadCount == 1,
                     "Required Core AI must become ready and fire hot-reload callback")

        // 5) Reject tampered SHA-256 download cleanly (zero files written to destination)
        let badPkg = manager.manifest.packages.first { $0.id == "tampered-test" }!
        let badStatus = await manager.downloadPackageAndWait(badPkg)
        guard case .failed(let badMsg) = badStatus, badMsg.contains("SHA-256") else {
            preconditionFailure("Tampered file must fail SHA-256 verification, got: \(badStatus)")
        }
        precondition(!fm.fileExists(atPath: installRoot.appendingPathComponent("TamperedTest").path),
                     "Failed download must not leave partial destination directory")

        // 6) Download Option B Managed Forge package, launch supervisor, verify /health + Option A probe, and cleanly stop!
        let forgePkg = manager.manifest.packages.first { $0.id == "qwen-35b-compact" }!
        let forgeStatus = await manager.downloadPackageAndWait(forgePkg)
        guard case .installed(_, _) = forgeStatus else {
            preconditionFailure("Managed Forge download failed: \(forgeStatus)")
        }
        precondition(hotReloadCount == 2)
        manager.forgeSupervisor.startIfInstalled(preferredSubpath: "Qwen35BCompact")
        for _ in 0..<40 {
            if manager.forgeSupervisor.isRunning { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        precondition(manager.forgeSupervisor.isRunning,
                     "ManagedForgeSupervisor did not reach .running: \(manager.forgeSupervisor.state)")

        // Option A external probe against the live loopback Forge server
        let probe = await manager.testExternalForge(urlString: "http://127.0.0.1:\(forgePort)")
        precondition(probe.ok, "External Forge /health probe failed: \(probe.message)")

        // 7) Verify upfront disk-space alert, time-estimate formatting, AND live stall watchdog!
        let est = ModelManager.estimatedTimeSummary(bytes: 15_970_000_000)
        precondition(est.contains("GB") && est.contains("500 Mbps") && est.contains("100 Mbps"),
                     "Upfront time summary must show GB and speed estimates: \(est)")
        precondition(ModelManager.formatETA(135) == "~2m 15s left")
        let shortfallCheck = ModelManager(customModelsRoot: installRoot, forgePort: forgePort, persistDefaults: false)
        shortfallCheck.plannerMode = .managedForge
        precondition(shortfallCheck.diskSpaceShortfallBytes(freeBytes: 1_000_000_000) > 0,
                     "Must alert user when free disk space is smaller than selected download + 2 GB headroom")

        // Real HTTP stall test (0.6s stall threshold -> flags stall & aborts cleanly within ~1.4s instead of hanging!)
        manager.stallTimeoutSeconds = 0.6
        let stalledPkg = ModelPackage(
            id: "stalled-test",
            name: "Stalled Test",
            summary: "Verifies stall watchdog",
            kind: .coreAI,
            required: false,
            minRAMGB: 16,
            totalBytes: 1_048_576,
            installSubpath: "StalledTest",
            requiredFiles: ["weights.bin"],
            files: [ModelFileEntry(relativePath: "weights.bin", url: "http://127.0.0.1:\(httpPort)/stalled/weights.bin", sha256: "", bytes: 1_048_576)]
        )
        let stalledStatus = await manager.downloadPackageAndWait(stalledPkg)
        guard case .failed(let stallMsg) = stalledStatus, stallMsg.lowercased().contains("stalled") else {
            preconditionFailure("Stalled download must trigger stall watchdog + Retry error, got: \(stalledStatus)")
        }

        // Clean shutdown
        manager.shutdown()
        precondition(!manager.forgeSupervisor.isRunning && manager.forgeSupervisor.state == .stopped,
                     "ManagedForgeSupervisor must stop cleanly on shutdown")

        print("InstallerE2ECheck PASSED: real HTTP manifest load -> streaming download -> SHA-256 verify -> atomic install -> hot-reload -> tampered rejection -> upfront disk/ETA alerts -> stall watchdog -> Option B ManagedForge start/health/stop -> Option A probe all verified!")
    }
}
