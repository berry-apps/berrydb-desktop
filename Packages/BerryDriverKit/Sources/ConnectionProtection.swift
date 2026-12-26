import Foundation

/// The environment a connection is labelled with. Production changes what is
/// asked before a write and what runs in the background; every other label
/// only tells connections apart.
public enum EnvironmentLabel: Hashable, Sendable {
    case development
    case staging
    case production
    /// `name` as `customName(_:)` returns it.
    case custom(name: String, color: Color)

    /// The colours a custom label can have. Red, orange and green are left to
    /// the labels above.
    public enum Color: String, CaseIterable, Sendable {
        case blue, teal, purple, pink, brown, gray
    }

    /// Longer than the names of the labels above, and short enough to leave
    /// room for the connection's own name in the sidebar.
    public static let longestCustomName = 24

    /// `text` on one line, without the space around it and cut to
    /// `longestCustomName`; nil when nothing is left.
    public static func customName(_ text: String) -> String? {
        let name = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return name.isEmpty ? nil : String(name.prefix(longestCustomName))
    }
}

/// Which writes ask before they run, from the least to the most.
public enum WriteConfirmation: String, CaseIterable, Comparable, Sendable {
    /// Only what reaches beyond the user's own data: ending another session
    /// and dropping an account.
    case never
    /// What deletes or drops something as well.
    case destructive
    /// Every statement not proven to be a read.
    case everyWrite

    private var strictness: Int {
        switch self {
        case .never: 0
        case .destructive: 1
        case .everyWrite: 2
        }
    }

    public static func < (left: WriteConfirmation, right: WriteConfirmation) -> Bool {
        left.strictness < right.strictness
    }
}

/// What a saved connection says about how careful the app has to be with it.
/// Every session carries one, and `ProtectionPolicy` is made from it, so a
/// setting added here reaches each path that writes.
public struct ConnectionProtection: Hashable, Sendable {
    public var label: EnvironmentLabel?
    /// The level chosen for this connection. Nil follows the label and, off
    /// production, the app-wide switch for the warning before deletions.
    public var chosenConfirmation: WriteConfirmation?
    /// Nothing that changes something is sent, whoever asks and whatever was
    /// approved.
    public var isReadOnly: Bool
    /// A write that was confirmed also needs the owner of the Mac: Touch ID,
    /// an Apple Watch or the password of the account.
    public var asksForOwner: Bool

    public init(
        label: EnvironmentLabel? = nil, confirmation: WriteConfirmation? = nil, isReadOnly: Bool = false, asksForOwner: Bool = false
    ) {
        self.label = label
        chosenConfirmation = confirmation
        self.isReadOnly = isReadOnly
        self.asksForOwner = asksForOwner
    }

    public init(isProduction: Bool) {
        self.init(label: isProduction ? .production : nil)
    }

    public var isProduction: Bool { label == .production }

    /// The level that counts. Production is never below the strictest one,
    /// and neither is a connection whose writes need the owner: a write that
    /// asks nothing would run without them.
    public var confirmation: WriteConfirmation {
        if isProduction || asksForOwner { return .everyWrite }
        return chosenConfirmation ?? .destructive
    }

    /// This protection after the saved connection changed to `saved` while it
    /// is open. What is stricter counts at once. What is looser waits for the
    /// next connect, so that no setting changed elsewhere takes a question
    /// away from a window in the middle of its work.
    public func tightened(by saved: ConnectionProtection) -> ConnectionProtection {
        ConnectionProtection(
            label: isProduction ? label : saved.label,
            confirmation: Self.stricter(chosenConfirmation, saved.chosenConfirmation),
            isReadOnly: isReadOnly || saved.isReadOnly,
            asksForOwner: asksForOwner || saved.asksForOwner
        )
    }

    /// The default asks for as much as `destructive`, or for less where the
    /// app-wide switch is off, so a chosen `destructive` is the stricter one.
    private static func stricter(_ one: WriteConfirmation?, _ other: WriteConfirmation?) -> WriteConfirmation? {
        guard let one, let other else { return (one ?? other).flatMap { $0 == .never ? nil : $0 } }
        return max(one, other)
    }
}

/// Why a connection in read-only mode does not send something.
public enum ReadOnlyRefusal: Equatable, Sendable {
    /// It changes something on the server.
    case change
    /// It is not known to only read.
    case unrecognized
    /// It would let later statements write.
    case endsMode
    /// A script, a backup or a file of rows, whose statements are not known
    /// before it runs.
    case file
    /// The plan of a statement that writes, which MySQL and MariaDB do not
    /// make in a read-only transaction.
    case planOfWrite
}

extension DriverID {
    /// Whether the driver has the server itself refuse writes on a connection
    /// in read-only mode. On the other engines only the check before a
    /// statement is sent does.
    public var enforcesReadOnlyMode: Bool { self == .postgres || self == .mysql || self == .sqlite }
}
