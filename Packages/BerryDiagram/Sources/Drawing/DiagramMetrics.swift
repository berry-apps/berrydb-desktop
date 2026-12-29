import CoreGraphics

/// The sizes of what is drawn, in points at 100 percent. Those of the cards
/// are in `CardShape`, since the layout needs them too.
enum DiagramMetrics {
    static let cornerRadius: CGFloat = 8
    static let borderWidth: CGFloat = 1
    static let groupBandHeight: CGFloat = 3

    static let lineWidth: CGFloat = 1.5
    /// Of a line that is pointed at or belongs to what is selected, and of
    /// the border of a selected card. They differ in more than the colour.
    static let litLineWidth: CGFloat = 2.5
    static let selectedBorderWidth: CGFloat = 2.5
    static let bendRadius: CGFloat = 6
    /// How much of a line is left out on either side of one that crosses it.
    static let crossingGap: CGFloat = 3.5
    /// The least that is left of a line between a gap and a bend.
    static let leastPiece: CGFloat = 13
    static let junctionRadius: CGFloat = 3

    // The marks at the ends of a line, measured from the card.
    static let footLength: CGFloat = 12
    static let footSpread: CGFloat = 10
    static let barLength: CGFloat = 10
    static let firstBar: CGFloat = 6
    static let secondBar: CGFloat = 10
    static let ringDiameter: CGFloat = 7
    /// Of a mark in a row with several lines, from the middle.
    static let leastMarkReach: CGFloat = 1.5

    static let strikeLength: CGFloat = 11
    /// Of the circle that says that a person confirmed a relationship.
    static let confirmationRadius: CGFloat = 5.5
    static let dashLength: CGFloat = 6

    /// The size of the names on the screen where they are all that is left,
    /// and how much smaller one may be to stay on its card.
    static let nameSize: CGFloat = 11
    static let smallNameSize: CGFloat = 9
}

extension DiagramScene {
    /// Below this zoom only the names of the tables are drawn, and not those
    /// that would run into another one.
    public static let namesOnlyZoom: CGFloat = 0.35
    /// From this zoom on every column has its name.
    public static let everythingZoom: CGFloat = 0.6
}

/// How much a diagram shows at a zoom. No card changes its size with it, so
/// nothing moves while zooming.
enum DiagramCloseness: CaseIterable {
    /// The names of the tables and the lines between them.
    case names
    /// The columns of keys by name, and a bar for every other one.
    case keys
    case everything

    init(zoom: CGFloat) {
        self = zoom < DiagramScene.namesOnlyZoom ? .names : zoom < DiagramScene.everythingZoom ? .keys : .everything
    }
}
