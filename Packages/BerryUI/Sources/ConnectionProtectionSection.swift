import BerryDriverKit
import BerryStore
import SwiftUI

/// The environment label as the connection editor holds it: a custom name
/// stays while another label is tried.
struct EnvironmentDraft: Equatable {
    enum Kind: Hashable, CaseIterable {
        case none, development, staging, production, custom
    }

    var kind = Kind.none
    var color = EnvironmentLabel.Color.blue
    var customName = "" {
        didSet {
            let longest = EnvironmentLabel.longestCustomName
            if customName.count > longest { customName = String(customName.prefix(longest)) }
        }
    }

    init(_ label: EnvironmentLabel?) {
        switch label {
        case nil: break
        case .development: kind = .development
        case .staging: kind = .staging
        case .production: kind = .production
        case .custom(let name, let color): (kind, customName, self.color) = (.custom, name, color)
        }
    }

    var label: EnvironmentLabel? {
        switch kind {
        case .none: nil
        case .development: .development
        case .staging: .staging
        case .production: .production
        case .custom: EnvironmentLabel.customName(customName).map { .custom(name: $0, color: color) }
        }
    }

    /// False while a custom label has no name yet.
    var isComplete: Bool { kind != .custom || label != nil }
}

/// What to ask before a connection is saved.
enum ProtectionQuestion: Equatable {
    /// The change takes protection away; one sentence for each thing.
    case loosens([String])
    /// The connection goes into a group called Production without the label.
    case offersProduction

    init?(saved: ConnectionProfile?, changed: ConnectionProfile) {
        let losses = saved.map { Self.losses(from: $0.protection, to: changed.protection) } ?? []
        if !losses.isEmpty {
            self = .loosens(losses)
        } else if changed.environment == nil, saved?.groupName != changed.groupName, saved?.isProduction != true,
                  changed.groupName?.caseInsensitiveCompare("production") == .orderedSame {
            self = .offersProduction
        } else {
            return nil
        }
    }

    static func losses(from saved: ConnectionProtection, to changed: ConnectionProtection) -> [String] {
        guard saved.isProduction, !changed.isProduction else { return [] }
        let writes: [String] = switch changed.confirmation {
        case .never: [L("Writes run without a question, also those that delete or drop something.")]
        case .destructive: [
            L("Writes run without a question. Only statements that delete or drop something still ask."),
            L("DROP and TRUNCATE ask for a click, no longer for the name."),
        ]
        case .everyWrite: [L("DROP and TRUNCATE ask for a click, no longer for the name.")]
        }
        return writes + [
            L("The assistant may run statements that only read without asking, if that is turned on for it."),
            L("The schema and query plans may be read in the background."),
            L("Coding agents with live reads get more rows and more time for each read."),
        ]
    }

    var title: String {
        switch self {
        case .loosens: L("Make this connection less strict?")
        case .offersProduction: L("Label this connection Production?")
        }
    }

    var message: String {
        switch self {
        case .loosens(let losses):
            losses.map { "• " + $0 }.joined(separator: "\n") + "\n\n"
                + L("In a window that is connected, this counts from the next connect.")
        case .offersProduction:
            L("Its group is called Production. With the label, every write asks first and names what it changes.")
        }
    }
}

/// The part of the connection editor that says how careful the app is with
/// the connection.
struct ConnectionProtectionSection<CertificateCheck: View>: View {
    @Binding var environment: EnvironmentDraft
    @Binding var confirmation: WriteConfirmation?
    /// Offers to have the server prove who it is, and shows what came of it.
    /// Empty where there is nothing to offer.
    @ViewBuilder var certificateCheck: () -> CertificateCheck

    var body: some View {
        Section(L("Environment")) {
            Picker(L("Label"), selection: $environment.kind) {
                ForEach(EnvironmentDraft.Kind.allCases, id: \.self) { Text(title(of: $0)).tag($0) }
            }
            if environment.kind == .custom {
                TextField(L("Name"), text: $environment.customName, prompt: Text(L("e.g. Customer Test")))
                Picker(L("Color"), selection: $environment.color) {
                    ForEach(EnvironmentLabel.Color.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            if let label = environment.label {
                LabeledContent(L("Shown as")) { EnvironmentBadge(label: label) }
            }
            if environment.kind == .production {
                Text(L("Every write asks first, and nothing is read in the background."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                certificateCheck()
            }
        }
        Section(L("Confirmation")) {
            // Production has one answer, shown and not offered. A level chosen
            // before stays stored for when the label is taken away.
            Picker(L("Ask before writing"), selection: isProduction ? .constant(.everyWrite) : $confirmation) {
                if !isProduction { Text(L("Default")).tag(WriteConfirmation?.none) }
                Text(L("Never")).tag(WriteConfirmation?.some(.never))
                Text(L("Before destructive statements")).tag(WriteConfirmation?.some(.destructive))
                Text(L("Before every write")).tag(WriteConfirmation?.some(.everyWrite))
            }
            .disabled(isProduction)
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isProduction: Bool { environment.kind == .production }

    private var explanation: String {
        if isProduction { return L("A production connection always asks before every write.") }
        return switch confirmation {
        case nil: L("Asks before statements that delete or drop something, unless that warning is turned off for the whole app.")
        case .never: L("Statements you run start at once. Ending a session and dropping an account still ask, and the assistant still waits for your approval.")
        case .destructive: L("Asks before statements that delete or drop something, and once before each script, whatever is set for the whole app.")
        case .everyWrite: L("Asks before every statement that is not known to only read. A run of several asks once.")
        }
    }

    private func title(of kind: EnvironmentDraft.Kind) -> String {
        switch kind {
        case .none: L("None")
        case .development: L("Development")
        case .staging: L("Staging")
        case .production: L("Production")
        case .custom: L("Custom…")
        }
    }
}
