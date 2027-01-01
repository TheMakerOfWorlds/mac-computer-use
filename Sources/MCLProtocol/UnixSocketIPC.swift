import Darwin
import Foundation
import MCLContracts

public enum UnixSocketIPC {
    public static let maxFrameBytes = MCPStdioServer.maxFrameBytes
    public static let maxHelloBytes = 8192

    public static func socketPath(temporaryDirectory: String = "/tmp", name: String = "broker.sock") throws -> String {
        guard validPart(name) else { throw invalidPath() }
        let base = temporaryDirectory.drop(whileTrailing: "/")
        guard base.hasPrefix("/") else { throw invalidPath() }
        let suffix = "/mcl-\(geteuid())/\(name)"
        let preferred = base + suffix
        let path = preferred.utf8.count <= MCLConstants.maxSocketPathBytes ? preferred : "/tmp" + suffix
        _ = try address(path)
        Darwin.close(try openDirectory(for: path, create: true))
        return path
    }

    fileprivate static func openDirectory(for path: String, create: Bool) throws -> Int32 {
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.hasSuffix("/") else { throw invalidPath() }
        var parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts.allSatisfy(validPart) else { throw invalidPath() }
        parts.removeLast()
        if ["tmp", "var"].contains(parts.first) { parts.insert("private", at: 0) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = retryInterrupted { Darwin.open("/", flags) }
        guard parent >= 0 else { throw systemFailure("open root") }; defer { if parent >= 0 { Darwin.close(parent) } }
        for (index, part) in parts.enumerated() {
            let last = index == parts.count - 1
            if last && create && retryInterrupted({ mkdirat(parent, part, 0o700) }) != 0 && errno != EEXIST { throw systemFailure("create IPC directory") }
            let child = retryInterrupted { openat(parent, part, flags) }
            guard child >= 0 else { throw invalidPath() }
            Darwin.close(parent); parent = child
            var info = stat()
            guard fstat(child, &info) == 0 else { throw systemFailure("inspect IPC directory") }
            if last {
                guard info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw invalidPath() }
            } else {
                guard info.st_uid == 0 || info.st_uid == geteuid(), info.st_mode & 0o022 == 0 || info.st_mode & 0o1000 != 0 else { throw invalidPath() }
            }
        }
        let directory = parent; parent = -1; return directory
    }

    fileprivate static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        let bytes = path.utf8
        guard !bytes.isEmpty, !bytes.contains(0), bytes.count <= MCLConstants.maxSocketPathBytes,
              bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw invalidPath() }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return addr
    }

    private static func validPart(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !containsProtocolControl(name)
    }
    private static func invalidPath() -> MCLError { .init(code: .invalidRequest, message: "Invalid or unsafe private IPC path.") }
}

public final class UnixSocketServer: Sendable {
    public let path: String
    private let listener: SocketFD
    private let identity: stat
    private let directory: Int32, name: String
    public typealias Authenticate = @Sendable (_ clientID: String, _ token: String, _ requestedLane: String?, _ requestedSurface: MCPSurface?) -> Bool
    private let authenticate: Authenticate

    public convenience init(path: String, tokens: [String: String]) throws {
        guard !tokens.isEmpty, tokens.allSatisfy({ validIdentity($0.key) && validToken($0.value) }) else { throw unauthorized() }
        try self.init(path: path) { client, supplied, _, _ in tokens[client].map { equalSecret($0, supplied) } ?? false }
    }

    public init(path: String, authenticate: @escaping Authenticate) throws {
        let addr = try UnixSocketIPC.address(path)
        let fd = try SocketFD.new()
        let directory = try UnixSocketIPC.openDirectory(for: path, create: false)
        let name = String(path.split(separator: "/").last!)
        var info = stat()
        do {
            try withDirectoryLock(directory) {
                try fd.use { descriptor in
                    var bindError = bind(descriptor, to: addr)
                    if bindError == EADDRINUSE {
                        if try reclaimDeadSocket(directory: directory, name: name, address: addr) {
                            bindError = bind(descriptor, to: addr)
                        }
                    }
                    guard bindError == 0 else { throw systemFailure("bind", bindError) }
                    guard retryInterrupted({ fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) }) == 0,
                          info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw unauthorized() }
                    guard Darwin.listen(descriptor, 32) == 0 else {
                        let error = systemFailure("listen"); unlinkIfOwned(directory, name, info); throw error
                    }
                }
            }
        } catch { Darwin.close(directory); throw error }
        self.directory = directory; self.name = name
        self.path = path; self.authenticate = authenticate; listener = fd; identity = info
    }

    public func accept() async throws -> UnixSocketConnection {
        let cancellation = CancellationFlag()
        let fd = try await withTaskCancellationHandler {
            try await offload(.global(qos: .utility)) { [listener] in
                try listener.use { descriptor in
                    while true {
                        try listener.wait(descriptor, event: Int16(POLLIN), deadline: nil, cancellation: cancellation)
                        let client = Darwin.accept(descriptor, nil, nil)
                        if client >= 0 { return try SocketFD(adopting: client) }
                        if errno != EAGAIN && errno != EINTR && errno != ECONNABORTED { throw systemFailure("accept") }
                    }
                }
            }
        } onCancel: { cancellation.cancel() }
        do {
            let connection = try await withTaskCancellationHandler {
                try await offload(.global(qos: .utility)) { [authenticate] in
                    try fd.use { descriptor in
                        let uid = try peerUID(descriptor)
                        let deadline = after(seconds: 5)
                        do {
                            guard let hello = try fd.readJSON(descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)?.objectValue,
                                  hello.keys.allSatisfy({ ["type", "clientID", "token", "lane", "surface"].contains($0) }),
                                  hello["type"] == .string("hello"), let client = hello["clientID"]?.stringValue, validIdentity(client),
                                  let supplied = hello["token"]?.stringValue, validToken(supplied),
                                  hello["lane"].map({ $0.stringValue.map(validIdentity) == true }) ?? true,
                                  hello["surface"].map({ $0.stringValue.flatMap(MCPSurface.init) != nil }) ?? true else { throw unauthorized() }
                            let lane = hello["lane"]?.stringValue, surface = hello["surface"]?.stringValue.flatMap(MCPSurface.init)
                            guard authenticate(client, supplied, lane, surface) else { throw unauthorized() }
                            try fd.writeJSON(.object(["ok": .bool(true)]), descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)
                            return UnixSocketConnection(fd, client, uid, lane, surface)
                        } catch {
                            try? fd.writeJSON(.object(["ok": .bool(false), "error": .string("unauthorized")]), descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)
                            throw unauthorized()
                        }
                    }
                }
            } onCancel: { fd.close() }
            try Task.checkCancellation(); return connection
        } catch { fd.close(); try Task.checkCancellation(); throw error }
    }

    public func close() {
        if listener.close() {
            defer { Darwin.close(directory) }
            try? withDirectoryLock(directory) { unlinkIfOwned(directory, name, identity) }
        }
    }
    deinit { close() }
}

public enum UnixSocketClient {
    public static func connect(path: String, clientID: String, token: String, lane: String? = nil, surface: MCPSurface? = nil) async throws -> UnixSocketConnection {
        guard validIdentity(clientID), validToken(token), lane.map(validIdentity) ?? true else { throw unauthorized() }
        let addr = try UnixSocketIPC.address(path)
        let directory = try UnixSocketIPC.openDirectory(for: path, create: false); defer { Darwin.close(directory) }
        let name = String(path.split(separator: "/").last!)
        var info = stat()
        guard retryInterrupted({ fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) }) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw unauthorized() }
        let identity = info
        let fd = try SocketFD.new()
        return try await withTaskCancellationHandler {
            do {
                let connection = try await offload(.global(qos: .utility)) {
                    try fd.use { descriptor in
                        let deadline = after(seconds: 5)
                        try withAddress(addr) { pointer, size in
                            if Darwin.connect(descriptor, pointer, size) != 0 {
                                guard errno == EINPROGRESS || errno == EINTR else { throw systemFailure("connect") }
                                try fd.wait(descriptor, event: Int16(POLLOUT), deadline: deadline)
                                var error: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                                guard retryInterrupted({ getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) }) == 0 else { throw systemFailure("connect status") }
                                guard error == 0 else { throw systemFailure("connect", error) }
                            }
                        }
                        let uid = try peerUID(descriptor)
                        var current = stat()
                        guard retryInterrupted({ lstat(path, &current) }) == 0, current.st_dev == identity.st_dev, current.st_ino == identity.st_ino else { throw unauthorized() }
                        var hello: [String: JSONValue] = ["type": .string("hello"), "clientID": .string(clientID), "token": .string(token)]
                        if let lane { hello["lane"] = .string(lane) }; if let surface { hello["surface"] = .string(surface.rawValue) }
                        try fd.writeJSON(.object(hello), descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)
                        guard try fd.readJSON(descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline) == .object(["ok": .bool(true)]) else { throw unauthorized() }
                        return UnixSocketConnection(fd, clientID, uid, lane, surface)
                    }
                }
                try Task.checkCancellation(); return connection
            } catch { fd.close(); try Task.checkCancellation(); throw error }
        } onCancel: { fd.close() }
    }
}

public final class UnixSocketConnection: Sendable {
    public let clientID: String, peerUID: uid_t, requestedLane: String?, requestedSurface: MCPSurface?
    private let fd: SocketFD
    private let reader = DispatchQueue(label: "mcl.socket.read"), writer = DispatchQueue(label: "mcl.socket.write")

    fileprivate init(_ fd: SocketFD, _ clientID: String, _ peerUID: uid_t, _ lane: String?, _ surface: MCPSurface?) {
        self.fd = fd; self.clientID = clientID; self.peerUID = peerUID; requestedLane = lane; requestedSurface = surface
    }
    public func send(_ value: JSONValue) async throws {
        try await perform(writer) { [fd] in try fd.writeJSON(value, $0, limit: UnixSocketIPC.maxFrameBytes, deadline: after(seconds: 30)) }
    }
    public func receive() async throws -> JSONValue? {
        try await perform(reader) { [fd] in try fd.readJSON($0, limit: UnixSocketIPC.maxFrameBytes, deadline: nil) }
    }
    private func perform<T: Sendable>(_ queue: DispatchQueue, _ body: @escaping @Sendable (Int32) throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let result = try await offload(queue) { [fd] in try fd.use(body) }
                try Task.checkCancellation(); return result
            } catch { close(); try Task.checkCancellation(); throw error }
        } onCancel: { self.close() }
    }
    /// False after the peer closes completely. A peer that only shut down its writing side is still connected.
    public var peerConnected: Bool {
        (try? fd.use { descriptor in
            var address = sockaddr_un(), size = socklen_t(MemoryLayout<sockaddr_un>.size)
            return withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(descriptor, $0, &size) }
            } == 0
        }) ?? false
    }

    public func close() { fd.close() }
    deinit { close() }
}

private final class SocketFD: @unchecked Sendable {
    private let lock = NSLock()
    private let descriptor: Int32
    private var closed = false, borrowers = 0

    static func new() throws -> SocketFD {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw systemFailure("socket") }
        return try SocketFD(adopting: descriptor)
    }
    init(adopting descriptor: Int32) throws {
        var enabled: Int32 = 1
        let flags = retryInterrupted { fcntl(descriptor, F_GETFL) }
        guard flags >= 0, retryInterrupted({ fcntl(descriptor, F_SETFD, FD_CLOEXEC) }) == 0,
              retryInterrupted({ fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else {
            let error = systemFailure("configure socket"); Darwin.close(descriptor); throw error
        }
        self.descriptor = descriptor
    }
    func use<T>(_ body: (Int32) throws -> T) throws -> T {
        try lock.withLock {
            guard !closed else { throw disconnected() }; borrowers += 1
        }
        defer { lock.withLock { borrowers -= 1; if closed && borrowers == 0 { Darwin.close(descriptor) } } }
        return try body(descriptor)
    }
    @discardableResult func close() -> Bool {
        lock.withLock {
            guard !closed else { return false }; closed = true
            Darwin.shutdown(descriptor, SHUT_RDWR)
            if borrowers == 0 { Darwin.close(descriptor) }
            return true
        }
    }
    deinit { close() }

    func wait(_ descriptor: Int32, event: Int16, deadline: UInt64?, cancellation: CancellationFlag? = nil) throws {
        var pollfd = pollfd(fd: descriptor, events: event, revents: 0)
        while true {
            if cancellation?.cancelled == true { throw CancellationError() }
            guard !lock.withLock({ closed }) else { throw disconnected() }
            let now = DispatchTime.now().uptimeNanoseconds
            if let deadline, now >= deadline { throw MCLError(code: .timeout, message: "IPC timed out.") }
            let ms = deadline.map { Int32(min(UInt64(Int32.max), ($0 - now) / 1_000_000 + 1)) } ?? (cancellation == nil ? -1 : 200)
            let result = Darwin.poll(&pollfd, 1, ms)
            if result > 0 { return }; if result < 0 && errno != EINTR { throw systemFailure("poll") }
        }
    }

    func readJSON(_ descriptor: Int32, limit: Int, deadline: UInt64?) throws -> JSONValue? {
        var prefix: UInt32 = 0
        guard try withUnsafeMutableBytes(of: &prefix, { try read($0, descriptor, eof: true, deadline: deadline) }) else { return nil }
        let length = Int(UInt32(bigEndian: prefix))
        guard (1...limit).contains(length) else { throw framingError() }
        var data = Data(count: length)
        guard try data.withUnsafeMutableBytes({ try read($0, descriptor, eof: false, deadline: deadline) }), let value = WireJSON.decode(data) else { throw framingError() }
        return value
    }
    private func read(_ buffer: UnsafeMutableRawBufferPointer, _ fd: Int32, eof: Bool, deadline: UInt64?) throws -> Bool {
        var offset = 0
        while offset < buffer.count {
            try checkDeadline(deadline)
            let result = Darwin.recv(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
            if result > 0 { offset += result }
            else if result == 0 { if eof && offset == 0 { return false }; throw framingError() }
            else if errno == EAGAIN { try wait(fd, event: Int16(POLLIN), deadline: deadline) }
            else if errno != EINTR { throw systemFailure("receive") }
        }
        return true
    }
    func writeJSON(_ value: JSONValue, _ descriptor: Int32, limit: Int, deadline: UInt64?) throws {
        let data = try JSONEncoder().encode(value)
        guard (1...limit).contains(data.count) else { throw framingError() }
        var length = UInt32(data.count).bigEndian
        try withUnsafeBytes(of: &length) { header in
            try data.withUnsafeBytes { payload in
                try withUnsafeTemporaryAllocation(of: iovec.self, capacity: 2) { vectors in
                    vectors[0] = iovec(iov_base: .init(mutating: header.baseAddress), iov_len: header.count)
                    vectors[1] = iovec(iov_base: .init(mutating: payload.baseAddress), iov_len: payload.count)
                    var first = 0
                    while first < 2 {
                        try checkDeadline(deadline)
                        var sent = Darwin.writev(descriptor, vectors.baseAddress! + first, Int32(2 - first))
                        if sent < 0 {
                            if errno == EAGAIN { try wait(descriptor, event: Int16(POLLOUT), deadline: deadline) }
                            else if errno != EINTR { throw systemFailure("send") }; continue
                        }
                        guard sent > 0 else { throw disconnected() }
                        while first < 2 && sent >= vectors[first].iov_len { sent -= vectors[first].iov_len; first += 1 }
                        if sent > 0 { vectors[first].iov_base += sent; vectors[first].iov_len -= sent }
                    }
                }
            }
        }
    }

    private func checkDeadline(_ deadline: UInt64?) throws {
        if let deadline, DispatchTime.now().uptimeNanoseconds >= deadline { throw MCLError(code: .timeout, message: "IPC timed out.") }
    }
}

final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var cancelled: Bool { lock.withLock { flag } }
    func cancel() { lock.withLock { flag = true } }
}

private func withAddress<T>(_ addr: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) rethrows -> T {
    try withUnsafePointer(to: addr) { try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(addr.sun_len)) } }
}
private func bind(_ descriptor: Int32, to address: sockaddr_un) -> Int32 {
    var error: Int32 = 0
    withAddress(address) { pointer, size in
        if Darwin.bind(descriptor, pointer, size) != 0 { error = errno }
        return ()
    }
    return error
}
private func reclaimDeadSocket(directory: Int32, name: String, address: sockaddr_un) throws -> Bool {
    var existing = stat()
    guard retryInterrupted({ fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) }) == 0,
          existing.st_mode & S_IFMT == S_IFSOCK, existing.st_uid == geteuid() else { return false }

    var descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw systemFailure("socket probe") }
    defer { if descriptor >= 0 { Darwin.close(descriptor) } }
    let flags = retryInterrupted { fcntl(descriptor, F_GETFL) }
    guard flags >= 0,
          retryInterrupted({ fcntl(descriptor, F_SETFD, FD_CLOEXEC) }) == 0,
          retryInterrupted({ fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }) == 0 else {
        throw systemFailure("configure socket probe")
    }
    var result: Int32 = -1
    var connectError: Int32 = 0
    repeat {
        result = withAddress(address) { pointer, size in Darwin.connect(descriptor, pointer, size) }
        if result != 0 { connectError = errno }
    } while result != 0 && connectError == EINTR
    Darwin.close(descriptor); descriptor = -1
    let dead = result != 0 && connectError == ECONNREFUSED
    guard dead else { return false }

    var current = stat()
    guard retryInterrupted({ fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) }) == 0,
          current.st_dev == existing.st_dev, current.st_ino == existing.st_ino,
          current.st_mode & S_IFMT == S_IFSOCK, current.st_uid == geteuid() else { return false }
    guard retryInterrupted({ unlinkat(directory, name, 0) }) == 0 else { throw systemFailure("unlink stale IPC socket") }
    return true
}
private func after(seconds: UInt64) -> UInt64 { DispatchTime.now().uptimeNanoseconds + seconds * 1_000_000_000 }
private func peerUID(_ fd: Int32) throws -> uid_t {
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw unauthorized() }; return uid
}
private func validIdentity(_ value: String) -> Bool { (1...256).contains(value.utf8.count) && !containsProtocolControl(value) }
private func validToken(_ value: String) -> Bool { (1...1024).contains(value.utf8.count) }
private func equalSecret(_ left: String, _ right: String) -> Bool {
    let lhs = Array(left.utf8), rhs = Array(right.utf8)
    var diff = lhs.count ^ rhs.count
    for index in 0..<max(lhs.count, rhs.count) { diff |= Int((index < lhs.count ? lhs[index] : 0) ^ (index < rhs.count ? rhs[index] : 0)) }
    return diff == 0
}
private func withDirectoryLock<T>(_ directory: Int32, _ body: () throws -> T) throws -> T {
    guard retryInterrupted({ flock(directory, LOCK_EX) }) == 0 else { throw systemFailure("lock IPC directory") }
    defer { _ = retryInterrupted { flock(directory, LOCK_UN) } }; return try body()
}
private func unlinkIfOwned(_ directory: Int32, _ name: String, _ identity: stat) {
    var current = stat()
    if retryInterrupted({ fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) }) == 0, current.st_dev == identity.st_dev, current.st_ino == identity.st_ino, current.st_mode & S_IFMT == S_IFSOCK {
        unlinkat(directory, name, 0)
    }
}
func retryInterrupted(_ operation: () -> Int32) -> Int32 {
    var result: Int32
    repeat { result = operation() } while result == -1 && errno == EINTR
    return result
}
func offload<T: Sendable>(_ queue: DispatchQueue, _ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in queue.async { continuation.resume(with: Result(catching: operation)) } }
}
private func disconnected() -> MCLError { .init(code: .brokerUnavailable, message: "IPC disconnected.") }
private func framingError() -> MCLError { .init(code: .invalidRequest, message: "Invalid or incomplete IPC frame.") }
private func unauthorized() -> MCLError { .init(code: .unauthorized, message: "IPC authentication failed.") }
private func systemFailure(_ operation: String, _ code: Int32 = errno) -> MCLError {
    .init(code: .brokerUnavailable, message: "IPC \(operation) failed (errno \(code)).")
}
private extension String {
    func drop(whileTrailing char: Character) -> String { String(reversed().drop(while: { $0 == char }).reversed()) }
}
