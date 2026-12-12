import Foundation
import Security

/// The application group the app and the berrydb-mcp helper share, and the
/// container folder the system keeps for it.
public enum AppGroup {
    /// Team identifier followed by the group name, the form macOS requires
    /// for an application group of a Developer ID or Mac App Store app.
    public static let identifier = "CAJ8TACZKD.dev.berrydb"

    /// The group's container folder, or nil when the running code is not
    /// signed with `identifier` in its application-groups entitlement.
    ///
    /// `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)`
    /// cannot answer that on its own: "In macOS, a URL of the expected form
    /// is always returned, even if the app group is invalid"
    /// (https://developer.apple.com/documentation/foundation/filemanager/containerurl(forsecurityapplicationgroupidentifier:)).
    /// An unsigned development build would otherwise put files into a
    /// container it does not belong to. The entitlement is read from the
    /// running process with `SecTaskCopyValueForEntitlement`
    /// (https://developer.apple.com/documentation/security/sectaskcopyvalueforentitlement(_:_:_:)).
    public static func containerURL() -> URL? {
        guard isEntitled() else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }

    private static func isEntitled() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task, "com.apple.security.application-groups" as CFString, nil
              ),
              let groups = value as? [String]
        else { return false }
        return groups.contains(identifier)
    }
}
