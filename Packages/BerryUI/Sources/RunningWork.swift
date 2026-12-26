import AppKit
import SwiftUI

/// The backups, restores and SQL imports of a workspace that run now. Kept
/// outside the views that start them: such work goes on when its view goes,
/// and a step that would end it has to know (`UnsavedWork`).
@MainActor
final class RunningWorkList {
    @MainActor
    final class Work {
        /// What the question names. It changes when a statement of a script
        /// saves the ones before it.
        var item: UnsavedWork.Item
        fileprivate var task: Task<Void, Never>?
        fileprivate private(set) var isStopped = false

        fileprivate init(_ item: UnsavedWork.Item) { self.item = item }

        func stop() {
            isStopped = true
            task?.cancel()
        }
    }

    private(set) var works: [Work] = []

    /// Called as work starts. What it returns runs once the work has ended,
    /// also when it failed or was stopped.
    var untilEnd: @MainActor (UnsavedWork.Item) -> (@MainActor () async -> Void)? = { _ in nil }

    /// What a step would stop, or leave behind. Work that was stopped before
    /// and still cleans up needs no question; a client runs on all the same.
    var items: [UnsavedWork.Item] { works.filter { !$0.isStopped || $0.item.outlivesApp }.map(\.item) }

    /// Whether a restore reads the backup with this name now.
    func isRestoring(_ name: String) -> Bool {
        works.contains {
            switch $0.item {
            case .runningRestore(of: name, isUndone: _), .runningReplace(of: name): true
            default: false
            }
        }
    }

    /// Runs `body` and lists it as `item` until it ends.
    @discardableResult
    func start(_ item: UnsavedWork.Item, _ body: @escaping @MainActor (Work) async -> Void) -> Work {
        let work = Work(item)
        works.append(work)
        let atEnd = untilEnd(item)
        work.task = Task {
            await body(work)
            await atEnd?()
            works.removeAll { $0 === work }
        }
        return work
    }

    func stop() {
        for work in works { work.stop() }
    }

    /// Waits until all of it has ended, a command-line client too.
    func waitUntilEnded() async {
        for work in works { await work.task?.value }
    }

    /// Stops the work and waits, no longer than `limit`, until it has undone
    /// or removed what it leaves half done. A command-line client is not
    /// waited for: it does not end with the app.
    func stopAndWait(atMost limit: Duration = .seconds(2)) async {
        stop()
        let clock = ContinuousClock(), end = clock.now + limit
        while works.contains(where: { !$0.item.outlivesApp }), clock.now < end, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

extension View {
    /// AppKit refuses to quit while a sheet is open and does not ask the app
    /// (https://developer.apple.com/documentation/appkit/nswindow/preventsapplicationterminationwhenmodal).
    /// For a sheet whose work can take hours that leaves only a forced quit,
    /// which says nothing. While `isRunning`, quitting gets as far as the
    /// question that names the work.
    func quittingAsks(while isRunning: Bool) -> some View {
        background(SheetQuitPermission(isGiven: isRunning))
    }
}

private struct SheetQuitPermission: NSViewRepresentable {
    let isGiven: Bool

    func makeNSView(context: Context) -> SheetView { SheetView() }

    func updateNSView(_ view: SheetView, context: Context) { view.isGiven = isGiven }

    final class SheetView: NSView {
        var isGiven = false { didSet { apply() } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() { window?.preventsApplicationTerminationWhenModal = !isGiven }
    }
}
