import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// The sheet that gives an account access to a database or a schema, or
/// takes it back.
@MainActor
@Observable
final class AccessChangeModel: Identifiable {
    enum Phase {
        case reading
        case ready
        case failed(String)
    }

    /// What came of the statements, said above what the server has now.
    enum Report: Equatable {
        /// The server has what was forecast.
        case done
        /// The statements were taken, and the access is another than forecast.
        case differs(AccessDifference)
        case failed(String)
    }

    let accountText: String
    private(set) var phase = Phase.reading
    private(set) var planner: AccessChangePlanner?
    private(set) var place: AccessObject?
    private(set) var preset = AccessPreset.readOnly
    private(set) var includesLater = false
    /// Planned anew for each choice, and not for each drawing of the view: a
    /// schema can have thousands of tables.
    private(set) var change: AccessChange?
    private(set) var isApplying = false
    private(set) var report: Report?
    /// Statements were sent, so what is shown elsewhere can be out of date.
    private(set) var hasSent = false

    /// The database the person works in.
    @ObservationIgnored private let database: String?
    @ObservationIgnored private let read: @Sendable () async throws -> AccessChangePlanner
    @ObservationIgnored private let send: @Sendable (AccessChange) async throws -> Bool

    /// `send` asks for approval and returns false when that was declined.
    init(
        accountText: String, database: String?, read: @escaping @Sendable () async throws -> AccessChangePlanner,
        send: @escaping @Sendable (AccessChange) async throws -> Bool
    ) {
        self.accountText = accountText
        self.database = database
        self.read = read
        self.send = send
    }

    func prepare() async {
        do {
            let planner = try await read()
            self.planner = planner
            if place == nil || !planner.places.contains(where: { $0 == place }) { place = first(of: planner.places) }
            phase = .ready
            plan()
        } catch {
            planner = nil
            change = nil
            phase = .failed(UserAccessText.message(for: error))
        }
    }

    /// A schema before the whole database, and the usual one before others.
    private func first(of places: [AccessObject]) -> AccessObject? {
        let schemas = places.filter { $0.level == .schema }
        if let usual = schemas.first(where: { ["public", "dbo"].contains($0.schema ?? "") }) { return usual }
        return schemas.first ?? places.first { $0.database == database } ?? places.first
    }

    func choose(_ place: AccessObject?) {
        self.place = place
        report = nil
        plan()
    }

    func choose(_ preset: AccessPreset) {
        self.preset = preset
        report = nil
        plan()
    }

    func include(later: Bool) {
        includesLater = later
        report = nil
        plan()
    }

    private func plan() {
        guard let planner, let place else {
            change = nil
            return
        }
        change = planner.change(preset, in: place, includesLater: includesLater && planner.asksAboutLaterTables && preset != .noAccess)
    }

    var canApply: Bool { !isApplying && change?.canApply == true }

    /// Sends the statements once and reads the access again, whatever came of
    /// them: what is shown then is what the server has.
    func apply() async {
        guard let change, canApply else { return }
        isApplying = true
        defer { isApplying = false }
        report = nil
        var result: Report
        do {
            guard try await send(change) else { return }
            result = .done
        } catch {
            result = .failed(writeFailureMessage(error, namingTheRest: true))
        }
        hasSent = true
        await prepare()
        // A REVOKE that takes nothing back is no error on some servers.
        if result == .done, let planner, let difference = change.difference(from: planner.access(to: change.request.place)) {
            result = .differs(difference)
        }
        report = result
    }
}
