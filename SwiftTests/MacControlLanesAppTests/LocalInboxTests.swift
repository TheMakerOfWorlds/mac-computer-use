import Foundation
import MCLContracts
import MCLDesktopObserve
import MCLProtocol
import Testing
@testable import MacControlLanesApp

@Suite("Local inbox") struct LocalInboxTests {
    @MainActor @Test func sourceAndSessionGates() async throws {
        // Process-local overrides only. Never enable an installed app or query an archive.
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let previous = defaults.volatileDomain(forName: domain)
        defer { defaults.setVolatileDomain(previous, forName: domain) }
        func configure(_ messages: Bool, _ mail: Bool, write: Bool = false) {
            var options = previous
            options[LocalInbox.writeKey] = write
            options[InboxSource.messages.key] = messages
            options[InboxSource.mail.key] = mail
            defaults.setVolatileDomain(options, forName: domain)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func executor(_ role: BrokerRole, locked: Bool = false) throws -> any MCPToolExecutorProtocol {
            let directory = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let oracle = SessionOracle { SessionEvidence(locked: locked, onConsole: true, loginDone: true) }
            let permissions = PermissionProbe { .init(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown) }
            return try BrokerDependencies.integrated(directory: directory, role: role, oracle: oracle,
                permissions: permissions, vmRoot: directory.appendingPathComponent("vm")).toolExecutor
        }
        let host = try executor(.host)
        let context = SessionContext(clientID: "test", laneID: "desktop", laneKind: .desktop)
        func call(_ op: String, on server: any MCPToolExecutorProtocol) async -> MCPCallResult {
            await server.callTool(name: "inbox", arguments: ["op": .string(op)], context: context)
        }
        configure(false, false)
        #expect(await host.listTools(context: context) == CompactCatalog.desktopTools())
        #expect(await call("help", on: host).isError)
        configure(true, false)
        #expect(await host.listTools(context: context).last == CompactCatalog.messagesInbox)
        #expect(await call("help", on: host) == .text(LocalInbox.help))
        #expect(LocalInbox.help.contains("chats") && !LocalInbox.help.contains("boxes"))
        #expect(await call("mail", on: host).isError)
        let guest = try executor(.guest), locked = try executor(.host, locked: true)
        #expect(await guest.listTools(context: context) == CompactCatalog.desktopTools())
        #expect(await call("help", on: guest).isError)
        #expect(await call("help", on: locked).isError)
        configure(true, false, write: true)
        #expect(await host.listTools(context: context).last == CompactCatalog.writableMessages)
        #expect(LocalInbox.help.contains("approved=true"))
        #expect(await guest.listTools(context: context) == CompactCatalog.desktopTools())
        configure(false, true, write: true)
        #expect(await host.listTools(context: context).last == CompactCatalog.writableMail)
        configure(true, true, write: true)
        #expect(await host.listTools(context: context).last == CompactCatalog.writableInbox)
        configure(false, true)
        #expect(!LocalInbox.writable)
        #expect(await host.listTools(context: context).last == CompactCatalog.mailInbox)
        #expect(await call("texts", on: host).isError)
        #expect(!LocalInbox.help.contains("chats") && LocalInbox.help.contains("boxes"))
        configure(false, false)
        #expect(await call("help", on: host).isError)
    }
}

extension LocalInboxTests {
    @Test func workerReusesInterpreterAndReopensFiles() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = home.appendingPathComponent("Library/Messages")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("packaging/inbox.py")
        let worker = try InboxConnection(script: script, home: home)
        let request: [String: JSONValue] = ["op": .string("text"), "id": .int(1)]
        let missing = try worker.request(request)
        #expect(!missing.ok)
        let db = directory.appendingPathComponent("chat.db")
        let create = Process()
        create.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        create.arguments = [db.path, """
            CREATE TABLE message(text, attributedBody);
            CREATE TABLE chat_message_join(message_id);
            INSERT INTO message VALUES ('first' || char(10) || '💬', NULL);
            INSERT INTO chat_message_join VALUES(1);
            """]
        try create.run()
        create.waitUntilExit()
        #expect(create.terminationStatus == 0)
        let result = try worker.request(request)
        #expect(result.ok, "Fixture failed to open")
        #expect(result.message == "first\n💬")
        let excerpt = try worker.request(["op": .string("text"), "id": .int(1), "q": .string("💬")])
        #expect(excerpt.ok && excerpt.message.contains("match=6"))
        try FileManager.default.removeItem(at: db)
        let removed = try worker.request(request)
        #expect(!removed.ok && worker.isRunning)
    }
}
