import Foundation
import Testing

@testable import BerryUI

/// scripts/check-ui-texts.py finds a key that a table does not have. This
/// checks that keys with a percent sign or a value are found at run time.
@Suite("Translations")
struct TranslationTests {
    @Test func keysWithAPercentSignOrAValueAreFound() throws {
        let vietnamese = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        let count = 3
        #expect(String(localized: "Host (optional, default %)", bundle: vietnamese) == "Host (tùy chọn, mặc định %)")
        #expect(String(localized: "\(count) users", bundle: vietnamese) == "3 người dùng")
        #expect(String(localized: "TTL \(count)s", bundle: vietnamese) == "TTL 3 giây")
        #expect(String(localized: "Drop Selected Objects (\(count))…", bundle: vietnamese) == "Xóa các đối tượng đã chọn (3)…")
        #expect(String(localized: "Delete \("cart:1")", bundle: vietnamese) == "Xóa cart:1")
    }
}
