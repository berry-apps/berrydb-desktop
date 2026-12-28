import BerryGraph
import BerryStore
import Foundation

/// What the screen knows of the sides that are no server: how far back the
/// history of each connection goes, its named points, and why a file could not
/// be opened.
@MainActor @Observable
final class SchemaSideSources {
    typealias Span = @MainActor (UUID) async -> RecordedSchemaSpan?
    typealias Points = @MainActor (UUID) -> SchemaPointsModel.Work

    /// Of the connections that were asked about. Nil where nothing is
    /// recorded.
    private(set) var spans: [UUID: RecordedSchemaSpan?] = [:]
    /// The latest first.
    private(set) var points: [UUID: [SchemaPoint]] = [:]
    var fileFailures: [SchemaComparison.Side: String] = [:]
    let saver: SchemaFileSaver
    /// What a file took the place of, to go back to.
    @ObservationIgnored var replaced: [SchemaComparison.Side: SchemaCompareModel.Choice] = [:]

    @ObservationIgnored private let span: Span
    /// The named points of a connection, to read and to manage them.
    @ObservationIgnored let pointsWork: Points

    init(
        span: @escaping Span = { _ in nil }, points: @escaping Points = { _ in SchemaPointsModel.Work() },
        saver: SchemaFileSaver = SchemaFileSaver()
    ) {
        self.span = span
        pointsWork = points
        self.saver = saver
    }

    func loadSpan(of id: UUID?) async {
        guard let id else { return }
        let found = await span(id)
        spans[id] = .some(found)
    }

    func loadPoints(of id: UUID?) async {
        // What was read before stays when a reading fails or is cancelled.
        guard let id, let found = try? await pointsWork(id).load() else { return }
        points[id] = found
    }
}

extension SchemaCompareModel.Side {
    /// The connection that a change of this side can be written to. Nil for a
    /// past state, a named point and a file: what is found there is not what the server
    /// has now, so nothing made from it may run there.
    var writable: ConnectionProfile? {
        guard case .now = origin else { return nil }
        return profile
    }

    func read(at date: Date) -> Self {
        var side = self
        side.readAt = date
        return side
    }
}

extension SchemaCompareModel.Outcome {
    /// Where the differences could be written to, or nil. Ask this and not
    /// `target.profile`.
    var writableTarget: ConnectionProfile? { target.writable }

    /// With the time whose schema it is.
    func datedName(_ side: SchemaComparison.Side) -> String {
        let one = side == .source ? source : target
        let snapshot = side == .source ? snapshots.source : snapshots.target
        return SchemaCompareText.dated(fullName(side), one.origin, snapshot.readAt)
    }
}

extension SchemaCompareModel {
    /// Takes a choice for one side. A target of another engine than the
    /// source cannot stay.
    func put(_ choice: Choice, on side: SchemaComparison.Side) {
        sources.fileFailures[side] = nil
        guard side == .source else {
            target = choice
            return
        }
        source = choice
        if let one = engine(of: source), let other = engine(of: target), one.family != other.family { target = Choice() }
    }

    /// The present state, or the one of a date.
    func setDate(_ date: Date?, for side: SchemaComparison.Side) {
        var choice = self.choice(side)
        // The connection of a file is not known, so the one before it returns
        // if it still fits the other side.
        if choice.origin.file != nil {
            choice = sources.replaced[side] ?? Choice()
            let other = engine(of: self.choice(side == .source ? .target : .source))
            if let own = engine(of: choice), let other, own.family != other.family { choice = Choice() }
        }
        choice.origin = date.map { .recorded(at: $0) } ?? .now
        put(choice, on: side)
    }

    /// A named point of the connection that is chosen.
    func setPoint(_ point: SchemaPoint, for side: SchemaComparison.Side) {
        var choice = self.choice(side)
        choice.origin = .point(point)
        if let schema = choice.schema, point.coverage?.schemas.contains(schema) == false { choice.schema = nil }
        put(choice, on: side)
    }

    /// Reads the named points of a connection. One that is chosen can have been
    /// given another name since.
    func loadPoints(of id: UUID?) async {
        await sources.loadPoints(of: id)
        guard let id, !isRunning else { return }
        for side in SchemaComparison.Side.allCases {
            guard let chosen = choice(side).origin.point, chosen.profileID == id,
                  let known = sources.points[id]?.first(where: { $0.id == chosen.id }), known != chosen
            else { continue }
            setPoint(known, for: side)
        }
    }

    func open(_ url: URL, as side: SchemaComparison.Side) async {
        do {
            let file = try await SchemaSideFile.open(url)
            guard !isRunning else { return }
            if choice(side).origin.file == nil { sources.replaced[side] = choice(side) }
            put(Choice(origin: .file(copy: file)), on: side)
        } catch {
            sources.fileFailures[side] = SchemaCompareText.reason(error)
        }
    }

    /// A side to read, or nil while it is not chosen.
    func side(of choice: Choice) -> Side? {
        if let file = choice.origin.file { return Side(profile: nil, schema: choice.schema, label: file.name, origin: choice.origin) }
        guard let profile = self.profile(choice.profileID) else { return nil }
        return Side(profile: profile, schema: choice.schema, label: label(of: profile), origin: choice.origin)
    }

    /// As far as it is known before a server is asked.
    func engine(of choice: Choice) -> SchemaSnapshot.Engine? {
        if let file = choice.origin.file { return file.snapshot.engine }
        return profile(choice.profileID)?.driver.flatMap { SchemaSnapshot.Engine(driver: $0) }
    }

    func schemas(on side: SchemaComparison.Side) -> [String] {
        let choice = self.choice(side)
        return choice.origin.file?.snapshot.schemas ?? choice.origin.point?.coverage?.schemas ?? schemas(of: choice.profileID)
    }

    /// A saved comparison names two connections, and a file has none.
    var hasFile: Bool { source.origin.file != nil || target.origin.file != nil }

    /// A saved comparison is also opened by versions of the app that know no
    /// named points and would take the present schema instead.
    var hasPoint: Bool { source.origin.point != nil || target.origin.point != nil }
}
