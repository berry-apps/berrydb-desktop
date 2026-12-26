import BerryCore
import Foundation

/// What the stages of MongoDB do, in the words of documents.
enum MongoStageText {
    /// Nil for a step of another server.
    static func action(of step: PlanStep, _ text: PlanSummaryText.Lookup) -> String? {
        if let shard = step.shardName { return text("On the shard \(shard)") }
        if let list = step.facetName { return text("Makes the list \(list)") }
        guard step.value("stage") != nil || step.nativeName.hasPrefix("$") else { return nil }
        var index: String?
        if case .named(let name, _) = step.object?.index { index = name }
        switch step.operation {
        case .fullScan:
            return step.mayStopEarly ? text("Reads document by document, without an index") : text("Reads every document")
        case .indexSeek: return index.map { text("Finds documents by index \($0)") } ?? text("Finds documents by index")
        case .fullIndexScan:
            guard let index else { return text("Finds documents by index") }
            return step.mayStopEarly ? text("Reads in the order of index \(index)") : text("Reads every entry of index \(index)")
        case .notedRows: return text("Fetches the documents")
        case .sort: return step.nativeName == "SORT_MERGE" ? text("Merges sorted results") : text("Sorts the documents")
        case .aggregate: return step.nativeName == "COUNT" ? text("Counts the documents") : text("Groups the documents")
        case .limit: return text("Stops after enough documents")
        case .nestedLoop: return text("Looks up documents of another collection")
        case .gather: return text("Takes the results of the shards")
        case .settled: return step.nativeName == "EOF" ? text("Has nothing to read") : text("Takes the count the server keeps")
        case .modify: return text("Writes to a collection")
        case .append: return text("Adds the documents of another collection")
        case .group: return group(step.nativeName, text)
        default: return nil
        }
    }

    private static func group(_ native: String, _ text: PlanSummaryText.Lookup) -> String {
        switch native {
        case "OR": text("Combines the searches")
        case "AND_HASH", "AND_SORTED": text("Keeps the documents in common")
        case "SUBPLAN": text("Plans each part of $or by itself")
        case "CACHED_PLAN": text("Uses a plan again")
        case "MULTI_PLAN": text("Tries several plans")
        case "SHARDING_FILTER": text("Leaves out documents of other shards")
        case "SKIP", "$skip": text("Skips the first documents")
        case "$match", "MATCH", "TEXT_MATCH", "TEXT_OR": text("Keeps the documents that match")
        case "$unwind", "UNWIND": text("Turns lists into documents")
        case "UNPACK_TS_BUCKET", "$_internalUnpackBucket": text("Unpacks the time series")
        case "$facet": text("Makes several lists from the same documents")
        case "$internalFacetTeeConsumer": text("Takes the documents of $facet")
        default: text("Picks and works out fields")
        }
    }

    // MARK: The summary

    static func headline(_ reads: PlanSummary.DocumentReads, _ text: PlanSummaryText.Lookup) -> String {
        let whole = reads.whole.joined(separator: ", "), searched = reads.searched.joined(separator: ", ")
        if !whole.isEmpty {
            return reads.mayStopEarly
                ? text("Reads documents of \(whole) one by one, without an index.") : text("Reads every document of \(whole).")
        }
        if let index = reads.wholeIndex { return text("Goes through all of index \(index) of \(searched).") }
        if searched.isEmpty {
            if let step = reads.unknownStep { return text("This plan has a step BerryDB does not know: \(step)") }
            return text("This plan reads no collection.")
        }
        return reads.indexes.isEmpty
            ? text("Finds documents of \(searched) by index.")
            : text("Finds documents of \(searched) by index \(reads.indexes.joined(separator: ", ")).")
    }

    static func notes(_ reads: PlanSummary.DocumentReads, _ text: PlanSummaryText.Lookup) -> [String] {
        var notes: [String] = []
        if let measured = reads.measured {
            if let time = measured.time {
                // The server counts whole milliseconds.
                let shown = time < 1 ? "<" + PlanNumberText.time(1) : PlanNumberText.time(time)
                notes.append(text("Took \(shown)."))
            }
            let documents = PlanNumberText.count(measured.documents), keys = PlanNumberText.count(measured.keys)
            if let returned = measured.returned {
                let count = PlanNumberText.count(returned)
                notes.append(text("Examined \(documents) documents and \(keys) index keys to return \(count)."))
            } else {
                notes.append(text("Examined \(documents) documents and \(keys) index keys."))
            }
        }
        if !reads.unclear.isEmpty {
            notes.append(text("This plan does not say how documents of \(reads.unclear.joined(separator: ", ")) are found."))
        }
        return notes
    }
}
