#if MCL_INTEGRATED_TRANSPORTS
import Foundation
import MCLBrowserEngine
import MCLContracts
import MCLDesktopInput
import MCLDesktopObserve
import MCLProtocol
import MCLRouting
import MCLSemantics
import MCLVirtualization

extension BrokerDependencies {
    @MainActor static func integrated(directory: URL, role: BrokerRole) throws -> Self {
        try integrated(directory: directory, role: role, oracle: SessionOracle(), permissions: PermissionProbe(),
                       vmRoot: VMManifestStore.defaultRoot, stagingWorker: ProcessInfo.processInfo.environment["MCL_HEADLESS_WORKER"])
    }

    @MainActor static func integrated(directory: URL, role: BrokerRole, oracle: SessionOracle,
                                      permissions: PermissionProbe, vmRoot: URL, stagingWorker: String? = nil) throws -> Self {
        let store = try PairingStore(directory: directory)
        defer { withExtendedLifetime(store) {} }
        let projector = SemanticEngine(), router = AppRoutingRegistry()
        let journal = try RequestLedger(journal: directory.appendingPathComponent("input-journal.json"))
        let relay = role == .host ? LockedSessionRelay() : nil
        let services = IntegratedDesktopSessions(projector: projector, router: router, journal: journal,
                                                oracle: oracle, permissions: permissions, lockedSessionHandler: relay?.handler)
        let context = SessionContext(clientID: "broker-status", laneID: "desktop", laneKind: .desktop, allowForeground: true, allowClipboard: true)
        let observer = DesktopObserverService(context: context, projector: projector, oracle: oracle, permissions: permissions)
        let config = role == .host ? try BrowserLaneBindings.load(directory: directory, stagingWorker: stagingWorker) : .empty
        let browser = CompactBrowserEngine(projector: projector, authReader: config.authReader) { context in
            guard role == .host else { throw BrokerState.denied }
            return try await config.open(context: context)
        }
        let vm: any VMSupervisorProtocol = role == .host ? try VMSupervisor(store: VMManifestStore(root: vmRoot)) : Self.standalone.vm
        let executor = IntegratedMCPToolExecutor(role: role, desktop: services, observer: observer, browser: browser, vm: vm)
        return Self(observer: observer, input: services, browser: browser, vm: vm, router: router, toolExecutor: executor,
                    retire: { context in await executor.retire(context) }, lockedSessionRelay: relay)
    }
}

@MainActor final class IntegratedMCPToolExecutor: MCPToolExecutorProtocol {
    let role: BrokerRole
    private let sender = InboxSender()
    let desktop: IntegratedDesktopSessions
    let observer: DesktopObserverService
    let browser: CompactBrowserEngine
    let vm: any VMSupervisorProtocol

    init(role: BrokerRole, desktop: IntegratedDesktopSessions, observer: DesktopObserverService,
         browser: CompactBrowserEngine, vm: any VMSupervisorProtocol) {
        self.role = role; self.desktop = desktop; self.observer = observer; self.browser = browser; self.vm = vm
    }

    private func allowed(_ context: SessionContext) -> Bool {
        context.surface == .compact && HostSocketService.laneKind(context.laneID) == context.laneKind &&
            (role == .host || context.laneKind == .desktop)
    }

    func listTools(context: SessionContext) async -> [MCPToolDefinition] {
        guard allowed(context) else { return [] }
        return CompactCatalog.availableTools(for: context.laneKind, inboxTool: role == .host && context.laneKind == .desktop ? LocalInbox.tool : nil)
    }

    private func browserContext(_ context: SessionContext) -> SessionContext {
        SessionContext(clientID: "\(context.clientID):\(context.generation)", laneID: context.laneID, laneKind: context.laneKind,
                       surface: context.surface, allowForeground: context.allowForeground, allowClipboard: context.allowClipboard,
                       generation: context.generation)
    }

    func retire(_ context: SessionContext) async {
        desktop.retire(context)
        if [.unified, .chrome, .chromeHeadless].contains(context.laneKind) {
            _ = await browser.closeSession(clientID: browserContext(context).clientID, explicit: false)
        }
    }

    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        do {
            let arguments = try DesktopArgumentNormalizer.normalize(tool: name, arguments: arguments)
            try SchemaValidator.validate(name: name, arguments: arguments, context: context)
            guard allowed(context) else { throw BrokerState.denied }
            try Task.checkCancellation()
            if context.laneKind == .vm || context.laneKind == .remote {
                guard context.laneKind == .vm, context.laneID.hasPrefix("vm:"), name == "status" else {
                    throw MCLError(code: .setupRequired, message: "No enrolled desktop transport for this lane; host input is disabled.")
                }
                let id = String(context.laneID.dropFirst(3)); try VMManifestStore.validateID(id)
                let status = await vm.status(id: id)
                return .text(status.state.rawValue, structured: try jsonValue(status))
            }
            if name.hasPrefix("browser_") || name == "chrome_profile_auth_status" {
                return await browser.handleBrowserTool(name: name, arguments: arguments, context: browserContext(context))
            }
            switch name {
            case "status":
                let report = observer.currentStatus()
                let status = SystemStatusReport(sessionState: report.sessionState, permissions: report.permissions,
                    allowForegroundDefault: context.allowForeground, vm: await vm.listVMs().first ?? report.vm)
                return .text("\(role.rawValue) · \(report.sessionState.rawValue)", structured: try jsonValue(status))
            case "inbox":
                guard role == .host, context.laneKind == .desktop, LocalInbox.tool != nil,
                      observer.sampleState() == .active,
                      let op = arguments["op"]?.stringValue else { throw BrokerState.denied }
                if op == "help" { return .text(LocalInbox.help) }
                let source = try InboxSource.source(for: op)
                guard source.enabled else {
                    return .text("Enable \(source.rawValue) in Mac Control Lanes → Permissions.", isError: true)
                }
                if InboxSend.isSend(arguments) {
                    let connected = InboxTask.clientConnected
                    return try await sender.submit(arguments) { [observer] in
                        connected() && LocalInbox.writable && source.enabled && observer.sampleState() == .active
                    }
                }
                let result = try await LocalInbox.worker.read(arguments, source: source, observer: observer)
                guard observer.sampleState() == .active, source.enabled else { throw BrokerState.denied }
                return result
            case "observe": return try await desktop.observe(arguments, context: context)
            case "act": return await desktop.executeAct(arguments: arguments, context: context)
            case "manage": return await desktop.executeManage(arguments: arguments, context: context)
            case "verify_state": return await desktop.executeVerifyState(arguments: arguments, context: context)
            case "wait_for_user": return await desktop.executeWaitForUser(arguments: arguments, context: context)
            default: throw MCLError(code: .unknownTool, message: "Unknown tool.")
            }
        } catch let error as MCLError { return .error(error) }
        catch is CancellationError { return .error(MCLError(code: .cancelled, message: "Call cancelled.")) }
        catch { return .error(MCLError(code: .internalError, message: "Native tool failed.")) }
    }
}

private extension SchemaValidator {
    static func validate(name: String, arguments: [String: JSONValue], context: SessionContext) throws {
        try validate(name: name, arguments: arguments, lane: context.laneKind)
        if arguments["foregroundGrant"] != nil, !context.allowForeground {
            throw MCLError(code: .foregroundDisallowed, message: "Foreground is disabled for this session.")
        }
        if name == "manage", arguments["op"]?.stringValue?.hasPrefix("clipboard.") == true {
            guard context.allowClipboard else { throw MCLError(code: .permissionDenied, message: "Clipboard is disabled for this session.") }
        }
    }
}

func jsonValue(_ value: some Encodable) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
}
#endif
