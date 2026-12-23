/// Chooses arcs whose reversal leaves a graph without a cycle, few of them
/// and required ones only when the others do not suffice.
enum CycleBreaking {
    struct Arc: Sendable, Equatable {
        let from: Int
        let to: Int
        let isRequired: Bool

        var weight: Int { isRequired ? 2 : 1 }
    }

    /// Whether each arc has to be reversed. No arc may start and end at one
    /// node.
    ///
    /// Only arcs within a strongly connected component can lie on a cycle.
    /// Inside one, the nodes are put in a row by the greedy rule of Eades,
    /// Lin and Smyth, "A fast and effective heuristic for the feedback arc
    /// set problem" (https://doi.org/10.1016/0020-0190(93)90079-O): a node
    /// without arcs out goes to the end, one without arcs in to the front,
    /// and otherwise the one whose arcs out outweigh its arcs in by the most
    /// goes to the front. The arcs that point backwards are reversed.
    ///
    /// Among these last, a node that no required arc comes in to goes first,
    /// whatever its weights. By weight alone, two optional arcs would be as
    /// good to keep as a required one the other way.
    static func reversals(nodeCount: Int, arcs: [Arc]) -> [Bool] {
        let component = components(nodeCount: nodeCount, arcs: arcs)
        var members = [[Int]](repeating: [], count: nodeCount)
        for node in 0..<nodeCount { members[component[node]].append(node) }

        var outgoing = [[Int]](repeating: [], count: nodeCount)
        var incoming = [[Int]](repeating: [], count: nodeCount)
        for (index, arc) in arcs.enumerated() where component[arc.from] == component[arc.to] {
            outgoing[arc.from].append(index)
            incoming[arc.to].append(index)
        }
        var weightOut = outgoing.map { $0.reduce(0) { $0 + arcs[$1].weight } }
        var weightIn = incoming.map { $0.reduce(0) { $0 + arcs[$1].weight } }
        var requiredIn = incoming.map { $0.count { arcs[$0].isRequired } }
        func ranksBefore(_ node: Int, _ other: Int) -> Bool {
            if (requiredIn[node] == 0) != (requiredIn[other] == 0) { return requiredIn[node] == 0 }
            return weightOut[node] - weightIn[node] > weightOut[other] - weightIn[other]
        }

        var place = [Int](repeating: 0, count: nodeCount)
        for var remaining in members where remaining.count > 1 {
            var front = 0
            var back = remaining.count - 1
            while !remaining.isEmpty {
                let sink = remaining.firstIndex { weightOut[$0] == 0 }
                let choice = sink ?? remaining.firstIndex { weightIn[$0] == 0 } ?? remaining.indices.reduce(0) {
                    ranksBefore(remaining[$1], remaining[$0]) ? $1 : $0
                }
                let node = remaining.remove(at: choice)
                if sink == nil {
                    place[node] = front
                    front += 1
                } else {
                    place[node] = back
                    back -= 1
                }
                // The arcs of a node that has its place count no longer.
                for arc in outgoing[node] {
                    weightIn[arcs[arc].to] -= arcs[arc].weight
                    if arcs[arc].isRequired { requiredIn[arcs[arc].to] -= 1 }
                }
                for arc in incoming[node] { weightOut[arcs[arc].from] -= arcs[arc].weight }
            }
        }
        return arcs.map { component[$0.from] == component[$0.to] && place[$0.from] > place[$0.to] }
    }

    /// The strongly connected component of each node, by Tarjan's algorithm.
    /// It keeps its own stack: a chain of a few thousand tables would
    /// overflow the stack of a thread if it called itself.
    private static func components(nodeCount: Int, arcs: [Arc]) -> [Int] {
        var successors = [[Int]](repeating: [], count: nodeCount)
        for arc in arcs { successors[arc.from].append(arc.to) }

        var component = [Int](repeating: -1, count: nodeCount)
        var index = [Int](repeating: -1, count: nodeCount)
        var low = [Int](repeating: 0, count: nodeCount)
        var visited = 0
        var found = 0
        var open: [Int] = []
        var path: [(node: Int, next: Int)] = []

        func enter(_ node: Int) {
            index[node] = visited
            low[node] = visited
            visited += 1
            open.append(node)
            path.append((node, 0))
        }

        for start in 0..<nodeCount where index[start] == -1 {
            enter(start)
            while let (node, next) = path.last {
                if next < successors[node].count {
                    path[path.count - 1].next += 1
                    let successor = successors[node][next]
                    if index[successor] == -1 {
                        enter(successor)
                    } else if component[successor] == -1 {
                        low[node] = min(low[node], index[successor])
                    }
                    continue
                }
                path.removeLast()
                if let caller = path.last?.node { low[caller] = min(low[caller], low[node]) }
                guard low[node] == index[node] else { continue }
                while let member = open.popLast() {
                    component[member] = found
                    if member == node { break }
                }
                found += 1
            }
        }
        return component
    }
}
