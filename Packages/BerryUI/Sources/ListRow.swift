/// Names a row by the list it is in and its place there.
///
/// A lazy stack that holds more than one list needs this: with the bare places
/// as identities the first rows of two lists have the same one, and SwiftUI
/// keeps the room of the second row without drawing it (seen on macOS 27.3).
struct ListRow<List: Hashable>: Hashable, Identifiable {
    let list: List
    let place: Int

    var id: Self { self }

    static func rows(of list: List, _ count: Int) -> [Self] { (0..<count).map { Self(list: list, place: $0) } }
}
