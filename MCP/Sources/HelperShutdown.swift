import Dispatch
import Foundation
import Synchronization

/// Turns SIGINT and SIGTERM into a stop of whatever the helper is serving,
/// at any point of its life: a signal that arrives before anything is being
/// served is remembered and applied as soon as something is.
///
/// Invariant: the registered stop runs once a signal has been received and
/// a stop is registered, at whichever of the two happens later. Running it
/// more than once is harmless: shutting down a socket or stopping a server
/// twice does nothing the first time did not.
final class HelperShutdown: Sendable {
    private struct State {
        var requested = false
        var stop: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    /// Whether a signal has arrived.
    var isRequested: Bool {
        state.withLock { $0.requested }
    }

    /// Installs a handler for each of `signals` and returns the dispatch
    /// sources, which must stay alive for the life of the process.
    ///
    /// The default action is replaced with `SIG_IGN` only from the
    /// registration handler, which dispatch runs once the source is
    /// installed; until then a signal still ends the process. Ignoring it
    /// earlier would drop a signal that arrives before the source exists. A
    /// kqueue signal filter observes a signal even when it is ignored, which
    /// is what lets a dispatch source handle it (kqueue(2), `EVFILT_SIGNAL`).
    ///
    /// Both handlers are `@Sendable` and so not isolated to an actor: dispatch
    /// runs them on a global queue, where the runtime's isolation check of a
    /// main-actor closure traps (observed as `EXC_BREAKPOINT` in
    /// `dispatch_assert_queue` when this was installed from top-level code).
    func handle(_ signals: [Int32]) -> [any DispatchSourceSignal] {
        signals.map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { @Sendable [self] in
                request()
            }
            source.setRegistrationHandler { @Sendable in
                signal(number, SIG_IGN)
            }
            source.resume()
            return source
        }
    }

    /// Records how to stop what is now being served, replacing any earlier
    /// stop, and runs it at once if a signal arrived before.
    func serving(stop: @escaping @Sendable () -> Void) {
        let requested = state.withLock { state in
            state.stop = stop
            return state.requested
        }
        if requested {
            stop()
        }
    }

    private func request() {
        let stop = state.withLock { state in
            state.requested = true
            return state.stop
        }
        stop?()
    }
}
