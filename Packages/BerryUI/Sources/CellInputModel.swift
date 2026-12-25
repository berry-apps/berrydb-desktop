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
        var isValue: Bool { if case .text = answer { true } else { false } }
    }

    let column: String
    let input: CellInput
    /// Nil for a cell that holds no value.
    let opened: String?
    let takesNull: Bool
    /// What leaving the cell to the server is called; nil for a stored row.
    let defaultName: String?
    /// Stages an answer and returns why it was refused.
    @ObservationIgnored private let stage: (Answer) -> String?

    var text: String {
        didSet { if text != oldValue { problem = nil } }
    }
    var search = "" {
        didSet { if search != oldValue { marked = choices.first?.id } }
    }
    /// The line of the list that Return chooses.
    var marked: Int?
    private(set) var problem: String?

    init(
        column: String, input: CellInput, opened: String?, isUnset: Bool = false, takesNull: Bool, defaultName: String? = nil,
        typed: String? = nil, problem: String? = nil, stage: @escaping (Answer) -> String?
    ) {
        self.column = column
        self.input = input
        self.opened = opened.map(input.edited)
        self.takesNull = takesNull
        self.defaultName = defaultName
        self.stage = stage
        text = typed ?? self.opened ?? ""
        self.problem = problem
        allChoices = Self.choices(input, self.opened, isUnset: isUnset, takesNull: takesNull, defaultName: defaultName)
        marked = allChoices.first(where: \.isCurrent)?.id ?? allChoices.first?.id
    }

    // MARK: List

    let allChoices: [Choice]

    private static func choices(
        _ input: CellInput, _ opened: String?, isUnset: Bool, takesNull: Bool, defaultName: String?
    ) -> [Choice] {
        let values: [String]
        switch input {
        case .boolean: values = ["true", "false"]
        case .choice(let list): values = list
        default: return []
        }
        var choices = values.enumerated().map { Choice(id: $0.offset, label: $0.element, answer: .text($0.element), isCurrent: $0.element == opened) }
        if takesNull { choices.append(Choice(id: choices.count, label: "NULL", answer: .null, isCurrent: opened == nil && !isUnset)) }
        if let defaultName { choices.append(Choice(id: choices.count, label: defaultName, answer: .useDefault, isCurrent: isUnset)) }
        return choices
    }

    var isList: Bool { !allChoices.isEmpty }
    /// A short list is seen at once.
    var isSearchable: Bool { allChoices.count > 8 }

    var choices: [Choice] {
        guard !search.isEmpty else { return allChoices }
        return allChoices.filter { $0.label.localizedStandardContains(search) }
    }

    func move(by step: Int) {
        let shown = choices
        guard !shown.isEmpty else { return }
        let index = shown.firstIndex { $0.id == marked } ?? (step > 0 ? -1 : shown.count)
        marked = shown[min(max(index + step, 0), shown.count - 1)].id
    }

    // MARK: Calendar

    /// The calendar of macOS turns to the Julian one before 1583, and the
    /// databases do not.
    private static let firstYear = 1583

    var hasCalendar: Bool {
        switch input {
        case .date, .timestamp: true
        default: false
        }
    }

    /// False for a value such as `infinity`, which is edited as text.
    var isOnCalendar: Bool { text.isEmpty || day != nil }

    private var day: Date? {
        guard let found = CellInput.day(in: text), found.year >= Self.firstYear,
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
            guard let year = parts.year, let month = parts.month, let day = parts.day, (Self.firstYear...9999).contains(year) else { return }
            text = CellInput.setting(year: year, month: month, day: day, in: text)
        }
    }

    // MARK: Answer

    var hasChanges: Bool { !isList && text != (opened ?? "") }

    /// Stages what is typed. False when it was refused, which `problem` says.
    /// A text that was not changed is no edit.
    func finish() -> Bool { hasChanges ? take(.text(text)) : true }

    func take(_ answer: Answer) -> Bool {
        if allChoices.contains(where: { $0.answer == answer && $0.isCurrent }) { return true }
        problem = stage(answer)
        return problem == nil
    }

    /// Return and Tab: the marked line, or what is typed.
    func accept() -> Bool {
        guard isList else { return finish() }
        guard let choice = choices.first(where: { $0.id == marked }) else { return false }
        return take(choice.answer)
    }

    var note: String? {
        switch input {
        case .timestamp(.local): L("Without a time zone")
        case .timestamp(.moment): L("With a time zone. Times are shown and entered in UTC; add an offset such as +07:00 for another one.")
        case .timestamp(.connection): L("Stored with a time zone. Times are in the time zone of the connection.")
        case .timestamp(.offset): L("With a time zone, written as an offset such as +07:00")
        case .time: L("Hours, minutes and seconds, such as 14:30:00")
        case .date: L("Year, month and day, such as 2025-01-31")
        default: nil
        }
    }
}

extension NumberLimit.Refusal {
    func message(for text: String) -> String {
        switch self {
        case .noNumber: L("“\(text)” is not a valid number for this column")
        case .notWhole: L("“\(text)” is not a whole number, which this column needs")
        case .tooLarge: L("“\(text)” is too large for this column")
        case .outOfRange(let low, let high): L("“\(text)” is outside the range of this column, \(low.description) to \(high.description)")
        }
    }
}
