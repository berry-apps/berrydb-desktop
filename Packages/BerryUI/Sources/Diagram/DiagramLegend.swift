import BerryDiagram
import SwiftUI

/// What the symbols of a diagram mean, drawn as the diagram draws them.
struct DiagramLegend: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
            ForEach(DiagramSymbol.allCases, id: \.self) { symbol in
                row(Self.text(for: symbol)) { picture(of: symbol) }
                // After the marks of the columns, before those of the lines.
                if symbol == .primaryAndForeignKey {
                    row(L("The column may be NULL")) { Text(verbatim: "text?").font(.system(size: 11, design: .monospaced)) }
                    Divider()
                }
                if symbol == .missingTable { Divider() }
            }
            Divider()
            Text(L("Drag from either end of a column to another column to make a foreign key."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 260, alignment: .leading)
        }
        .font(.callout)
        .padding(12)
    }

    private func row(_ text: String, @ViewBuilder symbol: () -> some View) -> some View {
        GridRow {
            symbol().frame(width: DiagramPainter.symbolSize.width).accessibilityHidden(true)
            Text(verbatim: text)
        }
    }

    private func picture(of symbol: DiagramSymbol) -> some View {
        let colors: DiagramPalette = colorScheme == .dark ? .dark : .light
        let palette = contrast == .increased ? colors.withIncreasedContrast : colors
        return Canvas { context, _ in
            context.withCGContext { DiagramDrawing.painter.draw(symbol, in: $0, palette: palette) }
        }
        .frame(width: DiagramPainter.symbolSize.width, height: DiagramPainter.symbolSize.height)
    }

    static func text(for symbol: DiagramSymbol) -> String {
        switch symbol {
        case .primaryKey: L("Primary key")
        case .foreignKey: L("Foreign key")
        case .primaryAndForeignKey: L("Primary and foreign key")
        case .exactlyOne: L("Exactly one row")
        case .zeroOrOne: L("One row or none")
        case .zeroOrMany: L("Any number of rows")
        case .notEnforced: L("Key the database does not enforce")
        case .likely: L("Likely relationship that no foreign key declares")
        case .confirmed: L("Relationship that a person confirmed and no foreign key declares")
        case .missingTable: L("Table not on the diagram, click to add")
        case .added: L("New, not applied yet")
        case .changed: L("Changed, not applied yet")
        case .removed: L("To be removed, not applied yet")
        }
    }
}
