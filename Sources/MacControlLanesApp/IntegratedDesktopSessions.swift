#if MCL_INTEGRATED_TRANSPORTS
import AppKit
import Foundation
import MCLContracts
import MCLDesktopInput
import MCLDesktopObserve
import MCLProtocol

@MainActor final class IntegratedDesktopSessions: DesktopInputProtocol {
    private struct Session {
        let observer: DesktopObserverService, driver: ObservationInputBridge, input: DesktopInputService
    }
    private let projector: any SemanticProjectorProtocol, router: any AppRouterProtocol
    private let journal: RequestLedger, oracle: SessionOracle, permissions: PermissionProbe
    private let leases: ForegroundLeaseManager
    private let makeBackend: () -> any DesktopObservationBackend, makeBridge: () -> ObservationInputBridge
    private let lockedSessionHandler: (@Sendable (SessionContext) async throws -> Bool)?
    private let cursorSink: (any AgentCursorOverlaySink)?
    private var sessions: [InputScope: Session] = [:]

    init(projector: any SemanticProjectorProtocol, router: any AppRouterProtocol, journal: RequestLedger,
         oracle: SessionOracle, permissions: PermissionProbe,
         leases: ForegroundLeaseManager = .shared, makeBackend: @escaping () -> any DesktopObservationBackend = { NativeDesktopObservationBackend() },
         makeBridge: (() -> ObservationInputBridge)? = nil,
         lockedSessionHandler: (@Sendable (SessionContext) async throws -> Bool)? = nil,
         cursorSink: (any AgentCursorOverlaySink)? = AgentCursorOverlayManager.defaultSink) {
        self.projector = projector; self.router = router; self.journal = journal; self.oracle = oracle; self.permissions = permissions
        self.makeBackend = makeBackend; self.makeBridge = makeBridge ?? { ObservationInputBridge(router: router) }
        self.lockedSessionHandler = lockedSessionHandler
        self.leases = leases
        self.cursorSink = cursorSink
    }

    private func session(_ context: SessionContext) -> Session {
        let key = InputScope(context)
        if let existing = sessions[key] { return existing }
        let driver = makeBridge()
        let handler = context.laneKind == .desktop ? lockedSessionHandler : nil
        let session = Session(observer: DesktopObserverService(context: context, projector: projector, oracle: oracle, permissions: permissions,
                                                               backend: makeBackend(), lockedSessionHandler: handler),
                              driver: driver, input: DesktopInputService(
                                driver: driver, router: router, ledger: journal, leases: leases, allowImplicitForeground: true))
        driver.acquireObservation = { [observer = session.observer, weak driver] handle, context in
            let result = try await observer.observeWindow(windowHandle: handle, context: context) { [weak driver] evidence in
                guard let driver else { throw MCLError(code: .staleRef, message: "session_retired") }
                try driver.register(evidence, context: context)
            }
            guard result.structuredContent?["inputReceipt"] == .bool(true), let receipt = result.structuredContent?["receipt"]?.stringValue else { throw MCLError(code: .staleRef, message: "receipt_not_found") }
            return receipt
        }
        driver.bindLaunches(to: session.observer)
        sessions[key] = session
        return session
    }

    func retire(_ context: SessionContext) {
        sessions.removeValue(forKey: InputScope(context))
        cursorSink?.retire(context)
    }

    func observe(_ args: [String: JSONValue], context: SessionContext) async throws -> MCPCallResult {
        guard let requestedWindow = args["window"]?.stringValue else { throw MCLError(code: .invalidRequest, message: "Missing window.") }
        let service = session(context), image = args["image"]
        let window: String
        if requestedWindow == "frontmost" {
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let listed = try await service.observer.listWindows(appBundleID: nil, all: true)
            try service.driver.registerListedWindows(listed, context: context)
            guard let chosen = listed.first(where: { $0.isOnScreen && $0.process.pid == frontPID }), NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID else {
                throw MCLError(code: .staleRef, message: "No frontmost window available.")
            }
            window = chosen.handle
        } else {
            window = requestedWindow
        }
        let find = args["find"].map { FindQuery(text: $0["text"]?.stringValue, role: $0["role"]?.stringValue,
            withinRef: $0["within"]?.stringValue, limit: args["limit"]?.intValue ?? 5) }
        var crop: RectValue?
        if let box = image?["crop"]?.arrayValue?.compactMap(\.doubleValue), box.count == 4 {
            crop = RectValue(x: box[0], y: box[1], width: box[2], height: box[3])
        }
        let result = try await service.observer.observeWindow(windowHandle: window, surface: args["surface"]?.stringValue ?? "window",
            sinceReceipt: args["since"]?.stringValue, find: find, includeImage: image != nil, crop: crop,
            maxEdge: image?["maxEdge"]?.intValue, ocr: image?["ocr"] == .bool(true), context: context) { evidence in
                try service.driver.register(evidence, context: context)
            }
        guard let metadata = result.structuredContent?.objectValue else { return result }
        let capturedWindow = metadata["window"]?.stringValue ?? window
        if metadata["complete"] != .bool(true) { await service.input.recordIncompleteObservation(window: capturedWindow, context: context) }
        cursorSink?.display(AgentCursorEvent(
            context: context,
            action: .viewing,
            point: service.driver.cursorPointForWindow(capturedWindow, context: context)))
        return MCPCallResult(content: result.content, isError: result.isError, structuredContent: .object(metadata))
    }

    func executeAct(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        let service = session(context)
        emitActionEvents(arguments, context: context, bridge: service.driver)
        return await service.input.executeAct(arguments: arguments, context: context)
    }
    func executeManage(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        let service = session(context)
        do {
            let arguments = try DesktopArgumentNormalizer.normalize(tool: "manage", arguments: arguments)
            if arguments["op"] != .string("window.list") {
                emitManagementEvent(arguments, context: context, bridge: service.driver)
                return await service.input.executeManage(arguments: arguments, context: context)
            }
            try SchemaValidator.validate(name: "manage", arguments: arguments, lane: context.laneKind)
            let app = arguments["app"]?.stringValue
            let process = try app.flatMap { try service.driver.scopedAppProcess($0, context: context) }
            let scope = try process?.bundleID ?? app.map(LiveMacOSInputDriver.resolveAppBundleID)
            if let scope, router.isProtectedSurface(bundleID: scope, role: nil, subrole: nil, windowTitle: nil) { throw MCLError(code: .protectedSurface, message: "protected_surface") }
            let rows = try await service.observer.listWindows(appBundleID: scope, all: arguments["all"]?.boolValue == true)
                .filter { process == nil || $0.process == process }
            if let process, let app, try service.driver.scopedAppProcess(app, context: context) != process {
                throw MCLError(code: .staleRef, message: "App identity changed.")
            }
            try service.driver.registerListedWindows(rows, context: context)
            let result = JSONValue.array(rows.map { row in
                var fields: [String: JSONValue] = [
                    "window": .string(row.handle),
                    "bundleId": .string(row.process.bundleID),
                    "onScreen": .bool(row.isOnScreen),
                    "minimized": .bool(row.isMinimized),
                    "bounds": .array([row.bounds.x, row.bounds.y, row.bounds.width, row.bounds.height].map {
                        .int(Int64($0.rounded()))
                    }),
                ]
                if !row.title.isEmpty { fields["title"] = .string(row.title) }
                if let app { fields["app"] = .string(app) }
                return .object(fields)
            })
            return .text(DesktopInputService.formatReadSummary(op: "window.list", value: result), structured: .object(["result": result]))
        } catch let error as MCLError { return .error(error) }
        catch { return .error(MCLError(code: .windowTargetUnverified, message: "Could not verify windows.")) }
    }

    private func emitActionEvents(_ arguments: [String: JSONValue], context: SessionContext, bridge: ObservationInputBridge) {
        let raw = arguments["steps"]
        let values = raw?.arrayValue ?? (raw.map { [$0] } ?? [])
        for value in values {
            guard let action = try? InputAction(value) else { continue }
            let points = bridge.cursorPoints(for: action, receipt: arguments["receipt"]?.stringValue, window: arguments["window"]?.stringValue, context: context)
            cursorSink?.display(AgentCursorEvent(
                context: context,
                action: cursorAction(for: action),
                point: points.primary,
                secondaryPoint: points.secondary))
        }
    }

    private func emitManagementEvent(_ arguments: [String: JSONValue], context: SessionContext, bridge: ObservationInputBridge) {
        guard let op = arguments["op"]?.stringValue else { return }
        let labels: [String: String] = [
            "window.focus": "Focus", "window.close": "Close", "window.minimize": "Minimize",
            "window.restore": "Restore", "window.geometry": "Resize", "window.zoom": "Zoom",
        ]
        guard let label = labels[op], let point = bridge.cursorPointForManagement(arguments, context: context) else { return }
        cursorSink?.display(AgentCursorEvent(context: context, action: .manage(label), point: point))
    }

    private func cursorAction(for action: InputAction) -> AgentCursorAction {
        switch action.intent {
        case .click: return .click
        case .type: return .typing
        case .press: return .press(Self.formatChord(action.fields["chord"]?.stringValue ?? ""))
        case .setValue: return .setValue
        case .scroll: return .scroll
        case .drag: return .drag
        case .menu: return .menu
        case .ax: return .ax
        case .selectText: return .selectText
        case .hover: return .hover
        case .launch: return .manage("Launch")
        case .observe: return .viewing
        }
    }

    private static func formatChord(_ chord: String) -> String {
        var formatted = chord
        let replacements = [
            ("command", "⌘"), ("cmd", "⌘"), ("control", "⌃"), ("ctrl", "⌃"),
            ("option", "⌥"), ("alt", "⌥"), ("shift", "⇧"), ("tab", "⇥"),
            ("enter", "↩"), ("return", "↩"), ("escape", "⎋"), ("esc", "⎋"),
            ("delete", "⌫"), ("backspace", "⌫"),
        ]
        for (source, replacement) in replacements {
            formatted = formatted.replacingOccurrences(of: source, with: replacement, options: .caseInsensitive)
        }
        formatted = formatted.replacingOccurrences(of: "+", with: "")
        return formatted.count == 1 ? formatted.uppercased() : formatted
    }

    func executeVerifyState(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        await session(context).input.executeVerifyState(arguments: arguments, context: context)
    }
    func executeWaitForUser(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        await session(context).input.executeWaitForUser(arguments: arguments, context: context)
    }
}
#endif
