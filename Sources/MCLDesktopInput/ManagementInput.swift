import AppKit
import ApplicationServices
import MCLContracts

@MainActor private final class WorkspaceLaunch {
    private(set) var result: Result<NSRunningApplication, Error>?

    init(_ url: URL, configuration: NSWorkspace.OpenConfiguration) {
        // LaunchServices calls this on a background queue. The closure must not inherit this init's
        // @MainActor isolation, or Swift 6's runtime isolation check traps (SIGTRAP) the whole app.
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { @Sendable app, error in
            let pid = app?.processIdentifier
            Task { @MainActor in
                if let pid, let running = NSRunningApplication(processIdentifier: pid) { self.result = .success(running) }
                else { self.result = .failure(error ?? failure(.outcomeUnknown)) }
            }
        }
    }
}

@MainActor public protocol InputSpaceAdapter {
    func list(context: SessionContext) throws -> JSONValue
    func prepareNonFollowingPlacement(window: InputTarget, space: String, context: SessionContext) throws
        -> PreparedInput
}

struct WindowGeometryEdit {
    let old: CGRect, desired: CGRect
    init(_ fields: InputArguments, old: CGRect) throws {
        try fields.keysOnly("x", "y", "width", "height")
        guard !fields.isEmpty, [old.origin.x, old.origin.y, old.size.width, old.size.height].allSatisfy(\.isFinite),
            old.size.width > 0, old.size.height > 0
        else { throw failure(.invalidRequest) }
        for key in fields.keys {
            _ = try fields.integer(
                key, range: (["width", "height"].contains(key) ? 1 : Int(Int32.min))...Int(Int32.max), default: 0)
        }
        self.old = old
        desired = CGRect(
            x: fields["x"]?.doubleValue ?? old.origin.x, y: fields["y"]?.doubleValue ?? old.origin.y,
            width: fields["width"]?.doubleValue ?? old.width, height: fields["height"]?.doubleValue ?? old.height)
    }

    @MainActor func plan(
        check: @escaping PreparedInput.Check, bounds: @escaping @MainActor @Sendable () throws -> CGRect?,
        move: @escaping @MainActor @Sendable (CGPoint) throws -> Void,
        resize: @escaping @MainActor @Sendable (CGSize) throws -> Void
    ) -> PreparedInput {
        let gate: PreparedInput.Check = {
            try check()
            guard try bounds() == old else { throw failure(.staleRef) }
        }
        return PreparedInput(check: gate) { fence in
            if desired.origin != old.origin { try move(desired.origin) }
            if desired.size != old.size {
                if desired.origin != old.origin {
                    guard
                        try await settledInput(
                            fence,
                            matches: {
                                try check()
                                guard let current = try bounds(), current.size == old.size else {
                                    throw failure(.staleRef)
                                }
                                return current.origin == desired.origin
                            })
                    else { return InputEffect(false) }
                }
                try check()
                guard try bounds() == CGRect(origin: desired.origin, size: old.size) else { throw failure(.staleRef) }
                try fence.check()
                try resize(desired.size)
            }
            return try await InputEffect(
                settledInput(fence) {
                    try check(); return try bounds() == desired
                })
        }
    }
}

@MainActor func clipboardWritePlan(
    text: String, check: @escaping PreparedInput.Check,
    changeCount: @escaping @MainActor @Sendable () -> Int, clear: @escaping @MainActor @Sendable () -> Int,
    set: @escaping @MainActor @Sendable (String) -> Bool, read: @escaping @MainActor @Sendable () -> String?
) -> PreparedInput {
    return PreparedInput(check: {
        try check()
    }) { fence in
        _ = clear()
        try check()
        try fence.check()
        guard set(text) else { return InputEffect(false) }
        let written = changeCount()
        try check()
        try fence.check()
        let matches = read()?.utf16.elementsEqual(text.utf16) == true
        return InputEffect(matches && changeCount() == written)
    }
}

extension LiveMacOSInputDriver {
    struct ResolvedApp {
        let bundleID: String
        let names: [String]
    }

    private static func appInventory() -> [ResolvedApp] {
        var inventory: [ResolvedApp] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let bundle = app.bundleIdentifier else { continue }
            inventory.append(ResolvedApp(bundleID: bundle, names: [app.localizedName, app.bundleURL?.deletingPathExtension().lastPathComponent].compactMap { $0 }))
        }
        let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                     (NSHomeDirectory() as NSString).appendingPathComponent("Applications")]
        for root in roots {
            guard let urls = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: root),
                                                                            includingPropertiesForKeys: nil,
                                                                            options: [.skipsHiddenFiles]) else { continue }
            for url in urls where url.pathExtension.lowercased() == "app" {
                guard let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { continue }
                let display = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? url.deletingPathExtension().lastPathComponent
                let names = [display, bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, url.deletingPathExtension().lastPathComponent].compactMap { $0 }
                inventory.append(ResolvedApp(bundleID: bundleID, names: names))
            }
        }
        return inventory
    }

    public static func resolveAppBundleID(_ token: String) throws -> String {
        if token.contains("/") {
            let expanded = (token as NSString).expandingTildeInPath
            if let bundleID = Bundle(path: expanded)?.bundleIdentifier { return bundleID }
            let name = URL(fileURLWithPath: expanded).lastPathComponent
            return try resolveAppName(name, inventory: appInventory())
        }
        if token.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: token), let canonical = Bundle(url: url)?.bundleIdentifier { return canonical }
        return try resolveAppName(token, inventory: appInventory())
    }

    static func resolveAppName(_ token: String, inventory: [ResolvedApp]) throws -> String {
        let base = token.contains("/") ? URL(fileURLWithPath: token).lastPathComponent : token
        let query = base.lowercased().hasSuffix(".app") ? String(base.dropLast(4)) : base
        let candidates = Set(inventory.filter { item in
            item.bundleID.caseInsensitiveCompare(base) == .orderedSame || item.names.contains { $0.caseInsensitiveCompare(query) == .orderedSame }
        }.map(\.bundleID)).sorted()
        guard candidates.count == 1 else {
            if candidates.count > 1 {
                throw MCLError(code: .ambiguousTarget, message: "app_name_ambiguous", details: [
                    "candidates": .array(candidates.map(JSONValue.string))
                ])
            }
            throw failure(.staleRef, "app_not_found")
        }
        return candidates[0]
    }

    public func scopedAppProcess(_ app: String, context: SessionContext) throws -> ProcessIdentity? {
        try sessionCheck(context: context)
        return try scopedAppProcess(app, scope: InputScope(context))
    }

    private func scopedAppProcess(_ app: String, scope: InputScope) throws -> ProcessIdentity? {
        if let process = apps[scope]?[app] {
            guard identity(process.pid) == process else { throw failure(.staleRef, "app_handle_expired") }
            return process
        }
        if CompactHandle.isValid(app, prefix: "a") || app.hasPrefix("app_") { throw failure(.staleRef) }
        return nil
    }

    func resolvedBundle(_ app: String, scope: InputScope) throws -> String {
        try scopedAppProcess(app, scope: scope)?.bundleID ?? Self.resolveAppBundleID(app)
    }

    func process(for app: String, scope: InputScope) throws -> ProcessIdentity? {
        let bundle = try resolvedBundle(app, scope: scope)
        try protected(bundle)
        if let process = apps[scope]?[app] { return process }
        let matches = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).compactMap { identity($0.processIdentifier) }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    static func closeWitnessSettled(
        matchPIDs: [Int32?], expectedPID: pid_t, processStillMatches: Bool,
        currentAXWindowID: UInt32?, expectedWindowID: UInt32
    ) throws -> Bool {
        if matchPIDs.isEmpty { return true }
        guard matchPIDs.count == 1, matchPIDs[0] == expectedPID, processStillMatches else {
            throw failure(.staleRef)
        }
        // AppKit tears down the NSWindow AXUIElement ~10-30ms before WindowServer removes the CGWindowID.
        // Keep polling while the same process's dying window is still fading out; fail closed if AX points elsewhere.
        if currentAXWindowID == nil || currentAXWindowID == expectedWindowID { return false }
        throw failure(.staleRef)
    }

    func protected(_ bundle: String) throws {
        if router.isProtectedSurface(bundleID: bundle, role: nil, subrole: nil, windowTitle: nil) {
            throw failure(.protectedSurface)
        }
    }
    func appToken(_ process: ProcessIdentity, scope: InputScope) -> String {
        if let key = apps[scope]?.first(where: { $0.value == process })?.key { return key }
        let key = CompactHandle.make("a")
        apps[scope, default: [:]][key] = process
        return key
    }
    private func appDisplayName(_ app: NSRunningApplication, process: ProcessIdentity) -> String {
        app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? process.bundleID
    }

    private func appHasUsefulWindow(_ process: ProcessIdentity, rows: [[String: Any]]) -> Bool {
        rows.contains { row in
            guard let id = row[kCGWindowNumber as String] as? UInt32, let box = bounds(row), !box.isEmpty else { return false }
            if row[kCGWindowIsOnscreen as String] as? Bool == true { return true }
            let ax = AXIsProcessTrusted() ? currentAXWindow(pid: process.pid, windowID: id) : nil
            return usefulWindow(bundle: process.bundleID, regular: false, row: row, ax: ax,
                                minimized: ax.flatMap { read($0, kAXMinimizedAttribute) as? Bool } == true)
        }
    }

    private func usefulWindow(bundle: String, regular: Bool, row: [String: Any], ax: AXUIElement?, minimized: Bool) -> Bool {
        if minimized || row[kCGWindowIsOnscreen as String] as? Bool == true { return true }
        return WindowDescriptor.Discovery(regularApp: regular, axWindow: ax != nil,
            role: ax.flatMap { read($0, kAXRoleAttribute) as? String }, subrole: ax.flatMap { read($0, kAXSubroleAttribute) as? String })
            .useful(bundle: bundle, title: row[kCGWindowName as String] as? String ?? "", onScreen: false, minimized: false,
                    document: ax.flatMap { read($0, kAXDocumentAttribute) } != nil)
    }

    func listWindows(_ scope: InputScope, process: ProcessIdentity?, generation: UInt64, all: Bool = false) throws -> JSONValue {
        guard AXIsProcessTrusted() else { throw failure(.permissionDenied) }
        var candidates: [JSONValue] = []
        for row in try rows() {
            guard let id = row[kCGWindowNumber as String] as? UInt32,
                let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                process == nil || process?.pid == pid,
                let owner = identity(pid), process == nil || process == owner,
                let rawBounds = row[kCGWindowBounds as String] as? [String: Any],
                let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary)
            else { continue }
            let ax = currentAXWindow(pid: pid, windowID: id)
            let minimized = ax.flatMap { read($0, kAXMinimizedAttribute) as? Bool } == true
            let prior = windows[scope]?.values.first {
                $0.target.windowID == id && $0.target.process == owner && ($0.ax == nil || ax == nil || CFEqual($0.ax!, ax!))
            }
            let target =
                prior?.target
                ?? InputTarget(handle: CompactHandle.make("w"), generation: generation, process: owner, windowID: id)
            windows[scope, default: [:]][target.handle] = Window(target: target, ax: ax)
            guard all || usefulWindow(bundle: owner.bundleID, regular: NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular,
                                      row: row, ax: ax, minimized: minimized) else { continue }
            let item = JSONValue.object([
                    "window": .string(target.handle), "app": .string(appToken(owner, scope: scope)),
                    "bundleId": .string(owner.bundleID),
                    "onScreen": .bool(!minimized && row[kCGWindowIsOnscreen as String] as? Bool == true),
                    "minimized": .bool(minimized),
                    "title": .string(row[kCGWindowName as String] as? String ?? ""),
                    "bounds": .array([bounds.minX, bounds.minY, bounds.width, bounds.height].map {
                        .int(Int64($0.rounded()))
                    }),
                ])
            candidates.append(item)
        }
        return .array(candidates)
    }
    static func appList(_ apps: [(process: ProcessIdentity, name: String, regular: Bool)], all: Bool,
                        useful: (ProcessIdentity) -> Bool, token: (ProcessIdentity) -> String) -> JSONValue {
        let counts = Dictionary(grouping: apps, by: { $0.process.bundleID }).mapValues(\.count)
        let visible = apps.filter { all || $0.regular || useful($0.process) }.sorted {
            ($0.process.bundleID, $0.name, $0.process.pid) < ($1.process.bundleID, $1.name, $1.process.pid)
        }
        return .array(visible.map { app in
            .object(["app": .string(token(app.process)), "bundleId": .string(app.process.bundleID), "name": .string(app.name),
                     "instances": .int(Int64(counts[app.process.bundleID] ?? 1))])
        })
    }

    public func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        switch try args.string("op") {
        case "app.list":
            let all = try args["all"].map { value in
                guard let flag = value.boolValue else { throw failure(.invalidRequest) }
                return flag
            } ?? false
            let windowRows = all ? [:] : Dictionary(grouping: (try? rows()) ?? [], by: { $0[kCGWindowOwnerPID as String] as? pid_t })
            let processes = NSWorkspace.shared.runningApplications.compactMap { app -> (ProcessIdentity, String, Bool)? in
                guard let proc = identity(app.processIdentifier) else { return nil }
                return (proc, appDisplayName(app, process: proc), app.activationPolicy == .regular)
            }
            return Self.appList(processes, all: all, useful: { appHasUsefulWindow($0, rows: windowRows[$0.pid] ?? []) },
                                token: { appToken($0, scope: scope) })
        case "window.list":
            let proc = try args["app"]?.stringValue.flatMap { try process(for: $0, scope: scope) }
            if args["app"] != nil, proc == nil || proc != proc.flatMap({ identity($0.pid) }) {
                throw failure(.staleRef)
            }
            let all = try args["all"].map { value in
                guard let flag = value.boolValue else { throw failure(.invalidRequest) }
                return flag
            } ?? false
            return try listWindows(scope, process: proc, generation: context.generation, all: all)
        case "window.geometry":
            let target = try manageTarget(args, context: context)
            guard let handle = args["window"]?.stringValue, let window = windows[scope]?[handle] else { throw failure(.staleRef) }
            try checkWindow(window, context: context)
            guard let current = try row(target).flatMap(bounds) else { throw failure(.staleRef) }
            return .object(["x": .int(Int64(current.minX.rounded())), "y": .int(Int64(current.minY.rounded())),
                            "width": .int(Int64(current.width.rounded())), "height": .int(Int64(current.height.rounded()))])
        case "space.list":
            if let spaces { return try spaces.list(context: context) }
            throw failure(.unsupported, "no qualified Space inventory adapter")
        case "clipboard.read":
            guard context.allowClipboard else { throw failure(.permissionDenied) }
            return NSPasteboard.general.string(forType: .string).map(JSONValue.string) ?? .null
        default: throw failure(.invalidRequest)
        }
    }
    public func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        if let key = args["window"]?.stringValue {
            guard let win = windows[scope]?[key], let proc = win.target.process, identity(proc.pid) == proc else {
                throw failure(.staleRef)
            }
            let identityMatches = win.ax == nil || Self.windowID(win.ax!) == win.target.windowID
            let currentRow = try row(win.target)
            guard identityMatches || currentRow != nil else { throw failure(.staleRef) }
            try protected(proc.bundleID)
            return win.target
        }
        switch try args.string("op") {
        case "app.quit":
            let key = try args.string("app")
            guard let proc = try process(for: key, scope: scope), identity(proc.pid) == proc else { throw failure(.staleRef) }
            try protected(proc.bundleID)
            return InputTarget(handle: key, generation: context.generation, process: proc)
        case "app.launch":
            let bundle = try resolvedBundle(args.string("app"), scope: scope)
            try protected(bundle)
            return InputTarget(handle: "launch:" + bundle, generation: context.generation)
        case "clipboard.write": return InputTarget(handle: "clipboard", generation: context.generation)
        default: throw failure(.invalidRequest)
        }
    }
    func checkWindow(_ win: Window, context: SessionContext) throws {
        try sessionCheck(context: context)
        guard AXIsProcessTrusted() else { throw failure(.permissionDenied) }
        guard let proc = win.target.process, identity(proc.pid) == proc, let ax = win.ax,
            Self.windowID(ax) == win.target.windowID,
            try row(win.target) != nil
        else { throw failure(.staleRef) }
        try secureCheck(ax, bundle: proc.bundleID, title: read(ax, kAXTitleAttribute) as? String)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(ax, "AXSheets" as CFString, &value)
        if status == .attributeUnsupported || status == .noValue { return }
        guard status == .success, let sheets = value as? [AXUIElement] else { throw failure(.securityUnverified) }
        for sheet in sheets {
            var sheetPID: pid_t = 0
            guard AXUIElementGetPid(sheet, &sheetPID) == .success, sheetPID == proc.pid else { throw failure(.windowTargetUnverified) }
            let title = read(sheet, kAXTitleAttribute) as? String
            try secureCheck(sheet, bundle: proc.bundleID, title: title)
        }
    }
    static func isDocumentSheet(role: String?, identifier: String?, defaultButton: String?, title: String?) -> Bool {
        guard role == "AXSheet" else { return false }
        if let identifier, ["NSOpenPanel", "NSSavePanel", "NSPrintPanel"].contains(identifier) { return true }
        guard let title, let defaultButton, ["Open", "Save", "Print"].contains(defaultButton) else { return false }
        return title == defaultButton || (defaultButton == "Save" && title == "Save As")
    }
    static func backgroundLaunchConfiguration() -> NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = false
        config.promptsUserIfNeeded = false
        return config
    }
    public func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws
        -> PreparedInput
    {
        let plan = try managementPlan(args, target: target, context: context)
        return args["op"]?.stringValue == "window.focus" ? plan : backgroundMonitor(plan, context: context)
    }
    private func managementPlan(_ args: InputArguments, target: InputTarget, context: SessionContext) throws
        -> PreparedInput
    {
        let operation = try args.string("op")
        let check: PreparedInput.Check = {
            guard try self.manageTarget(args, context: context) == target else { throw failure(.staleRef) }
        }
        switch operation {
        case "clipboard.write":
            guard context.allowClipboard else { throw failure(.permissionDenied) }
            let text = try args.string("text", empty: true, max: 1_048_576)
            let board = NSPasteboard.general
            return clipboardWritePlan(
                text: text, check: check, changeCount: { board.changeCount },
                clear: { board.clearContents() }, set: { board.setString($0, forType: .string) }
            ) { board.string(forType: .string) }
        case "app.launch":
            let bundle = try resolvedBundle(args.string("app"), scope: InputScope(context))
            guard launchQualified(bundle), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle),
                Bundle(url: url)?.bundleIdentifier == bundle
            else { throw failure(.unsupported, "requires_user_launch") }
            let runningApplications = {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundle).filter { !$0.isTerminated }
            }
            let hasOnScreenWindow: (NSRunningApplication) throws -> Bool = { app in
                try self.rows().contains { row in
                    guard row[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier,
                        row[kCGWindowLayer as String] as? Int == 0,
                        row[kCGWindowIsOnscreen as String] as? Bool == true,
                        let raw = row[kCGWindowBounds as String] as? [String: Any],
                        let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary)
                    else { return false }
                    return bounds.width >= 50 && bounds.height >= 50
                }
            }
            func readyWindowHandle(_ process: ProcessIdentity) async throws -> String? {
                if let register = self.launchedWindow { return try await register(process, context) }
                guard let rows = try self.listWindows(InputScope(context), process: process, generation: context.generation).arrayValue else { return nil }
                return rows.first {
                    $0["bundleId"] == .string(bundle) && $0["onScreen"] == .bool(true) && $0["minimized"] != .bool(true)
                }?["window"]?.stringValue
            }
            return .init(check: check) { fence in
                let start = ContinuousClock.now, deadline = start + .seconds(2)
                let initial = runningApplications()
                guard initial.count <= 1 else { throw failure(.ambiguousTarget) }
                let cold = initial.isEmpty ? WorkspaceLaunch(url, configuration: Self.backgroundLaunchConfiguration()) : nil
                var reopen: WorkspaceLaunch?, started: ProcessIdentity?
                while ContinuousClock.now < deadline {
                    try fence.check(); try self.sessionCheck(context: context)
                    if let app = try initial.first ?? cold?.result?.get() {
                        guard let process = self.identity(app.processIdentifier), process.bundleID == bundle, !app.isTerminated,
                            started == nil || started == process else { throw failure(.staleRef) }
                        started = process
                        if let reopened = try reopen?.result?.get(), reopened.processIdentifier != process.pid { throw failure(.staleRef) }
                        if try hasOnScreenWindow(app) {
                            if let handle = try await readyWindowHandle(process) {
                                return InputEffect(true, reason: "window=\(handle)", interference: reopen == nil ? .unknown : .expectedForeground)
                            }
                        } else if context.allowForeground, reopen == nil, .now >= start + .milliseconds(350) {
                            let config = Self.backgroundLaunchConfiguration()
                            config.activates = true
                            try fence.check(); if app.isHidden { app.unhide() }
                            try fence.check(); reopen = WorkspaceLaunch(url, configuration: config)
                        }
                    }
                    try await Task.sleep(until: min(deadline, .now + .milliseconds(20)), clock: .continuous)
                }
                guard let started, self.identity(started.pid) == started else { throw failure(.timeout, "launch_not_confirmed") }
                guard let app = NSRunningApplication(processIdentifier: started.pid), try !hasOnScreenWindow(app) else {
                    throw failure(.windowTargetUnverified, "window_registration_unverified")
                }
                return InputEffect(true, reason: "process_started_no_window", interference: reopen == nil ? .unknown : .expectedForeground)
            }
        case "app.quit":
            guard let proc = target.process, let app = NSRunningApplication(processIdentifier: proc.pid) else {
                throw failure(.staleRef)
            }
            return .init(check: check) { fence in
                guard app.terminate() else { return InputEffect(false) }
                return try await InputEffect(
                    settledInput(fence, timeout: 1.5, maxAttempts: 75) {
                        try self.sessionCheck(context: context); return app.isTerminated
                    })
            }
        default: break
        }
        guard var win = windows[InputScope(context)]?[target.handle], let proc = target.process else {
            throw failure(.staleRef)
        }
        if win.ax == nil, let refreshed = currentAXWindow(pid: proc.pid, windowID: target.windowID ?? 0) {
            win.ax = refreshed
            windows[InputScope(context)]?[target.handle] = win
        }
        if operation == "window.focus" {
            let app = NSRunningApplication(processIdentifier: proc.pid)
            guard let app, !app.isTerminated else { throw failure(.staleRef) }
            let focusCheck: PreparedInput.Check = {
                try check()
                try self.protected(proc.bundleID)
                guard self.identity(proc.pid) == proc, let row = try self.row(target),
                    row[kCGWindowOwnerPID as String] as? Int32 == proc.pid
                else { throw failure(.staleRef) }
                if let ax = self.currentAXWindow(pid: proc.pid, windowID: target.windowID ?? 0) {
                    try self.secureCheck(ax, bundle: proc.bundleID, title: self.read(ax, kAXTitleAttribute) as? String)
                }
            }
            return .init(check: focusCheck) { fence in
                app.unhide()
                win.ax = win.ax ?? self.currentAXWindow(pid: proc.pid, windowID: target.windowID ?? 0)
                if let ax = win.ax {
                    if self.read(ax, kAXMinimizedAttribute) as? Bool == true, try self.canSet(ax, kAXMinimizedAttribute) {
                        try self.write(ax, kAXMinimizedAttribute, NSNumber(value: false))
                    }
                    _ = AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
                    if try self.canSet(ax, kAXMainAttribute) { try self.write(ax, kAXMainAttribute, NSNumber(value: true)) }
                }
                let isOnScreen = {
                    guard let row = try? self.row(target),
                        row[kCGWindowIsOnscreen as String] as? Bool == true,
                        row[kCGWindowLayer as String] as? Int == 0,
                        let raw = row[kCGWindowBounds as String] as? [String: Any],
                        let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary)
                    else { return false }
                    return bounds.width >= 50 && bounds.height >= 50
                }
                let needsReopen = win.ax == nil || !isOnScreen()
                if needsReopen {
                    guard context.allowForeground else { throw failure(.foregroundDisallowed) }
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: proc.bundleID) else {
                        throw failure(.unsupported)
                    }
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    config.createsNewApplicationInstance = false
                    config.promptsUserIfNeeded = false
                    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                }
                guard app.activate() else { throw failure(.outcomeUnknown) }
                let settled = try await settledInput(fence, timeout: 1.5, maxAttempts: 15) {
                    try self.sessionCheck(context: context)
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == proc.pid else { return false }
                    win.ax = self.currentAXWindow(pid: proc.pid, windowID: target.windowID ?? 0) ?? win.ax
                    if let ax = win.ax { self.windows[InputScope(context)]?[target.handle] = win; return Self.windowID(ax) == target.windowID }
                    return isOnScreen()
                }
                return InputEffect(settled, reason: settled ? "focused" : "focus_timeout", interference: .expectedForeground)
            }
        }
        let gate: PreparedInput.Check = {
            try check()
            try self.checkWindow(win, context: context)
        }
        try gate()
        switch operation {
        case "window.place":
            guard let spaces else { throw failure(.unsupported, "no qualified non-following Space adapter") }
            let plan = try spaces.prepareNonFollowingPlacement(
                window: target, space: args.string("space"), context: context)
            return .init(
                check: {
                    try gate()
                    try plan.check()
                }, write: plan.write)
        case "window.minimize", "window.restore":
            let desired = operation == "window.minimize"
            guard let ax = win.ax, try canSet(ax, kAXMinimizedAttribute) else { throw failure(.unsupported) }
            return .init(check: gate) { fence in
                try self.write(ax, kAXMinimizedAttribute, NSNumber(value: desired))
                return try await InputEffect(
                    settledInput(fence) {
                        try gate()
                        return self.read(ax, kAXMinimizedAttribute) as? Bool == desired
                    })
            }
        case "window.close", "window.zoom":
            let attr = operation == "window.close" ? kAXCloseButtonAttribute : kAXZoomButtonAttribute
            guard let ax = win.ax, let button = element(ax, attr) else { throw failure(.unsupported) }
            let original = try row(target).flatMap(bounds)
            guard
                let plan = try advertisedAction(
                    check: {
                try gate()
                        guard let current = self.element(ax, attr), CFEqual(current, button) else {
                            throw failure(.staleRef)
                        }
                    }, enabled: { self.read(button, kAXEnabledAttribute) as? Bool == true },
                    advertised: { try self.advertises(button, kAXPressAction) },
                    perform: {
                guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
                    throw failure(.outcomeUnknown)
                }
                    },
                    settleTimeout: operation == "window.close" ? 1.5 : 0.10,
                    settleAttempts: operation == "window.close" ? 75 : 5,
                    witness: {
                        if operation == "window.close" {
                            try self.sessionCheck(context: context)
                            guard let expectedID = win.target.windowID else { throw failure(.staleRef) }
                            let matches = try self.rows().filter { $0[kCGWindowNumber as String] as? UInt32 == expectedID }
                            return try Self.closeWitnessSettled(
                                matchPIDs: matches.map { $0[kCGWindowOwnerPID as String] as? Int32 },
                                expectedPID: proc.pid,
                                processStillMatches: self.identity(proc.pid) == proc,
                                currentAXWindowID: Self.windowID(ax),
                                expectedWindowID: expectedID)
                        }
                        let row = try self.windowEvidence(target.handle, context: context).1
                        try gate()
                        guard let original, let current = row.flatMap(self.bounds) else { return false }
                        return original != current
                    })
            else { throw failure(.unsupported) }
            return plan
        case "window.geometry":
            guard let geometry = args["geometry"]?.objectValue, let old = try row(target).flatMap(bounds) else {
                throw failure(.visibilityUnverified)
            }
            let edit = try WindowGeometryEdit(geometry, old: old)
            guard let ax = win.ax else { throw failure(.unsupported) }
            if edit.desired.origin != old.origin, try !canSet(ax, kAXPositionAttribute) {
                throw failure(.unsupported)
            }
            if edit.desired.size != old.size, try !canSet(ax, kAXSizeAttribute) { throw failure(.unsupported) }
            return edit.plan(
                check: gate, bounds: { try self.row(target).flatMap(self.bounds) },
                move: { point in
                    var origin = point
                    guard let value = AXValueCreate(.cgPoint, &origin) else { throw failure(.internalError) }
                    try self.write(ax, kAXPositionAttribute, value)
                },
                resize: { dimensions in
                    var size = dimensions
                    guard let value = AXValueCreate(.cgSize, &size) else { throw failure(.internalError) }
                    try self.write(ax, kAXSizeAttribute, value)
                })
        default: throw failure(.unsupported)
        }
    }
}
