import Foundation
import Synchronization
import Testing

@testable import BerryCredentials
@testable import BerryMCP

private final class KeyBox: Sendable {
    private let lock = Mutex<Data?>(nil)
    private let readCount = Mutex(0)
    var data: Data? {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
    var reads: Int { readCount.withLock { $0 } }
    var store: MCPAuditKeyStore {
        MCPAuditKeyStore(
            read: { [self] in
                readCount.withLock { $0 += 1 }
                return data
            },
            write: { _ in false })
    }
}

private final class Messages: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func add(_ line: String) { lines.withLock { $0.append(line) } }
}

@Suite struct MCPAuditDigesterTests {
    static let pinned = "802e6de50cda3d2fa5eedf68b713e62e"
    static let key = Data(repeating: 0x42, count: 32)

    @Test func digestsThroughTheStoredKey() async {
        let box = KeyBox(); box.data = Self.key
        let digester = MCPAuditDigester(keyStore: box.store, diagnostics: { _ in })
        #expect(await digester.digest(.sql("select 1")) == Self.pinned)
    }

    @Test func withoutAKeyRecordsCarryNoDigestAndWarnOnce() async {
        let messages = Messages()
        let digester = MCPAuditDigester(keyStore: KeyBox().store, diagnostics: messages.add)
        #expect(await digester.digest(.sql("select 1")) == nil)
        #expect(await digester.digest(.sql("select 1")) == nil)
        #expect(messages.all == ["audit digest key unavailable: records carry no digest"])
    }

    @Test func concurrentFirstCallsWarnOnce() async {
        let messages = Messages()
        let digester = MCPAuditDigester(keyStore: KeyBox().store, diagnostics: messages.add)
        let results = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<32 { group.addTask { await digester.digest(.sql("select 1")) } }
            return await group.reduce(into: [String?]()) { $0.append($1) }
        }
        #expect(results.count == 32)
        #expect(results.allSatisfy { $0 == nil })
        #expect(messages.all == ["audit digest key unavailable: records carry no digest"])
    }

    @Test func digesterPicksUpAKeyCreatedLater() async {
        let box = KeyBox()
        let digester = MCPAuditDigester(keyStore: box.store, diagnostics: { _ in })
        #expect(await digester.digest(.sql("select 1")) == nil)
        box.data = Self.key
        #expect(await digester.digest(.sql("select 1")) == Self.pinned)
    }

    @Test func aNilQueryNeverReadsTheKey() async {
        let box = KeyBox(); box.data = Self.key
        let digester = MCPAuditDigester(keyStore: box.store, diagnostics: { _ in })
        #expect(await digester.digest(nil) == nil)
        #expect(box.reads == 0)
    }

    /// Starts twice as many callers as there are active processors, all of
    /// whose key reads stall, then checks that an unrelated task still runs.
    /// Against a digester that read the key on the calling task's thread,
    /// this probe did not run until the gate opened.
    @Test func stalledKeyReadsLeaveTheCooperativePoolFree() async {
        let gate = DispatchSemaphore(value: 0)
        let readsStarted = DispatchSemaphore(value: 0)
        let stalled = MCPAuditKeyStore(
            read: {
                readsStarted.signal()
                gate.wait()
                gate.signal()
                return Self.key
            },
            write: { _ in false })
        let digester = MCPAuditDigester(keyStore: stalled, diagnostics: { _ in })
        let callers = ProcessInfo.processInfo.activeProcessorCount * 2
        let digests = Task {
            await withTaskGroup(of: String?.self) { group in
                for _ in 0..<callers { group.addTask { await digester.digest(.sql("select 1")) } }
                return await group.reduce(into: [String?]()) { $0.append($1) }
            }
        }
        let probeRan = DispatchSemaphore(value: 0)
        // Waits on a plain dispatch thread, never on the pool under test, and
        // opens the gate either way so a failing run ends instead of hanging.
        let probeRanWhileStalled = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue(label: "MCPAuditDigesterTests.observer").async {
                // Gives every caller up to 1 s to reach the key read, so a
                // digester reading on the pool has filled it before the probe.
                let deadline = DispatchTime.now() + 1
                for _ in 0..<callers { if readsStarted.wait(timeout: deadline) == .timedOut { break } }
                Task { probeRan.signal() }
                // Against a digester reading on the pool the probe never runs
                // before the gate opens, so a long wait still fails it. The
                // wait is long because CI runs every test in one process on a
                // 3-core runner, where the probe queued behind other tests
                // for more than 5 s.
                let ran = probeRan.wait(timeout: .now() + 240) == .success
                gate.signal()
                done.resume(returning: ran)
            }
        }
        #expect(probeRanWhileStalled, "an unrelated task could not run while key reads were stalled")
        let results = await digests.value
        #expect(results.count == callers)
        #expect(results.allSatisfy { $0 == Self.pinned })
    }

    @Test func aCancelledCallerStillGetsItsDigest() async {
        let box = KeyBox(); box.data = Self.key
        let digester = MCPAuditDigester(keyStore: box.store, diagnostics: { _ in })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await digester.digest(.sql("select 1"))
        }
        #expect(await task.value == Self.pinned)
    }
}
