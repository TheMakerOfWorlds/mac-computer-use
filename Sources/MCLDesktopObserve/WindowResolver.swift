import AppKit
import ApplicationServices
import Darwin
import Foundation
import MCLContracts

extension RectValue {
    init(_ rect: CGRect) { self.init(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height) }
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct WindowResolver {
    private struct Key: Hashable {
        let client: String
        let generation: UInt64
        let windowGeneration: UInt64
        let process: ProcessIdentity
        let windowID: UInt32
    }

    private var handles: [Key: String] = [:]
    private var keys: [String: Key] = [:]

    mutating func list(_ rows: [WindowDescriptor], bundleID: String?, context: SessionContext) throws -> [WindowDescriptor] {
        guard Set(rows.map(\.windowID)).count == rows.count else {
            throw MCLError(code: .ambiguousTarget, message: "Window inventory contains a duplicate ID.")
        }
        let visibleKeys = rows.map { key($0, context) }
        let present = Set(visibleKeys)
        for old in handles.keys where old.client == context.clientID && (bundleID == nil || old.process.bundleID == bundleID)
            && !present.contains(old) { discard(old) }
        return rows.map { register($0, context: context) }
    }

    mutating func register(_ row: WindowDescriptor, context: SessionContext) -> WindowDescriptor {
        let identity = key(row, context)
        let token = handles[identity] ?? CompactHandle.make("w")
        handles[identity] = token
        keys[token] = identity
        return descriptor(row, token, context.generation)
    }

    func windowID(_ token: String, context: SessionContext) throws -> UInt32 {
        guard let identity = keys[token], identity.client == context.clientID, identity.generation == context.generation else { throw stale() }
        return identity.windowID
    }

    func sourceGeneration(_ token: String, context: SessionContext) throws -> UInt64 {
        _ = try windowID(token, context: context)
        guard let identity = keys[token] else { throw stale() }
        return identity.windowGeneration
    }

    mutating func validate(_ token: String, rows: [WindowDescriptor], context: SessionContext) throws -> WindowDescriptor {
        let id = try windowID(token, context: context)
        let matches = rows.filter { $0.windowID == id }
        guard let identity = keys[token], matches.count == 1, let row = matches.first, key(row, context) == identity else {
            if let old = keys[token] { discard(old) }
            throw stale()
        }
        return descriptor(row, token, context.generation)
    }

    private func key(_ row: WindowDescriptor, _ context: SessionContext) -> Key {
        Key(client: context.clientID, generation: context.generation, windowGeneration: row.generation,
            process: row.process, windowID: row.windowID)
    }
    private mutating func discard(_ key: Key) { if let token = handles.removeValue(forKey: key) { keys.removeValue(forKey: token) } }
    private func stale() -> MCLError { MCLError(code: .staleRef, message: "Window handle is unknown or its identity has changed.") }
    private func descriptor(_ row: WindowDescriptor, _ handle: String, _ generation: UInt64) -> WindowDescriptor {
        WindowDescriptor(handle: handle, windowID: row.windowID, process: row.process, title: row.title, bounds: row.bounds,
                         isMinimized: row.isMinimized, isOnScreen: row.isOnScreen, isShelved: row.isShelved,
                         documentID: row.documentID, generation: generation, discovery: row.discovery)
    }
}

enum NativeWindows {
    static func startTime(_ pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var proc = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &proc, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size, proc.kp_proc.p_pid == pid else { return nil }
        return startMicros(proc.kp_proc.p_starttime)
    }

    static func startMicros(_ time: timeval) -> UInt64? {
        guard time.tv_sec > 0, (0..<1_000_000).contains(time.tv_usec) else { return nil }
        let (seconds, overflow) = UInt64(time.tv_sec).multipliedReportingOverflow(by: 1_000_000)
        let (micros, carry) = seconds.addingReportingOverflow(UInt64(time.tv_usec))
        return overflow || carry ? nil : micros
    }

    static func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            throw MCLError(code: .windowTargetUnverified, message: "Window inventory is unavailable.")
        }
        let displays = displayBounds()
        let stage = (CFPreferencesCopyAppValue("GloballyEnabled" as CFString, "com.apple.WindowManager" as CFString) as? NSNumber)?.boolValue == true
        var processes: [pid_t: ProcessIdentity] = [:]
        var windowsByPID: [pid_t: [UInt32: AXUIElement]] = [:]
        let query = AXQuery()
        let rows = list.compactMap { row -> WindowDescriptor? in
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32, let id = row[kCGWindowNumber as String] as? UInt32, id != 0,
                  windowID == nil || windowID == id,
                  let rawBounds = row[kCGWindowBounds as String] as? [String: Any], let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary),
                  [bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height].allSatisfy(\.isFinite),
                  !bounds.isEmpty, !bounds.isInfinite else { return nil }
            if processes[pid] == nil {
                guard let start = startTime(pid), let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
                processes[pid] = ProcessIdentity(pid: pid, startTimeMicros: start, bundleID: bundle)
            }
            guard let process = processes[pid], bundleID == nil || process.bundleID == bundleID else { return nil }
            if accessibility, windowsByPID[pid] == nil { windowsByPID[pid] = (try? ExactAX.windows(pid, query: query)) ?? [:] }
            let element = windowsByPID[pid]?[id]
            let metadata = element.flatMap { try? query.attributes($0, ["AXDocument", "AXMinimized", "AXSubrole", "AXSize", "AXRole"]) }
            let minimized = metadata?[1] as? Bool == true
            let onScreen = !minimized && row[kCGWindowIsOnscreen as String] as? Bool == true
                && (displays?.contains { $0.intersects(bounds) } ?? false)
            let shelved = shelf(stage: stage, layer: row[kCGWindowLayer as String] as? Int, bounds: bounds, displays: displays ?? [], subrole: metadata?[2] as? String,
                               logicalSize: axSize(metadata?[3]), minimized: minimized)
            guard startTime(pid) == process.startTimeMicros else { return nil }
            let title = row[kCGWindowName as String] as? String ?? ""
            let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue ?? (row[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let document = metadata?[0] as? String ?? (metadata?[0] as? URL)?.absoluteString
            return WindowDescriptor(handle: "", windowID: id, process: process, title: title,
                                    bounds: RectValue(bounds), isMinimized: minimized, isOnScreen: onScreen, isShelved: shelved,
                                    documentID: document.flatMap { $0.isEmpty ? nil : $0 }, discovery: .init(
                                        regularApp: NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular,
                                        axWindow: element != nil, role: metadata?[4] as? String, subrole: metadata?[2] as? String,
                                        layer: layer, alpha: alpha))
        }
        return rows.sorted {
            let left = ($0.isOnScreen ? 0 : 1, $0.title.isEmpty ? 1 : 0, -($0.bounds.width * $0.bounds.height))
            let right = ($1.isOnScreen ? 0 : 1, $1.title.isEmpty ? 1 : 0, -($1.bounds.width * $1.bounds.height))
            return left < right
        }
    }

    static func shelf(stage: Bool, layer: Int?, bounds: CGRect, displays: [CGRect], subrole: String?, logicalSize: CGSize?, minimized: Bool) -> Bool {
        guard stage, layer == 0, !minimized, subrole == "AXStandardWindow", let size = logicalSize,
              size.width > bounds.width * 2, size.height > bounds.height * 2 else { return false }
        return displays.contains { display in
            display.intersects(bounds) && bounds.width <= min(240, display.width * 0.16) &&
                (abs(bounds.minX - display.minX) <= 32 || abs(bounds.maxX - display.maxX) <= 32)
        }
    }

    private static func displayBounds() -> [CGRect]? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).map(CGDisplayBounds)
    }
}

enum ExactAX {
    typealias WindowFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let lookup: WindowFunction? = {
        guard let framework = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let symbol = dlsym(framework, "_AXUIElementGetWindow") else { dlclose(framework); return nil }
        return unsafeBitCast(symbol, to: WindowFunction.self)
    }()

    static func windows(_ pid: pid_t, query: AXQuery, axEnabler: ProcessAXEnabler = .shared) throws -> [UInt32: AXUIElement] {
        guard let lookup else { return [:] }
        axEnabler.ensureEnabled(pid: pid)
        let app = AXUIElementCreateApplication(pid)
        let count = try query.count(app, "AXWindows")
        guard count <= 256 else { return [:] }
        var result: [UInt32: AXUIElement] = [:]
        var ambiguous = Set<UInt32>()
        for offset in stride(from: 0, to: count, by: 32) {
            for element in try query.page(app, "AXWindows", offset, min(32, count - offset)) {
                var id: CGWindowID = 0
                try query.requireOwner(element, pid)
                try query.prepare(element)
                guard lookup(element, &id) == .success, id != 0 else { continue }
                if result.updateValue(element, forKey: id) != nil { ambiguous.insert(id) }
            }
        }
        for id in ambiguous { result.removeValue(forKey: id) }
        return result
    }
}
