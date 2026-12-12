import Darwin
import Foundation
import Security
import Testing

@testable import BerryMCPRelay

@Suite("Relay peer check")
struct RelayPeerCheckTests {
    /// The team the test process is signed with, nil for an ad hoc signature,
    /// which carries none.
    private static func ownTeam() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        return RelayPeerCheck.teamIdentifier(of: me)
    }

    /// The process's own designated requirement: one its peer, itself, meets.
    private static func ownRequirement() throws -> String {
        var me: SecCode?
        #expect(SecCodeCopySelf([], &me) == errSecSuccess)
        var staticMe: SecStaticCode?
        #expect(SecCodeCopyStaticCode(try #require(me), [], &staticMe) == errSecSuccess)
        var requirement: SecRequirement?
        #expect(SecCodeCopyDesignatedRequirement(try #require(staticMe), [], &requirement) == errSecSuccess)
        var text: CFString?
        #expect(SecRequirementCopyString(try #require(requirement), [], &text) == errSecSuccess)
        return try #require(text) as String
    }

    /// A connected pair of sockets whose peer is this process.
    private static func socketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return (fds[0], fds[1])
    }

    @Test func requirementAloneAdmitsThePeer() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        let check = try RelayPeerCheck(requirement: Self.ownRequirement(), teamIdentifier: nil)
        #expect(check.admits(a))
    }

    @Test func teamMismatchIsRefused() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        // The requirement is met, so only the team can refuse the peer. A
        // team that is not the test process's own, or any team at all for an
        // ad hoc signature, must refuse it.
        let other = Self.ownTeam() == "AAAAAAAAAA" ? "BBBBBBBBBB" : "AAAAAAAAAA"
        let check = try RelayPeerCheck(requirement: Self.ownRequirement(), teamIdentifier: other)
        #expect(!check.admits(a))
    }

    @Test func matchingTeamIsAdmitted() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        let requirement = try Self.ownRequirement()
        if let team = Self.ownTeam() {
            #expect(try RelayPeerCheck(requirement: requirement, teamIdentifier: team).admits(a))
        } else {
            // An ad hoc signature has no team to read back, so a reader
            // that reports one stands in for a team-signed peer.
            let check = try RelayPeerCheck(requirement: requirement, teamIdentifier: "TEAMID0001") { _ in "TEAMID0001" }
            #expect(check.admits(a))
        }
    }

    @Test func requirementFailureIsRefusedWhateverTheTeam() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        let team = Self.ownTeam() ?? "TEAMID0001"
        let check = try RelayPeerCheck(requirement: #"identifier "nope""#, teamIdentifier: team) { _ in team }
        #expect(!check.admits(a))
    }

    @Test func requiredTeamIsRefusedWhenThePeerHasNone() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        let check = try RelayPeerCheck(requirement: Self.ownRequirement(), teamIdentifier: "TEAMID0001") { _ in nil }
        #expect(!check.admits(a))
    }
}
