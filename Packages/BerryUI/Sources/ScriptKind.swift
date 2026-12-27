import BerryAI
import BerryDataSourceKit
import Foundation

/// Which store a script is for, by its text alone.
enum ScriptKind {
    /// Nil for SQL and for a text that does not tell.
    static func of(_ text: String) -> DataSourceKind? {
        guard StoredRequest.isOne(text) else {
            let first = try? MongoShellParser.statement(in: text, at: 0)
            return first == nil ? nil : .document
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)), let keys = object as? [String: Any] else { return nil }
        // Each of the two scripts has to name what it reads.
        switch (keys["collection"] is String, keys["index"] is String) {
        case (true, false): return .vector
        case (false, true): return .search
        default: return nil
        }
    }
}
