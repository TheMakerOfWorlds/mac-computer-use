import AppKit
import Foundation
import MCLContracts
import MCLProtocol
import PDFKit
import Testing
@testable import MacControlLanesApp

@MainActor private final class PausingExecutor: MCPToolExecutorProtocol {
    var pause: () -> Void = {}
    func listTools(context: SessionContext) async -> [MCPToolDefinition] { [] }
    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        pause()
        return .text("outcome")
    }
}

@Suite("Inbox sending and previews") struct InboxSendTests {
    typealias Fields = [String: JSONValue]
    private let message: Fields = ["op": .string("sms"), "to": .string("+12025550198"),
                                    "body": .string("Test only"), "approved": .bool(true)]

    @MainActor @Test func rejectsUnapprovedAndDuplicateSends() async throws {
        @MainActor final class Fake { var calls = 0, outcome = InboxTask.Outcome.failed(.text("not sent", isError: true)) }
        let state = Fake()
        let sender = InboxSender()
        let fake: InboxSender.Deliver = { _, _ in
            state.calls += 1
            // An identical request during delivery must be refused, however long delivery takes.
            let overlap = try? await sender.submit(self.message, deliver: { _, _ in
                Issue.record("Overlapping request was delivered"); return .uncertain
            }, authorized: { true })
            #expect(overlap?.isError == true)
            return state.outcome
        }
        var request = message
        request.removeValue(forKey: "approved")
        await #expect(throws: MCLError.self) { try await sender.submit(request, deliver: fake, authorized: { true }) }
        request["approved"] = .bool(false)
        await #expect(throws: MCLError.self) { try await sender.submit(request, deliver: fake, authorized: { true }) }
        await #expect(throws: MCLError.self) { try await sender.submit(message, deliver: fake, authorized: { false }) }
        #expect(state.calls == 0)
        // A send that never left may be retried. One that may have left may not.
        #expect(try await sender.submit(message, deliver: fake, authorized: { true }) == .text("not sent", isError: true))
        state.outcome = .uncertain
        #expect(try await sender.submit(message, deliver: fake, authorized: { true }) == InboxSend.unconfirmed)
        #expect(try await sender.submit(message, deliver: fake, authorized: { true }).isError)
        #expect(state.calls == 2)
    }

    @Test func recipientsNeedAnInternationalNumber() throws {
        for bad in ["12345", "2025550198", "+0000000", "+1", "tel:+12025550198"] {
            var fields = message
            fields["to"] = .string(bad)
            #expect(throws: MCLError.self) { try InboxSend(fields) }
        }
        #expect(throws: Never.self) { try InboxSend(message) }
    }

    @Test func attachmentsUseTheRealFileAndNeverMessageStores() throws {
        let home = "/Users/someone"
        for path in ["/Library/Messages", "/Library/Messages/chat.db", "/library/MAIL/V10/x.emlx"] {
            #expect(InboxSend.isMessageStore(home + path, home: home))
        }
        for path in ["/Library/Mailboxes/x", "/Documents/Library/Mail/x", "/Downloads/x.pdf"] {
            #expect(!InboxSend.isMessageStore(home + path, home: home))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("real"), alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.txt"),
                                                   withDestinationURL: folder.appendingPathComponent("a.txt"))
        func files(_ paths: [String]) throws -> [String] {
            try InboxSend(["op": .string("email"), "to": .string("test@example.invalid"), "subject": .string("s"), "body": .string("b"),
                           "approved": .bool(true), "files": .array(paths.map(JSONValue.string))]).files
        }
        let request = try InboxSend(["op": .string("email"), "to": .string("test@example.invalid"), "subject": .string("s"), "body": .string("b"),
                                     "approved": .bool(true), "files": .array([.string(alias.path + "/a.txt")])])
        #expect(request.arguments["files"] == .array(request.files.map(JSONValue.string)))
        #expect(try InboxSend(request.arguments).files == request.files)
        let sent = try files([alias.path + "/a.txt"])
        #expect(sent.count == 1 && sent[0].hasSuffix("/real/a.txt"))
        #expect(throws: MCLError.self) { try files([folder.path + "/link.txt"]) }
        #expect(throws: MCLError.self) { try files([folder.path + "/a.txt", alias.path + "/a.txt"]) }
    }

    private func child(_ script: String, prepare: TimeInterval = 10, finish: TimeInterval = 10, body: String = "x",
                       authorized: @escaping @Sendable () -> Bool = { true }) async -> InboxTask.Outcome {
        await InboxTask.run(.init(send: ["body": .string(body)]), executable: URL(fileURLWithPath: "/bin/sh"),
                            arguments: ["-c", script], prepare: prepare, finish: finish, authorized: authorized)
    }

    @Test func helperIsReleasedOnlyWhileAuthorized() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { for suffix in ["", ".go"] { try? FileManager.default.removeItem(atPath: marker + suffix) } }
        let answer = #"{"stage":"done","result":{"content":[{"type":"text","text":"mock"}],"isError":false}}"#
        let normal = await child("read -r job; echo '{\"stage\":\"ready\"}'; read -r go; [ \"$go\" = go ] && echo '\(answer)'")
        #expect(normal == .done(.text("mock")))
        // Access is withdrawn while the helper prepares, as when someone answers a macOS prompt.
        let revoked = await child("read -r job; touch '\(marker)'; sleep 0.4; echo '{\"stage\":\"ready\"}'; read -r go && touch '\(marker).go'",
                                  authorized: { !FileManager.default.fileExists(atPath: marker) })
        guard case .failed = revoked else { Issue.record("Expected no submission, got \(revoked)"); return }
        try await Task.sleep(for: .milliseconds(600))
        #expect(!FileManager.default.fileExists(atPath: marker + ".go"))
    }

    @MainActor @Test func stuckHelpersEndWithoutBlockingTheMainActor() async throws {
        let started = ProcessInfo.processInfo.systemUptime
        async let preparing = child("read -r job; exec sleep 30", prepare: 0.6)
        async let unread = child("exec sleep 30", prepare: 0.6, body: String(repeating: "x", count: 1 << 20))
        async let submitted = child("read -r job; echo '{\"stage\":\"ready\"}'; read -r go; exec sleep 30", finish: 0.6)
        var ticks = 0
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(20)); ticks += 1 }
        #expect(ticks == 5 && ProcessInfo.processInfo.systemUptime - started < 0.55, "The main actor waited for a helper")
        for outcome in [await preparing, await unread] {
            guard case .failed(let result) = outcome else { Issue.record("Expected a timeout, got \(outcome)"); continue }
            #expect(result.isError)
        }
        #expect(await submitted == .uncertain)
        #expect(ProcessInfo.processInfo.systemUptime - started < 15)
    }

    @Test func cancellingDuringTheLastCheckNeverReleasesASend() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { for suffix in ["", ".go"] { try? FileManager.default.removeItem(atPath: marker + suffix) } }
        let script = "read -r job; touch '\(marker)'; echo '{\"stage\":\"ready\"}'; read -r go && touch '\(marker).go'; sleep 5"
        let task = Task {
            await child(script) {
                // Once the helper is ready, this check is slow enough to be overtaken by the cancellation.
                if FileManager.default.fileExists(atPath: marker) { Thread.sleep(forTimeInterval: 0.5) }
                return true
            }
        }
        while !FileManager.default.fileExists(atPath: marker) { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        guard case .failed = await task.value else { Issue.record("A cancelled send was released"); return }
        #expect(!FileManager.default.fileExists(atPath: marker + ".go"))
    }

    @Test func helpersReleaseTheirPipesAndReadLargeRepliesQuickly() async throws {
        func descriptors() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count }
        let before = try descriptors()
        for _ in 0..<40 {
            guard case .failed = await child("exit 0") else { Issue.record("Expected an early stop"); return }
        }
        #expect(try descriptors() - before < 20) // other tests run alongside this one
        let started = ProcessInfo.processInfo.systemUptime
        let large = await child("read -r job; printf '{\"stage\":\"done\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"'; head -c 3000000 /dev/zero | tr '\\0' x; echo '\"}],\"isError\":false}}'", prepare: 20)
        guard case .done(let result) = large, case .text(let text) = result.content.first else { Issue.record("Large reply lost"); return }
        #expect(text.count == 3_000_000 && ProcessInfo.processInfo.systemUptime - started < 15)
    }

    @MainActor @Test func pausingAfterASendStillReportsItsOutcome() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pauser = PausingExecutor()
        let base = BrokerDependencies.standalone {
            SystemStatusReport(sessionState: .unknown, permissions: PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown))
        }
        let runtime = try BrokerRuntime(directory: root, role: .host, dependencies: BrokerDependencies(observer: base.observer, input: base.input,
            browser: base.browser, vm: base.vm, router: base.router, toolExecutor: pauser))
        let connection = try runtime.connect(token: try runtime.state.approveClient().token)
        pauser.pause = { try? runtime.state.setPaused(true) }
        let context = SessionContext(clientID: "test", laneID: "desktop", laneKind: .desktop)
        #expect(await connection.callTool(name: "inbox", arguments: message, context: context) == .text("outcome"))
        try runtime.state.setPaused(false)
        // Anything read stays hidden once access is gone.
        #expect(await connection.callTool(name: "inbox", arguments: ["op": .string("texts")], context: context).isError)
    }

    @MainActor @Test func passesOnlyDataToMockHandler() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file with spaces.txt")
        try Data("fixture".utf8).write(to: file)
        var fields: Fields = ["op": .string("email"), "to": .string("test@example.invalid"),
            "body": .string("Test \"quoted\"\n💬"), "subject": .string("Fixture"), "approved": .bool(true),
            "files": .array([.string(file.path)])]
        let mail = try InboxSend(fields)
        let mock = try #require(NSAppleScript(source: """
        on prepare(channel, destination, payload, senderAddress, subjectLine, filePaths)
            return (channel is "email" and destination is "test@example.invalid" and subjectLine is "Fixture" and payload contains "💬" and (count of filePaths) is 1 and item 1 of filePaths ends with "file with spaces.txt")
        end prepare
        on submit(channel, destination, payload, senderAddress, subjectLine, filePaths)
            error "stopped"
        end submit
        """))
        #expect(mail.prepare(mock) == nil)
        #expect(mail.submit(mock) == InboxSend.unconfirmed)
        for script in [mail, try InboxSend(message)].map({ $0.script() }) { #expect(script?.compileAndReturnError(nil) == true) }
        fields["files"] = .array([.string(root.path)])
        #expect(throws: MCLError.self) { try InboxSend(fields) }
        fields["files"] = .array([.string("relative.txt")])
        #expect(throws: MCLError.self) { try InboxSend(fields) }
        fields["files"] = nil
        fields["to"] = .string("two@example.invalid,more@example.invalid")
        #expect(throws: MCLError.self) { try InboxSend(fields) }
        fields["to"] = .string("test@example.invalid")
        fields["subject"] = .string("hello\nBcc: another@example.invalid")
        #expect(throws: MCLError.self) { try InboxSend(fields) }
    }

    @Test func attachmentDataIsNotReturnedAsBase64Text() throws {
        let values: Fields = ["op": .string("files"), "part": .int(1)]
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 20,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(image.representation(using: .png, properties: [:]))
        let response = try InboxAttachment.render(.object(["format": .string("image"),
            "data": .string(png.base64EncodedString())]), fields: values)
        #expect(!response.isError)
        guard case .image(_, let mime) = response.content.last else { Issue.record("Missing preview"); return }
        #expect(mime == "image/jpeg")
        let pdf = PDFDocument()
        let page = try #require(PDFPage(image: NSImage(data: png)!))
        pdf.insert(page, at: 0)
        let bytes = try #require(pdf.dataRepresentation())
        let result = try InboxAttachment.render(.object(["format": .string("pdf"),
            "data": .string(bytes.base64EncodedString())]), fields: values)
        #expect(!result.isError && result.content.count == 2)
    }
}
