import BerryDriverKit
import Foundation
import Synchronization

/// The questions for texts that a server was late for the last time, for each
/// connection. The next pass asks them last and in the parts they were left in,
/// so that a few slow texts do not use up the time of each pass before the
/// others had their turn. Kept in memory alone: after a start of the app it costs
/// one pass to find them again.
final class LateRoutines: Sendable {
    private let parts = Mutex<[UUID: [[RoutineID]]]>([:])

    func parts(of profileID: UUID) -> [[RoutineID]] { parts.withLock { $0[profileID] ?? [] } }
    func keep(_ left: [[RoutineID]], of profileID: UUID) { parts.withLock { $0[profileID] = left.isEmpty ? nil : left } }
}
