import Darwin
import Foundation
import MCLContracts
import Testing

@Suite("MacControlLanesAppTests") struct MacControlLanesAppTests {
    #if MCL_INTEGRATED_TRANSPORTS
    @Test func integratedUnixSocketCatalogsValidationAndLiveRevocation() throws {
        let execution = try run(binary("MacControlLanes"), ["--self-test"])
        let report = try #require(execution.json()["integratedSocket"])
        #expect(execution.status == 0)
        #expect(report["desktop"]?.arrayValue?.compactMap(\.stringValue) == ["observe", "act", "manage", "status", "verify_state", "wait_for_user"])
        #expect(report["browser"]?.arrayValue?.compactMap(\.stringValue) == ["browser_tabs", "browser_navigate", "browser_snapshot", "browser_find", "browser_act", "browser_evaluate", "browser_screenshot", "browser_close", "chrome_profile_auth_status"])
        #expect(report["status"]?["activeSessions"] == .int(2))
        #expect(report["status"]?["sessionState"] == .string("unknown"))
        #expect(report["offlineProfileCount"] == .int(1))
        #expect(report["localCLIPairRotateRevoke"] == .bool(true))
        #expect(report["invalidAct"]?["error"] == .string("invalid_request"))
        #expect(report["foregroundObserve"]?["error"] == .string("invalid_request"))
        for key in ["pausedAct", "revokedAct", "pausedBrowser", "revokedBrowser"] { #expect(report[key]?["error"] == .string("unauthorized")) }
    }
    #endif
    @Test func pairingLifecycleAndGuestIsolation() throws {
        let result = try run(binary("MacControlLanes"), ["--self-test"])
        #expect(result.status == 0)
        let json = try result.json()
        #expect(json["component"] == .string("MacControlLanesApp"))
        #expect(json["ok"] == .bool(true))
        #expect(json["contractVersion"] == .string(MCLConstants.contractVersion))
        let checks = Set(try #require(json["checks"]?.arrayValue).compactMap(\.stringValue))
        #expect(["directory0700", "file0600", "sha256Only", "pauseResume", "revocation", "durableRevocation",
                 "guestIsolation", "boundedActivity", "unsafeStorageRejected", "hostClipboardPolicy"].allSatisfy(checks.contains))
    }

    @Test func inboxHelperRefusesOtherParents() throws {
        let result = try run(binary("MacControlLanes"), ["--inbox-task"])
        #expect(result.status == EX_NOPERM && result.output.isEmpty)
    }

    @Test func loginSelfTestDoesNotRequireBundle() throws {
        let result = try run(binary("lanes-login"), ["--self-test"])
        #expect(result.status == 0)
        let json = try result.json()
        #expect(json["component"] == .string("lanes-login"))
        #expect(json["ok"] == .bool(true))
        #expect(json["bundleResolution"] == .bool(true))
    }

    @Test(arguments: [MCLConstants.defaultBundleID, MCLConstants.devBundleID, "com.example.lookalike"])
    func bundleIdentifierIsVerifiedByBothEntrypoints(_ id: String) throws {
        let fixture = try BundleFixture(id: id)
        defer { fixture.remove() }
        let expected = id != "com.example.lookalike"
        for executable in [fixture.broker, fixture.login] {
            let result = try run(executable, ["--self-test"])
            #expect((result.status == 0) == expected)
            let json = try result.json()
            #expect(json["ok"] == .bool(expected))
            if expected { #expect(json["bundleMode"] == .string("app")) }
        }
    }

    @Test func invalidBundleLayoutAndStringUIElementAreRejected() throws {
        let fixture = try BundleFixture(id: MCLConstants.defaultBundleID, uiElement: "1")
        defer { fixture.remove() }
        let broker = try run(fixture.broker, ["--self-test"])
        #expect(broker.status != 0)
        #expect(try run(fixture.login, ["--self-test"]).status != 0)
        let misplaced = fixture.broker.deletingLastPathComponent().appendingPathComponent("lanes-login")
        try FileManager.default.copyItem(at: fixture.login, to: misplaced)
        let login = try run(misplaced, ["--self-test"])
        #expect(login.status != 0)
        #expect(try login.json()["ok"] == .bool(false))
    }

    @Test func loginRefusesMissingOrRedirectedBrokerExecutable() throws {
        let fixture = try BundleFixture(id: MCLConstants.defaultBundleID)
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.broker)
        #expect(try run(fixture.login, ["--self-test"]).status != 0)
        try FileManager.default.createSymbolicLink(at: fixture.broker, withDestinationURL: fixture.login)
        #expect(try run(fixture.login, ["--self-test"]).status != 0)
    }

    @Test func flagsAreHandledBeforeGUIInitialization() throws {
        let app = try binary("MacControlLanes")
        let version = try run(app, ["--version"])
        #expect(version.status == 0 && version.output.contains("contract \(MCLConstants.contractVersion)"))
        for arguments in [["--role", "guest"], ["--role", "guest", "--vsock-port", "4294967295"],
                          ["--role", "guest", "--vsock-port", "0"], ["--vsock-port", "5120"], ["--self-test", "unexpected"]] {
            #expect(try run(app, arguments).status == EX_USAGE)
        }
    }
}

private struct Execution {
    let status: Int32
    let output: String
    func json() throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(output.utf8)) }
}

private final class TestBundleMarker: NSObject {}

private func binary(_ name: String) throws -> URL {
    let manager = FileManager.default
    let roots = [Bundle(for: TestBundleMarker.self).bundleURL, Bundle.main.bundleURL, Bundle.main.executableURL,
                 URL(fileURLWithPath: CommandLine.arguments[0])].compactMap { $0 }
    for root in roots {
        var directory = root.standardizedFileURL
        for _ in 0..<7 {
            let candidate = directory.appendingPathComponent(name)
            if manager.isExecutableFile(atPath: candidate.path) { return candidate }
            directory.deleteLastPathComponent()
        }
    }
    throw CocoaError(.fileNoSuchFile)
}

private func run(_ executable: URL, _ arguments: [String]) throws -> Execution {
    precondition(!arguments.isEmpty)
    let process = Process(), output = Pipe()
    process.executableURL = executable
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    if finished.wait(timeout: .now() + 12) == .timedOut {
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        throw CocoaError(.executableRuntimeMismatch)
    }
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    return Execution(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
}

private struct BundleFixture {
    let root: URL
    let broker: URL
    let login: URL

    init(id: String, uiElement: Any = true) throws {
        let manager = FileManager.default
        root = manager.temporaryDirectory.appendingPathComponent("mcl-bundle-test-\(UUID().uuidString)", isDirectory: true)
        let contents = root.appendingPathComponent("Fixture.app/Contents", isDirectory: true)
        broker = contents.appendingPathComponent("MacOS/MacControlLanes")
        login = contents.appendingPathComponent("Helpers/lanes-login")
        do {
            let info: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "MacControlLanes",
                                       "CFBundleShortVersionString": "2.5.1", "CFBundleVersion": "1", "LSUIElement": uiElement]
            for destination in [broker, login] {
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.copyItem(at: binary(destination.lastPathComponent), to: destination)
            }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        } catch { try? manager.removeItem(at: root); throw error }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
