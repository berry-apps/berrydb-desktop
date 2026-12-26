/// A setting or an index of a collection that the server did not accept for
/// the copy of it.
public struct RefusedSetting: Sendable, Equatable {
    public var name: String
    public var reason: String

    public init(name: String, reason: String) {
        self.name = name
        self.reason = reason
    }

    /// An alias stays with the collection that has it, since programs read and
    /// write through it.
    public static func aliasInUse(_ alias: String, by owner: String) -> RefusedSetting {
        RefusedSetting(
            name: "aliases." + alias, reason: String(localized: "“\(owner)” has this alias.", bundle: dataSourceKitModuleBundle)
        )
    }

    public typealias Settings = [(name: String, value: BerryDocument)]

    /// Calls `make` with `settings`, and again without those the server
    /// refuses. A server checks a request before it creates anything, so one
    /// that failed can be sent again.
    ///
    /// Servers say what they refuse in words only. A setting without which
    /// the request succeeds is the refused one. When several are refused, the
    /// one the answer names goes first, and all of them when it names none.
    public static func leavingOut(
        _ settings: Settings, make: @Sendable (Settings) async throws -> Void
    ) async throws -> [RefusedSetting] {
        var rest = settings
        var refused: [RefusedSetting] = []
        while true {
            let reason: String
            do {
                try await make(rest)
                return refused
            } catch DataSourceError.queryFailed(let message) {
                guard !rest.isEmpty else { throw DataSourceError.queryFailed(message) }
                reason = message
            }
            let named = names(in: reason, among: rest)
            let others = rest.map(\.name).filter { !named.contains($0) }
            for name in (named + others).prefix(20) {
                do {
                    try await make(rest.filter { $0.name != name })
                    return refused + [RefusedSetting(name: name, reason: reason)]
                } catch DataSourceError.queryFailed {}
            }
            let left = named.first.map { [$0] } ?? others
            refused += left.map { RefusedSetting(name: $0, reason: reason) }
            rest.removeAll { left.contains($0.name) }
        }
    }

    /// The settings that `reason` names, then those that hold a value it
    /// quotes, such as the fields that use an unknown analyzer.
    private static func names(in reason: String, among settings: Settings) -> [String] {
        let quotes: Set<Character> = ["[", "'", "\"", "`"]
        var words: Set<String> = []
        var quoted: Set<String> = []
        var word = ""
        var opening: Character = " "
        for character in reason + " " {
            if character.isLetter || character.isNumber || "._-$".contains(character) {
                word.append(character)
                continue
            }
            if !word.isEmpty {
                words.insert(word)
                if quotes.contains(opening) { quoted.insert(word) }
            }
            word = ""
            opening = character
        }
        func isNamed(_ name: String) -> Bool {
            let last = name.split(separator: ".").last.map(String.init) ?? name
            return words.contains { $0 == last || $0.hasSuffix("." + last) }
        }
        let byName = settings.filter { isNamed($0.name) }.map(\.name)
        let byValue = settings.filter { setting in
            guard !byName.contains(setting.name) else { return false }
            let text = ExtendedJSON.text(setting.value)
            return quoted.contains { text.contains("\"\($0)\"") }
        }
        return byName + byValue.map(\.name)
    }
}
