import BerryKeyValueKit
import Observation
import SwiftUI

/// Everything that is open of one key-value connection. The parts keep what
/// they hold while another one is in front.
@MainActor
@Observable
final class KeyValueWorkspace {
    enum Part: Hashable { case keys, console }

    var part = Part.keys
    let browser: KeyBrowserModel
    let console: KeyConsoleModel

    init(browser: KeyBrowserModel, channels: KeyChannelAccess) {
        self.browser = browser
        console = KeyConsoleModel(database: browser.database, access: channels)
    }

    func openKey(_ key: KeyValueBytes) {
        part = .keys
        Task { await browser.open(key) }
    }

    func close() {
        browser.stopScan()
        console.close()
    }
}

struct KeyValueWorkspaceView: View {
    @Bindable var workspace: KeyValueWorkspace

    var body: some View {
        VStack(spacing: 0) {
            Picker(L("View"), selection: $workspace.part) {
                Text(L("Keys")).tag(KeyValueWorkspace.Part.keys)
                Text(L("Console")).tag(KeyValueWorkspace.Part.console)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .padding(BerryTheme.Space.sm)
            Divider()
            switch workspace.part {
            case .keys:
                KeyValueBrowserView(model: workspace.browser)
            case .console:
                KeyConsoleView(
                    model: workspace.console, listDatabase: workspace.browser.database,
                    onOpenKey: { workspace.openKey($0) }
                )
            }
        }
    }
}
