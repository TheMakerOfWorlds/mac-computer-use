import CoreGraphics
import Foundation
import MCLContracts
import Testing

@testable import MCLDesktopInput

@MainActor private final class State {
    var text = "", reads = 0, writes = 0, revision = 0
    var visible = true, enabled = true, bounds = CGRect(x: -40, y: 80, width: 310, height: 200)
}

extension MCLDesktopInputTests {
    @Test func contextNeverRepairsHalfOfAnEmojiIntoAReplacementCharacter() throws {
        for (source, field) in [("😀x", "prefix"), ("x😀", "suffix")] {
            #expect(throws: MCLError.self) {
                try TextSplice.selection(source: source, fields: ["text": .string("x"), field: .string("�")])
            }
        }
        #expect(try TextSplice.selection(source: "�x", fields: ["text": .string("x"), "prefix": .string("�")])
            == NSRange(location: 1, length: 1))
    }

    @Test func exactUTF16ContextEdgesAndSpliceAcrossLines() throws {
        let family = "👩🏽‍💻"
        let marked = "e\u{301}"
        let needle = family + "\n" + marked
        let prefix = needle + "|😀"
        let source = prefix + needle + "🦊"
        let start = prefix.utf16.count
        let length = needle.utf16.count
        for (edge, expected) in [
            ("select", NSRange(location: start, length: length)),
            ("before", NSRange(location: start, length: 0)), ("after", NSRange(location: start + length, length: 0)),
        ] {
            let fields: InputArguments = [
                "text": .string(needle), "prefix": .string("|😀"), "suffix": .string("🦊"), "edge": .string(edge),
            ]
            #expect(try TextSplice.selection(source: source, fields: fields) == expected)
        }
        let splice = try TextSplice(
            source: source, range: NSRange(location: start, length: length), insertion: "🎙️\n" + marked)
        #expect(splice.expected.utf16.elementsEqual((prefix + "🎙️\n" + marked + "🦊").utf16))
        #expect(splice.caret == NSRange(location: start + ("🎙️\n" + marked).utf16.count, length: 0))
        for partial in ["👩", "e", "\u{301}"] {
            #expect(throws: MCLError.self) {
                try TextSplice.selection(source: needle, fields: ["text": .string(partial)])
            }
        }
        #expect(throws: MCLError.self) { try TextSplice.selection(source: "aaa", fields: ["text": .string("aa")]) }
        #expect(throws: MCLError.self) { try TextSplice.selection(source: needle, fields: ["text": .string("é")]) }
    }

    @Test func spliceRefusesEditsThatCannotBeReadBack() throws {
        let full = String(repeating: "a", count: 1_048_576)
        #expect(throws: MCLError.self) {
            try TextSplice(source: full, range: NSRange(location: 0, length: 0), insertion: "😀")
        }
        #expect(
            try TextSplice(source: full, range: NSRange(location: 0, length: 2), insertion: "😀").expected.utf16.count
                == 1_048_576)
    }

    @Test func selectedTextPollsWithoutRewritingOrAcceptingNormalizedText() async throws {
        let time = MockTime()
        let state = State()
        let source = "😀ab\nZ"
        let inserted = "e\u{301}🌱"
        let splice = try TextSplice(source: source, range: NSRange(location: 2, length: 2), insertion: inserted)
        let plan = TextWriteRoute.selectedText.plan(check: {}, splice: splice, insertion: inserted, clock: time.clock) {
            route, text in
            #expect(route == .selectedText && text.utf16.elementsEqual(inserted.utf16))
            state.writes += 1
        } readback: {
            state.reads += 1
            switch state.reads {
            case 1: return (nil, nil)
            case 2: return (splice.expected.precomposedStringWithCanonicalMapping, splice.caret)
            case 3: return (splice.expected, NSRange(location: 2, length: 0))
            default: return (splice.expected, splice.caret)
            }
        }
        let result = await plan.dispatch(.init(checkBody: {}), index: 0, op: "type", tier: .accessibility)
        #expect(result.outcome == .verifiedEffect && state.writes == 1 && state.reads == 4)
        state.reads = 0
        let done = try await settledInput(.init(checkBody: {}), clock: time.clock) {
            state.reads += 1
            return false
        }
        #expect(!done && state.reads <= 6)
    }

    @Test func replaceUsesExactWholeValueOnlyForQualifiedPlainFields() throws {
        #expect(
            TextWriteRoute.choose(
                selectedSettable: true, wholeSelection: false, replaceAll: true, plainValueAvailable: true, notes: false
            ) == .plainValue)
        #expect(
            TextWriteRoute.choose(
                selectedSettable: true, wholeSelection: false, replaceAll: true, plainValueAvailable: true, notes: true)
                == nil)
        #expect(
            TextWriteRoute.choose(
                selectedSettable: true, wholeSelection: false, replaceAll: true, plainValueAvailable: false,
                notes: false) == nil)
        #expect(
            TextWriteRoute.choose(
                selectedSettable: true, wholeSelection: true, replaceAll: true, plainValueAvailable: false, notes: true)
                == .selectedText)
        #expect(
            TextWriteRoute.choose(
                selectedSettable: true, wholeSelection: false, replaceAll: false, plainValueAvailable: true,
                notes: false) == .selectedText)
    }

    @Test func replaceAndInsertWriteDifferentTextInMockEditors() async {
        for (bundle, mode, whole, expected, route) in [
            ("com.apple.Notes", "insert", false, "A🌿\nZ", TextWriteRoute.selectedText),
            ("com.apple.Notes", "replace", true, "🌿\n", .selectedText),
            ("com.apple.TextEdit", "replace", false, "🌿\n", .plainValue),
        ] {
            let fixture = Fixture(bundle: bundle)
            if whole { fixture.driver.caret = NSRange(location: 0, length: fixture.driver.source.utf16.count) }
            let step: JSONValue = .object(["op": .string("type"), "mode": .string(mode), "text": .string("🌿\n")])
            #expect(first(await fixture.act(fixture.args(step)))?["outcome"] == .string("verified_effect"))
            #expect(fixture.driver.source == expected && fixture.driver.routes == [route])
        }
    }

    @Test func advertisedActionsMustRemainEnabledAndAdvertised() async throws {
        for name in ["AXPress", "AXConfirm", "AXCancel", "AXIncrement", "AXDecrement", "AXShowMenu"] {
            _ = try InputAction(.object(["op": .string("ax"), "ref": .string("element"), "name": .string(name)]))
            let state = State()
            func prepare() throws -> PreparedInput? {
                try advertisedAction(
                    check: {}, enabled: { state.enabled }, advertised: { state.visible },
                    perform: { state.writes += 1 }, witness: { true })
            }
            state.visible = false
            #expect(try prepare() == nil)
            state.visible = true
            let plan = try #require(try prepare())
            for (enabled, visible) in [(true, false), (false, true), (true, true)] {
                state.enabled = enabled
                state.visible = visible
                let result = await plan.dispatch(.init(checkBody: {}), index: 0, op: "ax", tier: .accessibility)
                #expect(result.outcome == (enabled && visible ? .verifiedEffect : .refusedBeforeDispatch))
            }
            #expect(state.writes == 1)
        }
    }

    @Test func physicalKeycodesAliasesAndModifiers() throws {
        let names = Array("abcdefghijklmnopqrstuvwxyz0123456789`-=[]\\;',./").map(String.init)
        let codes: [CGKeyCode] = [
            0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
            29, 18, 19, 20, 21, 23, 22, 26, 28, 25, 50, 27, 24, 33, 30, 42, 41, 39, 43, 47, 44,
        ]
        #expect(names.count == codes.count)
        for (name, code) in zip(names, codes) { #expect(QuartzChord.parse(name)?.0 == code) }
        for (name, code) in zip(
            (1...12).map { "f\($0)" }, [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111] as [CGKeyCode])
        {
            #expect(QuartzChord.parse(name)?.0 == code)
        }
        for (name, code) in [
            "return": 36, "enter": 36, "tab": 48, "escape": 53, "esc": 53, "space": 49, "backspace": 51, "delete": 51,
            "forwarddelete": 117,
            "left": 123, "right": 124, "up": 126, "down": 125, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        ] {
            #expect(QuartzChord.parse(name)?.0 == CGKeyCode(code))
        }
        for command in ["command", "cmd", "META"] {
            for control in ["control", "ctrl"] {
                for option in ["opt", "option", "alt"] {
                    #expect(
                        QuartzChord.parse("\(control)+shift+\(command)+\(option)+k")?.1 == [
                            .maskCommand, .maskControl, .maskAlternate, .maskShift,
                        ])
                }
            }
        }
        for (symbol, base) in zip("~!@#$%^&*()_+{}|:\"<>?", "`1234567890-=[]\\;',./") {
            let key = try #require(QuartzChord.parse(String(symbol)))
            #expect(key.0 == QuartzChord.parse(String(base))?.0 && key.1 == .maskShift)
        }
        #expect(QuartzChord.parse("cmd++")?.1 == [.maskCommand, .maskShift])
        for invalid in ["", "+a", "cmd+", "shift++a", "cmd+command+v", "cmd+f13", "a+b", "ctrl+⌘"] {
            #expect(QuartzChord.parse(invalid) == nil)
        }
    }

    @Test func keyPairIsPreparedBeforePostingAndStaleTargetStopsDelivery() throws {
        let pair = try #require(
            QuartzChord.events("cmd+a") { code, down, flags -> Bool? in
                #expect(code == 0 && flags == .maskCommand)
                return down
            })
        #expect(pair == [true, false])
        #expect(QuartzChord.events("cmd+a") { _, down, _ -> Bool? in down ? true : nil } == nil)
        var allowed = false
        var posted: [Bool] = []
        let gate = { if !allowed { throw failure(.busy) } }
        #expect(throws: MCLError.self) { try QuartzChord.post(pair, keyPair: true, gate: gate) { posted.append($0) } }
        #expect(posted.isEmpty)
        allowed = true
        try QuartzChord.post(pair, keyPair: true, gate: gate) { posted.append($0) }
        #expect(posted == [true, false])
        posted.removeAll()
        #expect(throws: MCLError.self) {
            try QuartzChord.post(pair, keyPair: true, gate: gate) {
                posted.append($0)
                allowed = false
            }
        }
        #expect(posted == [true])
    }

    @Test func pixelCentersUseReceiptCropAndGlobalTopLeft() {
        let window = RectValue(x: -800, y: -95, width: 400, height: 300)
        let image = InputImageGeometry(width: 200, height: 99, crop: .init(x: 20, y: 10, width: 100, height: 99))
        func at(_ x: Int64, _ y: Int64) -> JSONValue { .array([.int(x), .int(y)]) }
        #expect(image.point(at(0, 0), window: window) == CGPoint(x: -779.75, y: -84.5))
        #expect(image.point(at(199, 98), window: window) == CGPoint(x: -680.25, y: 13.5))
        for value in [at(-1, 0), at(0, 99), at(200, 0), JSONValue.string("ref")] {
            #expect(image.point(value, window: window) == nil)
        }
        #expect(
            InputImageGeometry(width: 400, height: 300).point(at(1, 2), window: window) == CGPoint(x: -798.5, y: -92.5))
        #expect(
            InputImageGeometry(width: 2, height: 2, crop: .init(x: 400, y: 2, width: 10, height: 1)).point(
                at(0, 0), window: window) == nil)
    }

    @Test func receiptCannotRebindToRecycledWindowGeneration() throws {
        let target = Fixture().driver.target
        let proc = try #require(target.process)
        let id = try #require(target.windowID)
        func description(_ epoch: UInt64) -> WindowDescriptor {
            .init(
                handle: target.handle, windowID: id, process: proc, title: "same title",
                bounds: .init(x: 0, y: 0, width: 100, height: 100), generation: epoch)
        }
        #expect(LiveMacOSInputDriver.matches(target, descriptor: description(target.generation)))
        #expect(!LiveMacOSInputDriver.matches(target, descriptor: description(target.generation + 1)))
    }

    @Test func sessionFlagsRejectMalformedNumbersAndScalarReadbackIsLiteral() {
        let console = kCGSessionOnConsoleKey as String
        let login = kCGSessionLoginDoneKey as String
        let lock = "CGSSessionScreenIsLocked"
        #expect(LiveMacOSInputDriver.sessionError([console: 1, login: true]) == nil)
        for flags: [String: Any] in [
            [console: 2, login: true], [console: true, login: -1], [console: 1, login: 1, lock: "unknown"],
        ] {
            #expect(LiveMacOSInputDriver.sessionError(flags) == .sessionUnknown)
        }
        #expect(LiveMacOSInputDriver.sessionError([lock: true]) == .sessionLocked)
        #expect(LiveMacOSInputDriver.sessionError([console: false]) == .sessionInactive)
        #expect(!JSONValue.string("é").matchesInputScalar(.string("e\u{301}")))
        #expect(JSONValue.string("e\u{301}").matchesInputScalar(.string("e\u{301}")))
        #expect(!JSONValue.bool(false).matchesInputScalar(.int(0)))
    }

    @Test func partialGeometryPreservesOmittedFieldsAndRejectsInterveningResize() async throws {
        let updates: [InputArguments] = [
            ["x": .int(-120)], ["y": .int(-50)], ["width": .int(160)], ["height": .int(175)],
            ["x": .int(-20), "height": .int(225)],
        ]
        for fields in updates {
            let state = State()
            let old = state.bounds
            let edit = try WindowGeometryEdit(fields, old: old)
            let plan = edit.plan(
                check: {}, bounds: { state.bounds },
                move: {
                    state.bounds.origin = $0
                    state.writes += 1
                },
                resize: {
                    state.bounds.size = $0
                    state.writes += 1
                })
            let result = await plan.dispatch(.init(checkBody: {}), index: 0, op: "geometry", tier: .accessibility)
            #expect(result.outcome == .verifiedEffect && state.writes == fields.count)
            let expected = CGRect(
                x: fields["x"]?.doubleValue ?? old.origin.x, y: fields["y"]?.doubleValue ?? old.origin.y,
                width: fields["width"]?.doubleValue ?? old.width, height: fields["height"]?.doubleValue ?? old.height)
            #expect(state.bounds == expected)
        }
        let state = State()
        let edit = try WindowGeometryEdit(["x": .int(200), "width": .int(400)], old: state.bounds)
        let plan = edit.plan(
            check: {}, bounds: { state.bounds },
            move: {
                state.bounds.origin = $0
                state.bounds.size.height += 10
            }, resize: { _ in state.writes += 1 })
        let result = await plan.dispatch(.init(checkBody: {}), index: 0, op: "geometry", tier: .accessibility)
        #expect(result.outcome == .dispatchedUnverified && state.writes == 0 && state.bounds.height == 210)
    }

    @Test func clipboardChangeAfterClearNeverOverwritesOtherWriter() async {
        let state = State()
        let plan = clipboardWritePlan(
            text: "ours",
            check: {
                if state.revision == 1 {
                    state.revision = 2
                    state.text = "other"
                }
            }, changeCount: { state.revision },
            clear: {
                state.revision += 1
                state.text = ""
                return state.revision
            },
            set: {
                state.writes += 1
                state.text = $0
                return true
            }, read: { state.text })
        let monitored = LiveMacOSInputDriver.backgroundMonitor(plan, check: {}, frontmost: { 42 })
        let result = await monitored.dispatch(.init(checkBody: {}), index: 0, op: "write", tier: .controlledForeground)
        #expect(result.outcome == .verifiedEffect)
        #expect(state.text == "ours" && state.writes == 1)
    }

    @Test func controlledForegroundPostsViaHIDTapAndPidQuartzPostsToPid() async throws {
        var recorded: [(CGEventType, LiveMacOSInputDriver.EventPostTarget)] = []
        let driver = LiveMacOSInputDriver(router: MockRouter(), eventPoster: { event, target in
            recorded.append((event.type, target))
        })
        let point = CGPoint(x: 100, y: 200)
        let mouseDown = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left))
        let mouseUp = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left))
        let keyDown = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        let keyUp = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false))

        try driver.postEvents([mouseDown, mouseUp], tier: .controlledForeground, pid: 4321, keyPair: false, gate: {})
        try driver.postEvents([keyDown, keyUp], tier: .controlledForeground, pid: 4321, keyPair: true, gate: {})
        #expect(recorded.map(\.0) == [.leftMouseDown, .leftMouseUp, .keyDown, .keyUp])
        #expect(recorded.allSatisfy { $0.1 == .hidTap })

        recorded.removeAll()
        try driver.postEvents([mouseDown, mouseUp], tier: .pidQuartz, pid: 4321, keyPair: false, gate: {})
        #expect(recorded.map(\.0) == [.leftMouseDown, .leftMouseUp])
        #expect(recorded.allSatisfy { $0.1 == .pid(4321) })

        recorded.removeAll()
        let drag = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: 120, y: 220), mouseButton: .left))
        let fgTarget = LiveMacOSInputDriver.postTarget(for: .controlledForeground, pid: 4321)
        try await LiveMacOSInputDriver.postStroke([mouseDown, drag, mouseUp], gate: { _ in }, send: { event in
            driver.eventPoster(event, fgTarget)
        }, pause: {}, canRelease: { false })
        #expect(recorded.map(\.0) == [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        #expect(recorded.allSatisfy { $0.1 == .hidTap })
    }

    @Test func recognizesNativeAndWebTextEntryElements() {
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"] {
            #expect(LiveMacOSInputDriver.isTextEntryElement(role: role))
        }
        #expect(LiveMacOSInputDriver.isTextEntryElement(role: "AXGroup", subrole: "AXContentEditable"))
        #expect(LiveMacOSInputDriver.isTextEntryElement(role: "AXGroup", editable: true))
        #expect(!LiveMacOSInputDriver.isTextEntryElement(role: "AXButton"))
        #expect(!LiveMacOSInputDriver.isTextEntryElement(role: "AXStaticText"))
    }
}
