import Darwin
import Foundation
import Security

/// A code signing requirement, and optionally a team, that the process at the
/// other end of a connection must meet.
///
/// `SecRequirement` is an immutable Core Foundation object, created once and
/// only read afterwards, so sharing it between connections is safe.
struct RelayPeerCheck: @unchecked Sendable {
    private let requirement: SecRequirement
    private let teamIdentifier: String?
    private let readTeamIdentifier: @Sendable (SecCode) -> String?

    /// Compiles `text` in the code signing requirement language
    /// (https://developer.apple.com/documentation/security/secrequirementcreatewithstring(_:_:_:)).
    ///
    /// When `teamIdentifier` is non-nil, a peer must also be signed by that
    /// team. Code that Apple re-signs for the Mac App Store and TestFlight
    /// carries Apple's own leaf certificate, so a requirement cannot pin the
    /// developer's team through the certificate subject; the team identifier
    /// in the signature, which Apple keeps, is what ties such a peer to the
    /// developer.
    init(requirement text: String, teamIdentifier: String? = nil) throws {
        try self.init(requirement: text, teamIdentifier: teamIdentifier, readTeamIdentifier: Self.teamIdentifier(of:))
    }

    /// `readTeamIdentifier` replaces the lookup of a peer's team, for tests
    /// whose own ad hoc signature has none.
    init(
        requirement text: String, teamIdentifier: String?, readTeamIdentifier: @escaping @Sendable (SecCode) -> String?
    ) throws {
        self.teamIdentifier = teamIdentifier
        self.readTeamIdentifier = readTeamIdentifier
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else { throw MCPRelayError.invalidPeerRequirement }
        self.requirement = requirement
    }

    /// Whether the process that connected `descriptor` meets the requirement.
    ///
    /// The peer is identified by its audit token, which `getsockopt` returns
    /// for `LOCAL_PEERTOKEN` at level `SOL_LOCAL` (defined in `<sys/un.h>`,
    /// https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/un.h,
    /// and answered in `uipc_ctloutput` of
    /// https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/uipc_usrreq.c).
    /// Unlike a process ID, an audit token cannot name a different process
    /// once the peer exits and its ID is reused. The token is the value of
    /// `kSecGuestAttributeAudit`
    /// (https://developer.apple.com/documentation/security/ksecguestattributeaudit)
    /// for `SecCodeCopyGuestWithAttributes`
    /// (https://developer.apple.com/documentation/security/seccodecopyguestwithattributes(_:_:_:_:));
    /// `SecCode.h` of the macOS 27.2 SDK declares no `SecCodeCreateWithAuditToken`.
    /// `SecCodeCheckValidity`
    /// (https://developer.apple.com/documentation/security/seccodecheckvalidity(_:_:_:))
    /// then checks the running code's signature against the requirement.
    func admits(_ descriptor: Int32) -> Bool {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              Int(length) == MemoryLayout<audit_token_t>.size
        else { return false }
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return false
        }
        guard SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return false }
        guard let teamIdentifier else { return true }
        return readTeamIdentifier(code) == teamIdentifier
    }

    /// The team identifier in the signature of `code`, or nil for code with
    /// none, such as an ad hoc signature.
    /// `kSecCodeInfoTeamIdentifier` is returned with
    /// `kSecCSSigningInformation`
    /// (https://developer.apple.com/documentation/security/seccodecopysigninginformation(_:_:_:)).
    /// `code` is the running peer that `SecCodeCheckValidity` has just
    /// validated. `SecCodeRef` is accepted wherever `SecStaticCodeRef` is
    /// (`SecStaticCode.h`), so the value comes from that same running code,
    /// not from a file looked up by path.
    static func teamIdentifier(of code: SecCode) -> String? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            unsafeBitCast(code, to: SecStaticCode.self), SecCSFlags(rawValue: kSecCSSigningInformation), &information
        ) == errSecSuccess,
            let information = information as? [String: Any]
        else { return nil }
        return information[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
