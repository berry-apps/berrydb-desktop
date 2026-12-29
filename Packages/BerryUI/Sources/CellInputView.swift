import SwiftUI

/// The input for one cell: a list, or a text with a calendar.
struct CellInputView: View {
    @Bindable var model: CellInputModel
    /// Stages the answer and closes the input unless it is refused.
    let accept: () -> Void
    let take: (CellInputModel.Answer) -> Void

    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let references = model.references {
                ReferenceHeader(column: model.column, references: references)
            } else {
                Text(verbatim: model.column).font(.headline).lineLimit(1)
            }
            if model.isList { list } else { field }
            if let problem = model.problem {
                Label { Text(verbatim: problem) } icon: { StatusSymbol(mark: .failed) }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: model.references == nil ? 270 : 360)
        .onAppear { isTyping = true }
    }

    @ViewBuilder
    private var list: some View {
        if model.hasTextAndList {
            textField
        } else if model.isSearchable {
            TextField(model.references == nil ? L("Search") : L("Key or name"), text: $model.search)
                .textFieldStyle(.roundedBorder)
                .focused($isTyping)
        }
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(model.choices, content: line)
                }
            }
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: model.choices.count <= 9)
            .onChange(of: model.marked, initial: true) { _, marked in
                guard let choice = model.choices.first(where: { $0.id == marked }) else { return }
                scroll.scrollTo(choice.id)
                // The arrow keys move the mark and not the focus, which is all
                // that VoiceOver follows.
                AccessibilityNotification.Announcement(label(of: choice)).post()
            }
        }
        if let references = model.references {
            ReferenceFooter(references: references, hasMatches: !model.choices.isEmpty, stop: model.stopSearch)
        } else if model.choices.isEmpty {
            Text(L("No matches")).foregroundStyle(.secondary)
        }
    }

    private func shown(_ choice: CellInputModel.Choice) -> String { choice.label.isEmpty ? L("Empty text") : choice.label }

    private func label(of choice: CellInputModel.Choice) -> String {
        choice.isCurrent ? L("\(shown(choice)), current value") : shown(choice)
    }

    private func line(_ choice: CellInputModel.Choice) -> some View {
        let isMarked = choice.id == model.marked
        return Button { take(choice.answer) } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark").opacity(choice.isCurrent ? 1 : 0).accessibilityHidden(true)
                Text(verbatim: shown(choice)).italic(!choice.isValue || choice.label.isEmpty).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .foregroundStyle(isMarked ? Color(nsColor: .alternateSelectedControlTextColor) : .primary)
            .background(isMarked ? Color(nsColor: .selectedContentBackgroundColor) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label(of: choice))
        .accessibilityAddTraits(isMarked ? .isSelected : [])
    }

    private var textField: some View {
        TextField(model.column, text: $model.text, prompt: Text(verbatim: model.opened == nil ? "NULL" : ""))
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .focused($isTyping)
            .accessibilityHint(model.note ?? "")
    }

    @ViewBuilder
    private var field: some View {
        textField
        if let note = model.note {
            Text(verbatim: note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if model.hasCalendar {
            if model.isOnCalendar {
                DatePicker(model.column, selection: $model.shownDay, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .environment(\.calendar, CellInputModel.calendar)
                    .environment(\.timeZone, .gmt)
            } else {
                Text(L("The calendar cannot show this value. It can be edited as text."))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        HStack {
            if model.takesNull { Button("NULL") { take(.null) }.accessibilityLabel(L("Set NULL")) }
            if let name = model.defaultName { Button(name) { take(.useDefault) } }
            if model.hasCalendar, model.text.isEmpty { Button(L("Today"), action: model.enterToday) }
            Spacer()
            Button(L("OK"), action: accept).keyboardShortcut(.defaultAction)
        }
        if let keys = model.keys {
            Text(verbatim: keys).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
