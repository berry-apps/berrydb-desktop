import BerryDriverKit
import Foundation

/// `Bundle.module`'s generated accessor traps if it can't find this
/// package's resource bundle in a packaged, signed `.app` — see the same
/// note on `berryModuleBundle` in BerryUI/Sources/Localization.swift, and
/// for the real crash this caused. Checks the correct
/// packaged-app and dev-run locations first; `.module` itself is only a last
/// resort (in practice, `swift test`, where it's already safe).
let dataSourceKitModuleBundle: Bundle = {
    let name = "BerryDB_BerryDataSourceKit.bundle"
    if let url = Bundle.main.resourceURL?.appendingPathComponent(name), let bundle = Bundle(url: url) {
        return bundle
    }
    if let bundle = Bundle(url: Bundle.main.bundleURL.appendingPathComponent(name)) {
        return bundle
    }
    return .module
}()

/// `DataSourceDriver`-layer errors — mirrors `DriverError` (BerryDriverKit).
public enum DataSourceError: Error, Sendable {
    case connectionFailed(String)
    case connectionLost(String)
    case queryFailed(String)
    /// The server does not let this user do it.
    case notAllowed(String)
    case cancelled
    case notConnected
    case unsupported(String)
    /// A delete by an id that is missing or empty, which names no document.
    case deleteWithoutID
}

extension RefusedSetting {
    /// What the drivers name in `gaps`.
    public static func fieldsNotKept(_ fields: [String], areTheOnlyOnesKept: Bool) -> RefusedSetting {
        let names = fields.joined(separator: ", ")
        return RefusedSetting(
            name: areTheOnlyOnesKept ? String(localized: "all fields except \(names)", bundle: dataSourceKitModuleBundle) : names,
            reason: String(localized: "The index does not keep these fields (_source leaves them out).", bundle: dataSourceKitModuleBundle)
        )
    }

    public static var shardKeysOfPoints: RefusedSetting {
        RefusedSetting(
            name: String(localized: "shard keys", bundle: dataSourceKitModuleBundle),
            reason: String(localized: "The points are copied, but not on which shard they are.", bundle: dataSourceKitModuleBundle)
        )
    }

    public static var shardKey: RefusedSetting {
        RefusedSetting(
            name: String(localized: "shard key", bundle: dataSourceKitModuleBundle),
            reason: String(localized: "The restored collection is not sharded.", bundle: dataSourceKitModuleBundle)
        )
    }
}

extension DataSourceError {
    /// The same failure, from the parts of BerryDriverKit that the drivers
    /// of both families share.
    public init(_ error: DriverError) {
        self = switch error {
        case .connectionLost(let detail): .connectionLost(detail)
        case .connectionFailed(let detail): .connectionFailed(detail)
        case .cancelled: .cancelled
        default: .queryFailed(error.detail)
        }
    }
}

extension DataSourceError {
    /// The server has forgotten where the next page starts, so asking again
    /// with the same token fails each time.
    public static var expiredPage: DataSourceError {
        .queryFailed(String(
            localized: "The server keeps the place up to which documents were read only for a few minutes, and that time is over. Try again to read them from the start.",
            bundle: dataSourceKitModuleBundle
        ))
    }
}

extension DataSourceError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let detail):
            return String(localized: "Connection failed: \(detail)", bundle: dataSourceKitModuleBundle)
        case .connectionLost(let detail):
            return String(localized: "Connection lost: \(detail)", bundle: dataSourceKitModuleBundle)
        case .queryFailed(let message), .notAllowed(let message):
            return String(localized: "Query failed: \(message)", bundle: dataSourceKitModuleBundle)
        case .cancelled:
            return String(localized: "Query cancelled", bundle: dataSourceKitModuleBundle)
        case .notConnected:
            return String(localized: "Not connected", bundle: dataSourceKitModuleBundle)
        case .unsupported(let detail):
            return String(localized: "Unsupported: \(detail)", bundle: dataSourceKitModuleBundle)
        case .deleteWithoutID:
            return String(
                localized: "Nothing was deleted. A document whose id is missing or empty cannot be deleted by its id.",
                bundle: dataSourceKitModuleBundle
            )
        }
    }
}

/// Why a server answered with only some of the documents. A result on screen
/// keeps them and says so; what has to be complete, such as a backup, throws
/// this.
public enum MissingResults: Error, Sendable, Equatable {
    case shards(failed: Int, total: Int, reason: String?)
    /// The time limit is the server's, not the app's.
    case timedOut
}

extension MissingResults: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .shards(let failed, let total, let reason):
            let message = String(
                localized: "Results are missing: \(failed) of \(total) shards did not answer.", bundle: dataSourceKitModuleBundle
            )
            return [message, reason].compactMap(\.self).joined(separator: " ")
        case .timedOut:
            return String(
                localized: "Results are missing: the search reached the server's time limit.", bundle: dataSourceKitModuleBundle
            )
        }
    }
}
