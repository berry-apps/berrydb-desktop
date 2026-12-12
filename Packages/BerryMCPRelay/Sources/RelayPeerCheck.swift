import Darwin
import Foundation
import Security

/// A code signing requirement the process at the other end of a connection
/// must meet.
///
/// `SecRequirement` is an immutable Core Foundation object, created once and
/// only read afterwards, so sharing it between connections is safe.
struct RelayPeerCheck: @unchecked Sendable {
    private let requirement: SecRequirement

    /// Compiles `text` in the code signing requirement language
    /// (https://developer.apple.com/documentation/security/secrequirementcreatewithstring(_:_:_:)).
    init(requirement text: String) throws {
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
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
