import Darwin
import Foundation
import MCLContracts

public struct MCPStdioServer: Sendable {
    public static let maxFrameBytes = 4 * 1024 * 1024
    public typealias Read = @Sendable () async throws -> Data?
    public typealias Write = @Sendable (Data) async throws -> Void
    public typealias Handler = @Sendable (String, [String: JSONValue], SessionContext) async -> MCPCallResult
    public typealias MethodHandler = @Sendable ([String: JSONValue], SessionContext) async throws -> JSONValue

    private let context: SessionContext
    private let handler: Handler
    private let methods: [String: MethodHandler]
    private let available: @Sendable () async -> [MCPToolDefinition]

    public init(context: SessionContext, executor: any MCPToolExecutorProtocol, methods: [String: MethodHandler] = [:]) {
        self.context = context
        self.methods = methods
        handler = { await executor.callTool(name: $0, arguments: $1, context: $2) }
        available = { await executor.listTools(context: context) }
    }

    public init(context: SessionContext, methods: [String: MethodHandler] = [:], handler: @escaping Handler) {
        self.context = context
        self.methods = methods
        self.handler = handler
        available = { CompactCatalog.tools(for: context.laneKind) }
    }

    public func run(read: Read, write: @escaping Write) async throws {
        guard context.surface == .compact else { throw MCLError(code: .unsupported, message: "Use the compatibility endpoint for this surface.") }
        let offered = await available()
        let names = Set(offered.map(\.name))
        let catalog = CompactCatalog.availableTools(for: context.laneKind, inboxTool: offered.first { $0.name == "inbox" })
        let session = RPCSession(context: context, tools: catalog.filter { names.contains($0.name) },
                                 handler: handler, methods: methods, output: RPCOutput(write: write))
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await consume(read, session: session)
                try await session.finish()
                try Task.checkCancellation()
            } onCancel: { Task { await session.cancel() } }
        } catch {
            await session.cancel(); throw error
        }
    }

    private func consume(_ read: Read, session: RPCSession) async throws {
        var frame = Data(), dropping = false
        while let chunk = try await read() {
            try Task.checkCancellation()
            var start = chunk.startIndex
            while start < chunk.endIndex {
                try Task.checkCancellation()
                let newline = chunk[start...].firstIndex(of: 10), end = newline ?? chunk.endIndex
                if !dropping {
                    if end - start > Self.maxFrameBytes - frame.count {
                        frame = Data(); dropping = true
                        try await session.fault(-32600, "Frame exceeds 4 MiB")
                    } else if frame.isEmpty, newline != nil {
                        try await session.receive(chunk[start..<end]); start = end + 1; continue
                    } else { frame.append(contentsOf: chunk[start..<end]) }
                }
                guard let newline else { break }
                if !dropping { try await session.receive(frame) }
                frame = Data(); dropping = false; start = newline + 1
            }
        }
        if !frame.isEmpty { try await session.fault(-32700, "Unterminated frame") }
    }

    public func run(input: AsyncStream<Data>, write: @escaping Write) async throws {
        let reader = StreamReader(input)
        try await run(read: { await reader.next() }, write: write)
    }

    public func runStdio(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async throws {
        let signal = try StdioWakeup(), reader = DispatchQueue(label: "mcl.stdio.read"), writer = DispatchQueue(label: "mcl.stdio.write")
        try await withTaskCancellationHandler {
            try await run(read: {
                try await offload(reader) {
                    let descriptor = input.fileDescriptor
                    var data = Data(count: 16_384)
                    while true {
                        try signal.wait(descriptor, Int16(POLLIN))
                        let count = data.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                        if count == 0 { return nil }
                        if count > 0 { data.count = count; return data }
                        if errno != EINTR && errno != EAGAIN { throw posixError() }
                    }
                }
            }, write: { bytes in
                do { try await offload(writer) { try signal.write(bytes, to: output.fileDescriptor) } }
                catch { signal.stop(error); throw error }
            })
        } onCancel: { signal.stop(CancellationError()) }
    }
}

private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

private final class StdioWakeup: @unchecked Sendable {
    private let lock = NSLock(), readEnd: Int32, writeEnd: Int32
    private var stopped: Error?

    init() throws {
        var ends = [Int32](repeating: -1, count: 2)
        guard Darwin.pipe(&ends) == 0 else { throw posixError() }
        for descriptor in ends where retryInterrupted({ fcntl(descriptor, F_SETFD, FD_CLOEXEC) }) < 0 {
            let error = posixError(); for end in ends { Darwin.close(end) }; throw error
        }
        readEnd = ends[0]; writeEnd = ends[1]
    }
    func stop(_ error: Error) {
        lock.withLock { if stopped == nil { stopped = error; Darwin.close(writeEnd) } }
    }
    deinit { if stopped == nil { Darwin.close(writeEnd) }; Darwin.close(readEnd) }
    func wait(_ descriptor: Int32, _ event: Int16) throws {
        guard descriptor >= 0 else { throw POSIXError(.EBADF) }
        var polls = (pollfd(fd: descriptor, events: event, revents: 0), pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0))
        let count = withUnsafeMutablePointer(to: &polls) { pair in
            pair.withMemoryRebound(to: pollfd.self, capacity: 2) { entries in retryInterrupted { Darwin.poll(entries, 2, -1) } }
        }
        guard count >= 0 else { throw posixError() }
        if polls.1.revents != 0, let error = lock.withLock({ stopped }) { throw error }
    }
    func write(_ data: Data, to descriptor: Int32) throws {
        var info = stat()
        guard retryInterrupted({ fstat(descriptor, &info) }) == 0 else { throw posixError() }
        let old = retryInterrupted { fcntl(descriptor, F_GETNOSIGPIPE) }
        guard old >= 0, old != 0 || retryInterrupted({ fcntl(descriptor, F_SETNOSIGPIPE, 1) }) == 0 else { throw posixError() }
        defer { if old == 0 { _ = retryInterrupted { fcntl(descriptor, F_SETNOSIGPIPE, 0) } } }
        let kind = info.st_mode & S_IFMT
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try wait(descriptor, Int16(POLLOUT))
                let base = buffer.baseAddress! + offset, left = buffer.count - offset
                let count = kind == S_IFSOCK ? Darwin.send(descriptor, base, left, MSG_DONTWAIT) :
                    Darwin.write(descriptor, base, kind == S_IFIFO ? min(left, Int(PIPE_BUF)) : left)
                if count > 0 { offset += count }
                else if count == 0 { throw POSIXError(.EIO) }
                else if errno != EINTR && errno != EAGAIN { throw posixError() }
            }
        }
    }
}

private actor StreamReader {
    private var iterator: AsyncStream<Data>.Iterator
    init(_ stream: AsyncStream<Data>) { iterator = stream.makeAsyncIterator() }
    func next() async -> Data? {
        var local = iterator
        let chunk = await local.next(isolation: self); iterator = local
        return chunk
    }
}

private struct RPCReply<Body: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: JSONValue
    let result: Body?
    let error: RPCFault?
}

private struct RPCFault: Encodable {
    let code: Int
    let message: String
    let data: JSONValue?
}

private actor RPCOutput {
    private let write: MCPStdioServer.Write
    private var tail: Task<Void, Error>?
    init(write: @escaping MCPStdioServer.Write) { self.write = write }

    func result<Body: Encodable & Sendable>(_ body: Body, id: JSONValue) async throws {
        guard let data = try? Self.encode(RPCReply(id: id, result: body, error: nil)) else {
            try await fault(-32603, "Unencodable response", id: id); return
        }
        guard data.count <= MCPStdioServer.maxFrameBytes else {
            try await fault(-32603, "Response exceeds 4 MiB", id: id); return
        }
        try await emit(data)
    }

    func fault(_ code: Int, _ message: String, id: JSONValue = .null, data: JSONValue? = nil) async throws {
        var frame = try Self.encode(RPCReply<JSONValue>(id: id, result: nil, error: RPCFault(code: code, message: message, data: data)))
        if frame.count > MCPStdioServer.maxFrameBytes {
            frame = try Self.encode(RPCReply<JSONValue>(id: id, result: nil, error: RPCFault(code: code, message: "Error exceeds 4 MiB", data: nil)))
            if frame.count > MCPStdioServer.maxFrameBytes { try await fault(-32600, "Request ID exceeds response budget"); return }
        }
        try await emit(frame)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func emit(_ frame: Data) async throws {
        guard !Task.isCancelled else { return }
        var bytes = frame; bytes.append(10)
        let cancelled = CancellationFlag()
        let task = Task { [tail, write, bytes] in
            try await tail?.value
            if !cancelled.cancelled { try await write(bytes) }
        }
        tail = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { cancelled.cancel() }
    }
}

private enum RPCID: Hashable {
    case integer(Int64), string(Data)
    init?(_ value: JSONValue?) {
        switch value {
        case .int(let number): self = .integer(number)
        case .string(let text): self = .string(Data(text.utf8))
        default: return nil
        }
    }
}

private actor RPCSession {
    typealias Fields = [String: JSONValue]
    enum Phase { case new, negotiated, ready }
    private let context: SessionContext, tools: [MCPToolDefinition], handler: MCPStdioServer.Handler, output: RPCOutput
    private let methods: [String: MCPStdioServer.MethodHandler]
    private var phase = Phase.new
    private var pending: [RPCID: Task<Void, Never>] = [:]
    private var writeError: Error?
    private var drained: CheckedContinuation<Void, Never>?

    init(context: SessionContext, tools: [MCPToolDefinition], handler: @escaping MCPStdioServer.Handler, methods: [String: MCPStdioServer.MethodHandler], output: RPCOutput) {
        self.context = context; self.tools = tools; self.handler = handler; self.methods = methods; self.output = output
    }

    func fault(_ code: Int, _ message: String) async throws { try await output.fault(code, message) }

    func receive(_ frame: Data) async throws {
        if let writeError { throw writeError }
        guard let value = WireJSON.decode(frame) else {
            try await fault(-32700, "Parse error"); return
        }
        guard let request = value.objectValue else { try await fault(-32600, "Invalid request"); return }
        let key = RPCID(request["id"])
        guard request["jsonrpc"] == .string("2.0"), let method = request["method"]?.stringValue,
              request["result"] == nil, request["error"] == nil else { try await output.fault(-32600, "Invalid request", id: key == nil ? .null : request["id"]!); return }
        let params = request["params"]?.objectValue ?? [:]
        let validParams = request["params"] == nil || request["params"]?.objectValue != nil
        guard let id = request["id"] else {
            guard validParams else { return }
            if method == "notifications/initialized", phase == .negotiated { phase = .ready }
            if method == "notifications/cancelled", let target = RPCID(params["requestId"]) { pending[target]?.cancel() }
            return
        }
        guard let key else { try await fault(-32600, "Invalid request ID"); return }
        guard validParams else { try await output.fault(-32602, "Expected object params", id: id); return }
        guard pending[key] == nil else { try await output.fault(-32600, "Duplicate in-flight ID", id: id); return }
        switch method {
        case "ping": try await output.result(JSONValue.object([:]), id: id)
        case "initialize":
            guard phase == .new else { try await output.fault(-32600, "Already initialized", id: id); return }
            guard params["protocolVersion"]?.stringValue != nil, params["capabilities"]?.objectValue != nil,
                  params["clientInfo"]?["name"]?.stringValue != nil, params["clientInfo"]?["version"]?.stringValue != nil else {
                try await output.fault(-32602, "Expected protocolVersion, capabilities and clientInfo", id: id); return
            }
            phase = .negotiated
            try await output.result(JSONValue.object(["protocolVersion": .string(MCLConstants.mcpProtocolVersion),
                "capabilities": .object(["tools": .object([:])]), "instructions": .string(CompactCatalog.instructions),
                "serverInfo": .object(["name": .string("mac-control-lanes"), "version": .string(MCLConstants.contractVersion)])]), id: id)
        case "tools/list", "tools/call":
            guard phase == .ready else { try await output.fault(-32600, "Initialization incomplete", id: id); return }
            if method == "tools/list" {
                guard params.keys.allSatisfy({ $0 == "_meta" }) else { try await output.fault(-32602, "Unknown catalog cursor or parameter", id: id); return }
                try await output.result(["tools": tools], id: id); return
            }
            guard let name = params["name"]?.stringValue, params.keys.allSatisfy({ ["name", "arguments", "_meta"].contains($0) }),
                  params["arguments"] == nil || params["arguments"]?.objectValue != nil else {
                try await output.fault(-32602, "Expected tool name and object arguments", id: id); return
            }
            let rawArguments = params["arguments"]?.objectValue ?? [:]
            guard let tool = tools.first(where: { $0.name == name }) else {
                try await output.fault(-32602, "Unknown tool for this lane", id: id); return
            }
            let arguments: [String: JSONValue]
            do {
                arguments = try DesktopArgumentNormalizer.normalize(tool: name, arguments: rawArguments)
                try SchemaValidator.validate(tool: tool, arguments: arguments)
            } catch let error as MCLError {
                try await output.result(MCPCallResult.error(error), id: id); return
            }
            try await dispatch(id: id, key: key) { [handler, context] in await handler(name, arguments, context) }
        default:
            guard let methodHandler = methods[method] else { try await output.fault(-32601, "Method not found", id: id); return }
            guard phase == .ready else { try await output.fault(-32600, "Initialization incomplete", id: id); return }
            try await dispatch(id: id, key: key) { [context] in try await methodHandler(params, context) }
        }
    }

    private func dispatch<Body: Encodable & Sendable>(id: JSONValue, key: RPCID, operation: @escaping @Sendable () async throws -> Body) async throws {
        guard pending.count < 32 else { try await output.fault(-32000, "Too many outstanding calls", id: id); return }
        pending[key] = Task { [weak self] in
            let reply: Result<Body, Error>
            do { try Task.checkCancellation(); reply = .success(try await operation()) }
            catch { reply = .failure(error) }
            await self?.complete(reply, key: key, id: id)
        }
    }
    private func complete<Body: Encodable & Sendable>(_ reply: Result<Body, Error>, key: RPCID, id: JSONValue) async {
        defer { pending.removeValue(forKey: key); resumeIfDrained() }
        guard !Task.isCancelled else { return }
        do {
            switch reply {
            case .success(let body): try await output.result(body, id: id)
            case .failure(let error as MCLError) where error.code == .invalidRequest: try await output.fault(-32602, error.message, id: id)
            case .failure: try await output.fault(-32603, "Method failed", id: id)
            }
        } catch { writeError = error }
    }
    private func resumeIfDrained() {
        if drained != nil, pending.values.allSatisfy(\.isCancelled) { drained?.resume(); drained = nil }
    }
    func finish() async throws {
        if !pending.values.allSatisfy(\.isCancelled) { await withCheckedContinuation { drained = $0 } }
        if let writeError { throw writeError }
    }
    func cancel() {
        for task in pending.values { task.cancel() }; resumeIfDrained()
    }
}
