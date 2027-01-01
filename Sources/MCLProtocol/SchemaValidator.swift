import Foundation
import MCLContracts

func containsProtocolControl(_ text: String) -> Bool {
    text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.value == 0x2028 || $0.value == 0x2029 }
}

public enum SchemaValidator {
    static let browserFormFieldCount = 1...64
    private typealias Fields = [String: JSONValue]
    private static let identifiers: Set<String> = ["app", "window", "space", "ref", "root", "within", "at", "from", "to", "points", "tab", "since", "cursor", "receipt", "requestID", "foregroundGrant", "resume", "bundleId", "id", "role", "profiles", "site", "chord", "key", "url"]

    public static func validate(name: String, arguments: [String: JSONValue], lane: LaneKind = .unified) throws {
        if name == "inbox", lane == .desktop {
            return try validate(tool: CompactCatalog.writableInbox, arguments: arguments)
        }
        guard let tool = CompactCatalog.tools(for: lane).first(where: { $0.name == name }) else {
            throw invalid("Unknown tool for this lane.")
        }
        try validate(tool: tool, arguments: arguments)
    }

    static func validate(tool: MCPToolDefinition, arguments: [String: JSONValue]) throws {
        let name = tool.name
        let arguments = try DesktopArgumentNormalizer.normalize(tool: name, arguments: arguments)
        try check(.object(arguments), schema: tool.inputSchema, path: name, root: tool.inputSchema)
        switch name {
        case "inbox":
            try matrix(arguments, rules: [
                "help": ("", ""), "chats": ("", "q limit offset"), "texts": ("", "id q limit offset"),
                "boxes": ("", "q limit offset"), "mail": ("", "id q limit offset"),
                "thread": ("id", "limit offset"), "text": ("id", "q offset"), "read": ("id", "q offset"),
                "files": ("id", "part q limit offset"),
                "imessage": ("to body approved", ""), "sms": ("to body approved", ""),
                "email": ("to subject body approved", "from files")
            ])
            if arguments["op"] == .string("files") {
                try bound(arguments["part"], 1...1000, "part")
                if arguments["part"] == nil && arguments["q"] != nil { throw invalid("Select a part to search.") }
                if arguments["part"] != nil && arguments["limit"] != nil { throw invalid("limit is for listing files.") }
            }
            if arguments["to"] != nil {
                guard arguments["approved"] == .bool(true) else { throw invalid("Ask first unless user already authorized.") }
                guard let body = arguments["body"]?.stringValue, body.utf8.count <= 65536,
                      !body.contains("\0"), body.contains(where: { !$0.isWhitespace }) else { throw invalid("Invalid body.") }
                if let subject = arguments["subject"]?.stringValue,
                   subject.utf8.count > 998 || containsProtocolControl(subject) { throw invalid("Invalid subject.") }
                for key in ["to", "from"] {
                    if let value = arguments[key]?.stringValue, value.utf8.count > 320 { throw invalid("Address too long.") }
                }
                for file in arguments["files"]?.arrayValue ?? [] {
                    guard let path = file.stringValue, path.hasPrefix("/"), path.utf8.count < 1024,
                          !containsProtocolControl(path) else { throw invalid("Use absolute local file paths.") }
                }
            }
            try bound(arguments["id"], 1...Int.max, "id")
            try bound(arguments["limit"], 1...20, "limit")
            try bound(arguments["offset"], 0...10_000_000, "offset")
            if let q = arguments["q"]?.stringValue, q.isEmpty || q.utf8.count > 256 || q.contains("\0") {
                throw invalid("q needs 1...256 bytes without NUL.")
            }
        case "act":
            let hasReceipt = arguments["receipt"] != nil, hasWindow = arguments["window"] != nil
            guard hasReceipt != hasWindow else { throw invalid("act needs exactly one of receipt or window.") }
            let steps = arguments["steps"]?.arrayValue ?? arguments["steps"].map { [$0] } ?? []
            for (index, step) in steps.enumerated() { try validateStep(step.objectValue ?? [:], "steps[\(index)]") }
        case "manage": try manage(arguments)
        case "wait_for_user": try wait(arguments)
        case "observe":
            if let find = arguments["find"]?.objectValue, find.isEmpty || find.values.contains(.string("")) { throw invalid("find needs nonempty search fields.") }
            try bound(arguments["limit"], 1...200, "limit")
            try rectangle(arguments["image"]?["crop"], "image.crop")
            try bound(arguments["image"]?["maxEdge"], 128...1600, "image.maxEdge")
        case "verify_state": try verify(arguments)
        case "browser_tabs":
            try matrix(arguments, rules: ["list": ("", ""), "new": ("", "url"), "select": ("tab", ""), "close": ("tab", "")], tag: "action", common: "action")
            try webURL(arguments["url"])
        case "browser_navigate":
            guard (arguments["action"] == nil) != (arguments["url"] == nil) else { throw invalid("Supply either url or action.") }
            try webURL(arguments["url"])
        case "browser_snapshot": try bound(arguments["depth"], 1...32, "depth")
        case "browser_find":
            guard ["text", "role", "name"].contains(where: { arguments[$0]?.stringValue?.isEmpty == false }) else {
                throw invalid("Find needs text, role or name.")
            }
            if arguments["text"] != nil && arguments["name"] != nil { throw invalid("Supply text or name, not both.") }
            if let query = (arguments["text"] ?? arguments["name"])?.stringValue, query.isEmpty || query.utf8.count > 2048 { throw invalid("Find text needs 1...2048 bytes.") }
            try bound(arguments["limit"], 1...200, "limit")
        case "browser_act":
            try matrix(arguments, rules: ["click": ("ref", ""), "type": ("ref text", ""), "press": ("ref key", ""),
                "select": ("ref value", ""), "check": ("ref checked", ""), "hover": ("ref", ""), "fill_form": ("fields", "")], tag: "action", common: "action tab")
            if let key = arguments["key"]?.stringValue, key.utf8.count > 128 { throw invalid("key exceeds 128 bytes.") }
            try browserSelection(arguments)
            for (index, item) in (arguments["fields"]?.arrayValue ?? []).enumerated() {
                var field = item.objectValue ?? [:]; field["action"] = field["action"] ?? .string("type")
                try matrix(field, rules: ["type": ("ref value", ""), "select": ("ref value", ""), "check": ("ref checked", "")],
                           tag: "action", common: "action", path: "fields[\(index)]")
                try browserSelection(field)
            }
        case "browser_evaluate": try bound(arguments["timeout_ms"], 1...120_000, "timeout_ms")
        case "chrome_profile_auth_status":
            if let profiles = arguments["profiles"]?.arrayValue, !(1...64).contains(profiles.count) { throw invalid("profiles needs 1...64 names.") }
        default: break
        }
    }

    private static func browserSelection(_ fields: Fields) throws {
        if fields["action"] == .string("select"), let value = fields["value"]?.stringValue, value.utf8.count > 4096 { throw invalid("Selection exceeds 4096 bytes.") }
    }

    private static func validateStep(_ fields: Fields, _ path: String) throws {
        try matrix(fields, rules: ["click": ("at", "button count"), "type": ("text", "ref mode"), "press": ("chord", ""),
            "set_value": ("ref value", ""), "scroll": ("at dir", "ticks"), "drag": ("from to", "points"), "menu": ("path", ""),
            "ax": ("ref name", ""), "select_text": ("ref text", "prefix suffix edge"), "hover": ("at", "")], path: path)
        for key in ["at", "from", "to"] { try point(fields[key], "\(path).\(key)") }
        if let points = fields["points"]?.arrayValue {
            for (index, value) in points.enumerated() { try point(value, "\(path).points[\(index)]") }
        }
        try bound(fields["count"], 1...3, "\(path).count"); try bound(fields["ticks"], 1...100, "\(path).ticks")
        if let chord = fields["chord"]?.stringValue, chord.utf8.count > 64 { throw invalid("\(path).chord too long.") }
        if let parts = fields["path"]?.arrayValue, !(1...8).contains(parts.count) { throw invalid("\(path).path needs 1...8 items.") }
        if let action = fields["name"]?.stringValue, action.isEmpty {
            throw invalid("\(path).name is empty.")
        }
        if fields["op"] == .string("select_text"), fields["text"] == .string("") { throw invalid("\(path).text is empty.") }
    }

    private static func manage(_ fields: Fields) throws {
        try matrix(fields, rules: ["app.list": ("", "all"), "app.launch": ("app", ""), "app.quit": ("app", ""),
            "window.list": ("", "app all"), "window.geometry": ("window", "geometry"), "window.close": ("window", ""),
            "window.minimize": ("window", ""), "window.restore": ("window", ""), "window.zoom": ("window", ""),
            "window.focus": ("window", "foregroundGrant"), "window.place": ("window space", ""), "space.list": ("", ""),
            "clipboard.read": ("", ""), "clipboard.write": ("text", "foregroundGrant")], common: "op requestID")
        if let app = fields["app"]?.stringValue, app.isEmpty {
            throw invalid("app cannot be empty.")
        }
        if let geometry = fields["geometry"]?.objectValue {
            guard !geometry.isEmpty else { throw invalid("geometry cannot be empty.") }
            for key in ["x", "y"] { try bound(geometry[key], Int(Int32.min)...Int(Int32.max), "geometry.\(key)") }
            for key in ["width", "height"] { try bound(geometry[key], 1...Int(Int32.max), "geometry.\(key)") }
        }
    }

    private static func point(_ value: JSONValue?, _ path: String) throws {
        guard let value else { return }
        if let pair = DesktopPointToken.integerPair(value) ?? DesktopPointToken.numericString(value) {
            guard (Int(Int32.min)...Int(Int32.max)).contains(pair.0), (Int(Int32.min)...Int(Int32.max)).contains(pair.1) else {
                throw invalid("\(path) outside signed screen coordinates.")
            }
            return
        }
        if value.stringValue != nil { return }
        if let decoded = DesktopPointToken.object(value) {
            guard decoded.imageID == nil || decoded.space == "image" else { throw invalid("Invalid \(path) point object.") }
            guard (Int(Int32.min)...Int(Int32.max)).contains(decoded.x), (Int(Int32.min)...Int(Int32.max)).contains(decoded.y) else {
                throw invalid("\(path) outside signed screen coordinates.")
            }
            return
        }
        throw invalid("Invalid \(path) point.")
    }

    private static func wait(_ fields: Fields) throws {
        if fields["resume"] != nil, fields.count != 1 { throw invalid("resume must appear alone.") }
        try bound(fields["timeoutSec"], 1...3600, "timeoutSec")
        guard let until = fields["until"]?.objectValue else { return }
        try matrix(until, rules: ["idle": ("", "idleSec"), "window_closed": ("window", ""), "app_frontmost": ("bundleId", ""),
            "permission_granted": ("permission", "")], tag: "kind", common: "kind", path: "until")
        try bound(until["idleSec"], 1...60, "until.idleSec")
    }

    private static func verify(_ fields: Fields) throws {
        try bound(fields["timeoutMs"], 100...10000, "timeoutMs")
        guard let expect = fields["expect"]?.objectValue, !expect.isEmpty else { throw invalid("expect needs a predicate.") }
        if expect["windowExists"] == .bool(false), expect.count != 1 { throw invalid("Absent window cannot have other predicates.") }
        try rectangle(expect["bounds"], "expect.bounds", signedOrigin: true)
        if let elements = expect["elements"]?.arrayValue {
            guard (1...6).contains(elements.count) else { throw invalid("expect.elements needs 1...6 items.") }
            for element in elements {
                guard let match = element["match"]?.objectValue, !match.isEmpty, !match.values.contains(.string("")), let predicates = element.objectValue, predicates.count >= 2,
                      !(element["exists"] == .bool(false) && predicates.count > 2) else { throw invalid("Invalid element predicate.") }
            }
        }
    }

    private static func matrix(_ fields: Fields, rules: [String: (String, String)], tag: String = "op", common: String = "op", path: String = "arguments") throws {
        guard let operation = fields[tag]?.stringValue, let rule = rules[operation] else { throw invalid("\(path).\(tag) is invalid.") }
        let required = Set(rule.0.split(separator: " ").map(String.init))
        let allowed = required.union((rule.1 + " " + common).split(separator: " ").map(String.init))
        if let missing = required.subtracting(fields.keys).sorted().first { throw invalid("\(path).\(missing) required for \(operation).") }
        if let extra = Set(fields.keys).subtracting(allowed).sorted().first { throw invalid("\(path).\(extra) not allowed for \(operation).") }
    }

    private static func invalid(_ message: String) -> MCLError { MCLError(code: .invalidRequest, message: message) }

    private static func webURL(_ value: JSONValue?) throws {
        guard let string = value?.stringValue else { return }
        guard !string.isEmpty, !containsProtocolControl(string),
              let url = URL(string: string), let scheme = url.scheme, !scheme.isEmpty else {
            throw invalid("url must be a valid URL.")
        }
    }

    private static func rectangle(_ value: JSONValue?, _ path: String, signedOrigin: Bool = false) throws {
        guard let coords = value?.arrayValue else { return }
        guard coords.count == 4 else { throw invalid("\(path) needs [x,y,width,height].") }
        for (index, coord) in coords.enumerated() {
            try bound(coord, (index > 1 ? 1 : (signedOrigin ? Int(Int32.min) : 0))...Int(Int32.max), path)
        }
    }

    private static func bound(_ value: JSONValue?, _ range: ClosedRange<Int>, _ path: String) throws {
        guard let value else { return }
        guard let number = exactInteger(value), range.contains(number) else { throw invalid("\(path) outside \(range).") }
    }

    private static func exactInteger(_ value: JSONValue) -> Int? {
        switch value { case .int(let number): Int(exactly: number); case .double(let number): Int(exactly: number); default: nil }
    }

    private static func check(_ value: JSONValue, schema: JSONValue, path: String, key: String = "", root: JSONValue) throws {
        if let ref = schema["$ref"]?.stringValue {
            if ref == "#p", let anchored = root["properties"]?["steps"]?["oneOf"]?.arrayValue?.first?["properties"]?["at"], anchored["$anchor"] == .string("p") {
                try check(value, schema: anchored, path: path, key: key, root: root); return
            }
            guard ref.hasPrefix("#/") else { throw invalid("Unresolved schema for \(path).") }
            var target = root
            for segment in ref.dropFirst(2).split(separator: "/") {
                if let child = target[String(segment)] { target = child }
                else if let items = target.arrayValue, let index = Int(segment), items.indices.contains(index) { target = items[index] }
                else { throw invalid("Unresolved schema for \(path).") }
            }
            try check(value, schema: target, path: path, key: key, root: root); return
        }
        if let alternatives = schema["oneOf"]?.arrayValue {
            let matches = alternatives.filter { (try? check(value, schema: $0, path: path, key: key, root: root)) != nil }
            guard matches.count == 1 else { throw invalid("Invalid \(path).") }
            return
        }
        if let values = schema["enum"]?.arrayValue {
            guard values.contains(value) else { throw invalid("Invalid \(path).") }; return
        }
        let type = schema["type"]
        func accepts(_ name: String) -> Bool { type == .string(name) || type?.arrayValue?.contains(.string(name)) == true }
        let fits: Bool
        switch value {
        case .string(let string):
            fits = accepts("string")
            guard string.utf8.count <= 1_048_576,
                  !string.isEmpty || ["text", "value", "prefix", "suffix", "label"].contains(key) else { throw invalid("Invalid length for \(path).") }
            if identifiers.contains(key), containsProtocolControl(string),
               !(["at", "from", "to", "points"].contains(key) && DesktopPointToken.numericString(value) != nil) { throw invalid("Invalid control character in \(path).") }
        case .int, .double:
            fits = (accepts("integer") && exactInteger(value) != nil) || (accepts("number") && value.doubleValue?.isFinite == true)
        case .bool: fits = accepts("boolean")
        case .object(let fields):
            fits = accepts("object")
            if fits {
                let properties = schema["properties"]?.objectValue ?? [:]
                for field in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where fields[field] == nil { throw invalid("Missing \(path).\(field).") }
                for (field, child) in fields {
                    guard let shape = properties[field] else { throw invalid("Unknown field in \(path): \(field.prefix(80)).") }
                    try check(child, schema: shape, path: "\(path).\(field)", key: field, root: root)
                }
            }
        case .array(let items):
            fits = accepts("array")
            if fits, let shape = schema["items"] {
                let min = schema["minItems"]?.intValue ?? 0, max = schema["maxItems"]?.intValue ?? 64
                guard (min...max).contains(items.count) else { throw invalid("\(path) needs \(min)...\(max) items.") }
                for (index, child) in items.enumerated() { try check(child, schema: shape, path: "\(path)[\(index)]", key: key, root: root) }
            }
        case .null: fits = false
        }
        guard fits else { throw invalid("Wrong type for \(path).") }
    }
}

