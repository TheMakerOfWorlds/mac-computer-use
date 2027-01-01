import Darwin
import Foundation
import MCLContracts
import MCLDesktopObserve
import MCLProtocol
import MCLSemantics
import Synchronization
import Testing

/// Locked use is exercised through the broker's offline `--self-test` (fake lock/wake/guardian seams only),
/// because the coordinator lives in the executable target. These tests never touch authorizationdb,
/// `/Library/Security/`, the real screen lock or the display.
@Suite("Locked use integration") struct LockedUseIntegrationTests {
    @Test func coordinatorDefaultsOffAndFailsClosed() throws {
        let report = try selfTestReport()
        let lockedUse = try #require(report["lockedUse"]?.objectValue)
        for key in ["defaultOff", "uninstalledRefused", "enableRequiresInstall", "enableAfterInstall", "brokerPausedRefused",
                    "nonDesktopLaneRefused", "disabledRefused", "guardianFailureFailsClosed", "physicalInputLatchesPause",
                    "latchPersists", "manualUnlockClearsPause", "statusBackwardCompatible"] {
            #expect(lockedUse[key] == .bool(true), "locked-use self-test check \(key)")
        }
        let checks = Set(try #require(report["checks"]?.arrayValue).compactMap(\.stringValue))
        #expect(checks.isSuperset(of: ["lockedUseDefaultOff", "lockedUseFailsClosed"]))
    }

    #if MCL_INTEGRATED_TRANSPORTS
    @Test func hostStatusCarriesDisabledLockedUseWithoutChangingTheCatalog() throws {
        let socket = try #require(try selfTestReport()["integratedSocket"])
        #expect(socket["desktop"]?.arrayValue?.compactMap(\.stringValue) == ["observe", "act", "manage", "status", "verify_state", "wait_for_user"])
        let lockedUse = try #require(socket["status"]?["lockedUse"])
        #expect(lockedUse["enabled"] == .bool(false))
        #expect(lockedUse["guardianReady"] == .bool(false))
        #expect(lockedUse["activeLeaseID"] == nil)
    }
    #endif

    @Test func statusReportStaysBackwardCompatible() throws {
        let report = SystemStatusReport(sessionState: .locked, permissions: PermissionSnapshot(accessibility: .granted, screenRecording: .denied, eventSynthesis: .unknown))
        let encoded = try JSONEncoder().encode(report)
        let object = try JSONDecoder().decode(JSONValue.self, from: encoded)
        #expect(object["lockedUse"] == nil, "absent feature must not add a key")
        #expect(try JSONDecoder().decode(SystemStatusReport.self, from: encoded).lockedUse == nil)

        let withLockedUse = SystemStatusReport(sessionState: .active, permissions: report.permissions,
                                               lockedUse: LockedUseStatus(installed: true, enabled: false, pluginRegistered: true))
        let decoded = try JSONDecoder().decode(SystemStatusReport.self, from: JSONEncoder().encode(withLockedUse))
        #expect(decoded.lockedUse == withLockedUse.lockedUse)
    }

    @Test func desktopCatalogIsStillExactlySixTools() throws {
        let tools = CompactCatalog.tools(for: .desktop)
        #expect(tools.map(\.name) == ["observe", "act", "manage", "status", "verify_state", "wait_for_user"])
        #expect(tools.first { $0.name == "status" }?.inputSchema["properties"]?.objectValue?.isEmpty ?? true)
        guard let python = ProcessInfo.processInfo.environment["MCL_TIKTOKEN_PYTHON"] else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let catalog = String(decoding: try encoder.encode(tools), as: UTF8.self)
        func count(_ value: String) throws -> Int {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = ["-B", "-c", "import sys, tiktoken; print(len(tiktoken.get_encoding('o200k_base').encode_ordinary(sys.argv[1])))", value]
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return try #require(Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let catalogCount = try count(catalog)
        for tool in CompactCatalog.inboxVariants {
            let optional = CompactCatalog.availableTools(for: .desktop, inboxTool: tool)
            let withInbox = String(decoding: try encoder.encode(optional), as: UTF8.self)
            let extra = try count(withInbox) - catalogCount
            print("\(tool.description): +\(extra) o200k_base tokens")
            let write = tool.inputSchema["properties"]?["approved"] != nil
            #expect(extra <= (write ? 175 : 100))
        }
        let catalogWithInstructionsCount = try count(catalog + "\n" + CompactCatalog.instructions)
        print("desktop catalog: \(catalogCount) o200k_base tokens; with instructions: \(catalogWithInstructionsCount)")
        #expect(catalogCount <= 999, "desktop catalog is \(catalogCount) o200k_base tokens")
        #expect(catalogWithInstructionsCount <= 1_199, "desktop catalog plus instructions is \(catalogWithInstructionsCount) o200k_base tokens")
    }
}

@Suite("Desktop observer locked-session hook") struct LockedSessionHookTests {
    private final class Session: Sendable {
        let locked = Mutex(true)
        let calls = Mutex(0)
    }

    private struct OneWindow: DesktopObservationBackend {
        func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor] {
            [.init(handle: "w", windowID: 7, process: .init(pid: 4242, startTimeMicros: 1, bundleID: "com.apple.TextEdit"),
                   title: "Doc", bounds: .init(x: 0, y: 0, width: 100, height: 100), documentID: "doc")]
        }
        func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> SemanticSnapshot? { nil }
        func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
            throw MCLError(code: .internalError, message: "unused")
        }
    }

    private func service(_ session: Session, handler: (@Sendable (SessionContext) async throws -> Bool)?) -> DesktopObserverService {
        DesktopObserverService(context: SessionContext(clientID: "c", laneID: "desktop", laneKind: .desktop, generation: 1),
            projector: SemanticEngine(),
            oracle: SessionOracle { .init(locked: session.locked.withLock { $0 }, onConsole: true, loginDone: true) },
            permissions: PermissionProbe { .init(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) },
            backend: OneWindow(), lockedSessionHandler: handler)
    }

    private func code(_ body: () async throws -> Void) async -> MCLErrorCode? {
        do { try await body(); return nil } catch let error as MCLError { return error.code } catch { return .internalError }
    }

    @Test func withoutHandlerLockedSessionsAreRefusedAsBefore() async {
        let session = Session()
        let observer = service(session, handler: nil)
        #expect(await code { _ = try await observer.listWindows(appBundleID: nil) } == .sessionLocked)
        session.locked.withLock { $0 = false }
        #expect(await code { _ = try await observer.listWindows(appBundleID: nil) } == nil)
    }

    @Test func handlerThatDeclinesOrDoesNotUnlockStillThrowsSessionLocked() async {
        for (result, unlocks) in [(false, false), (true, false), (false, true)] {
            let session = Session()
            let observer = service(session) { _ in
                session.calls.withLock { $0 += 1 }
                if unlocks { session.locked.withLock { $0 = false } }
                return result
            }
            #expect(await code { _ = try await observer.listWindows(appBundleID: nil) } == .sessionLocked)
            #expect(await code { _ = try await observer.observeWindow(windowHandle: "w", context: SessionContext(clientID: "c", laneID: "desktop", laneKind: .desktop, generation: 1)) } != nil)
            #expect(session.calls.withLock { $0 } >= 1)
        }
    }

    @Test func handlerThatPreparesAnActiveSessionContinues() async throws {
        let session = Session()
        let observer = service(session) { context in
            #expect(context.laneKind == .desktop && context.clientID == "c")
            session.calls.withLock { $0 += 1 }
            session.locked.withLock { $0 = false }
            return true
        }
        let windows = try await observer.listWindows(appBundleID: nil)
        #expect(windows.count == 1)
        #expect(session.calls.withLock { $0 } == 1)
        _ = try await observer.listWindows(appBundleID: nil)
        #expect(session.calls.withLock { $0 } == 1, "active sessions never consult the hook")
    }

    @Test func handlerErrorsFailClosed() async {
        let session = Session()
        let observer = service(session) { _ in throw MCLError(code: .internalError, message: "boom") }
        #expect(await code { _ = try await observer.listWindows(appBundleID: nil) } == .sessionLocked)
    }
}

private final class LockedUseTestMarker: NSObject {}

private func selfTestReport() throws -> JSONValue {
    let manager = FileManager.default
    var broker: URL?
    for root in [Bundle(for: LockedUseTestMarker.self).bundleURL, Bundle.main.bundleURL, URL(fileURLWithPath: CommandLine.arguments[0])] {
        var directory = root.standardizedFileURL
        for _ in 0..<7 where broker == nil {
            let candidate = directory.appendingPathComponent("MacControlLanes")
            if manager.isExecutableFile(atPath: candidate.path) { broker = candidate }
            directory.deleteLastPathComponent()
        }
    }
    let process = Process(), output = Pipe()
    process.executableURL = try #require(broker, "Build the MacControlLanes product before running its black-box tests")
    process.arguments = ["--self-test"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    if finished.wait(timeout: .now() + 20) == .timedOut {
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        throw CocoaError(.executableRuntimeMismatch)
    }
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    #expect(process.terminationStatus == 0)
    return try JSONDecoder().decode(JSONValue.self, from: data)
}
