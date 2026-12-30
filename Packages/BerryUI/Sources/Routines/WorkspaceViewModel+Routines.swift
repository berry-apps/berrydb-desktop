import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceScreen {
    static let routinesID = "routines"
}

/// A reading of the stored routines, kept while nothing new was stored.
struct RoutineLoad {
    struct Key: Equatable {
        let profileID: UUID
        let revision: Int?
        /// What a routine uses can change without a new revision.
        let readings: Int
    }

    let key: Key
    let task: Task<RoutineCatalog?, any Error>
}

/// The reading of the whole list that a person asked for, while it runs.
struct RoutineRefresh {
    /// That in `routineReadings`.
    let id: UUID
    var step: RoutineCatalog.Step?
}

/// Functions, procedures and triggers of the open connection. They are read
/// after its tables and on a connection of their own, so the list of tables,
/// a diagram and the statements of the person never wait for them.
extension WorkspaceViewModel {
    // MARK: Screens

    /// Opens the screen of the routines, for one table where there is one. The
    /// screen reads `routinesTable` and clears it.
    func showRoutines(at table: TableRef?) {
        routinesTable = table
        openScreen(WorkspaceScreen.routinesID)
    }

    /// Opens the schema history of one routine.
    func showHistory(of routine: RoutineID) {
        openTool(.timeline)
        timelineObject = nil
        routineOfHistory = routine
    }

    /// The stored routines without their texts, read off the main actor and
    /// kept until something else is stored. Nil when none were read yet.
    func storedRoutines() async throws -> RoutineCatalog? {
        guard intelligenceEntitled, !isClosed, let profileID = schemaProfileID, let store else { return nil }
        let key = RoutineLoad.Key(profileID: profileID, revision: schemaStatus.revision, readings: routinesRevision)
        if let routineLoad, routineLoad.key == key { return try await routineLoad.task.value }
        let load = RoutineLoad(key: key, task: Task.detached(priority: .userInitiated) {
            try RoutineReader(store: store).catalog(profileID: profileID)
        })
        routineLoad = load
        do {
            return try await load.task.value
        } catch {
            if routineLoad?.key == key { routineLoad = nil }
            throw error
        }
    }

    /// Whether texts are kept was changed, and the store has deleted those it
    /// had. What was loaded before still says that they are there, also after
    /// the setting is back.
    func forgetRoutineTexts() {
        routinesRevision += 1
        routinesModel.forgetHits()
    }

    // MARK: Readings

    /// Reads the routines into the store and returns at once. Nothing is sent
    /// on a production connection, on one whose schema is not kept and to a
    /// kind of database without routines. `routineReadings` is empty again
    /// when it is over, and `routineOutcome` tells how it ended.
    ///
    /// Once the server refused the connection of the routines, only `.asked`
    /// and another session try it again: each refused sign-in can count
    /// towards a lock of the account.
    func readRoutines(_ reason: RoutineReadingReason) {
        // Nobody waits for the others, and thousands of texts are searched.
        let priority: TaskPriority? = reason == .asked ? nil : .utility, id = UUID()
        let reading = startRoutineReading(id: id, isOfList: true, priority: priority) { [weak self] harvest, profile, session, connections, tables in
            if reason == .asked { await connections.mayOpenAgain(sessionID: session.id) }
            return await harvest.read(profile, on: session, reason: reason, connections: connections, tables: tables) { [weak self] step in
                await self?.noteRoutineRefresh(step, of: id)
            }
        }
        if reason == .asked, reading != nil { routineRefresh = RoutineRefresh(id: id) }
    }

    private func noteRoutineRefresh(_ step: RoutineCatalog.Step, of id: UUID) {
        if routineRefresh?.id == id { routineRefresh?.step = step }
    }

    /// Stops the reading that the person asked for. What it has read by then is
    /// kept, and those that began by themselves go on.
    func stopRoutineRefresh() {
        if let routineRefresh { routineReadings[routineRefresh.id]?.cancel() }
    }

    /// The same once a pass over the tables is over. After one that failed the
    /// server most likely does not answer for the routines either.
    func readRoutines(_ reason: RoutineReadingReason, after outcome: HarvestOutcome) {
        switch outcome {
        case .updated, .unchanged, .partial: readRoutines(reason)
        case .failed, .backingOff: break
        }
    }

    /// Asks the server about single routines, where it has a statement for
    /// that; nil stands for all whose details are not known yet. Ends when the
    /// calling task is cancelled, and keeps what it has read.
    @discardableResult
    func readRoutineDetails(
        of routines: [RoutineID]?, progress: @escaping @Sendable (RoutineCatalog.Step) async -> Void = { _ in }
    ) async -> RoutineReadingOutcome {
        let reading = startRoutineReading(isOfList: false) { harvest, profile, session, connections, tables in
            await harvest.readDetails(profile, on: session, of: routines, connections: connections, tables: tables, progress: progress)
        }
        guard let reading else { return .notNeeded }
        return await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
    }

    /// Kept before it returns, so that whatever closes the session next finds
    /// the reading and stops it.
    @discardableResult
    private func startRoutineReading(
        id: UUID = UUID(), isOfList: Bool, priority: TaskPriority? = nil,
        _ read: @escaping @Sendable (
            RoutineHarvest, ConnectionProfile, Session, MetadataConnections, HarvestCoordinator
        ) async -> RoutineReadingOutcome
    ) -> Task<RoutineReadingOutcome, Never>? {
        // The session is nil here once its graph work has stopped, while it is
        // still on screen.
        guard intelligenceEntitled, !isSchemaReadOff, let profileID = schemaProfileID, let session = try? harvestSession(for: profileID),
              let routineHarvest, let harvestCoordinator, var profile = openedProfile, profile.id == profileID else { return nil }
        // The address is the one that was opened. Whether texts are kept can
        // be changed while the connection is open.
        if let saved = openProfile { profile.keepsRoutineTexts = saved.keepsRoutineTexts }
        let connections = routineConnections, opened = profile
        let reading = Task(priority: priority) { [weak self] in
            let outcome = await read(routineHarvest, opened, session, connections, harvestCoordinator)
            await self?.noteRoutineReading(outcome, isOfList: isOfList, of: session, profileID: profileID)
            self?.routineReadings[id] = nil
            if self?.routineRefresh?.id == id { self?.routineRefresh = nil }
            return outcome
        }
        routineReadings[id] = reading
        return reading
    }

    private func noteRoutineReading(_ outcome: RoutineReadingOutcome, isOfList: Bool, of session: Session, profileID: UUID) async {
        let isOpen = !isClosed && self.session?.id == session.id
        let windows = windowsOnTheStore.filter { $0.schemaProfileID == profileID }
        switch outcome {
        case .notNeeded: return
        case .noConnection:
            for window in windows where window !== self { await window.noteRefusedSignIn(of: session) }
            guard isOpen else { return }
            if isOfList { routineOutcome = outcome }
            await recountSchemaChanges(of: session, profileID: profileID)
            return
        // What was read before the end is stored.
        case .failed: if isOpen, isOfList { routineOutcome = outcome }
        case .read, .cancelled: break
        }
        for window in windows {
            window.routinesRevision += 1
            // A window that found the list read has no outcome of its own, and
            // that of an earlier failure is over.
            if isOfList, case .read = outcome { window.routineOutcome = outcome }
            // Each compares with the check before its own session.
            if let open = window.session { await window.recountSchemaChanges(of: open, profileID: profileID) }
        }
    }

    var hasFailedToReadRoutines: Bool {
        switch routineOutcome {
        case .noConnection, .failed: true
        case .notNeeded, .read, .cancelled, nil: false
        }
    }

    /// Another window has its own session, and most often the same password.
    private func noteRefusedSignIn(of refused: Session) async {
        guard let session, session.config.password == refused.config.password else { return }
        await routineConnections.noteFailure(sessionID: session.id)
    }

    /// Stops the readings of this window. Another one can be reading the same
    /// connection, so `RoutineHarvest.cancel(profileID:)` is not for this.
    func cancelRoutineReadings() {
        for reading in routineReadings.values { reading.cancel() }
    }

    /// Stops the readings before it returns, and lets no other connection open
    /// for them: for one session, or for all for good. The task ends once the
    /// readings have. The connection of one that was stopped closes in the
    /// background, on SQL Server only after its catalog statement.
    @discardableResult
    func closeRoutines(of sessionID: UUID? = nil) -> Task<Void, Never> {
        cancelRoutineReadings()
        let readings = Array(routineReadings.values), connections = routineConnections
        // `closeAll()` knows only the sessions that have a connection by now.
        let openID = sessionID ?? session?.id
        (routinesTable, routineOfHistory, routineOutcome, routineRefresh, routineLoad) = (nil, nil, nil, nil, nil)
        return Task.detached {
            for reading in readings { _ = await reading.value }
            if let openID { await connections.close(sessionID: openID) }
            if sessionID == nil { await connections.closeAll() }
        }
    }
}
