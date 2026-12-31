import ApplicationServices
import Foundation
import MCLContracts
import MCLRouting
import Synchronization
import os

public protocol DesktopObservationBackend: Sendable {
    func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor]
    func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> SemanticSnapshot?
    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload
}

protocol DialogLocating { func dialogTarget(_ window: WindowDescriptor) throws -> UInt32? }

public struct NativeDesktopObservationBackend: DesktopObservationBackend, BoundAXScanning, PrivacyScanning, DialogLocating {
    private typealias References = OSAllocatedUnfairLock<[AXUIElement: String]>
    private let references = OSAllocatedUnfairLock(uncheckedState: ObservationLRU<String, References>(capacity: 32))
    private let sequence = OSAllocatedUnfairLock(initialState: 0)
    public init() {}

    public func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor] {
        try NativeWindows.inventory(bundleID: bundleID, windowID: windowID, accessibility: accessibility)
    }

    public func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> SemanticSnapshot? {
        try boundScan(window: window, surface: surface, lane: lane)?.snapshot
    }

    func boundScan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> BoundAXScan? {
        var exact: AXUIElement?
        let (snapshot, elements) = try scanAliases(window: window.handle, surface: surface) { reference in
            try AXScanner().native(window: window, surface: surface, lane: lane, exactWindow: { exact = $0 }, reference: reference)
        }
        guard let exact, let snapshot else { return nil }
        return BoundAXScan.native(snapshot: snapshot, window: window, exact: exact, surface: surface, references: elements)
    }

    func scanAliases<Result>(window: String, surface: DesktopSurface, scan: ((AXUIElement) -> String) throws -> Result) rethrows -> (Result, [AXUIElement: String]) {
        let key = window + ":" + surface.rawValue
        let table = references.withLockUnchecked { cache in
            if let table = cache.value(for: key) { return table }
            let table = References(uncheckedState: [:])
            cache.insert(table, for: key)
            return table
        }
        return try table.withLockUnchecked { previous in
            var next: [AXUIElement: String] = [:]
            let result = try scan { element in
                let ref: String
                if let existing = next[element] ?? previous[element] {
                    ref = existing
                } else {
                    ref = sequence.withLock { $0 += 1; return "e\($0)" }
                }
                next[element] = ref
                return ref
            }
            previous = next
            return (result, next)
        }
    }

    func privacyCheck(window: WindowDescriptor) throws -> (secure: Bool, complete: Bool) {
        try AXScanner().privacy(window: window)
    }
    func dialogTarget(_ window: WindowDescriptor) throws -> UInt32? { try AXScanner().dialogTarget(window) }

    public func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
        try await WindowCapturer().capture(window: window, crop: crop, maxEdge: maxEdge, preflight: preflight)
    }
}

public actor DesktopObserverService: DesktopObserverProtocol {
    private let owner: SessionContext
    private let projector: any SemanticProjectorProtocol
    private let oracle: SessionOracle
    private let permissions: PermissionProbe
    private let backend: any DesktopObservationBackend
    private let now: @Sendable () -> ContinuousClock.Instant
    private var resolver = WindowResolver()
    private let sessionEpoch = Atomic<UInt64>(0)
    private var resolverEpoch: UInt64 = 0
    private let ocrSession = UUID()
    private var lastOCR: (key: OCRImageKey, hints: ScreenshotOCR)?
    private struct ViewKey: Hashable {
        let receipt: String
        let target: String
        let surface: DesktopSurface
    }
    private var deliveredViews = ObservationLRU<ViewKey, String>(capacity: 64)
    private var sequence: UInt64 = 0
    private var published: [String: UInt64] = [:]
    private var evidences: [String: ObservationEvidence] = [:]
    private var evidenceOrder: [String] = []
    /// Optional opt-in hook consulted only when the session is locked. Returning `true` means a locked-use turn
    /// was prepared; the session must still sample `.active` afterwards or the call fails exactly as before.
    private let lockedSessionHandler: (@Sendable (SessionContext) async throws -> Bool)?
    private let axEnabler: ProcessAXEnabler

    public init(context: SessionContext, projector: any SemanticProjectorProtocol, oracle: SessionOracle = SessionOracle(),
                permissions: PermissionProbe = PermissionProbe(), backend: any DesktopObservationBackend = NativeDesktopObservationBackend(),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                lockedSessionHandler: (@Sendable (SessionContext) async throws -> Bool)? = nil,
                axEnabler: ProcessAXEnabler = .shared) {
        self.owner = context
        self.projector = projector
        self.oracle = oracle
        self.permissions = permissions
        self.backend = backend
        self.now = now
        self.lockedSessionHandler = lockedSessionHandler
        self.axEnabler = axEnabler
    }

    deinit { evidences.values.forEach { $0.lease.revoke() } }

    private func storeEvidence(_ evidence: ObservationEvidence) {
        if let old = evidences.updateValue(evidence, forKey: evidence.receipt) {
            old.lease.revoke()
            evidenceOrder.removeAll { $0 == evidence.receipt }
        }
        evidenceOrder.append(evidence.receipt)
        while evidenceOrder.count > 16 {
            let oldReceipt = evidenceOrder.removeFirst()
            evidences.removeValue(forKey: oldReceipt)?.lease.revoke()
            published.removeValue(forKey: oldReceipt)
        }
    }

    // Archive reads need the lock check without probing unrelated AX and screen permissions.
    public nonisolated func sampleState() -> GUISessionState {
        let state = oracle.currentState()
        if state != .active { sessionEpoch.wrappingAdd(1, ordering: .relaxed) }
        return state
    }

    public nonisolated func currentStatus() -> SystemStatusReport {
        SystemStatusReport(sessionState: sampleState(), permissions: permissions.currentPermissions(), allowForegroundDefault: owner.allowForeground)
    }

    private static func requireActive(_ state: GUISessionState) throws {
        switch state {
        case .active: return
        case .locked: throw MCLError(code: .sessionLocked, message: "The GUI session is locked.")
        case .inactive: throw MCLError(code: .sessionInactive, message: "The GUI session is inactive.")
        case .unknown: throw MCLError(code: .sessionUnknown, message: "The GUI session cannot be verified.")
        }
    }

    /// Gives the locked-use hook (if any) one chance to prepare a turn before `gate()` refuses a locked session.
    /// Without a hook, or when it declines/fails, the caller falls through to `gate()`, which throws `.sessionLocked`.
    private func admitLockedSession() async throws {
        guard let lockedSessionHandler, sampleState() == .locked else { return }
        let prepared: Bool
        do { prepared = try await lockedSessionHandler(owner) }
        catch is CancellationError { throw CancellationError() }
        catch { prepared = false }
        guard prepared, sampleState() == .active else {
            throw MCLError(code: .sessionLocked, message: "The GUI session is locked.")
        }
    }

    private func gate() throws {
        try Task.checkCancellation()
        let state = sampleState()
        let epoch = sessionEpoch.load(ordering: .relaxed)
        if resolverEpoch != epoch {
            evidences.values.forEach { $0.lease.revoke() }; evidences.removeAll(); evidenceOrder.removeAll(); published.removeAll()
            lastOCR = nil
            resolver = WindowResolver(); deliveredViews = ObservationLRU(capacity: 64); resolverEpoch = epoch
        }
        try Self.requireActive(state)
    }

    public func listWindows(appBundleID: String?, all: Bool = false) async throws -> [WindowDescriptor] {
        try await admitLockedSession()
        try gate()
        let rows = try backend.inventory(bundleID: appBundleID, windowID: nil,
                                         accessibility: permissions.currentPermissions().accessibility == .granted)
        try gate()
        let windows = try resolver.list(rows.filter { appBundleID == nil || $0.process.bundleID == appBundleID }, bundleID: appBundleID, context: owner)
        for receipt in evidenceOrder where evidences[receipt].map({ (try? resolver.windowID($0.window.handle, context: owner)) == nil }) == true {
            evidences.removeValue(forKey: receipt)?.lease.revoke()
            published.removeValue(forKey: receipt)
            evidenceOrder.removeAll { $0 == receipt }
        }
        return all ? windows : windows.filter(\.usefulForDiscovery)
    }

    private func resolve(_ token: String) throws -> WindowDescriptor {
        try gate()
        let id = try resolver.windowID(token, context: owner)
        let rows = try backend.inventory(bundleID: nil, windowID: id, accessibility: permissions.currentPermissions().accessibility == .granted)
        try gate()
        return try resolver.validate(token, rows: rows, context: owner)
    }

    private nonisolated func protected(_ window: WindowDescriptor) -> Bool {
        AppRoutingRegistry().isProtectedSurface(bundleID: window.process.bundleID, role: nil, subrole: nil, windowTitle: window.title)
    }

    public func lastObservationEvidence(for receipt: String, context: SessionContext) throws -> ObservationEvidence {
        try gate()
        guard let evidence = evidences[receipt] else { throw staleEvidence() }
        try evidence.validate(receipt: receipt, context: context)
        return evidence
    }

    private nonisolated func validateEvidenceWindow(_ window: WindowDescriptor, sourceGeneration: UInt64, epoch: UInt64, image: Bool) throws {
        func check() throws {
            try Self.requireActive(sampleState())
            guard sessionEpoch.load(ordering: .relaxed) == epoch else { throw staleEvidence() }
            let grants = permissions.currentPermissions()
            guard grants.accessibility == .granted, !image || grants.screenRecording == .granted else {
                throw MCLError(code: .permissionDenied, message: "Observation permission changed.")
            }
        }
        try check()
        let rows = try backend.inventory(bundleID: nil, windowID: window.windowID, accessibility: true)
        guard rows.count == 1, let row = rows.first, row.windowID == window.windowID, row.generation == sourceGeneration,
              row.process == window.process, row.documentID == window.documentID,
              row.isMinimized == window.isMinimized, row.isShelved == window.isShelved, row.isOnScreen == window.isOnScreen else { throw staleEvidence() }
        guard row.bounds == window.bounds else { throw MCLError(code: .staleRef, message: "window_moved") }
        guard !protected(row) else { throw MCLError(code: .protectedSurface, message: "Window became protected.") }
        try check()
    }

    public func observeWindow(windowHandle: String, surface: String = "window", sinceReceipt: String? = nil, find: FindQuery? = nil,
                              includeImage: Bool = false, crop: RectValue? = nil, maxEdge: Int? = nil, context: SessionContext) async throws -> MCPCallResult {
        try await observeWindow(windowHandle: windowHandle, surface: surface, sinceReceipt: sinceReceipt, find: find,
            includeImage: includeImage, crop: crop, maxEdge: maxEdge, context: context, registerInput: nil)
    }

    public func observeWindow(windowHandle: String, surface: String = "window", sinceReceipt: String? = nil, find: FindQuery? = nil,
                              includeImage: Bool = false, crop: RectValue? = nil, maxEdge: Int? = nil, ocr: Bool = false, context: SessionContext,
                              registerInput: (@MainActor @Sendable (ObservationEvidence) throws -> Void)? = nil) async throws -> MCPCallResult {
        try await admitLockedSession()
        try gate()
        guard context.clientID == owner.clientID, context.laneID == owner.laneID, context.laneKind == owner.laneKind,
              context.generation == owner.generation else { throw MCLError(code: .staleRef, message: "Handle belongs to a different observation session.") }
        guard let scope = DesktopSurface(rawValue: surface), includeImage || (crop == nil && maxEdge == nil && !ocr) else {
            throw MCLError(code: .invalidRequest, message: "Unknown surface or image options without an image request.")
        }
        let requested = try resolve(windowHandle)
        guard !protected(requested) else { throw MCLError(code: .protectedSurface, message: "Protected window.") }
        let locator = backend as? any DialogLocating
        let dialogID = scope == .dialog && permissions.currentPermissions().accessibility == .granted ? try locator?.dialogTarget(requested) : nil
        let window: WindowDescriptor
        if let dialogID, dialogID != requested.windowID {
            let rows = try backend.inventory(bundleID: requested.process.bundleID, windowID: dialogID, accessibility: true)
            guard rows.count == 1, let exact = rows.first, exact.process == requested.process, exact.windowID == dialogID else { throw staleEvidence() }
            window = resolver.register(exact, context: context)
        } else { window = requested }
        let windowHandle = window.handle
        let lease = ObservationLease(now: now), epoch = resolverEpoch
        let sourceGeneration = try resolver.sourceGeneration(windowHandle, context: owner)
        sequence += 1
        let observationSequence = sequence
        guard !protected(window) else { throw MCLError(code: .protectedSurface, message: "Protected window.") }
        let imageEdge = includeImage ? try WindowCapturer.geometry(bounds: window.bounds, crop: crop, maxEdge: maxEdge).edge : nil
        let grants = permissions.currentPermissions()
        if grants.accessibility != .granted && (!includeImage || scope != .window) {
            throw MCLError(code: .permissionDenied, message: "Accessibility permission is not granted.")
        }
        let snapshot: SemanticSnapshot?
        let bound: BoundAXScan?
        do {
            if grants.accessibility == .granted {
                axEnabler.ensureEnabled(process: window.process)
            }
            if grants.accessibility == .granted, let scanner = backend as? any BoundAXScanning {
                bound = try scanner.boundScan(window: window, surface: scope, lane: owner.laneID)
                snapshot = bound?.snapshot
            } else {
                bound = nil
                snapshot = grants.accessibility == .granted ? try backend.scan(window: window, surface: scope, lane: owner.laneID) : nil
            }
        }
        catch let error as MCLError { try gate(); throw error }
        catch { try gate(); throw MCLError(code: .windowTargetUnverified, message: "Scoped accessibility query failed.") }
        try gate()
        if snapshot == nil && scope != .window { throw MCLError(code: .windowTargetUnverified, message: "No exact AX root for this surface.") }

        func revalidate() throws {
            let latest = try resolve(windowHandle)
            guard latest.documentID == window.documentID else { throw staleEvidence() }
            if scope == .dialog, let locator {
                guard try locator.dialogTarget(resolve(requested.handle)) == dialogID else { throw staleEvidence() }
            }
            guard !protected(latest) else { throw MCLError(code: .protectedSurface, message: "Window became protected.") }
            guard latest.bounds == window.bounds, latest.isMinimized == window.isMinimized,
                  latest.isOnScreen == window.isOnScreen, latest.isShelved == window.isShelved else {
                throw MCLError(code: .visibilityUnverified, message: "Window geometry or visibility changed during observation.")
            }
        }
        try revalidate()
        var image: ImagePayload?
        var imageOmission: String?
        var hints: ScreenshotOCR?
        if includeImage {
            if scope == .menu || (scope == .dialog && dialogID != window.windowID) { imageOmission = "no_exact_surface_pixels" }
            else if grants.screenRecording != .granted { imageOmission = "screen_recording_denied" }
            else if window.isMinimized || window.isShelved || !window.isOnScreen { imageOmission = "window_offstage" }
            if imageOmission == nil {
                let check: @Sendable () throws -> Void = { [self, permissions] in
                    try Task.checkCancellation()
                    try Self.requireActive(sampleState())
                    guard permissions.currentPermissions().screenRecording == .granted else { throw MCLError(code: .permissionDenied, message: "Screen recording not granted.") }
                }
                do { image = try await backend.capture(window: window, crop: crop, maxEdge: imageEdge, preflight: check) }
                catch let error as MCLError { try gate(); throw error }
                catch { try gate(); throw MCLError(code: .windowTargetUnverified, message: "Exact window capture failed.") }
                try revalidate()
                if ocr, let image {
                    try check()
                    let key = OCRImageKey(session: ocrSession, epoch: epoch, image: image)
                    if let lastOCR, lastOCR.key == key {
                        hints = lastOCR.hints
                    } else {
                        hints = try await ScreenshotOCRPool.shared.read(image, key: key)
                    }
                    try check()
                    try revalidate()
                    // Retain only the latest successful hints, never screenshot bytes.
                    if let hints, hints.metadata["status"] == .string("ok"), resolverEpoch == epoch {
                        lastOCR = (key, hints)
                    }
                }
            }
        }
        if snapshot == nil && imageOmission == "screen_recording_denied" {
            throw MCLError(code: .permissionDenied, message: "Exact AX and window pixels are both unavailable.")
        }
        var metadata: [String: JSONValue] = ["window": .string(windowHandle), "surface": .string(surface),
                                             "coverage": .string(snapshot == nil ? "pixels_only" : "exact_ax"),
                                             "complete": .bool(snapshot?.complete ?? false)]
        let text: String
        let receipt = CompactHandle.make("r")
        metadata["receipt"] = .string(receipt)
        var deliveredRefs = Set<String>()
        var projectionReceipt: String?
        if var snapshot {
            snapshot.desktopPresentation = true
            if let why = snapshot.truncatedBy { metadata["truncatedBy"] = .string(why) }
            if let find {
                if let ref = find.withinRef, bound != nil {
                    let prior = sinceReceipt.flatMap { evidences[$0] } ?? (sinceReceipt == nil ? evidenceOrder.reversed().compactMap { evidences[$0] }.first(where: {
                        $0.window.handle == windowHandle && $0.surface == scope && $0.deliveredRefs.contains(ref) && $0.isCurrent(context: context)
                    }) : nil)
                    guard let prior, prior.window.handle == windowHandle, prior.surface == scope, prior.deliveredRefs.contains(ref) else { throw staleEvidence() }
                    try prior.validate(receipt: prior.receipt, context: context)
                }
                let hits = await projector.find(snapshot: snapshot, query: find)
                text = hits.compactText
                deliveredRefs = Set(hits.matches.map(\.node.ref))
                deliveredRefs.formUnion(hits.matches.compactMap(\.ancestorRef))
                metadata["findCoverage"] = .string(hits.coverage)
                if let cursor = hits.cursor { metadata["cursor"] = .string(cursor) }
            } else {
                let baseline = sinceReceipt.flatMap { deliveredViews.value(for: ViewKey(receipt: $0, target: windowHandle, surface: scope)) }
                let view = await projector.project(snapshot: snapshot, clientID: context.clientID, sinceReceipt: baseline, budget: ProjectionBudget())
                text = view.compactText
                deliveredRefs = Set(view.nodes.map(\.ref))
                projectionReceipt = view.receipt
                if sinceReceipt != nil || view.mode != "full" { metadata["mode"] = .string(view.mode) }
                metadata["complete"] = .bool(view.complete && snapshot.complete)
                if let cursor = view.cursor { metadata["cursor"] = .string(cursor) }
            }
        } else {
            text = "pixels_only"
            metadata["truncatedBy"] = .string("exact_ax_unavailable")
        }
        var content: [MCPContentBlock] = []
        var imageBlock: MCPContentBlock?
        var imageGeometry: ObservationImageGeometry?
        if let why = imageOmission { metadata["imageOmission"] = .string(why) }
        if let image {
            try gate()
            let payload = await projector.deduplicateImage(clientID: context.clientID, targetHandle: windowHandle, payload: image, force: false)
            if payload.dataBase64 != nil || payload.sameImage { imageGeometry = ObservationImageGeometry(payload) }
            var info: [String: JSONValue] = ["imageID": .string(payload.imageID), "sha256": .string(payload.sha256),
                                             "width": .int(Int64(payload.width)), "height": .int(Int64(payload.height)), "scale": .double(payload.scale)]
            if let origin = payload.cropOrigin { info["cropOrigin"] = .array([origin.x, origin.y, origin.width, origin.height].map(JSONValue.double)) }
            info["ocr"] = hints?.metadata
            if let base64 = payload.dataBase64, !payload.sameImage {
                imageBlock = .image(dataBase64: base64, mimeType: payload.mimeType)
            } else {
                info["mimeType"] = .string(payload.mimeType)
                info["sameImage"] = .bool(payload.sameImage)
            }
            metadata["image"] = .object(info)
        }
        try revalidate()
        let finalGrants = permissions.currentPermissions()
        guard snapshot == nil || finalGrants.accessibility == .granted, image == nil || finalGrants.screenRecording == .granted else {
            throw MCLError(code: .permissionDenied, message: "Observation permission changed.")
        }
        try gate()
        if registerInput != nil { metadata["inputReceipt"] = .bool(false) }
        if let bound {
            guard bound.snapshot.targetHandle == window.handle, bound.snapshot.generation == window.generation,
                  bound.snapshot.laneAlias == context.laneID else { throw staleEvidence() }
            func superseded() -> Bool { published.contains { key, order in
                order > observationSequence && evidences[key]?.window.handle == window.handle && evidences[key]?.surface == scope
            } }
            if imageOmission != "privacy_changed", !superseded() {
                let hasImage = imageGeometry != nil
                lease.bind(bound.element)
                let evidence = ObservationEvidence(receipt: receipt, window: window, nodes: bound.snapshot.nodes, deliveredRefs: deliveredRefs, surface: scope,
                    complete: metadata["complete"]?.boolValue == true, imageGeometry: imageGeometry,
                    owner: context, lease: lease, validateWindow: { [weak self] in
                        guard let self else { throw staleEvidence() }
                        try self.validateEvidenceWindow(window, sourceGeneration: sourceGeneration, epoch: epoch, image: hasImage)
                    }, verifyOpaque: {
                        // Policy-free: do not refuse clicks/captures on windows containing password fields.
                    })
                var registered = true
                if let registerInput {
                    do { try await registerInput(evidence) } catch { registered = false }
                    do { try gate(); try revalidate(); try lease.check() } catch { lease.revoke(); throw error }
                }
                if registered, !superseded() {
                    storeEvidence(evidence)
                    published[receipt] = observationSequence
                    if registerInput != nil { metadata["inputReceipt"] = .bool(true) }
                } else { lease.revoke() }
            }
        }
        if let snapshot { metadata["revision"] = .string(snapshot.revision) }
        var header = "r=\(receipt) w=\(windowHandle) rect=(\(Int(window.bounds.x.rounded())),\(Int(window.bounds.y.rounded())),\(Int(window.bounds.width.rounded())),\(Int(window.bounds.height.rounded())))"
        if imageBlock != nil, let payload = metadata["image"] {
            if let width = payload["width"]?.intValue, let height = payload["height"]?.intValue { header += " img=\(width)x\(height)" }
            if let crop = payload["cropOrigin"]?.arrayValue, crop.count == 4 {
                let values = crop.compactMap(\.doubleValue).map { Int($0.rounded()) }
                if values.count == 4 { header += " crop=(\(values[0]),\(values[1]),\(values[2]),\(values[3]))" }
            }
        }
        if let reason = snapshot?.truncatedBy ?? (snapshot != nil && metadata["complete"] == .bool(false) ? "budget" : nil) {
            header += " partial=\(reason)"
        }
        var displayed = header + (text.isEmpty || text.hasPrefix(" ") || text.hasPrefix("\n") ? text : "\n" + text)
        if let hints { displayed += "\n" + hints.compactText }
        content.append(.text(imageOmission == nil ? displayed : displayed + "\nno image"))
        if let imageBlock { content.append(imageBlock) }
        if let projectionReceipt {
            deliveredViews.insert(projectionReceipt, for: ViewKey(receipt: receipt, target: windowHandle, surface: scope))
        }
        return MCPCallResult(content: content, structuredContent: .object(metadata))
    }
}
