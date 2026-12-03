import CryptoKit
import Darwin
import Foundation
import MCLContracts
import Synchronization

private func networkBytes<Integer: FixedWidthInteger>(_ value: Integer) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

public final class VMStream: Sendable {
    private let descriptorBox: Mutex<Int32>
    public var descriptor: Int32 { descriptorBox.withLock { $0 } }
    private let onRelease: (@Sendable () -> Void)?
    private let timeoutSeconds: Int

    public convenience init(taking descriptor: Int32, timeoutSeconds: Int = 10) throws {
        try self.init(taking: descriptor, timeoutSeconds: timeoutSeconds, onRelease: nil)
    }

    init(taking descriptor: Int32, timeoutSeconds: Int = 10, onRelease: (@Sendable () -> Void)?) throws {
        guard descriptor >= 0 else { throw posixFailure("open socket") }
        guard (0...Int(Int32.max) / 1000).contains(timeoutSeconds) else {
            close(descriptor); throw posixFailure("invalid socket timeout", EINVAL)
        }
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            let error = posixFailure("configure socket"); close(descriptor); throw error
        }
        self.descriptorBox = Mutex(descriptor)
        self.onRelease = onRelease
        self.timeoutSeconds = timeoutSeconds
    }

    public func closeNow() {
        let fd = descriptorBox.withLock { current -> Int32 in
            let previous = current
            current = -1
            return previous
        }
        if fd >= 0 {
            Darwin.close(fd)
            onRelease?()
        }
    }

    deinit { closeNow() }
    public func invalidate() {
        let fd = descriptor
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }

    private var deadline: UInt64? { timeoutSeconds == 0 ? nil : DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds) * 1_000_000_000 }

    private func remaining(_ deadline: UInt64?) throws -> Int32 {
        guard let deadline else { return -1 }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { throw posixFailure("socket frame timed out", ETIMEDOUT) }
        return Int32(clamping: (deadline - now + 999_999) / 1_000_000)
    }

    private func wait(for events: Int16, until deadline: UInt64?) throws {
        var item = pollfd(fd: descriptor, events: events, revents: 0)
        while true {
            let ready = poll(&item, 1, try remaining(deadline))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw posixFailure("wait for socket", ready == 0 ? ETIMEDOUT : errno) }
            return
        }
    }

    private func readExactly(_ count: Int, until deadline: UInt64?) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < count {
                _ = try remaining(deadline)
                let received = recv(descriptor, buffer.baseAddress!.advanced(by: offset), count - offset, MSG_DONTWAIT)
                if received < 0 && errno == EINTR { continue }
                if received < 0 && errno == EAGAIN { try wait(for: Int16(POLLIN), until: deadline); continue }
                guard received > 0 else { throw posixFailure("receive frame", received == 0 ? ECONNRESET : errno) }
                offset += received
            }
        }
        return data
    }

    public func readPacket(limit: Int) throws -> Data {
        let deadline = deadline
        let header = try readExactly(4, until: deadline)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard count > 0, count <= min(limit, VsockAuthChannel.maxMessageBytes + 16) else { throw MCLError(code: .invalidRequest, message: "Invalid frame length") }
        return try readExactly(count, until: deadline)
    }

    public func writePacket(_ data: Data, limit: Int) throws {
        guard !data.isEmpty, data.count <= min(limit, VsockAuthChannel.maxMessageBytes + 16), let length = UInt32(exactly: data.count) else {
            throw MCLError(code: .invalidRequest, message: "Invalid frame length")
        }
        let packet = networkBytes(length) + data, deadline = deadline
        try packet.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                _ = try remaining(deadline)
                let sent = send(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, MSG_DONTWAIT)
                if sent < 0 && errno == EINTR { continue }
                if sent < 0 && errno == EAGAIN { try wait(for: Int16(POLLOUT), until: deadline); continue }
                guard sent > 0 else { throw posixFailure("send frame", sent == 0 ? EPIPE : errno) }
                offset += sent
            }
        }
    }
}

public enum VsockPeerRole: String, Sendable {
    case host, guest

    func nonce(sequence: UInt64) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: networkBytes(UInt32(self == .host ? 0 : 1)) + networkBytes(sequence))
    }
}

public final class VsockAuthChannel: Sendable {
    public static let maxMessageBytes = 2 * 1024 * 1024
    private let stream: VMStream
    private let outgoing: Direction
    private let incoming: Direction

    final class Direction: @unchecked Sendable {
        let key: SymmetricKey
        let sender: VsockPeerRole
        private let lock = NSLock()
        private var sequence: UInt64

        init(_ key: SymmetricKey, sender: VsockPeerRole, sequence: UInt64 = 0) {
            self.key = key; self.sender = sender; self.sequence = sequence
        }

        func next<Result>(_ body: (ChaChaPoly.Nonce, Data) throws -> Result) throws -> Result {
            try lock.withLock {
                guard sequence < UInt64.max else { throw MCLError(code: .unauthorized, message: "Session expired") }
                let counter = networkBytes(sequence), nonce = try sender.nonce(sequence: sequence)
                sequence += 1
                do { return try body(nonce, counter) }
                catch { sequence = .max; throw error }
            }
        }
    }

    private init(stream: VMStream, role: VsockPeerRole, send: SymmetricKey, receive: SymmetricKey) {
        self.stream = stream
        outgoing = Direction(send, sender: role)
        incoming = Direction(receive, sender: role == .host ? .guest : .host)
    }

    public static func authenticate(stream: VMStream, role: VsockPeerRole, laneID: String,
                                    identity: Curve25519.Signing.PrivateKey, pinnedPeer: Curve25519.Signing.PublicKey) throws -> VsockAuthChannel {
        do {
            try VMManifestStore.validateID(laneID)
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let local = ephemeral.publicKey.rawRepresentation
            let own = identity.publicKey.rawRepresentation
            let peer = pinnedPeer.rawRepresentation
            let isHost = role == .host
            let remote: Data
            if isHost {
                try stream.writePacket(local, limit: 32)
                remote = try stream.readPacket(limit: 32)
            } else {
                remote = try stream.readPacket(limit: 32)
                try stream.writePacket(local, limit: 32)
            }
            let shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: remote))
            // Built step by step: older Swift 6 compilers time out type-checking the single expression.
            var transcript = Data("mcl-vsock/2\0\(laneID)\0".utf8)
            for part: Data in isHost ? [own, peer, local, remote] : [peer, own, remote, local] { transcript.append(part) }
            let hostProof = Data("host\0".utf8) + transcript
            let guestProof = Data("guest\0".utf8) + transcript
            func verify(_ message: Data) throws {
                let signature = try stream.readPacket(limit: 64)
                guard pinnedPeer.isValidSignature(signature, for: message) else {
                    throw MCLError(code: .unauthorized, message: "Guest/host enrollment does not match this lane")
                }
            }
            if isHost {
                try verify(guestProof)
                try stream.writePacket(identity.signature(for: hostProof), limit: 64)
            } else {
                try stream.writePacket(identity.signature(for: guestProof), limit: 64)
                try verify(hostProof)
            }
            let salt = Data(SHA256.hash(data: transcript))
            func key(_ label: String) -> SymmetricKey {
                shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data(label.utf8), outputByteCount: 32)
            }
            let channel = VsockAuthChannel(stream: stream, role: role, send: key(isHost ? "h2g" : "g2h"), receive: key(isHost ? "g2h" : "h2g"))
            let confirmation = Data("authenticated".utf8)
            if isHost {
                guard try channel.open() == confirmation else { throw MCLError(code: .unauthorized, message: "Missing key confirmation") }
            } else { try channel.seal(confirmation) }
            return channel
        } catch { stream.invalidate(); throw error }
    }

    private func seal(_ data: Data) throws {
        try outgoing.next { nonce, counter in
            let box = try ChaChaPoly.seal(data, using: outgoing.key, nonce: nonce, authenticating: counter)
            try stream.writePacket(box.ciphertext + box.tag, limit: Self.maxMessageBytes + 16)
        }
    }

    private func open() throws -> Data {
        try incoming.next { nonce, counter in
            let frame = try stream.readPacket(limit: Self.maxMessageBytes + 16)
            guard frame.count >= 16 else { throw MCLError(code: .invalidRequest, message: "Truncated encrypted frame") }
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: frame.dropLast(16), tag: frame.suffix(16))
            return try ChaChaPoly.open(box, using: incoming.key, authenticating: counter)
        }
    }

    private static func validateLine(_ line: Data) throws {
        guard line.count <= maxMessageBytes, line.last == 10, !line.dropLast().contains(10),
              let object = try JSONSerialization.jsonObject(with: line) as? [String: Any], object["jsonrpc"] as? String == "2.0" else {
            throw MCLError(code: .invalidRequest, message: "Expected one newline-terminated MCP JSON-RPC object")
        }
    }

    public func sendLine(_ line: Data) throws {
        try Self.validateLine(line)
        do { try seal(line) } catch { stream.invalidate(); throw error }
    }

    public func receiveLine() throws -> Data {
        do { let line = try open(); try Self.validateLine(line); return line } catch { stream.invalidate(); throw error }
    }

    public func close() { stream.invalidate() }
}

public final class GuestVsockListener: Sendable {
    private let listener: VMStream

    public init(port: UInt32 = 5120) throws {
        guard port > 1023 && port < UInt32.max else { throw MCLError(code: .invalidRequest, message: "Invalid guest port") }
        listener = try VMStream(taking: socket(AF_VSOCK, SOCK_STREAM, 0), timeoutSeconds: 0)
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_cid = VMADDR_CID_ANY
        address.svm_port = port
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener.descriptor, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
        }
        guard result == 0, listen(listener.descriptor, 8) == 0 else { throw posixFailure("listen on guest vsock") }
    }

    public func accept(laneID: String, identity: Curve25519.Signing.PrivateKey, pinnedHost: Curve25519.Signing.PublicKey,
                       timeoutMilliseconds: Int32 = -1) throws -> VsockAuthChannel {
        if timeoutMilliseconds >= 0 {
            var item = pollfd(fd: listener.descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, timeoutMilliseconds)
            guard ready != 0 else { throw MCLError(code: .timeout, message: "No pending guest connection") }
            guard ready > 0 else { throw posixFailure("poll guest vsock") }
        }
        var address = sockaddr_vm()
        var length = socklen_t(MemoryLayout<sockaddr_vm>.size)
        let descriptor = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener.descriptor, $0, &length) }
        }
        let stream = try VMStream(taking: descriptor)
        guard address.svm_family == AF_VSOCK, address.svm_cid == VMADDR_CID_HOST else {
            throw MCLError(code: .unauthorized, message: "Expected host vsock peer")
        }
        return try .authenticate(stream: stream, role: .guest, laneID: laneID, identity: identity, pinnedPeer: pinnedHost)
    }
}

func backgroundIO<Result: Sendable>(_ work: @escaping @Sendable () throws -> Result) async throws -> Result {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(with: Swift.Result(catching: work)) }
    }
}

public enum VMChannelSelfTest {
    public static func run() async throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw posixFailure("socketpair") }
        let host = try VMStream(taking: descriptors[0]), guest = try VMStream(taking: descriptors[1])
        let hostKey = Curve25519.Signing.PrivateKey(), guestKey = Curve25519.Signing.PrivateKey()
        let line = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n".utf8)
        async let reply: Void = backgroundIO {
            let channel = try VsockAuthChannel.authenticate(stream: guest, role: .guest, laneID: "self-test", identity: guestKey, pinnedPeer: hostKey.publicKey)
            try channel.sendLine(channel.receiveLine())
        }
        try await backgroundIO {
            let channel = try VsockAuthChannel.authenticate(stream: host, role: .host, laneID: "self-test", identity: hostKey, pinnedPeer: guestKey.publicKey)
            try channel.sendLine(line)
            guard try channel.receiveLine() == line else { throw MCLError(code: .internalError, message: "MCP round trip failed") }
        }
        try await reply
    }
}
