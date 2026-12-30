import BerryDriverKit
import Testing

/// The body of an `@inlinable` function takes nothing that is less than
/// public, so this compiles only while each part that it uses is public.
@inlinable
public func searched(
    _ typed: String, in names: [String]
) -> (found: [String], folded: [String], likeness: [SearchText.Likeness?]) {
    let text = SearchText(typed)
    return (
        found: names.found(by: typed, in: { [SearchText($0)] }), folded: names.map { SearchText($0).folded },
        likeness: names.map { SearchText($0).likeness(to: text) }
    )
}

@Suite("The search for a name from public parts")
struct SearchFoldingModuleTests {
    @Test func theSearchIsUsableFromAnotherModule() {
        let result = searched("đơn", in: ["DON_VI", "Đơn_giá", "Bills"])
        #expect(result.found == ["Đơn_giá", "DON_VI"])
        #expect(result.folded == ["don vi", "don gia", "bills"])
        #expect(result.likeness == [.folded, .sameLetters, nil])
    }
}
