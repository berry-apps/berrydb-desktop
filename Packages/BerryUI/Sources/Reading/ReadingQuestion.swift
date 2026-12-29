import AppKit
import BerryCore

/// Asked before each reading of a production database, and of a server that can
/// charge for the rows it reads.
struct ReadingQuestion {
    let table: String
    let place: String
    let isProduction: Bool
    let title: String
    /// What the button says that begins the reading.
    let action: String
    let cost: ReadingCost?
    let way: ReadingWay
    let limits: ReadingLimits

    /// - Parameter window: without one the question stands in front of the app.
    @MainActor
    static func ask(_ question: Self, in window: NSWindow?) async -> Bool {
        await question.makeAlert().isConfirmed(over: window)
    }

    /// Return cancels, since it is pressed out of habit. There is no box to
    /// turn the question off.
    @MainActor
    func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isProduction ? L("\(title) in production?") : title + "?"
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: action).keyEquivalent = ""
        let cancel = alert.addButton(withTitle: L("Cancel"))
        cancel.keyEquivalent = "\r"
        alert.answerEscape(with: cancel)
        return alert
    }

    var lines: [String] {
        let offer = cost?.offers.first { $0.way == way }
        let notes = (offer?.notes ?? []).map(ReadingText.note)
        return [
            place,
            cost.map(ReadingText.size) ?? L("The number of rows is not known."),
            [ReadingText.name(of: way), ReadingText.explanation(of: way)].joined(separator: ": "),
            ReadingText.limits(limits, of: way),
        ] + notes
    }
}
