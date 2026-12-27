import AppKit
import CoreText
import Testing

@testable import BerryDiagram

@Suite("Fonts of a diagram")
struct DiagramFontsTests {
    @Test func eachFontIsMadeOnce() {
        var made: [DiagramTextRole: Int] = [:]
        let fonts = DiagramFonts { role in
            made[role, default: 0] += 1
            return NSFont.systemFont(ofSize: 12) as CTFont
        }
        for role in DiagramTextRole.allCases {
            #expect(fonts.width(of: "customer_id", as: role) > 0)
            #expect(fonts.width(of: "order_id", as: role) > 0)
        }
        #expect(made == Dictionary(uniqueKeysWithValues: DiagramTextRole.allCases.map { ($0, 1) }))
    }

    /// What macOS now and then returns when several threads ask for a font.
    @Test func aFontThatMacOSDidNotReturnIsAskedForAgain() {
        var asked = 0
        let fonts = DiagramFonts { _ in
            asked += 1
            return asked == 1 ? unsafeBitCast(0, to: CTFont.self) : NSFont.systemFont(ofSize: 12) as CTFont
        }
        #expect(asked == DiagramTextRole.allCases.count + 1)
        #expect(fonts.width(of: "customer_id", as: .tableName) > 0)
    }
}
