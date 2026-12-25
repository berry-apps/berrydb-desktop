import SwiftUI

/// The "Editor" settings tab: the font, the size and the layout of the text
/// in every query editor.
public struct EditorSettingsView: View {
    @Bindable private var settings: EditorSettings
    @State private var families: (fixedWidth: [String], other: [String]) = ([], [])

    public init() { self.init(settings: .shared) }

    init(settings: EditorSettings) { self.settings = settings }

    private static let sample = """
    -- Orders of this year
    SELECT o.id, c.name, SUM(i.price) AS total
    FROM orders o
    \tJOIN customers c ON c.id = o.customer_id
    \tJOIN order_items i ON i.order_id = o.id
    WHERE o.created_at >= '2026-01-01' AND c.city = 'Hanoi'
    GROUP BY o.id, c.name;
    """

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Editor")).font(.headline)
            Form {
                Picker(L("Font"), selection: $settings.style.family) {
                    Text(L("Standard")).tag("")
                    if settings.style.isFontMissing {
                        Text(L("\(settings.style.family) (not installed)")).tag(settings.style.family)
                    }
                    Section(L("Fixed Width")) { names(families.fixedWidth) }
                    Section(L("Other Fonts")) { names(families.other) }
                }
                if settings.style.isFontMissing {
                    Label(
                        L("\(settings.style.family) is not installed on this Mac. The standard font is used instead."),
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                Stepper(value: $settings.style.size, in: EditorStyle.sizes) {
                    LabeledContent(L("Font Size"), value: L("\(Int(settings.style.size)) pt"))
                }
                Stepper(value: $settings.style.tabWidth, in: EditorStyle.tabWidths) {
                    LabeledContent(L("Tab Width"), value: L("\(settings.style.tabWidth) characters"))
                }
                Toggle(L("Wrap Long Lines"), isOn: $settings.style.wrapsLines)
            }
            .formStyle(.grouped)
            Text(L("Used by the query editors of all databases. ⌘+ and ⌘− change the size in one editor, and ⌘0 returns to this one."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SQLEditorTextView(
                text: .constant(Self.sample), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {}, settings: settings, isSample: true
            )
            .frame(maxWidth: .infinity, minHeight: 190)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
        }
        .padding(16)
        .frame(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
        .onAppear { families = EditorStyle.installedFamilies() }
    }

    private func names(_ families: [String]) -> some View {
        ForEach(families, id: \.self) { Text(verbatim: $0).tag($0) }
    }
}
