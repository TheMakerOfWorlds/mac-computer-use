import Foundation
import MCLContracts

/// Pure data-in/data-out transformation of the `system.login.screensaver` right.
///
/// The installed shape is a `k-of-n: 1` rule whose first delegate is the locked-use subrule and whose second
/// delegate is the original rule, so the original policy (password/Touch ID UI) still decides when no lease
/// exists. The subrule pins `tries = 1`: without it authd retries a denying mechanism up to 10,000 times
/// (see research note 16b). Only a single original delegate is accepted: wrapping several AND-ed delegates in
/// `k-of-n: 1` would silently weaken them to OR.
public enum AuthorizationDBTransform {
    public static let rightName = "system.login.screensaver"
    public static let subruleComment = "Mac Control Lanes opt-in temporary locked-use unlock"
    /// Bookkeeping keys authd rewrites on every `authorizationdb write`; ignored for drift comparison.
    public static let volatileKeys: Set<String> = ["created", "modified", "version"]
    private static let maximumPlistBytes = 128 * 1024

    public enum TransformError: Error, Equatable, Sendable {
        case invalidPlist
        case unexpectedClass(String?)
        case missingRule
        case unsupportedRuleShape
        case alreadyApplied
    }

    public static func subruleDefinition() -> [String: Any] {
        [
            "class": "evaluate-mechanisms",
            "mechanisms": [MCLConstants.authPluginMechanismName],
            "tries": 1,
            "shared": false,
            "allow-root": false,
            "comment": subruleComment,
        ]
    }

    public static func subrulePlistData() throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: subruleDefinition(), format: .xml, options: 0)
    }

    public static func apply(toScreensaverPlistData data: Data) throws -> (updatedScreensaver: Data, subrule: Data) {
        var dictionary = try parse(data)
        guard dictionary["class"] as? String == "rule" else {
            throw TransformError.unexpectedClass(dictionary["class"] as? String)
        }
        if isApplied(dictionary) { throw TransformError.alreadyApplied }
        let original: String
        switch dictionary["rule"] {
        case let rule as String:
            original = rule
        case let rules as [Any]:
            guard rules.count == 1, let rule = rules[0] as? String else { throw TransformError.unsupportedRuleShape }
            original = rule
        case nil:
            throw TransformError.missingRule
        default:
            throw TransformError.unsupportedRuleShape
        }
        guard !original.isEmpty else { throw TransformError.missingRule }
        guard original != MCLConstants.lockedUseSubruleName else { throw TransformError.alreadyApplied }
        // An existing threshold or mechanism list means the right is not the stock delegating shape.
        guard dictionary["k-of-n"] == nil, dictionary["mechanisms"] == nil else { throw TransformError.unsupportedRuleShape }
        dictionary["k-of-n"] = 1
        dictionary["rule"] = [MCLConstants.lockedUseSubruleName, original]
        let updated = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
        return (updated, try subrulePlistData())
    }

    public static func isApplied(_ plistData: Data) -> Bool {
        guard let dictionary = try? parse(plistData) else { return false }
        return isApplied(dictionary)
    }

    /// True when the installed right equals the expected applied right, ignoring authd bookkeeping keys.
    public static func verifyMatchesInstalled(_ currentPlistData: Data, expectedApplied: Data) -> Bool {
        guard let current = try? parse(currentPlistData), let expected = try? parse(expectedApplied),
            isApplied(current), isApplied(expected)
        else { return false }
        return NSDictionary(dictionary: stripVolatile(current)).isEqual(to: stripVolatile(expected))
    }

    /// True when two authorization right plists are equivalent, ignoring authd bookkeeping keys.
    public static func rightsMatch(_ currentPlistData: Data, _ expectedPlistData: Data) -> Bool {
        guard let current = try? parse(currentPlistData), let expected = try? parse(expectedPlistData) else {
            return false
        }
        return NSDictionary(dictionary: stripVolatile(current)).isEqual(to: stripVolatile(expected))
    }

    public static func diffSummary(original: Data, updated: Data, subrule: Data) -> String {
        guard let before = try? parse(original), let after = try? parse(updated), let rule = try? parse(subrule) else {
            return "authorizationdb diff unavailable: unreadable plist"
        }
        var lines = ["--- \(rightName) (current)", "+++ \(rightName) (locked use)"]
        for key in Set(before.keys).union(after.keys).sorted() {
            let old = before[key].map(render), new = after[key].map(render)
            switch (old, new) {
            case let (old?, new?) where old == new: lines.append("  \(key) = \(old)")
            default:
                if let old { lines.append("- \(key) = \(old)") }
                if let new { lines.append("+ \(key) = \(new)") }
            }
        }
        lines.append("+++ \(MCLConstants.lockedUseSubruleName) (new right)")
        for key in rule.keys.sorted() { lines.append("+ \(key) = \(render(rule[key]!))") }
        return lines.joined(separator: "\n")
    }

    // MARK: - Helpers

    private static func parse(_ data: Data) throws -> [String: Any] {
        guard !data.isEmpty, data.count <= maximumPlistBytes,
            let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw TransformError.invalidPlist }
        return dictionary
    }

    private static func isApplied(_ dictionary: [String: Any]) -> Bool {
        guard dictionary["class"] as? String == "rule", let rules = dictionary["rule"] as? [String] else { return false }
        return rules.first == MCLConstants.lockedUseSubruleName && (dictionary["k-of-n"] as? NSNumber)?.intValue == 1
    }

    private static func stripVolatile(_ dictionary: [String: Any]) -> [String: Any] {
        dictionary.filter { !volatileKeys.contains($0.key) }
    }

    private static func render(_ value: Any) -> String {
        switch value {
        case let string as String: return "\"\(string)\""
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return number.boolValue ? "true" : "false"
        case let number as NSNumber: return number.stringValue
        case let array as [Any]: return "[" + array.map(render).joined(separator: ", ") + "]"
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        case let dictionary as [String: Any]:
            return "{" + dictionary.keys.sorted().map { "\($0): \(render(dictionary[$0]!))" }.joined(separator: ", ") + "}"
        default: return String(describing: value)
        }
    }
}

/// Coordinates rollback after a failed locked-use install, keeping the backup unless
/// `system.login.screensaver` was verified restored to the original rule.
public enum AuthorizationDBInstallRollback {
    public struct Outcome: Equatable, Sendable {
        public let backupKept: Bool
        public let backupPath: String
        public let restoreError: String?

        public init(backupKept: Bool, backupPath: String, restoreError: String?) {
            self.backupKept = backupKept
            self.backupPath = backupPath
            self.restoreError = restoreError
        }
    }

    public static func rollback(
        original: Data,
        wroteScreensaver: Bool,
        wroteSubrule: Bool,
        copiedPlugin: Bool,
        backupPath: String,
        writeScreensaver: (Data) throws -> Void,
        readScreensaver: () throws -> Data,
        removeSubrule: () throws -> Void,
        removePlugin: () throws -> Void,
        removeBackup: () -> Void
    ) -> Outcome {
        var screensaverRestored = !wroteScreensaver
        var restoreError: String?

        if wroteScreensaver {
            do {
                try writeScreensaver(original)
                let readBack = try readScreensaver()
                if AuthorizationDBTransform.rightsMatch(readBack, original) {
                    screensaverRestored = true
                } else {
                    restoreError = "restored \(AuthorizationDBTransform.rightName) did not match the original rule"
                }
            } catch {
                restoreError = String(describing: error)
            }
        }

        if wroteSubrule { try? removeSubrule() }
        if copiedPlugin { try? removePlugin() }

        if screensaverRestored {
            removeBackup()
            return Outcome(backupKept: false, backupPath: backupPath, restoreError: nil)
        }
        return Outcome(backupKept: true, backupPath: backupPath, restoreError: restoreError)
    }
}
