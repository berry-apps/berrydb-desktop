import BerryCore
import BerryStore
import Foundation

/// The file-valued fields of a connection profile, each stored as a path
/// (displayed and sealed for MCP access) next to a security-scoped bookmark
/// (how a sandboxed app reopens the file).
enum ProfileFileField: CaseIterable, Hashable, Sendable {
    case file
    case caCert
    case clientCert
    case clientKey
    case sshKey

    var path: WritableKeyPath<ConnectionProfile, String?> {
        switch self {
        case .file: \.filePath
        case .caCert: \.tlsCACertPath
        case .clientCert: \.tlsClientCertPath
        case .clientKey: \.tlsClientKeyPath
        case .sshKey: \.sshKeyPath
        }
    }

    var bookmark: WritableKeyPath<ConnectionProfile, Data?> {
        switch self {
        case .file: \.fileBookmark
        case .caCert: \.tlsCACertBookmark
        case .clientCert: \.tlsClientCertBookmark
        case .clientKey: \.tlsClientKeyBookmark
        case .sshKey: \.sshKeyBookmark
        }
    }
}

/// Access to every file a profile connects with, held for as long as the
/// connection that uses them is open.
struct ProfileFileAccess {
    struct NeedsChoosing: Error, Equatable {
        let field: ProfileFileField
        let lastPath: String
    }

    /// The profile with the bookmarks and paths that changed while resolving,
    /// for saving. Equal to the input when nothing changed.
    let stored: ConnectionProfile
    /// The profile with every file path pointing at the resolved file, for
    /// building the connection configuration.
    let effective: ConnectionProfile
    /// Whether `stored` differs from the profile that was opened.
    let needsSaving: Bool
    /// Keeps access to each file open until released.
    let tokens: [AccessToken]

    static func open(_ profile: ConnectionProfile) -> Result<ProfileFileAccess, NeedsChoosing> {
        var stored = profile
        var effective = profile
        var tokens: [AccessToken] = []
        var changed = false
        for field in ProfileFileField.allCases {
            guard let outcome = FileBookmark.access(
                bookmark: profile[keyPath: field.bookmark], path: profile[keyPath: field.path]
            ) else { continue }
            switch outcome {
            case let .ready(url, token):
                effective[keyPath: field.path] = url.path
                tokens.append(token)
            case let .refreshed(url, token, newBookmark):
                effective[keyPath: field.path] = url.path
                stored[keyPath: field.path] = url.path
                stored[keyPath: field.bookmark] = newBookmark
                tokens.append(token)
                changed = true
            case let .needsChoosing(lastPath):
                return .failure(NeedsChoosing(field: field, lastPath: lastPath))
            }
        }
        return .success(ProfileFileAccess(
            stored: stored, effective: effective, needsSaving: changed, tokens: tokens
        ))
    }
}
