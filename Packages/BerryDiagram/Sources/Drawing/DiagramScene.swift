import CoreGraphics

/// Everything on a diagram with its place, in points, y running down. It
/// holds no colours and no fonts, so one scene is drawn in every palette and
/// on screen and paper alike.
public struct DiagramScene: Sendable, Equatable {
    struct Text: Sendable, Equatable {
        let string: String
        let role: DiagramTextRole
        /// The left edge, and the room up to where it is cut.
        let x: CGFloat
        let width: CGFloat
        /// The height of the middle of the capital letters.
        let middle: CGFloat
    }

    enum KeySymbol: Sendable { case primary, foreign, primaryAndForeign }

    struct Row: Sendable, Equatable {
        let name: Text
        let type: Text
        let symbol: KeySymbol?
        let isListedForKey: Bool

        /// From the start of the name to the end of the type.
        var room: CGFloat { type.x + type.width - name.x }
    }

    struct Card: Sendable, Equatable {
        let id: DiagramNodeID
        let frame: CGRect
        let headerHeight: CGFloat
        /// The table the diagram was opened from.
        let isRoot: Bool
        /// The number of its schema, when there are several.
        let group: Int?
        let name: Text
        let schema: Text?
        /// Whether a table of another schema has the same name.
        let isNameShared: Bool
        let rows: [Row]
        /// Why there are no columns, or how many are left out.
        let footnote: Text?
    }

    /// The mark at one end of a line.
    struct Mark: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            case parent(DiagramCardinality.ParentEnd)
            case child(DiagramCardinality.ChildEnd)
        }

        let kind: Kind
        /// Where it starts: at the card, or where the branches of a key of
        /// several columns meet.
        let point: CGPoint
        /// 1 when the line goes to the right from there, and -1 to the left.
        let direction: CGFloat
        /// How far it may reach up and down, less in a row with other lines.
        let reach: CGFloat
        /// Whether it stands on the branches of several columns.
        let isOnBranches: Bool

        /// The part of the line that the mark draws itself.
        var length: CGFloat {
            switch kind {
            case .parent(.exactlyOne): 0
            case .parent(.zeroOrOne), .child(.zeroOrOne): DiagramMetrics.firstBar + 2 + ringDiameter
            case .child(.zeroOrMany): DiagramMetrics.footLength + ringDiameter
            }
        }

        /// How far from its point the mark reaches along the line.
        var extent: CGFloat { max(length, DiagramMetrics.secondBar) }

        var ringDiameter: CGFloat { min(DiagramMetrics.ringDiameter, 2 * reach + 1) }
    }

    /// A line without a fork. It is drawn with round bends.
    struct Stroke: Sendable, Equatable {
        var points: [CGPoint]
        /// The part of either end that a mark draws instead.
        var startInset: CGFloat = 0
        var endInset: CGFloat = 0
    }

    /// All lines that leave one place together.
    struct Trunk: Sendable, Equatable {
        let bounds: CGRect
        let strokes: [Stroke]
        let junctions: [CGPoint]
        let marks: [Mark]
        /// Where the line of a key that is not enforced is struck through.
        let strikes: [CGPoint]
    }

    public let size: CGSize
    /// Sorted by id.
    let cards: [Card]
    let trunks: [Trunk]
    /// The indexes of the cards, the one with the most relationships first.
    let cardsByImportance: [Int]
    let gridTitle: Text?
}
