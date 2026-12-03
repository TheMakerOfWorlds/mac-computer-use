import AppKit
import Darwin
import Foundation
import MCLContracts

enum LoginBundle {
    private static func brokerIdentifier(_ app: URL) -> String? {
        let expected = app.appendingPathComponent("Contents/MacOS/MacControlLanes")
        guard let bundle = Bundle(url: app), bundle.executableURL?.resolvingSymlinksInPath() == expected,
              FileManager.default.isExecutableFile(atPath: expected.path),
              let agent = bundle.object(forInfoDictionaryKey: "LSUIElement") as? NSNumber,
              CFGetTypeID(agent) == CFBooleanGetTypeID(), agent.boolValue else { return nil }
        return bundle.bundleIdentifier
    }

    static func enclosing(_ executable: URL, identify: (URL) -> String? = brokerIdentifier) throws -> URL {
        let path = executable.standardizedFileURL
        let helpers = path.deletingLastPathComponent(), contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard path.lastPathComponent == "lanes-login", helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
              app.pathExtension == "app", let id = identify(app), [MCLConstants.defaultBundleID, MCLConstants.devBundleID].contains(id) else {
            throw MCLError(code: .securityUnverified, message: "Unexpected enclosing application identity or helper path.")
        }
        return app
    }

    static func runningExecutable() throws -> URL {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { throw invalidPath }
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { throw invalidPath }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    private static var invalidPath: MCLError { MCLError(code: .securityUnverified, message: "Cannot locate the login helper.") }

    static func selfTest() throws -> [String: JSONValue] {
        let app = URL(fileURLWithPath: "/Fixture.app", isDirectory: true)
        let helper = app.appendingPathComponent("Contents/Helpers/lanes-login")
        for id in [MCLConstants.defaultBundleID, MCLConstants.devBundleID] {
            guard try enclosing(helper, identify: { _ in id }) == app else { throw invalidPath }
        }
        guard (try? enclosing(helper, identify: { _ in "unrelated.bundle" })) == nil,
              (try? enclosing(app.appendingPathComponent("Contents/MacOS/lanes-login"), identify: { _ in MCLConstants.defaultBundleID })) == nil,
              (try? enclosing(helper, identify: { _ in nil })) == nil else { throw invalidPath }
        let executable = try runningExecutable()
        let packaged = executable.pathComponents.contains(where: { $0.hasSuffix(".app") })
        if packaged { _ = try enclosing(executable) }
        return ["ok": .bool(true), "component": .string("lanes-login"), "bundleResolution": .bool(true),
                "bundleMode": .string(packaged ? "app" : "swiftpm")]
    }
}

@main enum LoginMain {
    @MainActor static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            if arguments == ["--self-test"] {
                print(String(decoding: try JSONEncoder().encode(LoginBundle.selfTest()), as: UTF8.self))
                return
            }
            guard arguments.isEmpty else { throw MCLError(code: .invalidRequest, message: "Usage: lanes-login [--self-test]") }
            let app = try LoginBundle.enclosing(LoginBundle.runningExecutable())
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            configuration.createsNewApplicationInstance = false
            configuration.promptsUserIfNeeded = false
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        } catch {
            let failure = error as? MCLError ?? MCLError(code: .brokerUnavailable, message: "Launch Services could not open the enclosing application.")
            if arguments == ["--self-test"] { print("{\"ok\":false,\"component\":\"lanes-login\"}") }
            FileHandle.standardError.write(Data("\(failure.code.rawValue): \(failure.message)\n".utf8))
            exit(failure.code == .invalidRequest ? EX_USAGE : EXIT_FAILURE)
        }
    }
}
