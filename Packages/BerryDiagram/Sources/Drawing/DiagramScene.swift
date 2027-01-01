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
        /// Why there are no columns, how many are left out, or how to fold
        /// the card again.
        let footnote: Text?
        /// What the footnote does. Nil when it only says something.
        let columnsToggle: ColumnsToggle?
        let openEnds: [OpenEnd]
    }

    /// Where keys leave a card for a table that is not on the diagram. It
    /// stands to the left of their first column, where a line would start.
    struct OpenEnd: Sendable, Equatable {
        static let width: CGFloat = 16

        let middle: CGFloat
        let keys: [String]
    }

    enum ColumnsToggle: Sendable { case more, fewer }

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

        /// Cut into pieces of `length` with shorter gaps between them. A
        /// piece goes around a bend, or a line of many bends would seem to be
        /// broken at each.
        func dashes(of length: CGFloat) -> [Stroke] {
            var dashes: [Stroke] = []
            var dash = [points[0]]
            var (isDrawn, left) = (true, length)
            for (start, end) in zip(points, points.dropFirst()) where start != end {
                let whole = abs(end.x - start.x) + abs(end.y - start.y)
                // Measured from the start of the part, so that each step ends
                // a dash or a gap. What rounding leaves of one can be too small
                // to move a point, and a loop that waits for it never ends.
                var done: CGFloat = 0
                while whole - done >= left {
                    done += left
                    let share = done / whole
                    let here = done >= whole
                        ? end : CGPoint(x: start.x + (end.x - start.x) * share, y: start.y + (end.y - start.y) * share)
                    if isDrawn { dashes.append(Stroke(points: dash + [here])) }
                    isDrawn.toggle()
                    dash = [here]
                    left = isDrawn ? length : length * 0.7
                }
                guard done < whole else { continue }
                left -= whole - done
                if isDrawn { dash.append(end) }
            }
            return isDrawn && dash.count > 1 ? dashes + [Stroke(points: dash)] : dashes
        }
    }

    /// All lines that leave one place together.
    struct Trunk: Sendable, Equatable {
        let bounds: CGRect
        let strokes: [Stroke]
        let junctions: [CGPoint]
        let marks: [Mark]
        /// Where the line of a key that is not enforced is struck through.
        let strikes: [CGPoint]
        /// The line of a relationship that no foreign key declares.
        var isDashed = false
        /// Where a dashed line has the sign that a person confirmed it.
        var confirmations: [CGPoint] = []
    }

    /// One foreign key with all that belongs to it.
    struct Link: Sendable, Equatable {
        /// Nil for a key whose parent is not on the diagram.
        let line: Trunk?
        /// Its child and its parent.
        let ends: Set<DiagramNodeID>
        /// The rows of its columns on the cards at both ends.
        let rows: [DiagramNodeID: Set<Int>]
    }

    public internal(set) var size: CGSize
    /// Sorted by id.
    let cards: [Card]
    let trunks: [Trunk]
    /// By the id of the relationship.
    let links: [String: Link]
    /// The indexes of the cards, the one with the most relationships first.
    let cardsByImportance: [Int]
    let gridTitle: Text?
    /// Stands below all of it.
    var caption: Text?
    /// Behind the tables, and what a person wrote on top of them.
    var areas: [Area] = []
    var notes: [Note] = []
    var badges: [Badge] = []
}

extension DiagramScene {
    /// With a line of text below, for a picture that goes where nothing else
    /// says what its lines mean.
    public func captioned(_ text: String, measuring: some DiagramTextMeasuring) -> DiagramScene {
        var scene = self
        let width = measuring.width(of: text, as: .footnote).rounded(.up)
        scene.caption = Text(string: text, role: .footnote, x: 0, width: width, middle: size.height + 20)
        scene.size = CGSize(width: max(size.width, width), height: size.height + 28)
        return scene
    }
}
