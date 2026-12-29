import BerryCore
import BerryGraph
import Foundation
import Observation

/// The one reading of a production database that a person asks for, and what
/// the checks found in it. It is held in memory alone, until the connection
/// closes: the window keeps it, so another tab can be in front meanwhile.
@MainActor
@Observable
final class ProductionCheck {
    typealias Schema = SchemaSnapshotReader.TooMany.Schema

    private(set) var isReading = false
    /// Nil until the tables and views are listed.
    private(set) var progress: SchemaSnapshotReader.Progress?
    /// Why the last reading gave nothing. What an earlier one gave stays.
    private(set) var failure: String?
    /// The schemas to choose from, of a database with too many tables to read
    /// them all without asking.
    private(set) var offered: [Schema] = []
    private(set) var isChoosing = false
    var chosen: Set<String> = []
    private(set) var hasResult = false
    /// Moves with each reading that gave something, and when that is dropped.
    private(set) var revision = 0

    @ObservationIgnored private let read: @MainActor () async throws -> Void
    @ObservationIgnored private var kept: (sessionID: UUID, checked: CheckedSchema)?
    /// The reading that `start` began.
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    /// Only the last reading counts, and none once it was stopped.
    @ObservationIgnored private var turn = 0

    /// - Parameter read: reads the database and hands over to `keep`.
    init(read: @escaping @MainActor () async throws -> Void = {}) { self.read = read }

    /// Nothing is read as long as schemas have to be chosen and none is.
    var canStart: Bool { !isReading && (!isChoosing || !chosen.isEmpty) }

    /// Reads, or first asks for the schemas once more where they had to be
    /// chosen before.
    func start() {
        guard canStart else { return }
        guard offered.isEmpty || isChoosing else {
            isChoosing = true
            return
        }
        (isReading, isChoosing, failure) = (true, false, nil)
        let before = turn
        task = Task { [read, weak self] in
            // What went wrong is in `failure`.
            try? await read()
            // It can be refused before it begins.
            guard let self, self.turn == before else { return }
            self.isReading = false
        }
    }

    /// Returns at once, whether or not the server stops its statement.
    func stop() {
        turn += 1
        task?.cancel()
        task = nil
        (isReading, progress) = (false, nil)
    }

    func stopChoosing() { isChoosing = false }

    /// The connection is gone, and what was read of it goes too.
    func forget() {
        stop()
        kept = nil
        (failure, offered, isChoosing, chosen, hasResult) = (nil, [], false, [], false)
        revision += 1
    }

    // MARK: One reading

    /// - Returns: its number, and the schemas to read, nil for all.
    func begin() throws -> (number: Int, schemas: [String]?) {
        guard offered.isEmpty || !chosen.isEmpty else { throw SchemaSnapshotReader.TooMany(schemas: offered) }
        turn += 1
        (isReading, isChoosing, progress, failure) = (true, false, nil, nil)
        return (turn, offered.isEmpty ? nil : chosen.sorted())
    }

    /// A step can arrive after a later one.
    func note(_ step: SchemaSnapshotReader.Progress, of number: Int) {
        guard number == turn, step.done >= progress?.done ?? 0 else { return }
        progress = step
    }

    /// False when it was stopped meanwhile.
    func keep(_ checked: CheckedSchema, of sessionID: UUID, number: Int) -> Bool {
        guard number == turn else { return false }
        kept = (sessionID, checked)
        (isReading, progress, hasResult) = (false, nil, true)
        revision += 1
        return true
    }

    func end(_ number: Int, with error: any Error) {
        guard number == turn else { return }
        (isReading, progress) = (false, nil)
        if let tooMany = error as? SchemaSnapshotReader.TooMany {
            (offered, isChoosing) = (tooMany.schemas, true)
        } else if !(error is CancellationError) {
            failure = QueryFailure(error).message
        }
    }

    /// Nil before a reading of this connection.
    func checked(of sessionID: UUID) -> CheckedSchema? { kept?.sessionID == sessionID ? kept?.checked : nil }
}
