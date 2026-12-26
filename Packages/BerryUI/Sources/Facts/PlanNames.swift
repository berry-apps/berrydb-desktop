import BerryCore

extension PlanSummary {
    /// The summary with other words for its names. They have to be changed
    /// before a sentence is made of them: in "builds a temporary index on a"
    /// nothing tells the alias `a` from the words of the app.
    /// - Parameters:
    ///   - name: What stands for the name of a table or for an alias.
    ///   - step: What stands for the server's name of a step.
    func renamed(_ name: (String) -> String, step: (String) -> String) -> PlanSummary {
        var summary = self
        summary.unmatched = unmatched.map(name)
        summary.temporaryNamesakes = temporaryNamesakes.map(name)
        switch finding {
        case .readsAgain(var read):
            if case .table(let table) = read.what { read.what = .table(name(table)) }
            read.forEachRowOf = read.forEachRowOf.map(name)
            summary.finding = .readsAgain(read)
        case .buildsTemporaryIndex(let table, let columns): summary.finding = .buildsTemporaryIndex(on: name(table), columns: columns)
        case .readsEveryRow(let table): summary.finding = .readsEveryRow(of: name(table))
        case .readsEveryEntry(let index, let table): summary.finding = .readsEveryEntry(index: index, table: name(table))
        case .readsRowByRow(var read):
            read.names = read.names.map(name)
            summary.finding = .readsRowByRow(read)
        case .readsAlongIndex(var read):
            read.table = name(read.table)
            summary.finding = .readsAlongIndex(read)
        case .searchesForExtreme(let table): summary.finding = .searchesForExtreme(in: name(table))
        case .readsUnknownPart(let table): summary.finding = .readsUnknownPart(of: name(table))
        case .unknownStep(let native): summary.finding = .unknownStep(step(native))
        case .findsRows(var search):
            search.names = search.names.map(name)
            summary.finding = .findsRows(search)
        case .readsDocuments(var reads):
            reads.whole = reads.whole.map(name)
            reads.searched = reads.searched.map(name)
            reads.unclear = reads.unclear.map(name)
            reads.unknownStep = reads.unknownStep.map(step)
            summary.finding = .readsDocuments(reads)
        case .standsOut(var standout):
            standout.finding = standout.finding.renamed(name, step: step)
            summary.finding = .standsOut(standout)
        case .readsNoTable, .settledBeforehand: break
        }
        return summary
    }
}

private extension PlanStandout.Finding {
    func renamed(_ name: (String) -> String, step: (String) -> String) -> Self {
        switch self {
        case .onlyStep(let work, let rows): .onlyStep(work.renamed(name, step: step), rows: rows)
        case .heaviest(let work, let share, let isApproximate):
            .heaviest(work.renamed(name, step: step), share: share, isApproximate: isApproximate)
        case .spread(let work, let share, let isApproximate):
            .spread(work.renamed(name, step: step), share: share, isApproximate: isApproximate)
        case .small, .compiling, .stepTurnedOff, .severalStatements, .noNumbers: self
        }
    }
}

private extension PlanWork {
    func renamed(_ name: (String) -> String, step: (String) -> String) -> Self {
        switch self {
        case .readingAll(let table, let rows): .readingAll(of: name(table), finding: rows)
        case .reading(let table): .reading(name(table))
        case .readingIndex(let index, let table): .readingIndex(index, table: name(table))
        case .readingThrough(let table, let index): .readingThrough(name(table), index: index)
        case .searching(let table, let index): .searching(name(table), index: index)
        case .searchingAgain(let table, let index, let times): .searchingAgain(name(table), index: index, times: times)
        case .searchingManyTimes(let table, let index): .searchingManyTimes(name(table), index: index)
        case .readingAgain(let table, let times): .readingAgain(name(table), times: times)
        case .readingManyTimes(let table): .readingManyTimes(name(table))
        case .fetching(let table): .fetching(name(table))
        case .fetchingAgain(let table, let times): .fetchingAgain(name(table), times: times)
        case .fetchingManyTimes(let table): .fetchingManyTimes(name(table))
        case .joining(let first, let second): .joining(name(first), name(second))
        case .indexing(let table): .indexing(name(table))
        case .writing(let table): .writing(to: name(table))
        case .other(let native): .other(step(native))
        case .joiningMany, .sorting, .grouping: self
        }
    }
}
