import Synchronization
import Testing

@testable import BerryAppShell

/// The switch with projects and a relay that only take notes: no socket is
/// bound and no store is read.
@MainActor
@Suite("MCP relay follows the enabled projects")
struct MCPRelaySwitchTests {
    private final class Recorder: Sendable {
        let isEnabled = Mutex<Bool?>(false)
        let events = Mutex<[String]>([])

        func add(_ event: String) { events.withLock { $0.append(event) } }
        func enable(_ value: Bool?) { isEnabled.withLock { $0 = value } }
        var all: [String] { events.withLock { $0 } }
    }

    private func makeSwitch(_ recorder: Recorder) -> MCPRelaySwitch {
        MCPRelaySwitch(
            hasEnabledProject: { recorder.isEnabled.withLock { $0 } },
            note: { recorder.add("note \($0)") },
            start: {
                recorder.add("start")
                return { recorder.add("stop") }
            }
        )
    }

    @Test func withoutAnEnabledProjectNothingListens() async {
        let recorder = Recorder()
        await makeSwitch(recorder).projectsChanged().value
        #expect(recorder.all == ["note false"])
    }

    @Test func theRelayStartsWithTheFirstProjectAndStopsWithTheLast() async {
        let recorder = Recorder()
        let relay = makeSwitch(recorder)
        recorder.enable(true)
        await relay.projectsChanged().value
        // Another enabled project changes nothing.
        await relay.projectsChanged().value
        recorder.enable(false)
        await relay.projectsChanged().value
        recorder.enable(true)
        await relay.projectsChanged().value
        #expect(recorder.all == ["note true", "start", "note true", "note false", "stop", "note true", "start"])
    }

    /// A store that cannot be read says nothing about the projects.
    @Test func unreadableProjectsLeaveTheRelayAsItIs() async {
        let recorder = Recorder()
        let relay = makeSwitch(recorder)
        recorder.enable(true)
        await relay.projectsChanged().value
        recorder.enable(nil)
        await relay.projectsChanged().value
        #expect(recorder.all == ["note true", "start"])
    }

    @Test func aClosedSwitchStopsAndDoesNotStartAgain() async {
        let recorder = Recorder()
        let relay = makeSwitch(recorder)
        recorder.enable(true)
        await relay.projectsChanged().value
        await relay.close()
        await relay.projectsChanged().value
        #expect(recorder.all == ["note true", "start", "stop"])
    }
}
