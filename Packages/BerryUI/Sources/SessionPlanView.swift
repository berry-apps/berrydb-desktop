import BerryCore
import BerryDriverKit
import Observation
import SwiftUI

/// The plan of what another session runs, from the moment it is asked for.
@MainActor
@Observable
final class SessionPlan {
    typealias Capture = @MainActor () async throws -> RunningPlan

    /// By which a link in an answer finds the plan again.
    let id = UUID()
    let session: SessionSnapshot
    private(set) var result: PlanResult
    let buffer = ResultBuffer()
    /// Which plan it is, when it was taken and where it looked for tables,
    /// once it is here.
    private(set) var origin: (kind: RunningPlan.Kind, takenAt: Date, searchPath: String?)?
    var showsOriginal = false
    /// By its place in the plan.
    var selectedStep: Int?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// `objects` are the tables of the database the session works in, when
    /// they are known.
    init(
        of session: SessionSnapshot, result: PlanResult, objects: [SchemaObject], driver: DriverID, capture: @escaping Capture
    ) {
        self.session = session
        self.result = result
        task = Task { [weak self, buffer] in
            let events: AsyncThrowingStream<ResultEvent, any Error>
            var raw: RawPlan?
            do {
                let plan = try await capture()
                raw = plan.raw
                self?.origin = (plan.kind, plan.takenAt, plan.searchPath)
                // The statement does run by it, so "not run" would be wrong.
                if plan.kind == .inUse { self?.result.kind = L("In use, with estimated numbers") }
                events = AsyncThrowingStream { continuation in
                    continuation.yield(.columns(plan.raw.columns))
                    continuation.yield(.rows(plan.raw.rows))
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: plan.raw.duration)))
                    continuation.finish()
                }
            } catch {
                let reason = (error as? RunningPlanError).map { Refusal(errorDescription: Self.message(for: $0)) as any Error }
                events = AsyncThrowingStream { $0.finish(throwing: reason ?? error) }
            }
            // Stopped meanwhile, which the buffer shows.
            guard !Task.isCancelled else { return }
            buffer.consume(events)
            await buffer.waitUntilFinished()
            guard let raw, let self, buffer.state == .complete else { return }
            let reading = await PlanResult.read(raw, statement: result.statement, objects: objects, driver: driver)
            self.result.reading = reading
        }
    }

    private struct Refusal: LocalizedError {
        let errorDescription: String?
    }

    func stop() {
        buffer.cancel()
        task?.cancel()
    }

    /// Waits until the plan is on show, for a caller that needs it.
    func waitUntilShown() async {
        await task?.value
    }

    /// The line above the plan.
    var note: String {
        let id = session.id.text
        guard let origin else { return L("Plan of session \(id)") }
        let time = ProcessListText.time(origin.takenAt)
        let kind = switch origin.kind {
        case .inUse:
            L("The plan session \(id) is using, taken at \(time).")
        case .estimate(withoutValues: false):
            L("An estimate for the statement of session \(id), made at \(time) in database \(session.database). The session may be using another plan.")
        case .estimate(withoutValues: true):
            L("An estimate without the actual values for the statement of session \(id), made at \(time) in database \(session.database). The session may be using another plan.")
        }
        if origin.kind == .inUse { return kind }
        let place = origin.searchPath.map { L("Tables named without a schema were looked up in: \($0). The session may look in others.") }
            ?? L("Tables named without a schema were looked up where BerryDB's login finds them. The session may look elsewhere.")
        return kind + " " + place
    }

    static func message(for error: RunningPlanError) -> String {
        switch error {
        case .finished:
            L("The statement has finished, so there is no plan of it any more.")
        case .cutOff:
            L("The server lists only the beginning of this statement, so there is no plan for it. An administrator can raise track_activity_query_size to see longer statements.")
        case .noPlan:
            L("The server has no plan for what this session runs now.")
        case .lacksValues:
            L("This statement has placeholders such as $1. The server can plan it without their values from PostgreSQL 12 on.")
        case .tooOld:
            L("This server is too old to give the plan of another session. MySQL does from version 5.7 on, MariaDB from 10.9 on.")
        case .unknownName(let message, let path):
            L("The server said: \(message). BerryDB looked in: \(path). The session may look in other schemas, and then there is no estimate of its statement.")
        case .missingPrivilege(let privilege):
            L("Your login lacks \(privilege), so the server does not give the plan of another session.")
        case .otherDatabase(let database):
            L("BerryDB could not connect to database “\(database)”, where the session works. An estimate from another database would mislead, so none is shown.")
        case .tookTooLong:
            L("The server did not give the plan in time.")
        }
    }
}

/// The plan of a running statement in place of the list it was opened from.
/// Nothing here runs or measures the statement, which is somebody else's.
struct SessionPlanView: View {
    @Bindable var plan: SessionPlan
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                WrappingBar(spacing: BerryTheme.Space.sm) {
                    Button(L("Back to the Sessions"), systemImage: "chevron.backward", action: onBack).controlSize(.small)
                    HStack(spacing: BerryTheme.Space.xs) {
                        PlanActions(plan: plan.result, buffer: plan.buffer, showsOriginal: $plan.showsOriginal)
                    }
                }
                Label(plan.note, systemImage: plan.origin?.kind == .inUse ? "bolt.horizontal.circle" : "function")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                StatementLine(text: plan.result.statement)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            PlanResultView(
                plan: plan.result, buffer: plan.buffer, showsOriginal: plan.showsOriginal, onStop: plan.stop,
                onSelect: { plan.selectedStep = $0 }, asks: .init(screen: .activity, plan: plan.id)
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
