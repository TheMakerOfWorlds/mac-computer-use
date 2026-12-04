import AppKit
import MCLContracts

enum QuartzChord {
    static let keys: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20,
        "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30,
        "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
        "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "left": 123, "right": 124, "down": 125, "up": 126, "return": 36, "enter": 36, "keypadenter": 76,
        "esc": 53, "escape": 53, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "forwarddelete": 117,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "f1": 122, "f2": 120, "f3": 99, "f4": 118,
        "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]
    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "meta": .maskCommand, "ctrl": .maskControl,
        "control": .maskControl, "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate,
        "shift": .maskShift,
    ]
    static let shifted = Dictionary(uniqueKeysWithValues: zip("~!@#$%^&*()_+{}|:\"<>?", "`1234567890-=[]\\;',./"))

    static func parse(_ chord: String) -> (CGKeyCode, CGEventFlags)? {
        var parts = chord.lowercased().components(separatedBy: "+")
        if chord == "+" || chord.hasSuffix("++") { parts.removeLast(); parts[parts.count - 1] = "+" }
        guard let last = parts.popLast() else { return nil }
        var flags = CGEventFlags()
        for part in parts {
            guard let flag = modifiers[part], !flags.contains(flag) else { return nil }
            flags.insert(flag)
        }
        if let code = keys[last] { return (code, flags) }
        guard last.count == 1, let character = last.first, let base = shifted[character], let code = keys[String(base)]
        else { return nil }
        flags.insert(.maskShift)
        return (code, flags)
    }

    static func events<Event>(_ chord: String, make: (CGKeyCode, Bool, CGEventFlags) -> Event?) -> [Event]? {
        guard let (code, flags) = parse(chord),
            let down = make(code, true, flags), let up = make(code, false, flags)
        else { return nil }
        return [down, up]
    }

    @MainActor static func post<Event>(
        _ events: [Event], keyPair: Bool, gate: () throws -> Void,
        send: (Event) -> Void
    ) throws {
        if keyPair && events.count != 2 { throw failure(.internalError) }
        for event in events { try gate(); send(event) }
    }
}

extension LiveMacOSInputDriver {
    static func postTarget(for tier: DispatchTier, pid: pid_t) -> EventPostTarget {
        tier == .controlledForeground ? .hidTap : .pid(pid)
    }

    func postEvents(
        _ events: [CGEvent], tier: DispatchTier, pid: pid_t, keyPair: Bool,
        gate: () throws -> Void
    ) throws {
        let target = Self.postTarget(for: tier, pid: pid)
        try QuartzChord.post(events, keyPair: keyPair, gate: gate) { event in
            self.eventPoster(event, target)
        }
    }

    static func postStroke(_ events: [CGEvent], gate: (CGEvent) throws -> Void, send: (CGEvent) -> Void,
        pause: () async throws -> Void, canRelease: () -> Bool) async throws {
        guard events.first?.type == .leftMouseDown, let up = events.last, up.type == .leftMouseUp else { throw failure(.internalError) }
        var heldAt: CGPoint?
        defer { if let heldAt, canRelease() { up.location = heldAt; send(up) } }
        for event in events {
            if event.type == .leftMouseDragged { try await pause() }
            try gate(event)
            send(event)
            heldAt = event.type == .leftMouseUp ? nil : event.location
        }
    }

    static func smoothDragPoints(_ vertices: [CGPoint]) -> [CGPoint] {
        guard vertices.count >= 2 else { return vertices }
        let distances = zip(vertices, vertices.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        let spacing = max(4, distances.reduce(0, +) / CGFloat(512 - vertices.count))
        var result = [vertices[0]]
        for (index, pair) in zip(vertices, vertices.dropFirst()).enumerated() {
            let start = pair.0, end = pair.1
            let steps = max(1, Int(ceil(distances[index] / spacing)))
            for sample in 1..<steps {
                let progress = CGFloat(sample) / CGFloat(steps)
                result.append(CGPoint(
                    x: start.x + (end.x - start.x) * progress,
                    y: start.y + (end.y - start.y) * progress))
            }
            result.append(end)
        }
        return result
    }

    private func unicodeEvents(_ text: String) -> [CGEvent]? {
        let units = Array(text.utf16)
        guard units.count <= 1_048_576 else { return nil }
        var events: [CGEvent] = []
        var printable: [UniChar] = []
        func flush() -> Bool {
            guard !printable.isEmpty else { return true }
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { return false }
                event.flags = []
                printable.withUnsafeBufferPointer { buffer in
                    event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                }
                events.append(event)
            }
            printable.removeAll(keepingCapacity: true)
            return true
        }
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit == 10 || unit == 13 {
                guard flush(), let pair = QuartzChord.events("return", make: { code, down, flags in
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                    event?.flags = flags
                    return event
                }) else { return nil }
                events += pair
                if unit == 13, index + 1 < units.count, units[index + 1] == 10 { index += 1 }
            } else if unit == 9 {
                guard flush(), let pair = QuartzChord.events("tab", make: { code, down, flags in
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                    event?.flags = flags
                    return event
                }) else { return nil }
                events += pair
            } else {
                guard !(unit < 0x20 || (0x7F...0x9F).contains(unit)) else { return nil }
                printable.append(unit)
                if printable.count == 20, !flush() { return nil }
            }
            index += 1
        }
        return flush() ? events : nil
    }

    private func keyEvents(_ chord: String) -> [CGEvent]? {
        QuartzChord.events(chord) { code, down, flags in
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            return event
        }
    }

    private func elementCenter(_ element: AXUIElement) -> CGPoint? {
        guard let rawPosition = read(element, kAXPositionAttribute), let rawSize = read(element, kAXSizeAttribute),
            CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID()
        else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        guard AXValueGetType(rawPosition as! AXValue) == .cgPoint,
            AXValueGetType(rawSize as! AXValue) == .cgSize,
            AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
            AXValueGetValue(rawSize as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
        else { return nil }
        return CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
    }

    private func isKeyWindow(_ observed: NativeInputObservation, pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid &&
            element(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute) == observed.window
    }

    private static func textValue(for value: JSONValue) -> String? {
        switch value {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .double(let d) where d.isFinite: return String(d)
        default: return nil
        }
    }

    private func ensureForegroundFocus(_ element: AXUIElement, observed: NativeInputObservation, fence: InputFence, pid: pid_t) async throws -> Bool {
        if isFocused(element, pid: pid) { return true }
        if (try? canSet(element, kAXFocusedAttribute)) == true {
            do {
                try write(element, kAXFocusedAttribute, NSNumber(value: true))
                if try await settledInput(fence, timeout: 0.15, maxAttempts: 8, matches: { self.isFocused(element, pid: pid) }) {
                    return true
                }
            } catch {}
        }
        if let center = elementCenter(element),
            let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: center, mouseButton: .left),
            let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: center, mouseButton: .left)
        {
            try checkHit(center, observed: observed, expected: element)
            try fence.check(); self.eventPoster(down, .hidTap); try fence.check(); self.eventPoster(up, .hidTap)
            return try await settledInput(fence, timeout: 0.5, maxAttempts: 25, matches: { self.isFocused(element, pid: pid) })
        }
        return false
    }

    private func foregroundTarget(_ observed: NativeInputObservation, action: InputAction, fence: InputFence, pid: pid_t) async throws -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid),
            app.activate() else {
            throw failure(.outcomeUnknown)
        }
        if read(observed.window, kAXMinimizedAttribute) as? Bool == true, try canSet(observed.window, kAXMinimizedAttribute) {
            try write(observed.window, kAXMinimizedAttribute, NSNumber(value: false))
        }
        _ = AXUIElementPerformAction(observed.window, kAXRaiseAction as CFString)
        if try canSet(observed.window, kAXMainAttribute) {
            try write(observed.window, kAXMainAttribute, NSNumber(value: true))
        }
        guard try await settledInput(fence, timeout: 0.5, maxAttempts: 25, matches: {
            self.isKeyWindow(observed, pid: pid)
        }) else { throw failure(.wrongWindowFocused) }
        if (action.intent == .type || action.intent == .setValue), let ref = action.ref, let element = observed.elements[ref] {
            return try await ensureForegroundFocus(element, observed: observed, fence: fence, pid: pid)
        }
        if action.intent == .type, action.ref == nil, let expectedRef = action.expectedFocusRef, let element = observed.elements[expectedRef] {
            return isFocused(element, pid: pid)
        }
        return true
    }

    func eventPlan(
        _ action: InputAction, observed: NativeInputObservation, tier: DispatchTier,
        context: SessionContext, check: @escaping PreparedInput.Check
    ) throws -> PreparedInput? {
        let desc = observed.descriptor
        let pid = desc.process.pid
        let foreground = tier == .controlledForeground
        guard CGPreflightPostEventAccess() else { throw failure(.permissionDenied) }
        var events: [CGEvent] = []
        var points: [CGPoint] = []
        var pointTokens: [JSONValue] = []
        switch action.intent {
        case .press:
            guard let chord = action.fields["chord"]?.stringValue, let pair = keyEvents(chord) else { return nil }
            events = pair
        case .type where foreground:
            guard let text = action.fields["text"]?.stringValue, let typed = unicodeEvents(text) else { return nil }
            if action.fields["mode"]?.stringValue == "replace" {
                guard let selectAll = keyEvents("cmd+a"), let delete = keyEvents("delete") else { return nil }
                events += selectAll + delete
            }
            events += typed
        case .setValue where foreground:
            guard let ref = action.ref, let targetElement = observed.elements[ref],
                isTextEntryElement(targetElement),
                let value = action.fields["value"],
                let text = Self.textValue(for: value),
                let selectAll = keyEvents("cmd+a"), let delete = keyEvents("delete"),
                let typed = unicodeEvents(text)
            else { return nil }
            events = selectAll + delete + typed
        case .click, .scroll:
            guard let at = action.fields["at"], let location = observed.point(at) else { return nil }
            points = [location]
            if action.intent == .scroll {
                let dir = action.fields["dir"]?.stringValue
                let ticks = Int32(action.fields["ticks"]?.intValue ?? 3)
                let vertical = dir == "up" ? ticks : dir == "down" ? -ticks : 0
                let horizontal = dir == "left" ? ticks : dir == "right" ? -ticks : 0
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                          wheel1: vertical, wheel2: horizontal, wheel3: 0) else { return nil }
                event.location = location
                events = [event]
            } else {
                let button: CGMouseButton
                let types: [CGEventType]
                switch action.fields["button"]?.stringValue {
                case "right": button = .right; types = [.rightMouseDown, .rightMouseUp]
                case "middle": button = .center; types = [.otherMouseDown, .otherMouseUp]
                default: button = .left; types = [.leftMouseDown, .leftMouseUp]
                }
                for count in 1...(action.fields["count"]?.intValue ?? 1) {
                    for type in types {
                        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: button)
                        else { return nil }
                        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                        events.append(event)
                    }
                }
            }
        case .drag:
            guard let from = action.fields["from"], let to = action.fields["to"],
                let start = observed.point(from), let end = observed.point(to),
                let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left),
                let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)
            else { return nil }
            let middle = action.fields["points"]?.arrayValue ?? []
            let tokens = [from] + middle + [to]
            let vertices = tokens.compactMap(observed.point)
            guard vertices.count == tokens.count else { return nil }
            let path = Self.smoothDragPoints(vertices)
            let moves = path.dropFirst().compactMap {
                CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: $0, mouseButton: .left)
            }
            guard moves.count == path.count - 1 else { return nil }
            pointTokens = tokens
            points = vertices
            events = [down] + moves + [up]
        case .hover:
            guard let at = action.fields["at"], let location = observed.point(at),
                let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: location, mouseButton: .left)
            else { return nil }
            points = [location]
            events = [event]
        default: return nil
        }
        if !foreground {
            for event in events where action.intent == .click || action.intent == .scroll || action.intent == .drag {
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(desc.windowID))
                event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(desc.windowID))
            }
        }
        let eventList = events
        let originalPoints = points
        let originalTokens = pointTokens.isEmpty ? (action.intent == .drag ? [] : [action.fields["at"]].compactMap { $0 }) : pointTokens
        let initialText = (action.intent == .type || action.intent == .setValue)
            ? action.targetTextRef.flatMap { observed.elements[$0] }.flatMap { read($0, kAXValueAttribute) as? String }
            : nil
        let gate: PreparedInput.Check = {
            try check()
            guard CGPreflightPostEventAccess() else { throw failure(.permissionDenied) }
            if action.intent == .drag {
                guard originalTokens.count >= 2, originalTokens.count == (action.fields["points"]?.arrayValue?.count ?? 0) + 2 else {
                    throw failure(.staleRef, "point_out_of_bounds")
                }
                for (token, original) in zip(originalTokens, originalPoints) {
                    guard observed.point(token) == original else {
                        throw failure(.staleRef, "point_out_of_bounds")
                    }
                }
            } else {
                for point in originalPoints {
                    guard let token = action.fields["at"], observed.point(token) == point else { throw failure(.staleRef, "point_out_of_bounds") }
                }
            }
            for point in originalPoints {
                if !foreground || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    try self.checkHit(point, observed: observed, expected: action.ref.flatMap { observed.elements[$0] })
                }
            }
        }
        return PreparedInput(check: gate) { fence in
            let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if foreground {
                let focusReady = try await self.foregroundTarget(observed, action: action, fence: fence, pid: pid)
                try fence.check()
                try self.sessionCheck(context: context)
                if !focusReady {
                    return InputEffect(false, reason: "focus_elsewhere", interference: .expectedForeground)
                }
            } else {
                try gate()
            }
            let preTypeText: String? = if foreground && action.intent == .type {
                initialText ?? (action.targetTextRef.flatMap { observed.elements[$0] }
                    ?? self.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute))
                    .flatMap { self.read($0, kAXValueAttribute) as? String }
            } else {
                initialText
            }
            var dispatchedAny = false
            let eventGate = {
                try fence.check()
                if !dispatchedAny { try gate() }
                if foreground && !self.isKeyWindow(observed, pid: pid) {
                    throw failure(.busy, "human_intervention")
                }
                if foreground && (action.intent == .type || action.intent == .setValue),
                   let targetRef = action.targetTextRef,
                   let targetElement = observed.elements[targetRef],
                   !self.isFocused(targetElement, pid: pid) {
                    throw failure(.wrongElementFocused)
                }
                try fence.check()
            }
            let postTarget = Self.postTarget(for: tier, pid: pid)
            if action.intent == .drag {
                try await Self.postStroke(eventList, gate: { event in
                    try eventGate(); try self.sessionCheck(context: context)
                    guard self.identity(pid) == desc.process, observed.fresh() else { throw failure(.staleRef) }
                    try self.checkHit(event.location, observed: observed)
                    try fence.check()
                }, send: { event in dispatchedAny = true; event.timestamp = DispatchTime.now().uptimeNanoseconds; self.eventPoster(event, postTarget) }, pause: { try await Task.sleep(for: .milliseconds(3)) },
                   canRelease: { self.identity(pid) == desc.process && self.currentAXWindow(pid: pid, windowID: desc.windowID) == observed.window })
            } else { try self.postEvents(eventList, tier: tier, pid: pid, keyPair: action.intent == .press, gate: {
                try eventGate()
                dispatchedAny = true
            }) }
            try fence.check()
            try self.sessionCheck(context: context)
            let after = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard after == (foreground ? pid : before) else {
                return InputEffect(false, reason: "focus_changed", interference: .interferenceDetected)
            }
            if foreground && action.intent == .click, let ref = action.ref, let element = observed.elements[ref], self.isTextEntryElement(element) {
                let focused = try await settledInput(fence, timeout: 0.5, maxAttempts: 25) {
                    self.isFocused(element, pid: pid)
                }
                return InputEffect(focused, reason: focused ? nil : "focus_elsewhere", interference: .expectedForeground)
            }
            if foreground && action.intent == .press {
                guard try await settledInput(fence, timeout: 0.12, maxAttempts: 6, matches: {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                }) else { return InputEffect(false, reason: "focus_changed", interference: .interferenceDetected) }
            }
            if foreground && action.intent == .type {
                let verified = try await settledInput(fence, timeout: 0.5, maxAttempts: 25) {
                    let targetElement = action.targetTextRef.flatMap { observed.elements[$0] }
                        ?? self.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
                    guard let element = targetElement else { return false }
                    if action.targetTextRef != nil, !self.isFocused(element, pid: pid) { return false }
                    if let value = self.read(element, kAXValueAttribute) as? String {
                        if action.fields["mode"]?.stringValue == "replace" { return value == action.fields["text"]?.stringValue }
                        if let text = action.fields["text"]?.stringValue, text.isEmpty { return true }
                        if let preTypeText { return value != preTypeText }
                        if let text = action.fields["text"]?.stringValue, !text.isEmpty {
                            return value.contains(text.split(separator: "\n").first.map(String.init) ?? text)
                        }
                        return true
                    }
                    if let currentCount = (self.read(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue,
                        let text = action.fields["text"]?.stringValue
                    {
                        if text.isEmpty { return true }
                        return preTypeText == nil ? currentCount >= text.utf16.count : currentCount != preTypeText!.utf16.count
                    }
                    return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                }
                let failReason: String
                if let targetRef = action.targetTextRef, let targetEl = observed.elements[targetRef], !self.isFocused(targetEl, pid: pid) {
                    failReason = "focus_elsewhere"
                } else {
                    failReason = "readback_timeout"
                }
                return InputEffect(verified, reason: verified ? nil : failReason, interference: .expectedForeground)
            }
            if foreground && action.intent == .setValue, let ref = action.ref, let element = observed.elements[ref], let expected = action.fields["value"] {
                let verified = try await settledInput(fence, timeout: 0.5, maxAttempts: 25) {
                    expected.matchesInputScalar(self.scalar(self.read(element, kAXValueAttribute)))
                }
                let failReason = self.isFocused(element, pid: pid) ? "readback_timeout" : "focus_elsewhere"
                return InputEffect(verified, reason: verified ? nil : failReason, interference: .expectedForeground)
            }
            return InputEffect(true, interference: foreground ? .expectedForeground : .noneObserved)
        }
    }
}
