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

    static func isSend(_ args: [String: JSONValue]) -> Bool {
        ["email", "sms", "imessage"].contains(args["op"]?.stringValue)
    }

    /// The request with every attachment named by its real path.
    let arguments: [String: JSONValue]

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
        let named = args["files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        func email(_ value: String) -> Bool {
            value.wholeMatch(of: /[A-Za-z0-9_+.%'-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/) != nil
        }
        let phone = to.wholeMatch(of: /\+[1-9][0-9]{6,14}/) != nil
        guard (op != "email" && phone) || (op != "sms" && email(to)),
              from.isEmpty || email(from) else {
            throw MCLError(code: .invalidRequest, message: "Use one email address or a phone number with + and country code.")
        }
        // The Messages and Mail stores have their own switches. Sending must not be a way around them.
        let home = Self.realPath(NSHomeDirectory()) ?? NSHomeDirectory()
        var total = 0, resolved: [String] = []
        for path in named {
            guard URL(fileURLWithPath: path).standardizedFileURL.path == path || path.hasPrefix("/private/"),
                  let real = Self.realPath(path), !resolved.contains(real),
                  !Self.isMessageStore(real, home: home),
                  let link = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isSymbolicLinkKey]), link.isSymbolicLink == false,
                  let metadata = try? URL(fileURLWithPath: real).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  metadata.isRegularFile == true, let size = metadata.fileSize, size <= 20 * 1024 * 1024 - total,
                  FileManager.default.isReadableFile(atPath: real) else {
                throw MCLError(code: .invalidRequest, message: "Use different readable local files, up to 20 MiB total. No links, folders, or Messages and Mail data.")
            }
            total += size
            resolved.append(real)
        }
        files = resolved
        var arguments = args
        if !resolved.isEmpty { arguments["files"] = .array(resolved.map(JSONValue.string)) }
        self.arguments = arguments
    }

    static func isMessageStore(_ real: String, home: String) -> Bool {
        ["Messages", "Mail"].contains { (real + "/").lowercased().hasPrefix("\(home)/Library/\($0)/".lowercased()) }
    }

    private static func realPath(_ path: String) -> String? {
        guard let value = realpath(path, nil) else { return nil }
        defer { free(value) }
        return String(cString: value)
    }

    // Two steps, so access is checked again after any macOS prompt and right before the send.
    static let messagesScript = """
    property targetPerson : missing value
    on prepare(channel, destination, payload, senderAddress, subjectLine, filePaths)
        with timeout of 60 seconds
            tell application id "com.apple.MobileSMS"
                if channel is "sms" then
                    set targetAccount to first account whose service type is SMS and enabled is true
                else
                    set targetAccount to first account whose service type is iMessage and enabled is true
                end if
                set targetPerson to participant destination of targetAccount
            end tell
        end timeout
        return true
    end prepare

    on submit(channel, destination, payload, senderAddress, subjectLine, filePaths)
        with timeout of 40 seconds
            tell application id "com.apple.MobileSMS" to send payload to targetPerson
        end timeout
        return true
    end submit
    """

    static let mailScript = """
    property letter : missing value
    on prepare(channel, destination, payload, senderAddress, subjectLine, filePaths)
        set fileAliases to {}
        repeat with p in filePaths
            set end of fileAliases to (POSIX file (contents of p)) as alias
        end repeat
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                set letter to make new outgoing message with properties {visible:false, subject:subjectLine, content:payload}
                tell letter
                    if senderAddress is not "" then set sender to senderAddress
                    make new to recipient at end of to recipients with properties {address:destination}
                    repeat with f in fileAliases
                        set attachmentFile to contents of f
                        tell content to make new attachment with properties {file name:attachmentFile} at after last paragraph
                    end repeat
                    if (count of to recipients) is not 1 or (count of cc recipients) is not 0 or (count of bcc recipients) is not 0 then error "Recipient mismatch"
                    if (address of first to recipient) is not destination then error "Recipient mismatch"
                    if (count of attachments of content) is not (count of fileAliases) then error "Attachment mismatch"
                    if senderAddress is not "" then
                        set actualSender to sender as text
                        if actualSender is not senderAddress and actualSender does not end with ("<" & senderAddress & ">") then error "Sender mismatch"
                    end if
                end tell
            end tell
        end timeout
        return true
    end prepare

    on submit(channel, destination, payload, senderAddress, subjectLine, filePaths)
        with timeout of 40 seconds
            tell application id "com.apple.mail" to return send letter
        end timeout
    end submit
    """

    // Called only in the disposable child started by InboxTask.
    @MainActor func script() -> NSAppleScript? {
        NSAppleScript(source: op == "email" ? Self.mailScript : Self.messagesScript)
    }

    /// Returns a failure, or nil when the message is ready to submit.
    @MainActor func prepare(_ script: NSAppleScript) -> MCPCallResult? {
        switch call("prepare", script) {
        case .accepted: nil
        case .denied: .text("Not sent. Automation denied. Check Privacy & Security → Automation.", isError: true)
        case .failed: .text("Not sent. \(op == "email" ? "Mail" : "Messages") could not prepare it. Check the account, address and files.\(op == "email" ? " A draft may remain." : "")", isError: true)
        }
    }

    @MainActor func submit(_ script: NSAppleScript) -> MCPCallResult {
        guard call("submit", script) == .accepted else { return Self.unconfirmed }
        return .text(op == "email" ? "Submitted to Mail." : "Submitted to Messages.")
    }

    static let unconfirmed = MCPCallResult.text("Send unconfirmed. Check Sent and Drafts before retrying.", isError: true)

    enum CallResult { case accepted, denied, failed }

    @MainActor func call(_ name: String, _ script: NSAppleScript) -> CallResult {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: name), forKeyword: AEKeyword(keyASSubroutineName))
        let params = NSAppleEventDescriptor.list(), attachments = NSAppleEventDescriptor.list()
        for value in [op, to, body, from, subject] {
            params.insert(NSAppleEventDescriptor(string: value), at: 0)
        }
        for file in files { attachments.insert(NSAppleEventDescriptor(string: file), at: 0) }
        params.insert(attachments, at: 0)
        event.setParam(params, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        if error?[NSAppleScript.errorNumber] as? Int == -1743 { return .denied }
        return error == nil && result.booleanValue ? .accepted : .failed
    }
}

@MainActor final class InboxSender {
    typealias Deliver = @MainActor ([String: JSONValue], @escaping @Sendable () -> Bool) async -> InboxTask.Outcome
    /// Infinite while a send is running, then the time it ended.
    private var recent: [SHA256.Digest: TimeInterval] = [:]

    func submit(_ args: [String: JSONValue],
                deliver: Deliver = { await InboxTask.run(.init(send: $0), prepare: 75, authorized: $1) },
                authorized: @escaping @Sendable () -> Bool) async throws -> MCPCallResult {
        guard !Task.isCancelled, authorized() else { throw BrokerState.denied }
        // File checks can stall on a slow volume, so they stay off the main actor.
        let args = try await Task.detached { try InboxSend(args).arguments }.value
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let key = SHA256.hash(data: try encoder.encode(args))
        let now = ProcessInfo.processInfo.systemUptime
        recent = recent.filter { now - $0.value < 60 }
        guard recent[key] == nil else {
            return .text("Duplicate blocked for 60 seconds. Check the previous send.", isError: true)
        }
        recent[key] = .infinity
        switch await deliver(args, authorized) {
        case .done(let result):
            recent[key] = ProcessInfo.processInfo.systemUptime
            return result
        case .uncertain:
            recent[key] = ProcessInfo.processInfo.systemUptime
            return InboxSend.unconfirmed
        case .failed(let result):
            recent[key] = nil
            return result
        }
    }
}
