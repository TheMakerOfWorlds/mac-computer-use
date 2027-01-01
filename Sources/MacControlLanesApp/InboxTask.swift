import Darwin
import Foundation
import MCLContracts
import Synchronization

/// Runs one Mail/Messages automation or one document preview in a disposable child of this app.
/// A macOS prompt, an unresponsive app or a hostile file then cannot stall desktop control.
enum InboxTask {
    static let flag = "--inbox-task"

    struct Job: Codable, Sendable {
        var send: [String: JSONValue]?
        var document: JSONValue?
        var fields: [String: JSONValue]?
    }

    struct Reply: Codable {
        enum Stage: String, Codable { case ready, failed, done }
        let stage: Stage
        var result: MCPCallResult?
    }

    enum Outcome: Equatable, Sendable {
        case done(MCPCallResult)
        /// Ended before submission, so nothing was sent.
        case failed(MCPCallResult)
        /// Submission was released and no answer came back.
        case uncertain
    }

    /// Cancelling and submitting settle here exactly once, so a cancelled send is never released.
    private final class Gate: Sendable {
        private let state = Atomic(0) // 0 pending, 1 cancelled, 2 released
        var cancelled: Bool { state.load(ordering: .sequentiallyConsistent) == 1 }
        func cancel() { _ = state.compareExchange(expected: 0, desired: 1, ordering: .sequentiallyConsistent) }
        func release() -> Bool { state.compareExchange(expected: 0, desired: 2, ordering: .sequentiallyConsistent).exchanged }
    }

    /// False once the requesting client has gone away entirely. A client that only finished writing still counts.
    @TaskLocal static var clientConnected: @Sendable () -> Bool = { true }

    // MARK: Broker side

    static func run(_ job: Job, executable: URL? = Bundle.main.executableURL, arguments: [String] = [flag],
                    prepare: TimeInterval, finish: TimeInterval = 45,
                    authorized: @escaping @Sendable () -> Bool) async -> Outcome {
        let gate = Gate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: supervise(job, executable, arguments, prepare, finish, gate, authorized))
                }
            }
        } onCancel: { gate.cancel() }
    }

    private static func supervise(_ job: Job, _ executable: URL?, _ arguments: [String], _ prepare: TimeInterval,
                                  _ finish: TimeInterval, _ gate: Gate, _ authorized: () -> Bool) -> Outcome {
        func stopped(_ reason: String) -> Outcome { .failed(.text(reason, isError: true)) }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading.fileDescriptor
        guard var payload = try? JSONEncoder().encode(job), fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              (try? process.run()) != nil else { return stopped("Inbox helper unavailable.") }
        payload.append(10)
        let sent = DispatchSemaphore(value: 0)
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            sent.wait()
            try? writer.close()
            try? output.fileHandleForReading.close()
        }
        // A child that stops reading must not block this loop. Killing it ends the write.
        DispatchQueue.global(qos: .userInitiated).async { [payload] in
            try? writer.write(contentsOf: payload)
            sent.signal()
        }

        func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
        let withdrawn = "Stopped. Access changed, the client left or the request was cancelled."
        let late = job.document == nil ? "Not sent. Timed out. Check for a macOS Automation prompt, then try again."
            : "This attachment took too long to preview."
        var deadline = now() + prepare, released = false
        var frame = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            // Until release, turning a switch off, locking the screen or cancelling ends the work.
            guard released || (authorized() && !gate.cancelled) else { return stopped(withdrawn) }
            let remaining = deadline - now()
            guard remaining > 0 else {
                return released ? .uncertain : stopped(late)
            }
            var descriptor = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining, 0.2) * 1000) + 1)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            let count = Darwin.read(reader, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0, frame.count + count <= 4 * 1024 * 1024 else {
                return released ? .uncertain : stopped("Inbox helper stopped early.")
            }
            // Look only at new bytes. Pipes can be tiny, and a preview can be megabytes.
            let newline = buffer[..<count].firstIndex(of: 10).map { frame.count + $0 }
            frame.append(contentsOf: buffer.prefix(count))
            guard let end = newline else { continue }
            guard let reply = try? JSONDecoder().decode(Reply.self, from: frame[..<end]) else {
                return released ? .uncertain : stopped("Inbox helper stopped early.")
            }
            frame = Data(frame[(end + 1)...])
            switch (reply.stage, reply.result) {
            case (.done, let result?): return .done(result)
            case (.failed, let result?) where !released: return .failed(result)
            case (.ready, _) where !released:
                guard authorized() else { return stopped(withdrawn) }
                guard now() < deadline else { return stopped(late) }
                guard gate.release() else { return stopped(withdrawn) }
                released = true
                deadline = now() + finish
                guard (try? writer.write(contentsOf: Data("go\n".utf8))) != nil else { return .uncertain }
            default: return released ? .uncertain : stopped("Inbox helper stopped early.")
            }
        }
    }

    // MARK: Child side

    /// The signed app may hold Automation and Full Disk Access. Only its own broker may use this mode,
    /// so other programs cannot borrow those grants by launching the app with this flag.
    private static func startedByThisApp() -> Bool {
        func path(_ pid: pid_t) -> String? {
            var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let size = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            return size > 0 ? String(decoding: buffer.prefix(Int(size)), as: UTF8.self) : nil
        }
        guard let own = path(getpid()) else { return false }
        return path(getppid()) == own
    }

    @MainActor static func serve() -> Never {
        guard startedByThisApp() else {
            FileHandle.standardError.write(Data("Internal mode.\n".utf8))
            exit(EX_NOPERM)
        }
        // Keep framework output away from the reply stream, and never outlive a broker that died.
        let out = FileHandle(fileDescriptor: dup(STDOUT_FILENO)), null = open("/dev/null", O_WRONLY)
        dup2(null, STDOUT_FILENO)
        alarm(180)
        func reply(_ stage: Reply.Stage, _ result: MCPCallResult? = nil) {
            guard var data = try? JSONEncoder().encode(Reply(stage: stage, result: result)) else { exit(EXIT_FAILURE) }
            data.append(10)
            try? out.write(contentsOf: data)
        }
        guard let line = readLine(), let job = try? JSONDecoder().decode(Job.self, from: Data(line.utf8)) else { exit(EX_DATAERR) }
        if let document = job.document, let fields = job.fields {
            let result = try? InboxAttachment.render(document, fields: fields)
            reply(.done, result ?? .text("Cannot decode attachment.", isError: true))
        } else if let arguments = job.send {
            guard LocalInbox.writable, let send = try? InboxSend(arguments),
                  let source = try? InboxSource.source(for: send.op), source.enabled, let script = send.script() else {
                reply(.failed, .text("Sending is unavailable.", isError: true))
                exit(EXIT_SUCCESS)
            }
            if let failure = send.prepare(script) {
                reply(.failed, failure)
                exit(EXIT_SUCCESS)
            }
            reply(.ready)
            // End of input means the broker withdrew the request or died. Leave without sending.
            guard readLine() == "go" else { exit(EXIT_SUCCESS) }
            reply(.done, send.submit(script))
        }
        exit(EXIT_SUCCESS)
    }
}
