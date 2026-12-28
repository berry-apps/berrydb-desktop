import Foundation
import Testing

@testable import BerryUI

/// The name that a save panel suggests is made of names from the server.
@Suite("Suggested file names")
struct SafeFileNameTests {
    @Test(arguments: [
        ("orders", "orders.sql"),
        ("v1.2", "v1.2.sql"),
        ("a/b\\c", "a_b_c.sql"),
        // The Finder shows a colon as a slash.
        ("a:b", "a_b.sql"),
        // The Finder hides a file whose name starts with a dot.
        ("..hidden", "hidden.sql"),
        ("...", "_.sql"),
        ("", "_.sql"),
        ("../../etc/x", "_.._etc_x.sql"),
    ])
    func aNameBecomesOneVisibleFile(name: String, expected: String) {
        #expect(safeFileName(name, fileExtension: "sql") == expected)
    }

    /// U+0301 after a separator makes one `Character` that is not equal to
    /// the separator, so this looks at the scalars.
    @Test(arguments: [Unicode.Scalar("/"), Unicode.Scalar("\\"), Unicode.Scalar(":")])
    func aSeparatorWithACombiningMarkIsReplaced(separator: Unicode.Scalar) {
        let name = safeFileName("a\(separator)\u{301}b", fileExtension: "json")
        #expect(Array(name.unicodeScalars) == Array("a_\u{301}b.json".unicodeScalars))
    }

    @Test(arguments: ["sql", "berryschema.json"])
    func aLongNameLeavesRoomForItsExtension(fileExtension: String) {
        let name = safeFileName(String(repeating: "注", count: 128), fileExtension: fileExtension)
        #expect(name.utf8.count <= 255 && name.utf8.count > 250 && name.hasSuffix("注.\(fileExtension)"))
    }

    /// The person can choose another format after the name was suggested.
    @Test func theNameOfADiagramFitsEveryFormat() {
        let longest = DiagramFileFormat.allCases.map(\.fileExtension.utf8.count).max() ?? 0
        for format in DiagramFileFormat.allCases {
            let name = format.fileName(String(repeating: "x", count: 300))
            #expect(name.hasSuffix("x.\(format.fileExtension)"))
            #expect(name.utf8.count == 255 - longest + format.fileExtension.utf8.count)
        }
    }
}
