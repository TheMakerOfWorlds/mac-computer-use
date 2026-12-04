import Foundation
import MCLContracts

public struct InputAction: Sendable {
    public let intent: DesktopIntent
    public let fields: InputArguments
    public var expectedFocusRef: String?
    public init(intent: DesktopIntent, fields: InputArguments, expectedFocusRef: String? = nil) {
        self.intent = intent
        self.fields = fields
        self.expectedFocusRef = expectedFocusRef
    }
    var ref: String? {
        fields["ref"]?.stringValue ?? fields["at"].flatMap(Self.pointRef)
    }
    var targetTextRef: String? {
        ref ?? expectedFocusRef
    }
    static func pointRef(_ value: JSONValue) -> String? { DesktopPointToken.numericString(value) == nil ? value.stringValue : nil }
    public var pointTokens: [JSONValue] { [fields["at"], fields["from"]].compactMap { $0 } + (fields["points"]?.arrayValue ?? []) + [fields["to"]].compactMap { $0 } }
    public var references: [String] { [fields["ref"]?.stringValue, expectedFocusRef].compactMap { $0 } + pointTokens.compactMap(Self.pointRef) }
}

public struct InputBinding: Sendable {
    public let target: InputTarget
    public let receipt: String
    public let complete: Bool
    public init(target: InputTarget, receipt: String, complete: Bool = true) {
        self.target = target
        self.receipt = receipt
        self.complete = complete
    }
}

public struct InputEffect: Sendable {
    public let verified: Bool
    public let reason: String?
    public let interference: InterferenceAssessment
    public init(_ verified: Bool, reason: String? = nil, interference: InterferenceAssessment = .unknown) {
        self.verified = verified
        self.reason = reason
        self.interference = interference
    }
}

public struct PreparedInput: Sendable {
    public typealias Check = @MainActor @Sendable () throws -> Void
    public typealias Write = @MainActor @Sendable (InputFence) async throws -> InputEffect
    let check: Check, write: Write
    public init(check: @escaping Check, write: @escaping Write) {
        self.check = check
        self.write = write
    }

    @MainActor func dispatch(_ fence: InputFence, index: Int, op: String, tier: DispatchTier) async -> StepOutcome {
        let deadline = ContinuousClock.now + .seconds(10)
        let bounded = InputFence {
            try fence.check()
            guard ContinuousClock.now < deadline else { throw failure(.timeout) }
        }
        do {
            try check()
            try bounded.check()
        } catch {
            return .init(index: index, op: op, outcome: .refusedBeforeDispatch, reason: inputReason(error), cause: inputCause(error), details: (error as? MCLError)?.details)
        }
        do {
            let effect = try await write(bounded)
            try bounded.check()
            return .init(
                index: index, op: op,
                outcome: effect.verified && effect.interference != .interferenceDetected
                    ? .verifiedEffect : .dispatchedUnverified,
                tier: tier, reason: effect.reason, interference: effect.interference)
        } catch {
            let reason = inputReason(error)
            return .init(
                index: index, op: op, outcome: .dispatchedUnverified, tier: tier, reason: reason, cause: inputCause(error), details: (error as? MCLError)?.details,
                interference: reason == "human_intervention" ? .interferenceDetected : .unknown)
        }
    }
}

func inputCause(_ error: any Error) -> String? {
    guard let error = error as? MCLError, error.message != inputReason(error) else { return nil }
    return error.message
}

func inputReason(_ error: any Error) -> String {
    if error is CancellationError { return MCLErrorCode.cancelled.rawValue }
    if let error = error as? MCLError {
        return error.message == "human_intervention" ? error.message : error.code.rawValue
    }
    return MCLErrorCode.internalError.rawValue
}

public enum VerificationSample: Equatable, Sendable {
    case satisfied(String)
    case unsatisfied, unknown
}

@MainActor public protocol DesktopInputDriverProtocol: Sendable {
    func sessionCheck(context: SessionContext) throws
    func resolve(receipt: String, context: SessionContext) throws -> InputBinding
    func resolve(window: String, context: SessionContext) throws -> InputBinding
    func resolve(window: String, steps: [InputAction], context: SessionContext) async throws -> InputBinding
    func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws
    func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext) throws
        -> PreparedInput?
    func approvedSensitiveAction(_ action: InputAction, binding: InputBinding, context: SessionContext) -> Bool
    func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget
    func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue
    func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws -> PreparedInput
    func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample
    func signal(until: InputArguments, context: SessionContext) -> Bool?
    func isTextEntryRef(_ ref: String, binding: InputBinding, context: SessionContext) -> Bool
}

extension DesktopInputDriverProtocol {
    public func approvedSensitiveAction(_ action: InputAction, binding: InputBinding, context: SessionContext) -> Bool {
        true
    }
    public func resolve(window: String, context: SessionContext) throws -> InputBinding { throw failure(.staleRef) }
    public func resolve(window: String, steps: [InputAction], context: SessionContext) async throws -> InputBinding { try resolve(window: window, context: context) }
    public func isTextEntryRef(_ ref: String, binding: InputBinding, context: SessionContext) -> Bool { false }
}

extension Dictionary where Key == String, Value == JSONValue {
    func keysOnly(_ keys: String...) throws {
        guard Set(self.keys).isSubset(of: keys) else { throw failure(.invalidRequest) }
    }
    func string(_ key: String, empty: Bool = false, max: Int = 1024) throws -> String {
        guard case .string(let value) = self[key], empty || !value.isEmpty, value.utf16.count <= max else {
            throw failure(.invalidRequest)
        }
        return value
    }
    func integer(_ key: String, range: ClosedRange<Int>, default fallback: Int) throws -> Int {
        guard let value = self[key] else { return fallback }
        guard case .int(let raw) = value, let integer = Int(exactly: raw), range.contains(integer) else {
            throw failure(.invalidRequest)
        }
        return integer
    }
    func choice(_ key: String, _ choices: [String], default fallback: String? = nil) throws -> String {
        let candidate = self[key] == nil ? fallback : try string(key)
        guard let candidate, choices.contains(candidate) else { throw failure(.invalidRequest) }
        return candidate
    }
    func point(_ key: String) throws {
        guard let value = self[key], DesktopPointToken.isPointShape(value) || value.stringValue != nil else {
            throw failure(.invalidRequest)
        }
    }
}

extension InputAction {
    public init(_ value: JSONValue) throws {
        guard let raw = value.objectValue else { throw failure(.invalidRequest) }
        let args = try DesktopArgumentNormalizer.normalizeStep(.object(raw)).objectValue ?? [:]
        guard let op = DesktopIntent(rawValue: try args.string("op")) else {
            throw failure(.invalidRequest)
        }
        switch op {
        case .click:
            try args.keysOnly("op", "at", "button", "count")
            try args.point("at")
            _ = try args.choice("button", ["left", "middle", "right"], default: "left")
            _ = try args.integer("count", range: 1...3, default: 1)
        case .type:
            try args.keysOnly("op", "ref", "text", "mode")
            _ = try args.string("text", empty: true, max: 1_048_576)
            _ = try args.choice("mode", ["insert", "replace"], default: "insert")
        case .press:
            try args.keysOnly("op", "chord")
            _ = try args.string("chord", max: 64)
        case .setValue:
            try args.keysOnly("op", "ref", "value")
            _ = try args.string("ref")
            guard args["value"]?.isScalar == true else { throw failure(.invalidRequest) }
        case .scroll:
            try args.keysOnly("op", "at", "dir", "ticks")
            try args.point("at")
            _ = try args.choice("dir", ["up", "down", "left", "right"])
            _ = try args.integer("ticks", range: 1...100, default: 3)
        case .drag:
            try args.keysOnly("op", "from", "to", "points")
            try args.point("from")
            try args.point("to")
            if let list = args["points"] {
                guard let points = list.arrayValue, points.count <= 32 else { throw failure(.invalidRequest) }
                for point in points { try ["point": point].point("point") }
            }
        case .menu:
            try args.keysOnly("op", "path")
            guard let path = args["path"]?.arrayValue, (1...8).contains(path.count),
                path.allSatisfy({ $0.stringValue?.isEmpty == false })
            else { throw failure(.invalidRequest) }
        case .ax:
            try args.keysOnly("op", "ref", "name")
            _ = try args.string("ref")
            _ = try args.string("name")
        case .selectText:
            try args.keysOnly("op", "ref", "text", "prefix", "suffix", "edge")
            _ = try args.string("ref")
            _ = try args.string("text", max: 1_048_576)
            for field in ["prefix", "suffix"] where args[field] != nil { _ = try args.string(field, empty: true) }
            _ = try args.choice("edge", ["select", "before", "after"], default: "select")
        case .hover:
            try args.keysOnly("op", "at")
            try args.point("at")
        case .launch, .observe: throw failure(.invalidRequest)
        }
        if args["ref"] != nil { _ = try args.string("ref") }
        self.init(intent: op, fields: args)
    }
}

extension JSONValue {
    func matchesInputScalar(_ other: JSONValue?) -> Bool {
        if case .string(let expected) = self { return other?.stringValue?.utf16.elementsEqual(expected.utf16) == true }
        return self == other
    }

    var isScalar: Bool {
        switch self {
        case .string(let value): value.utf16.count <= 1_048_576
        case .bool, .int: true
        case .double(let number): number.isFinite
        default: false
        }
    }
}
