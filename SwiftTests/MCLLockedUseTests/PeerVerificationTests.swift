import Darwin
import Foundation
import MCLLockedUse
import Security
import Testing

@Suite struct PeerVerificationTests {
    private struct StubPeer: PeerVerifying {
        let accepted: Int32
        func verify(socket: Int32) throws {
            guard socket == accepted else { throw PeerCodeSignatureVerifier.VerificationError.invalidSignature }
        }
    }

    @Test func requirementCompilesAndRejectsInjectedValues() throws {
        let identifier = "com.example.guardian", team = "ABCDE12345"
        let requirement = try PeerCodeSignatureVerifier.designatedRequirement(identifier: identifier, teamID: team)
        var text: CFString?
        #expect(SecRequirementCopyString(requirement, [], &text) == errSecSuccess)
        let expression = try #require(text as String?)
        for fragment in [identifier, team, "anchor apple generic", "100.6.1.13", "100.6.2.6"] {
            #expect(expression.contains(fragment))
        }
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.invalidIdentity) {
            try PeerCodeSignatureVerifier.designatedRequirement(identifier: "test\" or true", teamID: team)
        }
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.invalidIdentity) {
            try PeerCodeSignatureVerifier.designatedRequirement(identifier: identifier, teamID: "abc")
        }
        let verifier = try PeerCodeSignatureVerifier(identifier: identifier, teamID: team, allowedUIDs: [geteuid()])
        #expect(!verifier.allowAdHocForDevelopment)
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.invalidSocket) { try verifier.verify(socket: -1) }
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.invalidIdentity) {
            try PeerCodeSignatureVerifier(identifier: identifier, teamID: team, allowedUIDs: [geteuid()], allowAdHocForDevelopment: true)
        }
    }

    @Test func canSubstituteOfflinePeerPolicy() throws {
        let verifier: any PeerVerifying = StubPeer(accepted: 12)
        try verifier.verify(socket: 12)
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.invalidSignature) { try verifier.verify(socket: 13) }
    }

    @Test func rejectsWrongUserAndUntrustedCodeOnAnAcceptedSocket() throws {
        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try #require(mkdir(directory.path, 0o700) == 0)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("peer.sock").path.utf8CString
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        try #require(path.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withUnsafeBytes { source in destination.copyMemory(from: source) }
        }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { _ = close(listener) }
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(client >= 0)
        defer { _ = close(client) }
        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                let size = socklen_t(MemoryLayout<sockaddr_un>.size)
                try #require(bind(listener, address, size) == 0)
                try #require(listen(listener, 1) == 0)
                try #require(connect(client, address, size) == 0)
            }
        }
        let peer = accept(listener, nil, nil)
        try #require(peer >= 0)
        defer { _ = close(peer) }
        let wrongUser = try PeerCodeSignatureVerifier(identifier: "com.example.untrusted", teamID: "ABCDE12345", allowedUIDs: [.max])
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.wrongUser) { try wrongUser.verify(socket: peer) }
        let live = try PeerCodeSignatureVerifier(identifier: "com.example.untrusted", teamID: "ABCDE12345", allowedUIDs: [geteuid()])
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.invalidSignature) { try live.verify(socket: peer) }
    }

    @Test func adHocVerifierAllowsNilTeamWithPinnedCDHashAndRejectsWithoutAdHoc() throws {
        let hash = Data(repeating: 0xAB, count: 20)
        let adhoc = try PeerCodeSignatureVerifier(
            identifier: "com.example.dev", teamID: nil, allowedUIDs: [geteuid()],
            allowAdHocForDevelopment: true, developmentCDHash: hash
        )
        #expect(adhoc.allowAdHocForDevelopment && adhoc.teamID == nil)
        #expect(throws: PeerCodeSignatureVerifier.VerificationError.invalidIdentity) {
            try PeerCodeSignatureVerifier(identifier: "com.example.dev", teamID: nil, allowedUIDs: [geteuid()])
        }
        #expect(CodeSignatureIdentity.isValidTeamID("ABCDE12345"))
        #expect(!CodeSignatureIdentity.isValidTeamID("short"))
        #expect(!CodeSignatureIdentity.isValidTeamID("lowercase1"))
    }
}
