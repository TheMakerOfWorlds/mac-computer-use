import Darwin
import Foundation
import MCLContracts

@main
struct LanesCTL {
    static func main() async {
        do { let code = try await run(); exit(code) }
        catch { try? FileHandle.standardError.write(contentsOf: Data("lanesctl: \(error)\n".utf8)); exit(1) }
    }

    private static func run() async throws -> Int32 {
        let command = try CLIParser.parse(Array(CommandLine.arguments.dropFirst()))
        let paths = RuntimePaths(), diagnostics = Diagnostics(paths: paths)
        switch command {
        case .help: print(CLIParser.usage)
        case .version: print("lanesctl \(MCLConstants.contractVersion) (contract \(MCLConstants.contractVersion))")
        case .selfTest:
            let result = try await diagnostics.selfTest(); try output(result); return result["ok"] == .bool(true) ? 0 : 1
        case .status(let json, let path):
            let result = try diagnostics.status(paths.loadConfig(path))
            if json { try output(result) }
            else { for (key, value) in (result.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) { print("\(key): \(value.stringValue ?? WireJSON.text(value))") } }
        case .doctor(let json, let config, let state):
            let result = diagnostics.doctor(config: config, state: state)
            if json { try output(result) }
            else { for check in result["checks"]?.arrayValue ?? [] { print("[\(check["status"]?.stringValue ?? "?")] \(check["name"]?.stringValue ?? "?"): \(check["detail"]?.stringValue ?? "")") } }
            return result["ok"] == .bool(true) ? 0 : 1
        case .vm(let args):
            guard let helper = paths.vmHelper else { throw CLIError("lanes-vm not installed beside lanesctl or in Contents/Helpers") }; try Invocation(helper, args).exec()
        case .remote(let op, let id, let lane, let path, let json):
            let entries = try paths.loadConfig(path).entries("remotes")
            if let id {
                guard let table = entries[id] else { throw CLIError("Unknown remote: \(id)") }
                try Remote(table).ssh(check: op == "check", lane: lane).exec()
            }
            let ids = entries.keys.sorted()
            if json { try output(.object(["remotes": .array(ids.map(JSONValue.string))])) } else { for id in ids { print(id) } }
        case .lockedUse(let operation):
            return try LockedUseTool(paths: paths).run(operation)
        case .mcp(let lane, let surface, let engine, let fixture, let socket):
            if let fixture {
                guard surface != .compat else { throw CLIError("Offline fixtures serve the compact surface only") }
                var server = try StandaloneProviderFactory.fixture(fixture, lane: lane)
                signal(SIGPIPE, SIG_IGN); try await server.serve(); return 0
            }
            let config = try paths.loadConfig()
            if (engine ?? (socket == nil ? config.engine : .native)) == .compat {
                let invocation = try paths.compat(config.compatArguments(lane), named: lane)
                if let legacy = paths.environment["MCL_V1_CONFIG_DIR"] { guard setenv("MCL_CONFIG_DIR", legacy, 1) == 0 else { throw CLIError("Cannot select legacy config directory") } }
                try invocation.exec()
            }
            signal(SIGPIPE, SIG_IGN); signal(SIGINT, SIG_DFL); signal(SIGTERM, SIG_DFL)
            try SocketRelay.withConnection(socket ?? paths.socketPath()) { fd in
                try SocketRelay.authenticate(fd, lane: lane, surface: surface ?? config.surface, paths: paths)
                try SocketRelay.relay(fd)
            }
        }
        return 0
    }

    private static func output(_ value: JSONValue) throws {
        var bytes = try WireJSON.data(value); bytes.append(10); try FileHandle.standardOutput.write(contentsOf: bytes)
    }
}
