import BerryCore
import BerryDriverKit
import SwiftUI

/// One row for each parameter of the text, between the editor and the
/// results. Nothing is shown for a text without any.
struct ParameterPanel: View {
    @Bindable var parameters: EditorParameters
    let text: String
    let driver: DriverID?
    @FocusState private var focused: String?

    /// Rows seen at once; more of them scroll.
    private static let visibleRows = 4
    private static let rowHeight: CGFloat = 26

    var body: some View {
        VStack(spacing: 0) {
            if isShown { panel }
        }
        .task(id: Reading(text: text, driver: driver)) {
            // nanoseconds, not Task.sleep(for:), as in
            // `EditorTabView.schedulePersist`.
            if isShown || text.utf8.count > 10_000 { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard !Task.isCancelled else { return }
            let reading = Task.detached { [text, driver] in EditorParameters.places(in: text, driver: driver) }
            let places = await reading.value
            if !Task.isCancelled { parameters.show(places) }
        }
    }

    private var isShown: Bool {
        if parameters.refusal != nil { return true }
        return !parameters.names.isEmpty
    }

    private struct Reading: Equatable {
        let text: String
        let driver: DriverID?
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Divider()
            HStack(spacing: BerryTheme.Space.sm) {
                Text(L("Parameters")).fontWeight(.medium)
                if !parameters.names.isEmpty {
                    Text(L("Values are never saved. They are gone when this tab closes."))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(L("Values are never saved. They are gone when this tab closes."))
                }
            }
            .font(.caption)
            .padding(.horizontal, BerryTheme.Space.md)
            if let refusal = parameters.refusal {
                Label(refusal.text, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(refusal.text)
                    .padding(.horizontal, BerryTheme.Space.md)
            }
            if !parameters.names.isEmpty { fields }
        }
        .padding(.bottom, BerryTheme.Space.xs)
        .controlSize(.small)
        .onChange(of: parameters.fieldToFill) { _, name in
            guard let name else { return }
            focused = name
            parameters.fieldToFill = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Parameters"))
    }

    private var fields: some View {
        ScrollView {
            VStack(spacing: BerryTheme.Space.xs) {
                ForEach(parameters.names, id: \.self) { name in
                    ParameterRow(
                        name: name, subject: parameters.subjects[name], input: input(name),
                        problem: parameters.problems[name], focused: $focused
                    )
                }
            }
            .padding(.horizontal, BerryTheme.Space.md)
        }
        .frame(height: height)
    }

    private var height: CGFloat {
        let rows = parameters.names.count + parameters.problems.count
        return CGFloat(min(rows, Self.visibleRows)) * Self.rowHeight
    }

    private func input(_ name: String) -> Binding<ParameterInput> {
        Binding(get: { parameters.inputs[name] ?? ParameterInput() }, set: { parameters.inputs[name] = $0 })
    }
}

private struct ParameterRow: View {
    let name: String
    /// The code before a `?`, which has no name to know it by.
    let subject: String?
    @Binding var input: ParameterInput
    let problem: ParameterInput.Problem?
    var focused: FocusState<String?>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: BerryTheme.Space.sm) {
                title
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 110, alignment: .leading)
                    .help(Text(verbatim: subject.map { "\(name)  \($0)" } ?? name))
                Picker(L("Type of \(name)"), selection: $input.type) {
                    ForEach(ParameterType.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 118)
                value.disabled(input.isNull)
                Toggle(isOn: $input.isNull) { Text(verbatim: "NULL") }
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .accessibilityLabel(L("\(name) is NULL"))
            }
            if let problem {
                Label(problem.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .help(problem.message)
                    .padding(.leading, 110 + BerryTheme.Space.sm)
            }
        }
        .frame(minHeight: 22)
    }

    private var title: Text {
        guard let subject else { return Text(verbatim: name) }
        return Text(verbatim: name) + Text(verbatim: " " + subject).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var value: some View {
        if input.type == .boolean {
            Picker(L("Value of \(name)"), selection: Binding(get: { input.text ?? "" }, set: { input.text = $0 })) {
                Text(L("Not filled in")).tag("")
                Text(verbatim: "true").tag("true")
                Text(verbatim: "false").tag("false")
            }
            .labelsHidden()
            .focused(focused, equals: name)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            TextField(
                L("Value of \(name)"), text: Binding(get: { input.text ?? "" }, set: { new in
                    // A field sends its text back when it gets the keyboard.
                    if !(new.isEmpty && input.text == nil) { input.text = new }
                }),
                prompt: Text(verbatim: placeholder)
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .focused(focused, equals: name)
            .overlay {
                if problem != nil { RoundedRectangle(cornerRadius: 4).stroke(.red, lineWidth: 1) }
            }
            if input.type == .text, input.text == nil, !input.isNull {
                // As short as SQL writes it, so that a narrow window keeps
                // room for the field.
                Button { input.text = "" } label: { Text(verbatim: "''").monospaced() }
                    .help(L("Use a text without characters as the value"))
                    .accessibilityLabel(L("Empty text"))
                    .fixedSize()
            }
        }
    }

    private var placeholder: String {
        if input.isNull { return "NULL" }
        return switch input.type {
        case .text: input.text == nil ? L("Not filled in") : L("Empty text")
        case .integer: "42"
        case .decimal: "3.14"
        case .boolean: ""
        case .date: "2026-12-31"
        case .timestamp: "2026-12-31 23:59:00"
        }
    }
}

extension ParameterType {
    var title: String {
        switch self {
        case .text: L("Text")
        case .integer: L("Whole number")
        case .decimal: L("Decimal")
        case .boolean: L("True or false")
        case .date: L("Date only")
        case .timestamp: L("Date and time")
        }
    }
}

extension ParameterInput.Problem {
    var message: String {
        switch self {
        case .missing: L("Fill in a value, or choose NULL.")
        case .doesNotFit(.integer): L("This is not a whole number.")
        case .doesNotFit(.decimal): L("This is not a number. Write it like 1234.5, with at most 38 digits.")
        case .doesNotFit(.date): L("This is not a date. Write it like 2026-12-31.")
        case .doesNotFit(.timestamp): L("This is not a date and time. Write it like 2026-12-31 23:59:00.")
        case .doesNotFit: L("This value does not fit the type.")
        case .offset: L("This database keeps no offset from UTC. Leave out the part after the time.")
        }
    }
}
