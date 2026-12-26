import NIOCore
import NIOEmbedded
import NIOSSH
import Testing

@testable import BerryTunnel

/// `SSHChannelOpenGate` on an embedded connection whose writability the test
/// sets. `SSHChannelOpenDuringUploadTests` runs it on real connections.
@Suite("Opening SSH channels while the connection is not writable")
struct SSHChannelOpenGateTests {
    @Test func aWritableConnectionOpensAChannelAtOnceAndTellsNobody() throws {
        let connection = try Connection()
        connection.open("a")
        connection.open("b")
        #expect(connection.created == ["a", "b"])
        #expect(connection.gate.waitingOpens == 0)
        #expect(connection.told("a").isEmpty)
        try connection.finish()
    }

    @Test func opensWaitForTheConnectionInTheOrderTheyCame() throws {
        let connection = try Connection()
        connection.setWritable(false)
        connection.open("a")
        connection.open("b")
        #expect(connection.created.isEmpty)
        // Writable, with the event that says so still to come: a new open
        // must not pass the ones that wait.
        connection.channel.isWritable = true
        connection.open("c")
        #expect(connection.created.isEmpty)
        connection.setWritable(true)
        #expect(connection.created == ["a", "b", "c"])
        #expect(connection.gate.waitingOpens == 0)
        try connection.finish()
    }

    /// Creating a channel writes its CHANNEL_OPEN, which can fill the
    /// connection again; the next channel then waits for the next change.
    @Test func aConnectionThatFillsUpAgainKeepsTheRestWaiting() throws {
        let connection = try Connection()
        connection.setWritable(false)
        for name in ["a", "b", "c"] { connection.open(name) }
        connection.afterCreating = { connection in
            if connection.created == ["a"] { connection.setWritable(false) }
        }
        connection.setWritable(true)
        #expect(connection.created == ["a"])
        #expect(connection.gate.waitingOpens == 2)
        connection.setWritable(true)
        #expect(connection.created == ["a", "b", "c"])
        try connection.finish()
    }

    /// The CHANNEL_OPEN of one channel can also go out at once and make the
    /// connection report a change while the gate is still creating channels.
    @Test func aChangeReportedWhileAChannelIsCreatedKeepsTheOrder() throws {
        let connection = try Connection()
        connection.setWritable(false)
        for name in ["a", "b", "c"] { connection.open(name) }
        connection.afterCreating = { connection in
            if connection.created == ["a"] {
                connection.setWritable(false)
                connection.setWritable(true)
            }
        }
        connection.setWritable(true)
        #expect(connection.created == ["a", "b", "c"])
        #expect(connection.gate.waitingOpens == 0)
        try connection.finish()
    }

    /// The open channels hold their local reads from the first open that
    /// waits until none does, a channel created in between included.
    @Test func theOpenChannelsAreToldWhileAnOpenWaits() throws {
        let connection = try Connection()
        connection.open("upload")
        connection.setWritable(false)
        connection.open("a")
        connection.open("b")
        #expect(connection.told("upload") == [true])
        connection.afterCreating = { connection in
            if connection.created.last == "a" { connection.setWritable(false) }
        }
        connection.setWritable(true)
        #expect(connection.created == ["upload", "a"])
        #expect(connection.told("upload") == [true])
        #expect(connection.told("a") == [true])
        connection.setWritable(true)
        #expect(connection.told("upload") == [true, false])
        #expect(connection.told("a") == [true, false])
        // Nothing waited behind it.
        #expect(!connection.told("b").contains(true))
        try connection.finish()
    }

    @Test func aClosedChannelIsForgotten() throws {
        let connection = try Connection()
        connection.open("gone")
        try connection.children["gone"]?.close().wait()
        connection.channel.embeddedEventLoop.run()
        connection.setWritable(false)
        connection.open("a")
        #expect(connection.told("gone").isEmpty)
        connection.setWritable(true)
        try connection.finish()
    }

    @Test func aWaitThatReachesItsLimitFailsAloneAndReleasesTheOpenChannels() throws {
        let connection = try Connection()
        connection.open("upload")
        connection.setWritable(false)
        connection.open("limited", waitLimit: .seconds(15))
        connection.open("patient")
        connection.channel.embeddedEventLoop.advanceTime(by: .seconds(14))
        #expect(connection.failures.isEmpty)
        connection.channel.embeddedEventLoop.advanceTime(by: .seconds(1))
        #expect(connection.failures["limited"] is SignInConnectTimedOut)
        #expect(connection.gate.waitingOpens == 1)
        #expect(connection.told("upload") == [true])
        connection.setWritable(true)
        #expect(connection.created == ["upload", "patient"])
        #expect(connection.told("upload") == [true, false])

        connection.setWritable(false)
        connection.open("only", waitLimit: .seconds(15))
        connection.channel.embeddedEventLoop.advanceTime(by: .seconds(15))
        #expect(connection.failures["only"] is SignInConnectTimedOut)
        #expect(connection.told("upload") == [true, false, true, false])
        try connection.finish()
    }

    @Test func anOpenCreatedInTimeIsNotFailedByItsLimit() throws {
        let connection = try Connection()
        connection.setWritable(false)
        connection.open("a", waitLimit: .seconds(15))
        connection.setWritable(true)
        connection.channel.embeddedEventLoop.advanceTime(by: .seconds(60))
        #expect(connection.failures.isEmpty)
        try connection.finish()
    }

    /// Nothing is left waiting when the connection ends, and an open made
    /// after that fails at once instead of waiting for a change that never
    /// comes.
    @Test func aConnectionThatEndsFailsEveryOpenThatWaits() throws {
        let connection = try Connection()
        connection.open("upload")
        connection.setWritable(false)
        connection.open("a")
        connection.open("b", waitLimit: .seconds(15))
        try connection.channel.close().wait()
        #expect(connection.failures["a"] as? ChannelError == .ioOnClosedChannel)
        #expect(connection.failures["b"] as? ChannelError == .ioOnClosedChannel)
        #expect(connection.gate.waitingOpens == 0)
        #expect(connection.told("upload") == [true, false])
        connection.open("late")
        #expect(connection.failures["late"] as? ChannelError == .ioOnClosedChannel)
        #expect(connection.created == ["upload"])
    }

    @Test func removingTheGateFailsEveryOpenThatWaits() throws {
        let connection = try Connection()
        connection.setWritable(false)
        connection.open("a")
        try connection.channel.pipeline.syncOperations.removeHandler(connection.gate).wait()
        #expect(connection.failures["a"] as? ChannelError == .ioOnClosedChannel)
        try connection.finish()
    }

    // MARK: The glue of an open channel

    @Test func theGlueReadsNothingFromItsLocalConnectionWhileAnOpenWaits() throws {
        let glue = try GluedChannels()
        try glue.activateForwarded()
        glue.local.pipeline.read()
        #expect(glue.localReads.count == 1)

        glue.tell(isWaiting: true)
        glue.local.pipeline.read()
        // The channel's own writability changing meanwhile resumes nothing.
        glue.forwarded.pipeline.fireChannelWritabilityChanged()
        glue.loop.run()
        #expect(glue.localReads.count == 1)

        glue.tell(isWaiting: false)
        #expect(glue.localReads.count == 2)
        try glue.finish()
    }

    @Test func aGlueToldBeforeItsChannelIsActiveHoldsTheFirstRead() throws {
        let glue = try GluedChannels()
        glue.local.pipeline.read()
        glue.tell(isWaiting: true)
        try glue.activateForwarded()
        #expect(glue.localReads.count == 0)
        glue.tell(isWaiting: false)
        #expect(glue.localReads.count == 1)
        try glue.finish()
    }

    /// The end of the wait does not make a channel writable that has used
    /// its own window up.
    @Test func theEndOfTheWaitLeavesAFullChannelHeld() throws {
        let glue = try GluedChannels()
        try glue.activateForwarded()
        glue.tell(isWaiting: true)
        glue.forwarded.isWritable = false
        glue.forwarded.pipeline.fireChannelWritabilityChanged()
        glue.local.pipeline.read()
        glue.tell(isWaiting: false)
        #expect(glue.localReads.count == 0)
        glue.forwarded.isWritable = true
        glue.forwarded.pipeline.fireChannelWritabilityChanged()
        glue.loop.run()
        #expect(glue.localReads.count == 1)
        try glue.finish()
    }
}

/// An active embedded connection with a gate on it, whose channels are
/// embedded ones that record what the gate tells them.
private final class Connection {
    let channel = EmbeddedChannel()
    private(set) var gate: SSHChannelOpenGate!
    private(set) var created: [String] = []
    private(set) var children: [String: EmbeddedChannel] = [:]
    private(set) var failures: [String: any Error] = [:]
    /// Runs after each channel is created, before the gate goes on.
    var afterCreating: ((Connection) -> Void)?
    private var recorders: [String: WaitingRecorder] = [:]

    init() throws {
        gate = SSHChannelOpenGate { [unowned self] opened, type, initializer in
            let child = EmbeddedChannel(loop: channel.embeddedEventLoop)
            initializer?(child, type).whenFailure { error in opened?.fail(error) }
            opened?.succeed(child)
            afterCreating?(self)
        }
        try channel.pipeline.syncOperations.addHandler(gate)
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 22)).wait()
    }

    func open(_ name: String, waitLimit: TimeAmount? = nil) {
        let opened = channel.eventLoop.makePromise(of: Channel.self)
        opened.futureResult.assumeIsolated().whenFailure { [self] error in failures[name] = error }
        gate.open(opened, type: .session, waitLimit: waitLimit) { [self] child, _ in
            created.append(name)
            children[name] = child as? EmbeddedChannel
            let recorder = WaitingRecorder()
            recorders[name] = recorder
            return child.eventLoop.makeCompletedFuture {
                try child.pipeline.syncOperations.addHandler(recorder)
            }
        }
    }

    func setWritable(_ writable: Bool) {
        channel.isWritable = writable
        channel.pipeline.fireChannelWritabilityChanged()
    }

    /// What the gate told the channel `name`, in order.
    func told(_ name: String) -> [Bool] { recorders[name]?.told ?? [] }

    func finish() throws {
        for child in children.values where child.isActive { _ = try child.finish() }
        _ = try channel.finish()
    }
}

private final class WaitingRecorder: ChannelInboundHandler {
    typealias InboundIn = Any
    private(set) var told: [Bool] = []

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let waiting = event as? SSHChannelOpenWaiting { told.append(waiting.isWaiting) }
        context.fireUserInboundEventTriggered(event)
    }
}

/// The two channels of one forwarded connection on one embedded loop, the
/// local one active.
private struct GluedChannels {
    let loop = EmbeddedEventLoop()
    let local: EmbeddedChannel
    let forwarded: EmbeddedChannel
    let localReads = ReadCounter()

    init() throws {
        let (localGlue, forwardedGlue) = GlueHandler.matchedPair()
        local = EmbeddedChannel(loop: loop)
        forwarded = EmbeddedChannel(loop: loop)
        try local.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        try local.pipeline.syncOperations.addHandlers([localReads, localGlue])
        try forwarded.pipeline.syncOperations.addHandler(forwardedGlue)
    }

    func activateForwarded() throws {
        try forwarded.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 2)).wait()
        loop.run()
    }

    func tell(isWaiting: Bool) {
        forwarded.pipeline.fireUserInboundEventTriggered(SSHChannelOpenWaiting(isWaiting: isWaiting))
        loop.run()
    }

    func finish() throws {
        _ = try forwarded.finish()
        loop.run()
        _ = try? local.finish()
    }
}

/// Counts the reads that reach the channel.
private final class ReadCounter: ChannelOutboundHandler {
    typealias OutboundIn = Any
    private(set) var count = 0

    func read(context: ChannelHandlerContext) {
        count += 1
        context.read()
    }
}
