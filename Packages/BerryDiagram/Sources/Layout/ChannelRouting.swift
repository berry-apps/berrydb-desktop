/// Lays the vertical runs of the lines between two layers next to each other
/// on tracks.
///
/// A line enters the channel at some heights on the left, leaves it at some
/// on the right, and has one vertical run between them. The order of the runs
/// from left to right decides which lines cross. It also has to keep lines
/// off each other: one that enters at the height where another leaves must
/// have its run further left.
struct ChannelRouting {
    /// The heights at which a line, or a trunk, enters and leaves.
    struct Line: Equatable {
        var lefts: [Int]
        var rights: [Int]

        var isLevel: Bool { Set(lefts + rights).count == 1 }
    }

    enum Course: Equatable {
        case level
        case one(track: Int)
        /// Two runs, joined at a height.
        case two(left: Int, joint: Int, right: Int)
    }

    private struct Run {
        let line: Int
        let lefts: [Int]
        let rights: [Int]
        let span: ClosedRange<Int>

        init(line: Int, lefts: [Int], rights: [Int]) {
            self.line = line
            self.lefts = lefts
            self.rights = rights
            let all = lefts + rights
            span = (all.min() ?? 0)...(all.max() ?? 0)
        }
    }

    /// The least distance, up and down, between two runs on one track.
    private static let runGap = 10

    private(set) var lines: [Line]
    private(set) var courses: [Course]
    private(set) var trackCount = 0

    /// - Parameter move: asked to move the end of a line, the one at `index`
    ///   on the left or on the right, by a distance. Returns whether it did.
    init(
        _ lines: [Line], checkCancellation: () throws -> Void,
        move: (_ line: Int, _ onLeft: Bool, _ index: Int, _ distance: Int) -> Bool
    ) rethrows {
        self.lines = lines
        courses = lines.map { _ in .level }
        let joints = try untangle(checkCancellation: checkCancellation, move: move)

        var runs: [Run] = []
        for (index, line) in self.lines.enumerated() where !line.isLevel {
            if let joint = joints[index] {
                runs.append(Run(line: index, lefts: line.lefts, rights: [joint]))
                runs.append(Run(line: index, lefts: [joint], rights: line.rights))
            } else {
                runs.append(Run(line: index, lefts: line.lefts, rights: line.rights))
            }
        }
        let tracks = try Self.tracks(for: runs, checkCancellation: checkCancellation)
        trackCount = (tracks.max() ?? -1) + 1
        for (run, track) in zip(runs, tracks) {
            if let joint = joints[run.line] {
                // The left run comes first.
                if case .one(let left) = courses[run.line] {
                    courses[run.line] = .two(left: left, joint: joint, right: track)
                } else {
                    courses[run.line] = .one(track: track)
                }
            } else {
                courses[run.line] = .one(track: track)
            }
        }
    }

    // MARK: Lines that no order keeps apart

    /// Changes lines until there is an order that keeps all of them off each
    /// other, and returns the height at which each line that got a second run
    /// has its joint.
    ///
    /// There is none when, in the smallest case, one line goes from height
    /// 100 to 200 and another from 200 to 100. Moving an end within its row
    /// solves this without a further bend. Otherwise a line gets two runs.
    /// Both steps are final: a moved end is clear of every line on the other
    /// side, and a line with two runs has the left one before and the right
    /// one after whatever it meets, so it is part of no such circle again.
    private mutating func untangle(
        checkCancellation: () throws -> Void, move: (_ line: Int, _ onLeft: Bool, _ index: Int, _ distance: Int) -> Bool
    ) rethrows -> [Int?] {
        var joints = [Int?](repeating: nil, count: lines.count)
        while let line = tangledLine(joints: joints) {
            try checkCancellation()
            if !moveEnd(of: line, move: move) { joints[line] = freeHeight(for: line, joints: joints) }
        }
        return joints
    }

    /// A line in a circle of lines that each have to be left of the next.
    /// Moving a trunk moves several lines, so one that is not a trunk is
    /// preferred, and of these the first.
    private func tangledLine(joints: [Int?]) -> Int? {
        let open = lines.indices.filter { joints[$0] == nil && !lines[$0].isLevel }
        let arcs = Self.requiredOrder(of: open.map { Run(line: $0, lefts: lines[$0].lefts, rights: lines[$0].rights) })
            .map { CycleBreaking.Arc(from: $0.left, to: $0.right, isRequired: true) }
        let component = CycleBreaking.components(nodeCount: open.count, arcs: arcs)
        var sizes = [Int](repeating: 0, count: open.count)
        for index in component { sizes[index] += 1 }
        let tangled = open.indices.filter { sizes[component[$0]] > 1 }.map { open[$0] }
        return tangled.first { lines[$0].lefts.count + lines[$0].rights.count == 2 } ?? tangled.first
    }

    private mutating func moveEnd(
        of line: Int, move: (_ line: Int, _ onLeft: Bool, _ index: Int, _ distance: Int) -> Bool
    ) -> Bool {
        func isClear(_ height: Int, onLeft: Bool) -> Bool {
            lines.indices.allSatisfy { other in
                other == line || (onLeft ? lines[other].rights : lines[other].lefts).allSatisfy {
                    abs($0 - height) >= LineEnds.lineGap
                }
            }
        }
        for onLeft in [true, false] {
            for (index, height) in (onLeft ? lines[line].lefts : lines[line].rights).enumerated()
            where !isClear(height, onLeft: onLeft) {
                for distance in [-LineEnds.nudge, LineEnds.nudge]
                where isClear(height + distance, onLeft: onLeft) && move(line, onLeft, index, distance) {
                    if onLeft {
                        lines[line].lefts[index] += distance
                    } else {
                        lines[line].rights[index] += distance
                    }
                    return true
                }
            }
        }
        return false
    }

    /// The height nearest to the middle of a line at which nothing else
    /// enters or leaves the channel.
    private func freeHeight(for line: Int, joints: [Int?]) -> Int {
        let taken = lines.flatMap { $0.lefts + $0.rights } + joints.compactMap { $0 }
        let span = Run(line: line, lefts: lines[line].lefts, rights: lines[line].rights).span
        let middle = (span.lowerBound + span.upperBound) / 2
        var distance = 0
        while true {
            for height in [middle - distance, middle + distance]
            where taken.allSatisfy({ abs($0 - height) >= LineEnds.lineGap }) {
                return height
            }
            distance += 1
        }
    }

    // MARK: Order

    /// The pairs of runs of which the first must be left of the second.
    private static func requiredOrder(of runs: [Run]) -> [(left: Int, right: Int)] {
        let exits: [(height: Int, run: Int)] = runs.indices
            .flatMap { run in runs[run].rights.map { (height: $0, run: run) } }
            .sorted { ($0.height, $0.run) < ($1.height, $1.run) }
        var pairs: [(left: Int, right: Int)] = []
        for (index, run) in runs.enumerated() {
            for height in run.lefts {
                // The first exit that is close enough, by bisection.
                var (low, high) = (0, exits.count)
                while low < high {
                    let middle = (low + high) / 2
                    if exits[middle].height > height - LineEnds.lineGap { high = middle } else { low = middle + 1 }
                }
                while low < exits.count, exits[low].height < height + LineEnds.lineGap {
                    if runs[exits[low].run].line != run.line { pairs.append((index, exits[low].run)) }
                    low += 1
                }
            }
        }
        // The two runs of one line follow each other.
        for index in runs.indices.dropFirst() where runs[index - 1].line == runs[index].line {
            pairs.append((index - 1, index))
        }
        return pairs
    }

    /// The track of each run, with as few as the order allows. Runs that do
    /// not overlap share one.
    private static func tracks(for runs: [Run], checkCancellation: () throws -> Void) rethrows -> [Int] {
        var overlaps = [[Int]](repeating: [], count: runs.count)
        /// How many crossings each run saves by being left of the runs that
        /// have no place yet, and how many by being right of them.
        var gainsLeft = [Int](repeating: 0, count: runs.count)
        var gainsRight = gainsLeft
        /// For each pair that overlaps, the crossings saved by the first one
        /// being on the left. Negative when the other way round is better.
        var gains = [[Int]](repeating: [], count: runs.count)
        for (index, run) in runs.enumerated() {
            try checkCancellation()
            for other in runs.indices where other != index {
                let second = runs[other]
                guard run.span.lowerBound < second.span.upperBound + runGap,
                      second.span.lowerBound < run.span.upperBound + runGap else { continue }
                let gain = crossings(left: second, right: run) - crossings(left: run, right: second)
                overlaps[index].append(other)
                gains[index].append(gain)
                if gain > 0 { gainsLeft[index] += gain } else { gainsRight[index] -= gain }
            }
        }
        var waiting = [Int](repeating: 0, count: runs.count)
        var followers = [[Int]](repeating: [], count: runs.count)
        for (left, right) in requiredOrder(of: runs) {
            followers[left].append(right)
            waiting[right] += 1
        }

        // From the left, the greedy rule of CycleBreaking, among the runs
        // that nothing has to be left of any more.
        var tracks = [Int?](repeating: nil, count: runs.count)
        var remaining = Array(runs.indices)
        while !remaining.isEmpty {
            try checkCancellation()
            let ready = remaining.indices.filter { waiting[remaining[$0]] == 0 }
            let choice = ready.first { gainsRight[remaining[$0]] == 0 } ?? ready.max { first, second in
                let (one, two) = (remaining[first], remaining[second])
                return (gainsLeft[one] - gainsRight[one], two) < (gainsLeft[two] - gainsRight[two], one)
            }
            // `untangle` leaves no circle, so there always is a choice.
            let run = remaining.remove(at: choice ?? 0)
            tracks[run] = overlaps[run].compactMap { tracks[$0] }.max().map { $0 + 1 } ?? 0
            for follower in followers[run] { waiting[follower] -= 1 }
            for (other, gain) in zip(overlaps[run], gains[run]) {
                if gain > 0 { gainsRight[other] -= gain } else { gainsLeft[other] += gain }
            }
        }
        return tracks.map { $0 ?? 0 }
    }

    /// How many lines cross with the runs in this order: the exits of the
    /// left one pass the right one, and the entries of the right one the left
    /// one.
    private static func crossings(left: Run, right: Run) -> Int {
        func passes(_ heights: [Int], _ span: ClosedRange<Int>) -> Int {
            heights.count { $0 > span.lowerBound && $0 < span.upperBound }
        }
        return passes(left.rights, right.span) + passes(right.lefts, left.span)
    }
}
