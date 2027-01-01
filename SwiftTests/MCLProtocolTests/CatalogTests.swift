import Foundation
import Foundation
import MCLContracts
import MCLProtocol
import Testing

@Suite struct CatalogTests {
    typealias Fields = [String: JSONValue]

    @Test func catalogsAreClosedStableAndLaneScoped() {
        let desktop = CompactCatalog.desktopTools(), browser = CompactCatalog.browserTools()
        #expect(desktop.map(\.name) == ["observe", "act", "manage", "status", "verify_state", "wait_for_user"])
        #expect(browser.map(\.name) == ["browser_tabs", "browser_navigate", "browser_snapshot", "browser_find", "browser_act", "browser_evaluate", "browser_screenshot", "browser_close", "chrome_profile_auth_status"])
        #expect(CompactCatalog.unifiedTools() == desktop + browser)
        #expect(CompactCatalog.tools(for: .unified) == desktop + browser)
        for kind in [LaneKind.desktop, .vm, .remote] { #expect(CompactCatalog.tools(for: kind) == desktop) }
        #expect(CompactCatalog.tools(for: .chrome) == browser)
        #expect(CompactCatalog.tools(for: .chromeHeadless) == Array(browser.dropLast()))
        func checkClosed(_ value: JSONValue) {
            if value["type"] == .string("object") { #expect(value["additionalProperties"] == .bool(false)) }
            for child in value.objectValue?.values ?? [:].values { checkClosed(child) }
            for child in value.arrayValue ?? [] { checkClosed(child) }
        }
        for tool in desktop + browser { checkClosed(tool.inputSchema) }
    }

    private static func reject(_ name: String, _ args: Fields, code: MCLErrorCode = .invalidRequest) {
        do { try SchemaValidator.validate(name: name, arguments: args); Issue.record("Accepted invalid \(name) arguments") }
        catch { #expect((error as? MCLError)?.code == code) }
    }

    @Test func inboxIsOptInAndDesktopOnly() throws {
        for lane in [LaneKind.desktop, .vm, .remote, .chrome, .chromeHeadless, .unified] {
            let base = CompactCatalog.tools(for: lane)
            #expect(CompactCatalog.availableTools(for: lane, inboxTool: nil) == base)
            let enabled = CompactCatalog.availableTools(for: lane, inboxTool: CompactCatalog.inbox)
            #expect(enabled == (lane == .desktop ? base + [CompactCatalog.inbox] : base))
            if lane != .desktop {
                #expect(throws: MCLError.self) {
                    try SchemaValidator.validate(name: "inbox", arguments: ["op": .string("help")], lane: lane)
                }
            }
        }
        for op in ["help", "chats", "boxes", "mail", "texts", "text", "thread", "read"] {
            var fields: Fields = ["op": .string(op)]
            if ["thread", "text", "read"].contains(op) { fields["id"] = .int(2) }
            if ["text", "read"].contains(op) { fields["q"] = .string("delivery") }
            try SchemaValidator.validate(name: "inbox", arguments: fields, lane: .desktop)
        }
        try SchemaValidator.validate(name: "inbox", arguments: ["op": .string("files"), "id": .int(4), "part": .int(1)], lane: .desktop)
        let bad: [Fields] = [
            ["op": .string("files"), "id": .int(1), "part": .int(0)],
            ["op": .string("files"), "id": .int(1), "q": .string("no part")],
            ["op": .string("sms"), "to": .string("+12025550198"), "body": .string("test"), "approved": .bool(false)],
            ["op": .string("send")], ["op": .string("read")], ["op": .string("mail"), "limit": .int(21)],
            ["op": .string("texts"), "q": .string(String(repeating: "x", count: 257))],
            ["op": .string("boxes"), "id": .int(1)], ["op": .string("help"), "path": .string("/")],
            ["op": .string("thread"), "id": .int(0)], ["op": .string("read"), "id": .int(2), "offset": .int(-1)]
        ]
        for fields in bad {
            #expect(throws: MCLError.self) {
                try SchemaValidator.validate(name: "inbox", arguments: fields, lane: .desktop)
            }
        }
    }

    @Test func rejectsClosedKeysTypesAndMissingFields() {
        Self.reject("unknown", [:]); Self.reject("status", ["verbose": .bool(true)])
        Self.reject("observe", [:]); Self.reject("observe", ["window": .int(5)])
        Self.reject("observe", ["window": .string("w"), "image": .object(["path": .string("file")])])
        Self.reject("observe", ["window": .string("w"), "limit": .double(Double.greatestFiniteMagnitude)])
        Self.reject("observe", ["window": .string("w"), "image": .object(["crop": .array([.int(1)])])])
        Self.reject("verify_state", ["window": .string("w"), "expect": .object([:])])
        Self.reject("verify_state", ["window": .string("w"), "expect": .object(["elements": .array([.object(["match": .object(["role": .string("AXButton")])])])])])
        #expect(throws: MCLError.self) { try SchemaValidator.validate(name: "status", arguments: [:], lane: .chrome) }
    }

    @Test func compactCatalogRoundTripsOptionalDescriptions() throws {
        let tools = CompactCatalog.unifiedTools()
        let data = try JSONEncoder().encode(tools)
        #expect(try JSONDecoder().decode([MCPToolDefinition].self, from: data) == tools)
        let entries = try JSONDecoder().decode([JSONValue].self, from: data)
        for (tool, entry) in zip(tools, entries) {
            #expect(entry["description"] == (tool.description.isEmpty ? nil : .string(tool.description)))
        }
    }

    @Test func observeOCRIsAnOptionalImageBoolean() throws {
        let window = JSONValue.string("w")
        for value in [true, false] {
            try SchemaValidator.validate(name: "observe", arguments: ["window": window, "image": .object([
                "ocr": .bool(value), "crop": .array([.int(1), .int(2), .int(120), .int(60)]), "maxEdge": .int(240)
            ])], lane: .desktop)
        }
        Self.reject("observe", ["window": window, "ocr": .bool(true)])
        for value: JSONValue in [.string("true"), .int(1), .object([:]), .null] {
            Self.reject("observe", ["window": window, "image": .object(["ocr": value])])
        }
    }

    @Test func unknownArgumentsAreRejectedBySchema() {
        for (name, base): (String, Fields) in [("observe", [:]), ("manage", ["op": .string("app.launch")]), ("launch", [:])] {
            for alias: Fields in [["foreground": .bool(true)], ["background": .bool(false)], ["foregroundGrant": .string("not-a-grant")]] {
                Self.reject(name, base.merging(alias) { $1 }, code: .invalidRequest)
            }
        }
    }

    @Test func desktopStepAndManagementMatrices() throws {
        func act(_ steps: JSONValue, grant: Bool = false) -> Fields {
            var result: Fields = ["receipt": .string("r"), "steps": steps]
            if grant { result["foregroundGrant"] = .string("opaque") }; return result
        }
        let click = JSONValue.object(["op": .string("click"), "at": .string("ref")])
        let move = JSONValue.object(["op": .string("drag"), "from": .array([.int(0), .int(2)]), "to": .string("r2")])
        try SchemaValidator.validate(name: "act", arguments: act(click))
        try SchemaValidator.validate(name: "act", arguments: act(.array([click, move])))
        try SchemaValidator.validate(name: "act", arguments: act(.array(Array(repeating: click, count: 8))))
        for steps: JSONValue in [.array([]), .array(Array(repeating: click, count: 9)), .object(["op": .string("click")]),
            .object(["op": .string("press"), "chord": .string("Tab"), "at": .string("r")]),
            .object(["op": .string("click"), "at": .array([.int(Int64(Int32.max) + 1), .int(3)])]),
            .object(["op": .string("ax"), "ref": .string("r"), "name": .string("")])] {
            Self.reject("act", act(steps))
        }
        try SchemaValidator.validate(name: "act", arguments: act(.object(["op": .string("ax"), "ref": .string("r"), "name": .string("AXOpen")])))
        try SchemaValidator.validate(name: "act", arguments: act(.array([click, move]), grant: true))
        var fgTrue = act(click)
        fgTrue["foreground"] = .bool(true)
        try SchemaValidator.validate(name: "act", arguments: fgTrue)
        var fgFalse = act(click)
        fgFalse["foreground"] = .bool(false)
        try SchemaValidator.validate(name: "act", arguments: fgFalse)
        var fgBad = act(click)
        fgBad["foreground"] = .string("true")
        Self.reject("act", fgBad)
        #expect(CompactCatalog.instructions.contains("foreground: true"))
        try SchemaValidator.validate(name: "manage", arguments: ["op": .string("window.list"), "app": .string("a")])
        try SchemaValidator.validate(name: "manage", arguments: ["op": .string("app.launch"), "app": .string("/Applications/X.app")])
        for fields: Fields in [["op": .string("app.launch")], ["op": .string("window.list"), "space": .string("s")],
            ["op": .string("clipboard.read"), "text": .string("v")]] { Self.reject("manage", fields) }
        try SchemaValidator.validate(name: "manage", arguments: ["op": .string("window.focus"), "window": .string("w")])
        try SchemaValidator.validate(name: "manage", arguments: ["op": .string("clipboard.write"), "text": .string("v")])
        try SchemaValidator.validate(name: "manage", arguments: [
            "op": .string("window.focus"), "window": .string("w"), "foregroundGrant": .string("opaque")
        ])
        try SchemaValidator.validate(name: "manage", arguments: [
            "op": .string("clipboard.write"), "text": .string("v"), "foregroundGrant": .string("opaque")
        ])
    }

    @Test func fillFormFieldLimitMatchesCatalogAndValidation() throws {
        let tool = try #require(CompactCatalog.browserTools().first { $0.name == "browser_act" })
        #expect(tool.inputSchema["properties"]?["fields"]?["maxItems"] == .int(64))
        func arguments(_ count: Int) -> Fields {
            ["action": .string("fill_form"), "fields": .array((0..<count).map { index in
                .object(["ref": .string("field-\(index)"), "value": .string("value")])
            })]
        }
        for lane in [LaneKind.chrome, .chromeHeadless, .unified] {
            for count in [10, 64] { try SchemaValidator.validate(name: "browser_act", arguments: arguments(count), lane: lane) }
            #expect(throws: MCLError.self) { try SchemaValidator.validate(name: "browser_act", arguments: arguments(65), lane: lane) }
        }
    }

    @Test func desktopCoordinateMenuAndWindowSelectorsMatchDispatch() throws {
        let window: JSONValue = .string("win_fixture"), ref: JSONValue = .string("ax_issued")
        let local = JSONValue.object(["space": .string("window"), "x": .int(12), "y": .int(20)])
        let pixel = JSONValue.object(["space": .string("image"), "x": .int(2), "y": .int(3), "imageID": .string("crop")])
        let points: [JSONValue] = [.array([.int(-300), .int(-80)]), .string(" \t-23, +4 "), local, pixel, ref]
        for point in points {
            let drag = JSONValue.object(["op": .string("drag"), "from": point, "to": point, "points": .array(points)])
            try SchemaValidator.validate(name: "act", arguments: ["window": window, "steps": drag])
            Self.reject("act", ["receipt": ref, "window": window, "steps": drag]); Self.reject("act", ["steps": drag])
        }
        for invalid: JSONValue in [.object(["space": .string("window"), "x": .int(2)]), .object(["space": .string("canvas"), "x": .int(2), "y": .int(2)]), .array([.int(1), .double(1.5)])] {
            Self.reject("act", ["window": window, "steps": .object(["op": .string("drag"), "from": ref, "to": ref, "points": .array([invalid])])])
        }
        Self.reject("act", ["window": window, "steps": .object(["op": .string("drag"), "from": ref, "to": ref, "points": .array(Array(repeating: ref, count: 33))])])
        try SchemaValidator.validate(name: "act", arguments: ["receipt": ref, "steps": .object(["op": .string("ax"), "name": .string("AXPress"), "ref": ref])])
        try SchemaValidator.validate(name: "manage", arguments: ["op": .string("window.geometry"), "window": window])
    }

    @Test func desktopArgumentAliasesNormalizeBeforeValidation() throws {
        try SchemaValidator.validate(name: "manage", arguments: ["action": .string("app.list")])
        try SchemaValidator.validate(name: "act", arguments: [
            "receipt": .string("r"), "steps": .object(["op": .string("press"), "key": .string("Tab")])
        ])
        for operation in ["click", "hover", "scroll"] {
            var step: Fields = ["op": .string(operation), "ref": .string("e1")]
            if operation == "scroll" { step["dir"] = .string("down") }
            try SchemaValidator.validate(name: "act", arguments: ["receipt": .string("r"), "steps": .object(step)])
        }
        Self.reject("manage", ["action": .string("app.list"), "op": .string("app.list")])
        Self.reject("act", ["receipt": .string("r"), "steps": .object([
            "op": .string("press"), "key": .string("Tab"), "chord": .string("Enter")
        ])])
        Self.reject("act", ["receipt": .string("r"), "steps": .object([
            "op": .string("click"), "ref": .string("e1"), "at": .string("e2")
        ])])
        Self.reject("act", ["receipt": .string("r"), "steps": .object([
            "op": .string("press"), "text": .string("not-a-chord")
        ])])
    }

    @Test func identifiersGeometryAndBrowserLimits() throws {
        for suffix in ["\n", "\u{85}", "\u{2028}", "\u{202e}"] {
            let bad = JSONValue.string("ref" + suffix)
            Self.reject("observe", ["window": bad]); Self.reject("browser_snapshot", ["cursor": bad])
            Self.reject("chrome_profile_auth_status", ["site": .string("example.org"), "profiles": .array([bad])])
            Self.reject("browser_act", ["action": .string("fill_form"), "fields": .array([.object(["ref": bad, "value": .string("")])])])
            Self.reject("act", ["receipt": .string("r"), "requestID": bad, "steps": .object(["op": .string("click"), "at": bad])])
        }
        func geometry(_ origin: JSONValue) -> Fields { ["op": .string("window.geometry"), "window": .string("w"), "geometry": .object(["x": origin])] }
        try SchemaValidator.validate(name: "manage", arguments: geometry(.int(-100)))
        for invalid in [JSONValue.double(.nan), .double(.infinity), .int(Int64(Int32.min) - 1), .int(Int64(Int32.max) + 1)] { Self.reject("manage", geometry(invalid)) }
        func fill(_ action: String, _ value: JSONValue) -> Fields { ["action": .string("fill_form"), "fields": .array([.object(["ref": .string("r"), "action": .string(action), "value": value])])] }
        try SchemaValidator.validate(name: "browser_act", arguments: fill("type", .string("line one\nline two")))
        try SchemaValidator.validate(name: "browser_act", arguments: fill("select", .string(String(repeating: "é", count: 2048))))
        Self.reject("browser_act", fill("select", .string(String(repeating: "é", count: 2049))))
        Self.reject("browser_act", ["action": .string("press"), "ref": .string("r"), "key": .string(String(repeating: "x", count: 129))])
        Self.reject("browser_find", ["text": .string(""), "role": .string("button")])
    }

    @Test func coordinateSchemaAppliesToSingleAndBatchedSteps() throws {
        for field in ["at", "from", "to"] {
            func arguments(_ point: JSONValue, batch: Bool) -> Fields {
                var step: Fields = field == "at" ? ["op": .string("click")] :
                    ["op": .string("drag"), "from": .string("start"), "to": .string("end")]
                step[field] = point
                return ["receipt": .string("r"), "steps": batch ? .array([.object(step)]) : .object(step)]
            }
            for batch in [false, true] {
                for point: JSONValue in [.string("ref"), .array([.int(0), .int(1)])] {
                    try SchemaValidator.validate(name: "act", arguments: arguments(point, batch: batch))
                }
                for point: JSONValue in [.bool(true), .string(""), .array([.int(0)]), .array([.int(0), .string("1")])] {
                    Self.reject("act", arguments(point, batch: batch))
                }
            }
        }
    }

    @Test func browserAndWaitMatrices() throws {
        try SchemaValidator.validate(name: "browser_tabs", arguments: ["action": .string("new"), "url": .string("https://example.org")])
        Self.reject("browser_tabs", ["action": .string("close")]); Self.reject("browser_tabs", ["action": .string("list"), "tab": .string("t")])
        try SchemaValidator.validate(name: "browser_navigate", arguments: ["url": .string("file:///tmp/nothing")])
        Self.reject("browser_navigate", ["url": .string("not-a-url")]); Self.reject("browser_navigate", [:])
        Self.reject("browser_act", ["action": .string("click"), "ref": .string("r"), "text": .string("unexpected")])
        Self.reject("browser_act", ["action": .string("check"), "ref": .string("r"), "checked": .string("true")])
        Self.reject("browser_act", ["action": .string("fill_form"), "fields": .array([])])
        Self.reject("browser_act", ["action": .string("fill_form"), "fields": .array([.object(["ref": .string("r"), "checked": .bool(true)])])])
        try SchemaValidator.validate(name: "browser_act", arguments: ["action": .string("fill_form"), "fields": .array([.object(["ref": .string("r"), "value": .string("")])])])
        Self.reject("wait_for_user", ["resume": .string("r"), "timeoutSec": .int(1)])
        Self.reject("wait_for_user", ["until": .object(["kind": .string("window_closed"), "bundleId": .string("x")])])
        Self.reject("wait_for_user", ["until": .object(["kind": .string("idle"), "idleSec": .int(0)])])
        try SchemaValidator.validate(name: "wait_for_user", arguments: ["until": .object(["kind": .string("permission_granted"), "permission": .string("accessibility")])])
    }
}
