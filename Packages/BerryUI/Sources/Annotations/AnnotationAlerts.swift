import AppKit
import BerryDriverKit

/// The questions about names that stop everything else for a moment.
@MainActor
enum AnnotationAlerts {
    /// Asks which name stands beside what this person confirms. Empty for
    /// none, and nil to leave the one of before, which only a change can.
    static func askAuthor(_ proposed: String, isChange: Bool) -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = proposed
        return switch authorAlert(field, isChange: isChange).runModal() {
        case .alertFirstButtonReturn: field.stringValue
        case .alertSecondButtonReturn: ""
        default: isChange ? nil : ""
        }
    }

    static func authorAlert(_ field: NSTextField, isChange: Bool, bundle: Bundle = berryModuleBundle) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Which name should stand beside what you confirm?", bundle: bundle)
        alert.informativeText = String(
            localized: "Others see it in a file of names, descriptions and answers. BerryDB asks only once. It can be changed where these texts are written.",
            bundle: bundle
        )
        field.setAccessibilityLabel(String(localized: "Your name", bundle: bundle))
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Use This Name", bundle: bundle))
        let without = alert.addButton(withTitle: String(localized: "Without a Name", bundle: bundle))
        let escape = isChange ? alert.addButton(withTitle: String(localized: "Cancel", bundle: bundle)) : without
        escape.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = field
        return alert
    }

    /// Asks what goes into a file with the texts. Nil to stop.
    static func askExport(_ export: AnnotationExport) -> AnnotationExport.Answer? {
        let authors = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let rowValues = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let notShown = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let alert = exportAlert(export, authors: authors, rowValues: rowValues, notShown: notShown)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return AnnotationExport.Answer(
            withAuthors: authors.state == .on, withRowValues: rowValues.state == .on, withNotShown: notShown.state == .on
        )
    }

    /// A box that has nothing to ask about is off and not in the alert.
    static func exportAlert(
        _ export: AnnotationExport, authors: NSButton, rowValues: NSButton, notShown: NSButton, bundle: Bundle = berryModuleBundle
    ) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Export names and descriptions?", bundle: bundle)
        var remarks = [
            String(
                localized: "The file has the names, the descriptions, the answers to findings, who confirmed them and when. BerryDB adds no host, user or connection name.",
                bundle: bundle
            ),
        ]
        if let database = export.database { remarks.insert(AnnotationScreenText.database(database, bundle: bundle), at: 0) }
        var boxes: [NSButton] = []
        authors.state = export.people.isEmpty ? .off : .on
        if !export.people.isEmpty {
            remarks.append(String(localized: "Confirmed by: \(firstNames(export.people))", bundle: bundle))
            authors.title = String(localized: "Include the names of these people", bundle: bundle)
            boxes.append(authors)
        }
        // Data of the rows, and entries that nobody can look at before they
        // go, are asked for each time.
        for box in [rowValues, notShown] { box.state = .off }
        if export.withRowValues > 0 {
            remarks.append(String(localized: "Some entries hold values from rows.", bundle: bundle))
            rowValues.title = String(localized: "Include entries that hold values from rows: \(export.withRowValues)", bundle: bundle)
            boxes.append(rowValues)
        }
        if export.notShown > 0 {
            remarks.append(String(localized: "Entries that this version cannot show can hold values from rows.", bundle: bundle))
            notShown.title = String(localized: "Include entries that this version cannot show: \(export.notShown)", bundle: bundle)
            boxes.append(notShown)
        }
        if export.isBeforeDeletion, export.withRowValues + export.notShown > 0 {
            remarks.append(String(localized: "What is left out of the file is deleted with the connection.", bundle: bundle))
        }
        alert.informativeText = remarks.joined(separator: "\n\n")
        for box in boxes { box.sizeToFit() }
        if boxes.count > 1 {
            let stack = NSStackView(views: boxes)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
            alert.accessoryView = stack
        } else {
            alert.accessoryView = boxes.first
        }
        alert.addButton(withTitle: String(localized: "Export…", bundle: bundle))
        // AppKit gives Escape to a button titled "Cancel" in English only.
        alert.addButton(withTitle: String(localized: "Cancel", bundle: bundle)).keyEquivalent = "\u{1b}"
        return alert
    }

    static func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }
}
