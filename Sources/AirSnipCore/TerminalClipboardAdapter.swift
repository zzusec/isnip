import Darwin
import Foundation

public enum ClipboardTargetMode: String, Equatable, Sendable {
    case imageOnly
    case finderFile
    case terminalPath
}

/// Pure classifier mapping a frontmost macOS bundle identifier to the optimal clipboard payload mode.
/// - Standalone terminals receive a clean temporary PNG path alongside PNG image data so terminal AI tools
///   (such as Claude Code / Codex) accept `⌘V` directly without manual saving.
/// - Finder receives a file URL so `⌘V` creates a PNG file directly in the active folder.
/// - Chat, browser, document and other apps receive pure PNG data only, preventing unintended path text pastes.
public enum TerminalClipboardPolicy {
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp-Preview",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
        "com.termius-dmg.mac",
        "com.cmuxterm.app",
        "com.waveterm.app"
    ]

    public static let finderBundleID = "com.apple.finder"

    public static func mode(forBundleIdentifier bundleID: String?) -> ClipboardTargetMode {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .imageOnly
        }
        if raw == finderBundleID {
            return .finderFile
        }
        if terminalBundleIDs.contains(raw) {
            return .terminalPath
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("com.googlecode.iterm2") || lower.hasPrefix("dev.warp.warp") {
            return .terminalPath
        }
        return .imageOnly
    }

    /// Formats a file path cleanly for pasting into POSIX shells or terminal prompts.
    public static func formattedTerminalPath(for url: URL) -> String {
        let path = url.path
        let safeScalars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        if path.unicodeScalars.allSatisfy({ safeScalars.contains($0) }) {
            return path
        }
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}

public enum TerminalClipboardTempStore {
    public static let directoryName = "clip"
    public static let maxRetainedFiles = 16
    public static let maxFileAgeSeconds: TimeInterval = 24 * 60 * 60

    /// User-private cache directory (`~/Library/Caches/io.zzusec.airsnip/clip`, `0700`) so temporary
    /// screenshot PNGs are never exposed in shared `/tmp`.
    public static func defaultDirectoryURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent("io.zzusec.airsnip", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    public static func writeTemporaryPNG(
        _ data: Data,
        toExistingURL existingURL: URL? = nil,
        directory: URL = defaultDirectoryURL(),
        now: Date = Date()
    ) throws -> URL {
        let fm = FileManager.default
        try ensurePrivateDirectory(directory)

        let targetURL: URL
        if let existingURL {
            targetURL = existingURL
        } else {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyyMMdd-HHmmss-SSS"
            let stem = "isnip-\(df.string(from: now))"
            var candidate = directory.appendingPathComponent("\(stem).png")
            var suffix = 2
            while fm.fileExists(atPath: candidate.path) {
                candidate = directory.appendingPathComponent("\(stem)-\(suffix).png")
                suffix += 1
            }
            targetURL = candidate
        }

        try data.write(to: targetURL, options: .atomic)
        _ = chmod(targetURL.path, 0o600)
        pruneOldFiles(in: directory, keeping: targetURL, now: now)
        return targetURL
    }

    private static func ensurePrivateDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) {
            let attrs = try fm.attributesOfItem(atPath: directory.path)
            if (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                throw NSError(domain: "iSnip.Clipboard", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Refusing to write temporary screenshot into a symlinked directory"
                ])
            }
            if let ownerID = attrs[.ownerAccountID] as? NSNumber, ownerID.uint32Value != getuid() {
                throw NSError(domain: "iSnip.Clipboard", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Refusing to write temporary screenshot into a directory owned by another user"
                ])
            }
            _ = chmod(directory.path, 0o700)
        } else {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(directory.path, 0o700)
        }
    }

    public static func pruneOldFiles(
        in directory: URL,
        keeping protectedURL: URL? = nil,
        now: Date = Date(),
        maxRetained: Int = maxRetainedFiles,
        maxAge: TimeInterval = maxFileAgeSeconds
    ) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let pngFiles = urls.filter { $0.pathExtension.lowercased() == "png" }
        let sorted = pngFiles.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        for (index, url) in sorted.enumerated() {
            if let protectedURL, url.standardizedFileURL == protectedURL.standardizedFileURL {
                continue
            }
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let tooOld = now.timeIntervalSince(modDate) > maxAge
            let overQuota = index >= maxRetained
            if tooOld || overQuota {
                try? fm.removeItem(at: url)
            }
        }
    }
}
