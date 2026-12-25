import CoreGraphics

/// The marks of the key columns. They are shapes of the app's own, so a
/// picture, a page and the screen show the same ones.
///
/// `place` is the left end of the symbol at the middle of the row.
enum KeySymbols {
    /// A key lying on its side: a ring, a shaft and two teeth, which point up
    /// to leave room for an arrow below them.
    static func addKey(to context: some DrawingSurface, at place: CGPoint, teethUp: Bool = false) {
        let center = CGPoint(x: place.x + 3.5, y: place.y)
        context.move(to: CGPoint(x: center.x + 3.5, y: center.y))
        context.addArc(center: center, radius: 3.5, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
        // The hole runs the other way round, which leaves it empty.
        context.move(to: CGPoint(x: center.x + 1.5, y: center.y))
        context.addArc(center: center, radius: 1.5, startAngle: 0, endAngle: -2 * .pi, clockwise: true)
        context.addRect(CGRect(x: place.x + 6.5, y: place.y - 1, width: 6.5, height: 2))
        context.addRect(CGRect(x: place.x + 8.5, y: place.y + (teethUp ? -3 : 1), width: 1.5, height: 2))
        context.addRect(CGRect(x: place.x + 11.5, y: place.y + (teethUp ? -3.5 : 1), width: 1.5, height: 2.5))
    }

    /// An arrow that leaves a box, to be drawn as lines.
    static func addArrow(to context: some DrawingSurface, at place: CGPoint) {
        add([(5, -4), (1, -4), (1, 4), (9, 4), (9, 0.5)], to: context, at: place)
        add([(5, 0), (10.5, -5)], to: context, at: place)
        add([(7, -5), (10.5, -5), (10.5, -1.5)], to: context, at: place)
    }

    /// The arrow alone, for the place below the shaft of a key.
    static func addSmallArrow(to context: some DrawingSurface, at place: CGPoint) {
        add([(7.5, 7), (12.5, 2)], to: context, at: place)
        add([(9, 2), (12.5, 2), (12.5, 5.5)], to: context, at: place)
    }

    /// An arrowhead that points down to more columns, or up to fewer. `place`
    /// is its right end.
    static func addChevron(to context: some DrawingSurface, at place: CGPoint, up: Bool) {
        let height: CGFloat = up ? -2 : 2
        add([(-8, -height), (-4, height), (0, -height)], to: context, at: place)
    }

    /// A plus in a ring on a short line, which leaves a card at `place`, its
    /// left edge.
    static func addPlus(to context: some DrawingSurface, at place: CGPoint) {
        add([(0, 0), (-4, 0)], to: context, at: place)
        context.addEllipse(in: CGRect(x: place.x - 15, y: place.y - 5.5, width: 11, height: 11))
        add([(-12.5, 0), (-6.5, 0)], to: context, at: place)
        add([(-9.5, -3), (-9.5, 3)], to: context, at: place)
    }

    private static func add(_ points: [(CGFloat, CGFloat)], to context: some DrawingSurface, at place: CGPoint) {
        context.addLines(between: points.map { CGPoint(x: place.x + $0.0, y: place.y + $0.1) })
    }
}
