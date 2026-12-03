import Foundation
import MCLContracts

public actor CompactBrowserEngine: BrowserEngineProtocol {
    public typealias OpenSession = @Sendable (SessionContext) async throws -> any BrowserBackendSessionProtocol

    private struct Scope: Hashable {
        let client: String, lane: String
        let kind: LaneKind
        let generation: UInt64
        init(_ context: SessionContext) { client = context.clientID; lane = context.laneID; kind = context.laneKind; generation = context.generation }
    }

    private final class Session {
        let backend: any BrowserBackendSessionProtocol
        let namespace = UUID().uuidString
        var views: [String: TabViewState] = [:]
        var selected: String?
        init(_ backend: any BrowserBackendSessionProtocol) { self.backend = backend }

        func refresh(isolation: isolated (any Actor)? = #isolation) async throws -> [BrowserBackendTab] {
            let tabs = try await backend.tabs().filter { webOwned($0.provenance) || $0.provenance == .borrowed }
            let ids = Set(tabs.map(\.id))
            guard ids.count == tabs.count else { throw failure(.securityUnverified) }
            views = views.filter { ids.contains($0.key) }
            for tab in tabs where views[tab.id]?.generation != tab.documentGeneration {
                views[tab.id] = TabViewState(generation: tab.documentGeneration, handle: views[tab.id]?.handle ?? "t-" + UUID().uuidString)
            }
            if selected == nil || !ids.contains(selected!) { selected = tabs.first?.id }
            return tabs
        }

        func tab(_ args: Arguments, isolation: isolated (any Actor)? = #isolation) async throws -> BrowserBackendTab {
            let tabs = try await refresh()
            if let handle = args["tab"] {
                guard let value = handle.stringValue, let match = tabs.first(where: { views[$0.id]?.handle == value }) else { throw failure(.foreignContextDenied) }
                return match
            }
            guard let chosen = tabs.first(where: { $0.id == selected }) else { throw failure(.notApplicable) }
            return chosen
        }

        func assertCurrent(_ tab: BrowserBackendTab, isolation: isolated (any Actor)? = #isolation) async throws {
            guard let current = try await refresh().first(where: { $0.id == tab.id }),
                  current.documentGeneration == tab.documentGeneration, current.provenance == tab.provenance,
                  current.url == tab.url, current.evaluationAllowed == tab.evaluationAllowed, ordinaryURL(current.url) != nil else { throw failure(.staleRef) }
        }
    }

    private let projector: any SemanticProjectorProtocol
    private let open: OpenSession
    private let authReader: ChromeProfileAuthReader
    private var sessions: [Scope: Session] = [:]
    private var busy: Set<String> = []

    public init(projector: any SemanticProjectorProtocol, authReader: ChromeProfileAuthReader = .init(profiles: []), openSession: @escaping OpenSession) {
        self.projector = projector; self.authReader = authReader; open = openSession
    }

    public func handleBrowserTool(name: String, arguments args: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        guard [.chrome, .chromeHeadless, .unified].contains(context.laneKind) else { return rejection(.foreignContextDenied) }
        guard busy.insert(context.clientID).inserted else { return rejection(.busy) }
        defer { busy.remove(context.clientID) }
        do {
            if name == "chrome_profile_auth_status" {
                guard context.laneKind != .chromeHeadless else { throw failure(.permissionDenied) }
                guard let site = args["site"]?.stringValue else { throw failure(.invalidRequest) }
                let profiles = try args["profiles"].map { json -> [String] in
                    guard let list = json.arrayValue, list.allSatisfy({ $0.stringValue != nil }) else { throw failure(.invalidRequest) }
                    return list.compactMap(\.stringValue)
                }
                let reader = authReader
                return wire("metadata_only_not_live_login", try await Task.detached { try reader.report(site: site, selecting: profiles) }.value)
            }
            let scope = Scope(context)
            if name == "browser_close" { return await close(scopes: [scope], explicit: true) }
            guard ["browser_tabs", "browser_navigate", "browser_snapshot", "browser_find", "browser_act", "browser_evaluate", "browser_screenshot"].contains(name) else { throw failure(.unknownTool) }
            let session: Session
            if let active = sessions[scope] { session = active }
            else { session = Session(try await open(context)); sessions[scope] = session }
            if name == "browser_tabs" { return try await tabs(args, session) }
            let tab = try await session.tab(args)
            if name == "browser_navigate" {
                return try await navigate(args, tab, session)
            }
            switch name {
            case "browser_snapshot", "browser_find": return try await observe(name, args, tab, session, context)
            case "browser_act": return try await act(args, tab, session)
            case "browser_screenshot":
                guard args["force"] == nil || args["force"]?.boolValue != nil else { throw failure(.invalidRequest) }
                var binding: BrowserNodeBinding?
                if let ref = args["ref"] { binding = try resolve(ref, tab, session) }  // no closure: Swift 6.1 treats it as sending `session`
                if let binding { try await session.backend.validate(binding: binding, action: nil) }
                let force = args["force"] == .bool(true)
                let intent: BrowserCaptureIntent = binding != nil ? .detail : force ? .nativeViewport : .overview
                let raster = try await session.backend.captureViewport(tab: tab, clip: binding, intent: intent)
                try await session.assertCurrent(tab)
                guard !raster.data.isEmpty, raster.data.count <= MCLConstants.maxInlineImageBytes, raster.width > 0, raster.height > 0,
                      raster.mimeType == "image/png" || (intent == .overview && raster.mimeType == "image/jpeg") else { throw failure(.unsupported) }
                let hash = raster.pixelSHA256.map { String(format: "%02x", $0) }.joined()
                let receipt = RasterReceipt(hash: hash, mimeType: raster.mimeType, width: raster.width, height: raster.height, crop: raster.cropOrigin, imageID: "img-" + String(hash.prefix(20)))
                if !force, session.views[tab.id]?.image == receipt {
                    return wire("same_image \(receipt.imageID)", ["same_image": .bool(true), "image": .string(receipt.imageID)])
                }
                session.views[tab.id]?.image = receipt
                return MCPCallResult(content: [.text("image"), .image(dataBase64: raster.data.base64EncodedString(), mimeType: raster.mimeType)],
                                     structuredContent: .object(["image": .string(receipt.imageID)]))
            case "browser_evaluate":
                guard let expression = (args["expression"] ?? args["function"])?.stringValue, !expression.isEmpty, expression.utf8.count <= 1_048_576 else { throw failure(.invalidRequest) }
                let timeout = integer(args["timeout_ms"]) ?? 15_000
                guard args["timeout_ms"] == nil || integer(args["timeout_ms"]) != nil, (1...120_000).contains(timeout) else { throw failure(.invalidRequest) }
                let backend = session.backend
                let result = try await EvaluationDeadline().run(timeoutMS: timeout) {
                    try await backend.evaluateValue(tab: tab, expression: expression, timeoutMS: timeout, maxBytes: 1_048_576)
                }
                try await session.assertCurrent(tab)
                guard try JSONEncoder().encode(result).count <= 1_048_576 else { throw failure(.unsupported) }
                return wire("ok", ["value": result])
            default: throw failure(.unknownTool)
            }
        } catch let error as MCLError { return rejection(error.code) }
        catch { return rejection(.brokerUnavailable) }
    }

    private func rejection(_ code: MCLErrorCode) -> MCPCallResult {
        let error = failure(code)
        var fields: Arguments = ["error": .string(code.rawValue), "retryable": .bool(error.retryable)]
        if error.message != code.rawValue { fields["message"] = .string(error.message) }
        if let hint = error.nextHint { fields["next"] = .string(hint) }
        return wire(code.rawValue, fields, error: true)
    }

    private func tabs(_ args: Arguments, _ session: Session) async throws -> MCPCallResult {
        switch args["action"]?.stringValue ?? "list" {
        case "list":
            let tabs = try await session.refresh()
            let rows: [JSONValue] = tabs.map { tab in
                var row: Arguments = ["tab": .string(session.views[tab.id]!.handle), "provenance": .string(tab.provenance.rawValue)]
                if !tab.url.isEmpty { row["url"] = .string(tab.url) }
                if !tab.title.isEmpty { row["title"] = .string(String(tab.title.prefix(256))) }
                if tab.id == session.selected { row["selected"] = .bool(true) }
                return .object(row)
            }
            return wire("\(rows.count) tabs", ["tabs": .array(rows)])
        case "new":
            let url = try args["url"].map { guard let value = $0.stringValue, let url = ordinaryURL(value) else { throw failure(.invalidRequest) }; return url }
            let tab = try await session.backend.createTab(url: url)
            guard tab.provenance == .created, try await session.refresh().contains(where: { $0.id == tab.id && $0.provenance == .created }) else { throw failure(.securityUnverified) }
            session.selected = tab.id
            return wire("created", ["tab": .string(session.views[tab.id]!.handle)])
        case "select", "close":
            guard args["tab"] != nil else { throw failure(.invalidRequest) }
            let tab = try await session.tab(args)
            let handle = session.views[tab.id]!.handle
            if args["action"] == .string("select") { session.selected = tab.id; return wire("selected", ["selected": .string(handle)]) }
            guard webOwned(tab.provenance) else { throw failure(.borrowedTabCloseDenied) }
            try await session.backend.closeCreatedTab(id: tab.id)
            session.views.removeValue(forKey: tab.id)
            return wire("closed", ["closed": .string(handle)])
        default: throw failure(.invalidRequest)
        }
    }

    private func navigate(_ args: Arguments, _ tab: BrowserBackendTab, _ session: Session) async throws -> MCPCallResult {
        let navigation: BrowserNavigation
        if args["url"] != nil && args["action"] != nil { throw failure(.invalidRequest) }
        switch args["action"]?.stringValue ?? "url" {
        case "url", "navigate", "goto": guard let raw = args["url"]?.stringValue, let url = ordinaryURL(raw) else { throw failure(.invalidRequest) }; navigation = .url(url)
        case "back": navigation = .back
        case "forward": navigation = .forward
        case "reload": navigation = .reload
        default: throw failure(.invalidRequest)
        }
        let handle = session.views[tab.id]!.handle
        defer { session.views[tab.id] = TabViewState(generation: tab.documentGeneration, handle: handle) }
        let outcome = try await session.backend.navigate(tab: tab, to: navigation)
        return wire(outcome.rawValue, ["status": .string(outcome.rawValue)], error: outcome == .failed || outcome == .timedOut)
    }

    private func resolve(_ value: JSONValue?, _ tab: BrowserBackendTab, _ session: Session) throws -> BrowserNodeBinding {
        guard let ref = value?.stringValue, let binding = session.views[tab.id]?.bindings[ref], binding.documentGeneration == tab.documentGeneration else { throw failure(.staleRef) }
        return binding
    }

    private func observe(_ name: String, _ args: Arguments, _ tab: BrowserBackendTab, _ session: Session, _ context: SessionContext) async throws -> MCPCallResult {
        for key in ["root", "within", "cursor", "since"] where args[key] != nil && args[key]?.stringValue == nil { throw failure(.invalidRequest) }
        if args["depth"] != nil, integer(args["depth"]) == nil { throw failure(.invalidRequest) }
        let tree = try await session.backend.accessibilityTree(tab: tab)
        try await session.assertCurrent(tab)
        var state = session.views[tab.id]!
        let snapshot = try BrowserAccessibility.convert(tree: tree, tab: tab, lane: context.laneID, state: &state)
        session.views[tab.id] = state
        let root = (args["root"] ?? args["within"])?.stringValue, depth = integer(args["depth"])
        guard depth == nil || (0...128).contains(depth!) else { throw failure(.invalidRequest) }
        let nodes = try BrowserAccessibility.scoped(snapshot, root: root, depth: depth)
        let refs = depth == nil ? Set<String>() : Set(nodes.map(\.ref))
        let depthLimited = depth != nil && snapshot.nodes.contains { node in
            !refs.contains(node.ref) && node.parentRef.map(refs.contains) == true
        }
        let truncated = depthLimited ? "depth" : snapshot.truncatedBy
        let cursor = args["cursor"]?.stringValue
        if name == "browser_find" {
            let text = (args["text"] ?? args["name"] ?? args["query"])?.stringValue, role = args["role"]?.stringValue
            for key in ["text", "name", "query", "role"] where args[key] != nil && args[key]?.stringValue == nil { throw failure(.invalidRequest) }
            guard text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || role?.isEmpty == false,
                  (text?.utf8.count ?? 0) <= 2048, (role?.utf8.count ?? 0) <= 128 else { throw failure(.invalidRequest) }
            let limit = integer(args["limit"]) ?? 8
            guard args["limit"] == nil || integer(args["limit"]) != nil, (1...20).contains(limit) else { throw failure(.invalidRequest) }
            let previous = cursor.flatMap { state.findCursors[$0] }
            if cursor != nil { guard let previous, previous.revision == snapshot.revision, previous.root == root, previous.depth == depth, previous.text == text, previous.role == role, previous.limit == limit else { throw failure(.staleRef) } }
            let query = FindQuery(text: text, role: role, withinRef: root, limit: limit, cursor: previous?.cursor)
            let scoped = SemanticSnapshot(laneAlias: context.laneID, targetHandle: state.handle, revision: snapshot.revision, generation: state.generation,
                                          complete: snapshot.complete && !depthLimited, truncatedBy: truncated, nodes: BrowserAccessibility.page(nodes))
            let result = await projector.find(snapshot: scoped, query: query)
            try await session.assertCurrent(tab)
            let matches: [JSONValue] = result.matches.prefix(limit).map { match in
                var row: Arguments = ["ref": .string(match.node.ref), "role": .string(match.node.role)]
                if let label = match.node.label, !label.isEmpty { row["label"] = .string(label) }
                if let ancestor = match.ancestorContext, !ancestor.isEmpty { row["ancestor"] = .string(String(ancestor.prefix(256))) }
                return .object(row)
            }
            var fields: Arguments = ["receipt": .string(result.receipt), "coverage": .string(result.coverage), "matches": .array(matches)]
            if let next = result.cursor {
                let token = UUID().uuidString
                if state.findCursors.count >= 64 { state.findCursors.removeAll() }
                state.findCursors[token] = SearchPosition(revision: snapshot.revision, root: root, depth: depth, text: text, role: role, limit: limit, cursor: next)
                fields["cursor"] = .string(token)
            }
            session.views[tab.id] = state
            return wire("\(matches.count) matches", fields)
        }
        var offset = 0
        if let cursor {
            guard let page = state.cursors[cursor], page.revision == snapshot.revision, page.root == root, page.depth == depth else { throw failure(.staleRef) }
            offset = page.offset
        }
        var size = cursor == nil ? 80 : 8
        var page: [SemanticNode], hasMore: Bool, result: ProjectedView
        while true {
            page = BrowserAccessibility.page(Array(nodes.dropFirst(offset).prefix(size)))
            hasMore = offset + page.count < nodes.count
            let scoped = SemanticSnapshot(laneAlias: context.laneID, targetHandle: state.handle, revision: snapshot.revision, generation: state.generation,
                                          complete: snapshot.complete && !hasMore && !depthLimited, truncatedBy: hasMore ? "page" : truncated, nodes: page)
            let scopeID = "\(session.namespace)/\(state.handle)/\(root ?? "-")/\(depth ?? -1)/\(offset)/\(size)"
            result = await projector.project(snapshot: scoped, clientID: scopeID, sinceReceipt: args["since"]?.stringValue,
                        budget: ProjectionBudget(maxRecords: 80, maxEstimatedTokens: 2048, listCollapseThreshold: cursor == nil ? 12 : 81))
            if cursor == nil || result.omittedCount == 0 { break }
            guard page.count > 1 else { throw failure(.unsupported) }
            size = max(1, page.count / 2)
        }
        try await session.assertCurrent(tab)
        var fields: Arguments = ["receipt": .string(result.receipt), "mode": .string(result.mode), "text": .string(result.compactText), "complete": .bool(result.complete && snapshot.complete && !depthLimited && !hasMore)]
        let omitted = result.omittedCount + nodes.count - offset - page.count
        if omitted > 0 { fields["omitted"] = .int(Int64(omitted)) }
        if hasMore || (cursor == nil && result.omittedCount > 0 && !page.isEmpty) {
            let next = cursor == nil && result.omittedCount > 0 ? 0 : offset + page.count
            let token = UUID().uuidString
            if state.cursors.count >= 64 { state.cursors.removeAll() }
            state.cursors[token] = PagePosition(revision: snapshot.revision, root: root, depth: depth, offset: next)
            fields["cursor"] = .string(token)
        }
        session.views[tab.id] = state
        return wire(result.mode, fields)
    }

    public func closeSession(clientID: String, explicit: Bool) async -> MCPCallResult {
        guard busy.insert(clientID).inserted else { return rejection(.busy) }
        defer { busy.remove(clientID) }
        return await close(scopes: sessions.keys.filter { $0.client == clientID }, explicit: explicit)
    }

    private func close(scopes: [Scope], explicit: Bool) async -> MCPCallResult {
        var attempted = 0, closed = 0, failed = 0, released = 0, releaseFailures = 0, listFailures = 0, detachFailures = 0
        for scope in scopes {
            guard let session = sessions[scope] else { continue }
            do {
                for tab in try await session.refresh() {
                    do {
                        if explicit && webOwned(tab.provenance) { attempted += 1; try await session.backend.closeCreatedTab(id: tab.id); closed += 1 }
                        else { try await session.backend.releaseTab(id: tab.id); if tab.provenance == .borrowed { released += 1 } }
                    } catch { failed += 1; if !explicit || !webOwned(tab.provenance) { releaseFailures += 1 } }
                }
            } catch { failed += 1; listFailures += 1 }
            do { try await session.backend.detachSession() } catch { failed += 1; detachFailures += 1 }
            sessions.removeValue(forKey: scope)
        }
        var fields: Arguments = ["attempted": .int(Int64(attempted)), "closed": .int(Int64(closed)), "failed": .int(Int64(failed)), "sharedReleased": .int(Int64(released))]
        if releaseFailures > 0 { fields["releaseFailures"] = .int(Int64(releaseFailures)) }
        if listFailures > 0 { fields["listFailures"] = .int(Int64(listFailures)) }
        if detachFailures > 0 { fields["detachFailures"] = .int(Int64(detachFailures)) }
        return wire(failed > 0 ? "\(failed) failed" : "\(closed) closed", fields, error: failed > 0)
    }
}

extension CompactBrowserEngine {
    private func nodeAction(_ args: Arguments, fill: Bool) throws -> BrowserNodeAction {
        let discriminator = args["action"] ?? args["kind"] ?? args["type"]
        guard discriminator == nil || discriminator?.stringValue != nil else { throw failure(.invalidRequest) }
        let verb = discriminator?.stringValue ?? (fill ? "type" : "")
        switch verb {
        case "click" where !fill: return .click
        case "hover" where !fill: return .hover
        case "press" where !fill:
            guard let key = args["key"]?.stringValue, !key.isEmpty, key.utf8.count <= 128 else { throw failure(.invalidRequest) }
            return .press(key)
        case "type", "textbox":
            guard let text = (args["text"] ?? args["value"])?.stringValue, text.utf8.count <= 65536 else { throw failure(.invalidRequest) }
            return .type(text)
        case "check", "checkbox":
            let value = args["checked"] ?? args["value"] ?? .bool(true)
            guard let checked = value.boolValue else { throw failure(.invalidRequest) }
            return .check(checked)
        case "select", "combobox":
            let value = args["values"] ?? args["value"]
            let array = value?.arrayValue ?? value.map { [$0] } ?? []
            guard !array.isEmpty, array.count <= 64, array.allSatisfy({ ($0.stringValue?.utf8.count ?? Int.max) <= 4096 }) else { throw failure(.invalidRequest) }
            return .select(array.compactMap(\.stringValue))
        default: throw failure(.invalidRequest)
        }
    }

    private func act(_ args: Arguments, _ tab: BrowserBackendTab, _ session: Session) async throws -> MCPCallResult {
        let fill = (args["action"] ?? args["kind"]) == .string("fill_form")
        let fields = fill ? args["fields"]?.arrayValue : [.object(args)]
        guard let fields, (1...64).contains(fields.count) else { throw failure(.invalidRequest) }
        var statuses = Array(repeating: "not_attempted", count: fields.count)
        var code: MCLErrorCode?
        var prepared: [(BrowserNodeBinding, BrowserNodeAction)] = []
        for (index, field) in fields.enumerated() {
            do {
                guard !Task.isCancelled else { throw failure(.cancelled) }
                guard let row = field.objectValue else { throw failure(.invalidRequest) }
                let binding = try resolve(row["ref"], tab, session), action = try nodeAction(row, fill: fill)
                try await session.backend.validate(binding: binding, action: action)
                prepared.append((binding, action))
            } catch { statuses[index] = "failed"; code = (error as? MCLError)?.code ?? .securityUnverified; break }
        }
        if code == nil {
            for (index, step) in prepared.enumerated() {
                do {
                    try await session.assertCurrent(tab)
                    try await session.backend.validate(binding: step.0, action: step.1)
                    guard !Task.isCancelled else { throw failure(.cancelled) }
                } catch { statuses[index] = "failed"; code = (error as? MCLError)?.code ?? .staleRef; break }
                let outcome: BrowserWriteOutcome
                do { outcome = try await session.backend.perform(binding: step.0, action: step.1) }
                catch let error as MCLError where [.staleRef, .foreignContextDenied, .permissionDenied, .privilegedFrameDenied].contains(error.code) {
                    statuses[index] = "failed"; code = error.code; break
                } catch { statuses[index] = "unknown"; code = .outcomeUnknown; break }
                statuses[index] = outcome.rawValue
                guard outcome == .ok else { code = outcome == .unknown ? .outcomeUnknown : .notApplicable; break }
                if fill {
                    do { try await session.assertCurrent(tab) }
                    catch { code = .staleRef; break }
                }
            }
        }
        var result: Arguments = fill ? ["fields": .array(statuses.enumerated().map { .object(["index": .int(Int64($0.offset)), "status": .string($0.element)]) })] : ["status": .string(statuses[0])]
        if let code { result["error"] = .string(code.rawValue) }
        return wire(code?.rawValue ?? (fill ? "\(fields.count) ok" : statuses[0]), result, error: code != nil)
    }
}
