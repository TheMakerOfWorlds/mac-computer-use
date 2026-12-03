import Darwin
import Foundation
import MCLContracts
import MCLVirtualization

@main enum LanesVM {
    static let usage = """
    lanes-vm list | status ID | start ID | login ID | delete ID | mcp ID
    lanes-vm create ID [--cpu N] [--memory MiB] [--disk GiB] [--ipsw PATH]
    lanes-vm stop ID [--suspend|--pause|--shutdown]
    lanes-vm pair ID [--guest-key PATH]
    lanes-vm guest-enroll ID --host-key PATH
    lanes-vm --role guest [--vsock-port N]
    lanes-vm --self-test | daemon
    Create installs the local IPSW or downloads Apple's latest supported IPSW. Ctrl-C cancels.
    Transfer only host-public.key and guest-public.key over a trusted operator channel.
    Guest mode is a single authenticated connection: wire its stdout/stdin to the guest-role MCP daemon.
    Set MCL_VM_ROOT for a separate private store. No TCP listener or automatic console.
    """

    static func invalid(_ text: String) -> MCLError { MCLError(code: .invalidRequest, message: text) }
    static func output<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try FileHandle.standardOutput.write(contentsOf: encoder.encode(value) + Data([10]))
    }

    @MainActor static func main() async {
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch {
            let failure = error as? MCLError ?? MCLError(code: error is CancellationError ? .cancelled : .internalError, message: error.localizedDescription)
            FileHandle.standardError.write(Data("\(failure.code.rawValue): \(failure.message)\n".utf8))
            exit(failure.code == .invalidRequest ? EX_USAGE : EXIT_FAILURE)
        }
    }

    static func options(_ args: ArraySlice<String>, allowed: Set<String>) throws -> [String: String] {
        var parsed: [String: String] = [:], iterator = args.makeIterator()
        while let flag = iterator.next() {
            guard allowed.contains(flag), parsed[flag] == nil, let value = iterator.next(), !value.isEmpty, !value.hasPrefix("--") else { throw invalid("Invalid or duplicate option: \(flag)") }
            parsed[flag] = value
        }
        return parsed
    }

    @MainActor static func run(_ args: [String]) async throws {
        guard let op = args.first else { throw invalid(usage) }
        if args == ["--help"] || args == ["help"] { print(usage); return }
        if args == ["--self-test"] { try await selfTest(); return }
        if op == "--role" {
            guard args.dropFirst().first == "guest" else { throw invalid(usage) }
            let opts = try options(args.dropFirst(2), allowed: ["--vsock-port"])
            guard let port = UInt32(opts["--vsock-port"] ?? "5120") else { throw invalid("Invalid vsock port") }
            try guestBridge(port: port); return
        }
        if op == "guest-enroll" {
            guard args.count == 4 else { throw invalid(usage) }
            let opts = try options(args.dropFirst(2), allowed: ["--host-key"])
            guard let path = opts["--host-key"] else { throw invalid(usage) }
            let url = try VMGuestEnrollment.enroll(id: args[1], hostPublicKey: readPublicKey(URL(fileURLWithPath: path)))
            try output(["guestPublicKeyFile": url.path]); return
        }
        let root = ProcessInfo.processInfo.environment["MCL_VM_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? VMManifestStore.defaultRoot
        let store = try VMManifestStore(root: root)
        if args == ["daemon"] { _ = setsid(); try SupervisorIPC.daemon(store: store); return }
        if op == "create" {
            guard args.count >= 2 else { throw invalid(usage) }
            let opts = try options(args.dropFirst(2), allowed: ["--cpu", "--disk", "--memory", "--ipsw"])
            var manifest = VMManifest(id: args[1]); try VMManifestStore.validateID(manifest.id)
            func number(_ key: String, _ fallback: Int) throws -> Int {
                guard let raw = opts[key] else { return fallback }
                guard let value = Int(raw), value > 0 else { throw invalid("Expected positive integer for \(key)") }; return value
            }
            manifest.cpuCount = try number("--cpu", manifest.cpuCount); manifest.diskGiB = try number("--disk", manifest.diskGiB)
            manifest.memoryMiB = try number("--memory", manifest.memoryMiB)
            let progress = ProgressPrinter()
            let installation = Task { try await VMProvisioner.create(manifest, store: store, localIPSW: opts["--ipsw"].map { URL(fileURLWithPath: $0) }) { progress.report($0, $1) } }
            let signals = SupervisorIPC.terminationSignals { installation.cancel() }
            defer { for source in signals { source.cancel() } }
            do { try await installation.value }
            catch { if installation.isCancelled { throw CancellationError() }; throw error }
            try output(["id": manifest.id, "hostPublicKeyFile": try store.paths(manifest.id).directory.appendingPathComponent("host-public.key").path]); return
        }
        var command = VMCommand(operation: op)
        if args != ["list"] {
            guard args.count >= 2 else { throw invalid(usage) }
            let id = args[1]; try VMManifestStore.validateID(id); command.id = id
            switch op {
            case "status", "start", "login", "delete", "mcp": guard args.count == 2 else { throw invalid(usage) }
            case "stop":
                guard args.count == 2 || (args.count == 3 && ["--suspend", "--pause", "--shutdown"].contains(args[2])) else { throw invalid(usage) }
                command.mode = args.count == 3 ? String(args[2].dropFirst(2)) : "suspend"
            case "pair":
                let opts = try options(args.dropFirst(2), allowed: ["--guest-key"])
                let file = try opts["--guest-key"].map { URL(fileURLWithPath: $0) } ?? store.paths(id).directory.appendingPathComponent("guest-public.key")
                command.guestKey = try readPublicKey(file)
            default: throw invalid(usage)
            }
        }
        let stream: VMStream?
        do { stream = try SupervisorIPC.connect(root) }
        catch where SupervisorIPC.absent(error) {
            if op == "start" { stream = try await launchSupervisor(root: root) } else { stream = nil }
        }
        if op == "mcp" {
            guard let stream else { throw MCLError(code: .guestAsleep, message: "Start the VM before opening MCP") }
            if let error = try SupervisorIPC.send(command, over: stream).error { throw error }
            try stdio(send: { try stream.writePacket($0, limit: VsockAuthChannel.maxMessageBytes) },
                      receive: { try stream.readPacket(limit: VsockAuthChannel.maxMessageBytes) }, close: { stream.invalidate() })
            return
        }
        let reply: VMReply
        if let stream { reply = try SupervisorIPC.send(command, over: stream) }
        else { reply = await SupervisorIPC.handle(command, supervisor: VMSupervisor(store: store)) }
        if let error = reply.error { throw error }
        if let list = reply.vms { try output(list) }
        else if reply.status != nil { try output(reply) }
        else { try output(["ok": true]) }
    }

    static func readPublicKey(_ file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        guard let key = try handle.read(upToCount: 33), key.count == 32 else { throw invalid("Expected a raw 32-byte public key file") }
        return key
    }

    static func launchSupervisor(root: URL) async throws -> VMStream {
        guard let executable = Bundle.main.executableURL else { throw invalid("Cannot locate lanes-vm") }
        let child = Process(); child.executableURL = executable; child.arguments = ["daemon"]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        try child.run()
        for _ in 0..<80 {
            do { return try SupervisorIPC.connect(root) } catch where SupervisorIPC.absent(error) { try await Task.sleep(for: .milliseconds(50)) }
        }
        throw MCLError(code: .brokerUnavailable, message: "VM supervisor did not start; run lanes-vm daemon for diagnostics")
    }

    static func selfTest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcl-vm-selftest-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VMManifestStore(root: root), id = "self-test"
        let lock = try store.lock(id); var manifest = VMManifest(id: id); manifest.diskGiB = 1
        try store.create(manifest, lock: lock)
        guard try store.load(id) == manifest, try store.diskAllocation(id).logicalBytes == 1 << 30 else { throw invalid("Manifest self-test failed") }
        try await VMChannelSelfTest.run()
        try output(["ok": true, "virtualizationSupported": VMProvisioner.isSupported, "authenticatedSocketpair": true, "vmBooted": false])
    }

    static func guestBridge(port: UInt32) throws {
        let enrollment = try VMGuestEnrollment.load()
        let listener = try GuestVsockListener(port: port)
        let channel = try listener.accept(laneID: enrollment.id, identity: enrollment.identity, pinnedHost: enrollment.pinnedHost)
        try stdio(send: { try channel.sendLine($0) }, receive: { try channel.receiveLine() }, close: { channel.close() })
    }

    static func stdio(send: @escaping @Sendable (Data) throws -> Void, receive: () throws -> Data,
                      close: @escaping @Sendable () -> Void) throws {
        DispatchQueue.global(qos: .utility).async {
            defer { close() }
            var pending = Data(), chunk = [UInt8](repeating: 0, count: 32_768)
            do {
                while true {
                    let count = read(STDIN_FILENO, &chunk, chunk.count)
                    if count < 0 && errno == EINTR { continue }; guard count > 0 else { return }
                    pending.append(contentsOf: chunk.prefix(count))
                    while let newline = pending.firstIndex(of: 10) {
                        try send(Data(pending[...newline])); pending.removeSubrange(...newline)
                    }
                    guard pending.count < VsockAuthChannel.maxMessageBytes else { return }
                }
            } catch { return }
        }
        while true { try FileHandle.standardOutput.write(contentsOf: receive()) }
    }
}

private final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ""
    func report(_ phase: String, _ fraction: Double) {
        lock.withLock {
            let message = "\(phase): \(Int(max(0, min(1, fraction)) * 100))%"
            guard message != last else { return }; last = message
            FileHandle.standardError.write(Data("\(message)\n".utf8))
        }
    }
}
