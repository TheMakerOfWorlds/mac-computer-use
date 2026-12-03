import ApplicationServices
import Darwin
import Foundation
import MCLContracts
import Synchronization

/// Enables full Accessibility trees (especially for Electron/Chromium apps such as VS Code, Slack, Discord, and Claude)
/// by setting `AXManualAccessibility` and, where supported, `AXEnhancedUserInterface` on the application AX element.
///
/// Results are cached per `(pid, startTimeMicros)` and automatically invalidated when a process exits or restarts.
public final class ProcessAXEnabler: Sendable {
    public struct Result: Equatable, Sendable {
        public let enabled: Bool
        public let cached: Bool
        public let manual: Bool
        public let enhanced: Bool

        public init(enabled: Bool, cached: Bool, manual: Bool, enhanced: Bool) {
            self.enabled = enabled
            self.cached = cached
            self.manual = manual
            self.enhanced = enhanced
        }
    }

    private struct CacheEntry: Sendable {
        let startTimeMicros: UInt64
        let manual: Bool
        let enhanced: Bool
    }

    public static let shared = ProcessAXEnabler()

    private let isTrusted: @Sendable () -> Bool
    private let startTime: @Sendable (pid_t) -> UInt64?
    private let applyAttributes: @Sendable (pid_t) -> (manual: Bool, enhanced: Bool)
    private let cache = Mutex<[pid_t: CacheEntry]>([:])

    public init(
        isTrusted: (@Sendable () -> Bool)? = nil,
        startTime: (@Sendable (pid_t) -> UInt64?)? = nil,
        applyAttributes: (@Sendable (pid_t) -> (manual: Bool, enhanced: Bool))? = nil
    ) {
        self.isTrusted = isTrusted ?? { AXIsProcessTrusted() }
        self.startTime = startTime ?? { NativeWindows.startTime($0) }
        self.applyAttributes = applyAttributes ?? { pid in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            let manualErr = AXUIElementSetAttributeValue(
                app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            let enhancedErr = AXUIElementSetAttributeValue(
                app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            return (manual: manualErr == .success, enhanced: enhancedErr == .success)
        }
    }

    @discardableResult
    public func ensureEnabled(pid: pid_t) -> Result {
        guard pid > 0, isTrusted() else {
            return Result(enabled: false, cached: false, manual: false, enhanced: false)
        }
        guard let currentStart = startTime(pid) else {
            cache.withLock { _ = $0.removeValue(forKey: pid) }
            return Result(enabled: false, cached: false, manual: false, enhanced: false)
        }
        if let entry = cache.withLock({ $0[pid] }), entry.startTimeMicros == currentStart {
            return Result(enabled: true, cached: true, manual: entry.manual, enhanced: entry.enhanced)
        }

        let applied = applyAttributes(pid)
        if applied.manual || applied.enhanced {
            cache.withLock { table in
                table[pid] = CacheEntry(
                    startTimeMicros: currentStart,
                    manual: applied.manual,
                    enhanced: applied.enhanced
                )
                if table.count > 256 {
                    table = table.filter { cachedPID, entry in
                        startTime(cachedPID) == entry.startTimeMicros
                    }
                }
            }
            return Result(enabled: true, cached: false, manual: applied.manual, enhanced: applied.enhanced)
        }

        cache.withLock { _ = $0.removeValue(forKey: pid) }
        return Result(enabled: false, cached: false, manual: false, enhanced: false)
    }

    @discardableResult
    public func ensureEnabled(process: ProcessIdentity) -> Result {
        ensureEnabled(pid: process.pid)
    }

    public func invalidate(pid: pid_t) {
        cache.withLock { _ = $0.removeValue(forKey: pid) }
    }
}
