import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The words about named points.
enum SchemaPointText {
    static func title(_ point: SchemaPoint) -> String { "\(point.name) · \(SchemaCompareText.text(point.takenAt))" }

    /// With what it takes, to see which one to delete when there is no room.
    static func dateAndSize(_ point: SchemaPoint) -> String { "\(SchemaCompareText.text(point.takenAt)) · \(size(point.storedBytes))" }

    static func version(_ version: SchemaPointsModel.Version) -> String {
        let kept = switch version {
        case .present: L("The schema is read again first, and kept as it is now.")
        case let .change(date): L("The schema is kept as the check on \(SchemaCompareText.text(date)) found it.")
        }
        return kept + " " + L("Functions, procedures and triggers are not kept with it.")
    }

    // MARK: What a point covers

    static func coverage(_ point: SchemaPoint) -> [String] {
        guard let coverage = point.coverage else { return [L("Another version of BerryDB wrote what this point covers, so it cannot be shown.")] }
        var lines: [String] = []
        let count = L("Tables and views: \(coverage.objects).")
        if coverage.schemas.isEmpty {
            lines.append(count)
        } else {
            let names = firstNames(coverage.schemas)
            lines.append((coverage.isWhole ? L("Covers all schemas: \(names).") : L("Covers only these schemas: \(names).")) + " " + count)
        }
        if coverage.unread > 0 {
            lines.append(L("Tables and views that could not be read completely then: \(coverage.unread). What is missing is not counted as a difference."))
        }
        if coverage.sawEverything == false {
            lines.append(L("This account may not have seen every table and view then."))
        }
        return lines
    }

    /// Said beside a point of another database than the connection opens now.
    static func otherDatabase(_ point: SchemaPoint, now current: String?) -> String? {
        guard let own = point.coverage?.database, let current, own.caseInsensitiveCompare(current) != .orderedSame else { return nil }
        return L("This point is of the database “\(own)”. The connection opens “\(current)” now.")
    }

    static func storage(_ points: [SchemaPoint]) -> String {
        let used = points.reduce(0) { $0 + $1.storedBytes }
        return L("Named points: \(points.count). They take \(size(used)) of \(size(SchemaPoints.limit)).")
    }

    private static func size(_ bytes: Int) -> String { bytes.formatted(.byteCount(style: .file)) }

    // MARK: Refusals

    static var deleted: String { L("This named point was deleted in the meantime.") }

    static var notOpen: String { L("Open this connection to name its schema.") }

    /// Why no schema can be named here, or nil when it can.
    static func refusal(_ manual: SchemaBaselineModel.Manual?) -> String? {
        switch manual {
        // It is read once then.
        case nil, .production?, .noLicence?: nil
        case .unsaved?: L("Save the connection to name its schema.")
        case .notCovered?: L("The schema of this kind of database cannot be compared.")
        case .otherDatabase?: L("Named points are of the connection's own database. This window shows another one.")
        }
    }

    /// Why the copy of a point cannot be a side of a comparison.
    static func unreadable(_ failure: SchemaFile.Failure) -> String {
        switch failure {
        case let .schemasNotCovered(schemas): L("The named point does not cover these schemas: \(schemas.joined(separator: ", ")).")
        case .newerVersion, .unknownEngine: L("A newer version of BerryDB saved this named point. Update BerryDB to compare with it.")
        case .tooLarge, .notSchemaFile, .damaged: L("The stored copy of this named point cannot be read.")
        }
    }

    static func failure(_ error: any Error) -> String {
        switch error {
        case let full as SchemaPointsFull:
            return L("The named points of this connection take \(size(full.used)) of \(size(full.limit)), and this one needs \(size(full.needed)). Delete points that are no longer needed, then try again.")
        case SchemaPoints.Refusal.empty:
            return L("No table or view was found, so there is nothing to keep.")
        case RecordedSchemaReader.Refusal.checkNotFinished:
            return L("The check on that date did not finish, so this version is not known completely and cannot be named.")
        case let RecordedSchemaReader.Refusal.notAllStored(count):
            return L("This version cannot be named, because not all of its constraints, indexes and foreign keys are stored. Tables and views without them: \(count).")
        case RecordedSchemaReader.Refusal.schemasDeleted:
            return L("This version cannot be named, because it had schemas that were left out in “Schemas to Index…” later. Their history was deleted then.")
        case SchemaFile.Failure.tooLarge:
            return L("The schema takes more than 64 MB, the most that BerryDB keeps of one, so it cannot be named.")
        case SchemaBaselines.Refusal.notSaved:
            return L("Save the connection to name its schema.")
        case let SchemaBaselines.Refusal.notWhole(code):
            return L("The schema could not be read completely, so it was not named: \(SchemaCheckNote.reason(.failed(code))).")
        case is CancellationError:
            return self.failure(SchemaBaselines.Refusal.notWhole(.cancelled))
        default:
            guard let failure = error as? SchemaSidesReader.SideFailure else { return SchemaCompareText.reason(error) }
            return L("The schema could not be read. \(failure.error.localizedDescription)")
        }
    }
}
