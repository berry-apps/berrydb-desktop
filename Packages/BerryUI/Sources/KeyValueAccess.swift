import BerryDriverKit
import BerryKeyValueKit
import SwiftUI

/// What the key-value views do on their connection. Writes go through
/// `KeyValueWriteGate`, whatever starts them.
@MainActor
struct KeyValueAccess {
    var scan: @MainActor (_ pattern: String, _ cursor: String?) async throws -> KeyValueScanPage
    var page: @MainActor (_ key: KeyValueBytes, _ next: String?) async throws -> KeyValuePage
    var ttl: @MainActor (_ key: KeyValueBytes) async throws -> TimeInterval?
    /// The bytes each key takes, as far as the server says.
    var memory: @MainActor (_ keys: [KeyValueBytes]) async throws -> [Int?]
    var write: @MainActor (KeyValueChangeSet) async throws -> Void
    /// Switches the numbered database without reconnecting; the reason when
    /// that failed.
    var selectDatabase: @MainActor (Int) async -> String?
}

/// Every control that writes to a key-value store is one of these. It is
/// inactive on a read-only connection.
struct KeyValueWriteButton<Label: View>: View {
    var role: ButtonRole?
    let action: @MainActor () async -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(role: role) { Task { await action() } } label: { label }.startsWrite()
    }
}

extension KeyValueWriteButton where Label == Text {
    init(_ title: String, role: ButtonRole? = nil, action: @escaping @MainActor () async -> Void) {
        self.init(role: role, action: action) { Text(verbatim: title) }
    }
}

extension KeyValueBytes {
    /// `display` for a row, which has no room for a value of megabytes.
    var rowText: String {
        let limit = 400
        guard data.count > limit else { return display }
        return KeyValueBytes(Data(Self.withoutCutCharacter(data.prefix(limit)))).display + "…"
    }

    /// Whether a row can leave out a part of it: one shows four lines, which
    /// in a narrow window hold about this much.
    var isLongForRow: Bool { data.count > 120 || data.contains(UInt8(ascii: "\n")) }

    /// All of it, for the clipboard: a text as it is, and other bytes as the
    /// console reads them back.
    var copied: String { text ?? quoted }

    /// All of it, for the viewer.
    var viewed: BerryValue { if let text { .text(text) } else { .bytes(data) } }
}
