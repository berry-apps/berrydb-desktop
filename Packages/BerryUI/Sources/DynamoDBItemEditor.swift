import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// One item as DynamoDB JSON, which keeps the type of every value, for
/// writing it back, for deleting it, or for a new one.
@MainActor
@Observable
final class DynamoDBItemEditor: Identifiable {
    /// The row an item was opened from.
    struct Place: Equatable {
        let row: Int
        let result: UUID
    }

    enum Change: Equatable {
        case written(DynamoDBItem)
        case deleted
    }

    enum Problem: Equatable {
        case text(DynamoDBRequestProblem)
        case change(DynamoDBChangeProblem)
        case unchanged
        /// The item was deleted, or never had this key.
        case gone
        /// The condition did not hold, so nothing was written.
        case conflict
        /// There is an item with the key of the new one.
        case keyTaken
        case notApproved
        case server(String)
    }

    let id = UUID()
    let keys: DynamoDBKeySchema
    /// Nil for a new item.
    let place: Place?
    var text: String { didSet { if text != oldValue { size = nil } } }
    /// The item as it was last read. A write is compared with it.
    private(set) var original: DynamoDBItem?
    /// Whether `original` is the whole item and not only what the row held. A
    /// deletion compared with less could take attributes nobody saw.
    private(set) var isWhole = false
    private(set) var isBusy = false
    /// While the item is read, which replaces the text, and before the first
    /// time.
    private(set) var isReading: Bool
    private(set) var problem: Problem?
    /// An estimate of what the server counts, nil until `measure` ran.
    private(set) var size: Int?

    @ObservationIgnored private var initialText: String
    @ObservationIgnored private var task: Task<Change?, Never>?
    @ObservationIgnored private let presenter: @MainActor () -> (any WritePrompter)?

    init(
        _ item: DynamoDBItem, place: Place, keys: DynamoDBKeySchema,
        presenter: @escaping @MainActor () -> (any WritePrompter)?
    ) {
        let shown = DynamoDBJSON.text(of: item, first: keys.keyAttributeNames(index: nil))
        original = item
        self.place = place
        self.keys = keys
        self.presenter = presenter
        text = shown
        initialText = shown
        isReading = true
    }

    init(newItemOf keys: DynamoDBKeySchema, presenter: @escaping @MainActor () -> (any WritePrompter)?) {
        var item: DynamoDBItem = [:]
        for attribute in [keys.partitionKey] + (keys.sortKey.map { [$0] } ?? []) {
            let empty: DynamoDBAttributeValue = switch attribute.type {
            case .string: .string("")
            case .number: .number("")
            case .binary: .binary(Data())
            }
            item[attribute.name] = empty
        }
        let shown = DynamoDBJSON.text(of: item, first: keys.keyAttributeNames(index: nil))
        original = nil
        place = nil
        self.keys = keys
        self.presenter = presenter
        text = shown
        initialText = shown
        isReading = false
    }

    var isNew: Bool { place == nil }
    var isDirty: Bool { text != initialText }

    /// Reads the whole item as it is now. The row can come from an index that
    /// holds a part of it, or be older than the last write. Replaces the text.
    func reread(on session: Session) async {
        guard let original, !isBusy else { return }
        isReading = true
        defer { isReading = false }
        _ = await work {
            let request = try DynamoDBItemChange.reread(original, keys: self.keys)
            let response = try await DynamoDBItemGate.send(request, on: session)
            guard let item = response.items.first else {
                self.problem = .gone
                return nil
            }
            self.original = item
            self.isWhole = true
            self.text = DynamoDBJSON.text(of: item, first: self.keys.keyAttributeNames(index: nil))
            self.initialText = self.text
            return nil
        }
    }

    /// Writes the item, and returns what became of it. Nil when nothing was
    /// written; `problem` says why.
    func save(on session: Session) async -> Change? {
        guard !isBusy else { return nil }
        return await work {
            let edited = try DynamoDBJSON.item(text: self.text)
            let request: DynamoDBItemRequest
            if let original = self.original {
                guard let update = try DynamoDBItemChange.update(from: original, to: edited, keys: self.keys) else {
                    self.problem = .unchanged
                    return nil
                }
                request = update
            } else {
                request = try DynamoDBItemChange.insert(edited, keys: self.keys)
            }
            return try await self.write(request, on: session) ? .written(edited) : nil
        }
    }

    func delete(on session: Session) async -> Change? {
        guard let original, isWhole, !isBusy else { return nil }
        return await work {
            let request = try DynamoDBItemChange.delete(original, keys: self.keys)
            return try await self.write(request, on: session) ? .deleted : nil
        }
    }

    /// Ends a read in flight. A write that was sent runs to its end.
    func cancel() { task?.cancel() }

    /// Works out the size of what is typed, away from the main thread: an item
    /// can have 400 KB.
    func measure() async {
        let measured = text
        let bytes = await Task.detached { (try? DynamoDBJSON.item(text: measured))?.approximateBytes }.value
        if measured == text { size = bytes }
    }

    private func write(_ request: DynamoDBItemRequest, on session: Session) async throws -> Bool {
        let authorization = await DynamoDBItemGate.authorize([request], on: session, presenter: presenter())
        guard let authorization else {
            problem = .notApproved
            return false
        }
        _ = try await DynamoDBItemGate.send(request, on: session, authorization: authorization)
        return true
    }

    /// Runs `body` as the task that `cancel` ends, and keeps why it failed.
    private func work(_ body: @escaping @MainActor () async throws -> Change?) async -> Change? {
        isBusy = true
        problem = nil
        let running = Task { () -> Change? in
            do {
                return try await body()
            } catch {
                if !Task.isCancelled { self.problem = self.reason(for: error) }
                return nil
            }
        }
        task = running
        let change = await running.value
        isBusy = false
        return change
    }

    private func reason(for error: any Error) -> Problem {
        if let error = error as? DynamoDBRequestProblem { return .text(error) }
        if let error = error as? DynamoDBChangeProblem { return .change(error) }
        let failure = QueryFailure(error)
        // https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Programming.Errors.html#Programming.Errors.MessagesAndCodes
        guard failure.code == "ConditionalCheckFailedException" else { return .server(failure.message) }
        return isNew ? .keyTaken : .conflict
    }
}
