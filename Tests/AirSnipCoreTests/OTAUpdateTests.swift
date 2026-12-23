import CryptoKit
import Foundation
import XCTest
@testable import AirSnipCore

final class OTAUpdateTests: XCTestCase {

    func testSelectOTAAssetsMatchesArchitectureAndStrictTrustedHosts() {
        let assets: [(name: String, url: String)] = [
            ("isnip-macos-arm64-v0.3.20.dmg", "https://github.com/zzusec/isnip/releases/download/v0.3.20/isnip-macos-arm64-v0.3.20.dmg"),
            ("isnip-macos-arm64-v0.3.20.zip", "https://github.com/zzusec/isnip/releases/download/v0.3.20/isnip-macos-arm64-v0.3.20.zip"),
            ("isnip-macos-arm64-v0.3.20.zip.sha256", "https://github.com/zzusec/isnip/releases/download/v0.3.20/isnip-macos-arm64-v0.3.20.zip.sha256"),
            ("isnip-macos-amd64-v0.3.20.dmg", "https://github.com/zzusec/isnip/releases/download/v0.3.20/isnip-macos-amd64-v0.3.20.dmg"),
            ("isnip-macos-amd64-v0.3.20.zip", "https://github.com/zzusec/isnip/releases/download/v0.3.20/isnip-macos-amd64-v0.3.20.zip"),
            ("isnip-macos-amd64-v0.3.20.zip.sha256", "https://github.com/zzusec/isnip/releases/download/v0.3.20/isnip-macos-amd64-v0.3.20.zip.sha256")
        ]

        let arm = ReleaseAssetSelector.selectOTAAssets(assets: assets, arch: "arm64")
        XCTAssertTrue(arm.supportsInAppOTA)
        XCTAssertEqual(arm.zipURL?.lastPathComponent, "isnip-macos-arm64-v0.3.20.zip")
        XCTAssertEqual(arm.zipSHA256URL?.lastPathComponent, "isnip-macos-arm64-v0.3.20.zip.sha256")
        XCTAssertEqual(arm.dmgURL?.lastPathComponent, "isnip-macos-arm64-v0.3.20.dmg")

        let amd = ReleaseAssetSelector.selectOTAAssets(assets: assets, arch: "amd64")
        XCTAssertTrue(amd.supportsInAppOTA)
        XCTAssertEqual(amd.zipURL?.lastPathComponent, "isnip-macos-amd64-v0.3.20.zip")
        XCTAssertEqual(amd.zipSHA256URL?.lastPathComponent, "isnip-macos-amd64-v0.3.20.zip.sha256")

        // Untrusted HTTP, arbitrary hosts, and user-controlled raw.githubusercontent.com must be rejected.
        XCTAssertFalse(ReleaseAssetSelector.isTrustedHTTPSDownloadURL(URL(string: "https://raw.githubusercontent.com/attacker/repo/main/a.zip")!))
        XCTAssertFalse(ReleaseAssetSelector.isTrustedHTTPSDownloadURL(URL(string: "http://github.com/zzusec/isnip/a.zip")!))
        XCTAssertTrue(ReleaseAssetSelector.isTrustedHTTPSDownloadURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/123")!))

        let untrusted = ReleaseAssetSelector.selectOTAAssets(assets: [
            ("isnip-macos-arm64-v0.3.20.zip", "http://evil.example.com/isnip-macos-arm64-v0.3.20.zip"),
            ("isnip-macos-arm64-v0.3.20.zip.sha256", "https://evil.example.com/isnip-macos-arm64-v0.3.20.zip.sha256"),
            ("isnip-macos-arm64-v0.3.20.dmg", "file:///etc/passwd")
        ], arch: "arm64")
        XCTAssertFalse(untrusted.supportsInAppOTA)
        XCTAssertNil(untrusted.zipURL)
        XCTAssertNil(untrusted.dmgURL)
    }

    func testOTAChecksumParserAndStreamingSHA256Verification() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-ota-sha-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("payload.bin")
        let payload = Data((0..<150_000).map { UInt8($0 & 0xFF) })
        try payload.write(to: fileURL)

        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let sidecarText = "\(expected.uppercased())  isnip-macos-arm64-v0.3.20.zip\n"

        XCTAssertEqual(OTAChecksumParser.parseSHA256Hex(from: sidecarText), expected)
        XCTAssertNil(OTAChecksumParser.parseSHA256Hex(from: "not-a-hash"))
        XCTAssertNil(OTAChecksumParser.parseSHA256Hex(from: String(repeating: "g", count: 64)))

        XCTAssertTrue(try OTAChecksumParser.verifyFileSHA256(at: fileURL, expectedHex: sidecarText))
        XCTAssertFalse(try OTAChecksumParser.verifyFileSHA256(at: fileURL, expectedHex: String(repeating: "0", count: 64)))
    }

    func testOTABundleValidatorMetadataSymlinkEscapeAndFailClosedTeam() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-ota-bundle-\(UUID().uuidString)", isDirectory: true)
        let appURL = dir.appendingPathComponent("iSnip.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Missing Info.plist
        XCTAssertThrowsError(try OTABundleValidator.validateBundleMetadata(appURL: appURL, expectedVersion: "0.3.20"))

        let plist: [String: Any] = [
            "CFBundleIdentifier": "io.zzusec.airsnip",
            "CFBundleShortVersionString": "0.3.20",
            "CFBundleExecutable": "iSnip"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        // Missing executable
        XCTAssertThrowsError(try OTABundleValidator.validateBundleMetadata(appURL: appURL, expectedVersion: "0.3.20"))

        let execURL = macOSDir.appendingPathComponent("iSnip")
        try Data("#!/bin/sh\n".utf8).write(to: execURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        // Valid bundle passes
        XCTAssertNoThrow(try OTABundleValidator.validateBundleMetadata(appURL: appURL, expectedVersion: "v0.3.20"))

        // Traversal executable name fails
        let badExecPlist: [String: Any] = [
            "CFBundleIdentifier": "io.zzusec.airsnip",
            "CFBundleShortVersionString": "0.3.20",
            "CFBundleExecutable": "../../bin/sh"
        ]
        let badExecData = try PropertyListSerialization.data(fromPropertyList: badExecPlist, format: .xml, options: 0)
        try badExecData.write(to: appURL.appendingPathComponent("Contents/Info.plist"))
        XCTAssertThrowsError(try OTABundleValidator.validateBundleMetadata(appURL: appURL, expectedVersion: "0.3.20"))
        try plistData.write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        // Symlink escaping bundle root must be rejected
        let escapeLink = appURL.appendingPathComponent("Contents/escape-link")
        try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: "/etc/hosts")
        XCTAssertThrowsError(try OTABundleValidator.validateBundleMetadata(appURL: appURL, expectedVersion: "0.3.20"))
        try FileManager.default.removeItem(at: escapeLink)

        // Fail-closed TeamIdentifier compatibility rules
        XCTAssertNoThrow(try OTABundleValidator.validateTeamCompatibility(current: .team("ABC1234567"), candidate: .team("ABC1234567")))
        XCTAssertThrowsError(try OTABundleValidator.validateTeamCompatibility(current: .team("ABC1234567"), candidate: .team("XYZ9876543")))
        XCTAssertThrowsError(try OTABundleValidator.validateTeamCompatibility(current: .team("ABC1234567"), candidate: .explicitAdHoc))
        XCTAssertThrowsError(try OTABundleValidator.validateTeamCompatibility(current: .readFailed, candidate: .team("ABC1234567")))
        XCTAssertThrowsError(try OTABundleValidator.validateTeamCompatibility(current: .explicitAdHoc, candidate: .readFailed))
        XCTAssertNoThrow(try OTABundleValidator.validateTeamCompatibility(current: .explicitAdHoc, candidate: .team("ABC1234567")))

        XCTAssertEqual(OTABundleValidator.parseCodesignTeamOutput("TeamIdentifier=ABC1234567\n", exitStatus: 0), .team("ABC1234567"))
        XCTAssertEqual(OTABundleValidator.parseCodesignTeamOutput("TeamIdentifier=not set\n", exitStatus: 0), .explicitAdHoc)
        XCTAssertEqual(OTABundleValidator.parseCodesignTeamOutput("", exitStatus: 1), .readFailed)

        // In-place install path checks
        XCTAssertFalse(OTABundleValidator.canInstallInPlace(bundleURL: URL(fileURLWithPath: "/Volumes/iSnip/iSnip.app")))
        XCTAssertFalse(OTABundleValidator.canInstallInPlace(bundleURL: URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/123/d/iSnip.app")))
        XCTAssertTrue(OTABundleValidator.canInstallInPlace(bundleURL: appURL))
    }

    func testOTAInstallScriptSyntaxIsValidPOSIXShell() throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-n", "-c", OTAInstallScriptBuilder.atomicSwapScript]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    func testOTAInstallScriptAbortsCleanlyWhenQuitCancelledOrStagedMissing() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-ota-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetApp = tempDir.appendingPathComponent("Target.app", isDirectory: true)
        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        let markerURL = targetApp.appendingPathComponent("intact.txt")
        try Data("KEEP".utf8).write(to: markerURL)

        // 1. Missing staged_app exits 2 and cleans stage_root without touching targetApp
        let badStageRoot = tempDir.appendingPathComponent("bad-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: badStageRoot, withIntermediateDirectories: true)
        let pMissing = Process()
        pMissing.executableURL = URL(fileURLWithPath: "/bin/sh")
        pMissing.arguments = [
            "-c", OTAInstallScriptBuilder.atomicSwapScript, "isnip-ota-swap",
            "0", targetApp.path, badStageRoot.appendingPathComponent("Missing.app").path, badStageRoot.path, "0"
        ]
        try pMissing.run()
        pMissing.waitUntilExit()
        XCTAssertEqual(pMissing.terminationStatus, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: badStageRoot.path))
        XCTAssertEqual(try Data(contentsOf: markerURL), Data("KEEP".utf8))

        // 2. Waiting on live PID + SIGTERM (simulating user cancelling quit during recording) exits 130 & cleans stage_root
        let waitStageRoot = tempDir.appendingPathComponent("wait-stage", isDirectory: true)
        let stagedApp = waitStageRoot.appendingPathComponent("iSnip.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        let pWait = Process()
        pWait.executableURL = URL(fileURLWithPath: "/bin/sh")
        pWait.arguments = [
            "-c", OTAInstallScriptBuilder.atomicSwapScript, "isnip-ota-swap",
            "\(ProcessInfo.processInfo.processIdentifier)", targetApp.path, stagedApp.path, waitStageRoot.path, "0"
        ]
        try pWait.run()
        Thread.sleep(forTimeInterval: 0.15)
        pWait.terminate()
        pWait.waitUntilExit()
        XCTAssertEqual(pWait.terminationStatus, 130)
        XCTAssertFalse(FileManager.default.fileExists(atPath: waitStageRoot.path))
        XCTAssertEqual(try Data(contentsOf: markerURL), Data("KEEP".utf8))
    }
}
