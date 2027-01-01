import AppKit
import Darwin
import Foundation
import MCLContracts

@main
enum BrokerMain {
    @MainActor static func main() async {
        do {
            let mode = try BrokerLaunch.parse(Array(CommandLine.arguments.dropFirst()))
            let identity = try BrokerIdentity.inspect()
            switch mode {
            case .version:
                print("MacControlLanes \(identity.version) (contract \(MCLConstants.contractVersion))")
            case .selfTest:
                let result = try await BrokerSelfTest.run(identity: identity)
                print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
            case .inboxTask:
                InboxTask.serve()
            case .guest(let port):
                let runtime = try makeRuntime(identity, role: .guest)
                try await GuestService.installed.run(port: port, runtime: runtime)
            case .host:
                let runtime = try makeRuntime(identity, role: .host)
                try runMenu(runtime: runtime, identity: identity)
            }
        } catch {
            let failure = error as? MCLError ?? MCLError(code: .internalError, message: "Broker initialization failed.")
            if CommandLine.arguments.dropFirst().elementsEqual(["--self-test"]) {
                let result: [String: JSONValue] = ["ok": .bool(false), "component": .string("MacControlLanesApp"), "error": .string(failure.code.rawValue)]
                if let data = try? JSONEncoder().encode(result) { print(String(decoding: data, as: UTF8.self)) }
            }
            FileHandle.standardError.write(Data("\(failure.code.rawValue): \(failure.message)\n".utf8))
            exit(failure.code == .invalidRequest ? EX_USAGE : EXIT_FAILURE)
        }
    }

    @MainActor private static func makeRuntime(_ identity: BrokerIdentity, role: BrokerRole) throws -> BrokerRuntime {
        let directory = try identity.configDirectory()
        #if MCL_INTEGRATED_TRANSPORTS
        let dependencies = try BrokerDependencies.integrated(directory: directory, role: role)
        #else
        let dependencies = BrokerDependencies.standalone
        #endif
        return try BrokerRuntime(directory: directory, role: role, dependencies: dependencies, bundleID: identity.bundleID)
    }

    @MainActor private static func runMenu(runtime: BrokerRuntime, identity: BrokerIdentity) throws {
        #if MCL_INTEGRATED_TRANSPORTS
        let host = try HostSocketService(runtime: runtime, path: HostSocketService.defaultPath())
        host.start()
        defer { host.stop() }
        #endif
        let configPath = ProcessInfo.processInfo.environment["MCL_CONFIG_DIR"] ?? NSHomeDirectory() + "/.config/mac-control-lanes"
        if configPath.hasPrefix("/") {
            _ = try? runtime.state.ensureLocalCLIPaired(config: URL(fileURLWithPath: configPath, isDirectory: true))
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = MenuBarController(runtime: runtime, bundleID: identity.bundleID)
        DispatchQueue.main.async {
            Task { @MainActor in
                await runtime.refreshStatus()
                controller.presentOnboardingIfNeeded()
            }
        }
        withExtendedLifetime(controller) { app.run() }
    }
}
