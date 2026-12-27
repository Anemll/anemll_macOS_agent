import CoreGraphics
import Foundation

/// Local on-device redaction for passwords, API keys, JWTs, credit cards, and SSNs
/// before any screenshot crop is JPEG-encoded or passed to Vision models.
enum SecretRedactor {
    /// Deterministic privacy registry of 30+ common macOS password managers, vaults, and
    /// 2FA authenticators (matched by bundle ID prefix or normalized app name).
    private static let passwordManagerBundlePrefixes: [String] = [
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "com.apple.securityagent",
        "com.1password.",
        "com.agilebits.",
        "com.bitwarden.",
        "me.proton.pass",
        "ch.protonmail.pass",
        "org.keepassxc.",
        "com.strongboxsafe.",
        "com.mstarke.macpass",
        "com.hicknhacksoftware.macpass",
        "com.keepassium.",
        "net.antelle.keeweb",
        "com.dashlane.",
        "com.lastpass.",
        "com.nordpass.",
        "com.callpod.keeper",
        "com.keepersecurity.",
        "in.sinew.enpass",
        "com.siber.roboform",
        "com.outercorner.secrets",
        "com.msevensoftware.msecure",
        "com.splashdata.splashid",
        "com.minimalistpassword.",
        "app.padloc.",
        "com.zoho.vault",
        "com.safeincloud.",
        "net.zetetic.strip",
        "net.zetetic.codebook",
        "com.kaspersky.kpm",
        "com.stickypassword.",
        "com.acebit.passworddepot",
        "com.expressvpn.expresskeys",
        "com.norton.passwordmanager",
        "com.yubico.yubioath",
        "com.yubico.authenticator",
        "com.authy.",
        "org.2fas.",
        "com.ente.auth",
        "io.ente.auth",
        "com.pcloud.pass",
        "org.gpgtools.gpgkeychain",
        "com.step-two.",
        "com.otpauth.",
        "com.raivo-otp.",
        "com.buttercup.",
        "com.elpass.",
        "com.heylogin."
    ]

    private static let passwordManagerNames: Set<String> = [
        "passwords", "keychain access", "securityagent", "1password", "1password 7", "1password 8",
        "bitwarden", "proton pass", "keepassxc", "keepass", "keepassium", "keeweb",
        "strongbox", "macpass", "dashlane", "lastpass", "nordpass", "keeper",
        "keeper password manager", "enpass", "roboform", "secrets", "secrets 4",
        "msecure", "splashid", "minimalist", "padloc", "zoho vault", "safeincloud",
        "codebook", "kaspersky password manager", "sticky password", "password depot",
        "expressvpn keys", "norton password manager", "yubico authenticator",
        "authy", "authy desktop", "2fas", "ente auth", "pcloud pass", "passbolt",
        "vaultwarden", "buttercup", "elpass", "passky", "heylogin",
        "gpg keychain", "step two", "otp auth", "raivo otp"
    ]

    private static let webVaultTitleMarkers: [String] = [
        "bitwarden web vault", "vault.bitwarden", "1password.com", "proton pass",
        "dashlane web", "lastpass vault", "keeper web vault", "nordpass web vault",
        "zoho vault", "passbolt", "password manager", "saved passwords", "passwords and autofill"
    ]

    /// True when the given app or browser window is a known password manager, vault, or 2FA authenticator.
    static func isPasswordManager(bundleID: String? = nil, appName: String? = nil, windowTitle: String? = nil) -> Bool {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if passwordManagerBundlePrefixes.contains(where: { bid == $0 || bid.hasPrefix($0) }) {
                return true
            }
        }
        if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
            if passwordManagerNames.contains(name) { return true }
            if name.hasPrefix("1password") || name.hasPrefix("bitwarden") || name.hasPrefix("keepass") {
                return true
            }
        }
        if let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !title.isEmpty {
            if webVaultTitleMarkers.contains(where: { title.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static let keyPrefixes = [
        "sk-", "sk_live_", "sk_test_", "pk_live_", "pk_test_", "rk_live_",
        "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
        "aiza", "xoxb-", "xoxp-", "xoxa-", "xoxr-", "akia", "asia",
        "eyj", "hf_", "gsk_", "glpat-", "npm_", "pypi-"
    ]

    /// Pure-Swift detector for visible secret patterns (API tokens, JWTs, Luhn-valid
    /// payment card numbers, SSNs, or password bullet masks). Never logs the input.
    static func containsSensitiveSecret(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return false }

        // 1. Password bullet/asterisk runs (6+ consecutive mask characters).
        var maskRun = 0
        for ch in trimmed {
            if ch == "•" || ch == "●" || ch == "∗" || ch == "*" {
                maskRun += 1
                if maskRun >= 6 { return true }
            } else {
                maskRun = 0
            }
        }

        // 2. Bearer / token / known API key prefixes.
        let lower = trimmed.lowercased()
        if lower.contains("bearer ") && trimmed.count >= 16 { return true }
        let tokens = trimmed.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\"'`,;()[]{}=")))
        for tok in tokens where tok.count >= 16 {
            let ltok = tok.lowercased()
            if keyPrefixes.contains(where: { ltok.hasPrefix($0) }) {
                return true
            }
            // JWT (three dot-separated base64url segments starting with eyJ).
            if ltok.hasPrefix("eyj") && tok.split(separator: ".").count >= 2 && tok.count >= 24 {
                return true
            }
        }

        // 3. SSN pattern (###-##-####) bounded by non-digits.
        if trimmed.range(of: #"(?<![0-9])[0-9]{3}-[0-9]{2}-[0-9]{4}(?![0-9])"#, options: .regularExpression) != nil {
            return true
        }

        // 4. Luhn-valid 13–19 digit payment card sequences (allowing spaces or hyphens).
        if let regex = try? NSRegularExpression(pattern: #"(?<![0-9])(?:[0-9][ -]?){13,19}(?![0-9])"#) {
            let ns = trimmed as NSString
            let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let digits = ns.substring(with: m.range).compactMap { $0.wholeNumberValue }
                if (13...19).contains(digits.count), passesLuhn(digits) {
                    return true
                }
            }
        }
        return false
    }

    private static func passesLuhn(_ digits: [Int]) -> Bool {
        guard digits.count >= 13 else { return false }
        var sum = 0
        let parity = digits.count % 2
        for (i, d) in digits.enumerated() {
            var v = d
            if i % 2 == parity {
                v *= 2
                if v > 9 { v -= 9 }
            }
            sum += v
        }
        return sum % 10 == 0
    }

    /// Draws opaque dark redaction boxes (with slight safety padding) over all
    /// `sensitiveScreenRects` (in top-left Quartz screen points) inside `image`.
    /// Fails closed: returns `nil` if sensitive rects exist and masking cannot be created.
    static func maskSensitiveRects(
        in image: CGImage,
        imageBounds: CGRect,
        sensitiveScreenRects: [CGRect],
        padding: CGFloat = 4
    ) -> CGImage? {
        let intersecting = sensitiveScreenRects.compactMap { rect -> CGRect? in
            let padded = rect.insetBy(dx: -padding, dy: -padding)
            let clipped = padded.intersection(imageBounds)
            return clipped.isEmpty ? nil : clipped
        }
        guard !intersecting.isEmpty else { return image }
        guard imageBounds.width > 1, imageBounds.height > 1 else { return nil }
        let w = image.width, h = image.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
        let sx = CGFloat(w) / imageBounds.width
        let sy = CGFloat(h) / imageBounds.height
        for r in intersecting {
            let px = (r.minX - imageBounds.minX) * sx
            let pyTop = (r.minY - imageBounds.minY) * sy
            let pw = r.width * sx
            let ph = r.height * sy
            // CGContext origin is bottom-left; Quartz screen origin is top-left.
            let pyBottom = CGFloat(h) - (pyTop + ph)
            ctx.fill(CGRect(x: px, y: pyBottom, width: pw, height: ph).integral)
        }
        return ctx.makeImage()
    }
}

/// Quartz screen points. Each rectangle is an exposed fragment, so two
/// covering windows can jointly hide a control even when neither contains it.
struct DesktopExposure: Equatable, Sendable {
    enum State: String, Sendable { case visible, partial, covered, outside, unknown }
    let bounds: CGRect
    let regions: [CGRect]
    let state: State

    init(bounds: CGRect, displays: [CGRect], above: [CGRect]) {
        self.bounds = bounds
        guard !bounds.isEmpty, !bounds.isInfinite, !displays.isEmpty else {
            regions = []; state = .unknown; return
        }
        var pieces = displays.map { bounds.intersection($0) }.filter { !$0.isEmpty }
        guard !pieces.isEmpty else { regions = []; state = .outside; return }
        for cover in above where !pieces.isEmpty && cover.intersects(bounds) {
            pieces = pieces.flatMap { Self.subtract(cover, from: $0) }
            // Fail closed on pathological stacks, never approximate with a
            // bounding rectangle that might include a covered control.
            if pieces.count > 256 { regions = []; state = .unknown; return }
        }
        regions = pieces
        state = pieces.isEmpty ? .covered : (Self.includes(bounds, in: pieces) ? .visible : .partial)
    }

    func contains(_ rect: CGRect) -> Bool {
        !rect.isEmpty && bounds.contains(rect) && Self.includes(rect, in: regions)
    }

    private static func includes(_ rect: CGRect, in pieces: [CGRect]) -> Bool {
        if pieces.contains(where: { $0.contains(rect) }) { return true }
        var left = [rect]
        for piece in pieces where piece.intersects(rect) {
            left = left.flatMap { subtract(piece, from: $0) }
            if left.isEmpty { return true }
            if left.count > 256 { return false }
        }
        return false
    }

    private static func subtract(_ mask: CGRect, from r: CGRect) -> [CGRect] {
        let overlap = mask.intersection(r)
        guard !overlap.isEmpty else { return [r] }
        return [
            CGRect(x:r.minX,y:r.minY,width:r.width,height:overlap.minY-r.minY),
            CGRect(x:r.minX,y:overlap.maxY,width:r.width,height:r.maxY-overlap.maxY),
            CGRect(x:r.minX,y:overlap.minY,width:overlap.minX-r.minX,height:overlap.height),
            CGRect(x:overlap.maxX,y:overlap.minY,width:r.maxX-overlap.maxX,height:overlap.height)
        ].filter { !$0.isEmpty }
    }
}
