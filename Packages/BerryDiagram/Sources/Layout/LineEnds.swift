/// Where the lines of a part meet the sides of its cards.
///
/// Two lines that meet a card at one row, such as those of two keys that
/// refer to it, would run on top of each other from there. They are moved
/// apart within the row. The branches of keys that share a column are not:
/// they start as one line at that column.
struct LineEnds {
    /// The least distance between two lines that run side by side.
    static let lineGap = 4
    /// The distance between the ends of up to three lines in one row, whose
    /// marks have to be told apart.
    static let markGap = 8
    /// How far the end of a line may be from the middle of its row, which
    /// keeps it well inside a row 22 points high.
    static let shiftLimit = 8
    /// How far an end moves to keep off another line, and each of two ends
    /// at most to make the line between them level.
    static let nudge = 4
    /// How far the branches of a key of several columns run before they
    /// meet, and how much further when another such key is in the way.
    static let branchLength = 10
    static let branchSpacing = 6

    /// The end of a trunk at its parent, or of an edge at its child.
    struct End {
        let card: Int
        let isOnRight: Bool
        let isChild: Bool
        /// The middles of the rows, below the top of the card.
        let rows: [Int]
        /// The row the line goes on from.
        let main: Int
        /// How far the line is moved from the middle of each row.
        var shifts: [Int]
        /// How far from the card the branches meet. 0 with one row.
        var branch = 0
        /// The lines at the row that the line goes on from, as an index into
        /// `crowds`. Nil when it is alone.
        var crowd: Int?
    }

    /// Some of the ends that are at one height: a line, or the branches of
    /// several keys that start at one column.
    private struct Place {
        var ends: [(end: Int, row: Int)]
        var heading: Int
        let isBranches: Bool
    }

    /// What a line in a channel connects.
    enum Port {
        case card(end: Int)
        case bend(Int)
    }

    /// The part of a trunk between two layers.
    struct Net {
        let trunk: Int
        var lefts: [Port]
        var rights: [Port]
    }

    /// The end of each trunk at its parent, under the trunk's index, and then
    /// the others.
    private(set) var ends: [End] = []
    /// The nets between each layer and the next, sorted by trunk.
    private(set) var channels: [[Net]]
    /// The ends of each edge and of each self-reference.
    private(set) var edges: [(parent: Int, child: Int)] = []
    private(set) var loops: [(parent: Int, child: Int)] = []
    private var tops: [Int]
    /// The places in each row at one side of a card that has several.
    private var crowds: [[Place]] = []

    init(_ graph: LayoutGraph, _ layered: LayeredGraph, tops: [Int]) {
        self.tops = tops
        channels = layered.channels.map { _ in [] }
        var layerOf = [Int](repeating: 0, count: graph.cards.count)
        for (rank, layer) in layered.layers.enumerated() {
            for node in layer where !layered.isBend(node) { layerOf[node] = rank }
        }

        for trunk in layered.trunks {
            _ = add(card: trunk.parent, isOnRight: trunk.leavesRight, isChild: false, rows: trunk.parentRows, main: trunk.parentMain)
        }
        /// For each trunk, the children that branch off after each number of
        /// bend points.
        var children = layered.trunkBends.map { [[Port]](repeating: [], count: $0.count + 1) }
        for (edge, trunk) in zip(graph.edges, layered.edgeTrunks) {
            let isOnRight = !layered.trunks[trunk].leavesRight
            let end = add(card: edge.child, isOnRight: isOnRight, isChild: true, rows: edge.childRows, main: edge.childMain)
            edges.append((trunk, end))
            children[trunk][abs(layerOf[edge.child] - layerOf[edge.parent]) - 1].append(.card(end: end))
        }
        for (index, trunk) in layered.trunks.enumerated() {
            var near = Port.card(end: index)
            for (passed, var far) in children[index].enumerated() {
                let start = layerOf[trunk.parent]
                let channel = trunk.leavesRight ? start + passed : start - passed - 1
                let bend = passed < layered.trunkBends[index].count ? Port.bend(layered.trunkBends[index][passed]) : nil
                if let bend { far.append(bend) }
                channels[channel].append(
                    trunk.leavesRight ? Net(trunk: index, lefts: [near], rights: far) : Net(trunk: index, lefts: far, rights: [near])
                )
                if let bend { near = bend }
            }
        }
        for loop in graph.selfReferences {
            // A loop leaves the row together with the lines to other tables
            // that have the same mark there.
            let trunk = layered.trunks.firstIndex {
                $0.parent == loop.parent && $0.leavesRight && $0.parentRows == loop.parentRows && $0.parentEnd == loop.parentEnd
                    && $0.isLikely == loop.isLikely
            }
            let earlier = zip(graph.selfReferences, loops).first {
                $0.0.parent == loop.parent && $0.0.parentRows == loop.parentRows && $0.0.parentEnd == loop.parentEnd
                    && $0.0.isLikely == loop.isLikely
            }
            let parent = trunk ?? earlier?.1.parent
                ?? add(card: loop.parent, isOnRight: true, isChild: false, rows: loop.parentRows, main: loop.parentMain)
            let child = add(card: loop.child, isOnRight: true, isChild: true, rows: loop.childRows, main: loop.childMain)
            loops.append((parent, child))
        }
        spreadOverRows()
        meetBranches()
    }

    private mutating func add(card: Int, isOnRight: Bool, isChild: Bool, rows: [Int], main: Int) -> Int {
        ends.append(End(
            card: card, isOnRight: isOnRight, isChild: isChild, rows: rows, main: main, shifts: rows.map { _ in 0 }
        ))
        return ends.count - 1
    }

    // MARK: Heights

    /// The height at which a branch leaves the card.
    func height(of end: Int, row: Int) -> Int {
        tops[ends[end].card] + ends[end].rows[row] + ends[end].shifts[row]
    }

    func height(of port: Port) -> Int {
        switch port {
        case .card(let end): height(of: end, row: ends[end].main)
        case .bend(let node): tops[node] + LayeredGraph.bendHeight / 2
        }
    }

    /// Moves the end of a line within its row, unless it would leave the
    /// row's middle or come close to another line there. Branches make way:
    /// nothing else depends on their height. Returns whether the end moved. A
    /// bend point stays: moving it would undo the channel before.
    mutating func move(_ port: Port, by distance: Int) -> Bool {
        guard case .card(let end) = port else { return false }
        let row = ends[end].main
        let shift = ends[end].shifts[row] + distance
        guard abs(shift) <= Self.shiftLimit else { return false }
        guard let crowd = ends[end].crowd else {
            ends[end].shifts[row] = shift
            return true
        }
        let places = crowds[crowd]
        let gap = places.count > 3 ? Self.lineGap : Self.markGap
        var shifts = places.map { ends[$0.ends[0].end].shifts[$0.ends[0].row] }
        guard let own = places.firstIndex(where: { !$0.isBranches && $0.ends[0].end == end }) else { return false }
        for index in places.indices where places[index].isBranches && abs(shifts[index] - shift) < gap {
            shifts[index] = shifts[index] > shifts[own] ? shift + gap : shift - gap
        }
        shifts[own] = shift
        let sorted = shifts.sorted()
        guard sorted.allSatisfy({ abs($0) <= Self.shiftLimit }),
              zip(sorted, sorted.dropFirst()).allSatisfy({ $1 - $0 >= gap }) else { return false }
        for (place, shift) in zip(places, shifts) {
            for (end, row) in place.ends { ends[end].shifts[row] = shift }
        }
        return true
    }

    /// Makes lines level whose ends are nearly at one height: a bend of a
    /// few points reads as a mistake.
    mutating func straighten(channel: Int) {
        for net in channels[channel] {
            if let left = net.lefts.first, let right = net.rights.first, net.lefts.count + net.rights.count == 2 {
                let drop = height(of: right) - height(of: left)
                guard drop != 0, abs(drop) <= 2 * Self.nudge else { continue }
                // Both ends meet in the middle, or one goes all the way.
                let before = ends
                if move(left, by: drop / 2), move(right, by: drop / 2 - drop) { continue }
                ends = before
                if !move(left, by: drop) { _ = move(right, by: -drop) }
            } else {
                let (root, others) = net.lefts.count == 1 ? (net.lefts[0], net.rights) : (net.rights[0], net.lefts)
                for port in others {
                    let drop = height(of: port) - height(of: root)
                    if drop != 0 { _ = move(port, by: -drop) }
                }
            }
        }
    }

    // MARK: Rows with several lines

    /// Moves the lines that share a row apart, by 8 points with two or
    /// three of them and by 4 with up to five. More do not fit into a row.
    /// They meet where a card lists no columns, or where more than five
    /// tables or keys refer to one another by a single column; neighbours
    /// run together into the card there.
    private mutating func spreadOverRows() {
        // Where each line is heading, for the one that goes up to be on top.
        var headings = [Int](repeating: 0, count: ends.count)
        for net in channels.joined() {
            for (ports, others) in [(net.lefts, net.rights), (net.rights, net.lefts)] {
                let heights = others.map { height(of: $0) }
                guard let highest = heights.min(), let lowest = heights.max() else { continue }
                for case .card(let end) in ports { headings[end] = (highest + lowest) / 2 }
            }
        }
        // A loop turns back next to the card, before any other line turns.
        for (parent, child) in loops {
            let (start, end) = (height(of: .card(end: parent)), height(of: .card(end: child)))
            headings[child] = end > start ? .min : .max
            let isShared = edges.contains { $0.parent == parent }
            if !isShared { headings[parent] = end < start ? .min : .max }
        }

        var rows: [[Int]: [Place]] = [:]
        for end in ends.indices {
            for row in ends[end].rows.indices {
                let key = [ends[end].card, ends[end].isOnRight ? 1 : 0, ends[end].rows[row]]
                if row == ends[end].main {
                    rows[key, default: []].append(Place(ends: [(end, row)], heading: headings[end], isBranches: false))
                } else if let branches = rows[key]?.firstIndex(where: \.isBranches) {
                    rows[key]?[branches].ends.append((end, row))
                } else {
                    let heading = ends[end].main > row ? Int.max : .min
                    rows[key, default: []].append(Place(ends: [(end, row)], heading: heading, isBranches: true))
                }
            }
        }
        // The rows do not affect each other, so their order has no effect.
        for var places in rows.values where places.count > 1 {
            places.sort { ($0.heading, $0.ends[0].end) < ($1.heading, $1.ends[0].end) }
            let slots = min(places.count, 2 * Self.shiftLimit / Self.lineGap + 1)
            let reach = slots == 2 ? Self.markGap / 2 : Self.shiftLimit
            for (index, place) in places.enumerated() {
                let slot = index * slots / places.count
                for (end, row) in place.ends {
                    ends[end].shifts[row] = 2 * reach * slot / (slots - 1) - reach
                    if row == ends[end].main { ends[end].crowd = crowds.count }
                }
            }
            crowds.append(places)
        }
    }

    /// Sets how far from the card the branches of each key of several columns
    /// meet. Two keys whose rows overlap, which is what keys that share the
    /// column of a tenant do, need two distances.
    ///
    /// The longer one is nearer to the card. The line of the shorter one then
    /// crosses it before its own branches meet, and not the mark after them.
    private mutating func meetBranches() {
        let spans = ends.map { end in
            let heights = zip(end.rows, end.shifts).map(+)
            return (heights.min() ?? 0)...(heights.max() ?? 0)
        }
        let sides = Dictionary(grouping: ends.indices.filter { ends[$0].rows.count > 1 }) { end in
            [ends[end].card, ends[end].isOnRight ? 1 : 0]
        }
        for side in sides.values {
            var placed: [(span: ClosedRange<Int>, branch: Int)] = []
            for end in side.sorted(by: { (-spans[$0].count, $0) < (-spans[$1].count, $1) }) {
                let taken = Set(placed.filter { $0.span.overlaps(spans[end]) }.map(\.branch))
                var branch = Self.branchLength
                while taken.contains(branch) { branch += Self.branchSpacing }
                ends[end].branch = branch
                placed.append((spans[end], branch))
            }
        }
    }
}
