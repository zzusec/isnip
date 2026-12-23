import CryptoKit
import Foundation

public struct OTAUpdateAssetBundle: Equatable, Sendable {
    public let zipURL: URL?
    public let zipSHA256URL: URL?
    public let dmgURL: URL?

    public init(zipURL: URL?, zipSHA256URL: URL?, dmgURL: URL?) {
        self.zipURL = zipURL
        self.zipSHA256URL = zipSHA256URL
        self.dmgURL = dmgURL
    }

    public var supportsInAppOTA: Bool {
        zipURL != nil && zipSHA256URL != nil
    }
}

public extension ReleaseAssetSelector {
    static let trustedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com"
    ]

    static func isTrustedHTTPSDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return trustedDownloadHosts.contains(host)
    }

    static func selectOTAAssets(
        assets: [(name: String, url: String)],
        arch: String = currentArchTag
    ) -> OTAUpdateAssetBundle {
        let dmgURL = selectDownloadURL(assets: assets, arch: arch)
            .flatMap { isTrustedHTTPSDownloadURL($0) ? $0 : nil }
        let normalized = arch.lowercased()
        let zipAssets = assets.filter { $0.name.lowercased().hasSuffix(".zip") }

        let isAmd64Name: (String) -> Bool = { n in
            n.contains("amd64") || n.contains("x86_64") || n.contains("x64") || n.contains("intel")
        }
        let isArm64Name: (String) -> Bool = { n in
            n.contains("arm64") || n.contains("aarch64")
        }

        let matchedZip: (name: String, url: String)?
        if normalized == "amd64" || normalized == "x86_64" {
            matchedZip = zipAssets.first(where: { isAmd64Name($0.name.lowercased()) })
                ?? zipAssets.first(where: { $0.name.lowercased().contains("universal") })
        } else {
            matchedZip = zipAssets.first(where: { isArm64Name($0.name.lowercased()) })
                ?? zipAssets.first(where: { $0.name.lowercased().contains("universal") })
                ?? zipAssets.first(where: { !isAmd64Name($0.name.lowercased()) })
        }

        guard let zipAsset = matchedZip,
              let zipURL = URL(string: zipAsset.url),
              isTrustedHTTPSDownloadURL(zipURL) else {
            return OTAUpdateAssetBundle(zipURL: nil, zipSHA256URL: nil, dmgURL: dmgURL)
        }

        let expectedShaName = "\(zipAsset.name).sha256".lowercased()
        let shaURL: URL? = assets.first(where: { $0.name.lowercased() == expectedShaName })
            .flatMap { URL(string: $0.url) }
            .flatMap { isTrustedHTTPSDownloadURL($0) ? $0 : nil }

        return OTAUpdateAssetBundle(zipURL: zipURL, zipSHA256URL: shaURL, dmgURL: dmgURL)
    }
}

public enum OTAChecksumParser {
    /// Parses a standard `shasum -a 256` text file (e.g. `<64-hex>  filename.zip`) or bare 64-char hex digest.
    public static func parseSHA256Hex(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        guard firstToken.count == 64 else { return nil }
        let lower = firstToken.lowercased()
        guard lower.unicodeScalars.allSatisfy({
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }) else {
            return nil
        }
        return lower
    }

    public static func computeFileSHA256Hex(at fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try autoreleasepool { () -> Data? in
                try handle.read(upToCount: 64 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func verifyFileSHA256(at fileURL: URL, expectedHex: String) throws -> Bool {
        guard let normalizedExpected = parseSHA256Hex(from: expectedHex) else {
            return false
        }
        let actual = try computeFileSHA256Hex(at: fileURL)
        return actual == normalizedExpected
    }
}

public enum OTATeamIdentifierStatus: Equatable, Sendable {
    case team(String)
    case explicitAdHoc
    case readFailed
}

public enum OTABundleInspectionError: Error, LocalizedError, Equatable, Sendable {
    case missingInfoPlist
    case bundleIdentifierMismatch(expected: String, actual: String)
    case versionMismatch(expected: String, actual: String)
    case invalidExecutableName(String)
    case missingExecutable(String)
    case unsafeSymlinkEscape(String)
    case teamInspectionFailed
    case teamIdentifierMismatch(current: String, candidate: String)

    public var errorDescription: String? {
        switch self {
        case .missingInfoPlist:
            return L10n.tr("更新包缺少 Info.plist，已中止安装。", "Update bundle is missing Info.plist.")
        case .bundleIdentifierMismatch(let expected, let actual):
            return L10n.tr("更新包应用标识不匹配（期望 \(expected)，实际 \(actual)）。", "Bundle identifier mismatch (expected \(expected), got \(actual)).")
        case .versionMismatch(let expected, let actual):
            return L10n.tr("更新包版本号不匹配（期望 \(expected)，实际 \(actual)）。", "Bundle version mismatch (expected \(expected), got \(actual)).")
        case .invalidExecutableName(let name):
            return L10n.tr("更新包主程序名称非法（\(name)），已中止安装。", "Invalid executable name (\(name)) in update bundle.")
        case .missingExecutable(let name):
            return L10n.tr("更新包缺少主程序 \(name)。", "Update bundle is missing executable \(name).")
        case .unsafeSymlinkEscape(let path):
            return L10n.tr("更新包包含越界符号链接（\(path)），已中止安装。", "Update bundle contains an unsafe symlink (\(path)).")
        case .teamInspectionFailed:
            return L10n.tr("无法验证当前应用签名团队信息，为保证安全已中止更新。", "Unable to verify current app code signing team; update aborted for safety.")
        case .teamIdentifierMismatch(let current, let candidate):
            return L10n.tr("更新包签名团队不匹配（当前 \(current)，新版 \(candidate)），为保护权限与安全已中止更新。", "Code signing team mismatch (current \(current), new \(candidate)). Update aborted for safety.")
        }
    }
}

public enum OTABundleValidator {
    public static func normalizeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
    }

    public static func canInstallInPlace(bundleURL: URL) -> Bool {
        let path = bundleURL.standardizedFileURL.path
        guard path.hasSuffix(".app") else { return false }
        if path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") {
            return false
        }
        let parent = bundleURL.deletingLastPathComponent()
        return FileManager.default.isWritableFile(atPath: parent.path)
    }

    /// Rejects symlinked bundle roots and any symlink inside the extracted bundle pointing outside it.
    public static func validateExtractedBundleTree(appURL: URL) throws {
        let fm = FileManager.default
        let rootAttrs = try fm.attributesOfItem(atPath: appURL.path)
        if (rootAttrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw OTABundleInspectionError.unsafeSymlinkEscape(appURL.lastPathComponent)
        }
        let canonicalRoot = appURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        guard let enumerator = fm.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return
        }
        for case let itemURL as URL in enumerator {
            let values = try? itemURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values?.isSymbolicLink == true else { continue }
            let resolved = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
            if resolved != canonicalRoot && !resolved.hasPrefix(rootPrefix) {
                throw OTABundleInspectionError.unsafeSymlinkEscape(itemURL.lastPathComponent)
            }
        }
    }

    /// Validates that a newly extracted `.app` bundle has matching bundle ID, version, safe executable name, and executable file.
    public static func validateBundleMetadata(
        appURL: URL,
        expectedBundleID: String = "io.zzusec.airsnip",
        expectedVersion: String? = nil
    ) throws {
        try validateExtractedBundleTree(appURL: appURL)

        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw OTABundleInspectionError.missingInfoPlist
        }
        let actualID = (dict["CFBundleIdentifier"] as? String) ?? ""
        guard actualID == expectedBundleID else {
            throw OTABundleInspectionError.bundleIdentifierMismatch(expected: expectedBundleID, actual: actualID)
        }
        if let expectedVersion {
            let want = normalizeVersion(expectedVersion)
            let got = normalizeVersion((dict["CFBundleShortVersionString"] as? String) ?? "")
            guard !want.isEmpty, got == want else {
                throw OTABundleInspectionError.versionMismatch(expected: want, actual: got)
            }
        }
        let execName = (dict["CFBundleExecutable"] as? String) ?? "iSnip"
        guard !execName.isEmpty,
              !execName.contains("/"),
              !execName.contains("\\"),
              execName != ".",
              execName != "..",
              !execName.contains("..") else {
            throw OTABundleInspectionError.invalidExecutableName(execName)
        }
        let execURL = appURL.appendingPathComponent("Contents/MacOS/\(execName)")
        guard FileManager.default.isExecutableFile(atPath: execURL.path) else {
            throw OTABundleInspectionError.missingExecutable(execName)
        }
    }

    /// Fail-closed TeamIdentifier verification:
    /// - If inspecting the running bundle failed, abort rather than silently allowing arbitrary signatures.
    /// - If the running bundle has a TeamIdentifier, the candidate must carry the exact same TeamIdentifier.
    /// - Only an explicitly verified ad-hoc running bundle (`TeamIdentifier=not set`) may accept another valid signature.
    public static func validateTeamCompatibility(
        current: OTATeamIdentifierStatus,
        candidate: OTATeamIdentifierStatus
    ) throws {
        switch current {
        case .readFailed:
            throw OTABundleInspectionError.teamInspectionFailed
        case .explicitAdHoc:
            switch candidate {
            case .readFailed:
                throw OTABundleInspectionError.teamInspectionFailed
            case .explicitAdHoc, .team:
                return
            }
        case .team(let currentTeam):
            switch candidate {
            case .team(let candidateTeam) where candidateTeam == currentTeam:
                return
            case .team(let candidateTeam):
                throw OTABundleInspectionError.teamIdentifierMismatch(current: currentTeam, candidate: candidateTeam)
            case .explicitAdHoc:
                throw OTABundleInspectionError.teamIdentifierMismatch(current: currentTeam, candidate: "not set")
            case .readFailed:
                throw OTABundleInspectionError.teamInspectionFailed
            }
        }
    }

    public static func parseCodesignTeamOutput(_ stderrText: String, exitStatus: Int32) -> OTATeamIdentifierStatus {
        guard exitStatus == 0 else { return .readFailed }
        for line in stderrText.split(separator: "\n") {
            guard line.hasPrefix("TeamIdentifier=") else { continue }
            let val = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if val.isEmpty || val.lowercased() == "not set" {
                return .explicitAdHoc
            }
            return .team(val)
        }
        return .readFailed
    }
}

public enum OTAInstallScriptBuilder {
    /// Pure positional-argument POSIX `/bin/sh` swap script:
    ///   $1 = old PID (0 to skip waiting, useful for self-tests)
    ///   $2 = target .app path (e.g. /Applications/iSnip.app)
    ///   $3 = staged new .app path
    ///   $4 = staging root directory to clean up
    ///   $5 = "1" to relaunch via `open`, "0" to skip relaunch (self-test mode)
    public static let atomicSwapScript: String = #"""
set -eu
old_pid="$1"
target_app="$2"
staged_app="$3"
stage_root="$4"
should_relaunch="$5"

cleanup() {
  rm -rf "$stage_root" 2>/dev/null || true
}

if [ ! -d "$staged_app" ] || [ -L "$staged_app" ]; then
  cleanup
  exit 2
fi

if [ "$old_pid" -gt 0 ] 2>/dev/null; then
  trap 'cleanup; exit 130' INT TERM HUP
  i=0
  while kill -0 "$old_pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 150 ]; then
      cleanup
      exit 3
    fi
    sleep 0.1
  done
  trap - INT TERM HUP
fi

parent_dir=$(dirname "$target_app")
base_name=$(basename "$target_app")
backup_app="${parent_dir}/.${base_name}.ota-backup.$$"

if [ -e "$target_app" ]; then
  mv "$target_app" "$backup_app"
fi

if mv "$staged_app" "$target_app"; then
  xattr -dr com.apple.quarantine "$target_app" 2>/dev/null || true
  if [ -e "$backup_app" ]; then
    rm -rf "$backup_app" 2>/dev/null || true
  fi
  cleanup
  if [ "$should_relaunch" = "1" ]; then
    open "$target_app"
  fi
  exit 0
else
  if [ -e "$backup_app" ] && [ ! -e "$target_app" ]; then
    mv "$backup_app" "$target_app" 2>/dev/null || true
  fi
  cleanup
  exit 1
fi
"""#
}
