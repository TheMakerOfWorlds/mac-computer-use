import MCLContracts

public enum CompactCatalog {
    public static let instructions = "Background-first. Pass foreground: true on act for web pages or apps that ignore background input. Act on a receipt or window. Use [x,y] or 'x,y' for global Quartz, {space:window|image,x,y,imageID?} for local points, or an element ref. For missing labels, observe with image:{ocr:true} and check hints against the image. Inspect uncertain results before repeating."

    public static func desktopTools() -> [MCPToolDefinition] { desktop }
    public static func browserTools() -> [MCPToolDefinition] { browser }
    private static let unified = desktop + browser
    private static let headless = browser.filter { $0.name != "chrome_profile_auth_status" }
    public static func unifiedTools() -> [MCPToolDefinition] { unified }

    public static func tools(for lane: LaneKind) -> [MCPToolDefinition] {
        switch lane {
        case .desktop, .vm, .remote: desktop
        case .chrome: browser
        case .chromeHeadless: headless
        case .unified: unifiedTools()
        }
    }

    private static let text = type("string"), integer = type("integer"), flag = type("boolean")
    private static let scalar = types("string boolean number")
    private static let point = JSONValue.object([
        "$anchor": .string("p"), "type": strings("array object string"), "items": integer, "minItems": .int(2), "maxItems": .int(2),
        "additionalProperties": .bool(false), "properties": .object(["space": choices("window image"), "x": integer, "y": integer, "imageID": text]), "required": strings("space x y")
    ])
    private static func strings(_ words: String) -> JSONValue {
        .array(words.split(separator: " ").map { .string(String($0)) })
    }
    private static func type(_ name: String) -> JSONValue { .object(["type": .string(name)]) }
    private static func types(_ names: String) -> JSONValue { .object(["type": strings(names)]) }
    private static func choices(_ names: String) -> JSONValue { .object(["enum": strings(names)]) }
    private static func reference(_ fragment: String) -> JSONValue { .object(["$ref": .string(fragment)]) }
    private static func array(_ items: JSONValue, _ range: ClosedRange<Int>? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("array"), "items": items]
        if let range {
            if range.lowerBound > 0 { schema["minItems"] = .int(Int64(range.lowerBound)) }; schema["maxItems"] = .int(Int64(range.upperBound))
        }
        return .object(schema)
    }
    private static func object(_ fields: [String: JSONValue], _ required: String = "") -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object"), "additionalProperties": .bool(false)]
        if !fields.isEmpty { schema["properties"] = .object(fields) }
        if !required.isEmpty { schema["required"] = strings(required) }
        return .object(schema)
    }
    private static func tool(_ name: String, _ note: String, _ fields: [String: JSONValue], _ required: String = "") -> MCPToolDefinition {
        .init(name: name, description: note, inputSchema: object(fields, required))
    }

    private static let pointRef = reference("#p")
    private static let step = object([
        "op": choices("click type press set_value scroll drag menu ax select_text hover"), "at": point,
        "ref": text, "text": text, "value": scalar, "chord": text, "dir": choices("up down left right"),
        "from": pointRef, "to": pointRef, "points": array(pointRef, 0...32), "path": array(text), "name": text, "count": integer, "ticks": integer,
        "button": choices("left right middle"), "mode": choices("insert replace"), "prefix": text, "suffix": text,
        "edge": choices("select before after")
    ], "op")

    private static let act: MCPToolDefinition = {
        let batch = array(reference("#/properties/steps/oneOf/0"), 1...MCLConstants.maxBatchSteps)
        let schema = object(["receipt": text, "window": text, "requestID": text, "foregroundGrant": text, "foreground": flag,
            "steps": .object(["oneOf": .array([step, batch])])], "steps")
        return .init(name: "act", description: "", inputSchema: schema)
    }()

    private static let desktop: [MCPToolDefinition] = [
        tool("observe", "Inspect", ["window": text, "surface": choices("window dialog menu"),
            "since": text, "limit": integer, "find": object(["text": text, "role": text, "within": text]),
            "image": object(["crop": array(integer), "maxEdge": integer, "ocr": flag])], "window"),
        act,
        tool("manage", "", [
            "op": choices("app.list app.launch app.quit window.list window.geometry window.close window.minimize window.restore window.zoom window.focus window.place space.list clipboard.read clipboard.write"),
            "app": text, "window": text, "space": text, "text": text, "all": flag, "requestID": text, "foregroundGrant": text,
            "geometry": object(["x": integer, "y": integer, "width": integer, "height": integer])], "op"),
        tool("status", "Ready", [:]),
        tool("verify_state", "", ["window": text, "timeoutMs": integer,
            "expect": object(["windowExists": flag, "bounds": array(integer), "elements": array(object([
                "match": object(["id": text, "role": text, "label": text]), "exists": flag, "enabled": flag,
                "selected": flag, "value": scalar], "match"))])], "window expect"),
        tool("wait_for_user", "", ["resume": text, "timeoutSec": integer,
            "until": object(["kind": choices("idle window_closed app_frontmost permission_granted"), "window": text,
                "idleSec": integer, "bundleId": text, "permission": choices("accessibility screenRecording eventSynthesis")], "kind")])
    ]

    // Optional host capability. Keep disabled sessions and other lanes unchanged.
    private static func inboxTool(messages: Bool, mail: Bool, write: Bool = false) -> MCPToolDefinition {
        var ops = "help"
        var fields = ["id": integer, "q": text, "limit": integer, "offset": integer]
        if messages { ops += " chats texts text" }
        if mail {
            ops += " boxes mail thread read files"
            fields["part"] = integer
        }
        let label = messages ? (mail ? "iMessage/SMS and Mail" : "iMessage/SMS") : "Apple Mail"
        var note = "Search/read local " + label
        if write {
            note = label + ". Ask before sending unless user authorized. Confirm approved=true."
            fields["to"] = text
            fields["body"] = text
            fields["approved"] = flag
            if messages { ops += " imessage sms" }
            if mail {
                ops += " email"
                fields["subject"] = text
                fields["from"] = text
                fields["files"] = array(text, 1...10)
            }
        }
        fields["op"] = choices(ops)
        return tool("inbox", note, fields, "op")
    }

    public static let messagesInbox = inboxTool(messages: true, mail: false)
    public static let mailInbox = inboxTool(messages: false, mail: true)
    public static let inbox = inboxTool(messages: true, mail: true)
    public static let writableMessages = inboxTool(messages: true, mail: false, write: true)
    public static let writableMail = inboxTool(messages: false, mail: true, write: true)
    public static let writableInbox = inboxTool(messages: true, mail: true, write: true)
    public static let inboxVariants = [inbox, messagesInbox, mailInbox, writableMessages, writableMail, writableInbox]

    public static func availableTools(for lane: LaneKind, inboxTool: MCPToolDefinition?) -> [MCPToolDefinition] {
        let base = tools(for: lane)
        guard lane == .desktop, let inboxTool, inboxVariants.contains(inboxTool) else { return base }
        return base + [inboxTool]
    }

    private static let browser: [MCPToolDefinition] = [
        tool("browser_tabs", "Manage tabs without activation", ["action": choices("list new select close"),
            "tab": text, "url": text], "action"),
        tool("browser_navigate", "Navigate URL or history", ["tab": text, "url": text,
            "action": choices("back forward reload")]),
        tool("browser_snapshot", "Accessibility tree or diff", ["tab": text, "root": text, "depth": integer,
            "since": text, "cursor": text]),
        tool("browser_find", "Find nodes", ["tab": text, "text": text, "role": text, "name": text,
            "root": text, "limit": integer, "cursor": text]),
        tool("browser_act", "Act on observed refs", ["tab": text,
            "action": choices("click type press select check hover fill_form"), "ref": text, "text": text,
            "key": text, "value": text, "checked": flag, "fields": array(object(["ref": text, "value": text,
                "action": choices("type select check"), "checked": flag], "ref"), SchemaValidator.browserFormFieldCount)], "action"),
        tool("browser_evaluate", "Authorized page JavaScript", ["tab": text, "expression": text, "timeout_ms": integer], "expression"),
        tool("browser_screenshot", "Capture viewport or element", ["tab": text, "ref": text, "force": flag]),
        tool("browser_close", "Release browser session", [:]),
        tool("chrome_profile_auth_status", "Offline login hints", ["site": text,
            "profiles": array(text)], "site")
    ]
}
