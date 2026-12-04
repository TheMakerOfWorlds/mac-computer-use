import CoreGraphics
import Foundation
import MCLContracts
import Synchronization

public struct InputTarget: Hashable, Sendable {
    public let handle: String
    public let generation: UInt64
    public let process: ProcessIdentity?
    public let windowID: UInt32?
    public init(handle: String, generation: UInt64, process: ProcessIdentity? = nil, windowID: UInt32? = nil) {
        self.handle = handle
        self.generation = generation
        self.process = process
        self.windowID = windowID
    }
}

public struct InputScope: Hashable, Sendable {
    let client: String, lane: String
    let generation: UInt64
    public init(_ context: SessionContext) {
        client = context.clientID
        lane = context.laneID
        generation = context.generation
    }
}

public struct ActivitySample: Sendable {
    public let idle: TimeInterval
    public let lastHardwareInput: TimeInterval
    public init(idle: TimeInterval, lastHardwareInput: TimeInterval) {
        self.idle = idle
        self.lastHardwareInput = lastHardwareInput
    }
    public static func live() -> Self {
        let deliberate: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let uptime = ProcessInfo.processInfo.systemUptime
        let combined = deliberate
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .filter(\.isFinite)
            .min() ?? CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)
        let hid = deliberate
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
            .filter(\.isFinite)
            .min() ?? CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: UInt32.max)!)
        return Self(idle: combined, lastHardwareInput: uptime - hid)
    }
}

public struct InputFence: Sendable {
    let checkBody: @Sendable () throws -> Void
    public func check() throws {
        try Task.checkCancellation()
        try checkBody()
    }
}

public actor ForegroundLeaseManager {
    public static let shared = ForegroundLeaseManager(allowImplicitForeground: true)
    public typealias Probe = @Sendable () -> ActivitySample
    struct Grant {
        let scope: InputScope, target: InputTarget, digest: String, expiry: ContinuousClock.Instant
    }
    struct Lease: Sendable {
        let id: UUID
        let fence: InputFence
        fileprivate let validity: LeaseValidity
    }
    private struct Held {
        let target: InputTarget
        let exclusive: Bool
    }
    private var grants: [String: Grant] = [:]
    private var held: [UUID: Held] = [:]
    private let probe: Probe
    private let minimumIdle: TimeInterval
    private let allowImplicitForeground: Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(
        minimumIdle: TimeInterval = 0, allowImplicitForeground: Bool = true, probe: @escaping Probe = ActivitySample.live,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.minimumIdle = minimumIdle
        self.allowImplicitForeground = allowImplicitForeground
        self.probe = probe
        self.sleep = sleep
        self.now = now
    }

    /// Host approval callback only; this capability is not an MCP tool.
    public func issueGrant(
        context: SessionContext, target: InputTarget, intentDigest: String, lifetime: Duration = .seconds(30)
    ) throws -> String {
        guard context.allowForeground, lifetime > .zero, lifetime <= .seconds(60) else {
            throw failure(.foregroundDisallowed)
        }
        let now = now()
        grants = grants.filter { $0.value.expiry > now }
        let token = UUID().uuidString
        grants[token] = Grant(scope: InputScope(context), target: target, digest: intentDigest, expiry: now + lifetime)
        return token
    }

    func acquire(
        _ target: InputTarget, context: SessionContext, exclusive: Bool, digest: String, token: String?,
        allowImplicit: Bool = false
    ) async throws
        -> Lease
    {
        func available() -> Bool {
            !held.values.contains(where: { exclusive || $0.exclusive })
                && !(target.process.map { process in held.values.contains(where: { $0.target.process == process }) } ?? false)
                && !held.values.contains(where: {
                    $0.target.handle == target.handle || (target.windowID != nil && $0.target.windowID == target.windowID)
                })
        }
        if exclusive && !context.allowForeground { throw failure(.foregroundDisallowed) }
        guard available() else { throw failure(.busy) }
        let validity = LeaseValidity()
        var fence = InputFence(checkBody: { try validity.check() })
        if exclusive {
            let grant: Grant?
            if let token {
                guard let stored = grants[token], stored.scope == InputScope(context), stored.target == target,
                    stored.digest == digest, stored.expiry > now()
                else { throw failure(.needsForeground) }
                grant = stored
            } else {
                guard allowImplicitForeground || allowImplicit else { throw failure(.needsForeground) }
                grant = nil
            }
            fence = InputFence { [now] in
                try validity.check()
                if let grant {
                    guard grant.expiry > now() else { throw failure(.needsForeground, "grant_expired") }
                }
            }
            if let token { grants.removeValue(forKey: token) }
        }
        guard available() else { throw failure(.busy) }
        let id = UUID()
        held[id] = Held(target: target, exclusive: exclusive)
        return Lease(id: id, fence: fence, validity: validity)
    }

    func release(_ lease: Lease) {
        if held.removeValue(forKey: lease.id) != nil { lease.validity.revoke() }
    }
}

private final class LeaseValidity: Sendable {
    let live = Mutex(true)
    func check() throws { if !live.withLock({ $0 }) { throw failure(.staleRef) } }
    func revoke() { live.withLock { $0 = false } }
}
