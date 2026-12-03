import Foundation
import MCLContracts
import MCLLockedUse
import Testing

/// Shape of `security authorizationdb read system.login.screensaver` on stock macOS 15/26 (static fixture).
private let stockScreensaver = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>class</key>
        <string>rule</string>
        <key>comment</key>
        <string>The owner or any administrator can unlock the screensaver, set rule to "authenticate-session-owner-or-admin" to enable SecurityAgent.</string>
        <key>created</key>
        <real>700000000.0</real>
        <key>modified</key>
        <real>700000000.0</real>
        <key>rule</key>
        <string>use-login-window-ui</string>
        <key>version</key>
        <integer>1</integer>
    </dict>
    </plist>
    """.utf8)

private func plist(_ value: Any, binary: Bool = false) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: value, format: binary ? .binary : .xml, options: 0)
}

private func dictionary(_ data: Data) throws -> [String: Any] {
    try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
}

@Suite struct AuthorizationDBTransformTests {
    @Test func subrulePinsSingleTryMechanism() throws {
        let definition = AuthorizationDBTransform.subruleDefinition()
        #expect(definition["class"] as? String == "evaluate-mechanisms")
        #expect(definition["mechanisms"] as? [String] == ["MCLAuthorizationPlugin:unlock,privileged"])
        #expect(definition["mechanisms"] as? [String] == [MCLConstants.authPluginMechanismName])
        #expect((definition["tries"] as? NSNumber)?.intValue == 1)
        #expect(definition["shared"] as? Bool == false)
        #expect(definition["allow-root"] as? Bool == false)
        #expect(definition["comment"] as? String == "Mac Control Lanes opt-in temporary locked-use unlock")
        #expect(Set(definition.keys) == ["class", "mechanisms", "tries", "shared", "allow-root", "comment"])
        let round = try dictionary(AuthorizationDBTransform.subrulePlistData())
        #expect(NSDictionary(dictionary: round).isEqual(to: definition))
    }

    @Test func wrapsStockRuleAndPreservesMetadata() throws {
        #expect(!AuthorizationDBTransform.isApplied(stockScreensaver))
        let (updated, subrule) = try AuthorizationDBTransform.apply(toScreensaverPlistData: stockScreensaver)
        let result = try dictionary(updated)
        let original = try dictionary(stockScreensaver)
        #expect(result["class"] as? String == "rule")
        #expect((result["k-of-n"] as? NSNumber)?.intValue == 1)
        #expect(result["rule"] as? [String] == ["com.mac-control-lanes.locked-use-unlock", "use-login-window-ui"])
        for key in ["comment", "created", "modified", "version"] {
            #expect((result[key] as? NSObject) == (original[key] as? NSObject), "\(key) must be preserved")
        }
        #expect(Set(result.keys) == Set(original.keys).union(["k-of-n"]))
        #expect(NSDictionary(dictionary: try dictionary(subrule)).isEqual(to: AuthorizationDBTransform.subruleDefinition()))
        #expect(AuthorizationDBTransform.isApplied(updated))
        #expect(throws: AuthorizationDBTransform.TransformError.alreadyApplied) {
            try AuthorizationDBTransform.apply(toScreensaverPlistData: updated)
        }
    }

    @Test func acceptsSingleElementArrayAndBinaryPlist() throws {
        let input = try plist(["class": "rule", "rule": ["authenticate-session-owner-or-admin"], "version": 3], binary: true)
        let (updated, _) = try AuthorizationDBTransform.apply(toScreensaverPlistData: input)
        let result = try dictionary(updated)
        #expect(result["rule"] as? [String] == [MCLConstants.lockedUseSubruleName, "authenticate-session-owner-or-admin"])
        #expect((result["version"] as? NSNumber)?.intValue == 3)
    }

    @Test func rejectsUnexpectedOrCorruptShapes() throws {
        typealias Failure = AuthorizationDBTransform.TransformError
        let cases: [(Data, Failure)] = [
            (Data(), .invalidPlist),
            (Data("not a plist".utf8), .invalidPlist),
            (try plist(["rule"]), .invalidPlist),
            (try plist(["class": "evaluate-mechanisms", "mechanisms": ["builtin:authenticate"]]), .unexpectedClass("evaluate-mechanisms")),
            (try plist(["rule": "use-login-window-ui"]), .unexpectedClass(nil)),
            (try plist(["class": "rule"]), .missingRule),
            (try plist(["class": "rule", "rule": ""]), .missingRule),
            (try plist(["class": "rule", "rule": ["a", "b"]]), .unsupportedRuleShape),
            (try plist(["class": "rule", "rule": [] as [String]]), .unsupportedRuleShape),
            (try plist(["class": "rule", "rule": [1]]), .unsupportedRuleShape),
            (try plist(["class": "rule", "rule": 7]), .unsupportedRuleShape),
            (try plist(["class": "rule", "rule": "use-login-window-ui", "k-of-n": 2]), .unsupportedRuleShape),
            (try plist(["class": "rule", "rule": MCLConstants.lockedUseSubruleName]), .alreadyApplied),
        ]
        for (input, failure) in cases {
            #expect(throws: failure) { try AuthorizationDBTransform.apply(toScreensaverPlistData: input) }
            #expect(!AuthorizationDBTransform.isApplied(input))
        }
        #expect(throws: Failure.invalidPlist) {
            try AuthorizationDBTransform.apply(toScreensaverPlistData: Data(count: 129 * 1024))
        }
    }

    @Test func detectsDriftBeforeUninstall() throws {
        let (expected, _) = try AuthorizationDBTransform.apply(toScreensaverPlistData: stockScreensaver)
        #expect(AuthorizationDBTransform.verifyMatchesInstalled(expected, expectedApplied: expected))

        // authd bumps bookkeeping on write; that is not drift.
        var rewritten = try dictionary(expected)
        rewritten["modified"] = 800_000_000.0
        rewritten["version"] = 2
        #expect(AuthorizationDBTransform.verifyMatchesInstalled(try plist(rewritten, binary: true), expectedApplied: expected))

        var edited = try dictionary(expected)
        edited["rule"] = [MCLConstants.lockedUseSubruleName, "allow"]
        #expect(!AuthorizationDBTransform.verifyMatchesInstalled(try plist(edited), expectedApplied: expected))
        var threshold = try dictionary(expected)
        threshold["k-of-n"] = 2
        #expect(!AuthorizationDBTransform.verifyMatchesInstalled(try plist(threshold), expectedApplied: expected))
        var extra = try dictionary(expected)
        extra["shared"] = true
        #expect(!AuthorizationDBTransform.verifyMatchesInstalled(try plist(extra), expectedApplied: expected))
        #expect(!AuthorizationDBTransform.verifyMatchesInstalled(stockScreensaver, expectedApplied: expected))
        #expect(!AuthorizationDBTransform.verifyMatchesInstalled(Data("junk".utf8), expectedApplied: expected))
    }

    @Test func dryRunDiffIsReadable() throws {
        let (updated, subrule) = try AuthorizationDBTransform.apply(toScreensaverPlistData: stockScreensaver)
        let summary = AuthorizationDBTransform.diffSummary(original: stockScreensaver, updated: updated, subrule: subrule)
        for line in [
            "--- system.login.screensaver (current)",
            "- rule = \"use-login-window-ui\"",
            "+ rule = [\"com.mac-control-lanes.locked-use-unlock\", \"use-login-window-ui\"]",
            "+ k-of-n = 1",
            "  class = \"rule\"",
            "  version = 1",
            "+++ com.mac-control-lanes.locked-use-unlock (new right)",
            "+ tries = 1",
            "+ shared = false",
            "+ allow-root = false",
            "+ mechanisms = [\"MCLAuthorizationPlugin:unlock,privileged\"]",
        ] {
            #expect(summary.split(separator: "\n").contains(Substring(line)), "missing: \(line)")
        }
        #expect(AuthorizationDBTransform.diffSummary(original: Data(), updated: updated, subrule: subrule).contains("unavailable"))
    }

    @Test func backupRestoresExactBaselineOfAppliedRight() throws {
        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("mcl-authdb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (updated, _) = try AuthorizationDBTransform.apply(toScreensaverPlistData: stockScreensaver)
        let backup = AuthorizationDBBackup(directory: directory)
        try backup.capture(original: stockScreensaver, expectedCurrent: updated, osBuild: "TEST1")
        #expect(try backup.verifiedOriginal(current: updated, osBuild: "TEST1") == stockScreensaver)
        #expect(throws: AuthorizationDBBackup.BackupError.externalDrift) {
            try backup.verifiedOriginal(current: stockScreensaver, osBuild: "TEST1")
        }
    }

    @Test func installRollbackKeepsBackupUnlessScreensaverRestoredIdentically() throws {
        let (updated, _) = try AuthorizationDBTransform.apply(toScreensaverPlistData: stockScreensaver)
        struct SimulatedError: Error {}

        func makeBackupDir() throws -> URL {
            let dir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("mcl-rollback-\(UUID().uuidString)")
            try AuthorizationDBBackup(directory: dir).capture(original: stockScreensaver, expectedCurrent: updated, osBuild: "TEST1")
            return dir
        }

        // 1. Restore write throws -> backup MUST be kept and reported.
        let dir1 = try makeBackupDir()
        defer { try? FileManager.default.removeItem(at: dir1) }
        let failedWrite = AuthorizationDBInstallRollback.rollback(
            original: stockScreensaver, wroteScreensaver: true, wroteSubrule: true, copiedPlugin: true,
            backupPath: dir1.path,
            writeScreensaver: { _ in throw SimulatedError() },
            readScreensaver: { updated },
            removeSubrule: {}, removePlugin: {},
            removeBackup: { try? FileManager.default.removeItem(at: dir1) }
        )
        #expect(failedWrite.backupKept)
        #expect(failedWrite.backupPath == dir1.path)
        #expect(failedWrite.restoreError != nil)
        #expect(FileManager.default.fileExists(atPath: dir1.appendingPathComponent("screensaver-baseline.json").path))

        // 2. Restore write succeeds, but read-back still has the applied rule -> backup MUST be kept.
        let dir2 = try makeBackupDir()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let mismatchReadBack = AuthorizationDBInstallRollback.rollback(
            original: stockScreensaver, wroteScreensaver: true, wroteSubrule: true, copiedPlugin: true,
            backupPath: dir2.path,
            writeScreensaver: { _ in },
            readScreensaver: { updated },
            removeSubrule: {}, removePlugin: {},
            removeBackup: { try? FileManager.default.removeItem(at: dir2) }
        )
        #expect(mismatchReadBack.backupKept)
        #expect(mismatchReadBack.backupPath == dir2.path)
        #expect(mismatchReadBack.restoreError != nil)
        #expect(FileManager.default.fileExists(atPath: dir2.appendingPathComponent("screensaver-baseline.json").path))

        // 3. Restore write succeeds and read-back matches original (ignoring volatile authd keys) -> backup removed.
        let dir3 = try makeBackupDir()
        defer { try? FileManager.default.removeItem(at: dir3) }
        var restoredWithBumpedMetadata = try dictionary(stockScreensaver)
        restoredWithBumpedMetadata["modified"] = 900_000_000.0
        restoredWithBumpedMetadata["version"] = 2
        let readBackData = try plist(restoredWithBumpedMetadata)
        let verifiedRestore = AuthorizationDBInstallRollback.rollback(
            original: stockScreensaver, wroteScreensaver: true, wroteSubrule: true, copiedPlugin: true,
            backupPath: dir3.path,
            writeScreensaver: { _ in },
            readScreensaver: { readBackData },
            removeSubrule: {}, removePlugin: {},
            removeBackup: { try? FileManager.default.removeItem(at: dir3) }
        )
        #expect(!verifiedRestore.backupKept)
        #expect(verifiedRestore.restoreError == nil)
        #expect(!FileManager.default.fileExists(atPath: dir3.path))
    }
}
