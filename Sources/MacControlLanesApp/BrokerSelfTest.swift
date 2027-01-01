import CryptoKit
import Darwin
import Foundation
import MCLContracts

@MainActor enum BrokerSelfTest {
    static func run(identity: BrokerIdentity) async throws -> [String: JSONValue] {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appendingPathComponent("mcl-self-test-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("runtime", isDirectory: true)
        let sentinel = SentinelExecutor()
        let base = BrokerDependencies.standalone {
            SystemStatusReport(sessionState: .unknown, permissions: PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown))
        }
        let dependencies = BrokerDependencies(observer: base.observer, input: base.input, browser: base.browser,
                                              vm: base.vm, router: base.router, toolExecutor: sentinel)
        // A one-pixel GIF, decoded by this executable's disposable helper.
        let pixel = JSONValue.object(["format": .string("image"), "data": .string("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")])
        let preview = await InboxTask.run(.init(document: pixel, fields: ["op": .string("files"), "part": .int(1)]), prepare: 20) { true }
        guard case .done(let picture) = preview else { throw MCLError(code: .internalError, message: "Self-test failed: inbox_helper") }
        try check(!picture.isError && picture.content.count == 2, "inbox_helper")
        let forged = SessionContext(clientID: "untrusted", laneID: "remote:invalid", laneKind: .remote)
        var revokedToken = ""
        do {
            let runtime = try BrokerRuntime(directory: directory, role: .host, dependencies: dependencies)
            let state = runtime.state
            try check(mode(directory) == 0o700, "runtime_directory")
            let file = directory.appendingPathComponent(PairingStore.filename)
            let credential = try state.approveClient()
            revokedToken = credential.token
            let data = try Data(contentsOf: file)
            let expectedHash = SHA256.hash(data: Data(credential.token.utf8)).map { String(format: "%02x", $0) }.joined()
            let ledger = try JSONDecoder().decode(PairingLedger.self, from: data)
            try check(mode(file) == 0o600 && ledger.clients[expectedHash] == credential.id &&
                      !String(decoding: data, as: UTF8.self).contains(credential.token), "token_storage")
            try check(denied { _ = try runtime.connect(token: PairingStore.newToken()) }, "wrong_token")
            let connection = try runtime.connect(token: credential.token)
            let verified = try runtime.acceptVerifiedClient(id: credential.id, lane: .desktop, laneID: "desktop", surface: .compact)
            let optedOut = try runtime.connect(token: credential.token, allowClipboard: false)
            let background = try runtime.connect(token: credential.token, allowForeground: false)
            for (peer, expected) in [(connection, true), (verified, true), (optedOut, false), (background, true)] {
                _ = await peer.listTools(context: forged)
                try check(await sentinel.listedClipboard == expected, "host_clipboard_policy")
            }
            for peer in [verified, optedOut, background] { await peer.close() }
            try check(state.authenticate(clientID: credential.id.uuidString, token: credential.token) &&
                      !state.authenticate(clientID: UUID().uuidString, token: credential.token), "bound_handshake")
            try check(state.snapshot().activeSessions == 1 && state.snapshot().pairedClients == 1, "session_count")
            try state.setPaused(true)
            let blocked = await connection.callTool(name: "act", arguments: [:], context: forged)
            try check(isUnauthorized(blocked) && state.snapshot().isPaused, "pause_gate")
            try check(!state.authenticate(clientID: credential.id.uuidString, token: credential.token), "paused_handshake")
            try check(denied { _ = try runtime.connect(token: credential.token) }, "paused_connect")
            try check(denied { _ = try state.approveClient() }, "paused_pairing")
            let callsWhilePaused = await sentinel.callCount
            try check(callsWhilePaused == 0, "no_dispatch")
            try state.setPaused(false)
            let allowed = await connection.callTool(name: "act", arguments: [:], context: forged)
            try check(!allowed.isError && allowed.structuredContent == .string(credential.id.uuidString), "resume_gate")
            let another = try state.approveClient()
            let second = try runtime.connect(token: another.token)
            try state.revoke(credential.id)
            try check(denied { _ = try runtime.connect(token: credential.token) }, "individual_revocation")
            try check(isUnauthorized(await connection.callTool(name: "observe", arguments: [:], context: forged)), "revoked_session")
            try check(state.snapshot().activeSessions == 1 && state.snapshot().pairedClients == 1, "isolated_revocation")
            try state.revoke()
            for _ in 0...BrokerState.activityLimit { _ = await second.listTools(context: forged) }
            try check(isUnauthorized(await second.callTool(name: "act", arguments: [:], context: forged)), "revoke_all")
            try check(state.snapshot().recentActivity.count == BrokerState.activityLimit, "bounded_activity")
            try check(state.snapshot().activeSessions == 0 && state.snapshot().pairedClients == 0, "cleared")
            try state.setPaused(true)
        }
        do {
            let runtime = try BrokerRuntime(directory: directory, role: .guest, dependencies: dependencies)
            try check(runtime.state.snapshot().isPaused && runtime.state.snapshot().pairedClients == 0, "persistent_pause_and_revoke")
            try runtime.state.setPaused(false)
            try check(denied { _ = try runtime.connect(token: revokedToken) }, "persistent_revocation")
            let token = try runtime.state.approveClient().token
            try check(denied { _ = try runtime.connect(token: token, lane: .vm, laneID: "vm:not-local") }, "guest_lane")
            let hostKey = Data(repeating: 1, count: 32)
            let service = GuestService { port, open in
                guard port == 5120 else { throw failure("guest_port") }
                let connection = try await open(hostKey)
                let tools = await connection.listTools(context: forged)
                guard await sentinel.listedClipboard == true else { throw failure("guest_clipboard_policy") }
                let result = await connection.callTool(name: "remote", arguments: [:], context: forged)
                guard tools.map(\.name) == ["observe"], isUnauthorized(result) else { throw failure("guest_tools") }
                await connection.close()
            }
            try await service.run(port: 5120, runtime: runtime)
            try check(runtime.state.snapshot().activeSessions == 0, "disconnected")
            try runtime.state.revoke()
            try check(denied { _ = try runtime.acceptVerifiedGuestHost(publicKey: hostKey) }, "revoked_guest_host")
            try check(await sentinel.callCount == 1, "guest_did_not_forward")
        }
        let alias = scratch.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: directory)
        try check((try? PairingStore(directory: alias)) == nil, "symlink_rejected")
        let file = directory.appendingPathComponent(PairingStore.filename)
        guard chmod(file.path, 0o644) == 0 else { throw failure("fixture_permissions") }
        try check((try? BrokerRuntime(directory: directory, role: .host, dependencies: dependencies)) == nil, "unsafe_file_rejected")
        var checks = ["bundleIdentity", "directory0700", "file0600", "sha256Only", "pauseResume", "revocation",
                      "durableRevocation", "guestIsolation", "boundedActivity", "unsafeStorageRejected", "hostClipboardPolicy"]
        var report: [String: JSONValue] = [:]
        let lockedUse = try await LockedUseSelfTest.run(directory: scratch.appendingPathComponent("locked-use-runtime", isDirectory: true))
        try check(lockedUse.values.allSatisfy { $0 == .bool(true) }, "locked_use")
        report["lockedUse"] = .object(lockedUse)
        checks += ["lockedUseDefaultOff", "lockedUseFailsClosed"]
        #if MCL_INTEGRATED_TRANSPORTS
        report["integratedSocket"] = .object(try await IntegratedSocketSelfTest.run())
        checks += ["encryptedGuestMCP", "pairedHostMCP", "integratedSocket"]
        #endif
        return report.merging(["ok": .bool(true), "component": .string("MacControlLanesApp"),
                "bundleMode": .string(identity.packaged ? "app" : "swiftpm"), "bundleID": .string(identity.bundleID),
                "contractVersion": .string(MCLConstants.contractVersion), "checks": .array(checks.map { .string($0) })]) { _, new in new }
    }

    private static func mode(_ url: URL) -> mode_t {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 ? metadata.st_mode & 0o7777 : 0
    }

    private static func denied(_ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch let error as MCLError { return error.code == .unauthorized } catch { return false }
    }

    private nonisolated static func isUnauthorized(_ result: MCPCallResult) -> Bool {
        result.isError && result.structuredContent?["error"] == .string(MCLErrorCode.unauthorized.rawValue)
    }

    private nonisolated static func failure(_ check: String) -> MCLError {
        MCLError(code: .internalError, message: "Self-test failed: \(check)")
    }
    private static func check(_ passed: Bool, _ name: String) throws { if !passed { throw failure(name) } }
}

private actor SentinelExecutor: MCPToolExecutorProtocol {
    private(set) var callCount = 0
    private(set) var listedClipboard: Bool?
    func listTools(context: SessionContext) -> [MCPToolDefinition] {
        listedClipboard = context.allowClipboard
        return ["observe", "remote"].map { MCPToolDefinition(name: $0, description: "", inputSchema: .object([:])) }
    }
    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) -> MCPCallResult {
        callCount += 1
        return .text("ok", structured: .string(context.clientID))
    }
}
