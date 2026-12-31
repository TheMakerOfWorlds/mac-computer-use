import AppKit
import Carbon
import CryptoKit
import MCLContracts
import MCLProtocol

// Only fixed AppleScript is compiled. User data travels as Apple event descriptors,
// never as source code, command-line arguments, or a shell command.
struct InboxSend {
    let op: String
    let to: String
    let body: String
    let from: String
    let subject: String
    let files: [String]

    init(_ args: [String: JSONValue]) throws {
        try SchemaValidator.validate(name: "inbox", arguments: args, lane: .desktop)
        guard let op = args["op"]?.stringValue, ["email", "sms", "imessage"].contains(op),
              args["approved"] == .bool(true), let to = args["to"]?.stringValue,
              let body = args["body"]?.stringValue else { throw BrokerState.denied }
        self.op = op
        self.to = to
        self.body = body
        from = args["from"]?.stringValue ?? ""
        subject = args["subject"]?.stringValue ?? ""
        files = args["files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        func email(_ value: String) -> Bool {
            value.wholeMatch(of: /[A-Za-z0-9_+.%'-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/) != nil
        }
        let phone = to.wholeMatch(of: /\+?[0-9]{5,15}/) != nil
        guard (op != "email" && phone) || (op != "sms" && email(to)),
              from.isEmpty || email(from) else {
            throw MCLError(code: .invalidRequest, message: "Use one email address or a phone number with country code.")
        }
        var total = 0
        guard Set(files).count == files.count else {
            throw MCLError(code: .invalidRequest, message: "Duplicate attachments.")
        }
        for path in files {
            let url = URL(fileURLWithPath: path)
            guard url.standardizedFileURL.path == path,
                  let metadata = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  metadata.isRegularFile == true, metadata.isSymbolicLink == false,
                  let size = metadata.fileSize, size <= 20 * 1024 * 1024 - total,
                  FileManager.default.isReadableFile(atPath: path) else {
                throw MCLError(code: .invalidRequest, message: "Use readable local files, up to 20 MiB total. No links or folders.")
            }
            total += size
        }
    }

    static let messagesScript = """
    on submit(channel, destination, payload, senderAddress, subjectLine, filePaths)
        tell application id "com.apple.MobileSMS"
            if channel is "sms" then
                set targetAccount to first account whose service type is SMS and enabled is true
            else
                set targetAccount to first account whose service type is iMessage and enabled is true
            end if
            set targetPerson to participant destination of targetAccount
            send payload to targetPerson
        end tell
        return true
    end submit
    """

    static let mailScript = """
    on submit(channel, destination, payload, senderAddress, subjectLine, filePaths)
        set fileAliases to {}
        repeat with p in filePaths
            set end of fileAliases to (POSIX file (contents of p)) as alias
        end repeat
        tell application id "com.apple.mail"
            set letter to make new outgoing message with properties {visible:false, subject:subjectLine, content:payload}
            tell letter
                if senderAddress is not "" then
                    set sender to senderAddress
                    set actualSender to sender as text
                    if actualSender is not senderAddress and actualSender does not end with ("<" & senderAddress & ">") then error "Sender mismatch"
                end if
                make new to recipient at end of to recipients with properties {address:destination}
                repeat with f in fileAliases
                    set attachmentFile to contents of f
                    tell content to make new attachment with properties {file name:attachmentFile} at after last paragraph
                end repeat
                if (count of to recipients) is not 1 or (count of cc recipients) is not 0 or (count of bcc recipients) is not 0 then error "Recipient mismatch"
                if (address of first to recipient) is not destination then error "Recipient mismatch"
                if (count of attachments of content) is not (count of fileAliases) then error "Attachment mismatch"
            end tell
            return send letter
        end tell
    end submit
    """

    @MainActor func execute() -> MCPCallResult {
        let script = op == "email" ? Self.mailScript : Self.messagesScript
        guard let handler = NSAppleScript(source: script) else { return .text("Automation unavailable.", isError: true) }
        return invoke(handler)
    }

    @MainActor func invoke(_ handler: NSAppleScript) -> MCPCallResult {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "submit"), forKeyword: AEKeyword(keyASSubroutineName))
        let params = NSAppleEventDescriptor.list(), attachments = NSAppleEventDescriptor.list()
        for value in [op, to, body, from, subject] {
            params.insert(NSAppleEventDescriptor(string: value), at: 0)
        }
        for file in files { attachments.insert(NSAppleEventDescriptor(string: file), at: 0) }
        params.insert(attachments, at: 0)
        event.setParam(params, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = handler.executeAppleEvent(event, error: &error)
        if error?[NSAppleScript.errorNumber] as? Int == -1743 {
            return .text("Automation denied. Check Privacy & Security → Automation.", isError: true)
        }
        guard error == nil, result.booleanValue else {
            return .text("Send unconfirmed. Check Sent and Drafts before retrying.", isError: true)
        }
        return .text(op == "email" ? "Submitted to Mail." : "Submitted to Messages.")
    }
}

@MainActor final class InboxSender {
    private var recent: [SHA256.Digest: TimeInterval] = [:]

    func submit(_ args: [String: JSONValue], authorized: () -> Bool,
                deliver: (InboxSend) -> MCPCallResult = { $0.execute() }) throws -> MCPCallResult {
        guard !Task.isCancelled, authorized() else { throw BrokerState.denied }
        let send = try InboxSend(args)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let key = SHA256.hash(data: try encoder.encode(args))
        let now = ProcessInfo.processInfo.systemUptime
        recent = recent.filter { now - $0.value < 60 }
        guard recent[key] == nil else {
            return .text("Duplicate blocked for 60 seconds. Check the previous send.", isError: true)
        }
        guard !Task.isCancelled, authorized() else { throw BrokerState.denied }
        recent[key] = now
        return deliver(send)
    }
}
