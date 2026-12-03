import Darwin
import Foundation
import MCLContracts
import Testing
@testable import MacControlLanesApp

@Suite("Pairing atomicity")
struct PairingAtomicityTests {
    @MainActor
    @Test func failedLedgerSaveLeavesExistingLocalCLITokenUntouched() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcl-pair-atomic-\(UUID().uuidString)", isDirectory: true)
        let storeDir = root.appendingPathComponent("state", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer {
            _ = chmod(storeDir.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }

        let store = try PairingStore(directory: storeDir)
        let state = try BrokerState(role: .host, store: store)
        try state.pairLocalCLI(config: configDir)

        let tokenURL = configDir.appendingPathComponent("clients/lanesctl.token")
        let originalToken = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(state.authenticate(clientID: "lanesctl", token: originalToken))

        // Make the pairing store directory read-only so saving the updated ledger fails.
        #expect(chmod(storeDir.path, 0o500) == 0)
        #expect(throws: Error.self) {
            try state.pairLocalCLI(config: configDir)
        }
        #expect(chmod(storeDir.path, 0o700) == 0)

        // Existing CLI token file and broker authentication must remain intact.
        let tokenAfterFailure = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(tokenAfterFailure == originalToken)
        #expect(state.authenticate(clientID: "lanesctl", token: originalToken))
    }

    @MainActor
    @Test func localCLIIsPairedAutomaticallyOnlyWhenItHasNoWorkingToken() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcl-pair-auto-\(UUID().uuidString)", isDirectory: true)
        let storeDir = root.appendingPathComponent("state", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try BrokerState(role: .host, store: try PairingStore(directory: storeDir))
        let tokenURL = configDir.appendingPathComponent("clients/lanesctl.token")
        func token() throws -> String { try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) }

        #expect(try state.ensureLocalCLIPaired(config: configDir))
        let first = try token()
        #expect(state.authenticate(clientID: "lanesctl", token: first))
        #expect(try !state.ensureLocalCLIPaired(config: configDir))  // working token: nothing changes
        #expect(try token() == first)

        try FileManager.default.removeItem(at: tokenURL)  // credential lost: re-paired, old token revoked
        #expect(try state.ensureLocalCLIPaired(config: configDir))
        #expect(try token() != first)
        #expect(!state.authenticate(clientID: "lanesctl", token: first))
    }

    @MainActor
    @Test func failedTokenInstallRollsBackPersistedLedger() throws {
        struct TokenWriteError: Error {}
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcl-pair-rollback-\(UUID().uuidString)", isDirectory: true)
        let storeDir = root.appendingPathComponent("state", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        var store: PairingStore? = try PairingStore(directory: storeDir)
        var state: BrokerState? = try BrokerState(role: .host, store: store!)
        try state!.pairLocalCLI(config: configDir)

        let tokenURL = configDir.appendingPathComponent("clients/lanesctl.token")
        let originalToken = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(state!.authenticate(clientID: "lanesctl", token: originalToken))

        #expect(throws: TokenWriteError.self) {
            try state!.pairLocalCLI(config: configDir) { _, _ in throw TokenWriteError() }
        }

        // In-memory state and token file still accept the original token.
        #expect(state!.authenticate(clientID: "lanesctl", token: originalToken))
        let tokenAfterFailure = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(tokenAfterFailure == originalToken)

        // Release ownership lock before simulating broker restart.
        state = nil
        store = nil

        // Persisted ledger reloaded on restart must also still accept the original token.
        let reloadedStore = try PairingStore(directory: storeDir)
        let reloadedState = try BrokerState(role: .host, store: reloadedStore)
        #expect(reloadedState.authenticate(clientID: "lanesctl", token: originalToken))
    }
}
