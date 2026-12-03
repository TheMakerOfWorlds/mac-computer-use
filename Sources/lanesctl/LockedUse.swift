import Darwin
import Foundation
import MCLContracts
import MCLLockedUse
import Security
import SystemConfiguration

/// `lanesctl locked-use …` — install-state reporting, per-user enablement, and the privileged, reversible
/// authorizationdb install/uninstall. Pure CLI: never links AppKit/ScreenCaptureKit/Virtualization; anything
/// graphical (the privacy curtain) is delegated to the separately signed `MCLLockScreenGuardian` helper.
enum LockedUseOperation: Equatable {
    case status(json: Bool, stateDir: String?)
    case enable(stateDir: String?)
    case disable(stateDir: String?)
    case install(dryRun: Bool, allowAdHoc: Bool)
    case uninstall(dryRun: Bool, force: Bool)
    case testCurtain(seconds: Int, captureProbe: Bool)
}

struct LockedUseTool {
    static let supportDirectory = "/Library/Application Support/MacControlLanes"
    static let backupDirectory = supportDirectory + "/authdb-backup"
    static let backupFiles = ["screensaver-baseline.json", "expected-screensaver.plist", "restored-screensaver.plist"]
    static let expectedFile = "expected-screensaver.plist"
    static let pluginsDirectory = "/Library/Security/SecurityAgentPlugins"
    static let security = "/usr/bin/security"
    static let leaseDirectoryName = "locked-use"

    let paths: RuntimePaths

    func run(_ operation: LockedUseOperation) throws -> Int32 {
        switch operation {
        case let .status(json, stateDir): return try status(json: json, stateDir: stateDir)
        case let .enable(stateDir): return try setEnabled(true, stateDir: stateDir)
        case let .disable(stateDir): return try setEnabled(false, stateDir: stateDir)
        case let .install(dryRun, allowAdHoc): return try install(dryRun: dryRun, allowAdHoc: allowAdHoc)
        case let .uninstall(dryRun, force): return try uninstall(dryRun: dryRun, force: force)
        case let .testCurtain(seconds, captureProbe): return try testCurtain(seconds: seconds, captureProbe: captureProbe)
        }
    }

    // MARK: - Status

    struct InstallState { var bundlePresent = false; var screensaverApplied = false; var subruleRegistered = false
        var registered: Bool { screensaverApplied && subruleRegistered }
        var installed: Bool { bundlePresent && registered }
    }

    static func installState() -> InstallState {
        var info = stat()
        let bundle = lstat(MCLConstants.authPluginInstallPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        let applied = rightData(AuthorizationDBTransform.rightName).map(AuthorizationDBTransform.isApplied) ?? false
        return InstallState(bundlePresent: bundle, screensaverApplied: applied, subruleRegistered: rightData(MCLConstants.lockedUseSubruleName) != nil)
    }

    static func rightData(_ name: String) -> Data? {
        var definition: CFDictionary?
        guard AuthorizationRightGet(name, &definition) == errAuthorizationSuccess, let definition else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
    }

    var bundleID: String {
        let contents = paths.binary.deletingLastPathComponent().deletingLastPathComponent()
        if contents.lastPathComponent == "Contents",
           let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
           let id = info["CFBundleIdentifier"] as? String, [MCLConstants.defaultBundleID, MCLConstants.devBundleID].contains(id) {
            return id
        }
        return MCLConstants.devBundleID
    }

    /// Same directory the broker uses: `MCL_STATE_DIR`, else `~/Library/Application Support/<bundle id>`.
    func stateDirectory(_ explicit: String?) throws -> URL {
        if let path = explicit ?? paths.environment["MCL_STATE_DIR"] {
            guard path.hasPrefix("/"), !path.utf8.contains(0), !path.split(separator: "/").contains("..") else { throw CLIError("State directory must be an absolute path") }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL(fileURLWithPath: paths.home, isDirectory: true).appendingPathComponent("Library/Application Support/\(bundleID)", isDirectory: true)
    }

    /// Read-only: never creates the lease directory.
    func storedState(_ directory: URL) throws -> LeaseStore.State? {
        let leases = directory.appendingPathComponent(Self.leaseDirectoryName, isDirectory: true)
        guard RuntimePaths.metadata(leases.appendingPathComponent("lease-state.json").path) != nil else { return nil }
        do { return try LeaseStore(directory: leases).load() }
        catch { throw CLIError("Unreadable locked-use state in \(leases.path) (expected owner-only 0700/0600): \(error)") }
    }

    func currentStatus(stateDir: String?) throws -> (LockedUseStatus, InstallState, URL) {
        let install = Self.installState()
        let directory = try stateDirectory(stateDir)
        let stored = try storedState(directory)
        let status = LockedUseStatus(installed: install.installed, enabled: stored?.enabled ?? false, pluginRegistered: install.registered,
                                     pausedUntilManualUnlock: stored?.pausedUntilManualUnlock ?? false, lastRelockReason: stored?.lastRelockReason)
        return (status, install, directory)
    }

    static func label(_ status: LockedUseStatus) -> String {
        if !status.installed { return "Not Installed" }
        if status.pausedUntilManualUnlock { return "Paused Until Manual Unlock" }
        return status.enabled ? "Armed" : "Disabled"
    }

    /// One informational line for `lanesctl doctor`.
    func doctorFinding(stateDir: String?) -> (status: String, detail: String) {
        do {
            let (status, install, _) = try currentStatus(stateDir: stateDir)
            let detail = "\(Self.label(status)) (opt-in; plug-in bundle \(install.bundlePresent ? "present" : "absent"), authorizationdb \(install.registered ? "registered" : "unchanged"), enabled \(status.enabled ? "yes" : "no"))"
            return (status.installed && status.enabled ? "ok" : "info", detail)
        } catch { return ("info", "Locked use state unavailable: \(error)") }
    }

    private func status(json: Bool, stateDir: String?) throws -> Int32 {
        let (status, install, directory) = try currentStatus(stateDir: stateDir)
        if json {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            var data = try encoder.encode(status); data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
            return 0
        }
        print("Locked Use: \(Self.label(status))")
        print("installed: \(status.installed ? "yes" : "no") (plug-in bundle: \(install.bundlePresent ? "present" : "absent"); system.login.screensaver: \(install.screensaverApplied ? "locked-use rule" : "stock"); \(MCLConstants.lockedUseSubruleName): \(install.subruleRegistered ? "registered" : "absent"))")
        print("enabled: \(status.enabled ? "yes" : "no")")
        print("paused_until_manual_unlock: \(status.pausedUntilManualUnlock ? "yes" : "no")")
        print("last_relock_reason: \(status.lastRelockReason ?? "none")")
        print("state_dir: \(directory.path)")
        return 0
    }

    // MARK: - Enable / disable (per user, never root)

    private func setEnabled(_ enabled: Bool, stateDir: String?) throws -> Int32 {
        guard geteuid() != 0 else { fail("Run locked-use \(enabled ? "enable" : "disable") as the logged-in user, not with sudo."); return 2 }
        let directory = try stateDirectory(stateDir)
        if enabled {
            guard Self.installState().installed else {
                fail("Locked use is not installed. Install it first: sudo lanesctl locked-use install --dry-run, then without --dry-run.")
                return 1
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else if try storedState(directory) == nil {
            print("Locked use is disabled.")
            return 0
        }
        let store = LeaseStore(directory: directory.appendingPathComponent(Self.leaseDirectoryName, isDirectory: true))
        var state = try store.load() ?? LeaseStore.State()
        state.enabled = enabled
        try store.save(state)
        print(enabled ? "Locked use enabled. Physical input relocks and pauses it until you unlock manually." : "Locked use disabled.")
        return 0
    }

    // MARK: - Install

    struct Signature: Equatable {
        var valid = false, adhoc = false
        var teamID: String?, identifier: String?, cdhash: Data?
        func isRelease(matchingTeam expectedTeam: String?) -> Bool {
            guard let expectedTeam, CodeSignatureIdentity.isValidTeamID(expectedTeam) else { return false }
            return valid && !adhoc && teamID == expectedTeam
                && [MCLConstants.defaultBundleID, MCLConstants.devBundleID].map { $0 + "." + MCLConstants.authPluginIdentifierSuffix }.contains(identifier ?? "")
        }
        var summary: String {
            guard valid else { return "INVALID or unsigned" }
            if adhoc { return "ad-hoc (no Developer ID), identifier \(identifier ?? "?")" }
            return "Developer ID team \(teamID ?? "?"), identifier \(identifier ?? "?")"
        }
    }

    static func expectedReleaseTeamID() -> String? {
        guard let selfIdentity = CodeSignatureIdentity.current(), !selfIdentity.isAdHoc,
              let team = selfIdentity.teamID, CodeSignatureIdentity.isValidTeamID(team)
        else { return nil }
        return team
    }

    var pluginSource: URL {
        paths.binary.deletingLastPathComponent().appendingPathComponent("../Library/Security/MCLAuthorizationPlugin.bundle").standardizedFileURL
    }

    static func inspect(_ bundle: URL) -> Signature {
        var signature = Signature()
        let codesign = try? Self.execute("/usr/bin/codesign", ["--verify", "--strict", bundle.path])
        var code: SecStaticCode?
        guard codesign?.status == 0, SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), nil) == errSecSuccess
        else { return signature }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any], let flags = info[kSecCodeInfoFlags as String] as? NSNumber else { return signature }
        signature.valid = true
        signature.adhoc = SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc)
        signature.teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        signature.identifier = info[kSecCodeInfoIdentifier as String] as? String
        signature.cdhash = info[kSecCodeInfoUnique as String] as? Data
        return signature
    }

    static let warnings = """
    WARNING — read before installing Locked Use:
      • This changes the macOS authorization right "system.login.screensaver" so an authenticated
        Mac Control Lanes lease can unlock the console without a password. Your password, Touch ID and
        Apple Watch unlock keep working as before.
      • An authorization-plug-in unlock does not unlock the Data Protection Keychain (Apple DTS FB13128730).
        Apps that need keychain items after a locked-use unlock may prompt or fail until you unlock by hand.
      • Platform SSO and Touch ID are not consulted for leased unlocks. Platform SSO token refresh and some
        Touch ID-gated items may still require a manual unlock. On Platform SSO-managed Macs, ask your
        administrator before installing.
      • FileVault / pre-boot unlock is never affected. Locked use stays OFF until you run lanesctl locked-use enable.
    """

    private func install(dryRun: Bool, allowAdHoc: Bool) throws -> Int32 {
        if !dryRun, geteuid() != 0 {
            fail("locked-use install changes the authorization database and must run as root: sudo lanesctl locked-use install (preview first with --dry-run).")
            return 2
        }
        let source = pluginSource
        let present = RuntimePaths.metadata(source.path).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false
        let signature = present ? Self.inspect(source) : Signature()
        let live = try Self.readRight(AuthorizationDBTransform.rightName)
        print("Locked Use install plan\(dryRun ? " (DRY RUN — nothing will be changed)" : "")")
        print("")
        print(Self.warnings)
        print("")
        var blockers: [String] = []
        var transformed: (updatedScreensaver: Data, subrule: Data)?
        do { transformed = try AuthorizationDBTransform.apply(toScreensaverPlistData: live) }
        catch AuthorizationDBTransform.TransformError.alreadyApplied {
            print("system.login.screensaver already contains the locked-use rule. To reinstall, run sudo lanesctl locked-use uninstall first.")
            return dryRun ? 0 : 1
        } catch {
            // Fail closed: a rule another product already wrapped (or any non-stock shape) is never rewritten.
            blockers.append("system.login.screensaver has an unsupported shape (\(error); current rule: \(Self.ruleDescription(live))\(Self.threshold(live))). Only the stock single-delegate rule is modified; remove the other unlock integration first.")
        }
        let expectedTeam = Self.expectedReleaseTeamID()
        let expectedTeamLabel = expectedTeam.map { "Developer ID team \($0)" } ?? "the running app's Developer ID team"
        print("Plug-in source: \(source.path)")
        print("  signature: \(present ? signature.summary : "NOT FOUND")")
        if !present { blockers.append("The bundled MCLAuthorizationPlugin.bundle was not found at \(source.path).") }
        else if !signature.valid { blockers.append("The plug-in signature does not verify (codesign --verify --strict). Unsigned plug-ins are never installed.") }
        else if !signature.isRelease(matchingTeam: expectedTeam) {
            if allowAdHoc {
                print("""

                !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
                !! INSECURE: installing a plug-in that is NOT signed with \(expectedTeamLabel).
                !! Ad-hoc code has no verifiable identity: anything that can replace the broker or the
                !! guardian on this Mac could unlock it. Never do this on a Mac with real data.
                !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!

                """)
            } else {
                blockers.append("The plug-in is not signed with \(expectedTeamLabel) (\(signature.summary)). Refusing; pass --i-understand-adhoc-is-insecure only on a disposable test Mac.")
            }
        }
        print("")
        if let transformed {
            print("authorizationdb changes:")
            print(AuthorizationDBTransform.diffSummary(original: live, updated: transformed.updatedScreensaver, subrule: transformed.subrule))
        } else {
            print("authorizationdb changes: none can be computed (see BLOCKED below)")
        }
        print("")
        print("Steps:")
        print("  1. Save a SHA-256-sealed backup of the current rule to \(Self.backupDirectory)/screensaver-baseline.json (root:wheel 0600)")
        print("  2. Create \(MCLConstants.lockedUseSystemSocketDir) owned by \(consoleUserDescription()) (0700)")
        print("  3. Copy the plug-in to \(MCLConstants.authPluginInstallPath) (root:wheel, 0755 dirs/executables, 0644 files) and re-verify its signature")
        print("  4. security authorizationdb write \(MCLConstants.lockedUseSubruleName)")
        print("  5. security authorizationdb write \(AuthorizationDBTransform.rightName)")
        print("Undo at any time: sudo lanesctl locked-use uninstall (preview with --dry-run)")
        if !blockers.isEmpty {
            print("")
            for blocker in blockers { print("BLOCKED: \(blocker)") }
        }
        if dryRun { return 0 }
        guard blockers.isEmpty, let transformed else { for blocker in blockers { fail(blocker) }; return 1 }
        return try performInstall(live: live, transformed: transformed, source: source, signature: signature)
    }

    private func performInstall(live: Data, transformed: (updatedScreensaver: Data, subrule: Data), source: URL, signature: Signature) throws -> Int32 {
        guard let owner = consoleOwner() else { fail("Could not determine the console user that runs the broker (use sudo from that user)."); return 1 }
        var wroteSubrule = false, wroteScreensaver = false, copied = false
        do {
            try ensureRootDirectory(Self.supportDirectory, mode: 0o755)
            try AuthorizationDBBackup(directory: URL(fileURLWithPath: Self.backupDirectory, isDirectory: true))
                .capture(original: live, expectedCurrent: transformed.updatedScreensaver)
            try writeRootFile(transformed.updatedScreensaver, at: Self.backupDirectory + "/" + Self.expectedFile)
            for path in [Self.backupDirectory] + Self.backupFiles.map({ Self.backupDirectory + "/" + $0 }) where RuntimePaths.metadata(path) != nil {
                guard lchown(path, 0, 0) == 0 else { throw CLIError("Could not set root:wheel on \(path)") }
            }
            print("Backed up \(AuthorizationDBTransform.rightName) to \(Self.backupDirectory)")
            try ensureSocketDirectory(owner: owner)
            try copyPlugin(from: source)
            copied = true
            let installed = Self.inspect(URL(fileURLWithPath: MCLConstants.authPluginInstallPath))
            guard installed.valid, installed.cdhash == signature.cdhash, installed.identifier == signature.identifier else {
                throw CLIError("Installed plug-in signature does not match the verified source")
            }
            try Self.writeRight(MCLConstants.lockedUseSubruleName, transformed.subrule)
            wroteSubrule = true
            try Self.writeRight(AuthorizationDBTransform.rightName, transformed.updatedScreensaver)
            wroteScreensaver = true
            let readBack = try Self.readRight(AuthorizationDBTransform.rightName)
            guard AuthorizationDBTransform.verifyMatchesInstalled(readBack, expectedApplied: transformed.updatedScreensaver) else {
                throw CLIError("authorizationdb did not keep the expected system.login.screensaver rule")
            }
        } catch {
            fail("Install failed: \(error). Rolling back.")
            let outcome = AuthorizationDBInstallRollback.rollback(
                original: live,
                wroteScreensaver: wroteScreensaver,
                wroteSubrule: wroteSubrule,
                copiedPlugin: copied,
                backupPath: Self.backupDirectory,
                writeScreensaver: { try Self.writeRight(AuthorizationDBTransform.rightName, $0) },
                readScreensaver: { try Self.readRight(AuthorizationDBTransform.rightName) },
                removeSubrule: { _ = try Self.execute(Self.security, ["authorizationdb", "remove", MCLConstants.lockedUseSubruleName]) },
                removePlugin: { try removeTree(MCLConstants.authPluginInstallPath) },
                removeBackup: { removeBackup() }
            )
            if outcome.backupKept {
                fail("Rollback could not verify restore of \(AuthorizationDBTransform.rightName) (\(outcome.restoreError ?? "unknown error")). Keeping backup at \(outcome.backupPath).")
            }
            return 1
        }
        print("Installed. Locked use is still OFF: run lanesctl locked-use enable as \(owner.name) (or use the menu bar) to turn it on.")
        return 0
    }

    // MARK: - Uninstall

    private func uninstall(dryRun: Bool, force: Bool) throws -> Int32 {
        if !dryRun, geteuid() != 0 {
            fail("locked-use uninstall changes the authorization database and must run as root: sudo lanesctl locked-use uninstall (preview with --dry-run).")
            return 2
        }
        let live = try Self.readRight(AuthorizationDBTransform.rightName)
        let install = Self.installState()
        let backupPresent = RuntimePaths.metadata(Self.backupDirectory) != nil
        let runDirPresent = RuntimePaths.metadata(MCLConstants.lockedUseSystemSocketDir) != nil
        if !install.screensaverApplied, !install.subruleRegistered, !install.bundlePresent, !backupPresent, !runDirPresent {
            print("Locked use is not installed; nothing to uninstall.")
            return 0
        }
        print("Locked Use uninstall plan\(dryRun ? " (DRY RUN — nothing will be changed)" : "")")
        var blockers: [String] = []
        var original: Data?
        if install.screensaverApplied {
            let backup = AuthorizationDBBackup(directory: URL(fileURLWithPath: Self.backupDirectory, isDirectory: true))
            let expected = try? RuntimePaths.readFile(Self.backupDirectory + "/" + Self.expectedFile, limit: 128 * 1024)
            var backupProblem: String?
            if let expected {
                do { original = try backup.verifiedOriginal(current: expected) } catch { backupProblem = "backup verification failed (\(error))" }
                if !AuthorizationDBTransform.verifyMatchesInstalled(live, expectedApplied: expected) {
                    if force { print("WARNING: system.login.screensaver changed since install; --force restores the backup anyway.") }
                    else { blockers.append("system.login.screensaver no longer matches what was installed. Inspect it with security authorizationdb read system.login.screensaver, then rerun with --force to restore the backup anyway.") }
                }
            } else {
                backupProblem = geteuid() == 0 || !backupPresent ? "no readable backup at \(Self.backupDirectory)" : "backup is root-only; it is verified when uninstall runs with sudo"
            }
            if original == nil, force, let reconstructed = Self.unwrap(live) {
                original = reconstructed
                print("WARNING: \(backupProblem ?? "backup unavailable"); --force reconstructs the original rule from the installed one.")
            } else if original == nil, geteuid() == 0 || !backupPresent {
                blockers.append("\(backupProblem ?? "backup unavailable"). Rerun with --force to rebuild the original rule from the installed one.")
            } else if original == nil, let backupProblem {
                print("Note: \(backupProblem).")
            }
            print("  1. Restore \(AuthorizationDBTransform.rightName) from the verified backup\(original.map { " (rule: \(Self.ruleDescription($0)))" } ?? "")")
        } else {
            print("  1. \(AuthorizationDBTransform.rightName) is already stock; leaving it unchanged")
        }
        print("  2. \(install.subruleRegistered ? "Remove" : "Skip (absent)") authorizationdb right \(MCLConstants.lockedUseSubruleName)")
        print("  3. \(install.bundlePresent ? "Remove" : "Skip (absent)") \(MCLConstants.authPluginInstallPath)")
        print("  4. \(runDirPresent ? "Remove" : "Skip (absent)") \(MCLConstants.lockedUseSystemSocketDir)")
        print("  5. \(backupPresent ? "Remove" : "Skip (absent)") the backup in \(Self.backupDirectory) after a verified restore")
        for blocker in blockers { print("BLOCKED: \(blocker)") }
        if dryRun { return 0 }
        guard blockers.isEmpty else { return 1 }
        if install.screensaverApplied {
            guard let original else { fail("No original rule available."); return 1 }
            try Self.writeRight(AuthorizationDBTransform.rightName, original)
            guard !AuthorizationDBTransform.isApplied(try Self.readRight(AuthorizationDBTransform.rightName)) else {
                fail("system.login.screensaver still contains the locked-use rule after restore; leaving the plug-in and backup in place.")
                return 1
            }
        }
        if Self.rightData(MCLConstants.lockedUseSubruleName) != nil {
            _ = try Self.execute(Self.security, ["authorizationdb", "remove", MCLConstants.lockedUseSubruleName])
        }
        if RuntimePaths.metadata(MCLConstants.authPluginInstallPath) != nil { try removeTree(MCLConstants.authPluginInstallPath) }
        if RuntimePaths.metadata(MCLConstants.lockedUseSystemSocketDir) != nil { try removeTree(MCLConstants.lockedUseSystemSocketDir) }
        removeBackup()
        print("Locked use uninstalled; \(AuthorizationDBTransform.rightName) restored.")
        return 0
    }

    /// `[subrule, original]` + `k-of-n: 1` → the original single-delegate rule (forced recovery only).
    static func unwrap(_ applied: Data) -> Data? {
        guard AuthorizationDBTransform.isApplied(applied),
              var dictionary = try? PropertyListSerialization.propertyList(from: applied, format: nil) as? [String: Any],
              let rules = dictionary["rule"] as? [String], rules.count == 2, rules[0] == MCLConstants.lockedUseSubruleName, !rules[1].isEmpty
        else { return nil }
        dictionary["rule"] = rules[1]
        dictionary.removeValue(forKey: "k-of-n")
        for key in AuthorizationDBTransform.volatileKeys { dictionary.removeValue(forKey: key) }
        return try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
    }

    private static func threshold(_ data: Data) -> String {
        let value = (try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["k-of-n"] as? NSNumber
        return value.map { "; k-of-n \($0.intValue)" } ?? ""
    }

    private static func ruleDescription(_ data: Data) -> String {
        let rule = (try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["rule"]
        if let text = rule as? String { return text }
        if let list = rule as? [String] { return list.joined(separator: ", ") }
        return "?"
    }

    // MARK: - Test curtain (no privilege; touches neither /Library/Security nor authorizationdb)

    var guardianExecutable: URL? {
        let directory = paths.binary.deletingLastPathComponent()
        return ["MCLLockScreenGuardian.app/Contents/MacOS/MCLLockScreenGuardian", "MCLLockScreenGuardian"]
            .map { directory.appendingPathComponent($0).standardizedFileURL }
            .first { RuntimePaths.regularFile($0.path) && FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func testCurtain(seconds: Int, captureProbe: Bool) throws -> Int32 {
        guard let guardian = guardianExecutable else {
            throw CLIError("MCLLockScreenGuardian not found beside lanesctl (\(paths.binary.deletingLastPathComponent().path))")
        }
        let process = Process()
        process.executableURL = guardian
        process.arguments = ["--test-curtain", "--seconds", String(seconds)] + (captureProbe ? ["--capture-probe"] : [])
        try process.run()
        process.waitUntilExit()
        return process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
    }

    // MARK: - Privileged file helpers

    private struct ConsoleOwner { let uid: uid_t; let gid: gid_t; let name: String }

    private func consoleOwner() -> ConsoleOwner? {
        func account(_ uid: uid_t) -> ConsoleOwner? {
            guard uid != 0, let entry = getpwuid(uid) else { return nil }
            return ConsoleOwner(uid: uid, gid: entry.pointee.pw_gid, name: String(cString: entry.pointee.pw_name))
        }
        if let raw = paths.environment["SUDO_UID"], let uid = uid_t(raw), let owner = account(uid) { return owner }
        var uid: uid_t = 0, gid: gid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) as String?, name != "loginwindow" else { return nil }
        return account(uid)
    }

    private func consoleUserDescription() -> String {
        consoleOwner().map { "\($0.name) (uid \($0.uid))" } ?? "the console user"
    }

    private func ensureRootDirectory(_ path: String, mode: mode_t) throws {
        if let info = RuntimePaths.metadata(path) {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == 0, info.st_mode & 0o022 == 0 else { throw CLIError("Unsafe existing directory: \(path)") }
            return
        }
        guard mkdir(path, mode) == 0, chown(path, 0, 0) == 0, chmod(path, mode) == 0 else { throw CLIError("Could not create \(path): \(String(cString: strerror(errno)))") }
    }

    private func writeRootFile(_ data: Data, at path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CLIError("Could not create \(path): \(String(cString: strerror(errno)))") }
        defer { _ = close(fd) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw CLIError("Could not write \(path)") }
                offset += count
            }
        }
        guard fchown(fd, 0, 0) == 0, fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw CLIError("Could not seal \(path)") }
    }

    private func ensureSocketDirectory(owner: ConsoleOwner) throws {
        let path = MCLConstants.lockedUseSystemSocketDir
        let parent = (path as NSString).deletingLastPathComponent
        if let parentInfo = RuntimePaths.metadata(parent) {
            guard parentInfo.st_mode & S_IFMT == S_IFDIR, parentInfo.st_uid == 0 else {
                throw CLIError("Unsafe parent directory \(parent)")
            }
        } else {
            guard mkdir(parent, 0o755) == 0, lchown(parent, 0, 0) == 0, chmod(parent, 0o755) == 0 else {
                throw CLIError("Could not create \(parent): \(String(cString: strerror(errno)))")
            }
        }
        if let info = RuntimePaths.metadata(path) {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw CLIError("Unsafe existing \(path)") }
        } else {
            guard mkdir(path, 0o700) == 0 else { throw CLIError("Could not create \(path): \(String(cString: strerror(errno)))") }
        }
        guard lchown(path, owner.uid, owner.gid) == 0, chmod(path, 0o700) == 0 else { throw CLIError("Could not set owner of \(path)") }
    }

    private func copyPlugin(from source: URL) throws {
        let destination = MCLConstants.authPluginInstallPath
        guard let parent = RuntimePaths.metadata(Self.pluginsDirectory), parent.st_mode & S_IFMT == S_IFDIR, parent.st_uid == 0 else {
            throw CLIError("\(Self.pluginsDirectory) is missing or not root-owned")
        }
        let staging = Self.pluginsDirectory + "/.MCLAuthorizationPlugin.installing-\(UUID().uuidString)"
        try FileManager.default.copyItem(atPath: source.path, toPath: staging)
        do {
            try normalizeOwnership(staging)
            if RuntimePaths.metadata(destination) != nil { try removeTree(destination) }
            guard rename(staging, destination) == 0 else { throw CLIError("Could not move the plug-in into place: \(String(cString: strerror(errno)))") }
        } catch {
            try? removeTree(staging)
            throw error
        }
    }

    /// root:wheel throughout; directories and executables 0755, everything else 0644; symlinks refused.
    private func normalizeOwnership(_ root: String) throws {
        func apply(_ path: String) throws {
            guard let info = RuntimePaths.metadata(path) else { throw CLIError("Missing \(path)") }
            let type = info.st_mode & S_IFMT
            guard type == S_IFDIR || type == S_IFREG else { throw CLIError("Unexpected file type in plug-in bundle: \(path)") }
            let executable = type == S_IFDIR || info.st_mode & 0o111 != 0
            guard lchown(path, 0, 0) == 0, chmod(path, executable ? 0o755 : 0o644) == 0 else { throw CLIError("Could not normalize \(path)") }
        }
        try apply(root)
        guard let walker = FileManager.default.enumerator(atPath: root) else { throw CLIError("Could not walk \(root)") }
        for case let relative as String in walker { try apply(root + "/" + relative) }
    }

    private func removeTree(_ path: String) throws {
        guard let info = RuntimePaths.metadata(path) else { return }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw CLIError("Refusing to remove non-directory \(path)") }
        try FileManager.default.removeItem(atPath: path)
    }

    private func removeBackup() {
        for name in Self.backupFiles { _ = unlink(Self.backupDirectory + "/" + name) }
        _ = rmdir(Self.backupDirectory)
    }

    // MARK: - security(1)

    struct Execution { let status: Int32; let output: Data; let error: Data }

    static func execute(_ tool: String, _ arguments: [String], input: Data? = nil) throws -> Execution {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        let stdout = Pipe(), stderr = Pipe(), stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        try process.run()
        if let input {
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let error = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Execution(status: process.terminationStatus, output: output, error: error)
    }

    static func readRight(_ name: String) throws -> Data {
        let result = try execute(security, ["authorizationdb", "read", name])
        guard result.status == 0, !result.output.isEmpty else {
            throw CLIError("security authorizationdb read \(name) failed: \(String(decoding: result.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return result.output
    }

    static func writeRight(_ name: String, _ definition: Data) throws {
        let result = try execute(security, ["authorizationdb", "write", name], input: definition)
        guard result.status == 0 else {
            throw CLIError("security authorizationdb write \(name) failed: \(String(decoding: result.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private func fail(_ message: String) {
        try? FileHandle.standardError.write(contentsOf: Data("lanesctl: \(message)\n".utf8))
    }
}
