import Darwin
import Foundation
import MCLContracts

enum BrokerLaunch: Equatable {
    case version, selfTest, inboxTask, host, guest(UInt32)

    static func parse(_ arguments: [String]) throws -> Self {
        switch arguments {
        case []: return .host
        case ["--version"]: return .version
        case ["--self-test"]: return .selfTest
        case [InboxTask.flag]: return .inboxTask
        default: break
        }
        var role: BrokerRole?, port: UInt32?
        var iterator = arguments.makeIterator()
        while let flag = iterator.next(), let value = iterator.next() {
            switch flag {
            case "--role" where role == nil: guard let parsed = BrokerRole(rawValue: value) else { throw badFlags }; role = parsed
            case "--vsock-port" where port == nil:
                guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), let parsed = UInt32(value),
                      parsed > 0, parsed < UInt32.max else { throw badFlags }
                port = parsed
            default: throw badFlags
            }
        }
        guard arguments.count.isMultiple(of: 2) else { throw badFlags }
        if role == .host, port == nil { return .host }
        if role == .guest, let port { return .guest(port) }
        throw badFlags
    }

    private static var badFlags: MCLError {
        MCLError(code: .invalidRequest, message: "Usage: MacControlLanes [--version | --self-test | --role guest --vsock-port N]")
    }
}

struct BrokerIdentity {
    let bundleID: String
    let version: String
    let packaged: Bool

    static func inspect() throws -> Self {
        guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath(), path.lastPathComponent == "MacControlLanes" else { throw invalid }
        let directory = path.deletingLastPathComponent()
        if directory.lastPathComponent != "MacOS", !path.pathComponents.contains(where: { $0.hasSuffix(".app") }) {
            return Self(bundleID: MCLConstants.devBundleID, version: MCLConstants.contractVersion, packaged: false)
        }
        let contents = directory.deletingLastPathComponent(), app = contents.deletingLastPathComponent()
        guard directory.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents", app.pathExtension == "app",
              let bundle = Bundle(url: app), let id = bundle.bundleIdentifier,
              [MCLConstants.defaultBundleID, MCLConstants.devBundleID].contains(id),
              bundle.executableURL?.resolvingSymlinksInPath() == path,
              let agent = bundle.object(forInfoDictionaryKey: "LSUIElement") as? NSNumber,
              CFGetTypeID(agent) == CFBooleanGetTypeID(), agent.boolValue,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty else { throw invalid }
        return Self(bundleID: id, version: version, packaged: true)
    }

    private static var invalid: MCLError { MCLError(code: .securityUnverified, message: "Unexpected broker bundle identity or layout.") }

    func configDirectory() throws -> URL {
        if let path = ProcessInfo.processInfo.environment["MCL_STATE_DIR"] {
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw Self.invalid }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent(bundleID, isDirectory: true)
    }
}

struct GuestService: Sendable {
    typealias OpenClient = @MainActor @Sendable (_ verifiedHostKey: Data) throws -> BrokerConnection
    typealias Serve = @Sendable (_ port: UInt32, _ openClient: @escaping OpenClient) async throws -> Void
    let serveAuthenticated: Serve

    @MainActor func run(port: UInt32, runtime: BrokerRuntime) async throws {
        guard runtime.state.snapshot().role == .guest else { throw BrokerState.denied }
        try await serveAuthenticated(port) { publicKey in try runtime.acceptVerifiedGuestHost(publicKey: publicKey) }
    }

    #if !MCL_INTEGRATED_TRANSPORTS
    static let installed = Self { _, _ in
        throw MCLError(code: .setupRequired, message: "An enrolled, authenticated guest vsock transport is required. No listener was opened.")
    }
    #endif
}
