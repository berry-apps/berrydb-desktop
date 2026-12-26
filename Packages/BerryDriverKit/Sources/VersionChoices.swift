/// The choices to make when something was edited here and changed on the server
/// since it was opened.
///
/// What is saved starts from the version on the server, so only a field that
/// was edited here has a choice. Writing back a field that only the server
/// changed would undo that change. Such a field is listed without a choice.
public struct VersionChoices<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    /// One field in the three versions. Nil where a version does not have it.
    public struct Versions: Sendable {
        public let key: Key
        /// What the field was called when it was opened, if it was renamed
        /// here. `opened` and `server` are then the values under that name.
        public let oldKey: Key?
        public let opened: Value?
        public let server: Value?
        public let mine: Value?
        /// Whether the edit has to be chosen even though the server left the
        /// field alone, since what happened to another field makes it lose
        /// something.
        public let mustBeChosen: Bool

        public init(key: Key, oldKey: Key? = nil, opened: Value?, server: Value?, mine: Value?, mustBeChosen: Bool = false) {
            self.key = key
            self.oldKey = oldKey
            self.opened = opened
            self.server = server
            self.mine = mine
            self.mustBeChosen = mustBeChosen
        }
    }

    public enum State: Sendable {
        case onlyMine, onlyServer
        /// Changed on both sides, to the same.
        case same
        case both
    }

    public enum Option: Hashable, Sendable {
        /// The field as the server has it, which can be that it is gone.
        case server
        /// The field as it was edited here, which can be that it is removed.
        case mine
        /// The value on the server under the name that was given here.
        case serverUnderNewName
    }

    public struct Field: Sendable {
        public let versions: Versions
        public let state: State
        /// Empty when there is nothing to choose.
        public let options: [Option]
        public fileprivate(set) var choice: Option?
        /// Whether the server changed the field once more after the choices
        /// were shown.
        public fileprivate(set) var changedAgain = false

        /// Whether the field waits for a choice.
        public var isOpen: Bool { choice == nil && !options.isEmpty }
    }

    /// In the order they were given, without those that no version changed.
    public private(set) var fields: [Field]

    /// An edit is chosen in advance where the server left the field alone, and
    /// nothing is where both sides changed it to different values.
    ///
    /// - Parameters:
    ///   - versions: at most one for each key.
    ///   - isSame: whether the server stores two values of a field alike. An
    ///     `==` can say so of more values than the server does.
    public init(_ versions: [Versions], isSame: (Key, Value, Value) -> Bool) {
        fields = versions.compactMap { Self.field($0, isSame: isSame) }
    }

    private static func field(_ versions: Versions, isSame: (Key, Value, Value) -> Bool) -> Field? {
        let key = versions.key
        let isRenamed = versions.oldKey != nil
        let isMine = isRenamed || !areSame(versions.opened, versions.mine, at: key, isSame)
        let isServers = !areSame(versions.opened, versions.server, at: key, isSame)
        guard isMine else {
            return isServers ? Field(versions: versions, state: .onlyServer, options: [], choice: nil) : nil
        }
        guard isServers else {
            let choice: Option? = versions.mustBeChosen ? nil : .mine
            return Field(versions: versions, state: .onlyMine, options: [.server, .mine], choice: choice)
        }
        if !isRenamed, areSame(versions.server, versions.mine, at: key, isSame) {
            return Field(versions: versions, state: .same, options: [], choice: nil)
        }
        var options: [Option] = [.server, .mine]
        if isRenamed, versions.server != nil { options.append(.serverUnderNewName) }
        return Field(versions: versions, state: .both, options: options, choice: nil)
    }

    private static func areSame(
        _ one: Value?, _ other: Value?, at key: Key, _ isSame: (Key, Value, Value) -> Bool
    ) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        return isSame(key, one, other)
    }

    /// How many fields wait for a choice. Nothing can be saved before it is 0.
    public var openCount: Int { fields.filter { $0.isOpen }.count }

    /// Does nothing when the field does not have this option.
    public mutating func choose(_ option: Option, for key: Key) {
        guard let index = fields.firstIndex(where: { $0.versions.key == key }),
              fields[index].options.contains(option)
        else { return }
        fields[index].choice = option
    }

    /// Chooses `option` for each field that has it, also where another one was
    /// chosen before.
    public mutating func chooseAll(_ option: Option) {
        for index in fields.indices where fields[index].options.contains(option) { fields[index].choice = option }
    }

    /// Takes over the choices made in `earlier`, after the server was read
    /// again. A choice holds only between the two values it was made between:
    /// where the server has another one by now the field is open, also when
    /// the edit would otherwise be chosen in advance.
    ///
    /// - Parameter serverThen: the value the server had for a key in the
    ///   version that `earlier` shows, listed there or not.
    public mutating func keepChoices(
        of earlier: Self, serverThen: (Key) -> Value?, isSame: (Key, Value, Value) -> Bool
    ) {
        let before = Dictionary(earlier.fields.map { ($0.versions.key, $0) }, uniquingKeysWith: { first, _ in first })
        for index in fields.indices {
            let versions = fields[index].versions
            let then = serverThen(versions.oldKey ?? versions.key)
            guard Self.areSame(then, versions.server, at: versions.key, isSame) else {
                fields[index].changedAgain = true
                fields[index].choice = nil
                continue
            }
            guard let old = before[versions.key], let choice = old.choice, old.versions.oldKey == versions.oldKey,
                  fields[index].options.contains(choice),
                  // An edit chosen in advance was shown when it lost nothing.
                  !versions.mustBeChosen || old.versions.mustBeChosen,
                  Self.areSame(old.versions.mine, versions.mine, at: versions.key, isSame)
            else { continue }
            fields[index].choice = choice
        }
    }
}
