import Foundation
import NIOConcurrencyHelpers
import Network

/// Tells the open SSH routes when the Mac changes networks or wakes, both of
/// which can leave a connection dead without either end hearing of it.
final class SSHNetwork: Sendable {
    enum Event: Sendable {
        case network(Bool)
        case woke
    }

    /// The one of the app. A test puts another in place for its task and
    /// the tasks started there: its events then reach only its own tunnels.
    @TaskLocal static var current: SSHNetwork = SSHNetwork(watchingTheSystem: true)

    private struct State {
        var hasNetwork = true
        var observers: [UUID: @Sendable (Event) -> Void] = [:]
    }

    private let state = NIOLockedValueBox(State())
    private let monitor: NWPathMonitor?

    /// Tests watch nothing and report events themselves.
    init(watchingTheSystem: Bool) {
        guard watchingTheSystem else {
            monitor = nil
            return
        }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        let last = NIOLockedValueBox<NWPath?>(nil)
        monitor.pathUpdateHandler = { [weak self] path in
            let known = last.withLockedValue { last -> NWPath? in
                defer { last = path }
                return last
            }
            let isThere = path.status == .satisfied
            // The first report describes the network the Mac already had.
            guard known != nil || !isThere, known != path else { return }
            self?.report(.network(isThere))
        }
        monitor.start(queue: DispatchQueue(label: "berrydb.ssh-network"))
    }

    var hasNetwork: Bool { state.withLockedValue { $0.hasNetwork } }

    func report(_ event: Event) {
        let observers = state.withLockedValue { state in
            if case .network(let isThere) = event { state.hasNetwork = isThere }
            return Array(state.observers.values)
        }
        for observer in observers { observer(event) }
    }

    func observe(_ id: UUID, _ observer: @escaping @Sendable (Event) -> Void) {
        state.withLockedValue { $0.observers[id] = observer }
    }

    func removeObserver(_ id: UUID) {
        _ = state.withLockedValue { $0.observers.removeValue(forKey: id) }
    }
}
