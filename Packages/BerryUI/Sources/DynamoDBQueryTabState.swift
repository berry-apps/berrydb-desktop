import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// One tab that sends requests to the item API of DynamoDB. A request is
/// typed in a form or as JSON, and one Run or one more page is one request.
@MainActor
@Observable
public final class DynamoDBQueryTabState: Identifiable {
    enum Mode: Hashable { case form, json }

    /// What the pages shown add up to.
    struct Totals: Equatable {
        var items = 0
        /// How many items were read, before the filter.
        var read: Int?
        var units: Double?

        mutating func add(_ response: DynamoDBItemResponse) {
            items += response.count ?? response.items.count
            if let scanned = response.scannedCount { read = (read ?? 0) + scanned }
            if let used = response.capacityUnits { units = (units ?? 0) + used }
        }
    }

    /// What became of the last request, where it is no result and no error.
    enum Outcome: Equatable {
        case stopped
        /// A write that was stopped before it was sent.
        case notSent
        case notApproved
        case written(DynamoDBOperation)
    }

    public let id = UUID()
    var mode: Mode
    var form: DynamoDBReadForm { didSet { if form != oldValue { dropAnswer() } } }
    var json: String { didSet { if json != oldValue { dropAnswer() } } }
    var pendingFocus = false

    /// By table, read once. A JSON request can name another than the form.
    private(set) var details: [String: DynamoDBTableDetails] = [:]
    private(set) var detailsErrors: [String: String] = [:]
    private(set) var tableBeingRead: String?

    /// A Scan that waits for the word to start: it is billed for every item
    /// it reads, whatever its filter leaves.
    private(set) var pendingScan: DynamoDBItemRequest?
    /// Why the form or the JSON is no request, and nothing was sent.
    private(set) var problem: DynamoDBReadForm.Problem?
    /// Whether the JSON has something the form has no field for.
    private(set) var staysJSON = false

    private(set) var isRunning = false
    /// What the items came from. Its next page is asked for with this text,
    /// not with what was typed since.
    private(set) var ran: DynamoDBItemRequest?
    /// Another one for each result, for what is open on a row of it.
    private(set) var resultID = UUID()
    /// In the order of the rows of `buffer`, with the types the grid leaves
    /// out.
    private(set) var items: [DynamoDBItem] = []
    let buffer = ResultBuffer()
    private(set) var nextKey: DynamoDBItem?
    private(set) var totals = Totals()
    private(set) var outcome: Outcome?
    private(set) var failure: QueryFailure?
    /// Why the next page did not come. The rows stay.
    private(set) var pageError: String?

    /// The item that is open in a sheet.
    var editor: DynamoDBItemEditor?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let presenter: @MainActor () -> (any WritePrompter)?
    /// The JSON the tab was opened with or that the form was turned into.
    @ObservationIgnored private var untypedJSON: String
    /// The start JSON mode was given because the form was no request yet.
    @ObservationIgnored private var givenStart: String?
    /// The text of the last request that was sent, which the history has.
    @ObservationIgnored private var sentJSON: String?

    /// - Parameter presenter: who is asked about a write.
    init(
        table: String = "", json: String? = nil,
        presenter: @escaping @MainActor () -> (any WritePrompter)? = { QueryService.writePrompter }
    ) {
        mode = json == nil ? .form : .json
        form = DynamoDBReadForm(table: table)
        self.json = json ?? ""
        untypedJSON = json ?? ""
        self.presenter = presenter
    }

    var title: String { form.table.isEmpty ? L("Query Items") : L("\(form.table) – Items") }

    /// Whether closing the tab loses JSON that was typed and never sent. What
    /// was sent is in the history.
    var hasUnsentText: Bool {
        guard mode == .json, !json.allSatisfy(\.isWhitespace) else { return false }
        return json != untypedJSON && json != sentJSON
    }

    // MARK: - The request

    func chooseTable(_ table: String) {
        guard table != form.table else { return }
        let old = form
        form = DynamoDBReadForm(table: table)
        form.isScan = old.isScan
        form.limitText = old.limitText
    }

    /// The keys of another index are other attributes.
    func chooseIndex(_ index: String?) {
        guard index != form.index else { return }
        form.index = index
        form.partitionText = ""
        form.sortComparison = nil
        form.sortText = ""
        form.sortUpperText = ""
    }

    /// What was said about a request that is no longer the one typed. A Scan
    /// that waits would read what neither its notice nor the fields say.
    private func dropAnswer() {
        pendingScan = nil
        problem = nil
    }

    /// Carries what was typed over to the other mode. JSON that the form can
    /// not show in full stays JSON.
    func choose(_ next: Mode) {
        guard next != mode else { return }
        problem = nil
        pendingScan = nil
        staysJSON = false
        switch next {
        case .json:
            let filled = (try? formRequest())?.text
            json = filled ?? Self.startOfQuery(table: form.table, index: form.index, keys: details[form.table]?.keys)
            givenStart = filled == nil ? json : nil
            untypedJSON = json
            mode = .json
        case .form:
            guard !json.allSatisfy(\.isWhitespace), json != givenStart else {
                mode = .form
                return
            }
            guard let request = try? DynamoDBItemRequest(text: json), let read = DynamoDBRead(request),
                  let filled = DynamoDBReadForm(read, keys: details[request.table]?.keys)
            else {
                staysJSON = true
                return
            }
            form = filled
            mode = .form
        }
    }

    /// What JSON mode starts with when the form is not filled in. With `keys`
    /// only the value of the partition key is missing.
    static func startOfQuery(table: String, index: String?, keys: DynamoDBKeySchema?) -> String {
        var condition = ""
        var names: [String: Any] = [:]
        var values: [String: Any] = [:]
        if let keys, let queried = DynamoDBReadForm.queryKeys(of: keys, index: index) {
            condition = "#pk = :pk"
            names["#pk"] = queried.partition.name
            values[":pk"] = [queried.partition.type.rawValue: ""]
        }
        var body: [String: Any] = [
            "TableName": table, "KeyConditionExpression": condition, "ExpressionAttributeNames": names,
            "ExpressionAttributeValues": values, "Limit": DynamoDBReadForm.defaultLimit, "ReturnConsumedCapacity": "TOTAL",
        ]
        if let index { body["IndexName"] = index }
        return DynamoDBItemRequest.text(of: .query, body: body)
    }

    private func formRequest() throws(DynamoDBReadForm.Problem) -> DynamoDBItemRequest {
        try form.request(details: details[form.table])
    }

    private func request() throws(DynamoDBReadForm.Problem) -> DynamoDBItemRequest {
        guard mode == .json else { return try formRequest() }
        do throws(DynamoDBRequestProblem) {
            return try DynamoDBItemRequest(text: json)
        } catch {
            throw .request(error)
        }
    }

    /// Reads the keys, the indexes and the size of `table` unless they are
    /// here.
    func loadDetails(of table: String, on session: Session) async {
        guard !table.isEmpty, details[table] == nil else { return }
        tableBeingRead = table
        detailsErrors[table] = nil
        defer { if tableBeingRead == table { tableBeingRead = nil } }
        do {
            details[table] = try await DynamoDBItemGate.tableDetails(of: table, on: session)
            if problem == .keysUnknown { problem = nil }
        } catch {
            guard !Task.isCancelled else { return }
            detailsErrors[table] = QueryFailure(error).message
        }
    }

    // MARK: - Running

    /// Sends what is typed. A Scan waits for `startScan` first, also one
    /// typed as JSON.
    func run(on session: Session) {
        guard !isRunning else { return }
        problem = nil
        pendingScan = nil
        staysJSON = false
        let next: DynamoDBItemRequest
        do throws(DynamoDBReadForm.Problem) {
            next = try request()
        } catch {
            problem = error
            return
        }
        guard next.operation == .scan else { return start(next, on: session) }
        pendingScan = next
    }

    func startScan(on session: Session) {
        guard let scan = pendingScan, !isRunning else { return }
        pendingScan = nil
        start(scan, on: session)
    }

    func dismissScan() { pendingScan = nil }

    /// The table whose keys could not be read and are missing for what is
    /// shown: the form, or the items a JSON request found.
    var tableWithoutKeys: String? {
        let table: String? = mode == .form ? form.table : ran?.table
        return table.flatMap { detailsErrors[$0] == nil ? nil : $0 }
    }

    var canLoadMore: Bool { nextKey != nil && ran != nil && !isRunning }

    /// Whether the filters left nothing of what was read so far, which is not
    /// the end of the table.
    var hasOnlyMisses: Bool { canLoadMore && totals.items == 0 }

    /// Reads one page from where the last one stopped.
    func loadMore(on session: Session) {
        guard !isRunning, let ran, let nextKey, let next = try? ran.resumed(at: nextKey) else { return }
        isRunning = true
        pageError = nil
        outcome = nil
        task = Task { await self.readPage(next, on: session) }
    }

    /// Ends the request in flight. A write that was sent runs to its end, and
    /// one that is still being asked about is not sent.
    func cancel() {
        pendingScan = nil
        task?.cancel()
    }

    /// Ends all that runs, with what the open item does.
    func close() {
        cancel()
        editor?.cancel()
    }

    /// For tests: until the request has ended.
    func waitUntilFinished() async { await task?.value }

    private func start(_ request: DynamoDBItemRequest, on session: Session) {
        isRunning = true
        if mode == .json { sentJSON = json }
        ran = nil
        resultID = UUID()
        items = []
        nextKey = nil
        totals = Totals()
        outcome = nil
        failure = nil
        pageError = nil
        task = Task { await self.send(request, on: session) }
    }

    private func send(_ request: DynamoDBItemRequest, on session: Session) async {
        defer { isRunning = false }
        do {
            var authorization: WriteAuthorization?
            if request.operation.writes {
                authorization = await DynamoDBItemGate.authorize([request], on: session, presenter: presenter())
                guard authorization != nil else {
                    sentJSON = nil
                    outcome = .notApproved
                    return
                }
            }
            let response = try await DynamoDBItemGate.send(request, on: session, authorization: authorization)
            ran = request
            if request.operation.writes { outcome = .written(request.operation) }
            await show(response, of: request, isFirst: true)
        } catch {
            let wasStopped: Bool = switch error {
            case is CancellationError, DriverError.cancelled: true
            // A write that was sent runs on after Stop, so why it failed counts.
            default: Task.isCancelled && !request.operation.writes
            }
            if wasStopped {
                if request.operation.writes { sentJSON = nil }
                outcome = request.operation.writes ? .notSent : .stopped
            } else {
                failure = QueryFailure(error)
            }
        }
    }

    private func readPage(_ request: DynamoDBItemRequest, on session: Session) async {
        defer { isRunning = false }
        do {
            let response = try await DynamoDBItemGate.send(request, on: session)
            await show(response, of: request, isFirst: false)
        } catch {
            if Task.isCancelled { outcome = .stopped } else { pageError = QueryFailure(error).message }
        }
    }

    // MARK: - The rows

    private func show(_ response: DynamoDBItemResponse, of request: DynamoDBItemRequest, isFirst: Bool) async {
        items += response.items
        totals.add(response)
        nextKey = response.lastEvaluatedKey
        var names = buffer.columns.map(\.name)
        if isFirst {
            names = details[request.table]?.keys.keyAttributeNames(index: request.index) ?? []
            if !response.items.isEmpty {
                names = names.filter { name in response.items.contains { $0[name] != nil } }
            }
        }
        names = Self.columns(names, with: response.items)
        let rows = isFirst ? [] : Self.widened(buffer.rows, to: names.count)
        await fill(names, rows + response.items.map { Self.row(of: $0, names) }, startsAnew: isFirst)
    }

    /// Shows an item as it was written, in the row it was opened from.
    func replaceItem(at row: Int, of result: UUID, with item: DynamoDBItem) async {
        guard result == resultID, items.indices.contains(row), row < buffer.rowCount, !isRunning else { return }
        items[row] = item
        let names = Self.columns(buffer.columns.map(\.name), with: [item])
        var rows = Self.widened(buffer.rows, to: names.count)
        rows[row] = Self.row(of: item, names)
        await fill(names, rows, startsAnew: false)
    }

    func removeItem(at row: Int, of result: UUID) {
        guard result == resultID, items.indices.contains(row), row < buffer.rowCount, !isRunning else { return }
        items.remove(at: row)
        buffer.merge(changed: [:], removed: [row], added: [])
    }

    /// `names`, and after them the attributes only `items` have, so that the
    /// columns of an earlier page keep their places.
    private static func columns(_ names: [String], with items: [DynamoDBItem]) -> [String] {
        var added: Set<String> = []
        for item in items { added.formUnion(item.keys) }
        return names + added.subtracting(names).sorted()
    }

    private static func row(of item: DynamoDBItem, _ names: [String]) -> [BerryValue] {
        names.map { item[$0]?.gridValue ?? .null }
    }

    private static func widened(_ rows: [[BerryValue]], to width: Int) -> [[BerryValue]] {
        guard let first = rows.first, first.count < width else { return rows }
        let missing = [BerryValue](repeating: .null, count: width - first.count)
        return rows.map { $0 + missing }
    }

    /// Columns and rows change in one step. Rows of another width than the
    /// columns would crash the grid.
    private func fill(_ names: [String], _ rows: [[BerryValue]], startsAnew: Bool) async {
        let stream = AsyncThrowingStream<ResultEvent, any Error> { continuation in
            continuation.yield(.columns(names.map { ColumnMeta(name: $0, declaredType: "") }))
            continuation.yield(.rows(rows))
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
            continuation.finish()
        }
        if startsAnew { buffer.consume(stream) } else { buffer.refresh(stream) {} }
        await buffer.waitUntilFinished()
    }

    // MARK: - Items

    /// The table of the row, whose keys are needed to write it. Nil for a
    /// write's answer and until the keys are read.
    var canOpenItems: Bool {
        guard let ran, !ran.operation.writes, !isRunning else { return false }
        return details[ran.table] != nil
    }

    func openItem(at row: Int) {
        guard canOpenItems, items.indices.contains(row), let ran, let keys = details[ran.table]?.keys else { return }
        editor = DynamoDBItemEditor(items[row], place: .init(row: row, result: resultID), keys: keys, presenter: presenter)
    }

    var canAddItems: Bool { details[form.table] != nil }

    func newItem() {
        guard let keys = details[form.table]?.keys else { return }
        editor = DynamoDBItemEditor(newItemOf: keys, presenter: presenter)
    }

    /// Shows in the grid what the sheet did.
    func finishEditing(_ editor: DynamoDBItemEditor, _ change: DynamoDBItemEditor.Change) async {
        if self.editor === editor { self.editor = nil }
        guard let place = editor.place else {
            outcome = .written(.putItem)
            return
        }
        switch change {
        case .written(let item):
            await replaceItem(at: place.row, of: place.result, with: item)
            outcome = .written(.updateItem)
        case .deleted:
            removeItem(at: place.row, of: place.result)
            outcome = .written(.deleteItem)
        }
    }
}
