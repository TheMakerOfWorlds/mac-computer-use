import Foundation

// MARK: - Version & Identity Constants

public enum MCLConstants {
    public static let contractVersion = "2.0.0"
    public static let defaultBundleID = "com.mac-control-lanes.app"
    public static let devBundleID = "com.mac-control-lanes.app.dev"
    public static let tabGroupsExtensionID = "pgphdhhfjbhnejoolakoajndccakmdbe"
    public static let tabGroupsHostName = "com.mac_control_lanes.tab_groups"
    public static let maxBatchSteps = 8
    public static let defaultBatchSteps = 4
    public static let maxInlineImageBytes = 4 * 1024 * 1024
    public static let maxSocketPathBytes = 100
    public static let mcpProtocolVersion = "2025-11-25"
    public static let authPluginIdentifierSuffix = "authplugin"
    public static let guardianIdentifierSuffix = "guardian"
    public static let authPluginInstallPath = "/Library/Security/SecurityAgentPlugins/MCLAuthorizationPlugin.bundle"
    public static let authPluginMechanismName = "MCLAuthorizationPlugin:unlock,privileged"
    public static let lockedUseSubruleName = "com.mac-control-lanes.locked-use-unlock"
    public static let lockedUseSocketName = "locked-use.sock"
    public static let lockedUseSystemSocketDir = "/Library/Application Support/MacControlLanes/run"
}

// MARK: - Sendable JSONValue

public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return Int(i)
        case .double(let d): return Int(exactly: d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }
}

public enum CompactHandle {
    private static let alphabet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    public static func make(_ prefix: Character) -> String {
        var random = SystemRandomNumberGenerator()
        let bytes = withUnsafeBytes(of: (random.next(), random.next()) as (UInt64, UInt64)) { Data($0) }
        let payload = bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return String(prefix) + payload
    }

    public static func isValid(_ value: String, prefix: Character) -> Bool {
        guard value.first == prefix, value.utf8.count == 23, let last = value.last, "AQgw".contains(last) else { return false }
        return value.dropFirst().unicodeScalars.allSatisfy { alphabet.contains($0) }
    }
}

public enum DesktopArgumentNormalizer {
    public static func normalize(tool: String, arguments: [String: JSONValue]) throws -> [String: JSONValue] {
        switch tool {
        case "manage":
            var result = arguments
            if result["action"] != nil {
                guard result["op"] == nil else { throw conflict("action", "op") }
                result["op"] = result.removeValue(forKey: "action")
            }
            return result
        case "act":
            var result = arguments
            guard let raw = result["steps"] else { return result }
            if let list = raw.arrayValue {
                result["steps"] = .array(try list.map(normalizeStep))
            } else {
                result["steps"] = try normalizeStep(raw)
            }
            return result
        default:
            return arguments
        }
    }

    public static func normalizeStep(_ value: JSONValue) throws -> JSONValue {
        guard var fields = value.objectValue else { return value }
        let operation = fields["op"]?.stringValue
        if operation == "press", fields["key"] != nil {
            guard fields["chord"] == nil else { throw conflict("key", "chord") }
            fields["chord"] = fields.removeValue(forKey: "key")
        }
        if ["click", "hover", "scroll"].contains(operation), fields["ref"] != nil {
            guard fields["at"] == nil else { throw conflict("ref", "at") }
            fields["at"] = fields.removeValue(forKey: "ref")
        }
        return .object(fields)
    }

    private static func conflict(_ first: String, _ second: String) -> MCLError {
        MCLError(code: .invalidRequest, message: "Conflicting aliases: \(first) and \(second).")
    }
}

public enum DesktopPointToken {
    public static func integerPair(_ value: JSONValue) -> (Int, Int)? {
        guard let pair = value.arrayValue, pair.count == 2,
              let x = pair[0].intValue, let y = pair[1].intValue else { return nil }
        return (x, y)
    }

    public static func numericString(_ value: JSONValue) -> (Int, Int)? {
        guard let string = value.stringValue else { return nil }
        let parts = string.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let x = Int(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let y = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return (x, y)
    }

    public static func object(_ value: JSONValue) -> (space: String, x: Int, y: Int, imageID: String?)? {
        guard let fields = value.objectValue,
              let space = fields["space"]?.stringValue,
              ["window", "image"].contains(space),
              Set(fields.keys).isSubset(of: ["x", "y", "space", "imageID"]),
              fields["imageID"] == nil || (space == "image" && fields["imageID"]?.stringValue?.isEmpty == false),
              let x = fields["x"]?.intValue, let y = fields["y"]?.intValue else { return nil }
        return (space, x, y, fields["imageID"]?.stringValue)
    }

    public static func isPointShape(_ value: JSONValue) -> Bool {
        integerPair(value) != nil || numericString(value) != nil || object(value) != nil
    }
}

// MARK: - Error Codes & Domain Errors

public enum MCLErrorCode: String, Sendable, Codable, CaseIterable {
    case invalidRequest = "invalid_request"
    case unknownTool = "unknown_tool"
    case unauthorized = "unauthorized"
    case permissionDenied = "permission_denied"
    case sessionLocked = "session_locked"
    case sessionInactive = "session_inactive"
    case sessionUnknown = "session_unknown"
    case foregroundDisallowed = "foreground_disallowed"
    case needsForeground = "needs_foreground"
    case wrongWindowFocused = "wrong_window_focused"
    case wrongElementFocused = "wrong_element_focused"
    case windowTargetUnverified = "window_target_unverified"
    case secureTextField = "secure_text_field"
    case protectedSurface = "protected_surface"
    case securityUnverified = "security_unverified"
    case windowShelved = "window_shelved"
    case visibilityUnverified = "visibility_unverified"
    case staleRef = "stale_ref"
    case ambiguousTarget = "ambiguous_target"
    case outcomeUnknown = "outcome_unknown"
    case notApplicable = "not_applicable"
    case unsupported = "unsupported"
    case busy = "busy"
    case timeout = "timeout"
    case cancelled = "cancelled"
    case borrowedTabCloseDenied = "borrowed_tab_close_denied"
    case privilegedFrameDenied = "privileged_frame_denied"
    case foreignContextDenied = "foreign_context_denied"
    case guestLocked = "guest_locked"
    case guestAsleep = "guest_asleep"
    case setupRequired = "setup_required"
    case restoreIncompatible = "restore_incompatible"
    case brokerUnavailable = "broker_unavailable"
    case internalError = "internal_error"
}

public struct MCLError: Error, Sendable, Codable, Equatable {
    public let code: MCLErrorCode
    public let message: String
    public let retryable: Bool
    public let nextHint: String?
    public let details: [String: JSONValue]?

    public init(
        code: MCLErrorCode,
        message: String,
        retryable: Bool = false,
        nextHint: String? = nil,
        details: [String: JSONValue]? = nil
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.nextHint = nextHint
        self.details = details
    }
}

// MARK: - MCP Protocol Types

public enum MCPSurface: String, Sendable, Codable, CaseIterable {
    case compact
    case compat
}

public enum LaneKind: String, Sendable, Codable, CaseIterable {
    case desktop
    case chrome
    case chromeHeadless = "chrome-headless"
    case vm
    case remote
    case unified
}

public struct MCPToolDefinition: Sendable, Codable, Equatable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    private enum CodingKeys: String, CodingKey { case name, description, inputSchema }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        description = try fields.decodeIfPresent(String.self, forKey: .description) ?? ""
        inputSchema = try fields.decode(JSONValue.self, forKey: .inputSchema)
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(name, forKey: .name)
        if !description.isEmpty { try fields.encode(description, forKey: .description) }
        try fields.encode(inputSchema, forKey: .inputSchema)
    }
}

public enum MCPContentBlock: Sendable, Codable, Equatable {
    case text(String)
    case image(dataBase64: String, mimeType: String)

    enum CodingKeys: String, CodingKey {
        case type, text, data, mimeType
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .type)
        switch kind {
        case "text":
            self = .text(try c.decode(String.self, forKey: .text))
        case "image":
            self = .image(
                dataBase64: try c.decode(String.self, forKey: .data),
                mimeType: try c.decode(String.self, forKey: .mimeType)
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown MCP content type \(kind)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let t):
            try c.encode("text", forKey: .type)
            try c.encode(t, forKey: .text)
        case .image(let data, let mime):
            try c.encode("image", forKey: .type)
            try c.encode(data, forKey: .data)
            try c.encode(mime, forKey: .mimeType)
        }
    }
}

public struct MCPCallResult: Sendable, Codable, Equatable {
    public let content: [MCPContentBlock]
    public let isError: Bool
    public let structuredContent: JSONValue?

    public init(content: [MCPContentBlock], isError: Bool = false, structuredContent: JSONValue? = nil) {
        self.content = content
        self.isError = isError
        self.structuredContent = structuredContent
    }

    public static func text(_ value: String, isError: Bool = false, structured: JSONValue? = nil) -> MCPCallResult {
        MCPCallResult(content: [.text(value)], isError: isError, structuredContent: structured)
    }

    public static func error(_ err: MCLError) -> MCPCallResult {
        var obj: [String: JSONValue] = [
            "error": .string(err.code.rawValue),
            "message": .string(err.message),
            "retryable": .bool(err.retryable)
        ]
        if let hint = err.nextHint { obj["next"] = .string(hint) }
        if let details = err.details { obj["details"] = .object(details) }
        let line = "err \(err.code.rawValue): \(err.message)" + (err.nextHint.map { " (next=\($0))" } ?? "")
        return MCPCallResult(content: [.text(line)], isError: true, structuredContent: .object(obj))
    }
}

public struct SessionContext: Sendable, Codable, Equatable {
    public let clientID: String
    public let laneID: String
    public let laneKind: LaneKind
    public let surface: MCPSurface
    public let allowForeground: Bool
    public let allowClipboard: Bool
    public let generation: UInt64

    public init(
        clientID: String,
        laneID: String,
        laneKind: LaneKind,
        surface: MCPSurface = .compact,
        allowForeground: Bool = true,
        allowClipboard: Bool = true,
        generation: UInt64 = 1
    ) {
        self.clientID = clientID
        self.laneID = laneID
        self.laneKind = laneKind
        self.surface = surface
        self.allowForeground = allowForeground
        self.allowClipboard = allowClipboard
        self.generation = generation
    }
}

// MARK: - Session, Permission, Geometry & Target Identity

public enum GUISessionState: String, Sendable, Codable {
    case active
    case locked
    case inactive
    case unknown
}

public enum PermissionGrant: String, Sendable, Codable {
    case granted
    case denied
    case unknown
    case unsupported
}

public enum ClipboardPolicy: String, Sendable, Codable {
    case disabled
    case read
    case readWrite = "read_write"
}

public struct PermissionSnapshot: Sendable, Codable, Equatable {
    public let accessibility: PermissionGrant
    public let screenRecording: PermissionGrant
    public let eventSynthesis: PermissionGrant
    public let automation: PermissionGrant
    public let clipboard: ClipboardPolicy

    public init(
        accessibility: PermissionGrant,
        screenRecording: PermissionGrant,
        eventSynthesis: PermissionGrant,
        automation: PermissionGrant = .unknown,
        clipboard: ClipboardPolicy = .readWrite
    ) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.eventSynthesis = eventSynthesis
        self.automation = automation
        self.clipboard = clipboard
    }
}

public struct RectValue: Sendable, Codable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct ProcessIdentity: Sendable, Codable, Hashable {
    public let pid: Int32
    public let startTimeMicros: UInt64
    public let bundleID: String

    public init(pid: Int32, startTimeMicros: UInt64, bundleID: String) {
        self.pid = pid
        self.startTimeMicros = startTimeMicros
        self.bundleID = bundleID
    }
}

public struct WindowDescriptor: Sendable, Codable, Equatable {
    public struct Discovery: Sendable, Codable, Equatable {
        public let regularApp: Bool, axWindow: Bool, dialog: Bool, layer: Int, alpha: Double
        public init(regularApp: Bool, axWindow: Bool, role: String?, subrole: String?, layer: Int = 0, alpha: Double = 1) {
            self.regularApp = regularApp; self.axWindow = axWindow; self.layer = layer; self.alpha = alpha
            dialog = role == "AXSheet" || ["AXDialog", "AXSystemDialog", "AXSheet", "AXFloatingWindow"].contains(subrole)
        }

        public func useful(bundle: String, title: String, onScreen: Bool, minimized: Bool, document: Bool = false, bounds: RectValue? = nil) -> Bool {
            if dialog { return true }
            let lower = bundle.lowercased()
            let helpers = [
                ".xpc.", "cursoruiviewservice", "documentpopoverviewservice",
                "safariplatformsupport.helper", "loginwindow",
                "com.apple.menubaragent", "com.apple.windowmanager",
                "com.apple.systemuiserver", "com.apple.wallpaper.agent",
            ]
            if helpers.contains(where: lower.contains) { return false }
            if alpha <= 0 && !minimized { return false }
            if layer != 0 && !(axWindow && onScreen) { return false }
            if let bounds, title.isEmpty, (bounds.width < 50 || bounds.height < 50) { return false }
            if onScreen || minimized || document { return true }
            if title.isEmpty && !axWindow { return false }
            return regularApp || axWindow || !title.isEmpty
        }
    }

    public let discovery: Discovery?
    public var usefulForDiscovery: Bool {
        (discovery ?? Discovery(regularApp: false, axWindow: false, role: nil, subrole: nil))
            .useful(bundle: process.bundleID, title: title, onScreen: isOnScreen, minimized: isMinimized, document: documentID != nil, bounds: bounds)
    }
    public let handle: String
    public let windowID: UInt32
    public let process: ProcessIdentity
    public let title: String
    public let bounds: RectValue
    public let isMinimized: Bool
    public let isOnScreen: Bool
    public let isShelved: Bool
    public let documentID: String?
    public let generation: UInt64

    public init(
        handle: String,
        windowID: UInt32,
        process: ProcessIdentity,
        title: String,
        bounds: RectValue,
        isMinimized: Bool = false,
        isOnScreen: Bool = true,
        isShelved: Bool = false,
        documentID: String? = nil,
        generation: UInt64 = 1,
        discovery: Discovery? = nil
    ) {
        self.discovery = discovery
        self.handle = handle
        self.windowID = windowID
        self.process = process
        self.title = title
        self.bounds = bounds
        self.isMinimized = isMinimized
        self.isOnScreen = isOnScreen
        self.isShelved = isShelved
        self.documentID = documentID
        self.generation = generation
    }
}

// MARK: - Unified Semantic Graph (AX + DOM)

public struct SemanticNode: Sendable, Codable, Equatable {
    public let ref: String
    public let parentRef: String?
    public let role: String
    public let subrole: String?
    public let label: String?
    public let value: String?
    public let identifier: String?
    public let focused: Bool
    public let selected: Bool
    public let enabled: Bool
    public let checked: Bool?
    public let secure: Bool
    public let visible: Bool
    public let actions: [String]
    public let bounds: RectValue?
    public let childCount: Int?
    public let extraState: [String: String]?

    public init(
        ref: String,
        parentRef: String? = nil,
        role: String,
        subrole: String? = nil,
        label: String? = nil,
        value: String? = nil,
        identifier: String? = nil,
        focused: Bool = false,
        selected: Bool = false,
        enabled: Bool = true,
        checked: Bool? = nil,
        secure: Bool = false,
        visible: Bool = true,
        actions: [String] = [],
        bounds: RectValue? = nil,
        childCount: Int? = nil,
        extraState: [String: String]? = nil
    ) {
        self.ref = ref
        self.parentRef = parentRef
        self.role = role
        self.subrole = subrole
        self.label = label
        self.value = value
        self.identifier = identifier
        self.focused = focused
        self.selected = selected
        self.enabled = enabled
        self.checked = checked
        self.secure = secure
        self.visible = visible
        self.actions = actions
        self.bounds = bounds
        self.childCount = childCount
        self.extraState = extraState
    }
}

public struct SemanticSnapshot: Sendable, Codable, Equatable {
    public var desktopPresentation: Bool?
    public let laneAlias: String
    public let targetHandle: String
    public let revision: String
    public let generation: UInt64
    public let complete: Bool
    public let truncatedBy: String?
    public let nodes: [SemanticNode]

    public init(
        laneAlias: String,
        targetHandle: String,
        revision: String,
        generation: UInt64,
        complete: Bool = true,
        truncatedBy: String? = nil,
        nodes: [SemanticNode]
    ) {
        self.laneAlias = laneAlias
        self.targetHandle = targetHandle
        self.revision = revision
        self.generation = generation
        self.complete = complete
        self.truncatedBy = truncatedBy
        self.nodes = nodes
    }
}

public struct ProjectionBudget: Sendable, Codable, Equatable {
    public let maxRecords: Int
    public let maxEstimatedTokens: Int
    public let listCollapseThreshold: Int
    public let maxValueExcerptChars: Int
    public let includeBounds: Bool

    public init(
        maxRecords: Int = 40,
        maxEstimatedTokens: Int = 400,
        listCollapseThreshold: Int = 12,
        maxValueExcerptChars: Int = 120,
        includeBounds: Bool = false
    ) {
        self.maxRecords = maxRecords
        self.maxEstimatedTokens = maxEstimatedTokens
        self.listCollapseThreshold = listCollapseThreshold
        self.maxValueExcerptChars = maxValueExcerptChars
        self.includeBounds = includeBounds
    }
}

public struct ProjectedView: Sendable, Codable, Equatable {
    public let receipt: String
    public let mode: String // "full" | "diff" | "same" | "reset"
    public let compactText: String
    public let complete: Bool
    public let omittedCount: Int
    public let cursor: String?
    public let nodes: [SemanticNode]

    public init(
        receipt: String,
        mode: String,
        compactText: String,
        complete: Bool,
        omittedCount: Int = 0,
        cursor: String? = nil,
        nodes: [SemanticNode] = []
    ) {
        self.receipt = receipt
        self.mode = mode
        self.compactText = compactText
        self.complete = complete
        self.omittedCount = omittedCount
        self.cursor = cursor
        self.nodes = nodes
    }
}

public struct FindQuery: Sendable, Codable, Equatable {
    public let text: String?
    public let role: String?
    public let withinRef: String?
    public let limit: Int
    public let cursor: String?

    public init(text: String? = nil, role: String? = nil, withinRef: String? = nil, limit: Int = 5, cursor: String? = nil) {
        self.text = text
        self.role = role
        self.withinRef = withinRef
        self.limit = max(1, min(200, limit))
        self.cursor = cursor
    }
}

public struct FindMatch: Sendable, Codable, Equatable {
    public let node: SemanticNode
    public let ancestorContext: String?
    public let ancestorRef: String?
    public let score: Int

    public init(node: SemanticNode, ancestorContext: String? = nil, ancestorRef: String? = nil, score: Int) {
        self.node = node
        self.ancestorContext = ancestorContext
        self.ancestorRef = ancestorRef
        self.score = score
    }
}

public struct FindResult: Sendable, Codable, Equatable {
    public let receipt: String
    public let matches: [FindMatch]
    public let coverage: String // "complete" | "loaded" | "partial"
    public let totalKnown: Int?
    public let cursor: String?
    public let compactText: String

    public init(
        receipt: String,
        matches: [FindMatch],
        coverage: String,
        totalKnown: Int? = nil,
        cursor: String? = nil,
        compactText: String
    ) {
        self.receipt = receipt
        self.matches = matches
        self.coverage = coverage
        self.totalKnown = totalKnown
        self.cursor = cursor
        self.compactText = compactText
    }
}

public struct ImagePayload: Sendable, Codable, Equatable {
    public let imageID: String
    public let sha256: String
    public let mimeType: String
    public let width: Int
    public let height: Int
    public let scale: Double
    public let cropOrigin: RectValue?
    public let dataBase64: String? // nil when deduplicated (sameImage == true)
    public let sameImage: Bool

    public init(
        imageID: String,
        sha256: String,
        mimeType: String,
        width: Int,
        height: Int,
        scale: Double = 1.0,
        cropOrigin: RectValue? = nil,
        dataBase64: String? = nil,
        sameImage: Bool = false
    ) {
        self.imageID = imageID
        self.sha256 = sha256
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.scale = scale
        self.cropOrigin = cropOrigin
        self.dataBase64 = dataBase64
        self.sameImage = sameImage
    }
}

// MARK: - Action Dispatch, Receipts & Interference

public enum ActionOutcome: String, Sendable, Codable {
    case verifiedEffect = "verified_effect"
    case dispatchedUnverified = "dispatched_unverified"
    case refusedBeforeDispatch = "refused_before_dispatch"
}

public enum DispatchTier: Int, Sendable, Codable, Comparable {
    case documentCommand = 0
    case accessibility = 1
    case pidQuartz = 2
    case controlledForeground = 3

    public static func < (lhs: DispatchTier, rhs: DispatchTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum InterferenceAssessment: String, Sendable, Codable {
    case noneObserved = "none_observed"
    case expectedForeground = "expected_foreground"
    case interferenceDetected = "interference_detected"
    case unknown
}

public struct StepOutcome: Sendable, Codable, Equatable {
    public let index: Int
    public let op: String
    public let outcome: ActionOutcome
    public let tier: DispatchTier?
    public let reason: String?
    public let cause: String?
    public let details: [String: JSONValue]?
    public let interference: InterferenceAssessment

    public init(
        index: Int,
        op: String,
        outcome: ActionOutcome,
        tier: DispatchTier? = nil,
        reason: String? = nil,
        cause: String? = nil, details: [String: JSONValue]? = nil,
        interference: InterferenceAssessment = .noneObserved
    ) {
        self.index = index
        self.op = op
        self.outcome = outcome
        self.tier = tier
        self.reason = reason
        self.cause = cause
        self.details = details
        self.interference = interference
    }
}

public struct ActionBatchReceipt: Sendable, Codable, Equatable {
    public let requestID: String
    public let targetHandle: String
    public let baseReceipt: String
    public let newReceipt: String?
    public let overallOutcome: ActionOutcome
    public let steps: [StepOutcome]
    public let skippedCount: Int
    public let deltaText: String?
    public let recommendedNext: String

    public init(
        requestID: String,
        targetHandle: String,
        baseReceipt: String,
        newReceipt: String? = nil,
        overallOutcome: ActionOutcome,
        steps: [StepOutcome],
        skippedCount: Int = 0,
        deltaText: String? = nil,
        recommendedNext: String = "none"
    ) {
        self.requestID = requestID
        self.targetHandle = targetHandle
        self.baseReceipt = baseReceipt
        self.newReceipt = newReceipt
        self.overallOutcome = overallOutcome
        self.steps = steps
        self.skippedCount = skippedCount
        self.deltaText = deltaText
        self.recommendedNext = recommendedNext
    }
}

// MARK: - App Routing Matrix Contracts

public enum DesktopIntent: String, Sendable, Codable, CaseIterable {
    case click
    case type
    case press
    case setValue = "set_value"
    case scroll
    case drag
    case menu
    case ax
    case selectText = "select_text"
    case hover
    case launch
    case observe
}

public struct AppRouteDecision: Sendable, Codable, Equatable {
    public let bundleID: String
    public let intent: DesktopIntent
    public let preferredTiers: [DispatchTier]
    public let preferSelectedText: Bool
    public let requiresExplicitSendApproval: Bool
    public let notes: String?

    public init(
        bundleID: String,
        intent: DesktopIntent,
        preferredTiers: [DispatchTier],
        preferSelectedText: Bool = false,
        requiresExplicitSendApproval: Bool = false,
        notes: String? = nil
    ) {
        self.bundleID = bundleID
        self.intent = intent
        self.preferredTiers = preferredTiers
        self.preferSelectedText = preferSelectedText
        self.requiresExplicitSendApproval = requiresExplicitSendApproval
        self.notes = notes
    }
}

// MARK: - VM & Remote Status Contracts

public enum VMLifecycleState: String, Sendable, Codable {
    case notConfigured = "not_configured"
    case stopped
    case starting
    case setupRequired = "setup_required"
    case ready
    case pausedInRAM = "paused_in_ram"
    case suspendedToDisk = "suspended_to_disk"
    case degraded
    case unavailable
    case unknown
}

public struct VMStatusSnapshot: Sendable, Codable, Equatable {
    public let id: String?
    public let state: VMLifecycleState
    public let guestSessionState: GUISessionState?
    public let transport: String?
    public let note: String?

    public init(
        id: String? = nil,
        state: VMLifecycleState,
        guestSessionState: GUISessionState? = nil,
        transport: String? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.state = state
        self.guestSessionState = guestSessionState
        self.transport = transport
        self.note = note
    }
}

public struct LockedUseStatus: Codable, Equatable, Sendable {
    public let installed: Bool
    public let enabled: Bool
    public let pluginRegistered: Bool
    public let pausedUntilManualUnlock: Bool
    public let guardianReady: Bool
    public let activeLeaseID: String?
    public let lastRelockReason: String?

    public init(
        installed: Bool = false,
        enabled: Bool = false,
        pluginRegistered: Bool = false,
        pausedUntilManualUnlock: Bool = false,
        guardianReady: Bool = false,
        activeLeaseID: String? = nil,
        lastRelockReason: String? = nil
    ) {
        self.installed = installed
        self.enabled = enabled
        self.pluginRegistered = pluginRegistered
        self.pausedUntilManualUnlock = pausedUntilManualUnlock
        self.guardianReady = guardianReady
        self.activeLeaseID = activeLeaseID
        self.lastRelockReason = lastRelockReason
    }
}

public struct SystemStatusReport: Sendable, Codable, Equatable {
    public let version: String
    public let sessionState: GUISessionState
    public let permissions: PermissionSnapshot
    public let allowForegroundDefault: Bool
    public let vm: VMStatusSnapshot
    public let activeSessions: Int
    public let lockedUse: LockedUseStatus?

    public init(
        version: String = MCLConstants.contractVersion,
        sessionState: GUISessionState,
        permissions: PermissionSnapshot,
        allowForegroundDefault: Bool = true,
        vm: VMStatusSnapshot = VMStatusSnapshot(state: .notConfigured),
        activeSessions: Int = 0,
        lockedUse: LockedUseStatus? = nil
    ) {
        self.version = version
        self.sessionState = sessionState
        self.permissions = permissions
        self.allowForegroundDefault = allowForegroundDefault
        self.vm = vm
        self.activeSessions = activeSessions
        self.lockedUse = lockedUse
    }
}

// MARK: - Browser Ledger & Auth Contracts

public enum TabProvenance: String, Sendable, Codable {
    case created
    case createdPopup = "created-popup"
    case borrowed
    case untouchedInitial = "untouched-initial"
    case unowned
}

public struct BrowserTabSummary: Sendable, Codable, Equatable {
    public let handle: String
    public let provenance: TabProvenance
    public let title: String
    public let url: String
    public let selected: Bool
    public let groupTitle: String?

    public init(
        handle: String,
        provenance: TabProvenance,
        title: String,
        url: String,
        selected: Bool = false,
        groupTitle: String? = nil
    ) {
        self.handle = handle
        self.provenance = provenance
        self.title = title
        self.url = url
        self.selected = selected
        self.groupTitle = groupTitle
    }
}

// MARK: - Cross-Module Service Protocols

public protocol SemanticProjectorProtocol: Sendable {
    func project(
        snapshot: SemanticSnapshot,
        clientID: String,
        sinceReceipt: String?,
        budget: ProjectionBudget
    ) async -> ProjectedView

    func find(
        snapshot: SemanticSnapshot,
        query: FindQuery
    ) async -> FindResult

    func deduplicateImage(
        clientID: String,
        targetHandle: String,
        payload: ImagePayload,
        force: Bool
    ) async -> ImagePayload
}

public protocol AppRouterProtocol: Sendable {
    func route(bundleID: String, intent: DesktopIntent) -> AppRouteDecision
    func isProtectedSurface(bundleID: String, role: String?, subrole: String?, windowTitle: String?) -> Bool
    func supportedBundleIDs() -> [String]
}

public protocol MCPToolExecutorProtocol: Sendable {
    func listTools(context: SessionContext) async -> [MCPToolDefinition]
    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult
}

public protocol DesktopObserverProtocol: Sendable {
    func currentStatus() async -> SystemStatusReport
    func listWindows(appBundleID: String?, all: Bool) async throws -> [WindowDescriptor]
    func observeWindow(
        windowHandle: String,
        surface: String,
        sinceReceipt: String?,
        find: FindQuery?,
        includeImage: Bool,
        crop: RectValue?,
        maxEdge: Int?,
        context: SessionContext
    ) async throws -> MCPCallResult
}

public protocol DesktopInputProtocol: Sendable {
    func executeAct(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult
    func executeManage(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult
    func executeVerifyState(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult
    func executeWaitForUser(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult
}

public protocol BrowserEngineProtocol: Sendable {
    func handleBrowserTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult
    func closeSession(clientID: String, explicit: Bool) async -> MCPCallResult
}

public protocol VMSupervisorProtocol: Sendable {
    func listVMs() async -> [VMStatusSnapshot]
    func status(id: String) async -> VMStatusSnapshot
    func start(id: String) async throws -> VMStatusSnapshot
    func stop(id: String, mode: String) async throws -> VMStatusSnapshot
}
