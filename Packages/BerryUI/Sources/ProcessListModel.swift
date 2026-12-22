import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What the Processes view shows: the server's sessions, or why they could
/// not be read, and the outcome of ending one.
@MainActor
@Observable
final class ProcessListModel {
    enum State: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    typealias Load = @MainActor () async throws -> ServerActivityListing
    typealias Terminate = @MainActor (SessionSnapshot, ServerActivityListing) async throws -> SessionTerminationOutcome

    private(set) var state: State = .loading
    private(set) var listing: ServerActivityListing?
    /// Why the last attempt to end a session sent nothing or failed.
    private(set) var terminationError: String?
    /// The session being ended, from the click until the outcome.
    private(set) var terminating: ServerSessionID?

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private let load: Load
    @ObservationIgnored private let terminate: Terminate

    init(load: @escaping Load, terminate: @escaping Terminate) {
        self.load = load
        self.terminate = terminate
    }

    var sessions: [SessionSnapshot] { listing?.sessions ?? [] }

    /// Reads the sessions again. A read that is still running is left to
    /// finish and no second one starts: the reads share one connection, so
    /// a second would only wait behind the first, and cancelling the first
    /// cancels a statement on the server. A failed read keeps its error in
    /// place of the list, so a server that refused the read does not look
    /// like one with nothing running.
    func reload() {
        guard loadTask == nil else { return }
        state = .loading
        loadTask = Task {
            do {
                listing = try await load()
                state = .loaded
            } catch {
                listing = nil
                state = .failed(error.localizedDescription)
            }
            loadTask = nil
        }
    }

    /// Reload and Try Again. The outcome of an earlier kill describes the
    /// list as it was, so it goes when the user asks for the list again.
    /// The reload after a refused kill is not this one: its message says
    /// why the list was read again.
    func reloadOnRequest() {
        terminationError = nil
        reload()
    }

    /// Waits for the read in flight, for a caller that needs its result.
    func waitForLoad() async {
        await loadTask?.value
    }

    func end(_ session: SessionSnapshot) async {
        guard terminating == nil, let listing else { return }
        terminating = session.id
        terminationError = nil
        defer { terminating = nil }
        do {
            if try await terminate(session, listing) == .terminated { reload() }
        } catch let error as SessionTerminationError {
            terminationError = Self.message(for: error)
            if error == .sessionChanged { reload() }
        } catch {
            terminationError = error.localizedDescription
        }
    }

    static func message(for error: SessionTerminationError) -> String {
        switch error {
        case .ownSession:
            L("This session belongs to BerryDB and cannot be ended here.")
        case .unsupported:
            L("Cannot terminate this session")
        case .sessionChanged:
            L("The session ended or changed since the list was loaded, so nothing was sent. The list was reloaded.")
        }
    }
}
