import BerryStore
import CryptoKit
import Foundation
import SwiftUI

/// The SQL tabs that a connect left out because their encrypted text could
/// not be read. Their texts stay stored.
struct UnopenedTexts: Equatable {
    struct Tab: Equatable {
        let id: UUID
        let title: String
    }

    let tabs: [Tab]
    /// There is a key, and it does not fit. Another attempt gives the same.
    let isFinal: Bool

    var titles: String { tabs.map { "“\($0.title)”" }.joined(separator: ", ") }

    var message: String {
        if isFinal {
            L("Not opened: \(titles). The key in the Keychain does not fit the encrypted text of these SQL tabs, so BerryDB can no longer open it. It stays stored until you delete it.")
        } else {
            L("Not opened: \(titles). The text of these SQL tabs is encrypted, and BerryDB could not get the key for it from the Keychain. The text stays stored.")
        }
    }
}

extension WorkspaceViewModel {
    /// The key for the encrypted texts, nil where the Keychain gives none. It
    /// is asked again if it refused before, which can block.
    func textKey() async -> SymmetricKey? {
        guard let store, seals.isUsed else { return nil }
        let keeper = seals
        return await Task.detached { try? keeper.key(for: store) }.value
    }

    /// Deletes the texts that `asked` named, after the person agreed to that.
    func delete(_ asked: UnopenedTexts) {
        guard asked.isFinal, asked == unopenedTexts, let store else { return }
        do {
            for tab in asked.tabs { try store.deleteEditorSession(id: tab.id) }
            unopenedTexts = nil
        } catch {
            quickActionError = L("The data could not be deleted: \(error.localizedDescription)")
        }
    }
}

/// Names the tabs that are missing, and leads to deleting texts that no key
/// opens any more.
struct UnopenedTextsNotice: View {
    let viewModel: WorkspaceViewModel
    @State private var asked: UnopenedTexts?

    var body: some View {
        if let texts = viewModel.unopenedTexts {
            WindowNotice(text: texts.message) {
                Image(systemName: "lock.doc").accessibilityHidden(true)
            } action: {
                if texts.isFinal { Button(L("Delete These Texts…")) { asked = texts } }
                Button(L("Close")) { viewModel.unopenedTexts = nil }
            }
            .confirmationDialog(
                L("Delete the text of these SQL tabs?"),
                isPresented: Binding(get: { asked == texts }, set: { if !$0 { asked = nil } }),
                titleVisibility: .visible, presenting: asked
            ) { asked in
                Button(L("Delete"), role: .destructive) { viewModel.delete(asked) }
            } message: { asked in
                Text(L("\(asked.titles) cannot be brought back, even if the earlier key is found."))
            }
        }
    }
}
