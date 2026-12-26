import BerryCore
import BerryDriverKit
import SwiftUI

/// The checks of an existing table in the designer, each with the server's
/// own text.
struct TableChecksSection: View {
    /// Nil when the server did not list them.
    @Binding var checks: [CheckDesign]?
    let driver: DriverID

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(L("Checks"), systemImage: "checkmark.shield").font(.subheadline).fontWeight(.semibold)
                Spacer()
                if checks != nil {
                    Button {
                        checks?.append(CheckDesign())
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L("Add a check"))
                }
            }
            if let checks {
                if checks.isEmpty {
                    Text(L("No checks")).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(checks) { check in
                    row(binding(to: check))
                }
            } else {
                Label(Self.missingRight(on: driver), systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func binding(to check: CheckDesign) -> Binding<CheckDesign> {
        Binding(
            get: { checks?.first { $0.id == check.id } ?? check },
            set: { value in
                if let place = checks?.firstIndex(where: { $0.id == check.id }) { checks?[place] = value }
            }
        )
    }

    private func row(_ check: Binding<CheckDesign>) -> some View {
        let shown = check.wrappedValue
        let note = Self.note(on: shown, driver: driver)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                TextField(L("check_name"), text: check.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 80, maxWidth: 130)
                    .disabled(shown.isFixed)
                    .help(shown.name)
                TextField(L("condition"), text: check.condition, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1...6)
                    .disabled(shown.isFixed)
                Button {
                    checks?.removeAll { $0.id == shown.id }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .iconName(L("Remove"), spoken: L("Remove check \(shown.name)"))
                .foregroundStyle(.red)
                .disabled(shown.isFixed)
            }
            if let note {
                Text(verbatim: note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Which right reading the checks takes. PostgreSQL shows its catalog to
    /// everybody unless somebody took that away.
    static func missingRight(on driver: DriverID, bundle: Bundle = berryModuleBundle) -> String {
        let right = switch driver {
        case .postgres: "SELECT, pg_catalog.pg_constraint"
        case .sqlserver: "VIEW DEFINITION"
        default: "SELECT, SHOW CREATE TABLE"
        }
        return String(localized: "The checks of this table could not be read. The account needs this right: \(right).", bundle: bundle)
    }

    /// What a check has that its name and condition do not show.
    static func note(on check: CheckDesign, driver: DriverID, bundle: Bundle = berryModuleBundle) -> String? {
        if let column = check.ownColumn { return String(localized: "Part of column \"\(column)\"", bundle: bundle) }
        if !check.isRead { return missingRight(on: driver, bundle: bundle) }
        return check.extras.isEmpty ? nil : check.extras.joined(separator: ", ")
    }
}

extension CheckDesign {
    /// Neither changed nor removed here.
    fileprivate var isFixed: Bool { ownColumn != nil || !isRead }
}
