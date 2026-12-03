import AppKit
import Darwin
import Foundation
import MCLContracts
import MCLLockedUse
import Security

// MARK: - Configuration

struct ArmConfiguration: Sendable {
    var socketPath: String
    var leaseID: String
    var brokerPID: pid_t
    var watchdogFD: Int32
    /// Expected Developer ID team of the broker. Defaults to this guardian's own code signature team at runtime.
    var expectedTeam: String? = nil
    var expectedBrokerID: String = MCLConstants.defaultBundleID
    var allowAdHoc = false
    /// Development only: pinned CDHash of the ad-hoc signed broker. Defaults to the CDHash of the parent process
    /// (already bound to `--broker-pid` == `getppid()`), so the socket peer must be the same code as our parent.
    var expectedBrokerCDHash: Data?
    /// Opt-in: input posted by the verified parent broker process itself is not treated as physical activity.
    var ignoreBrokerSyntheticInput = false

    static func isValidLeaseID(_ value: String) -> Bool {
        let allowed = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-".utf8
        return (1...128).contains(value.utf8.count) && value.utf8.allSatisfy(allowed.contains)
    }
}

// MARK: - Lock request latch

/// Thread-safe, once-only lock request. Callable from the watchdog queue, the socket reader thread, signal
/// handlers or the main actor, so the lock is requested without waiting for any other subsystem.
final class RelockLatch: @unchecked Sendable {
    private let lock = NSLock()
    private let locksScreen: Bool
    private let locker: any ScreenLocking
    private var outcome: LockRequestOutcome?
    private var firstReason: String?

    init(locksScreen: Bool, locker: any ScreenLocking = LiveScreenLocker()) {
        self.locksScreen = locksScreen
        self.locker = locker
    }

    /// Requests the OS lock once (no-op in test mode). Returns the outcome of the first request.
    @discardableResult
    func requestLock(reason: String) -> LockRequestOutcome? {
        lock.withLock {
            guard locksScreen else { return nil }
            if let outcome { return outcome }
            firstReason = reason
            let result = locker.requestLock()
            outcome = result
            return result
        }
    }

    var requestOutcome: LockRequestOutcome? { lock.withLock { outcome } }
    var reason: String? { lock.withLock { firstReason } }
}

// MARK: - Socket connection

/// Verified `AF_UNIX` connection to the broker's locked-use socket.
///
/// Writes are serialised under a lock; one dedicated reader thread owns the descriptor's lifetime and is the only
/// place it is closed (after `shutdown` wakes it), so a descriptor number can never be reused under a writer.
final class GuardianConnection: @unchecked Sendable {
    enum ConnectError: Error, CustomStringConvertible {
        case connect(LockedUseFrameError)
        case verification(String)

        var description: String {
            switch self {
            case let .connect(error): "cannot connect to the broker socket (\(error))"
            case let .verification(reason): "broker peer verification failed (\(reason))"
            }
        }
    }

    private let lock = NSLock()
    private var fd: Int32
    private var stopping = false
    private var readerStarted = false

    private init(fd: Int32) { self.fd = fd }

    static func open(path: String, verifier: any PeerVerifying, timeoutMs: Int) throws -> GuardianConnection {
        let fd: Int32
        do {
            fd = try LockedUseSocket.connect(path: path, timeoutMs: timeoutMs)
        } catch let error as LockedUseFrameError {
            throw ConnectError.connect(error)
        }
        do {
            try verifier.verify(socket: fd)
        } catch {
            _ = Darwin.close(fd)
            throw ConnectError.verification(String(describing: error))
        }
        return GuardianConnection(fd: fd)
    }

    @discardableResult
    func send(_ message: GuardianMessage, timeoutMs: Int) -> Bool {
        lock.withLock {
            guard fd >= 0, !stopping else { return false }
            return (try? LockedUseFrameCodec.writeFrame(message, to: fd, timeoutMs: timeoutMs)) != nil
        }
    }

    func startReading(
        onMessage: @escaping @Sendable (GuardianMessage) -> Void, onClosed: @escaping @Sendable (String) -> Void
    ) {
        let descriptor: Int32? = lock.withLock {
            guard !readerStarted, fd >= 0, !stopping else { return nil }
            readerStarted = true
            return fd
        }
        guard let descriptor else { return }
        let thread = Thread { [self] in readLoop(descriptor, onMessage: onMessage, onClosed: onClosed) }
        thread.name = "com.mac-control-lanes.guardian.reader"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Wakes the reader (which then closes the descriptor). Safe to call repeatedly and before reading starts.
    func shutdown() {
        lock.withLock {
            guard !stopping else { return }
            stopping = true
            guard fd >= 0 else { return }
            if readerStarted {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            } else {
                _ = Darwin.close(fd)
                fd = -1
            }
        }
    }

    private func readLoop(
        _ descriptor: Int32, onMessage: @Sendable (GuardianMessage) -> Void, onClosed: @Sendable (String) -> Void
    ) {
        var reason = "broker closed the guardian socket"
        loop: while true {
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                reason = "guardian socket poll failed (\(errno))"
                break
            }
            if poller.revents & Int16(POLLNVAL) != 0 {
                reason = "guardian socket became invalid"
                break
            }
            do {
                // Once readable, a whole frame must arrive promptly; a stall mid-frame desynchronises the stream.
                let payload = try LockedUseFrameCodec.readFrame(from: descriptor, timeoutMs: 1000)
                onMessage(try JSONDecoder().decode(GuardianMessage.self, from: payload))
            } catch LockedUseFrameError.closed {
                break loop
            } catch {
                reason = "guardian socket protocol fault (\(error))"
                break loop
            }
        }
        let wasStopping: Bool = lock.withLock {
            _ = Darwin.close(descriptor)
            fd = -1
            return stopping
        }
        if !wasStopping { onClosed(reason) }
    }
}

/// Monotonic heartbeat sequence, only touched on the serial heartbeat queue.
private final class HeartbeatEpoch: @unchecked Sendable {
    private var value: UInt64 = 0
    func next() -> UInt64 {
        value &+= 1
        return value
    }
}

// MARK: - Orchestrator

/// Production guardian lifecycle (`--arm`).
///
/// Order of arming: watchdog → verified broker socket → HID detector → curtain on every display. `guardian_ready`
/// is sent only when all four hold. Any relock command, watchdog trip, socket loss, HID activity, display
/// reconfiguration after readiness, signal, or startup failure requests the OS lock **first**, then best-effort
/// notifies the broker (`hid_latch` or `ack`), then tears the curtain down and exits.
@MainActor
final class GuardianClient {
    enum Trigger: Sendable {
        case brokerRelock(String?)
        case watchdog(StopWatchdog.Trip)
        case brokerDisconnected(String)
        case hid(String)
        case displayReconfiguration
        case signal(String)
        case startupFailure(String, exitCode: Int32)

        var reason: String {
            switch self {
            case let .brokerRelock(reason): "broker relock" + (reason.map { ": \($0)" } ?? "")
            case let .watchdog(trip): "watchdog trip: \(trip.rawValue)"
            case let .brokerDisconnected(reason): reason
            case let .hid(reason): "physical activity: \(reason)"
            case .displayReconfiguration: "display configuration changed after readiness"
            case let .signal(name): "received \(name)"
            case let .startupFailure(reason, _): "startup failure: \(reason)"
            }
        }

        var kind: String {
            switch self {
            case .brokerRelock: "relock"
            case .watchdog: "watchdog"
            case .brokerDisconnected: "broker_disconnected"
            case .hid: "hid"
            case .displayReconfiguration: "display_reconfiguration"
            case .signal: "signal"
            case .startupFailure: "startup_failure"
            }
        }
    }

    struct Summary: Encodable {
        let mode = "arm"
        let leaseID: String
        let trigger: String
        let reason: String
        let readySent: Bool
        let displayCount: Int
        let detector: String?
        let lockRequested: Bool
        let lockObserved: Bool
    }

    static let heartbeatInterval: DispatchTimeInterval = .seconds(1)
    static let readinessTimeout: TimeInterval = 5
    static let lockObservationTimeout: Duration = .seconds(2)
    static let writeTimeoutMs = 500
    static let farewellTimeoutMs = 250

    private let configuration: ArmConfiguration
    private let latch = RelockLatch(locksScreen: true)
    private let heartbeatQueue = DispatchQueue(label: "com.mac-control-lanes.guardian.heartbeat")
    private let signalQueue = DispatchQueue(label: "com.mac-control-lanes.guardian.signals")
    private var watchdog: StopWatchdog?
    private var connection: GuardianConnection?
    private var hid: HidDetector?
    private var curtain: CurtainWindows?
    private var heartbeat: DispatchSourceTimer?
    private var readinessTimer: Timer?
    private var signalSources: [DispatchSourceSignal] = []
    private var readySent = false
    private var terminating = false

    init(configuration: ArmConfiguration) {
        self.configuration = configuration
    }

    func start() {
        installSignalHandlers()

        // 1. Dead-man's switch first: consumes the pipe fd and binds the broker PID to our parent.
        do {
            watchdog = try StopWatchdog(consumingReadFD: configuration.watchdogFD, parentPID: configuration.brokerPID) {
                [latch] trip in
                latch.requestLock(reason: "watchdog trip: \(trip.rawValue)")
                Task { @MainActor in self.terminate(.watchdog(trip)) }
            }
        } catch {
            terminate(.startupFailure("stop watchdog refused to start (\(error))", exitCode: EX_SOFTWARE))
            return
        }

        // 2. Verified broker connection.
        do {
            let verifier = try makeVerifier()
            connection = try GuardianConnection.open(path: configuration.socketPath, verifier: verifier, timeoutMs: 1000)
        } catch {
            terminate(.startupFailure(String(describing: error), exitCode: EX_NOPERM))
            return
        }

        // 3. Physical-activity detector (fail closed without Input Monitoring or a live tap).
        let detector = HidDetector(
            mode: .production, ignoredSourcePID: configuration.ignoreBrokerSyntheticInput ? configuration.brokerPID : nil
        ) { [weak self] reason in
            self?.terminate(.hid(reason))
        }
        hid = detector
        switch detector.arm() {
        case .armed: break
        case .permissionDenied:
            terminate(.startupFailure("Input Monitoring is not granted; refusing to arm", exitCode: EX_NOPERM))
            return
        case .tapUnavailable:
            terminate(.startupFailure("listen-only event tap could not be created", exitCode: EX_UNAVAILABLE))
            return
        }

        // 4. Curtain on every display.
        let curtain = CurtainWindows()
        self.curtain = curtain
        curtain.onCoverageChange = { [weak self] verified in self?.coverageChanged(verified) }
        do {
            try curtain.raise()
        } catch {
            terminate(.startupFailure(String(describing: error), exitCode: EX_UNAVAILABLE))
            return
        }
        guard !terminating else { return }

        startReader()
        startHeartbeat()
        readinessTimer = Timer.scheduledTimer(withTimeInterval: Self.readinessTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.readySent else { return }
                self.terminate(.startupFailure("displays were not verified as covered in time", exitCode: EX_UNAVAILABLE))
            }
        }
        if curtain.displaysVerified { coverageChanged(true) }
    }

    // MARK: Readiness

    private func coverageChanged(_ verified: Bool) {
        guard !terminating else { return }
        if readySent {
            if !verified { terminate(.displayReconfiguration) }
            return
        }
        guard verified, let curtain, curtain.displaysVerified, hid?.isActive == true, watchdog != nil,
            let connection
        else { return }
        let count = curtain.coveredDisplayCount
        guard (1...64).contains(count) else {
            terminate(.startupFailure("unsupported display count \(count)", exitCode: EX_UNAVAILABLE))
            return
        }
        let ready = GuardianMessage(kind: .guardianReady, leaseID: configuration.leaseID, displayCount: count)
        guard connection.send(ready, timeoutMs: Self.writeTimeoutMs) else {
            terminate(.brokerDisconnected("could not deliver guardian_ready"))
            return
        }
        readySent = true
        readinessTimer?.invalidate()
        readinessTimer = nil
    }

    // MARK: Broker channel

    private func startReader() {
        guard let connection else { return }
        connection.startReading(
            onMessage: { [latch] message in
                switch message.typedKind {
                case .ack?, .heartbeat?:
                    return
                case .relock?:
                    latch.requestLock(reason: "broker relock")
                    Task { @MainActor in self.terminate(.brokerRelock(message.reason)) }
                default:
                    // Broker must never send guardian-originated kinds: protocol violation, fail closed.
                    latch.requestLock(reason: "unexpected broker message")
                    Task { @MainActor in self.terminate(.brokerDisconnected("unexpected broker message kind \(message.kind)")) }
                }
            },
            onClosed: { [latch] reason in
                latch.requestLock(reason: reason)
                Task { @MainActor in self.terminate(.brokerDisconnected(reason)) }
            })
    }

    private func startHeartbeat() {
        guard let connection else { return }
        let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        let epoch = HeartbeatEpoch()
        let latch = latch
        timer.setEventHandler {
            guard connection.send(GuardianMessage(kind: .heartbeat, epoch: epoch.next()), timeoutMs: Self.writeTimeoutMs) else {
                latch.requestLock(reason: "guardian heartbeat write failed")
                Task { @MainActor in self.terminate(.brokerDisconnected("guardian heartbeat write failed")) }
                return
            }
        }
        timer.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval, leeway: .milliseconds(50))
        heartbeat = timer
        timer.activate()
    }

    private func makeVerifier() throws -> PeerCodeSignatureVerifier {
        let team = configuration.expectedTeam ?? CodeSignatureIdentity.current()?.teamID
        var cdhash: Data?
        if configuration.allowAdHoc {
            cdhash = configuration.expectedBrokerCDHash ?? Self.codeDirectoryHash(ofPID: configuration.brokerPID)
            guard cdhash?.count == 20 else {
                throw GuardianConnection.ConnectError.verification("cannot determine the ad-hoc broker CDHash")
            }
        } else {
            guard let team, CodeSignatureIdentity.isValidTeamID(team) else {
                throw GuardianConnection.ConnectError.verification("cannot determine expected signing team from running code signature")
            }
        }
        return try PeerCodeSignatureVerifier(
            identifier: configuration.expectedBrokerID, teamID: team, allowedUIDs: [getuid()],
            allowAdHocForDevelopment: configuration.allowAdHoc, developmentCDHash: cdhash)
    }

    static func codeDirectoryHash(ofPID pid: pid_t) -> Data? {
        guard let hash = CodeSignatureIdentity.of(pid: pid)?.cdhash, hash.count == 20 else { return nil }
        return hash
    }

    // MARK: Signals

    private func installSignalHandlers() {
        for (number, name) in [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT"), (SIGHUP, "SIGHUP")] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
            let latch = latch
            source.setEventHandler {
                latch.requestLock(reason: "received \(name)")
                Task { @MainActor in self.terminate(.signal(name)) }
            }
            source.activate()
            signalSources.append(source)
        }
    }

    // MARK: Termination

    func terminate(_ trigger: Trigger) {
        guard !terminating else { return }
        terminating = true

        // 1. Lock first, synchronously.
        let outcome = latch.requestLock(reason: trigger.reason)

        // Stop listening and stop announcing liveness.
        hid?.stop()
        heartbeat?.cancel()
        heartbeat = nil
        readinessTimer?.invalidate()
        readinessTimer = nil

        // 2. Best-effort broker notification.
        if let connection {
            let farewell: GuardianMessage = switch trigger {
            case let .hid(reason):
                GuardianMessage(kind: .hidLatch, leaseID: configuration.leaseID, reason: String(reason.prefix(256)))
            default:
                GuardianMessage(kind: .ack, leaseID: configuration.leaseID, reason: String(trigger.reason.prefix(1024)))
            }
            if case .brokerDisconnected = trigger {} else {
                connection.send(farewell, timeoutMs: Self.farewellTimeoutMs)
            }
            connection.shutdown()
        }

        // 3. Keep the curtain up until the lock screen is observed (bounded), then tear down and exit.
        let lockRequested = outcome == .requested
        Task { @MainActor in
            let observed = lockRequested ? await Self.awaitLockObservation(timeout: Self.lockObservationTimeout) : false
            let displayCount = self.curtain?.coveredDisplayCount ?? 0
            self.curtain?.teardown()
            let summary = Summary(
                leaseID: self.configuration.leaseID, trigger: trigger.kind, reason: trigger.reason,
                readySent: self.readySent, displayCount: displayCount, detector: self.hidBackendName,
                lockRequested: lockRequested, lockObserved: observed)
            emitJSON(summary)
            let status: Int32
            if !lockRequested {
                status = EX_SOFTWARE
            } else if case let .startupFailure(_, code) = trigger {
                status = code
            } else {
                status = EXIT_SUCCESS
            }
            exit(status)
        }
    }

    private var hidBackendName: String? { hid?.lastBackend?.rawValue }

    private static func awaitLockObservation(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if screenIsLocked() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return screenIsLocked()
    }

    private static func screenIsLocked() -> Bool {
        guard let dictionary = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dictionary["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
    }
}
