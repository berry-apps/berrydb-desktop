import BerryDriverKit

/// Where the lines of a part meet the sides of its cards.
///
/// Two lines that meet a card at one row, such as those of two keys that
/// share a column, would run on top of each other from there. They are moved
/// apart within the row.
struct LineEnds {
    /// The least distance between two lines that run side by side.
    static let lineGap = 4
    /// How far the end of a line may be from the middle of its row, which
    /// keeps it well inside a row 22 points high.
    static let shiftLimit = 8
    /// The most an end moves at once to make a line level.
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
        /// How far the line is moved from the middle of each row.
        var shifts: [Int]
        /// How far from the card the branches meet. 0 with one row.
        var branch = 0

        /// The row the line goes on from.
        var main: Int { (rows.count - 1) / 2 }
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
    /// The ends that share a row on one side of a card, for each end and
    /// each of its rows.
    private var neighbours: [[[(end: Int, row: Int)]]] = []

    init(_ graph: LayoutGraph, _ layered: LayeredGraph, tops: [Int]) {
        self.tops = tops
        channels = layered.channels.map { _ in [] }
        var layerOf = [Int](repeating: 0, count: graph.cards.count)
        for (rank, layer) in layered.layers.enumerated() {
            for node in layer where !layered.isBend(node) { layerOf[node] = rank }
        }

        for trunk in layered.trunks {
            _ = add(card: trunk.parent, isOnRight: trunk.leavesRight, isChild: false, rows: trunk.parentRows)
        }
        /// For each trunk, the children that branch off after each number of
        /// bend points.
        var children = layered.trunkBends.map { [[Port]](repeating: [], count: $0.count + 1) }
        for (edge, trunk) in zip(graph.edges, layered.edgeTrunks) {
            let isOnRight = !layered.trunks[trunk].leavesRight
            let end = add(card: edge.child, isOnRight: isOnRight, isChild: true, rows: edge.childRows)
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
            }
            let earlier = zip(graph.selfReferences, loops).first {
                $0.0.parent == loop.parent && $0.0.parentRows == loop.parentRows && $0.0.parentEnd == loop.parentEnd
            }
            let parent = trunk ?? earlier?.1.parent
                ?? add(card: loop.parent, isOnRight: true, isChild: false, rows: loop.parentRows)
            loops.append((parent, add(card: loop.child, isOnRight: true, isChild: true, rows: loop.childRows)))
        }
        spreadOverRows()
        meetBranches()
    }

    private mutating func add(card: Int, isOnRight: Bool, isChild: Bool, rows: [Int]) -> Int {
        ends.append(End(
            card: card, isOnRight: isOnRight, isChild: isChild, rows: rows, shifts: rows.map { _ in 0 }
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
    /// row's middle or come close to another line there. Returns whether it
    /// did. A bend point stays: moving it would undo the channel before.
    mutating func move(_ port: Port, by distance: Int) -> Bool {
        guard case .card(let end) = port, abs(distance) <= Self.nudge else { return false }
        let row = ends[end].main
        let shift = ends[end].shifts[row] + distance
        guard abs(shift) <= Self.shiftLimit, neighbours[end][row].allSatisfy({
            abs(ends[$0.end].shifts[$0.row] - shift) >= Self.lineGap
        }) else { return false }
        ends[end].shifts[row] = shift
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

    /// Moves the lines that share a row apart, 8 points with two or three of
    /// them and 4 with up to five. More do not fit into a row, and only a
    /// card that lists no columns has more than a few: there, neighbours run
    /// together into the card.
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

        neighbours = ends.map { $0.rows.map { _ in [] } }
        let places = ends.indices.flatMap { end in ends[end].rows.indices.map { (end: end, row: $0) } }
        let rows = Dictionary(grouping: places) { place in
            [ends[place.end].card, ends[place.end].isOnRight ? 1 : 0, ends[place.end].rows[place.row]]
        }
        // The rows do not affect each other, so their order has no effect.
        for var lines in rows.values where lines.count > 1 {
            lines.sort { (headings[$0.end], $0.end) < (headings[$1.end], $1.end) }
            let slots = min(lines.count, 2 * Self.shiftLimit / Self.lineGap + 1)
            let reach = min(Self.shiftLimit, Self.lineGap * (slots - 1))
            for (index, line) in lines.enumerated() {
                let slot = index * slots / lines.count
                ends[line.end].shifts[line.row] = 2 * reach * slot / (slots - 1) - reach
                neighbours[line.end][line.row] = lines.filter { $0 != line }
            }
        }
    }

    /// Sets how far from the card the branches of each key of several columns
    /// meet. Two keys whose rows overlap, which is what keys that share the
    /// column of a tenant do, need two distances.
    private mutating func meetBranches() {
        let branched = ends.indices.filter { ends[$0].rows.count > 1 }
        let spans = Dictionary(uniqueKeysWithValues: branched.map { end in
            (end, ends[end].rows[0]...(ends[end].rows.last ?? 0))
        })
        func length(_ end: Int) -> Int { spans[end]?.count ?? 0 }
        var placed: [Int] = []
        for end in branched.sorted(by: { (length($0), $0) < (length($1), $1) }) {
            let taken = placed.filter { other in
                guard ends[other].card == ends[end].card, ends[other].isOnRight == ends[end].isOnRight else { return false }
                guard let span = spans[end], let otherSpan = spans[other] else { return false }
                return span.overlaps(otherSpan)
            }.map { ends[$0].branch }
            var branch = Self.branchLength
            while taken.contains(branch) { branch += Self.branchSpacing }
            ends[end].branch = branch
            placed.append(end)
        }
    }
}
