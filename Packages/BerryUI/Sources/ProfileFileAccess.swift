import BerryCore
import BerryStore
import Foundation

/// The file-valued fields of a connection profile, each stored as a path
/// (displayed and sealed for MCP access) next to a security-scoped bookmark
/// (how a sandboxed app reopens the file).
enum ProfileFileField: Hashable, Sendable {
    case file
    case caCert
    case clientCert
    case clientKey
    case sshKey
    case sshCertificate
    /// The files of the jump host with this ID.
    case jumpHostKey(UUID)
    case jumpHostCertificate(UUID)

    /// Every field `profile` has: the fixed ones, then those of each jump
    /// host.
    static func fields(of profile: ConnectionProfile) -> [ProfileFileField] {
        var fields: [ProfileFileField] = [.file, .caCert, .clientCert, .clientKey, .sshKey, .sshCertificate]
        for host in profile.sshJumpHosts { fields += [.jumpHostKey(host.id), .jumpHostCertificate(host.id)] }
        return fields
    }

    /// Whether the path decides which file is opened, not the bookmark: a
    /// certificate is renewed by a new file in its place, while the bookmark
    /// can follow the old one to where it was moved.
    var staysInPlace: Bool {
        switch self {
        case .sshCertificate, .jumpHostCertificate: true
        case .file, .caCert, .clientCert, .clientKey, .sshKey, .jumpHostKey: false
        }
    }

    var path: WritableKeyPath<ConnectionProfile, String?> {
        switch self {
        case .file: \.filePath
        case .caCert: \.tlsCACertPath
        case .clientCert: \.tlsClientCertPath
        case .clientKey: \.tlsClientKeyPath
        case .sshKey: \.sshKeyPath
        case .sshCertificate: \.sshCertificatePath
        case .jumpHostKey(let id): \.[jumpHost: id].keyPath
        case .jumpHostCertificate(let id): \.[jumpHost: id].certificatePath
        }
    }

    var bookmark: WritableKeyPath<ConnectionProfile, Data?> {
        switch self {
        case .file: \.fileBookmark
        case .caCert: \.tlsCACertBookmark
        case .clientCert: \.tlsClientCertBookmark
        case .clientKey: \.tlsClientKeyBookmark
        case .sshKey: \.sshKeyBookmark
        case .sshCertificate: \.sshCertificateBookmark
        case .jumpHostKey(let id): \.[jumpHost: id].keyBookmark
        case .jumpHostCertificate(let id): \.[jumpHost: id].certificateBookmark
        }
    }
}

extension ConnectionProfile {
    /// The jump host with this ID; one without files, and a write ignored,
    /// when the list has no such host.
    fileprivate subscript(jumpHost id: UUID) -> SSHJumpHostProfile {
        get { sshJumpHosts.first { $0.id == id } ?? SSHJumpHostProfile(id: id, host: "", username: "") }
        set {
            guard let index = sshJumpHosts.firstIndex(where: { $0.id == id }) else { return }
            sshJumpHosts[index] = newValue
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
        for field in ProfileFileField.fields(of: profile) {
            guard let outcome = FileBookmark.access(
                bookmark: profile[keyPath: field.bookmark], path: profile[keyPath: field.path]
            ) else { continue }
            switch outcome {
            case let .ready(url, token):
                tokens.append(token)
                if !field.staysInPlace { effective[keyPath: field.path] = url.path }
            case let .refreshed(url, token, newBookmark):
                tokens.append(token)
                if field.staysInPlace, url.path != profile[keyPath: field.path] { continue }
                effective[keyPath: field.path] = url.path
                stored[keyPath: field.path] = url.path
                stored[keyPath: field.bookmark] = newBookmark
                changed = true
            case let .needsChoosing(lastPath):
                // The tunnel says which certificate is missing.
                if field.staysInPlace { continue }
                return .failure(NeedsChoosing(field: field, lastPath: lastPath))
            }
        }
        return .success(ProfileFileAccess(
            stored: stored, effective: effective, needsSaving: changed, tokens: tokens
        ))
    }
}
