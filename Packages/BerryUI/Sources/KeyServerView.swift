import BerryDriverKit
import BerryKeyValueKit
import SwiftUI

/// The state of a key-value server.
struct KeyServerView: View {
    @Bindable var model: KeyServerModel
    let onOpenKey: (KeyValueBytes) -> Void

    @State private var clientOrder = [KeyPathComparator(\KeyServerClient.memory, order: .reverse)]
    @State private var slowOrder = [KeyPathComparator(\KeySlowCommand.at, order: .reverse)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let problem = model.problem {
                KeyValueNotice(text: Self.notice(problem, readAt: model.readAt))
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(WindowSightObserver { model.isAway = $0 })
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    /// Why there are no newer figures, and from when the ones on screen are.
    static func notice(_ problem: String, readAt: Date?) -> String {
        guard let readAt else { return problem }
        let reason = KeyValueWriteGate.sentence(problem)
        return L("\(reason) These are the figures of \(readAt.formatted(date: .omitted, time: .standard)).")
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: BerryTheme.Space.sm) {
                partPicker.pickerStyle(.segmented).fixedSize()
                Spacer(minLength: 0)
                refreshControls
            }
            HStack(spacing: BerryTheme.Space.sm) {
                partPicker.pickerStyle(.menu)
                Spacer(minLength: 0)
                refreshControls
            }
        }
        .lineLimit(1)
        .padding(BerryTheme.Space.sm)
    }

    private var partPicker: some View {
        Picker(L("Show as"), selection: $model.part) {
            Text(L("Overview")).tag(KeyServerModel.Part.overview)
            Text(L("Clients")).tag(KeyServerModel.Part.clients)
            Text(L("Slow Commands")).tag(KeyServerModel.Part.slow)
        }
        .labelsHidden()
    }

    private var refreshControls: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            let rhythm = model.interval == .off ? L("Refresh: off") : model.interval.title
            Menu {
                Picker(L("Refresh"), selection: $model.interval) {
                    ForEach(KeyServerModel.intervals, id: \.self) { Text($0.title) }
                }
                .pickerStyle(.inline)
            } label: {
                Text(rhythm)
            }
            .controlSize(.small)
            .help(L("How often the figures on screen are read again."))
            .accessibilityLabel(L("Refresh"))
            .accessibilityValue(rhythm)
            Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help(L("Reload"))
                .accessibilityLabel(L("Reload"))
        }
        .fixedSize()
    }

    @ViewBuilder
    private var content: some View {
        if model.readAt == nil, model.problem == nil {
            ProgressView()
        } else {
            switch model.part {
            case .overview: overview
            case .clients: clients
            case .slow: slowCommands
            }
        }
    }

    @ViewBuilder
    private func refusal(of commands: String...) -> some View {
        ForEach(commands.filter { model.refusals[$0] != nil }, id: \.self) { command in
            KeyValueNotice(text: L("The server refused \(command): \(model.refusals[command] ?? "")"))
        }
    }

    // MARK: Overview

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
                refusal(of: "INFO")
                if let reading = model.reading {
                    if reading.isClusterNode {
                        Text(L("One node of a cluster, on port \(reading.values["tcp_port"] ?? "?"). The figures are of this node alone."))
                            .font(.caption).foregroundStyle(.secondary)
                        if let id = model.nodeID {
                            Text(L("Node ID: \(id)")).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: BerryTheme.Space.md, alignment: .topLeading)], alignment: .leading, spacing: BerryTheme.Space.md) {
                        ForEach(KeyServerFigure.all(of: reading, rates: model.rates)) { figure in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(figure.name).font(.caption).foregroundStyle(.secondary)
                                Text(figure.value).font(.title3).monospacedDigit().textSelection(.enabled)
                                if let detail = figure.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    if model.rates == nil {
                        Text(L("How much happens per second is known from the second reading on."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    databases(reading.databases)
                }
            }
            .padding(BerryTheme.Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func databases(_ databases: [KeyServerReading.Database]) -> some View {
        if !databases.isEmpty {
            Text(L("Keys per database")).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: BerryTheme.Space.xl) {
                ForEach(databases) { database in
                    GridRow {
                        Text(verbatim: database.name)
                        Text(L("\(database.keys.formatted()) keys")).monospacedDigit()
                        if let expiring = database.expiring {
                            Text(L("\(expiring.formatted()) of them expire")).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: Clients

    private var clients: some View {
        VStack(spacing: 0) {
            refusal(of: "CLIENT LIST")
            Table(model.clients.sorted(using: clientOrder), sortOrder: $clientOrder) {
                TableColumn(L("Name"), value: \.name)
                TableColumn(L("Address"), value: \.address)
                TableColumn(L("User"), value: \.user)
                TableColumn(L("Last Command"), value: \.command)
                TableColumn(L("Idle"), value: \.idle) { Text(KeyServerFigure.time(Double($0.idle)) ?? "—").monospacedDigit() }
                TableColumn(L("Memory"), value: \.memory) {
                    Text($0.memory > 0 ? $0.memory.formatted(.byteCount(style: .memory)) : "—").monospacedDigit()
                }
            }
        }
    }

    // MARK: Slow commands

    private var slowCommands: some View {
        VStack(spacing: 0) {
            refusal(of: "SLOWLOG GET", "CONFIG GET", "SLOWLOG RESET")
            HStack {
                if let threshold = model.slowThreshold {
                    Text(threshold < 0 ? L("The server records no slow commands.")
                        : L("Recorded from \(KeyServerFigure.milliseconds(threshold)) on."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                KeyValueWriteButton(L("Clear List…")) { await model.clearSlowCommands() }
                    .buttonStyle(.compact)
                    .disabled(model.slowCommands.isEmpty)
            }
            .padding(BerryTheme.Space.sm)
            Divider()
            Table(model.slowCommands.sorted(using: slowOrder), sortOrder: $slowOrder) {
                TableColumn(L("When"), value: \.at) { Text($0.at.formatted(date: .abbreviated, time: .standard)).monospacedDigit() }
                    .width(min: 60, ideal: 170)
                TableColumn(L("Duration"), value: \.microseconds) { Text(KeyServerFigure.milliseconds($0.microseconds)).monospacedDigit() }
                    .width(min: 60, ideal: 80)
                TableColumn(L("Client"), value: \.client)
                    .width(min: 60, ideal: 90)
                TableColumn(L("Command"), value: \.command) { slow in
                    HStack {
                        Text(verbatim: slow.command).font(.system(.body, design: .monospaced)).lineLimit(1).help(slow.command)
                        Spacer(minLength: 0)
                        if let key = slow.key {
                            Button { onOpenKey(key) } label: { Image(systemName: "arrow.right.circle") }
                                .buttonStyle(.borderless)
                                .help(L("Open this key in the database of the key list. The server does not say which one the command ran on."))
                                .accessibilityLabel(L("Open this key"))
                        }
                    }
                }
            }
        }
    }
}

/// One figure of the overview. One that the server does not report is not in
/// the list.
struct KeyServerFigure: Identifiable, Equatable {
    let name: String
    let value: String
    var detail: String?
    var id: String { name }

    static func all(of reading: KeyServerReading, rates: KeyServerReading.Rates?) -> [KeyServerFigure] {
        var figures: [KeyServerFigure] = []
        func add(_ name: String, _ value: String?, _ detail: String? = nil) {
            if let value { figures.append(KeyServerFigure(name: name, value: value, detail: detail)) }
        }
        func size(_ bytes: Double) -> String? { Int(wholePartOf: bytes)?.formatted(.byteCount(style: .memory)) }
        func count(_ name: String) -> String? { reading.number(name).flatMap { Int(wholePartOf: $0)?.formatted() } }

        add(L("Version"), reading.version)
        add(L("Running for"), reading.number("uptime_in_seconds").flatMap(time))
        if let role = reading.values["role"] {
            if role == "slave" {
                let source = [reading.values["master_host"], reading.values["master_port"]].compactMap { $0 }.joined(separator: ":")
                let isUp = reading.values["master_link_status"] == "up"
                add(L("Role"), L("Replica"), isUp ? L("of \(source), connected") : L("of \(source), not connected"))
            } else {
                add(L("Role"), L("Primary"), count("connected_slaves").map { L("\($0) replicas") })
            }
        }
        if let used = reading.number("used_memory") {
            let limit = reading.number("maxmemory")
            let share = limit.flatMap { $0 > 0 ? (used / $0).formatted(.percent.precision(.fractionLength(0))) : nil }
            let detail = share.flatMap { part in limit.flatMap(size).map { L("\(part) of \($0)") } } ?? (limit == 0 ? L("no limit") : nil)
            add(L("Memory"), size(used), detail)
        }
        add(L("When memory is full"), reading.values["maxmemory_policy"])
        add(L("Connected clients"), count("connected_clients"), count("maxclients").map { L("of \($0) at most") })

        // A rate needs two readings.
        func rate(_ value: Double?) -> String? {
            value.map { L("\($0.formatted(.number.precision(.fractionLength(0...1)))) per second") }
        }
        if let rates {
            add(L("Commands"), rate(rates.commands))
            if let hits = rates.hits {
                add(L("Hit rate"), hits.formatted(.percent.precision(.fractionLength(0...1))), L("since the last reading"))
            } else if reading.number("keyspace_hits") != nil {
                add(L("Hit rate"), "—", L("no key was asked for since the last reading"))
            }
            add(L("Evicted keys"), rate(rates.evicted), count("evicted_keys").map { L("\($0) in all") })
            add(L("Expired keys"), rate(rates.expired), count("expired_keys").map { L("\($0) in all") })
        }
        return figures
    }

    static func time(_ seconds: Double) -> String? {
        Duration(serverSeconds: seconds)?.formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }

    static func milliseconds(_ microseconds: Int) -> String {
        L("\((Double(microseconds) / 1000).formatted(.number.precision(.significantDigits(1...4)))) ms")
    }
}
