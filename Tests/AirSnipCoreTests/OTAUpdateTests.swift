import CryptoKit
import Foundation
import XCTest
@testable import AirSnipCore

final class OTAUpdateTests: XCTestCase {

    func testSelectOTAAssetsMatchesArchitectureAndTrustedHosts() {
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

        // Untrusted HTTP or third-party host must be rejected for in-app OTA.
        let untrusted = ReleaseAssetSelector.selectOTAAssets(assets: [
            ("isnip-macos-arm64-v0.3.20.zip", "http://evil.example.com/isnip-macos-arm64-v0.3.20.zip"),
            ("isnip-macos-arm64-v0.3.20.zip.sha256", "https://evil.example.com/isnip-macos-arm64-v0.3.20.zip.sha256")
        ], arch: "arm64")
        XCTAssertFalse(untrusted.supportsInAppOTA)
        XCTAssertNil(untrusted.zipURL)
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

    func testOTABundleValidatorMetadataAndTeamCompatibility() throws {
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

        // Version mismatch fails
        XCTAssertThrowsError(try OTABundleValidator.validateBundleMetadata(appURL: appURL, expectedVersion: "0.3.21"))

        // Bundle ID mismatch fails
        XCTAssertThrowsError(try OTABundleValidator.validateBundleMetadata(appURL: appURL, expectedBundleID: "com.other.app", expectedVersion: "0.3.20"))

        // TeamIdentifier compatibility rules
        XCTAssertNoThrow(try OTABundleValidator.validateTeamCompatibility(currentTeam: "ABC1234567", candidateTeam: "ABC1234567"))
        XCTAssertThrowsError(try OTABundleValidator.validateTeamCompatibility(currentTeam: "ABC1234567", candidateTeam: "XYZ9876543"))
        XCTAssertThrowsError(try OTABundleValidator.validateTeamCompatibility(currentTeam: "ABC1234567", candidateTeam: "not set"))
        XCTAssertNoThrow(try OTABundleValidator.validateTeamCompatibility(currentTeam: "not set", candidateTeam: "ABC1234567"))
        XCTAssertNoThrow(try OTABundleValidator.validateTeamCompatibility(currentTeam: nil, candidateTeam: nil))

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
}
