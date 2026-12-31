import AppKit
import Foundation
import MCLContracts
import MCLProtocol
import PDFKit
import Testing
@testable import MacControlLanesApp

@Suite("Inbox sending and previews") struct InboxSendTests {
    typealias Fields = [String: JSONValue]
    private let message: Fields = ["op": .string("sms"), "to": .string("+12025550198"),
                                    "body": .string("Test only"), "approved": .bool(true)]

    @MainActor @Test func rejectsUnapprovedAndDuplicateSends() throws {
        var calls = 0
        let sender = InboxSender()
        func fake(_ send: InboxSend) -> MCPCallResult { calls += 1; return .text("mock") }
        var request = message
        request.removeValue(forKey: "approved")
        #expect(throws: MCLError.self) { try sender.submit(request, authorized: { true }, deliver: fake) }
        request["approved"] = .bool(false)
        #expect(throws: MCLError.self) { try sender.submit(request, authorized: { true }, deliver: fake) }
        #expect(throws: MCLError.self) { try sender.submit(message, authorized: { false }, deliver: fake) }
        #expect(calls == 0)
        let response = try sender.submit(message, authorized: { true }, deliver: fake)
        #expect(response == .text("mock"))
        let duplicate = try sender.submit(message, authorized: { true }, deliver: fake)
        #expect(duplicate.isError)
        #expect(calls == 1)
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
        on submit(channel, destination, payload, senderAddress, subjectLine, filePaths)
            return (channel is "email" and destination is "test@example.invalid" and subjectLine is "Fixture" and payload contains "💬" and (count of filePaths) is 1 and item 1 of filePaths ends with "file with spaces.txt")
        end submit
        """))
        #expect(!mail.invoke(mock).isError)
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
