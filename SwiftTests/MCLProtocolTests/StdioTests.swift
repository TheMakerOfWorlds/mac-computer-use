import Foundation
import MCLContracts
import MCLProtocol
import Testing

private actor SessionLog {
    var frames: [Data] = [], calls: [String] = []
    func write(_ data: Data) { frames.append(data) }
    func called(_ name: String) { calls.append(name) }
}

@Suite struct StdioTests {
    private let initialize = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"test","version":"1"},"capabilities":{}}}"#
    private let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
    private let list = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
    private let ping = #"{"jsonrpc":"2.0","id":"ping","method":"ping"}"#
    private let call = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"status"}}"#

    private func session(_ lines: [String], lane: LaneKind = .desktop, terminated: Bool = true,
                         methods: [String: MCPStdioServer.MethodHandler] = [:]) async throws -> ([Data], [String]) {
        let log = SessionLog(), data = Data((lines.joined(separator: "\n") + (terminated ? "\n" : "")).utf8)
        let stream = AsyncStream<Data> { continuation in
            continuation.yield(data.prefix(1)); continuation.yield(data.dropFirst().prefix(75)); continuation.yield(data.dropFirst(76)); continuation.finish()
        }
        try await MCPStdioServer(context: .init(clientID: "test", laneID: "lane", laneKind: lane), methods: methods) { name, _, _ in
            await log.called(name); return .text("ok")
        }.run(input: stream) { await log.write($0) }
        return await (log.frames, log.calls)
    }

    @Test func optionalInboxDiscoveryAndCall() async throws {
        struct Enabled: MCPToolExecutorProtocol {
            func listTools(context: SessionContext) async -> [MCPToolDefinition] {
                CompactCatalog.availableTools(for: context.laneKind, inboxTool: CompactCatalog.messagesInbox)
            }
            func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
                .text(name == "inbox" && arguments["op"] == .string("help") ? "help returned" : "unexpected")
            }
        }
        let request = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"inbox","arguments":{"op":"help"}}}"#
        let denied = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"inbox","arguments":{"op":"mail"}}}"#
        let write = #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"inbox","arguments":{"op":"sms","approved":true,"to":"+12025550198","body":"fixture"}}}"#
        let data = Data(([initialize, initialized, list, request, denied, write].joined(separator: "\n") + "\n").utf8)
        let log = SessionLog()
        let stream = AsyncStream<Data> { continuation in continuation.yield(data); continuation.finish() }
        let server = MCPStdioServer(context: .init(clientID: "test", laneID: "desktop", laneKind: .desktop), executor: Enabled())
        try await server.run(read: { for await frame in stream { return frame }; return nil },
                             write: { await log.write($0) })
        let frames = try await log.frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        let inbox = frames.first { $0["id"] == .int(1) }?["result"]?["tools"]?.arrayValue?.last
        #expect(inbox?["name"] == .string("inbox"))
        #expect(inbox?["inputSchema"] == CompactCatalog.messagesInbox.inputSchema)
        #expect(frames.first { $0["id"] == .int(4) }?["result"]?["isError"] == .bool(true))
        #expect(frames.first { $0["id"] == .int(3) }?["result"]?["isError"] == .bool(true))
        #expect(frames.first { $0["id"] == .int(2) }?["result"]?["content"]?.arrayValue?.first?["text"] == .string("help returned"))
    }

    @Test func completeInMemoryRoundTripAndWireSizes() async throws {
        for (lane, count) in [(LaneKind.desktop, 6), (.chrome, 9)] {
            let tool = lane == .desktop ? "status" : "browser_close"
            let (frames, calls) = try await session([initialize, initialized, list, call.replacingOccurrences(of: "status", with: tool), ping, "{not json"], lane: lane)
            #expect(frames.allSatisfy { $0.last == 10 && !$0.dropLast().contains(10) })
            #expect(calls == [tool]); #expect(frames.count == 5)
            let values = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
            func response(_ id: JSONValue) -> JSONValue? { values.first { $0["id"] == id } }
            #expect(response(.int(0))?["result"]?["protocolVersion"] == .string("2025-11-25"))
            #expect(response(.int(0))?["result"]?["instructions"] == .string(CompactCatalog.instructions))
            #expect(response(.int(1))?["result"]?["tools"]?.arrayValue?.count == count)
            #expect(response(.int(2))?["result"]?["content"]?.arrayValue?.first?["text"] == .string("ok"))
            #expect(response(.string("ping"))?["result"] == .object([:]))
            #expect(response(.null)?["error"]?["code"] == .int(-32700))
            let index = try #require(values.firstIndex { $0["id"] == .int(1) })
            print("\(lane.rawValue) tools/list UTF-8 bytes (id=1, excluding LF): \(frames[index].count - 1)")
        }
    }

    @Test func protocolErrorsAndPreDispatchVeto() async throws {
        let invalidCall = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"observe","arguments":{"foreground":true}}}"#
        let (frames, calls) = try await session([list, initialize, initialized, "[]", #"{"jsonrpc":"2.0","id":4,"method":"unknown"}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":[]}"#, invalidCall, invalidCall.replacingOccurrences(of: "observe", with: "not_listed"),
            #"{"jsonrpc":"2.0","method":"ignored"}"#, #"{"invalid":true,}"#])
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.compactMap { $0["error"]?["code"]?.intValue } == [-32600, -32600, -32601, -32602, -32602, -32700])
        #expect(replies.contains { $0["result"]?["isError"] == .bool(true) && $0["result"]?["structuredContent"]?["error"] == .string("invalid_request") })
        #expect(calls.isEmpty)
    }

    @Test func stdioWritesOnlyProtocolBytesToInjectedPipe() async throws {
        let input = Pipe(), output = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data((ping + "\n").utf8)); try input.fileHandleForWriting.close()
        try await MCPStdioServer(context: .init(clientID: "c", laneID: "d", laneKind: .desktop)) { _, _, _ in .text("") }
            .runStdio(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        #expect(try output.fileHandleForReading.readToEnd() == Data("{\"id\":\"ping\",\"jsonrpc\":\"2.0\",\"result\":{}}\n".utf8))
    }

    @Test func unterminatedToolCallNeverReachesHandler() async throws {
        for finalLine in [call, String(call.dropLast())] {
            let (frames, calls) = try await session([initialize, initialized, finalLine], terminated: false)
            let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
            #expect(calls.isEmpty)
            #expect(replies.map { $0["id"] } == [.int(0), .null])
            #expect(replies.last?["error"]?["code"] == .int(-32700))
        }
    }

    @Test func exactFrameLimitExcludesDelimiterAndRecoversAfterOneExtraByte() async throws {
        let padding = String(repeating: " ", count: MCPStdioServer.maxFrameBytes - ping.utf8.count)
        let (frames, _) = try await session([padding + ping, padding + ping + " ", ping])
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        let success = JSONValue.object(["id": .string("ping"), "jsonrpc": .string("2.0"), "result": .object([:])])
        #expect(replies.count == 3)
        #expect(replies.first == success && replies.last == success)
        let fault = try #require(replies.first { $0["id"] == .null })
        #expect(fault["jsonrpc"] == .string("2.0") && fault["error"]?["code"] == .int(-32600))
    }

    @Test func customMethodsAreOptInAndRequireInitialization() async throws {
        func request(_ id: Int, _ method: String) -> String {
            #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{"turn":42}}"#
        }
        let hooks: [String: MCPStdioServer.MethodHandler] = [
            "benchmark/state": { params, context in .object(["turn": params["turn"] ?? .null, "lane": .string(context.laneID)]) },
            "benchmark/prepareTurn": { _, _ in throw MCLError(code: .invalidRequest, message: "Missing id") },
            "ping": { _, _ in .string("unexpected") }
        ]
        let (frames, calls) = try await session([initialize, request(1, "benchmark/state"), initialized,
            request(2, "benchmark/state"), request(3, "benchmark/prepareTurn"), request(4, "custom/missing"), ping], methods: hooks)
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        func response(_ id: JSONValue) -> JSONValue? { replies.first { $0["id"] == id } }
        #expect(replies.count == 6 && calls.isEmpty)
        #expect(response(.int(1))?["error"]?["code"] == .int(-32600))
        #expect(response(.int(2))?["result"] == .object(["turn": .int(42), "lane": .string("lane")]))
        #expect(response(.int(3))?["error"]?["code"] == .int(-32602))
        #expect(response(.int(4))?["error"]?["code"] == .int(-32601))
        #expect(response(.string("ping"))?["result"] == .object([:]))
    }

    @Test func oversizedFrameIsDiscardedThroughDelimiter() async throws {
        let limit = MCPStdioServer.maxFrameBytes, log = SessionLog()
        let stream = AsyncStream<Data> { input in
            input.yield(Data(repeating: 32, count: limit)); input.yield(Data("over".utf8)); input.yield(Data((ping + "\n" + ping + "\n" + ping).utf8)); input.finish()
        }
        try await MCPStdioServer(context: .init(clientID: "test", laneID: "desktop", laneKind: .desktop)) { _, _, _ in .text("unexpected") }
            .run(input: stream) { await log.write($0) }
        let replies = try await log.frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.count == 3); #expect(replies[0]["error"]?["code"] == .int(-32600))
        #expect(replies[1]["id"] == .string("ping")); #expect(replies[2]["error"]?["code"] == .int(-32700))
    }

    @Test func cancellationIsConcurrentAndSuppressesResponse() async throws {
        let (input, feed) = AsyncStream<Data>.makeStream(), log = SessionLog()
        let server = MCPStdioServer(context: .init(clientID: "test", laneID: "desktop", laneKind: .desktop)) { _, _, _ in
            feed.yield(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#.utf8) + Data([10]))
            try? await Task.sleep(for: .seconds(3)); await log.called(Task.isCancelled ? "cancelled" : "expired")
            feed.finish(); return .text("late")
        }
        feed.yield(Data(([initialize, initialized, call, ping].joined(separator: "\n") + "\n").utf8))
        try await server.run(input: input) { await log.write($0) }
        #expect(await log.calls == ["cancelled"])
        let replies = try await log.frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.map { $0["id"] } == [.int(0), .string("ping")])
    }

    @Test func requestIDsPreserveIntegersAndDistinguishNullFromNotifications() async throws {
        func request(_ id: String) -> String { #"{"jsonrpc":"2.0","method":"ping","id":\#(id)}"# }
        let (frames, _) = try await session([request("9223372036854775807"), request("-9223372036854775808"), request(#""42""#),
            request("null"), request("9007199254740993.1"), #"{"jsonrpc":"2.0","method":"ping"}"#, #"{"jsonrpc":"2.0","id":"known"}"#])
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.map { $0["id"] } == [.int(.max), .int(.min), .string("42"), .null, .null, .string("known")])
        #expect(replies.suffix(3).allSatisfy { $0["error"]?["code"] == .int(-32600) })
    }

    @Test func canonicallyEquivalentStringIDsCanCompleteOutOfOrder() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream(), log = SessionLog()
        let slow = #"{"jsonrpc":"2.0","method":"slow","id":"\u00e9"}"#
        let fast = #"{"jsonrpc":"2.0","method":"fast","id":"e\u0301"}"#
        let server = MCPStdioServer(context: .init(clientID: "test", laneID: "d", laneKind: .desktop), methods: [
            "slow": { _, _ in for await _ in gate { break }; return .string("slow") }, "fast": { _, _ in .string("fast") }
        ]) { _, _, _ in .text("") }
        let input = AsyncStream<Data> { feed in feed.yield(Data(([initialize, initialized, slow, fast].joined(separator: "\n") + "\n").utf8)); feed.finish() }
        try await server.run(input: input) { data in
            await log.write(data)
            if try JSONDecoder().decode(JSONValue.self, from: data)["id"]?.stringValue != nil { release.finish() }
        }
        let replies = try await log.frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.dropFirst().map { $0["result"] } == [.string("fast"), .string("slow")])
        #expect(replies.dropFirst().map { Array(($0["id"]?.stringValue ?? "").utf8) } == [Array("e\u{301}".utf8), Array("é".utf8)])
    }

    @Test func idleStdioCancellationDoesNotCloseBorrowedHandles() async throws {
        let input = Pipe(), output = Pipe()
        let server = MCPStdioServer(context: .init(clientID: "c", laneID: "d", laneKind: .desktop)) { _, _, _ in .text("") }
        let run = Task { try await server.runStdio(input: input.fileHandleForReading, output: output.fileHandleForWriting) }
        try await Task.sleep(for: .milliseconds(30)); run.cancel()
        let watchdog = Task { try await Task.sleep(for: .seconds(2)); try input.fileHandleForWriting.close() }; defer { watchdog.cancel() }
        await #expect(throws: CancellationError.self) { try await run.value }
        try input.fileHandleForWriting.write(contentsOf: Data([42])); #expect(try input.fileHandleForReading.read(upToCount: 1) == Data([42]))
    }

    @Test func closedOutputPipeReportsBrokenPipeAndRestoresFlags() async throws {
        let input = Pipe(), output = Pipe(), fd = output.fileHandleForWriting.fileDescriptor
        let original = fcntl(fd, F_GETNOSIGPIPE)
        try output.fileHandleForReading.close(); try input.fileHandleForWriting.write(contentsOf: Data((ping + "\n").utf8))
        try input.fileHandleForWriting.close()
        let server = MCPStdioServer(context: .init(clientID: "c", laneID: "d", laneKind: .desktop)) { _, _, _ in .text("") }
        await #expect(throws: POSIXError(.EPIPE)) { try await server.runStdio(input: input.fileHandleForReading, output: output.fileHandleForWriting) }
        #expect(fcntl(fd, F_GETNOSIGPIPE) == original)
    }

    @Test func outputBackpressureIsCancellableWithoutDroppingOtherDescriptors() async throws {
        let input = Pipe(), output = Pipe(), descriptor = output.fileHandleForWriting.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL); try #require(flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0)
        let padding = Data(repeating: 0, count: Int(PIPE_BUF))
        try padding.withUnsafeBytes { buffer in
            while Darwin.write(descriptor, buffer.baseAddress, buffer.count) > 0 {}
            try #require(errno == EAGAIN)
        }
        try #require(fcntl(descriptor, F_SETFL, flags) == 0)
        try input.fileHandleForWriting.write(contentsOf: Data((ping + "\n").utf8))
        let server = MCPStdioServer(context: .init(clientID: "c", laneID: "d", laneKind: .desktop)) { _, _, _ in .text("") }
        let run = Task { try await server.runStdio(input: input.fileHandleForReading, output: output.fileHandleForWriting) }
        try await Task.sleep(for: .milliseconds(30)); run.cancel()
        let watchdog = Task { try await Task.sleep(for: .seconds(2)); try output.fileHandleForReading.close(); try input.fileHandleForWriting.close() }; defer { watchdog.cancel() }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(try output.fileHandleForReading.read(upToCount: 1) == Data([0]))
    }

    @Test func longMethodErrorKeepsRequestIDAndRecovers() async throws {
        let methods: [String: MCPStdioServer.MethodHandler] = ["large": { _, _ in
            throw MCLError(code: .invalidRequest, message: String(repeating: "x", count: MCPStdioServer.maxFrameBytes))
        }]
        let (frames, _) = try await session([initialize, initialized, #"{"jsonrpc":"2.0","id":17,"method":"large"}"#, ping], methods: methods)
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.count == 3 && frames.allSatisfy { $0.count <= MCPStdioServer.maxFrameBytes + 1 })
        #expect(replies.first { $0["id"] == .int(17) }?["error"]?["code"] == .int(-32602))
        #expect(replies.contains { $0["id"] == .string("ping") && $0["result"] == .object([:]) })
    }

    @Test func cancelledEOFDrainDoesNotWaitForAnUncooperativeMethod() async throws {
        let (started, start) = AsyncStream<Void>.makeStream(), (hold, release) = AsyncStream<Void>.makeStream()
        let blocked = Task { for await _ in hold {} }; defer { release.finish() }
        let server = MCPStdioServer(context: .init(clientID: "c", laneID: "d", laneKind: .desktop), methods: ["hold": { _, _ in
            start.finish(); await blocked.value; return .null
        }]) { _, _, _ in .text("") }
        let input = AsyncStream<Data> { feed in
            feed.yield(Data(([initialize, initialized, #"{"jsonrpc":"2.0","id":2,"method":"hold"}"#].joined(separator: "\n") + "\n").utf8)); feed.finish()
        }
        let log = SessionLog(), run = Task { try await server.run(input: input) { await log.write($0) } }
        for await _ in started {}; run.cancel()
        let watchdog = Task { try await Task.sleep(for: .seconds(3)); release.finish() }; defer { watchdog.cancel() }
        let clock = ContinuousClock(), before = clock.now
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(before.duration(to: clock.now) < .seconds(2))
        #expect(await log.frames.count == 1)
    }
}
