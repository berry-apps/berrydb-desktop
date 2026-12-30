/// Calls `read` with one part after the other. A part whose reading ends in a
/// refusal is asked for again in halves, after all the others: one item can
/// end the statement for all that are asked for with it.
///
/// - Parameters:
///   - refusalsAtMost: one item among 500 takes nine tries. The others are for
///     some more of them.
///   - refusal: what an error says about the items it was for. Nil for one
///     that ends the reading, which is thrown.
///   - isOver: asked before each part. The rest is then left unread.
/// - Returns: `refused` are the parts that ended in a refusal and were not
///   asked for again. All have one item, but for the one that reached
///   `refusalsAtMost`. `unread` are the items that were asked for no more.
package func readInHalves<Item, Refusal>(
    _ parts: [[Item]], refusalsAtMost: Int = 64, refusal: (any Error) -> Refusal?, isOver: () -> Bool = { false },
    _ read: ([Item]) async throws -> Void
) async throws -> (refused: [(items: [Item], refusal: Refusal)], unread: [Item]) {
    var parts = parts, refused: [(items: [Item], refusal: Refusal)] = [], refusals = 0
    while !parts.isEmpty {
        if isOver() { return (refused, parts.flatMap { $0 }) }
        let part = parts.removeFirst()
        do {
            try await read(part)
        } catch {
            guard let reason = refusal(error) else { throw error }
            refusals += 1
            if part.count == 1 || refusals == refusalsAtMost { refused.append((part, reason)) }
            if refusals == refusalsAtMost { return (refused, parts.flatMap { $0 }) }
            if part.count > 1 { parts += [Array(part[..<(part.count / 2)]), Array(part[(part.count / 2)...])] }
        }
    }
    return (refused, [])
}
