import CryptoKit
import Foundation
import GRDB

/// A text of an open editor that holds a password is stored encrypted: the
/// tab has to come back exactly as it was typed, so a mask is no choice. The
/// caller decides which texts these are and has the key that seals the saved
/// connections, from which the one for the texts is derived.
extension EditorSessionRecord {
    private static func textKey(from key: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data("berrydb.editor.text.v1".utf8), outputByteCount: 32)
    }

    /// The tab the text belongs to, so that it opens in no other one.
    private var owner: Data { Data(id.uuidString.utf8) }

    /// Moves the text into `sealedText`.
    public mutating func sealText(key: SymmetricKey) throws {
        let box = try AES.GCM.seal(Data(text.utf8), using: Self.textKey(from: key), authenticating: owner)
        guard let combined = box.combined else { throw CryptoKitError.incorrectParameterSize }
        sealedText = combined
        text = ""
    }

    /// The text as it was typed, nil when it is encrypted and `key` does not
    /// open it. A build that does not know `sealedText` leaves an earlier one
    /// beside the text it saves, so a text that is there counts.
    public func openedText(key: SymmetricKey?) -> String? {
        guard let sealedText, text.isEmpty else { return text }
        guard let key, let box = try? AES.GCM.SealedBox(combined: sealedText),
              let opened = try? AES.GCM.open(box, using: Self.textKey(from: key), authenticating: owner)
        else { return nil }
        return String(decoding: opened, as: UTF8.self)
    }
}

extension BerryStore {
    /// Stores the encrypted form of a text that was stored as it is. The file
    /// is rewritten at a later start, so that it keeps no copy of the text
    /// (`BerryStore.eraseDeletedContent()`).
    public func replaceEditorText(with record: EditorSessionRecord) throws {
        try write { db in
            try record.update(db)
            try db.execute(sql: "INSERT OR IGNORE INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
        }
    }
}
