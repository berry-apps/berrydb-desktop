import BerryCore
import BerryDriverKit
import BerryKeyValueKit
import Foundation
import Observation

/// How a key-value server does: its figures, its clients and its slow
/// commands, each with the reason when the server does not tell. It asks on a
/// connection of its own, so that nobody's command waits behind it.
@MainActor
@Observable
final class KeyServerModel {
    typealias Pause = @Sendable (Duration) async throws -> Void

    enum Part: Hashable, CaseIterable { case overview, clients, slow }

    /// Nothing more often: the server goes through all clients for their list.
    static let intervals: [RefreshInterval] = [.off, .fiveSeconds, .tenSeconds, .thirtySeconds]
    /// The answers take a moment, so a server that needs longer is not there.
    static let timeLimit: Duration = .seconds(10)
    /// The server keeps 128 by default.
    static let slowCommandsRead = 256

    private(set) var reading: KeyServerReading?
    private(set) var rates: KeyServerReading.Rates?
    /// Of a node of a cluster.
    private(set) var nodeID: String?
    private(set) var clients: [KeyServerClient] = []
    private(set) var slowCommands: [KeySlowCommand] = []
    /// In microseconds; negative when the server records nothing.
    private(set) var slowThreshold: Int?
    /// By command, what the server said in place of an answer.
    private(set) var refusals: [String: String] = [:]
    /// Why there are no newer figures.
    private(set) var problem: String?
    private var readTimes: [Part: Date] = [:]
    /// When the open part was read last.
    var readAt: Date? { readTimes[part] }
    private(set) var isReading = false
    /// The one on screen, and the only one the server is asked for.
    var part = Part.overview {
        didSet { if part != oldValue { goOn() } }
    }
    /// Off until somebody turns it on, so that nothing is read in the
    /// background unasked.
    var interval = RefreshInterval.off {
        didSet {
            guard interval != oldValue else { return }
            if interval == .off { refresh += 1 } else { goOn() }
        }
    }
    /// Nobody can see the window: nothing is read then.
    var isAway = false {
        didSet {
            guard isAway != oldValue else { return }
            if isAway { refresh += 1 } else if problem == nil, interval != .off || readAt == nil { goOn() }
        }
    }

    @ObservationIgnored private var channel: (any KeyValueChannel)?
    /// `KeyChannelAccess.line` when `channel` was opened.
    @ObservationIgnored private var line: Int?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    /// The refresh that goes on. An older one ends after what it reads now:
    /// cancelling it would close the connection.
    @ObservationIgnored private var refresh = 0
    /// How many views show the model. None does while another part is in
    /// front.
    @ObservationIgnored private var views = 0
    @ObservationIgnored private let database: Int
    @ObservationIgnored private let access: KeyChannelAccess
    @ObservationIgnored private let pause: Pause
    @ObservationIgnored private let now: () -> Date

    init(
        database: Int, access: KeyChannelAccess, pause: @escaping Pause = { try await Task.sleep(for: $0) },
        now: @escaping () -> Date = Date.init
    ) {
        self.database = database
        self.access = access
        self.pause = pause
        self.now = now
    }

    func appear() {
        views += 1
        goOn()
    }

    func disappear() {
        views = max(views - 1, 0)
        guard views == 0 else { return }
        refresh += 1
        // The next view reports for itself where its window is.
        isAway = false
    }

    func close() {
        views = 0
        refresh += 1
        refreshing?.cancel()
        channel?.close()
        channel = nil
    }

    /// Reads at once and then at every interval, for as long as the figures
    /// are on screen and the server answers.
    private func goOn() {
        refresh += 1
        guard views > 0, !isAway else { return }
        let current = refresh
        refreshing = Task { [weak self, pause] in
            var rest = Duration.zero
            repeat {
                guard let self, current == self.refresh else { return }
                await self.read()
                guard self.interval != .off, self.problem == nil else { return }
                rest = self.interval.duration
            } while (try? await pause(rest)) != nil
        }
    }

    /// Reload and Try Again.
    func reload() {
        problem = nil
        goOn()
    }

    /// The SSH connection is back. What stopped with it goes on by itself.
    func goOnAfterLoss() {
        if problem != nil { reload() }
    }

    /// For a caller that needs the end of a refresh that does not repeat.
    func waitUntilRead() async { await refreshing?.value }

    func read() async {
        guard !isReading else { return }
        isReading = true
        defer { isReading = false }
        do {
            // Another part can be opened while one is read.
            var done: Part?
            while done != part {
                let next = part
                switch next {
                case .overview: try await readOverview()
                case .clients: if let text = try await ask("CLIENT LIST")?.text { clients = KeyServerClient.list(in: text) }
                case .slow: try await readSlowCommands()
                }
                readTimes[next] = now()
                done = next
            }
            problem = nil
        } catch {
            // What was read before stays, with its time.
            channel?.close()
            channel = nil
            problem = KeyValueWriteGate.message(for: error)
        }
    }

    private func readOverview() async throws {
        guard let text = try await ask("INFO")?.text else { return }
        let next = KeyServerReading(text, readAt: now())
        rates = next.rates(since: reading)
        reading = next
        nodeID = next.isClusterNode ? try await ask("CLUSTER MYID")?.text : nil
    }

    private func readSlowCommands() async throws {
        if let entries = try await ask("SLOWLOG GET", "\(Self.slowCommandsRead)") { slowCommands = entries.items.compactMap(KeySlowCommand.init) }
        slowThreshold = try await ask("CONFIG GET", "slowlog-log-slower-than")?.items.last?.integer
    }

    /// Nil when the server refuses the command, whose name and reason are
    /// then in `refusals`.
    private func ask(_ name: String, _ argument: String? = nil) async throws -> KeyValueReply? {
        let words = name.split(separator: " ").map(String.init) + [argument].compactMap { $0 }
        let step = KeyCommandStep(command: KeyValueCommand(words.map { KeyValueBytes($0) }))
        guard let authorization = await access.authorize([step]) else { throw WriteNotApprovedError() }
        defer { authorization.finish() }
        let reply = try await send(step, authorization)
        if case .error(let message) = reply {
            refusals[name] = message
            return nil
        }
        refusals[name] = nil
        return reply
    }

    private func send(_ step: KeyCommandStep, _ authorization: WriteAuthorization) async throws -> KeyValueReply {
        guard let current = access.line() else { throw DriverError.notSent(.connectionDown) }
        let open: any KeyValueChannel
        if let channel, line == current {
            open = channel
        } else {
            channel?.close()
            channel = nil
            open = try await access.open(database, Self.timeLimit)
            line = current
            channel = open
        }
        return try await access.send(step, open, authorization)
    }

    /// Clears the list for everyone who looks at it, once that is confirmed.
    func clearSlowCommands() async {
        let step = KeyCommandStep(command: KeyValueCommand(["SLOWLOG", "RESET"]))
        guard let authorization = await access.authorize([step]) else { return }
        defer { authorization.finish() }
        do {
            if case .error(let message) = try await send(step, authorization) {
                refusals["SLOWLOG RESET"] = message
                return
            }
            refusals["SLOWLOG RESET"] = nil
            try await readSlowCommands()
        } catch {
            channel?.close()
            channel = nil
            problem = KeyValueWriteGate.message(for: error)
        }
    }
}
