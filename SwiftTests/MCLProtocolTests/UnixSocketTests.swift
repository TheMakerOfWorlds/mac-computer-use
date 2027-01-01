import Darwin
import Foundation
import MCLContracts
import MCLProtocol
import Testing

@Suite struct UnixSocketTests {
    private func temporaryRoot() throws -> String {
        let path = "/tmp/mcltest-" + UUID().uuidString.prefix(12)
        guard mkdir(path, 0o700) == 0 else { throw POSIXError(.EIO) }; return path
    }
    private func connectRaw(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0); guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let length = socklen_t(address.sun_len)
        let ok = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) } }
        guard ok == 0 else { Darwin.close(fd); throw POSIXError(.ECONNREFUSED) }; return fd
    }
    private func bindRaw(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0); guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8); address.sun_len = UInt8(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes + [0]) }
        let length = socklen_t(address.sun_len)
        let ok = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) } }
        guard ok == 0 else { Darwin.close(fd); throw POSIXError(.EIO) }
        return fd
    }

    @Test func staleSocketIsReclaimedAndAuthenticates() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), token = UUID().uuidString
        let stale = try bindRaw(path); Darwin.close(stale)
        #expect(FileManager.default.fileExists(atPath: path))

        let server = try UnixSocketServer(path: path, tokens: ["client": token]); defer { server.close() }
        async let acceptance = server.accept()
        let client = try await UnixSocketClient.connect(path: path, clientID: "client", token: token)
        let accepted = try await acceptance
        #expect(accepted.clientID == "client")
        #expect(accepted.peerConnected)
        client.close()
        #expect(!accepted.peerConnected)
        accepted.close()
    }

    @Test func liveListeningSocketRetainsOwnershipOnEADDRINUSE() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), token = UUID().uuidString
        let server = try UnixSocketServer(path: path, tokens: ["client": token]); defer { server.close() }

        do {
            _ = try UnixSocketServer(path: path, tokens: ["client": token])
            Issue.record("A live listening socket was replaced")
        } catch let error as MCLError {
            #expect(error.message.contains("errno \(EADDRINUSE)"))
        }
        #expect(FileManager.default.fileExists(atPath: path))
        let probe = Task { try await server.accept() }
        await #expect(throws: MCLError.self) { try await probe.value }
        async let acceptance = server.accept()
        let client = try await UnixSocketClient.connect(path: path, clientID: "client", token: token)
        let accepted = try await acceptance
        #expect(accepted.clientID == "client")
        client.close(); accepted.close()
    }

    @Test func nonSocketEntriesAreNeverUnlinked() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root)
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: path))
        #expect(throws: MCLError.self) { try UnixSocketServer(path: path, tokens: ["client": "token"]) }
        #expect(String(data: try Data(contentsOf: URL(fileURLWithPath: path)), encoding: .utf8) == "keep me")

        try FileManager.default.removeItem(atPath: path)
        let target = path + "-target"
        try Data("symlink target".utf8).write(to: URL(fileURLWithPath: target))
        #expect(symlink(target, path) == 0)
        #expect(throws: MCLError.self) { try UnixSocketServer(path: path, tokens: ["client": "token"]) }
        var info = stat(); #expect(lstat(path, &info) == 0); #expect(info.st_mode & S_IFMT == S_IFLNK)
        #expect(String(data: try Data(contentsOf: URL(fileURLWithPath: target)), encoding: .utf8) == "symlink target")
    }

    @Test func defaultSocketPathIsCanonical() throws {
        #expect(try UnixSocketIPC.socketPath() == "/tmp/mcl-\(geteuid())/broker.sock")
    }

    @Test func privateDirectoryAndLengthGuard() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root)
        let directory = (path as NSString).deletingLastPathComponent
        var info = stat(); #expect(lstat(directory, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o700); #expect(info.st_uid == geteuid())
        let fallback = try UnixSocketIPC.socketPath(temporaryDirectory: root + "/" + String(repeating: "é", count: 70))
        #expect(fallback == "/tmp/mcl-\(geteuid())/broker.sock")
        #expect(throws: MCLError.self) { try UnixSocketIPC.socketPath(temporaryDirectory: root, name: String(repeating: "é", count: 60)) }
        #expect(throws: MCLError.self) { try UnixSocketIPC.socketPath(temporaryDirectory: root, name: "../bad") }
        #expect(chmod(directory, 0o755) == 0)
        #expect(throws: MCLError.self) { try UnixSocketIPC.socketPath(temporaryDirectory: root) }
        #expect(rmdir(directory) == 0); #expect(symlink(root, directory) == 0)
        #expect(throws: MCLError.self) { try UnixSocketIPC.socketPath(temporaryDirectory: root) }
        let alias = root + "/alias"; #expect(symlink(root, alias) == 0)
        #expect(throws: MCLError.self) { try UnixSocketIPC.socketPath(temporaryDirectory: alias) }
    }

    @Test func liveLoopbackAuthenticatesBothPeersAndExchangesFrames() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), token = UUID().uuidString
        let server = try UnixSocketServer(path: path, tokens: ["client": token]); defer { server.close() }
        #expect(throws: MCLError.self) { try UnixSocketServer(path: path, tokens: ["client": token]) }
        let probe = Task { try await server.accept() }
        await #expect(throws: MCLError.self) { try await probe.value }
        async let acceptance = server.accept()
        let client = try await UnixSocketClient.connect(path: path, clientID: "client", token: token, lane: "desktop", surface: .compact)
        let accepted = try await acceptance
        #expect(client.peerUID == geteuid()); #expect(accepted.peerUID == geteuid())
        #expect(accepted.clientID == "client"); #expect(accepted.requestedLane == "desktop"); #expect(accepted.requestedSurface == .compact)
        let request = JSONValue.object(["jsonrpc": .string("2.0"), "method": .string("ping"), "id": .int(1)])
        let large = JSONValue.string(String(repeating: "abcd", count: 100_000))
        async let sendLarge: Void = client.send(large)
        #expect(try await accepted.receive() == large); try await sendLarge
        try await client.send(request); #expect(try await accepted.receive() == request)
        try await accepted.send(.object(["id": .int(1)])); #expect(try await client.receive() == .object(["id": .int(1)]))
        client.close(); #expect(try await accepted.receive() == nil); accepted.close()
        server.close(); #expect(!FileManager.default.fileExists(atPath: path))
        let replacement = try UnixSocketServer(path: path, tokens: ["client": token]); defer { replacement.close() }
        server.close(); #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func rejectedClientCannotUseAnotherPairingAndServerSurvives() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), alice = UUID().uuidString, bob = UUID().uuidString
        let server = try UnixSocketServer(path: path, tokens: ["alice": alice, "bob": bob]); defer { server.close() }
        for (id, token) in [("alice", bob), ("unpaired", bob)] {
            let task = Task { try await server.accept() }
            do { _ = try await UnixSocketClient.connect(path: path, clientID: id, token: token); Issue.record("Unauthorized client connected") }
            catch { #expect((error as? MCLError)?.code == .unauthorized) }
            do { _ = try await task.value; Issue.record("Listener accepted wrong identity") }
            catch { #expect((error as? MCLError)?.code == .unauthorized) }
        }
        async let acceptance = server.accept(); let client = try await UnixSocketClient.connect(path: path, clientID: "bob", token: bob)
        let accepted = try await acceptance; #expect(accepted.clientID == "bob"); client.close(); accepted.close()
    }

    @Test func truncatedAndOversizedHandshakeNeverReachApplication() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root)
        let listener = try UnixSocketServer(path: path, tokens: ["client": UUID().uuidString]); defer { listener.close() }
        for bytes: [UInt8] in [[0, 0, 32, 1], [255, 255, 255, 255], [0, 0], [0, 0, 0, 4, 123]] {
            let task = Task { try await listener.accept() }
            let fd = try connectRaw(path)
            let sent = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }; #expect(sent == bytes.count)
            Darwin.shutdown(fd, SHUT_WR)
            do { _ = try await task.value; Issue.record("Accepted bad handshake") }
            catch { #expect((error as? MCLError)?.code == .unauthorized) }
            Darwin.close(fd)
        }
    }

    @Test func cancellationWakesAcceptWithoutClosingListener() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), token = UUID().uuidString
        let listener = try UnixSocketServer(path: path, tokens: ["client": token]); defer { listener.close() }
        let pending = Task { try await listener.accept() }; pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        async let next = listener.accept(); let client = try await UnixSocketClient.connect(path: path, clientID: "client", token: token)
        let accepted = try await next
        let read = Task { try await accepted.receive() }; read.cancel()
        await #expect(throws: CancellationError.self) { try await read.value }
        #expect(try await client.receive() == nil); client.close()
    }

    @Test func rejectsBadLengthAndTruncatedDataAfterAuthentication() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), token = UUID().uuidString
        let listener = try UnixSocketServer(path: path, tokens: ["client": token]); defer { listener.close() }
        let hello = try JSONEncoder().encode(["type": "hello", "clientID": "client", "token": token])
        var size = UInt32(hello.count).bigEndian
        let first = withUnsafeBytes(of: &size) { Data($0) } + hello
        for bytes: [UInt8] in [[0, 64, 0, 1], [0, 0, 0, 0], [0, 0, 0, 4, 123], [0, 0]] {
            async let accepting = listener.accept()
            let fd = try connectRaw(path); defer { Darwin.close(fd) }
            #expect(first.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) } == first.count)
            let peer = try await accepting
            #expect(bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) } == bytes.count)
            Darwin.shutdown(fd, SHUT_WR)
            do { _ = try await peer.receive(); Issue.record("Accepted incomplete or oversized frame") }
            catch { #expect((error as? MCLError)?.code == .invalidRequest) }
        }
    }

    @Test func maximumBytePathAndPinnedCleanup() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let original = try UnixSocketIPC.socketPath(temporaryDirectory: root)
        let directory = (original as NSString).deletingLastPathComponent
        let stem = directory + "/é"
        let path = stem + String(repeating: "x", count: 100 - stem.utf8.count)
        let tokens = ["client": UUID().uuidString]
        #expect(throws: MCLError.self) { try UnixSocketServer(path: path + "x", tokens: tokens) }
        let old = try UnixSocketServer(path: path, tokens: tokens); defer { old.close() }
        let moved = directory + "-moved"
        try FileManager.default.moveItem(atPath: directory, toPath: moved)
        #expect(mkdir(directory, 0o700) == 0)
        let new = try UnixSocketServer(path: path, tokens: tokens); defer { new.close() }
        old.close()
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(!FileManager.default.fileExists(atPath: moved + "/" + (path as NSString).lastPathComponent))
    }

    @Test func largeFrameAndPeerDisconnect() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), token = UUID().uuidString
        let server = try UnixSocketServer(path: path, tokens: ["client": token]); defer { server.close() }
        async let acceptance = server.accept()
        let client = try await UnixSocketClient.connect(path: path, clientID: "client", token: token); defer { client.close() }
        let peer = try await acceptance
        let message = JSONValue.string(String(repeating: "x", count: 1024 * 1024))
        async let sending: Void = client.send(message)
        #expect(try await peer.receive() == message); try await sending
        peer.close(); #expect(try await client.receive() == nil)
        await #expect(throws: MCLError.self) { try await client.send(message) }
    }

    @Test func warm256ByteSocketRoundTrips() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(atPath: root) }
        let path = try UnixSocketIPC.socketPath(temporaryDirectory: root), token = UUID().uuidString
        let server = try UnixSocketServer(path: path, tokens: ["client": token]); defer { server.close() }
        async let acceptance = server.accept()
        let client = try await UnixSocketClient.connect(path: path, clientID: "client", token: token); defer { client.close() }
        let peer = try await acceptance; defer { peer.close() }
        let echo = Task { while let value = try await peer.receive() { try await peer.send(value) } }; defer { echo.cancel() }
        let message = JSONValue.string(String(repeating: "x", count: 254))
        #expect(try JSONEncoder().encode(message).count == 256)
        var samples: [UInt64] = []; samples.reserveCapacity(500)
        for sample in -50..<500 {
            let start = DispatchTime.now().uptimeNanoseconds
            try await client.send(message); let response = try await client.receive()
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            try #require(response == message)
            if sample >= 0 { samples.append(elapsed) }
        }
        client.close(); try await echo.value
        samples.sort()
        print(String(format: "Warm Unix IPC: 500 × 256-byte JSON echoes, p50 %.1f µs, p95 %.1f µs", Double(samples[249]) / 1000, Double(samples[474]) / 1000))
        #expect(samples[474] < 2_000_000)
    }
}
