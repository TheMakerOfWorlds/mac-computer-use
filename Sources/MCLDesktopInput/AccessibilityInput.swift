import ApplicationServices
import Foundation
import MCLContracts

struct TextSplice {
    let expected: String, caret: NSRange
    static func validate(_ range: NSRange, in source: String) throws {
        guard source.utf16.count <= 1_048_576, range.location >= 0, range.length >= 0,
            range.location <= source.utf16.count, range.length <= source.utf16.count - range.location,
            Range(range, in: source) != nil
        else { throw failure(.staleRef) }
        let utf16 = source as NSString
        for offset in [range.location, NSMaxRange(range)] where offset < utf16.length {
            guard utf16.rangeOfComposedCharacterSequence(at: offset).location == offset else {
                throw failure(.staleRef)
            }
        }
    }

    init(source: String, range: NSRange, insertion: String) throws {
        try Self.validate(range, in: source)
        guard insertion.utf16.count <= 1_048_576 - (source.utf16.count - range.length) else {
            throw failure(.unsupported)
        }
        expected = (source as NSString).replacingCharacters(in: range, with: insertion)
        caret = NSRange(location: range.location + insertion.utf16.count, length: 0)
    }

    static func edit(source: String, selected: NSRange, replaceAll: Bool, insertion: String) throws -> TextSplice {
        if replaceAll { try validate(selected, in: source) }
        return try TextSplice(
            source: source, range: replaceAll ? NSRange(location: 0, length: source.utf16.count) : selected,
            insertion: insertion)
    }

    static func selection(source: String, fields: InputArguments) throws -> NSRange {
        let text = source as NSString
        let needle = try fields.string("text", max: 1_048_576)
        let prefix = fields["prefix"]?.stringValue ?? ""
        let pattern = prefix + needle + (fields["suffix"]?.stringValue ?? "")
        let prefixLength = prefix.utf16.count, length = needle.utf16.count
        var hit: NSRange?
        var start = 0
        while start < text.length {
            let found = text.range(
                of: pattern, options: .literal, range: NSRange(location: start, length: text.length - start))
            if found.location == NSNotFound { break }
            guard hit == nil else { throw failure(.ambiguousTarget) }
            hit = NSRange(location: found.location + prefixLength, length: length)
            start = found.location + 1
        }
        guard let hit else { throw failure(.staleRef) }
        try validate(hit, in: source)
        switch fields["edge"]?.stringValue {
        case "before": return .init(location: hit.location, length: 0)
        case "after": return .init(location: NSMaxRange(hit), length: 0)
        default: return hit
        }
    }
}

@MainActor func settledInput(
    _ fence: InputFence, clock: InputClock = .init(), timeout: Double = 0.10, maxAttempts: Int? = nil,
    matches: () throws -> Bool
) async throws -> Bool {
    let deadline = clock.now() + timeout
    let attempts = maxAttempts ?? max(1, Int(ceil(timeout / 0.02)))
    for attempt in 0...attempts {
        try fence.check()
        if attempt > 0 && clock.now() > deadline { break }
        if try matches() { try fence.check(); return true }
        let remaining = deadline - clock.now()
        if attempt == attempts || remaining <= 0 { break }
        try await clock.sleep(min(0.02, remaining))
    }
    return false
}

enum TextWriteRoute {
    case selectedText, plainValue

    static func choose(
        selectedSettable: Bool, wholeSelection: Bool, replaceAll: Bool, plainValueAvailable: Bool, notes: Bool
    ) -> Self? {
        if selectedSettable && (!replaceAll || wholeSelection) { return .selectedText }
        return plainValueAvailable && !notes ? .plainValue : nil
    }

    func plan(
        check: @escaping PreparedInput.Check, splice: TextSplice, insertion: String, clock: InputClock = .init(),
        write: @escaping @MainActor @Sendable (TextWriteRoute, String) throws -> Void,
        readback: @escaping @MainActor @Sendable () throws -> (String?, NSRange?)
    ) -> PreparedInput {
        PreparedInput(check: check) { fence in
            try write(self, self == .selectedText ? insertion : splice.expected)
            return try await InputEffect(
                settledInput(fence, clock: clock) {
                    let (observed, caret) = try readback()
                    return observed?.utf16.elementsEqual(splice.expected.utf16) == true && caret == splice.caret
                })
        }
    }
}

@MainActor func advertisedAction(
    check: @escaping PreparedInput.Check,
    enabled: @escaping @MainActor @Sendable () -> Bool,
    advertised: @escaping @MainActor @Sendable () throws -> Bool,
    perform: @escaping @MainActor @Sendable () throws -> Void,
    settleTimeout: Double = 0.10,
    settleAttempts: Int = 5,
    witness: @escaping @MainActor @Sendable () throws -> Bool
) throws -> PreparedInput? {
    guard try advertised() else { return nil }
    let gate: PreparedInput.Check = {
        try check()
        guard enabled(), try advertised() else { throw failure(.staleRef) }
    }
    return PreparedInput(check: gate) { fence in
        try perform()
        return try await InputEffect(settledInput(fence, timeout: settleTimeout, maxAttempts: settleAttempts, matches: witness))
    }
}

extension LiveMacOSInputDriver {
    func selectedRange(_ node: AXUIElement) -> NSRange? {
        guard let raw = read(node, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }
    func boundedText(_ node: AXUIElement) throws -> String {
        guard let count = read(node, kAXNumberOfCharactersAttribute) as? Int, (0...1_048_576).contains(count),
            let text = read(node, kAXValueAttribute) as? String, text.utf16.count == count
        else { throw failure(.windowTargetUnverified) }
        return text
    }
    func scalar(_ raw: CFTypeRef?) -> JSONValue? {
        if let string = raw as? String { return .string(string) }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return CFNumberIsFloatType(number) ? .double(number.doubleValue) : .int(number.int64Value)
        }
        return nil
    }
    func native(_ value: JSONValue) throws -> CFTypeRef {
        switch value {
        case .string(let text): return text as CFString
        case .int(let num): return NSNumber(value: num)
        case .double(let num): return NSNumber(value: num)
        case .bool(let flag): return NSNumber(value: flag)
        default: throw failure(.invalidRequest)
        }
    }
    func axPlan(_ action: InputAction, observed: NativeInputObservation, check: @escaping PreparedInput.Check) throws
        -> PreparedInput?
    {
        let node: AXUIElement
        if action.intent == .menu {
            node = try resolveMenuPath(action, observed: observed)
        } else {
            node = action.targetTextRef.flatMap { observed.elements[$0] } ?? observed.responder
        }
        switch action.intent {
        case .type, .selectText:
            guard isTextEntryElement(node) else { return nil }
            guard let source = try? boundedText(node), let selected = selectedRange(node) else { return nil }
            let sameText: PreparedInput.Check = {
                try check()
                guard try self.boundedText(node).utf16.elementsEqual(source.utf16) else { throw failure(.staleRef) }
            }
            if action.intent == .selectText {
                guard try canSet(node, kAXSelectedTextRangeAttribute) else { return nil }
                let range = try TextSplice.selection(source: source, fields: action.fields)
                return PreparedInput(check: sameText) { fence in
                    var nativeRange = CFRange(location: range.location, length: range.length)
                    guard let value = AXValueCreate(.cfRange, &nativeRange) else { throw failure(.internalError) }
                    try self.write(node, kAXSelectedTextRangeAttribute, value)
                    return try await InputEffect(
                        settledInput(fence) {
                            try sameText()
                            let matches = self.selectedRange(node) == range
                            try check()
                            return matches
                        })
                }
            }
            let replacement = try action.fields.string("text", empty: true, max: 1_048_576)
            let replaceAll = action.fields["mode"]?.stringValue == "replace"
            let wholeSelection = selected == NSRange(location: 0, length: source.utf16.count)
            let splice = try TextSplice.edit(
                source: source, selected: selected, replaceAll: replaceAll, insertion: replacement)
            let useSelection = try canSet(node, kAXSelectedTextAttribute)
            let pre: PreparedInput.Check = {
                try sameText()
                guard self.selectedRange(node) == selected else { throw failure(.staleRef) }
            }
            if !replaceAll && replacement.isEmpty {
                return PreparedInput(check: pre) { _ in InputEffect(true, reason: "no_change") }
            }
            var plain = false
            if !useSelection || (replaceAll && !wholeSelection) {
                plain = try canSet(node, kAXValueAttribute)
            }
            guard
                let route = TextWriteRoute.choose(
                    selectedSettable: useSelection, wholeSelection: wholeSelection, replaceAll: replaceAll,
                    plainValueAvailable: plain, notes: false)
            else { return nil }
            let basePlan = route.plan(check: pre, splice: splice, insertion: replacement) { route, text in
                try self.write(
                    node, route == .selectedText ? kAXSelectedTextAttribute : kAXValueAttribute, text as CFString)
            } readback: {
                try check()
                let result = (try? self.boundedText(node), self.selectedRange(node))
                try check()
                return result
            }
            let pid = observed.descriptor.process.pid
            if action.ref != nil {
                return PreparedInput(check: basePlan.check) { fence in
                    if !self.isFocused(node, pid: pid) {
                        guard (try? self.canSet(node, kAXFocusedAttribute)) == true else {
                            return InputEffect(false, reason: "focus_elsewhere")
                        }
                        do {
                            try self.write(node, kAXFocusedAttribute, NSNumber(value: true))
                        } catch {
                            return InputEffect(false, reason: "focus_elsewhere")
                        }
                        guard try await settledInput(fence, matches: { self.isFocused(node, pid: pid) }) else {
                            return InputEffect(false, reason: "focus_elsewhere")
                        }
                    }
                    return try await basePlan.write(fence)
                }
            }
            if action.expectedFocusRef != nil {
                return PreparedInput(check: basePlan.check) { fence in
                    guard self.isFocused(node, pid: pid) else {
                        return InputEffect(false, reason: "focus_elsewhere")
                    }
                    return try await basePlan.write(fence)
                }
            }
            return basePlan
        case .setValue:
            guard let value = action.fields["value"],
                try canSet(node, kAXValueAttribute)
            else { return nil }
            return PreparedInput(check: check) { _ in
                try self.write(node, kAXValueAttribute, self.native(value))
                try check()
                let matched = value.matchesInputScalar(self.scalar(self.read(node, kAXValueAttribute)))
                return InputEffect(matched, reason: matched ? nil : (self.isTextEntryElement(node) ? "value_unchanged" : nil))
            }
        case .click, .menu, .ax:
            guard action.ref != nil || action.intent == .menu else { return nil }
            if action.intent == .click,
                (action.fields["button"]?.stringValue ?? "left") != "left"
                    || (action.fields["count"]?.intValue ?? 1) != 1
            {
                return nil
            }
            if action.intent == .click, let ref = action.ref, let targetNode = observed.elements[ref],
               isTextEntryElement(targetNode)
            {
                let pid = observed.descriptor.process.pid
                return PreparedInput(check: check) { fence in
                    if self.isFocused(targetNode, pid: pid) {
                        return InputEffect(true)
                    }
                    if (try? self.canSet(targetNode, kAXFocusedAttribute)) == true {
                        do {
                            try self.write(targetNode, kAXFocusedAttribute, NSNumber(value: true))
                            if try await settledInput(fence, matches: { self.isFocused(targetNode, pid: pid) }) {
                                return InputEffect(true)
                            }
                        } catch {}
                    }
                    return InputEffect(false, reason: "focus_elsewhere")
                }
            }
            if action.intent == .menu, read(node, kAXRoleAttribute) as? String != "AXMenuItem" {
                throw failure(.staleRef)
            }
            let name = action.fields["name"]?.stringValue ?? kAXPressAction
            return try advertisedAction(
                check: check, enabled: { self.read(node, kAXEnabledAttribute) as? Bool == true },
                advertised: { try self.advertises(node, name) },
                perform: {
                if action.intent == .menu, try self.resolveMenuPath(action, observed: observed) != node { throw failure(.staleRef, "menu_item_changed") }
                guard AXUIElementPerformAction(node, name as CFString) == .success else {
                    throw failure(.outcomeUnknown)
                }
                }
            ) {
                try check()
                return observed.witness(action)
            }
        default: return nil
        }
    }
}
