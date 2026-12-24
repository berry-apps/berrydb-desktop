import BerryDriverKit
import Foundation

@testable import BerryCore

/// The plans of a server for the statements of `SQLServerPlanWorkload`, each
/// with the rows it took from every table when it ran the statement. A file
/// holds the server's version, then the documents, each behind a line with
/// the name of the statement and those numbers. Written by
/// `SQLServerPlanServerTests` and never by hand.
struct SQLServerPlanFixture: Sendable {
    struct Answer: Sendable {
        var document: String
        var rowsRead: [String: Int]

        /// `nil` when it was not read.
        var graph: PlanGraph? {
            guard case .plan(let graph, _) = SQLServerPlanReader.read(SQLServerPlanFixture.raw(document)) else { return nil }
            return graph
        }

        /// The reads that are said to go through the whole table and did not.
        var contradictions: [String] {
            wholeReads.filter { rowsRead[$0] ?? 0 < SQLServerPlanWorkload.rowCounts[$0] ?? .max }
        }

        var wholeReads: [String] {
            (graph?.steps ?? []).compactMap { step in
                guard [.fullScan, .fullIndexScan].contains(step.operation), step.object?.kind == .table,
                      step.isCountedWhole else { return nil }
                return step.object?.name
            }
        }
    }

    static let all = Result { try SQLServerPlanFixture() }
    private static let file = PostgresPlanFixture.folder.appendingPathComponent("mssql2022.txt")

    var version: String
    var answers: [String: Answer] = [:]

    init(version: String) { self.version = version }

    private init() throws {
        let parts = try String(contentsOf: Self.file, encoding: .utf8).components(separatedBy: "\n== ")
        version = parts[0]
        for part in parts.dropFirst() {
            let lines = part.split(separator: "\n", maxSplits: 1), head = lines[0].split(separator: " ")
            var rowsRead: [String: Int] = [:]
            for count in head.dropFirst(2) {
                let words = count.split(separator: "=")
                rowsRead[String(words[0])] = Int(words[1])
            }
            answers[String(head[0])] = Answer(
                document: lines[1].trimmingCharacters(in: .whitespacesAndNewlines), rowsRead: rowsRead
            )
        }
    }

    func write() throws {
        let parts = SQLServerPlanWorkload.statements.compactMap { statement in
            answers[statement.name].map { answer in
                let counts = answer.rowsRead.sorted { $0.key < $1.key }.map { " \($0.key)=\($0.value)" }.joined()
                return "== \(statement.name) ==\(counts)\n\(answer.document)"
            }
        }
        try ([version] + parts).joined(separator: "\n").appending("\n").write(to: Self.file, atomically: true, encoding: .utf8)
    }

    static func raw(_ document: String) -> RawPlan {
        RawPlan(
            format: .sqlServerShowplanXML,
            columns: [ColumnMeta(name: "Microsoft SQL Server 2005 XML Showplan", declaredType: "")],
            rows: [[.text(document)]]
        )
    }
}
