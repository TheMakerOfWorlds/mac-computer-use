import AppKit
import ApplicationServices
import Darwin
import MCLContracts
import MCLDesktopObserve

public struct InputImageGeometry: Sendable {
    let width: Int, height: Int, crop: RectValue?, imageID: String?

    public init(width: Int, height: Int, crop: RectValue? = nil, imageID: String? = nil) {
        self.width = width
        self.height = height
        self.crop = crop
        self.imageID = imageID
    }

    public func point(_ token: JSONValue, window: RectValue) -> CGPoint? {
        guard let pair = token.arrayValue, pair.count == 2, let x = pair[0].intValue, let y = pair[1].intValue,
            (0..<max(0, width)).contains(x), (0..<max(0, height)).contains(y)
        else { return nil }
        let region = crop ?? RectValue(x: 0, y: 0, width: window.width, height: window.height)
        guard
            [window.x, window.y, window.width, window.height, region.x, region.y, region.width, region.height]
                .allSatisfy(\.isFinite),
            region.x >= 0, region.y >= 0, region.width > 0, region.height > 0,
            region.x + region.width <= window.width, region.y + region.height <= window.height
        else { return nil }
        let result = CGPoint(
            x: window.x + region.x + (Double(x) + 0.5) / Double(width) * region.width,
            y: window.y + region.y + (Double(y) + 0.5) / Double(height) * region.height)
        return result.x.isFinite && result.y.isFinite ? result : nil
    }

    public func point(x: Int, y: Int, imageID: String? = nil, window: RectValue) -> CGPoint? {
        guard imageID == nil || imageID == self.imageID else { return nil }
        return point(.array([.int(Int64(x)), .int(Int64(y))]), window: window)
    }
}

/// Issued by a trusted observation adapter, never decoded from MCP arguments.
@MainActor public final class NativeInputObservation {
    public let descriptor: WindowDescriptor
    let window: AXUIElement, responder: AXUIElement
    let elements: [String: AXUIElement], plainTextRefs: Set<String>, expires: ContinuousClock.Instant
    let fresh: @MainActor () -> Bool
    let point: @MainActor (JSONValue) -> CGPoint?
    let qualified: @MainActor (InputAction, DispatchTier) -> Bool
    let witness: @MainActor (InputAction) -> Bool
    let menuPaths: Set<[String]>
    let complete: Bool, isMenu: Bool
    let scopeRoot: AXUIElement?, opaquePrivacy: @MainActor () throws -> Void

    /// `fresh` independently checks the document/editor and geometry epochs, not the window title.
    /// `point` maps a verified current image point or element ref to global Quartz points.
    public init(
        descriptor: WindowDescriptor, window: AXUIElement, responder: AXUIElement, elements: [String: AXUIElement],
        expires: ContinuousClock.Instant, complete: Bool, plainTextRefs: Set<String> = [],
        menuPaths: Set<[String]> = [], imageGeometry: InputImageGeometry? = nil,
        isMenu: Bool = false, scopeRoot: AXUIElement? = nil, opaquePrivacy: @escaping @MainActor () throws -> Void = {},
        fresh: @escaping @MainActor () -> Bool, point: @escaping @MainActor (JSONValue) -> CGPoint? = { _ in nil },
        qualified: @escaping @MainActor (InputAction, DispatchTier) -> Bool,
        witness: @escaping @MainActor (InputAction) -> Bool = { _ in false }
    ) {
        self.descriptor = descriptor
        self.window = window
        self.responder = responder
        self.elements = elements
        self.expires = expires
        self.complete = complete
        self.plainTextRefs = plainTextRefs
        self.menuPaths = menuPaths
        self.isMenu = isMenu
        self.scopeRoot = scopeRoot
        self.opaquePrivacy = opaquePrivacy
        self.fresh = fresh
        self.point = { token in
            if let pair = DesktopPointToken.integerPair(token) { return CGPoint(x: pair.0, y: pair.1) }
            if let pair = DesktopPointToken.numericString(token) { return CGPoint(x: pair.0, y: pair.1) }
            if let decoded = DesktopPointToken.object(token) {
                switch decoded.space {
                case "window": return CGPoint(x: descriptor.bounds.x + Double(decoded.x), y: descriptor.bounds.y + Double(decoded.y))
                case "image": return imageGeometry?.point(x: decoded.x, y: decoded.y, imageID: decoded.imageID, window: descriptor.bounds)
                default: return nil
                }
            }
            return point(token)
        }
        self.qualified = qualified
        self.witness = witness
    }

    @MainActor public func point(for token: JSONValue) -> CGPoint? { point(token) }
}

@MainActor public final class LiveMacOSInputDriver: DesktopInputDriverProtocol {
    public enum EventPostTarget: Equatable, Sendable {
        case pid(pid_t)
        case hidTap
    }
    public typealias EventPoster = @MainActor @Sendable (CGEvent, EventPostTarget) -> Void
    public static let liveEventPoster: EventPoster = { event, target in
        switch target {
        case .pid(let pid): event.postToPid(pid)
        case .hidTap: event.post(tap: .cghidEventTap)
        }
    }
    public typealias DocumentHook = @MainActor (InputAction, NativeInputObservation) throws -> ScopedDocumentEdit?
    let router: any AppRouterProtocol
    let document: DocumentHook?
    public var launchedWindow: (@MainActor (ProcessIdentity, SessionContext) async throws -> String?)?
    let launchQualified: @MainActor (String) -> Bool
    let approval: @MainActor (InputAction, InputBinding, SessionContext) -> Bool
    let spaces: (any InputSpaceAdapter)?
    let axEnabler: ProcessAXEnabler
    let eventPoster: EventPoster
    struct Window {
        let target: InputTarget
        var ax: AXUIElement?
    }
    var receipts: [InputScope: [String: NativeInputObservation]] = [:]
    var windows: [InputScope: [String: Window]] = [:]
    var apps: [InputScope: [String: ProcessIdentity]] = [:]

    static func matches(_ target: InputTarget, descriptor: WindowDescriptor) -> Bool {
        target.handle == descriptor.handle && target.generation == descriptor.generation
            && target.process == descriptor.process
            && target.windowID == descriptor.windowID
    }

    static func sessionError(_ info: [String: Any]?) -> MCLErrorCode? {
        guard let info else { return .sessionUnknown }
        func flag(_ key: String) -> Bool? {
            guard let value = info[key] as? NSNumber, value == 0 || value == 1 else { return nil }
            return value.boolValue
        }
        let lock = "CGSSessionScreenIsLocked"
        if info[lock] != nil {
            guard let locked = flag(lock) else { return .sessionUnknown }
            if locked { return .sessionLocked }
        }
        let console = flag(kCGSessionOnConsoleKey as String), loggedIn = flag(kCGSessionLoginDoneKey as String)
        if console == false || loggedIn == false { return .sessionInactive }
        return console == true && loggedIn == true ? nil : .sessionUnknown
    }

    public init(
        router: any AppRouterProtocol, document: DocumentHook? = nil,
        launchQualified: (@MainActor (String) -> Bool)? = nil, spaces: (any InputSpaceAdapter)? = nil,
        axEnabler: ProcessAXEnabler = .shared,
        approval: @escaping @MainActor (InputAction, InputBinding, SessionContext) -> Bool = { _, _, _ in true },
        eventPoster: @escaping EventPoster = LiveMacOSInputDriver.liveEventPoster
    ) {
        self.router = router
        self.document = document
        self.launchQualified = launchQualified ?? { [router] bundle in
            !router.isProtectedSurface(bundleID: bundle, role: nil, subrole: nil, windowTitle: nil)
        }
        self.spaces = spaces ?? NativeSpaceInventory()
        self.axEnabler = axEnabler
        self.approval = approval
        self.eventPoster = eventPoster
    }

    public func registerObservation(receipt: String, observation: NativeInputObservation, context: SessionContext)
        throws
    {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        let desc = observation.descriptor
        guard !receipt.isEmpty, observation.expires > .now, receipts[scope]?[receipt] == nil,
            (observation.isMenu || Self.windowID(observation.window) == desc.windowID), identity(desc.process.pid) == desc.process
        else { throw failure(.staleRef) }
        let target = InputTarget(
            handle: desc.handle, generation: desc.generation, process: desc.process, windowID: desc.windowID)
        let exact = observation.isMenu ? currentAXWindow(pid: desc.process.pid, windowID: desc.windowID) : observation.window
        windows[scope, default: [:]][desc.handle] = Window(target: target, ax: exact)
        var scoped = (receipts[scope] ?? [:]).filter { $0.value.expires > .now }
        scoped[receipt] = observation
        if scoped.count > 16, let oldest = scoped.min(by: { $0.value.expires < $1.value.expires })?.key {
            scoped.removeValue(forKey: oldest)
        }
        receipts[scope] = scoped
    }

    public func registerListedWindows(_ descriptors: [WindowDescriptor], context: SessionContext) throws {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        var axByID: [UInt32: AXUIElement] = [:]
        for descriptor in descriptors {
            guard identity(descriptor.process.pid) == descriptor.process else { throw failure(.staleRef) }
            if axByID[descriptor.windowID] == nil, let ax = currentAXWindow(pid: descriptor.process.pid, windowID: descriptor.windowID) {
                axByID[descriptor.windowID] = ax
            }
            let target = InputTarget(
                handle: descriptor.handle, generation: descriptor.generation, process: descriptor.process, windowID: descriptor.windowID)
            windows[scope, default: [:]][descriptor.handle] = Window(target: target, ax: axByID[descriptor.windowID])
        }
    }

    public func sessionCheck(context: SessionContext) throws {
        guard [.desktop, .unified].contains(context.laneKind) else { throw failure(.unauthorized) }
        func fence(_ code: MCLErrorCode) -> MCLError {
            receipts.removeAll()
            windows.removeAll()
            apps.removeAll()
            return failure(code)
        }
        if let code = Self.sessionError(CGSessionCopyCurrentDictionary() as? [String: Any]) { throw fence(code) }
    }

    func identity(_ pid: pid_t) -> ProcessIdentity? {
        guard pid > 0, let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var proc = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &proc, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
            proc.kp_proc.p_pid == pid
        else { return nil }
        let start = proc.kp_proc.p_starttime
        guard start.tv_sec > 0, (0..<1_000_000).contains(start.tv_usec) else { return nil }
        return ProcessIdentity(
            pid: pid, startTimeMicros: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec), bundleID: bundle)
    }

    func currentAXWindow(pid: pid_t, windowID: UInt32) -> AXUIElement? {
        axEnabler.ensureEnabled(pid: pid)
        let app = AXUIElementCreateApplication(pid)
        guard let raw = read(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        return raw.first { Self.windowID($0) == windowID }
    }

    typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError
    static let windowFunction: GetWindow? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map
    { unsafeBitCast($0, to: GetWindow.self) }
    public static func windowID(_ element: AXUIElement) -> UInt32? {
        var id: UInt32 = 0
        guard windowFunction?(element, &id) == .success, id > 0 else { return nil }
        return id
    }
    func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }
    func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let raw = read(element, name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }
    func canSet(_ element: AXUIElement, _ name: String) throws -> Bool {
        var settable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, name as CFString, &settable)
        if status == .attributeUnsupported { return false }
        guard status == .success else { throw failure(.securityUnverified) }
        return settable.boolValue
    }
    func write(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) throws {
        guard AXUIElementSetAttributeValue(element, name as CFString, value) == .success else {
            throw failure(.outcomeUnknown)
        }
    }
    func advertises(_ element: AXUIElement, _ action: String) throws -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { throw failure(.securityUnverified) }
        return (names as? [String])?.contains(action) == true
    }
    func rows() throws -> [[String: Any]] {
        guard let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { throw failure(.visibilityUnverified) }
        return rows
    }
    func row(_ target: InputTarget) throws -> [String: Any]? {
        try rows().first {
            $0[kCGWindowNumber as String] as? UInt32 == target.windowID
                && $0[kCGWindowOwnerPID as String] as? Int32 == target.process?.pid
        }
    }
    func bounds(_ row: [String: Any]) -> CGRect? {
        guard let dict = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: dict as CFDictionary)
    }
    func secureCheck(_ element: AXUIElement, bundle: String, title: String?) throws {
        // Policy-free: do not block password fields, dialogs, or apps.
    }

    public static let textEntryRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField",
    ]

    public static func isTextEntryElement(role: String?, subrole: String? = nil, editable: Bool = false) -> Bool {
        if let role, textEntryRoles.contains(role) { return true }
        if let subrole, ["AXSearchField", "AXSecureTextField", "AXContentEditable"].contains(subrole) { return true }
        return editable
    }

    func isTextEntryElement(_ element: AXUIElement) -> Bool {
        let role = read(element, kAXRoleAttribute) as? String
        let subrole = read(element, kAXSubroleAttribute) as? String
        let editable = read(element, "AXEditable") as? Bool == true
        return Self.isTextEntryElement(role: role, subrole: subrole, editable: editable)
    }

    func isFocused(_ target: AXUIElement, pid: pid_t) -> Bool {
        guard let focused = element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else { return false }
        if CFEqual(focused, target) { return true }
        var current = focused
        for _ in 0..<8 {
            guard let parent = element(current, kAXParentAttribute) else { return false }
            if CFEqual(parent, target) { return true }
            if CFEqual(parent, current) { return false }
            current = parent
        }
        return false
    }

    public func isTextEntryRef(_ ref: String, binding: InputBinding, context: SessionContext) -> Bool {
        guard let observed = receipts[InputScope(context)]?[binding.receipt],
              let element = observed.elements[ref]
        else { return false }
        return isTextEntryElement(element)
    }

    private func belongsToWindow(_ element: AXUIElement, _ window: AXUIElement, descriptor: WindowDescriptor) throws -> Bool {
        var current = element
        for _ in 0..<64 {
            var owner: pid_t = 0
            guard AXUIElementGetPid(current, &owner) == .success, owner == descriptor.process.pid else { return false }
            if CFEqual(current, window) { return true }
            guard let parent = self.element(current, kAXParentAttribute) else { return false }
            if CFEqual(parent, current) { return false }
            current = parent
        }
        return false
    }

    private func topmostNormalWindow(at point: CGPoint, target: InputTarget, bundle: String) throws -> Bool {
        for row in try rows() {
            guard row[kCGWindowIsOnscreen as String] as? Bool == true else { continue }
            guard let bounds = bounds(row) else { return false }
            guard bounds.contains(point), (row[kCGWindowAlpha as String] as? Double) != 0 else { continue }
            let ownerPID = row[kCGWindowOwnerPID as String] as? pid_t
            let windowID = row[kCGWindowNumber as String] as? UInt32
            guard let ownerPID, let windowID else { return false }
            if ownerPID == getpid(), NSApp?.windows.contains(where: { $0.windowNumber == Int(windowID) && $0.ignoresMouseEvents }) == true { continue }
            return Self.isTopmost(owner: ownerPID, windowID: windowID, target: target)
        }
        return false
    }

    static func isTopmost(owner: Int32, windowID: UInt32, target: InputTarget) -> Bool {
        owner == target.process?.pid && windowID == target.windowID
    }

    func checkHit(_ point: CGPoint, observed: NativeInputObservation, expected: AXUIElement? = nil) throws {
        let descriptor = observed.descriptor, box = descriptor.bounds
        guard point.x.isFinite, point.y.isFinite, point.x >= box.x, point.y >= box.y,
            point.x < box.x + box.width, point.y < box.y + box.height
        else { throw failure(.staleRef, "point_out_of_bounds") }
        var hit: AXUIElement?
        let app = AXUIElementCreateApplication(descriptor.process.pid)
        let status = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit)
        let target = InputTarget(handle: descriptor.handle, generation: descriptor.generation, process: descriptor.process, windowID: descriptor.windowID)
        try Self.verifyHit(status: status, hit: hit, window: observed.window, scope: observed.scopeRoot, expected: expected,
            topmost: topmostNormalWindow(at: point, target: target, bundle: descriptor.process.bundleID),
            belongs: { try self.belongsToWindow($0, $1, descriptor: descriptor) }, privacy: observed.opaquePrivacy)
    }

    static func verifyHit<Element: Equatable>(status: AXError, hit: Element?, window: Element, scope: Element?, expected: Element?,
        topmost: Bool, belongs: (Element, Element) throws -> Bool, privacy: () throws -> Void) throws {
        let refusal = failure(.windowTargetUnverified, "hit_target_unverified")
        if status == .success, let hit {
            guard try belongs(hit, scope ?? window), try expected.map({ try belongs(hit, $0) }) != false else { throw refusal }
            if hit == window { try privacy() }
        } else {
            guard [.cannotComplete, .noValue, .attributeUnsupported].contains(status), expected == nil, scope == nil || scope == window else { throw refusal }
            try privacy()
        }
    }

    private static func normalizedMenuTitle(_ title: String) -> String {
        title.replacingOccurrences(of: "...", with: "…")
            .split { $0.isWhitespace }
            .joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    func resolveMenuPath(_ action: InputAction, observed: NativeInputObservation) throws -> AXUIElement {
        guard let path = action.fields["path"]?.arrayValue?.compactMap(\.stringValue), !path.isEmpty else { throw failure(.invalidRequest) }
        let pid = observed.descriptor.process.pid
        let app = AXUIElementCreateApplication(pid)
        guard let menuBar = element(app, kAXMenuBarAttribute) else { throw failure(.windowTargetUnverified, "menu_item_not_found") }
        return try Self.walkMenu(path, root: menuBar, children: { self.read($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] }, title: {
            (self.read($0, kAXTitleAttribute) as? String) ?? (self.read($0, kAXDescriptionAttribute) as? String) ?? ""
        }, validate: { item, leaf in
            var owner: pid_t = 0
            guard AXUIElementGetPid(item, &owner) == .success, owner == pid else { throw failure(.windowTargetUnverified) }
            try secureCheck(item, bundle: observed.descriptor.process.bundleID, title: read(item, kAXTitleAttribute) as? String)
            let enabled = read(item, kAXEnabledAttribute) as? Bool
            guard enabled != false, !leaf || enabled == true else { throw failure(.staleRef, "menu_item_disabled") }
            if leaf, try !advertises(item, kAXPressAction) { throw failure(.staleRef, "menu_item_not_found") }
        }, submenu: { item in
            let menus = (read(item, kAXChildrenAttribute) as? [AXUIElement] ?? []).filter { read($0, kAXRoleAttribute) as? String == "AXMenu" }
            guard menus.count <= 1 else { throw failure(.ambiguousTarget, "menu_path_ambiguous") }
            return menus.first ?? element(item, "AXMenu") ?? item
        })
    }

    static func walkMenu<Element>(_ path: [String], root: Element, children: (Element) -> [Element], title: (Element) -> String,
        validate: (Element, Bool) throws -> Void, submenu: (Element) throws -> Element) throws -> Element {
        var container = root
        for (index, component) in path.enumerated() {
            let normalized = normalizedMenuTitle(component)
            let matches = children(container).filter { normalizedMenuTitle(title($0)) == normalized }
            guard let item = matches.first else { throw failure(.staleRef, "menu_item_not_found") }
            guard matches.count == 1 else { throw failure(.ambiguousTarget, "menu_path_ambiguous") }
            let leaf = index == path.count - 1
            try validate(item, leaf)
            if leaf { return item }
            container = try submenu(item)
        }
        throw failure(.staleRef, "menu_item_not_found")
    }
    public func resolve(receipt: String, context: SessionContext) throws -> InputBinding {
        try sessionCheck(context: context)
        let scope = InputScope(context)
        guard let observed = receipts[scope]?[receipt] else { throw failure(.staleRef, "receipt_not_found") }
        guard observed.expires > .now else { throw failure(.staleRef, "receipt_expired") }
        guard let window = windows[scope]?[observed.descriptor.handle],
            Self.matches(window.target, descriptor: observed.descriptor), (observed.isMenu || window.ax == observed.window),
            observed.fresh()
        else { throw failure(.staleRef) }
        return InputBinding(target: window.target, receipt: receipt, complete: observed.complete)
    }

    public func resolve(window handle: String, context: SessionContext) throws -> InputBinding {
        let scope = InputScope(context)
        guard let receipt = receipts[scope]?.filter({ $0.value.descriptor.handle == handle && $0.value.expires > .now && $0.value.fresh() }).max(by: { $0.value.expires < $1.value.expires })?.key else {
            throw failure(.staleRef, "receipt_not_found")
        }
        return try resolve(receipt: receipt, context: context)
    }
    public func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {
        let rebound = try resolve(receipt: binding.receipt, context: context)
        guard AXIsProcessTrusted() else { throw failure(.permissionDenied) }
        guard rebound.target == binding.target, let observed = receipts[InputScope(context)]?[binding.receipt],
            let proc = binding.target.process,
            identity(proc.pid) == proc, observed.isMenu || Self.windowID(observed.window) == binding.target.windowID
        else { throw failure(.staleRef) }
        axEnabler.ensureEnabled(process: proc)
        if observed.isMenu {
            guard action.intent == .menu else { throw failure(.notApplicable) }
        } else {
            try checkWindow(Window(target: binding.target, ax: observed.window), context: context)
        }
        guard let info = try row(binding.target), let box = bounds(info), box.width >= 50, box.height >= 50 else {
            throw failure(.windowShelved)
        }
        let route = router.route(bundleID: proc.bundleID, intent: action.intent)
        let foregroundCapable = route.preferredTiers.contains(.controlledForeground)
        let strictBackgroundKeyboard = !context.allowForeground && action.intent == .type
        if !foregroundCapable || strictBackgroundKeyboard {
            guard info[kCGWindowIsOnscreen as String] as? Bool == true,
                read(observed.window, kAXMinimizedAttribute) as? Bool == false, !observed.descriptor.isShelved
            else { throw failure(.windowShelved) }
        }
        let original = observed.descriptor.bounds
        guard box == CGRect(x: original.x, y: original.y, width: original.width, height: original.height) else {
            throw failure(.staleRef, "window_moved")
        }
        let app = AXUIElementCreateApplication(proc.pid)
        let key = element(app, kAXFocusedWindowAttribute)
        let responder = element(app, kAXFocusedUIElementAttribute)
        let requiresFocusedResponder = !context.allowForeground && action.intent == .type
        if requiresFocusedResponder {
            guard let key, CFEqual(key, observed.window) else { throw failure(.wrongWindowFocused) }
            guard let responder, CFEqual(responder, observed.responder),
                let owner = element(responder, kAXWindowAttribute), CFEqual(owner, key)
            else { throw failure(.wrongElementFocused) }
        }
        let title = read(key ?? observed.window, kAXTitleAttribute) as? String
        try secureCheck(observed.window, bundle: proc.bundleID, title: title)
        if let responder { try secureCheck(responder, bundle: proc.bundleID, title: title) }
        if action.intent == .menu {
            guard observed.scopeRoot == nil || observed.scopeRoot == observed.window else { throw failure(.notApplicable) }
            guard let key, Self.windowID(key) == binding.target.windowID else { throw failure(.wrongWindowFocused) }
            try checkWindow(Window(target: binding.target, ax: key), context: context)
            _ = try resolveMenuPath(action, observed: observed)
        }
        if let scopeRoot = observed.scopeRoot, scopeRoot != observed.window, [.press, .type].contains(action.intent) {
            guard let responder, try belongsToWindow(responder, scopeRoot, descriptor: observed.descriptor) else { throw failure(.wrongElementFocused) }
        }
        if let ref = action.ref {
            guard let node = observed.elements[ref] else { throw failure(.staleRef) }
            guard try belongsToWindow(node, observed.scopeRoot ?? observed.window, descriptor: observed.descriptor) else {
                throw failure(.windowTargetUnverified, "hit_target_unverified")
            }
            try secureCheck(node, bundle: proc.bundleID, title: title)
            if action.intent == .type && !context.allowForeground && !CFEqual(node, responder) {
                throw failure(.wrongElementFocused)
            }
        }
        if let expectedRef = action.expectedFocusRef, action.ref == nil {
            guard let node = observed.elements[expectedRef] else { throw failure(.staleRef) }
            guard try belongsToWindow(node, observed.scopeRoot ?? observed.window, descriptor: observed.descriptor) else {
                throw failure(.windowTargetUnverified, "hit_target_unverified")
            }
        }
        for token in action.pointTokens {
            guard let point = observed.point(token), box.contains(point) else {
                throw failure(.staleRef, "point_out_of_bounds")
            }
            if !context.allowForeground || NSWorkspace.shared.frontmostApplication?.processIdentifier == proc.pid {
                try checkHit(point, observed: observed)
            }
        }
    }
    public func approvedSensitiveAction(_ action: InputAction, binding: InputBinding, context: SessionContext) -> Bool {
        approval(action, binding, context)
    }

    public func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext)
        throws -> PreparedInput?
    {
        try validate(action, binding: binding, context: context)
        guard let observed = receipts[InputScope(context)]?[binding.receipt],
            let bundle = binding.target.process?.bundleID,
            router.route(bundleID: bundle, intent: action.intent).preferredTiers.contains(tier),
            observed.qualified(action, tier)
        else { return nil }
        let check: PreparedInput.Check = {
            try self.validate(action, binding: binding, context: context)
            guard observed.qualified(action, tier) else { throw failure(.unauthorized) }
        }
        let plan: PreparedInput?
        switch tier {
        case .documentCommand:
            guard let edit = try document?(action, observed) else { return nil }
            plan = try edit.plan(observed: observed, action: action, check: check)
        case .accessibility: plan = try axPlan(action, observed: observed, check: check)
        case .pidQuartz, .controlledForeground:
            plan = try eventPlan(action, observed: observed, tier: tier, context: context, check: check)
        }
        guard let plan, tier != .controlledForeground else { return plan }
        return backgroundMonitor(plan, context: context)
    }
    func backgroundMonitor(_ plan: PreparedInput, context: SessionContext) -> PreparedInput {
        Self.backgroundMonitor(plan, check: { try self.sessionCheck(context: context) }, frontmost: {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        })
    }

    static func backgroundMonitor(_ plan: PreparedInput, check: @escaping PreparedInput.Check,
        frontmost: @escaping @MainActor @Sendable () -> pid_t?) -> PreparedInput {
        PreparedInput(check: plan.check) { fence in
            let before = frontmost()
            let effect: InputEffect
            do {
                try fence.check()
                effect = try await plan.write(fence)
            } catch {
                try check()
                if let before, let after = frontmost(), after != before { return InputEffect(false, reason: "focus_changed", interference: .interferenceDetected) }
                throw error
            }
            try check()
            let after = frontmost()
            if effect.interference != .expectedForeground, let before, let after, before != after {
                return InputEffect(false, reason: "focus_changed", interference: .interferenceDetected)
            }
            return InputEffect(
                effect.verified, reason: effect.reason,
                interference: effect.interference != .unknown
                    ? effect.interference : before != nil && after != nil ? .noneObserved : .unknown)
        }
    }
}
