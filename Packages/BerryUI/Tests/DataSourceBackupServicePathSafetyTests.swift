import Foundation
import Testing

@testable import BerryUI

/// A collection/table name is data from the connected server, not trusted
/// input — a malicious/compromised server could return one shaped like a
/// path-traversal payload. `DataSourceBackupService` uses this name to build
/// a filesystem path for both backup and restore, and the backup sheets build
/// one from free text in their Name field.
@Suite("DataSourceBackupService path safety")
struct DataSourceBackupServicePathSafetyTests {
    private let bundleURL = URL(fileURLWithPath: "/backups/some-backup-bundle", isDirectory: true)

    /// Whether `component` resolves to an entry directly inside `bundleURL`.
    /// Standardizing first resolves a trailing `.` or `..`, which
    /// `deletingLastPathComponent()` alone would treat as an ordinary name.
    private func staysDirectlyInsideBundle(_ component: String) -> Bool {
        let url = bundleURL.appendingPathComponent(component).standardizedFileURL
        return url.deletingLastPathComponent().path == bundleURL.standardizedFileURL.path
    }

    /// Why the helper is needed: the separator inside the argument is kept
    /// and `..` is left for the file system to resolve.
    @Test func appendingAnUnfilteredNameCanLeaveTheBundleDirectory() {
        #expect(!staysDirectlyInsideBundle("../x.ndjson"))
    }

    @Test func stripsPathSeparatorsFromAServerSuppliedName() {
        let malicious = "../../../Library/LaunchAgents/evil"
        let safe = safeFileComponent(malicious)
        #expect(!safe.unicodeScalars.contains("/"))
    }

    @Test func sanitizedNameStaysWithinTheBundleDirectory() {
        let malicious = "../../../Library/LaunchAgents/evil"
        #expect(staysDirectlyInsideBundle("\(safeFileComponent(malicious)).ndjson"))
    }

    /// U+0301 after a separator joins it into one `Character` that is not
    /// equal to "/" or "\", so a grapheme-based replacement leaves the
    /// separator scalar in place.
    @Test(arguments: [Unicode.Scalar("/"), Unicode.Scalar("\\")])
    func separatorFollowedByACombiningMarkIsReplaced(separator: Unicode.Scalar) {
        let name = "..\(separator)\u{301}x"
        let safe = safeFileComponent(name)
        #expect(!safe.unicodeScalars.contains(separator))
        #expect(safe.unicodeScalars.contains("\u{301}"))
    }

    @Test func slashFollowedByACombiningMarkStaysWithinTheBundleDirectory() {
        let name = "../\u{301}x"
        #expect(staysDirectlyInsideBundle("\(safeFileComponent(name)).ndjson"))
    }

    /// The data source backup sheet uses the component bare as the bundle
    /// directory name, so "" or "." alone would name the backups folder
    /// itself and ".." its parent.
    @Test(arguments: ["", ".", ".."])
    func dotAndEmptyNamesBecomeAnOrdinaryComponent(name: String) {
        let safe = safeFileComponent(name)
        #expect(!["", ".", ".."].contains(safe))
        #expect(staysDirectlyInsideBundle(safe))
    }

    @Test func nulIsReplaced() {
        let safe = safeFileComponent("a\u{0}b.ndjson")
        #expect(!safe.unicodeScalars.contains("\u{0}"))
    }

    /// Restore recomputes each file name from the manifest, so an ordinary
    /// name has to map to exactly the same scalars as before, or an existing
    /// bundle's file is no longer found. Compared by scalar because String
    /// `==` treats canonically equivalent spellings as equal.
    @Test(arguments: ["orders", "user_events_2026", "system.profile", "user:events", "...", "cafe\u{301}"])
    func ordinaryNamesAreUnaffected(name: String) {
        let safe = safeFileComponent(name)
        #expect(Array(safe.unicodeScalars) == Array(name.unicodeScalars))
        #expect(staysDirectlyInsideBundle("\(safe).ndjson"))
    }

    @Test(arguments: [".", ".."])
    func backupsFolderKeyIsNeverADotComponent(key: String) {
        #expect(![".", ".."].contains(BackupsFolder.sanitize(key)))
    }

    @Test func backupsFolderKeyKeepsItsExistingMapping() {
        #expect(BackupsFolder.sanitize("3F2504E0-4F89-11D3-9A0C-0305E82C3301") == "3F2504E0-4F89-11D3-9A0C-0305E82C3301")
        #expect(BackupsFolder.sanitize("My DB/eu") == "My_DB_eu")
        #expect(BackupsFolder.sanitize("") == "default")
    }
}
