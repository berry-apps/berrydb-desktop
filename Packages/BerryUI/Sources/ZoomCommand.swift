import AppKit

/// The keys that make a diagram or the text of a query editor larger and
/// smaller.
enum ZoomCommand {
    case zoomIn, zoomOut, actualSize, fit

    init?(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == .command || modifiers == [.command, .shift] else { return nil }
        switch event.charactersIgnoringModifiers {
        // The plus of many keyboards is the equals sign with Shift.
        case "+", "=": self = .zoomIn
        case "-" where modifiers == .command: self = .zoomOut
        case "0" where modifiers == .command: self = .actualSize
        case "9" where modifiers == .command: self = .fit
        default: return nil
        }
    }
}
