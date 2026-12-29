import BerryCore
import Foundation

/// The lines a write confirmation adds for a file: the client tool that
/// runs it with its flags, and what reading ahead found in it. Kept apart
/// from the dialog so the text can be checked without showing one.
enum WriteEstimateText {
    static func lines(for prompt: WritePrompt, bundle: Bundle = berryModuleBundle) -> [String] {
        var lines: [String] = []
        if let tool = prompt.externalTool {
            let name = tool.executable.binaryName
            if tool.flags.isEmpty {
                lines.append(String(localized: "Run by \(name)", bundle: bundle))
            } else {
                let flags = tool.flags.joined(separator: " ")
                lines.append(String(localized: "Run by \(name) with \(flags)", bundle: bundle))
            }
            if tool.executable != .pg_restore {
                lines.append(String(
                    localized: "\(name) is a separate program. It reads the file and runs all of it, without BerryDB asking about single statements.",
                    bundle: bundle
                ))
            }
        }
        switch prompt.estimate {
        case .script(let script)?:
            lines.append(line(for: script, bundle: bundle))
        case .archive(let archive)?:
            lines.append(String(
                localized: "Archive: \(archive.tables) table(s), \(archive.tablesWithData) with data, \(archive.indexes) index(es)",
                bundle: bundle
            ))
            if archive.dropsObjectsFirst {
                lines.append(String(
                    localized: "--clean will DROP \(archive.tables) table(s) and the other archived objects before restoring them.",
                    bundle: bundle
                ))
            }
        case .rowImport(let rows)?:
            lines.append(String(localized: "\(rows.rowCount) row(s) into table “\(rows.table)”", bundle: bundle))
            if let mode = text(of: rows.mode, bundle: bundle) { lines.append(mode) }
            if case .create = rows.mode { break }
            if let removal = rows.removal, rows.tableContents != .empty {
                lines += text(of: removal, bundle: bundle)
            } else {
                lines.append(contents(of: rows.tableContents, bundle: bundle))
            }
        case .bundle(let documents, let replaced, let dropsFirst)?:
            if let documents { lines.append(String(localized: "\(documents) document(s)", bundle: bundle)) }
            if !replaced.isEmpty {
                let names = replaced.prefix(10).joined(separator: ", ") + (replaced.count > 10 ? ", …" : "")
                lines.append(String(localized: "Drops \(replaced.count) collection(s): \(names)", bundle: bundle))
                if dropsFirst {
                    lines.append(String(
                        localized: "They are dropped before the new ones are filled. If the restore is cut off then, their data is gone.",
                        bundle: bundle
                    ))
                }
            }
        case nil:
            // Only a client tool run always has something to say here: a
            // script approved without its file was never read ahead.
            if prompt.externalTool != nil {
                lines.append(String(localized: "No estimate: the archive could not be listed.", bundle: bundle))
            }
        }
        return lines
    }

    private static func text(of mode: CSVImporter.Mode, bundle: Bundle) -> String? {
        switch mode {
        case .add:
            nil
        case .update(let key):
            String(
                localized: "Update by key (\(key.joined(separator: ", "))): rows with the same key are changed, the others are added.",
                bundle: bundle
            )
        case .skip(let key):
            String(
                localized: "Skip by key (\(key.joined(separator: ", "))): rows whose key is in the table are left out, the others are added.",
                bundle: bundle
            )
        case .create(let design):
            String(
                localized: "The table does not exist yet. It is created with \(design.columns.count) column(s), then the rows are added.",
                bundle: bundle
            )
        case .replace:
            String(
                localized: "Replace the content: every row of the table is deleted, then the rows of the file are added.", bundle: bundle
            )
        }
    }

    private static func text(of removal: RowImportEstimate.Removal, bundle: Bundle) -> [String] {
        var lines = [
            removal.rowCount.map { String(localized: "Rows that will be deleted: \($0)", bundle: bundle) }
                ?? String(localized: "BerryDB did not count the rows that will be deleted.", bundle: bundle),
        ]
        guard let dependents = removal.dependents else {
            return lines + [String(
                localized: "The foreign keys could not be read. Rows in other tables may be deleted or changed too.", bundle: bundle
            )]
        }
        func names(_ effect: DependentTable.Effect) -> String {
            let tables = dependents.filter { $0.effect == effect }
            let names = tables.prefix(10).map { [$0.table.database, $0.table.name].compactMap { $0 }.joined(separator: ".") }
            return names.joined(separator: ", ") + (tables.count > 10 ? ", …" : "")
        }
        let emptied = names(.deletesRows), cleared = names(.clearsReference)
        if !emptied.isEmpty {
            lines.append(String(localized: "Rows that refer to them are deleted too, in: \(emptied)", bundle: bundle))
        }
        if !cleared.isEmpty {
            lines.append(String(localized: "Rows that refer to them lose the reference, in: \(cleared)", bundle: bundle))
        }
        return lines
    }

    private static func contents(of table: RowImportEstimate.TableContents, bundle: Bundle) -> String {
        switch table {
        case .empty: String(localized: "The table is empty.", bundle: bundle)
        case .holdsRows: String(localized: "The table already holds rows.", bundle: bundle)
        case .unknown: String(localized: "The table could not be read, so it may already hold rows.", bundle: bundle)
        }
    }

    /// What was found in the part of a script that was read, and how much
    /// of the file that part is.
    private static func line(for script: ScriptEstimate, bundle: Bundle) -> String {
        let found = destructiveSummary(script, bundle: bundle)
        if script.isComplete {
            if let found { return String(localized: "Found in the file: \(found)", bundle: bundle) }
            return String(localized: "No DROP, TRUNCATE or DELETE found in the file.", bundle: bundle)
        }
        guard script.scannedBytes > 0 else {
            return String(localized: "No estimate: the file could not be read.", bundle: bundle)
        }
        let size = ByteCountFormatter.string(fromByteCount: script.scannedBytes, countStyle: .file)
        if let found {
            return String(localized: "Estimate from the first \(size) of the file: \(found)", bundle: bundle)
        }
        return String(
            localized: "Estimate from the first \(size) of the file: no DROP, TRUNCATE or DELETE found.", bundle: bundle
        )
    }

    /// "3 × DROP, 1 × DELETE" for the statements that remove objects or
    /// rows. Nil when there are none.
    private static func destructiveSummary(_ script: ScriptEstimate, bundle: Bundle) -> String? {
        let counts: [(count: Int, label: String)] = [
            (script.drops, "DROP"),
            (script.truncates, "TRUNCATE"),
            (script.deletes, "DELETE"),
            (script.dataLossChanges, String(localized: "column or constraint drop", bundle: bundle)),
            (script.accountDrops, String(localized: "account drop", bundle: bundle)),
        ]
        let parts = counts.filter { $0.count > 0 }.map { "\($0.count) × \($0.label)" }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
