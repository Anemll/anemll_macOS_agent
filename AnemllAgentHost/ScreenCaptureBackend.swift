import AppKit
import CoreGraphics
import ScreenCaptureKit

enum ScreenCaptureBackend {
    enum Target {
        case display(CGDirectDisplayID)
        case window(ScreenAndInput.WindowStamp)

        var onScreenOnly: Bool {
            switch self {
            case .display: return true
            case .window(let stamp): return stamp.onScreen
            }
        }
    }

    @available(macOS 14.0, *)
    private actor Discovery {
        static let shared = Discovery()
        private var snapshots: [Bool: (content: SCShareableContent, time: ContinuousClock.Instant)] = [:]
        private var requests: [Bool: Task<SCShareableContent, Error>] = [:]
        private var prewarmed = false

        func claimPrewarm() -> Bool {
            guard !prewarmed else { return false }
            prewarmed = true
            return true
        }

        func content(onScreenOnly: Bool, refresh: Bool = false) async throws -> (SCShareableContent, reused: Bool) {
            if !refresh, let snapshot = snapshots[onScreenOnly],
               snapshot.time.duration(to: .now) < .seconds(1) {
                return (snapshot.content, true)
            }
            if let request = requests[onScreenOnly] { return (try await request.value, false) }
            let request = Task {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: onScreenOnly)
            }
            requests[onScreenOnly] = request
            defer { requests[onScreenOnly] = nil }
            let content = try await request.value
            snapshots[onScreenOnly] = (content, .now)
            return (content, false)
        }
    }

    /// Triggers macOS 15+ ScreenCaptureKit direct-capture consent once at
    /// startup (when Screen Recording is already granted) via a discarded
    /// 16x16 frame so the OS prompt never interrupts a voice turn later.
    /// If consent is already cached for this build, completes silently.
    static func prewarmPermission() {
        guard #available(macOS 15.0, *), CGPreflightScreenCaptureAccess() else { return }
        Task.detached(priority: .utility) {
            guard await Discovery.shared.claimPrewarm() else { return }
            guard let (content, _) = try? await Discovery.shared.content(onScreenOnly: true),
                  let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first
            else { return }
            let excluded = excludedApplications(in: content)
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.width = 16
            config.height = 16
            config.showsCursor = false
            _ = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
    }

    /// Resolves the target once, so a burst can capture successive frames from the same filter.
    static func frameSource(for target: Target) async throws -> () async throws -> CGImage {
        let capture = try await screenCaptureKitSource(for: target)
        return {
            try Task.checkCancellation()
            let image = try await capture()
            try Task.checkCancellation()
            // A filter or window number can persist across a resize, app exit
            // or tab change. Validate this frame before publishing any feedback.
            if case .window(let stamp) = target { try stamp.validate() }
            return image
        }
    }

    @available(macOS 14.0, *)
    private static func screenCaptureKitSource(for target: Target) async throws -> () async throws -> CGImage {
        let filter = try await currentFilter(for: target)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = max(1, Int((filter.contentRect.width * scale).rounded()))
        configuration.height = max(1, Int((filter.contentRect.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.scalesToFit = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true
        configuration.colorSpaceName = CGColorSpace.sRGB
        return {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
    }

    @available(macOS 14.0, *)
    private static func excludedApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        let selfPID = getpid()
        return content.applications.filter { app in
            app.processID == selfPID || SecretRedactor.isPasswordManager(
                bundleID: app.bundleIdentifier,
                appName: app.applicationName
            )
        }
    }

    /// Cheap (~0.1 ms) check whether a password manager / authenticator launched after
    /// the cached `SCShareableContent` snapshot was taken.
    @available(macOS 14.0, *)
    private static func hasUncachedSensitiveApp(in content: SCShareableContent) -> Bool {
        let cachedPIDs = Set(content.applications.map(\.processID))
        for app in NSWorkspace.shared.runningApplications {
            if !cachedPIDs.contains(app.processIdentifier),
               SecretRedactor.isPasswordManager(bundleID: app.bundleIdentifier, appName: app.localizedName) {
                return true
            }
        }
        return false
    }

    @available(macOS 14.0, *)
    private static func currentFilter(for target: Target) async throws -> SCContentFilter {
        let (content, reused) = try await Discovery.shared.content(onScreenOnly: target.onScreenOnly)
        let staleForPrivacy = reused && hasUncachedSensitiveApp(in: content)
        if !staleForPrivacy, let filter = filter(for: target, in: content, checkGeometry: reused) { return filter }
        if reused {
            let (fresh, _) = try await Discovery.shared.content(onScreenOnly: target.onScreenOnly, refresh: true)
            if let filter = filter(for: target, in: fresh, checkGeometry: false) { return filter }
        }
        if case .window(let stamp) = target {
            // Distinguish a changed binding from a stable but unshareable window.
            try stamp.validate()
            if target.onScreenOnly {
                let (all, _) = try await Discovery.shared.content(onScreenOnly: false, refresh: true)
                if let filter = filter(for: target, in: all, checkGeometry: false) { return filter }
            }
            throw ScreenAndInput.Err.windowNotFound
        }
        throw ScreenAndInput.Err.displayNotFound
    }

    @available(macOS 14.0, *)
    private static func filter(for target: Target, in content: SCShareableContent, checkGeometry: Bool) -> SCContentFilter? {
        switch target {
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }),
                  !checkGeometry || display.frame == CGDisplayBounds(id)
            else { return nil }
            // Exclude the host and all password managers / authenticators at the OS compositor
            // level across display captures (Vision, whole-screen OCR, and local HTTP/MCP API).
            let excluded = excludedApplications(in: content)
            return SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        case .window(let stamp):
            guard let window = content.windows.first(where: {
                $0.windowID == stamp.id && $0.owningApplication?.processID == stamp.pid
            }), window.frame.size == stamp.bounds.size
            else { return nil }
            if let owner = window.owningApplication,
               SecretRedactor.isPasswordManager(
                   bundleID: owner.bundleIdentifier,
                   appName: owner.applicationName,
                   windowTitle: window.title
               ) {
                return nil
            }
            return SCContentFilter(desktopIndependentWindow: window)
        }
    }

    @available(macOS, obsoleted: 15.0)
    private static func legacyImage(for target: Target) throws -> CGImage {
        let image: CGImage?
        switch target {
        case .display(let id):
            image = CGWindowListCreateImage(CGDisplayBounds(id), .optionOnScreenOnly, kCGNullWindowID, .bestResolution)
        case .window(let stamp):
            // Legacy Quartz accepts only an ID. Recheck ownership immediately
            // before each frame as well as after capture.
            try stamp.validate()
            image = CGWindowListCreateImage(.null, .optionIncludingWindow, stamp.id, [.bestResolution, .boundsIgnoreFraming])
        }
        guard let image else { throw ScreenAndInput.Err.captureFailed }
        return image
    }
}
