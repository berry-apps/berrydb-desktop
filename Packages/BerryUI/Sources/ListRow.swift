/// Names a row by the list it is in and its place there.
///
/// A lazy stack that holds more than one list needs this: with the bare places
/// as identities the first rows of two lists have the same one, and SwiftUI
/// keeps the room of the second row without drawing it (seen on macOS 27.3).
///
/// Public, since a screen that is made outside this module meets the same.
public struct ListRow<List: Hashable>: Hashable, Identifiable {
    public let list: List
    public let place: Int

    public init(list: List, place: Int) {
        self.list = list
        self.place = place
    }

    public var id: Self { self }

    public static func rows(of list: List, _ count: Int) -> [Self] { (0..<count).map { Self(list: list, place: $0) } }
}
