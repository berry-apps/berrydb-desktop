import BerryCore
import BerryDriverKit
import Foundation
import Synchronization

// MARK: - Details of a catalog in memory

extension RoutineCatalog {
    /// The same catalog with the details of those in `detailsNotRead`, for one
    /// that a reading gave and nobody stored. It sends one statement for each
    /// and reads neither the list nor a text again, so `readAt` stays. The
    /// scope is as for `read(on:scope:details:progress:)`.
    public func addingDetails(on catalog: SessionCatalog, progress: @Sendable (Step) async -> Void) async throws -> RoutineCatalog {
        guard let open = openDetails(on: catalog) else { return self }
        var parts = open.parts
        try await Self.readDetails(at: open.places, of: &parts, from: open.source, progress: progress)
        return replacing(parts)
    }

    /// As `addingDetails(on:progress:)`, but it can end early and keep what was
    /// read, for a document that a person wants now. Those that were not asked
    /// for stay in `detailsNotRead`.
    ///
    /// It returns as soon as `isEnough` does. The statement that runs is then
    /// cancelled and not waited for, since not every server ends it at once. So
    /// send nothing more on the connection of `catalog` after an early end, and
    /// close it. `SessionCatalog.reading` does that when its work returns.
    ///
    /// Throws when the task is cancelled, also when that ends `isEnough` too,
    /// and when the connection is lost.
    ///
    /// - Parameter isEnough: is cancelled when the details are read before it
    ///   returns, and has to end then.
    public func addingDetails(
        on catalog: SessionCatalog, until isEnough: @escaping @Sendable () async -> Void,
        progress: @escaping @Sendable (Step) async -> Void
    ) async throws -> RoutineCatalog {
        guard let open = openDetails(on: catalog) else { return self }
        let finished = FinishedParts(open.parts)
        do {
            try await promptAnswer(unless: { () async throws -> Void in
                await isEnough()
                throw EnoughRead()
            }, of: { () async throws -> Void in
                var parts = open.parts
                try await Self.readDetails(at: open.places, of: &parts, from: open.source, progress: progress) { finished.set($1, at: $0) }
            })
        } catch is EnoughRead {
            catalog.connection.cancelCurrentQuery()
            try Task.checkCancellation()
        }
        return replacing(finished.all)
    }

    private struct EnoughRead: Error {}

    /// The parts of a reading that another task can leave at any time.
    private final class FinishedParts: Sendable {
        private let parts: Mutex<[Part]>

        init(_ parts: [Part]) { self.parts = Mutex(parts) }

        var all: [Part] { parts.withLock { $0 } }
        func set(_ part: Part, at place: Int) { parts.withLock { $0[place] = part } }
    }

    /// Nil when there is nothing to ask for.
    private func openDetails(on catalog: SessionCatalog) -> (source: RoutineSource, places: [Int], parts: [Part])? {
        guard let reader = catalog.introspector as? any RoutineReading else { return nil }
        let source = RoutineSource(reader: reader, driver: catalog.engine.driver), waiting = Set(detailsNotRead)
        guard source.hasDetails, !waiting.isEmpty else { return nil }
        return (source, routines.indices.filter { waiting.contains(routines[$0].id) }, routines.map { Part($0) })
    }

    private func replacing(_ parts: [Part]) -> RoutineCatalog {
        var views = RoutineViews()
        // The queries of the views are not here any more, but whom they call is.
        for routine in routines {
            for case .view(let view) in routine.callers { views.calls.append((view, [routine.id])) }
        }
        (views.sources, views.readFromText) = (viewSources, viewsReadFromText)
        return RoutineCatalog(parts: parts, views: views, listGaps: listGaps, readAt: readAt)
    }

    /// - Parameter finish: is given each part once its details are read.
    static func readDetails(
        at places: [Int], of parts: inout [Part], from source: RoutineSource, progress: @Sendable (Step) async -> Void,
        finish: (Int, Part) -> Void = { _, _ in }
    ) async throws {
        for (done, place) in places.enumerated() {
            try Task.checkCancellation()
            await progress(.details(done: done, total: places.count))
            // A screen can take a while to show it.
            try Task.checkCancellation()
            try await parts[place].readDetails(from: source)
            finish(place, parts[place])
        }
        // The last answer can come after the end of the reading.
        try Task.checkCancellation()
        await progress(.details(done: places.count, total: places.count))
    }
}

extension RoutineCatalog.Part {
    /// What `init(parts:views:listGaps:readAt:)` made a routine of. That a
    /// routine calls one that was not read in full is worked out again there.
    fileprivate init(_ routine: RoutineInfo) {
        var uses = routine.uses
        uses.gaps.removeAll { if case .callsUnread = $0 { true } else { false } }
        self.init(entry: routine.entry, text: routine.text, uses: uses, hasFormerName: routine.hasFormerNameInText)
    }
}
