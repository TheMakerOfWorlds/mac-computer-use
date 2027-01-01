#if MCL_INTEGRATED_TRANSPORTS
import AppKit
import Foundation
import MCLContracts
import MCLProtocol
import Synchronization

@MainActor final class HostSocketService: NSObject {
    typealias ResolveLane = @Sendable (String) -> LaneKind?
    private let runtime: BrokerRuntime
    private let listener: UnixSocketServer
    private let resolveLane: ResolveLane
    private final class SendableHandshake: Sendable { let id = Mutex<UUID?>(nil) }
    private let handshake: SendableHandshake
    private var acceptTask: Task<Void, Never>?
    private var clients: [UUID: (task: Task<Void, Never>, socket: UnixSocketConnection)] = [:]

    nonisolated static func laneKind(_ lane: String) -> LaneKind? {
        switch lane {
        case "desktop": return .desktop
        case "chrome": return .chrome
        case "chrome-headless": return .chromeHeadless
        case "unified": return .unified
        default:
            for (prefix, kind): (String, LaneKind) in [("chrome-headless-", .chromeHeadless), ("chrome-", .chrome), ("profile:", .chrome), ("worker:", .chromeHeadless), ("vm:", .vm), ("remote:", .remote)] where lane.hasPrefix(prefix) {
                let id = lane.dropFirst(prefix.count)
                return id.wholeMatch(of: /[a-z][a-z0-9-]{0,31}/) == nil ? nil : kind
            }
            return nil
        }
    }

    init(runtime: BrokerRuntime, path: String, resolveLane: @escaping ResolveLane = HostSocketService.laneKind) throws {
        guard runtime.state.snapshot().role == .host else { throw BrokerState.denied }
        self.runtime = runtime
        self.resolveLane = resolveLane
        let state = runtime.state
        let witness = SendableHandshake()
        self.handshake = witness
        listener = try UnixSocketServer(path: path) { id, token, lane, surface in
            let paired = state.authenticatedID(clientID: id, token: token)
            guard resolveLane(lane ?? "desktop") != nil, surface == nil || surface == .compact, let paired else { return false }
            witness.id.withLock { $0 = paired }
            return true
        }
        super.init()
    }

    static func defaultPath() throws -> String {
        if let directory = ProcessInfo.processInfo.environment["MCL_STATE_DIR"] { return (directory as NSString).appendingPathComponent("broker.sock") }
        return try UnixSocketIPC.socketPath()
    }

    func start() {
        guard acceptTask == nil else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(stop), name: NSApplication.willTerminateNotification, object: nil)
        acceptTask = Task {
            while !Task.isCancelled {
                do {
                    let socket = try await listener.accept()
                    let laneID = socket.requestedLane ?? "desktop"
                    let paired = handshake.id.withLock { id in defer { id = nil }; return id }
                    guard !Task.isCancelled, clients.count < 64, let id = paired, let lane = resolveLane(laneID),
                          let connection = try? runtime.acceptVerifiedClient(id: id, lane: lane, laneID: laneID, surface: socket.requestedSurface ?? .compact) else {
                        socket.close(); continue
                    }
                    let key = UUID()
                    let task = Task {
                        let context = SessionContext(clientID: id.uuidString, laneID: laneID, laneKind: lane, surface: socket.requestedSurface ?? .compact)
                        let server = MCPStdioServer(context: context, executor: connection)
                        try? await InboxTask.$clientConnected.withValue({ socket.peerConnected }) {
                            try await server.run(read: {
                                guard let message = try await socket.receive() else { return nil }
                                return try JSONEncoder().encode(message) + Data([10])
                            }, write: { frame in try await socket.send(JSONDecoder().decode(JSONValue.self, from: frame)) })
                        }
                        socket.close()
                        await connection.close()
                        clients.removeValue(forKey: key)
                    }
                    clients[key] = (task, socket)
                } catch { if !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) } }
            }
        }
    }

    @objc func stop() {
        NotificationCenter.default.removeObserver(self)
        acceptTask?.cancel(); listener.close(); acceptTask = nil
        for client in clients.values { client.task.cancel(); client.socket.close() }
    }

}
#endif
