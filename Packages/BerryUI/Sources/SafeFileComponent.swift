import Foundation

/// A single path component for `name`, which comes from the connected server
/// (a collection or table name) or from free text, and so is not trusted.
/// `appendingPathComponent` treats a `/` inside its argument as a separator
/// and keeps `..` as written, for the file system to resolve when the path
/// is opened, so an unfiltered name can point outside the directory it is
/// appended to (`appendingAnUnfilteredNameCanLeaveTheBundleDirectory` in
/// DataSourceBackupServicePathSafetyTests shows this).
///
/// The result never contains `/`, `\` or NUL and is never empty, `.` or `..`,
/// so appending it adds exactly one entry directly inside the directory.
/// Separators are matched per Unicode scalar: a `/` followed by a combining
/// mark such as U+0301 forms one `Character` that does not compare equal to
/// "/", so a `Character`-based replacement leaves the separator in place.
///
/// Every other scalar is kept, including `:`. A POSIX path separates
/// components only at `/` (on APFS, macOS 27.3, `touch 'a:b'` creates one
/// file named `a:b`), and restore recomputes each file name from the
/// manifest, so replacing a further character would leave existing backups
/// of such names unrestored.
func safeFileComponent(_ name: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        switch scalar {
        case "/", "\\", "\u{0}":
            scalars.append("_")
        default:
            scalars.append(scalar)
        }
    }
    let component = String(scalars)
    switch component {
    case "", ".", "..":
        return "_" + component
    default:
        return component
    }
}

/// A name to suggest for a new file called after `name`, which can be that of
/// a table or a database and so comes from the server.
///
/// The name has no separator (`safeFileComponent`), no colon, which the Finder
/// shows as a slash, and no dot at the start, which would hide the file. It is
/// no longer than the 255 bytes that every file system takes. Restore looks a
/// backup up by the name of a collection, so a file of a backup is named with
/// `safeFileComponent` alone.
public func safeFileName(_ name: String, fileExtension: String) -> String {
    let shown = name.unicodeScalars.drop { $0 == "." }.map { scalar -> Unicode.Scalar in scalar == ":" ? "_" : scalar }
    var name = safeFileComponent(String(String.UnicodeScalarView(shown)))
    while name.utf8.count > 255 - 1 - fileExtension.utf8.count { name.removeLast() }
    return "\(name).\(fileExtension)"
}
