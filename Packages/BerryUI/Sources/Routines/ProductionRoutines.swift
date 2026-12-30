import BerryDriverKit
import BerryGraph
import Foundation
import Observation
import SwiftUI

/// The routines of a production database, read once when a person asks for
/// it. They are held in memory alone, until the connection closes.
@MainActor
@Observable
final class ProductionRoutines {
    typealias Progress = @Sendable (RoutineCatalog.Step) async -> Void
    typealias Read = @MainActor (Request, @escaping Progress) async throws -> (sessionID: UUID, catalog: RoutineCatalog)

    enum Request {
        /// With `details` it also asks the server about each single routine.
        case all(details: Bool)
        /// The details that this catalog lacks, and nothing else.
        case rest(of: RoutineCatalog)
    }

    /// Nil before the reading has begun to ask.
    private(set) var step: RoutineCatalog.Step?
    /// Whether what is held has the details, which another reading then asks
    /// for too.
    private(set) var hasDetails = false

    @ObservationIgnored private let read: Read
    /// What the reading that runs was started for.
    @ObservationIgnored private var request = Request.all(details: false)
    @ObservationIgnored private var kept: (sessionID: UUID, catalog: RoutineCatalog)?
    /// What starts, stops and ends the reading.
    @ObservationIgnored private(set) lazy var check = ProductionCheck { [weak self] in try await self?.readOnce() }

    init(read: @escaping Read = { _, _ in throw CancellationError() }) { self.read = read }

    func start(details: Bool) { start(.all(details: details)) }

    /// Adds the details that are missing to what is held. Until it has all of
    /// them, and after `stop()`, that stays as it was.
    func readRest() {
        if let kept { start(.rest(of: kept.catalog)) }
    }

    private func start(_ request: Request) {
        guard check.canStart else { return }
        self.request = request
        check.start()
    }

    func stop() {
        check.stop()
        step = nil
    }

    /// The connection is gone, and what was read of it goes too.
    func forget() {
        stop()
        (kept, hasDetails) = (nil, false)
        check.forget()
    }

    /// Nil before a reading of this connection.
    func catalog(of sessionID: UUID) -> RoutineCatalog? { kept?.sessionID == sessionID ? kept?.catalog : nil }

    private func readOnce() async throws {
        let number = try check.begin().number, request = request
        step = nil
        do {
            let result = try await read(request) { [weak self] step in await self?.note(step, of: number) }
            try Task.checkCancellation()
            guard check.finish(number) else { throw CancellationError() }
            (kept, step) = (result, nil)
            hasDetails = if case .all(let details) = request { details } else { true }
        } catch {
            check.end(number, with: error, words: RoutinesText.failure)
            throw error
        }
    }

    private func note(_ step: RoutineCatalog.Step, of number: Int) {
        if check.isLast(number) { self.step = step }
    }
}

/// What the screen needs to have the routines of a production database read.
struct ProductionRoutinesOffer {
    let routines: ProductionRoutines
    let driver: DriverID
    /// Whether the server tells more about a single routine.
    let hasDetails: Bool
}

/// Stands in place of `StoredSchemaFrame` on a production database: what a
/// reading would send, its progress, or `content` with what it gave.
struct ProductionRoutinesFrame<Content: View>: View {
    let offer: ProductionRoutinesOffer
    let schema: StoredSchemaPanel
    /// Nil until there is a list.
    let readAt: Date?
    @ViewBuilder let content: Content

    private var routines: ProductionRoutines { offer.routines }
    private var check: ProductionCheck { offer.routines.check }

    var body: some View {
        // A list that is there stays, with what is typed in it.
        if check.isReading, !check.hasResult {
            RoutineProgress(step: routines.step) { routines.stop() }
        } else if check.hasResult {
            VStack(spacing: 0) {
                if let failure = check.failure { TabNotice(failure, symbol: "exclamationmark.triangle") { EmptyView() } }
                if check.isReading {
                    RoutineProgressNotice(step: routines.step, symbol: "lock") { routines.stop() }
                } else if let readAt {
                    TabNotice(RoutinesText.readOnce(at: readAt), symbol: "lock") {
                        Button(L("Read Again")) { routines.start(details: routines.hasDetails) }
                        if schema.status.hasCopy { DeleteCopyButton(panel: schema) }
                    }
                }
                content
            }
        } else {
            explanation
        }
    }

    private var explanation: some View {
        ContentUnavailableView {
            Label(schema.status.title, systemImage: schema.status.symbol)
        } description: {
            VStack(spacing: BerryTheme.Space.sm) {
                if let failure = check.failure { Text(verbatim: failure).foregroundStyle(.primary) }
                ForEach(RoutinesText.aboutOnce(offer.driver, hasDetails: offer.hasDetails), id: \.self) { Text(verbatim: $0) }
            }
        } actions: {
            Button(L("Read Once")) { routines.start(details: false) }
            if offer.hasDetails { Button(L("Read Once with Details")) { routines.start(details: true) } }
            if schema.status.hasCopy { DeleteCopyButton(panel: schema) }
        }
        .scrollsWhereLow()
    }
}

/// How far a reading is, with a way to stop it.
struct RoutineProgress: View {
    let step: RoutineCatalog.Step?
    let stop: () -> Void

    var body: some View {
        let count = RoutinesText.count(step)
        StoppableProgress(text: RoutinesText.progress(step), done: count?.done, total: count?.total ?? 0, stop: stop)
    }
}

/// The same above a list that is there.
struct RoutineProgressNotice: View {
    let step: RoutineCatalog.Step?
    var symbol = "arrow.clockwise"
    let stop: () -> Void

    var body: some View {
        TabNotice(RoutinesText.progress(step), symbol: symbol) { Button(L("Stop"), action: stop) }
    }
}
