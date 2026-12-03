import Darwin
import Dispatch
import Foundation
import MCLContracts
import MCLDesktopObserve
import MCLLockedUse
import Security
import Synchronization

// MARK: - Late binding between desktop observers and the host coordinator

/// Lets `IntegratedDesktopSessions` hand a locked-session hook to every `DesktopObserverService` before the
/// host `BrokerRuntime` (which owns the coordinator) exists. Unbound relays always decline (`false`), so the
/// observer throws `.sessionLocked` exactly as it did before locked use existed.
final class LockedSessionRelay: Sendable {
    typealias Handler = @MainActor @Sendable (SessionContext) async throws -> Bool
    private let target = Mutex<Handler?>(nil)

    func bind(_ handler: @escaping Handler) { target.withLock { $0 = handler } }

    var handler: @Sendable (SessionContext) async throws -> Bool {
        { [self] context in
            guard let bound = target.withLock({ $0 }) else { return false }
            return try await bound(context)
        }
    }
}

// MARK: - Seams (live implementations below; the self-test injects fakes)

protocol LockedUseLeaseServing: AnyObject, Sendable {
    var isRunning: Bool { get }
    func start() throws
    func stop()
}

extension UnixLeaseServer: LockedUseLeaseServing {}

protocol LockedUseGuardianHandle: AnyObject, Sendable {
    var pid: pid_t { get }
    var isAlive: Bool { get }
    func stop()
}

struct LockedUseInstallState: Equatable, Sendable {
    var installed = false
    var pluginRegistered = false
}

struct LockedUseEnvironment: Sendable {
    struct Timing: Sendable {
        var leaseTTLSeconds = 30
        var guardianReady: Duration = .seconds(3)
        var sessionActive: Duration = .seconds(5)
        var idle: Duration = .seconds(15)
        var heartbeat: DispatchTimeInterval = .seconds(1)
        var poll: Duration = .milliseconds(50)
        var monitor: Duration = .seconds(1)
        var relockConfirm: DispatchTimeInterval = .seconds(3)
    }

    typealias ServerFactory = @Sendable (_ socketPath: String, _ guardian: URL, _ core: LockedUseCore) throws -> any LockedUseLeaseServing
    typealias GuardianSpawner = @Sendable (_ executable: URL, _ socketPath: String, _ leaseID: String, _ heartbeat: DispatchTimeInterval,
                                           _ onExit: @escaping @Sendable (pid_t) -> Void) throws -> any LockedUseGuardianHandle

    var installState: @Sendable () -> LockedUseInstallState
    var sessionState: @Sendable () -> GUISessionState
    var locker: any ScreenLocking
    var waker: any DisplayWaking
    var guardianExecutable: @Sendable () -> URL?
    var socketPath: @Sendable () -> String
    var makeServer: ServerFactory
    var spawnGuardian: GuardianSpawner
    var timing = Timing()

    static func live(directory: URL, bundleID: String) -> Self {
        let oracle = SessionOracle()
        return Self(
            installState: LockedUseInstallProbe.current,
            sessionState: { oracle.currentState() },
            locker: LiveScreenLocker(),
            waker: DisplayWaker(),
            guardianExecutable: LockedUseGuardianLocator.brokerSibling,
            socketPath: { LockedUseSocketPath.resolve(stateDirectory: directory) },
            makeServer: { path, guardian, core in
                let verifiers = try LockedUsePeerPolicy.verifiers(bundleID: bundleID, guardianExecutable: guardian)
                return UnixLeaseServer(
                    configuration: .init(socketPath: path), pluginVerifier: verifiers.plugin, guardianVerifier: verifiers.guardian,
                    onUnlockCheck: { [weak core] request, _ in
                        core?.unlockCheck(request) ?? .deny(nonce: request.nonce, reason: "coordinator unavailable")
                    },
                    onGuardianMessage: { [weak core] message, peer in
                        core?.guardianMessage(message, peer: peer) ?? GuardianMessage(kind: .relock, leaseID: message.leaseID, reason: "coordinator unavailable")
                    })
            },
            spawnGuardian: { executable, socket, leaseID, heartbeat, onExit in
                let brokerSigning = LockedUsePeerPolicy.selfSigning()
                let isAdHoc = brokerSigning?.adhoc ?? true
                let teamID = isAdHoc ? nil : brokerSigning?.teamID
                return try LockedUseGuardianProcess.spawn(
                    executable: executable, socketPath: socket, leaseID: leaseID,
                    brokerBundleID: bundleID, teamID: teamID,
                    allowAdHoc: isAdHoc, heartbeat: heartbeat, onExit: onExit)
            })
    }
}

// MARK: - Thread-safe lease core

/// Owns the `LeaseStateMachine` behind a lock so the lease server can answer the authorization plug-in from its
/// own connection thread (the plug-in's whole exchange has a 120 ms deadline, too tight for a main-actor hop).
/// Every side effect the machine returns is performed here, fail-closed.
final class LockedUseCore: @unchecked Sendable {
    private let lock = NSLock()
    private var machine: LeaseStateMachine
    private var guardian: (any LockedUseGuardianHandle)?
    private let store: LeaseStore
    private let environment: LockedUseEnvironment
    private let persistence = DispatchQueue(label: "com.mac-control-lanes.locked-use.persist")
    private let confirmations = DispatchQueue(label: "com.mac-control-lanes.locked-use.relock")

    init(store: LeaseStore, environment: LockedUseEnvironment, installed: Bool, brokerPaused: Bool) {
        self.store = store
        self.environment = environment
        // An unreadable store fails closed: default (disabled) policy.
        let stored = ((try? store.load()) ?? nil) ?? LeaseStore.State()
        machine = LeaseStateMachine(restoring: stored, installed: installed, brokerPaused: brokerPaused)
    }

    var state: LeaseStateMachine.State { lock.withLock { machine.state } }
    var configuration: LeaseStateMachine.Configuration { lock.withLock { machine.configuration } }
    var refusalReason: String? { lock.withLock { machine.refusalReason } }
    var pausedUntilManualUnlock: Bool { lock.withLock { machine.pausedUntilManualUnlock } }
    var guardianAlive: Bool { lock.withLock { guardian?.isAlive ?? false } }

    func status(pluginRegistered: Bool) -> LockedUseStatus {
        lock.withLock { machine.status(pluginRegistered: pluginRegistered) }
    }

    func configure(installed: Bool, enabled: Bool, brokerPaused: Bool) {
        let wanted = LeaseStateMachine.Configuration(installed: installed, enabled: enabled, brokerPaused: brokerPaused)
        guard configuration != wanted else { return }
        send(.setConfig(installed: installed, enabled: enabled, brokerPaused: brokerPaused))
    }

    @discardableResult
    func send(_ event: LeaseStateMachine.Event) -> [LeaseStateMachine.Effect] {
        let effects = lock.withLock { machine.handle(event) }
        perform(effects)
        return effects
    }

    func attach(guardian handle: any LockedUseGuardianHandle) {
        let replaced = lock.withLock { () -> (any LockedUseGuardianHandle)? in
            let previous = guardian
            guardian = handle
            return previous
        }
        replaced?.stop()
    }

    /// Plug-in path: answered synchronously under the lock; the spent nonce is persisted afterwards.
    func unlockCheck(_ request: UnlockCheckRequest) -> UnlockDecisionResponse {
        let decision = lock.withLock { machine.unlockCheck(request) }
        persist()
        return decision
    }

    func guardianMessage(_ message: GuardianMessage, peer: PeerIdentity) -> GuardianMessage? {
        let (guardianPID, leaseID) = lock.withLock { (guardian?.pid, machine.state.leaseID) }
        guard let guardianPID, peer.pid == guardianPID else {
            return GuardianMessage(kind: .relock, leaseID: message.leaseID, reason: "unknown guardian")
        }
        let now = ContinuousClock.now
        // Physical input from our own guardian always latches, even after the lease ended.
        if message.typedKind == .hidLatch {
            send(.hidActivityDetected(reason: message.reason ?? "guardian", now: now))
            return GuardianMessage(kind: .ack, leaseID: message.leaseID)
        }
        guard let leaseID, message.leaseID == leaseID else {
            return GuardianMessage(kind: .relock, leaseID: message.leaseID, reason: "no matching lease")
        }
        switch message.typedKind {
        case .guardianReady: send(.guardianReady(leaseID: leaseID, displayCount: message.displayCount ?? 0, now: now))
        case .relock: send(.watchdogTripped(reason: "guardian: " + (message.reason ?? "relock requested"), now: now))
        case .heartbeat: break
        case .ack, .hidLatch, nil: return nil
        }
        let live = lock.withLock { machine.state.leaseID == leaseID }
        return GuardianMessage(kind: live ? .ack : .relock, leaseID: leaseID)
    }

    func guardianExited(pid: pid_t) {
        let current = lock.withLock { () -> Bool in
            guard guardian?.pid == pid else { return false }
            guardian = nil
            return machine.state.leaseID != nil
        }
        if current { send(.watchdogTripped(reason: "guardian exited", now: .now)) }
    }

    private func perform(_ effects: [LeaseStateMachine.Effect]) {
        var dirty = false
        for effect in effects {
            switch effect {
            case .wakeDisplay:
                environment.waker.wake()
            case .relock:
                _ = environment.locker.requestLock()
                confirmRelock()
                dirty = true
            case .dismissGuardian:
                let handle = lock.withLock { () -> (any LockedUseGuardianHandle)? in
                    let current = guardian
                    guardian = nil
                    return current
                }
                handle?.stop()
                environment.waker.release()
            case .persistPause:
                dirty = true
            case .armGuardian, .revokeLease, .refused, .unlockDecision:
                break
            }
        }
        if dirty { persist() }
    }

    /// Keeps the guardian curtain up until the session reports non-active (or a bounded deadline passes).
    private func confirmRelock() {
        let deadline = DispatchTime.now() + environment.timing.relockConfirm
        let session = environment.sessionState
        @Sendable func poll() {
            if session() != .active || DispatchTime.now() >= deadline {
                send(.relockConfirmed(now: .now))
            } else {
                confirmations.asyncAfter(deadline: .now() + .milliseconds(100), execute: poll)
            }
        }
        confirmations.asyncAfter(deadline: .now() + .milliseconds(50), execute: poll)
    }

    /// Persists the durable subset. `enabled` is owned by the explicit user actions that write the store
    /// (menu / `lanesctl`), so it is never overwritten from the in-memory machine.
    func persist() {
        persistence.async { [self] in
            let snapshot = lock.withLock { machine }
            var stored = ((try? store.load()) ?? nil) ?? LeaseStore.State()
            let enabled = stored.enabled
            snapshot.persist(into: &stored)
            stored.enabled = enabled
            try? store.save(stored)
        }
    }

    func flush() { persistence.sync {} }
}

// MARK: - Coordinator

/// Host-only owner of the opt-in locked-use subsystem: lease server, guardian lifecycle, relock policy.
/// Default OFF; every refusal path returns `false` so the desktop observer throws `.sessionLocked` as before.
@MainActor final class LockedUseCoordinator {
    static let leaseDirectoryName = "locked-use"

    let directory: URL
    private let environment: LockedUseEnvironment
    private let store: LeaseStore
    private let isBrokerPaused: @Sendable () -> Bool
    let core: LockedUseCore
    private var server: (any LockedUseLeaseServing)?
    private var serverPath: String?
    private var install: LockedUseInstallState
    private var installCheckedAt: ContinuousClock.Instant?
    private var preparing: Task<Bool, Never>?
    private var leaseOwner: SessionContext?
    private var inFlight = 0
    private var lastActivity = ContinuousClock.now
    private var monitor: Task<Void, Never>?
    private var lastSampled: GUISessionState?

    init(directory: URL, environment: LockedUseEnvironment, isBrokerPaused: @escaping @Sendable () -> Bool) {
        self.directory = directory
        self.environment = environment
        self.isBrokerPaused = isBrokerPaused
        store = LeaseStore(directory: directory.appendingPathComponent(Self.leaseDirectoryName, isDirectory: true))
        install = environment.installState()
        installCheckedAt = .now
        core = LockedUseCore(store: store, environment: environment, installed: install.installed, brokerPaused: isBrokerPaused())
        sync()
    }

    static func live(directory: URL, bundleID: String, isBrokerPaused: @escaping @Sendable () -> Bool) -> LockedUseCoordinator {
        LockedUseCoordinator(directory: directory, environment: .live(directory: directory, bundleID: bundleID), isBrokerPaused: isBrokerPaused)
    }

    // MARK: Status & policy

    func status() -> LockedUseStatus {
        sync()
        return core.status(pluginRegistered: install.pluginRegistered)
    }

    var isServing: Bool { server?.isRunning == true }

    /// Explicit user action only (menu / `lanesctl`). Enabling requires the admin-installed plug-in.
    func setEnabled(_ enabled: Bool) throws {
        sync(forceInstallProbe: true)
        if enabled, !install.installed {
            throw MCLError(code: .setupRequired, message: "Locked use is not installed. Run sudo lanesctl locked-use install first.")
        }
        var stored = try store.load() ?? LeaseStore.State()
        stored.enabled = enabled
        try store.save(stored)
        sync()
    }

    /// Ends any locked-use turn (relocking) or, with no lease, simply locks the screen.
    func relockNow() {
        if core.state.leaseID != nil { finishTurn() } else { _ = environment.locker.requestLock() }
    }

    /// Physical presence reported outside a guardian (and the self-test): relock and latch the pause.
    func latchPhysicalInput(reason: String) {
        core.send(.hidActivityDetected(reason: reason, now: .now))
        leaseOwner = nil
        ensureMonitor()
    }

    func brokerPaused() {
        core.send(.brokerPaused(now: .now))
        leaseOwner = nil
    }

    func clientDisconnected(_ context: SessionContext) {
        guard let owner = leaseOwner, owner.clientID == context.clientID, owner.generation == context.generation,
              owner.laneID == context.laneID else { return }
        finishTurn()
    }

    func callStarted() {
        inFlight += 1
        lastActivity = .now
    }

    func callFinished() {
        inFlight = max(0, inFlight - 1)
        lastActivity = .now
    }

    func finishTurn() {
        leaseOwner = nil
        guard core.state.leaseID != nil else { return }
        core.send(.turnCompleted(now: .now))
        ensureMonitor()
    }

    func shutdown() {
        preparing?.cancel()
        monitor?.cancel()
        monitor = nil
        finishTurn()
        server?.stop()
        server = nil
        serverPath = nil
        core.flush()
    }

    // MARK: Locked turn

    /// Called by the desktop observer when the session is locked. Returns `true` only once a lease unlocked the
    /// session behind a ready guardian curtain; every other outcome is `false` (caller throws `.sessionLocked`).
    func prepareLockedTurn(for context: SessionContext) async throws -> Bool {
        guard context.laneKind == .desktop else { return false }
        if let preparing { return await preparing.value }
        let task = Task { @MainActor in await self.runPreparation(owner: context) }
        preparing = task
        let prepared = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if preparing == task { preparing = nil }
        try Task.checkCancellation()
        return prepared
    }

    private enum Poll { case ready, waiting, failed }

    private func poll(for limit: Duration, _ step: () -> Poll) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !Task.isCancelled {
            switch step() {
            case .ready: return true
            case .failed: return false
            case .waiting: break
            }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: environment.timing.poll)
        }
        return false
    }

    private func runPreparation(owner: SessionContext) async -> Bool {
        sync(forceInstallProbe: true)
        guard core.refusalReason == nil, core.state == .idle, environment.sessionState() == .locked,
              server?.isRunning == true, let socket = serverPath, let guardianURL = environment.guardianExecutable()
        else { return false }
        let leaseID = "lu-" + UUID().uuidString.lowercased()
        let effects = core.send(.beginArm(leaseID: leaseID, ttlSeconds: environment.timing.leaseTTLSeconds, now: .now))
        guard effects.contains(.armGuardian(leaseID: leaseID)) else { return false }
        leaseOwner = owner
        ensureMonitor()
        do {
            let handle = try environment.spawnGuardian(guardianURL, socket, leaseID, environment.timing.heartbeat) { [weak core] pid in
                core?.guardianExited(pid: pid)
            }
            core.attach(guardian: handle)
        } catch {
            abort(leaseID)
            return false
        }
        let core = core
        let ready = await poll(for: environment.timing.guardianReady) {
            switch core.state {
            case let .armed(id, _, _, _) where id == leaseID: .ready
            case let .arming(id, _, _) where id == leaseID: .waiting
            default: .failed
            }
        }
        guard ready else { abort(leaseID); return false }
        environment.waker.wake()
        let session = environment.sessionState
        let active = await poll(for: environment.timing.sessionActive) {
            guard core.state.leaseID == leaseID, core.guardianAlive else { return .failed }
            guard session() == .active else { return .waiting }
            switch core.state {
            case .unlocking:
                core.send(.sessionBecameActive(now: .now))
            case .armed:
                // Active without a plug-in check: a human unlocked. The machine cancels the lease.
                core.send(.manualUnlockObserved(now: .now))
                return .failed
            default:
                return .failed
            }
            if case let .active(id, _, _) = core.state, id == leaseID { return .ready }
            return .failed
        }
        guard active else { abort(leaseID); return false }
        lastActivity = .now
        return true
    }

    /// Fails a lease closed. A lease the plug-in already consumed latches the pause (something went wrong after an
    /// unlock was granted); a lease that never unlocked just relocks.
    private func abort(_ leaseID: String) {
        defer { leaseOwner = nil; ensureMonitor() }
        guard core.state.leaseID == leaseID else { return }
        if case .unlocking = core.state {
            core.send(.watchdogTripped(reason: "session did not become active in time", now: .now))
        } else {
            core.send(.turnCompleted(now: .now))
        }
    }

    // MARK: Monitoring

    private var needsMonitor: Bool { core.state != .idle || core.pausedUntilManualUnlock }

    private func ensureMonitor() {
        guard monitor == nil, needsMonitor else { return }
        lastSampled = environment.sessionState()
        let interval = environment.timing.monitor
        monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                if !self.monitorTick() { self.monitor = nil; return }
            }
        }
    }

    /// One monitor step: lease expiry/turn deadline, idle relock, external relock, and lease-less manual unlocks.
    /// Returns whether monitoring is still needed.
    @discardableResult
    func monitorTick() -> Bool {
        let now = ContinuousClock.now
        core.send(.tick(now: now))
        let sample = environment.sessionState()
        if case .active = core.state, preparing == nil {
            if sample != .active || (inFlight == 0 && lastActivity.duration(to: now) >= environment.timing.idle) { finishTurn() }
        }
        let leaseless: Bool = switch core.state {
        case .idle, .pausedUntilManualUnlock: true
        default: false
        }
        if lastSampled == .locked, sample == .active, leaseless, preparing == nil {
            core.send(.manualUnlockObserved(now: now))
        }
        lastSampled = sample
        return needsMonitor
    }

    // MARK: Configuration sync

    private func sync(forceInstallProbe: Bool = false) {
        let now = ContinuousClock.now
        if forceInstallProbe || installCheckedAt.map({ $0.duration(to: now) >= .seconds(2) }) ?? true {
            install = environment.installState()
            installCheckedAt = now
        }
        let enabled = ((try? store.load()) ?? nil)?.enabled ?? false
        core.configure(installed: install.installed, enabled: enabled, brokerPaused: isBrokerPaused())
        reconcileServer()
        ensureMonitor()
    }

    private func reconcileServer() {
        let wanted = install.installed && core.configuration.enabled
        if wanted, server == nil, let guardian = environment.guardianExecutable() {
            let path = environment.socketPath()
            do {
                let candidate = try environment.makeServer(path, guardian, core)
                try candidate.start()
                server = candidate
                serverPath = path
            } catch {
                server = nil
                serverPath = nil
            }
        } else if !wanted, let running = server {
            running.stop()
            server = nil
            serverPath = nil
        }
    }

    static func menuTitle(for status: LockedUseStatus) -> String {
        if !status.installed { return "Not Installed" }
        if status.pausedUntilManualUnlock { return "Paused Until Manual Unlock" }
        if !status.enabled { return "Disabled" }
        return "Armed"
    }
}

// MARK: - Live helpers

enum LockedUseInstallProbe {
    @Sendable static func current() -> LockedUseInstallState {
        var isDirectory: ObjCBool = false
        let bundle = FileManager.default.fileExists(atPath: MCLConstants.authPluginInstallPath, isDirectory: &isDirectory) && isDirectory.boolValue
        let applied = rightData(AuthorizationDBTransform.rightName).map(AuthorizationDBTransform.isApplied) ?? false
        let registered = applied && rightData(MCLConstants.lockedUseSubruleName) != nil
        return LockedUseInstallState(installed: bundle && registered, pluginRegistered: registered)
    }

    static func rightData(_ name: String) -> Data? {
        var definition: CFDictionary?
        guard AuthorizationRightGet(name, &definition) == errAuthorizationSuccess, let definition else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
    }
}

enum LockedUseSocketPath {
    /// The system directory (created by `lanesctl locked-use install`, owned by the console user) is the only path
    /// the plug-in connects to; the state-directory fallback keeps development builds self-contained.
    static func resolve(stateDirectory: URL) -> String {
        let system = MCLConstants.lockedUseSystemSocketDir
        var info = stat()
        if lstat(system, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), access(system, W_OK) == 0 {
            return system + "/" + MCLConstants.lockedUseSocketName
        }
        return stateDirectory.appendingPathComponent(MCLConstants.lockedUseSocketName).path
    }
}

enum LockedUseGuardianLocator {
    static let relativePath = "MCLLockScreenGuardian.app/Contents/MacOS/MCLLockScreenGuardian"

    /// `Contents/MacOS/MacControlLanes` → `Contents/Helpers/MCLLockScreenGuardian.app/…`. Symlinks are refused.
    @Sendable static func brokerSibling() -> URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let candidate = executable.deletingLastPathComponent().appendingPathComponent("../Helpers/" + relativePath).standardizedFileURL
        var info = stat()
        guard lstat(candidate.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(candidate.path, X_OK) == 0 else { return nil }
        return candidate
    }

    static func appBundle(for executable: URL) -> URL {
        executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}

/// Verifies Apple platform binaries by audit token (the plug-in runs inside `authorizationhost`/`SecurityAgent`).
struct AppleSystemPeerVerifier: PeerVerifying {
    enum VerificationError: Error { case invalidSocket, wrongUser, unavailableIdentity, invalidSignature }
    let requirement: String
    let allowedUIDs: Set<uid_t>

    func verify(socket: Int32) throws {
        let descriptor = fcntl(socket, F_DUPFD_CLOEXEC, 0)
        guard descriptor >= 0 else { throw VerificationError.invalidSocket }
        defer { _ = close(descriptor) }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token) else { throw VerificationError.invalidSocket }
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(descriptor, &user, &group) == 0, allowedUIDs.contains(user) else { throw VerificationError.wrongUser }
        let audit = withUnsafeBytes(of: token) { Data($0) }
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &guest) == errSecSuccess,
              let guest else { throw VerificationError.unavailableIdentity }
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled,
              SecCodeCheckValidity(guest, [], compiled) == errSecSuccess else { throw VerificationError.invalidSignature }
    }
}

enum LockedUsePeerPolicy {
    static let pluginRequirement = #"anchor apple and (identifier "com.apple.authorizationhost" or identifier "com.apple.SecurityAgent")"#
    /// root (`authorizationhost`) and `_securityagent` (92).
    static let pluginUIDs: Set<uid_t> = [0, 92]

    enum PolicyError: Error { case unsignedBroker, unexpectedTeam, guardianUnsigned }

    struct Signing { let teamID: String?; let adhoc: Bool; let identifier: String?; let cdhash: Data? }

    static func verifiers(bundleID: String, guardianExecutable: URL) throws -> (plugin: any PeerVerifying, guardian: any PeerVerifying) {
        let plugin = AppleSystemPeerVerifier(requirement: pluginRequirement, allowedUIDs: pluginUIDs)
        let identifier = bundleID + "." + MCLConstants.guardianIdentifierSuffix
        guard let broker = selfSigning() else { throw PolicyError.unsignedBroker }
        if !broker.adhoc {
            guard let teamID = broker.teamID, CodeSignatureIdentity.isValidTeamID(teamID) else { throw PolicyError.unexpectedTeam }
            return (plugin, try PeerCodeSignatureVerifier(identifier: identifier, teamID: teamID, allowedUIDs: [getuid()]))
        }
        // Explicit ad-hoc development mode: only possible when the broker itself is ad-hoc, and pinned to the
        // exact cdhash of the guardian staged beside it.
        let appURL = LockedUseGuardianLocator.appBundle(for: guardianExecutable)
        guard let guardian = staticSigning(appURL), guardian.adhoc, guardian.identifier == identifier, let cdhash = guardian.cdhash
        else { throw PolicyError.guardianUnsigned }
        return (plugin, try PeerCodeSignatureVerifier(identifier: identifier, teamID: nil, allowedUIDs: [getuid()],
                                                      allowAdHocForDevelopment: true, developmentCDHash: cdhash))
    }

    static func selfSigning() -> Signing? {
        guard let identity = CodeSignatureIdentity.current() else { return nil }
        return Signing(teamID: identity.teamID, adhoc: identity.isAdHoc, identifier: identity.identifier, cdhash: identity.cdhash)
    }

    static func staticSigning(_ url: URL) -> Signing? {
        guard let identity = CodeSignatureIdentity.staticSignature(at: url) else { return nil }
        return Signing(teamID: identity.teamID, adhoc: identity.isAdHoc, identifier: identity.identifier, cdhash: identity.cdhash)
    }
}

/// The spawned `MCLLockScreenGuardian --arm …` child plus its anonymous stop-watchdog pipe. The broker keeps only
/// the (close-on-exec, non-blocking) write end and sends one `0x48` byte per heartbeat from its own queue, so a
/// busy main thread never starves the guardian; closing the write end (or exiting) trips the guardian's watchdog.
final class LockedUseGuardianProcess: LockedUseGuardianHandle, @unchecked Sendable {
    enum SpawnError: Error { case pipe(Int32), spawn(Int32) }
    let pid: pid_t
    private let lock = NSLock()
    private var writeFD: Int32
    private var exited = false
    private var timer: DispatchSourceTimer?
    private var exitSource: DispatchSourceProcess?
    private static let queue = DispatchQueue(label: "com.mac-control-lanes.locked-use.guardian")

    private init(pid: pid_t, writeFD: Int32) {
        self.pid = pid
        self.writeFD = writeFD
    }

    var isAlive: Bool { lock.withLock { !exited } }

    static func spawn(executable: URL, socketPath: String, leaseID: String,
                      brokerBundleID: String = MCLConstants.defaultBundleID,
                      teamID: String? = nil,
                      allowAdHoc: Bool = false,
                      heartbeat: DispatchTimeInterval,
                      onExit: @escaping @Sendable (pid_t) -> Void) throws -> LockedUseGuardianProcess {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw SpawnError.pipe(errno) }
        let (readFD, writeFD) = (fds[0], fds[1])
        var spawned = false
        defer {
            _ = close(readFD)
            if !spawned { _ = close(writeFD) }
        }
        let flags = fcntl(writeFD, F_GETFL)
        guard fcntl(writeFD, F_SETFD, FD_CLOEXEC) == 0, flags >= 0, fcntl(writeFD, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0 else { throw SpawnError.pipe(errno) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw SpawnError.spawn(errno) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw SpawnError.spawn(errno) }
        defer { posix_spawnattr_destroy(&attributes) }
        var mask = sigset_t(0)
        var defaults = sigset_t(1) << sigset_t(SIGPIPE - 1)
        // Close everything except stdio and the watchdog read end in the child.
        guard posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addinherit_np(&actions, 1) == 0,
              posix_spawn_file_actions_addinherit_np(&actions, 2) == 0,
              posix_spawn_file_actions_addinherit_np(&actions, readFD) == 0,
              posix_spawnattr_setsigmask(&attributes, &mask) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) == 0
        else { throw SpawnError.spawn(errno) }

        var arguments = [executable.path, "--arm", "--socket", socketPath, "--lease-id", leaseID,
                         "--broker-pid", String(getpid()), "--watchdog-fd", String(readFD),
                         "--expected-broker-id", brokerBundleID,
                         "--ignore-broker-synthetic-input"]
        if let teamID { arguments.append(contentsOf: ["--expected-team", teamID]) }
        if allowAdHoc { arguments.append("--allow-adhoc") }
        let argv = arguments.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { throw SpawnError.spawn(ENOMEM) }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, argv + [nil], environ)
        guard result == 0 else { throw SpawnError.spawn(result) }
        spawned = true

        let process = LockedUseGuardianProcess(pid: pid, writeFD: writeFD)
        process.startHeartbeat(every: heartbeat)
        process.watchExit(onExit)
        return process
    }

    private func startHeartbeat(every interval: DispatchTimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        timer.setEventHandler { [weak self] in self?.beat() }
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(50))
        lock.withLock { self.timer = timer }
        timer.activate()
    }

    private func beat() {
        lock.withLock {
            guard writeFD >= 0 else { return }
            var byte = StopWatchdog.heartbeatByte
            _ = Darwin.write(writeFD, &byte, 1)  // EAGAIN/EPIPE: the guardian's own watchdog trips.
        }
    }

    private func watchExit(_ onExit: @escaping @Sendable (pid_t) -> Void) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: Self.queue)
        source.setEventHandler { [weak self] in self?.reap(onExit) }
        lock.withLock { exitSource = source }
        source.activate()
        Self.queue.async { [weak self] in self?.reap(onExit, onlyIfExited: true) }
    }

    private func reap(_ onExit: @Sendable (pid_t) -> Void, onlyIfExited: Bool = false) {
        var status: Int32 = 0
        let reaped = waitpid(pid, &status, WNOHANG)
        if onlyIfExited && reaped != pid { return }
        let first = lock.withLock { () -> Bool in
            guard !exited else { return false }
            exited = true
            closeLocked()
            return true
        }
        if first { onExit(pid) }
    }

    private func closeLocked() {
        timer?.cancel()
        timer = nil
        exitSource?.cancel()
        exitSource = nil
        if writeFD >= 0 { _ = close(writeFD); writeFD = -1 }
    }

    func stop() {
        let running = lock.withLock { () -> Bool in
            timer?.cancel()
            timer = nil
            if writeFD >= 0 { _ = close(writeFD); writeFD = -1 }
            return !exited
        }
        guard running else { return }
        _ = kill(pid, SIGTERM)
        Self.queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            guard let self, self.isAlive else { return }
            _ = kill(self.pid, SIGKILL)
        }
    }

    deinit {
        timer?.cancel()
        exitSource?.cancel()
        if writeFD >= 0 { _ = close(writeFD) }
    }
}

// MARK: - Offline self-test (fake seams only: never locks, wakes or spawns anything real)

@MainActor enum LockedUseSelfTest {
    private final class Fakes: @unchecked Sendable {
        private let lock = NSLock()
        private var _installed = false, _paused = false, _session = GUISessionState.locked
        private var _locks = 0, _spawns = 0, _serverStarts = 0, _serverStops = 0
        var installed: Bool { get { lock.withLock { _installed } } set { lock.withLock { _installed = newValue } } }
        var paused: Bool { get { lock.withLock { _paused } } set { lock.withLock { _paused = newValue } } }
        var session: GUISessionState { get { lock.withLock { _session } } set { lock.withLock { _session = newValue } } }
        var locks: Int { lock.withLock { _locks } }
        var spawns: Int { lock.withLock { _spawns } }
        var serverStarts: Int { lock.withLock { _serverStarts } }
        var serverStops: Int { lock.withLock { _serverStops } }
        func recordLock() { lock.withLock { _locks += 1 } }
        func recordSpawn() { lock.withLock { _spawns += 1 } }
        func recordServer(start: Bool) { lock.withLock { if start { _serverStarts += 1 } else { _serverStops += 1 } } }
    }

    private struct FakeLocker: ScreenLocking {
        let fakes: Fakes
        func requestLock() -> LockRequestOutcome { fakes.recordLock(); return .requested }
    }

    private final class FakeWaker: DisplayWaking, @unchecked Sendable {
        func wake() -> Bool { true }
        func release() {}
    }

    private final class FakeServer: LockedUseLeaseServing, @unchecked Sendable {
        let fakes: Fakes
        private let lock = NSLock()
        private var running = false
        init(_ fakes: Fakes) { self.fakes = fakes }
        var isRunning: Bool { lock.withLock { running } }
        func start() throws { lock.withLock { running = true }; fakes.recordServer(start: true) }
        func stop() { lock.withLock { running = false }; fakes.recordServer(start: false) }
    }

    private struct SpawnRefused: Error {}

    static func run(directory: URL) async throws -> [String: JSONValue] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fakes = Fakes()
        var timing = LockedUseEnvironment.Timing()
        timing.guardianReady = .milliseconds(100)
        timing.sessionActive = .milliseconds(100)
        timing.relockConfirm = .milliseconds(200)
        timing.poll = .milliseconds(10)
        let environment = LockedUseEnvironment(
            installState: { LockedUseInstallState(installed: fakes.installed, pluginRegistered: fakes.installed) },
            sessionState: { fakes.session },
            locker: FakeLocker(fakes: fakes), waker: FakeWaker(),
            guardianExecutable: { URL(fileURLWithPath: "/nonexistent/MCLLockScreenGuardian") },
            socketPath: { "/nonexistent/locked-use.sock" },
            makeServer: { _, _, _ in FakeServer(fakes) },
            spawnGuardian: { _, _, _, _, _ in fakes.recordSpawn(); throw SpawnRefused() },
            timing: timing)
        func make() -> LockedUseCoordinator {
            LockedUseCoordinator(directory: directory, environment: environment, isBrokerPaused: { fakes.paused })
        }
        let context = SessionContext(clientID: "self-test", laneID: "desktop", laneKind: .desktop, generation: 7)
        func settle(_ coordinator: LockedUseCoordinator) async {
            for _ in 0..<100 where coordinator.core.state != .idle && !isPausedState(coordinator.core.state) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        var results: [String: Bool] = [:]
        let coordinator = make()
        defer { coordinator.shutdown() }
        let initial = coordinator.status()
        results["defaultOff"] = !initial.enabled && !initial.installed && !initial.pausedUntilManualUnlock && !coordinator.isServing
        let refusedUninstalled = try await coordinator.prepareLockedTurn(for: context)
        results["uninstalledRefused"] = !refusedUninstalled
        results["enableRequiresInstall"] = (try? coordinator.setEnabled(true)) == nil && !coordinator.status().enabled

        fakes.installed = true
        try coordinator.setEnabled(true)
        let enabled = coordinator.status()
        results["enableAfterInstall"] = enabled.enabled && enabled.installed && coordinator.isServing

        fakes.paused = true
        let refusedPaused = try await coordinator.prepareLockedTurn(for: context)
        results["brokerPausedRefused"] = !refusedPaused && fakes.spawns == 0
        fakes.paused = false

        let guest = SessionContext(clientID: "self-test", laneID: "chrome", laneKind: .chrome, generation: 7)
        let refusedLane = try await coordinator.prepareLockedTurn(for: guest)
        results["nonDesktopLaneRefused"] = !refusedLane && fakes.spawns == 0

        try coordinator.setEnabled(false)
        let refusedDisabled = try await coordinator.prepareLockedTurn(for: context)
        results["disabledRefused"] = !refusedDisabled && fakes.spawns == 0 && !coordinator.isServing && fakes.serverStops >= 1

        try coordinator.setEnabled(true)
        let locksBeforeSpawn = fakes.locks
        let refusedSpawn = try await coordinator.prepareLockedTurn(for: context)
        await settle(coordinator)
        results["guardianFailureFailsClosed"] = !refusedSpawn && fakes.spawns == 1 && fakes.locks == locksBeforeSpawn + 1
            && coordinator.core.state == .idle && !coordinator.status().pausedUntilManualUnlock

        coordinator.latchPhysicalInput(reason: "self-test key")
        await settle(coordinator)
        let latched = coordinator.status()
        let refusedLatched = try await coordinator.prepareLockedTurn(for: context)
        results["physicalInputLatchesPause"] = latched.pausedUntilManualUnlock && !refusedLatched && fakes.spawns == 1
            && fakes.locks == locksBeforeSpawn + 2

        coordinator.core.flush()
        let restored = make()
        let restoredStatus = restored.status()
        results["latchPersists"] = restoredStatus.pausedUntilManualUnlock && restoredStatus.enabled
        restored.shutdown()

        fakes.session = .locked
        coordinator.monitorTick()
        fakes.session = .active
        coordinator.monitorTick()
        coordinator.core.flush()
        results["manualUnlockClearsPause"] = !coordinator.status().pausedUntilManualUnlock

        let hostStatus = BrokerRuntime.statusResult(BrokerSnapshot(role: .host), allowForeground: true, lockedUse: coordinator.status())
        let guestStatus = BrokerRuntime.statusResult(BrokerSnapshot(role: .guest), allowForeground: true)
        let guestReport = guestStatus.structuredContent.flatMap { try? JSONDecoder().decode(SystemStatusReport.self, from: JSONEncoder().encode($0)) }
        results["statusBackwardCompatible"] = guestStatus.structuredContent?["lockedUse"] == nil
            && hostStatus.structuredContent?["lockedUse"]?["enabled"] == .bool(true)
            && guestReport != nil && guestReport?.lockedUse == nil
        return results.mapValues(JSONValue.bool)
    }

    private static func isPausedState(_ state: LeaseStateMachine.State) -> Bool {
        if case .pausedUntilManualUnlock = state { return true }
        return false
    }
}
