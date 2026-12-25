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
    SELECT o.id, c.name, SUM(o.price) AS total
    FROM orders o
    \tJOIN customers c ON c.id = o.customer_id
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
                Section(L("Format")) {
                    Picker(L("Indent"), selection: $settings.format.indent) {
                        ForEach([2, 4], id: \.self) { Text(L("\($0) spaces")).tag($0) }
                    }
                    Picker(L("Keywords"), selection: $settings.format.uppercasesKeywords) {
                        Text(L("In capitals")).tag(true)
                        Text(L("As typed")).tag(false)
                    }
                    Picker(L("Commas"), selection: $settings.format.commasLead) {
                        Text(L("At the end of a line")).tag(false)
                        Text(L("At the start of a line")).tag(true)
                    }
                }
            }
            .formStyle(.grouped)
            .contentMargins(.vertical, 4, for: .scrollContent)
            Text(L("Used by the query editors of all databases. ⌘+ and ⌘− change the size in one tab, and ⌘0 returns to this one."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SQLEditorTextView(
                text: .constant(Self.sample), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {}, settings: settings, isSample: true
            )
            .frame(maxWidth: .infinity)
            // Its lines and no more, so that the form shows every choice.
            .frame(height: 112)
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
