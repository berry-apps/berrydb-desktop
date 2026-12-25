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

/// What a saved connection says about how careful the app has to be with it.
/// Every session carries one, and `ProtectionPolicy` is made from it, so a
/// setting added here reaches each path that writes.
public struct ConnectionProtection: Hashable, Sendable {
    public var label: EnvironmentLabel?

    public init(label: EnvironmentLabel? = nil) {
        self.label = label
    }

    public init(isProduction: Bool) {
        self.init(label: isProduction ? .production : nil)
    }

    public var isProduction: Bool { label == .production }

    /// This protection after the saved connection changed to `saved` while it
    /// is open. What is stricter counts at once. What is looser waits for the
    /// next connect, so that no setting changed elsewhere takes a question
    /// away from a window in the middle of its work.
    public func tightened(by saved: ConnectionProtection) -> ConnectionProtection {
        ConnectionProtection(label: isProduction ? label : saved.label)
    }
}
