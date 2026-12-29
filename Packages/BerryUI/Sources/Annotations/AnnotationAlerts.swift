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

    /// Asks whether the names of `people` go into a file. Nil to stop.
    static func askWithAuthors(_ people: [String]) -> Bool? {
        let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let alert = exportAlert(people, box)
        return alert.runModal() == .alertFirstButtonReturn ? box.state == .on : nil
    }

    static func exportAlert(_ people: [String], _ box: NSButton, bundle: Bundle = berryModuleBundle) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Export names and descriptions?", bundle: bundle)
        alert.informativeText = [
            String(
                localized: "The file has the names, the descriptions, the answers to findings, who confirmed them and when. BerryDB adds no host, user or connection name.",
                bundle: bundle
            ),
            String(localized: "Confirmed by: \(firstNames(people))", bundle: bundle),
        ].joined(separator: "\n\n")
        box.title = String(localized: "Include the names of these people", bundle: bundle)
        box.state = .on
        box.sizeToFit()
        alert.accessoryView = box
        alert.addButton(withTitle: String(localized: "Export…", bundle: bundle))
        // AppKit gives Escape to a button titled "Cancel" in English only.
        alert.addButton(withTitle: String(localized: "Cancel", bundle: bundle)).keyEquivalent = "\u{1b}"
        return alert
    }

    static func tell(_ text: String) {
        let alert = NSAlert()
        alert.messageText = L("The names were exported")
        alert.informativeText = text
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }
}
