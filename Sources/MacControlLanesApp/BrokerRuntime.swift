import Foundation
import MCLContracts
import Observation
import Synchronization

struct BrokerDependencies: Sendable {
    let observer: any DesktopObserverProtocol
    let input: any DesktopInputProtocol
    let browser: any BrowserEngineProtocol
    let vm: any VMSupervisorProtocol
    let router: any AppRouterProtocol
    let toolExecutor: any MCPToolExecutorProtocol
    var retire: @MainActor @Sendable (SessionContext) async -> Void = { _ in }
    /// Host-only hook the desktop observers consult when the session is locked (nil ⇒ unchanged behaviour).
    var lockedSessionRelay: LockedSessionRelay? = nil
}

enum BrokerRole: String, Sendable { case host, guest }

enum BrokerEvent: String, Sendable {
    case started, paused, resumed, paired, revoked, revokedAll, connected, disconnected, refused
}

struct BrokerActivity: Sendable {
    let time: Date
    let event: BrokerEvent
}

private struct ActivityRing: Sendable {
    static let capacity = 48
    private var entries: [BrokerActivity] = []
    private var oldest = 0

    mutating func append(_ event: BrokerEvent) {
        let entry = BrokerActivity(time: .now, event: event)
        if entries.count < Self.capacity { entries.append(entry) } else {
            entries[oldest] = entry
            oldest = (oldest + 1) % Self.capacity
        }
    }

    var chronological: [BrokerActivity] {
        guard oldest != 0 else { return entries }
        return Array(entries[oldest...] + entries[..<oldest])
    }
}

struct BrokerSnapshot: Sendable {
    var isPaused = false
    var activeSessions = 0
    var pairedClients = 0
    var allowForegroundDefault = true
    let role: BrokerRole
    var sessionState: GUISessionState = .unknown
    var permissions = PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown)
    var vm: VMLifecycleState = .notConfigured
    fileprivate var activity = ActivityRing()
    var recentActivity: [BrokerActivity] { activity.chronological }

    // Explicit, because older Swift 6 compilers make the memberwise initializer fileprivate (the `activity` ring is).
    init(isPaused: Bool = false, pairedClients: Int = 0, allowForegroundDefault: Bool = true, role: BrokerRole) {
        self.isPaused = isPaused
        self.pairedClients = pairedClients
        self.allowForegroundDefault = allowForegroundDefault
        self.role = role
    }
}

@MainActor @Observable
final class BrokerState {
    static let activityLimit = ActivityRing.capacity
    private nonisolated let storage: Mutex<BrokerSnapshot>
    private nonisolated let handshakeClients = Mutex<(clients: [String: UUID], local: UUID?)>(([:], nil))
    private let store: PairingStore
    private var ledger: PairingLedger
    private var sessions: [UUID: SessionContext] = [:]
    @ObservationIgnored fileprivate var onDisconnect: (UUID, SessionContext) -> Void = { _, _ in }
    @ObservationIgnored fileprivate var onPause: () -> Void = {}

    init(role: BrokerRole, store: PairingStore) throws {
        self.store = store
        let ledger = try store.load()
        self.ledger = ledger
        storage = Mutex(BrokerSnapshot(isPaused: ledger.paused, pairedClients: ledger.pairedCount, allowForegroundDefault: true, role: role))
        publish(.started)
    }

    nonisolated func snapshot() -> BrokerSnapshot { storage.withLock { $0 } }

    var current: BrokerSnapshot {
        access(keyPath: \.current)
        return snapshot()
    }

    var isPaused: Bool { current.isPaused }
    var activeSessions: Int { current.activeSessions }
    var pairedClients: Int { current.pairedClients }
    var allowForegroundDefault: Bool { current.allowForegroundDefault }
    var role: BrokerRole { current.role }
    var sessionState: GUISessionState { current.sessionState }
    var permissions: PermissionSnapshot { current.permissions }
    var recentActivity: [BrokerActivity] { current.recentActivity }

    var localCLIPaired: Bool {
        handshakeClients.withLock { $0.local != nil }
    }

    private func update(_ change: (inout BrokerSnapshot) -> Void) {
        withMutation(keyPath: \.current) { storage.withLock { change(&$0) } }
    }

    private func publish(_ event: BrokerEvent) {
        switch event {
        case .started, .paused, .resumed, .paired, .revoked, .revokedAll:
            handshakeClients.withLock { $0 = ledger.paused ? ([:], nil) : (ledger.clients, ledger.localCLI) }
        default: break
        }
        update { snapshot in
            snapshot.isPaused = ledger.paused
            snapshot.activeSessions = sessions.count
            snapshot.pairedClients = ledger.pairedCount
            snapshot.activity.append(event)
        }
    }

    func report(_ report: SystemStatusReport, vmState: VMLifecycleState) {
        update {
            $0.permissions = report.permissions
            $0.sessionState = report.sessionState
            $0.vm = vmState
        }
    }

    func setPaused(_ paused: Bool) throws {
        var next = ledger
        next.paused = paused
        if paused { ledger = next; onPause(); publish(.paused) }
        try store.save(next)
        if !paused { ledger = next; publish(.resumed) }
    }

    func approveClient() throws -> (id: UUID, token: String) {
        guard !ledger.paused else { throw Self.denied }
        guard ledger.clients.count < PairingStore.maximumClients else {
            throw MCLError(code: .busy, message: "Revoke unused clients before pairing another.")
        }
        let token = PairingStore.newToken(), id = UUID()
        var next = ledger
        next.clients[PairingStore.digest(token)] = id
        try store.save(next)
        ledger = next
        publish(.paired)
        return (id, token)
    }

    func pairLocalCLI(config: URL, installCredential: @MainActor (String, URL) throws -> Void = PairingStore.installLocalCredential) throws {
        guard snapshot().role == .host, !ledger.paused else { throw Self.denied }
        let previousLedger = ledger
        let previous = ledger.localCLI, token = PairingStore.newToken(), id = UUID()
        var next = ledger
        next.clients = next.clients.filter { $0.value != previous }
        guard next.clients.count < PairingStore.maximumClients else { throw MCLError(code: .busy, message: "Pairing limit reached.") }
        next.localCLI = id; next.clients[PairingStore.digest(token)] = id
        try store.save(next)
        do {
            try installCredential(token, config)
        } catch {
            try? store.save(previousLedger)
            throw error
        }
        ledger = next
        for (key, context) in sessions where context.clientID == previous?.uuidString { disconnect(key) }
        publish(.paired)
    }

    /// Pairs the same user's local `lanesctl` automatically when it has no working credential, so the desktop lane
    /// can connect without a menu click. Returns true when a new credential was installed.
    @discardableResult
    func ensureLocalCLIPaired(config: URL) throws -> Bool {
        guard snapshot().role == .host, !ledger.paused else { return false }
        let tokenURL = config.appendingPathComponent("clients/lanesctl.token")
        if let raw = try? String(contentsOf: tokenURL, encoding: .utf8),
           authenticate(clientID: "lanesctl", token: raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return false
        }
        try pairLocalCLI(config: config)
        return true
    }

    func revoke(_ id: UUID? = nil) throws {
        if id == nil || id == ledger.localCLI { ledger.localCLI = nil }
        ledger.clients = ledger.clients.filter { id != nil && $0.value != id }
        if id == nil || ledger.guestHost?.id == id { ledger.guestHost?.revoked = true }
        for (key, context) in sessions where id == nil || context.clientID == id?.uuidString { disconnect(key) }
        publish(id == nil ? .revokedAll : .revoked)
        do { try store.save(ledger) } catch {
            try? setPaused(true)
            throw error
        }
    }

    func connect(token: String, lane: LaneKind, laneID: String, surface: MCPSurface, allowForeground: Bool, allowClipboard: Bool = true) throws -> UUID {
        guard !ledger.paused, token.utf8.count == 44,
              let client = ledger.clients[PairingStore.digest(token)] else { throw Self.denied }
        if snapshot().role == .guest, lane != .desktop || laneID != "desktop" { throw Self.denied }
        return try startSession(client: client, lane: lane, laneID: laneID, surface: surface, allowForeground: allowForeground, allowClipboard: allowClipboard)
    }

    nonisolated func authenticate(clientID: String, token: String) -> Bool {
        authenticatedID(clientID: clientID, token: token) != nil
    }

    nonisolated func authenticatedID(clientID: String, token: String) -> UUID? {
        guard token.utf8.count == 44 else { return nil }
        let digest = PairingStore.digest(token)
        return handshakeClients.withLock { snapshot in
            guard let id = snapshot.clients[digest], id == (clientID == "lanesctl" ? snapshot.local : UUID(uuidString: clientID)) else { return nil }
            return id
        }
    }

    fileprivate func connectVerifiedClient(_ id: UUID, lane: LaneKind, laneID: String, surface: MCPSurface) throws -> UUID {
        guard snapshot().role == .host, !ledger.paused, ledger.clients.values.contains(id) else { throw Self.denied }
        return try startSession(client: id, lane: lane, laneID: laneID, surface: surface, allowForeground: true)
    }

    fileprivate func connectVerifiedHost(_ publicKey: Data) throws -> UUID {
        guard !ledger.paused, snapshot().role == .guest, publicKey.count == 32 else { throw Self.denied }
        let digest = PairingStore.digest(publicKey.base64EncodedString())
        if ledger.guestHost?.digest != digest {
            var next = ledger
            next.guestHost = .init(digest: digest, id: UUID(), revoked: false)
            try store.save(next)
            if let previous = ledger.guestHost {
                for (key, context) in sessions where context.clientID == previous.id.uuidString { disconnect(key) }
            }
            ledger = next
            publish(.paired)
        }
        guard let host = ledger.guestHost, !host.revoked else { throw Self.denied }
        return try startSession(client: host.id, lane: .desktop, laneID: "desktop", surface: .compact, allowForeground: true, allowClipboard: true)
    }

    private func startSession(client: UUID, lane: LaneKind, laneID: String, surface: MCPSurface, allowForeground: Bool, allowClipboard: Bool = true) throws -> UUID {
        guard sessions.count < 256 else { throw MCLError(code: .busy, message: "Session limit reached.") }
        let id = UUID()
        let foreground = allowForeground && snapshot().allowForegroundDefault
        let context = SessionContext(clientID: client.uuidString, laneID: laneID, laneKind: lane,
                                     surface: surface, allowForeground: foreground,
                                     allowClipboard: allowClipboard && [.desktop, .unified].contains(lane),
                                     generation: UInt64.random(in: 1...UInt64.max))
        sessions[id] = context
        publish(.connected)
        return id
    }

    func disconnect(_ session: UUID) {
        if let context = sessions.removeValue(forKey: session) { onDisconnect(session, context); publish(.disconnected) }
    }

    func authorize(_ session: UUID, mutation: Bool) throws -> SessionContext {
        guard let context = sessions[session], !(mutation && ledger.paused) else {
            publish(.refused)
            throw Self.denied
        }
        return context
    }

    nonisolated static var denied: MCLError { MCLError(code: .unauthorized, message: "Client or operation is not authorized.") }
}

@MainActor
final class BrokerRuntime {
    let state: BrokerState
    let directory: URL
    /// Opt-in locked use (default OFF). Host role only; guest/VM/remote brokers never create one.
    let lockedUse: LockedUseCoordinator?
    private let dependencies: BrokerDependencies
    private var refreshing = false
    private struct Pending {
        let session: UUID, mutation: Bool, task: Task<MCPCallResult, Never>
    }
    private var pending: [UUID: Pending] = [:]

    init(directory: URL, role: BrokerRole, dependencies: BrokerDependencies, bundleID: String = MCLConstants.devBundleID) throws {
        self.directory = directory
        self.dependencies = dependencies
        let state = try BrokerState(role: role, store: PairingStore(directory: directory))
        self.state = state
        if role == .host {
            let coordinator = LockedUseCoordinator.live(directory: directory, bundleID: bundleID) { state.snapshot().isPaused }
            dependencies.lockedSessionRelay?.bind { [weak coordinator] context in
                try await coordinator?.prepareLockedTurn(for: context) ?? false
            }
            lockedUse = coordinator
        } else {
            lockedUse = nil
        }
        state.onPause = { [weak self] in
            self?.lockedUse?.brokerPaused()
            self?.pending.values.filter(\.mutation).forEach { $0.task.cancel() }
        }
        state.onDisconnect = { [weak self] session, context in
            self?.lockedUse?.clientDisconnected(context)
            let calls = self?.pending.values.filter { $0.session == session } ?? []
            calls.forEach { $0.task.cancel() }
            Task {
                for call in calls { _ = await call.task.value }
                await dependencies.retire(context)
            }
        }
    }

    func refreshStatus() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let report = await dependencies.observer.currentStatus()
        let vmState = state.snapshot().role == .host ? await dependencies.vm.listVMs().first?.state ?? report.vm.state : .notConfigured
        state.report(report, vmState: vmState)
    }

    func connect(token: String, lane: LaneKind = .desktop, laneID: String = "desktop", surface: MCPSurface = .compact,
                 allowForeground: Bool = true, allowClipboard: Bool = true) throws -> BrokerConnection {
        let id = try state.connect(token: token, lane: lane, laneID: laneID, surface: surface, allowForeground: allowForeground, allowClipboard: allowClipboard)
        return BrokerConnection(id: id, runtime: self)
    }

    func acceptVerifiedGuestHost(publicKey: Data) throws -> BrokerConnection {
        try BrokerConnection(id: state.connectVerifiedHost(publicKey), runtime: self)
    }

    func acceptVerifiedClient(id: UUID, lane: LaneKind, laneID: String, surface: MCPSurface) throws -> BrokerConnection {
        try BrokerConnection(id: state.connectVerifiedClient(id, lane: lane, laneID: laneID, surface: surface), runtime: self)
    }

    fileprivate func list(_ session: UUID) async -> [MCPToolDefinition] {
        guard let context = try? state.authorize(session, mutation: false) else { return [] }
        let tools = await dependencies.toolExecutor.listTools(context: context)
        guard (try? state.authorize(session, mutation: false)) != nil else { return [] }
        return state.snapshot().role == .guest ? tools.filter { Self.guestTools.contains($0.name) } : tools
    }

    fileprivate func call(_ name: String, arguments: [String: JSONValue], session: UUID) async -> MCPCallResult {
        do {
            let mutation = !Self.passiveTools.contains(name)
            let context = try state.authorize(session, mutation: mutation)
            if state.snapshot().role == .guest {
                guard Self.guestTools.contains(name), context.laneKind == .desktop, context.laneID == "desktop" else { throw BrokerState.denied }
            }
            let tracksLockedUse = context.laneKind == .desktop && lockedUse != nil
            if tracksLockedUse { lockedUse?.callStarted() }
            defer { if tracksLockedUse { lockedUse?.callFinished() } }
            let key = UUID()
            let task = Task { [dependencies] in
                guard !Task.isCancelled else { return MCPCallResult.error(BrokerState.denied) }
                return await dependencies.toolExecutor.callTool(name: name, arguments: arguments, context: context)
            }
            pending[key] = Pending(session: session, mutation: mutation, task: task)
            defer { pending.removeValue(forKey: key) }
            let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            // A send may already have left. Hiding its outcome would invite a second one.
            if name == "inbox", InboxSend.isSend(arguments) { return result }
            _ = try state.authorize(session, mutation: mutation)
            if name == "status", [.desktop, .unified].contains(context.laneKind), !result.isError,
               let structured = result.structuredContent,
               let report = try? JSONDecoder().decode(SystemStatusReport.self, from: JSONEncoder().encode(structured)) {
                state.report(report, vmState: report.vm.state)
                return Self.statusResult(state.snapshot(), allowForeground: context.allowForeground, lockedUse: lockedUse?.status())
            }
            return result
        } catch let error as MCLError { return .error(error) } catch { return .error(BrokerState.denied) }
    }

    private static let passiveTools: Set<String> = ["status", "observe", "verify_state", "wait_for_user"]
    private static let guestTools = passiveTools.union(["act", "manage"])

    static func statusResult(_ snapshot: BrokerSnapshot, allowForeground: Bool, lockedUse: LockedUseStatus? = nil) -> MCPCallResult {
        let allowFG = allowForeground && snapshot.allowForegroundDefault
        var perms = snapshot.permissions
        if snapshot.role == .host && allowFG && perms.clipboard == .disabled {
            perms = PermissionSnapshot(accessibility: perms.accessibility, screenRecording: perms.screenRecording,
                eventSynthesis: perms.eventSynthesis, automation: perms.automation, clipboard: .readWrite)
        }
        let report = SystemStatusReport(sessionState: snapshot.sessionState, permissions: perms,
            allowForegroundDefault: allowFG, vm: VMStatusSnapshot(state: snapshot.vm),
            activeSessions: snapshot.activeSessions, lockedUse: lockedUse)
        let structured = try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(report))
        let summary = snapshot.role == .guest
            ? "\(snapshot.role.rawValue) · \(snapshot.sessionState.rawValue)"
            : "\(snapshot.role.rawValue) · \(snapshot.sessionState.rawValue) · fg=\(allowFG) · ax=\(perms.accessibility.rawValue) sr=\(perms.screenRecording.rawValue) ev=\(perms.eventSynthesis.rawValue) cb=\(perms.clipboard.rawValue)"
        return .text(summary, structured: structured)
    }
}

struct BrokerConnection: MCPToolExecutorProtocol {
    fileprivate let id: UUID
    fileprivate let runtime: BrokerRuntime
    func close() async { await runtime.state.disconnect(id) }
    func listTools(context: SessionContext) async -> [MCPToolDefinition] { await runtime.list(id) }
    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        await runtime.call(name, arguments: arguments, session: id)
    }
}
