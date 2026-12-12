import BerryAppGroup
import Combine
import Foundation

/// Whether the berrydb-mcp helper launched this instance of the app for a
/// coding agent. Such a launch serves the relay and opens no window and no
/// alert until someone activates the app; it also keeps running when its
/// last window closes, since agents may still be using it.
@MainActor
final class AgentLaunch: ObservableObject {
    static let shared = AgentLaunch()

    /// Read once, at launch: reading consumes the helper's request, so a
    /// later launch by the user is an ordinary one.
    let isRequested = MCPBackgroundLaunch.consumeRequest(at: MCPRelayFiles.standard().backgroundLaunchRequest)

    /// Whether the workspace window stays closed at launch. Cleared as soon
    /// as launch has finished, because SwiftUI never presents a window for
    /// a scene whose launch behavior is still `.suppressed`, not even when
    /// the app is activated later. Observed on macOS 27.2 with a probe app:
    /// launched with `open -g`, it showed no window; opened again while
    /// suppressed, still none; once the behavior had changed to
    /// `.automatic` after launch, opening it again showed one, and the
    /// change alone showed none.
    @Published private(set) var suppressesWindow: Bool

    private init() {
        suppressesWindow = isRequested
    }

    func launchFinished() {
        suppressesWindow = false
    }
}
