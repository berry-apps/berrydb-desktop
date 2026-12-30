/// A dialect that can write the statements that take a privilege away. Found
/// with `as? any AccessRevoking`. It only writes them: a person copies one and
/// runs it, or does not.
package protocol AccessRevoking: AccountReading {
    /// The statement that takes `grant.privileges` from the holder, or nil
    /// where none can. It has no CASCADE, so that it takes nothing from those
    /// to whom the holder passed them on.
    func revokeStatement(for grant: AccessGrant, scope: AccessScope) -> String?
    /// The statement that takes the member out of the role.
    func revokeStatement(for membership: RoleMembership) -> String?
    /// The statement after which new tables or sequences do not get
    /// `later.privileges` any more. Those that are there keep them.
    func revokeStatement(for later: LaterGrant) -> String?
}

extension AccessRevoking {
    package func revokeStatement(for membership: RoleMembership) -> String? { nil }
    package func revokeStatement(for later: LaterGrant) -> String? { nil }
}
