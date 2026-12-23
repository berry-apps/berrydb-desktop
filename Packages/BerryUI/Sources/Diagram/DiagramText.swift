import Foundation

/// The words around a diagram.
enum DiagramText {
    /// Why a reading failed: the server's own words, or the app's where the
    /// app gave up.
    static func reason(for error: any Error, bundle: Bundle = berryModuleBundle) -> String {
        switch error {
        case DiagramReader.Failure.tookTooLong(let limit):
            String(localized: "The server did not answer within \(limit.components.seconds) seconds.", bundle: bundle)
        case DiagramReader.Failure.databaseRefused(let name, let reason):
            String(localized: "The server did not allow reading the database \(name): \(reason)", bundle: bundle)
        case is CancellationError:
            String(localized: "The connection was closed.", bundle: bundle)
        default:
            error.localizedDescription
        }
    }

    /// Stands on a card in place of its columns, so it has to be short.
    static func columnsNotRead(bundle: Bundle = berryModuleBundle) -> String {
        String(localized: "Columns not read", bundle: bundle)
    }
}
