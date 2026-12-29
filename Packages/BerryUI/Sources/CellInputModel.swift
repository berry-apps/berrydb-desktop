import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What is entered for one cell in the input that opens at it.
@MainActor
@Observable
final class CellInputModel {
    enum Answer: Equatable {
        case text(String), null, useDefault
        /// The cells of a foreign key, by the name of their column.
        case key([String: BerryValue])
    }

    /// One line of the list.
    struct Choice: Identifiable, Equatable {
        let id: Int
        let label: String
        let answer: Answer
        /// Whether the cell holds it now.
        let isCurrent: Bool
        /// False for NULL and the default, which can also be the text of a
        /// value.
        var isValue: Bool {
            switch answer {
            case .null, .useDefault: false
            case .text, .key: true
            }
        }
    }

    let column: String
    let input: CellInput
    /// Nil for a cell that holds no value.
    let opened: String?
    let takesNull: Bool
    /// What leaving the cell to the server is called; nil for a stored row.
    let defaultName: String?
    /// The rows that a cell of a foreign key can refer to.
    let references: ReferenceList?
    /// Whether the cell has a text of its own beside the list, which can be
    /// another value than those that are offered.
    let hasTextAndList: Bool
    /// Whether the blanks at the end of a value are the server's, which are
    /// not shown and make no other value.
    private let isBlankFilled: Bool
    /// Stages an answer and returns why it was refused.
    @ObservationIgnored private let stage: (Answer) -> String?

    var text: String {
        didSet {
            guard text != oldValue else { return }
            problem = nil
            showDay()
            if hasTextAndList { marked = line(of: text) }
            typed = nil
        }
    }
    /// What was typed before an arrow key put a value of the list in its place.
    @ObservationIgnored private var typed: String?
    var search = "" {
        didSet {
            guard search != oldValue else { return }
            guard let references else { return marked = search.isEmpty ? current : choices.first?.id }
            problem = nil
            whenFound = nil
            // A key can be taken before it is found.
            marked = references.isKeyTyped(search) && references.isSingle ? typedID : nil
            references.find(search)
        }
    }
    /// The line of the list that Return chooses. Nil until one is chosen when
    /// none is what the cell holds.
    var marked: Int?
    private(set) var problem: String?

    init(
        column: String, input: CellInput, opened: String?, isUnset: Bool = false, takesNull: Bool, defaultName: String? = nil,
        typed: String? = nil, problem: String? = nil, references: ReferenceList? = nil, offered: [String] = [],
        isBlankFilled: Bool = false, stage: @escaping (Answer) -> String?
    ) {
        self.column = column
        self.input = input
        self.opened = opened.map { isBlankFilled ? ColumnText.withoutFilling($0) : input.edited($0) }
        self.isBlankFilled = isBlankFilled
        self.takesNull = takesNull
        self.defaultName = defaultName
        self.references = references
        hasTextAndList = references == nil && !offered.isEmpty
        self.stage = stage
        text = typed ?? self.opened ?? ""
        self.problem = problem
        allChoices = Self.choices(
            references == nil ? input : nil, self.opened, isUnset: isUnset, takesNull: takesNull, defaultName: defaultName,
            offered: references == nil ? offered : []
        )
        marked = hasTextAndList && typed != nil ? line(of: text) : current
        isOnCalendar = self.opened.map { $0.isEmpty || Self.day(in: $0) != nil } ?? true
        showDay()
        references?.onEnd = { [weak self] in self?.showFound() }
        references?.find("")
    }

    // MARK: List

    let allChoices: [Choice]
    private var current: Int? { choices.first(where: \.isCurrent)?.id }

    /// A value that is not in the list is shown below it: a label the type got
    /// after its labels were read, or the empty text MySQL stores for a value
    /// it did not know.
    private static func choices(
        _ input: CellInput?, _ opened: String?, isUnset: Bool, takesNull: Bool, defaultName: String?, offered: [String]
    ) -> [Choice] {
        var values: [String]
        switch input {
        case .text? where !offered.isEmpty: values = offered
        case .number? where !offered.isEmpty:
            // The cell can have more digits than the check, `1.00` for 1.
            values = offered.map { value in
                guard let opened, SQLNumericLiteral.isValid(opened), Decimal(string: opened) == Decimal(string: value) else { return value }
                return opened
            }
        case .boolean: values = ["true", "false"]
        case .choice(let list): values = list
        case nil: values = []
        default: return []
        }
        if input != nil, let opened, !values.contains(opened) { values.append(opened) }
        var choices = values.enumerated().map { Choice(id: $0.offset, label: $0.element, answer: .text($0.element), isCurrent: $0.element == opened) }
        if takesNull { choices.append(Choice(id: choices.count, label: "NULL", answer: .null, isCurrent: opened == nil && !isUnset)) }
        if let defaultName { choices.append(Choice(id: choices.count, label: defaultName, answer: .useDefault, isCurrent: isUnset)) }
        return choices
    }

    var isList: Bool { references != nil || !allChoices.isEmpty }
    /// A short list is seen at once.
    var isSearchable: Bool { references != nil || (allChoices.count > 8 && !hasTextAndList) }

    private func line(of text: String) -> Int? {
        let text = isBlankFilled ? ColumnText.withoutFilling(text) : text
        return allChoices.first { $0.answer == .text(text) }?.id
    }

    var choices: [Choice] {
        let fixed = search.isEmpty ? allChoices : allChoices.filter { $0.label.localizedStandardContains(search) }
        guard let references else { return fixed }
        let rows = references.page.rows.enumerated().map { index, row in
            Choice(
                id: typedID + 1 + index, label: references.label(of: row), answer: .key(references.cells(of: row)),
                isCurrent: references.isCurrent(row)
            )
        }
        guard references.takes(search) else { return fixed + rows }
        return [Choice(id: typedID, label: L("Use “\(search)”"), answer: .text(search), isCurrent: false)] + fixed + rows
    }

    // MARK: Rows of a foreign key

    /// The line for the text as it is typed; those of the rows follow it.
    private var typedID: Int { allChoices.count }
    /// The rows are those of an earlier text until the search has ended, or
    /// has found the typed key.
    var isWaiting: Bool {
        guard let references, !search.isEmpty else { return false }
        return references.isSearching && !references.hasKeyRows
    }
    /// Accepts again once the text that was accepted has been searched.
    @ObservationIgnored var whenFound: (() -> Void)?

    /// Marks the row of a typed key, or else the first that was found by a
    /// name. The text itself is marked where it is a key that no row has, and
    /// where nothing was found that could be meant.
    private func showFound() {
        guard let references else { return }
        if search.isEmpty {
            if marked == nil { marked = current }
        } else if let row = references.exactRow {
            marked = typedID + 1 + row
        } else if references.isKeyTyped(search) || references.page.rows.isEmpty {
            marked = references.takes(search) ? typedID : nil
        } else {
            marked = typedID + 1
        }
        let accept = whenFound
        whenFound = nil
        // Part of a name is only taken for a key by someone who sees that
        // no row was found.
        if marked != typedID || references.isKeyTyped(search) { accept?() }
    }

    func stopSearch() {
        whenFound = nil
        references?.stop()
    }

    func move(by step: Int) {
        guard !isWaiting else { return }
        let shown = choices
        guard !shown.isEmpty else { return }
        let index = shown.firstIndex { $0.id == marked } ?? (step > 0 ? -1 : shown.count)
        let line = shown[min(max(index + step, 0), shown.count - 1)]
        if hasTextAndList {
            let own = marked == nil ? text : typed
            // Above the first line is what was typed.
            if index == 0, step < 0, let own { return text = own }
            // NULL and the default are no text, and only Return takes them.
            if case .text(let value) = line.answer { text = value } else { text = opened ?? "" }
            typed = own
        }
        marked = line.id
    }

    // MARK: Calendar

    /// The calendar of macOS turns to the Julian one before 1583, and the
    /// databases do not.
    private static let firstYear = 1583

    var hasCalendar: Bool {
        if case .temporal(let column) = input { column.hasDay } else { false }
    }

    /// False for a cell that was opened with a value such as `infinity`, until
    /// a day is typed.
    private(set) var isOnCalendar = true
    /// The day in the text. While another one is typed the last one stays.
    private var day: Date?

    private func showDay() {
        let found = Self.day(in: text)
        if found != nil || text.isEmpty {
            day = found
            isOnCalendar = true
        }
    }

    private static func day(in text: String) -> Date? {
        guard let found = CellInput.day(in: text), found.year >= firstYear,
              let days = BerryValue.daysSince1970(year: found.year, month: found.month, day: found.day)
        else { return nil }
        return Date(timeIntervalSince1970: Double(days) * 86_400)
    }

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// The day it is where the user is, as the calendar of the input has it.
    private static var today: Date {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        return calendar.date(from: parts) ?? Date()
    }

    /// The calendar shows today as chosen when there is no value, and a click
    /// on the chosen day does nothing.
    func enterToday() { shownDay = Self.today }

    /// Without a value the calendar opens on today, which is not entered until
    /// a day is chosen.
    var shownDay: Date {
        get { day ?? Self.today }
        set {
            let parts = Self.calendar.dateComponents([.year, .month, .day], from: newValue)
            guard let year = parts.year, let month = parts.month, let day = parts.day, (Self.firstYear...9999).contains(year),
                  let new = CellInput.setting(year: year, month: month, day: day, in: text)
            else { return }
            text = new
        }
    }

    /// The first step from no value enters today.
    func step(_ unit: Calendar.Component, by count: Int) {
        guard isOnCalendar else { return }
        shownDay = day == nil ? Self.today : Self.calendar.date(byAdding: unit, value: count, to: shownDay) ?? shownDay
    }

    // MARK: Answer

    var hasChanges: Bool {
        guard !isList || hasTextAndList, text != (opened ?? "") else { return false }
        return !isBlankFilled || opened != ColumnText.withoutFilling(text)
    }

    /// Stages what is typed. False when it was refused, which `problem` says.
    /// A text that was not changed is no edit.
    ///
    /// In the search of a foreign key a typed key counts, and a part of a name
    /// does not.
    func finish() -> Bool {
        guard let references else { return hasChanges ? take(.text(text)) : true }
        guard references.isKeyTyped(search) || (!isWaiting && references.exactRow != nil),
              let choice = choices.first(where: { $0.id == marked ?? typedID })
        else { return true }
        return take(choice.answer)
    }

    func take(_ answer: Answer) -> Bool {
        if choices.contains(where: { $0.answer == answer && $0.isCurrent }) { return true }
        problem = stage(answer)
        return problem == nil
    }

    /// Return and Tab: the marked line, or what is typed. Without either the
    /// cell stays as it is, and only a search that finds nothing is not left.
    func accept() -> Bool {
        guard isList else { return finish() }
        guard let choice = choices.first(where: { $0.id == marked }) else { return hasTextAndList ? finish() : search.isEmpty }
        return take(choice.answer)
    }

    var note: String? {
        guard case .temporal(let column) = input else { return nil }
        return column.note
    }

    /// The keys for what else a click does (`CellInputPopover.handle`).
    var keys: String? {
        guard !isList else { return nil }
        var keys: [String] = []
        if hasCalendar, isOnCalendar { keys += ["↑↓ " + L("Day"), "⇞⇟ " + L("Month")] }
        if hasCalendar { keys.append("⌃⌘T " + L("Today")) }
        if takesNull { keys.append("⌃⌘N NULL") }
        if let defaultName { keys.append("⌃⌘U " + defaultName) }
        // A key stays on the line of what it does.
        return keys.isEmpty ? nil : keys.map { $0.replacingOccurrences(of: " ", with: "\u{A0}") }.joined(separator: "   ")
    }
}

extension TemporalColumn {
    /// The form of a value, and the zone a time is read in.
    var note: String {
        switch clock {
        case nil: L("Year, month and day, such as 2025-01-31")
        case .local where !hasDay: L("Hours, minutes and seconds, such as 14:30:00")
        case .local: L("Without a time zone")
        case .moment: L("With a time zone. Times are shown and entered in UTC; add an offset such as +07:00 for another one.")
        case .connection: L("Stored with a time zone. Times are in the time zone of the connection.")
        case .offset: L("With a time zone, written as an offset such as +07:00. A time without one is in UTC.")
        }
    }
}

extension CellInput.Refusal {
    func message(for text: String) -> String {
        let text = text.count > 100 ? String(text.prefix(100)) + "…" : text
        return switch self {
        case .noNumber: L("“\(text)” is not a valid number for this column")
        case .notWhole: L("“\(text)” is not a whole number, which this column needs")
        case .tooLarge: L("“\(text)” is too large for this column")
        case .tooSmall: L("“\(text)” is too close to 0 for this column")
        case .negative: L("“\(text)” is below 0, which this column does not take")
        case .outOfRange(let low, let high): L("“\(text)” is outside the range of this column, \(low) to \(high)")
        case .notBoolean: L("“\(text)” is neither true nor false")
        case .notListed: L("“\(text)” is not one of the values this column had when the table was opened")
        case .notTemporal(let example): L("“\(text)” is not in a form this column takes. Write it like \(example).")
        case .tooPrecise(0): L("“\(text)” has digits after the decimal point. This column keeps none.")
        case .tooPrecise(let digits) where digits < 0:
            L("“\(text)” is not a multiple of \("1" + String(repeating: "0", count: -digits)). This column keeps no smaller digits.")
        case .tooPrecise(let digits): L("“\(text)” has too many digits after the decimal point. This column keeps \(digits).")
        case .tooPreciseForMinutes: L("“\(text)” has seconds. This column keeps only hours and minutes.")
        case .betweenTicks: L("“\(text)” is between two times this column can keep. It keeps 3 digits of a second, and the last one is 0, 3 or 7.")
        case .empty: L("This column takes neither NULL nor an empty text")
        }
    }
}
