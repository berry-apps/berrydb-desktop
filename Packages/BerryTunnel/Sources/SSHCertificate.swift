import BerryDriverKit
import Darwin
import Foundation

/// An OpenSSH certificate for signing in: a public key with the user names
/// and the time an authority signed it for (PROTOCOL.certkeys of OpenSSH
/// 10.0p1; https://datatracker.ietf.org/doc/html/draft-miller-ssh-cert).
///
/// It is read to show what it says and to find a mistake before a server is
/// asked. Whether the signature is good and the authority is trusted is for
/// the server to decide.
public struct SSHCertificate: Sendable, Equatable {
    static let suffix = "-cert-v01@openssh.com"

    /// `ssh-ed25519-cert-v01@openssh.com` and the like.
    let algorithm: String
    /// The certificate as it is sent to the server.
    let blob: [UInt8]
    /// The wire encoding of the key it is for.
    let publicKeyBlob: [UInt8]
    let isForUsers: Bool
    /// What the authority calls it.
    public let identity: String
    public let userNames: [String]
    /// The type and fingerprint of the key that signed it.
    public let authority: String
    /// nil without a limit.
    public let validFrom: Date?
    public let validUntil: Date?

    /// nil for anything else, a certificate of a hardware key included.
    init?(blob: [UInt8]) {
        var reader = AgentReader(blob)
        guard let plainKey = SSHHostKeySignature.plainKey(of: blob),
              let algorithm = reader.name(), algorithm.hasSuffix(Self.suffix), reader.string() != nil
        else { return nil }
        // Behind the nonce: the point of an Ed25519 key, or the two fields
        // of an ECDSA or RSA key.
        for _ in 0..<(algorithm == "ssh-ed25519" + Self.suffix ? 1 : 2) {
            guard reader.string() != nil else { return nil }
        }
        guard reader.uint64() != nil, let type = reader.uint32(), type == 1 || type == 2,
              let identity = reader.string(), let nameList = reader.string(),
              let from = reader.uint64(), let until = reader.uint64()
        else { return nil }
        // Critical options, extensions and a reserved field.
        for _ in 0..<3 {
            guard reader.string() != nil else { return nil }
        }
        guard let authority = reader.string(), reader.string() != nil, reader.isAtEnd,
              let authorityKey = SSHHostPublicKey(wireBlob: Data(authority))
        else { return nil }
        var names = AgentReader(nameList)
        var userNames: [String] = []
        while !names.isAtEnd {
            guard let name = names.string() else { return nil }
            userNames.append(SystemSSHConfig.shown(String(decoding: name, as: UTF8.self)))
        }
        self.algorithm = algorithm
        self.blob = blob
        self.publicKeyBlob = plainKey
        self.isForUsers = type == 1
        self.identity = SystemSSHConfig.shown(String(decoding: identity, as: UTF8.self))
        self.userNames = userNames
        self.authority = "\(authorityKey.typeName) \(authorityKey.fingerprint)"
        self.validFrom = from == 0 ? nil : Self.date(from)
        self.validUntil = until > Self.lastSecond ? nil : Self.date(until)
    }

    /// The end of the year 9999. A certificate without an end has all bits
    /// set.
    private static let lastSecond: UInt64 = 253_402_300_799

    private static func date(_ seconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(min(seconds, lastSecond)))
    }

    /// `date` in local time.
    public static func text(for date: Date) -> String { date.formatted(date: .long, time: .shortened) }

    // MARK: - Files

    /// The certificate in the file at `path`. Throws `SSHCertificateProblem`.
    public static func read(atPath path: String) throws -> SSHCertificate {
        let descriptor = Darwin.open((path as NSString).expandingTildeInPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { throw SSHCertificateProblem.missing }
            throw SSHCertificateProblem.unreadable(String(cString: strerror(code)))
        }
        defer { Darwin.close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_size <= SSHPrivateKey.maximumFileSize
        else { throw SSHCertificateProblem.notACertificate }
        // A private key chosen by mistake is not read any further.
        var start = [UInt8](repeating: 0, count: 5)
        let hasStart = pread(descriptor, &start, start.count, 0) == start.count
        guard hasStart, start != Array("-----".utf8) else { throw SSHCertificateProblem.notACertificate }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let contents = try? handle.read(upToCount: SSHPrivateKey.maximumFileSize) else {
            throw SSHCertificateProblem.unreadable(String(cString: strerror(EIO)))
        }
        for line in String(decoding: contents, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let blob = SSHHostPublicKey.wireBlob(fromOpenSSHLine: String(line)) else { continue }
            guard let certificate = SSHCertificate(blob: [UInt8](blob)) else { break }
            return certificate
        }
        throw SSHCertificateProblem.notACertificate
    }

    /// Where `ssh-keygen -s` puts the certificate of the key at `path`, and
    /// where ssh looks for it.
    public static func usualPath(forKeyAt path: String) -> String { path + "-cert.pub" }

    // MARK: - Checks

    /// What keeps a server from accepting it at `now`, as far as this Mac
    /// can tell.
    public func problem(at now: Date = Date()) -> SSHCertificateProblem? {
        guard isForUsers else { return .forHosts }
        if let validFrom, now < validFrom { return .notYetValid(validFrom) }
        if let validUntil, now >= validUntil { return .expired(validUntil) }
        return nil
    }

    /// Whether it was made for the private key at `path`. nil when that file
    /// cannot be read, or does not tell without its passphrase.
    public func belongs(toKeyAt path: String) -> Bool? {
        SSHPrivateKey.publicKeyBlob(atPath: path).map { $0 == publicKeyBlob }
    }
}

/// Why a certificate cannot be signed in with.
public enum SSHCertificateProblem: Error, Equatable, Sendable {
    case missing
    case unreadable(String)
    case notACertificate
    case forHosts
    case expired(Date)
    case notYetValid(Date)
    case otherKey

    func error(for path: String, isBesideKey: Bool = false) -> DriverError {
        let message = switch self {
        case .missing:
            "the certificate \(path) is not there. BerryDB does not sign in with the private key alone"
        case .unreadable(let reason):
            "cannot read the certificate \(path): \(reason)"
        case .notACertificate:
            "\(path) is not an OpenSSH certificate for an Ed25519, ECDSA or RSA key"
        case .forHosts:
            "\(path) is the certificate of a server. Signing in takes the one that was made for you"
        case .expired(let date):
            "the certificate \(path) expired on \(SSHCertificate.text(for: date)). Get a new one, then connect again"
        case .notYetValid(let date):
            "the certificate \(path) is not valid before \(SSHCertificate.text(for: date))"
        case .otherKey:
            "the certificate \(path) belongs to another private key"
        }
        let wayOut = isBesideKey
            ? ". To sign in with the key alone to a host of your SSH config file, write CertificateFile none there" : ""
        return .connectionFailed("SSH: \(message)\(wayOut)")
    }
}

/// The certificate files a server is to be signed in to with, read for one
/// sign-in, so that each one uses what the files hold then.
struct SSHCertificateFiles: Sendable {
    private let paths: [String]
    private var usable: [SSHCertificate] = []
    private var firstError: DriverError?

    /// Throws where none can be used, which is before anybody is asked for a
    /// passphrase. One that was found beside the key at `keyPath` may be a
    /// forgotten one, so its error says how to do without it.
    init(paths: [String], keyPath: String? = nil, now: Date = Date()) throws {
        let usual = keyPath.map(SSHCertificate.usualPath)
        self.paths = paths
        for path in paths {
            do {
                let certificate = try SSHCertificate.read(atPath: path)
                if let problem = certificate.problem(at: now) { throw problem }
                usable.append(certificate)
            } catch let problem as SSHCertificateProblem {
                firstError = firstError ?? problem.error(for: path, isBesideKey: path == usual)
            }
        }
        if usable.isEmpty, let firstError { throw firstError }
    }

    /// `identity` with its certificate, or unchanged where no file was
    /// named. Without one that belongs to its key it throws, since the
    /// person did not ask to sign in with the key alone.
    func adding(to identity: SSHIdentity) throws -> SSHIdentity {
        guard let first = paths.first else { return identity }
        let key = identity.publicKeyBlob
        guard let certificate = usable.first(where: { $0.publicKeyBlob == key }) else {
            throw firstError ?? SSHCertificateProblem.otherKey.error(for: first)
        }
        var identity = identity
        identity.certificate = certificate
        return identity
    }

    /// Refuses a password in place of the key a certificate goes with.
    func refusePassword() throws {
        guard let first = paths.first else { return }
        throw DriverError.connectionFailed("SSH: the certificate \(first) needs the private key it belongs to")
    }
}

/// The certificate a server of an open connection was signed in to with.
public struct SSHCertificateInUse: Sendable, Equatable {
    /// The server's address, as `host:port`.
    public let server: String
    public let certificate: SSHCertificate
}

extension SSHPrivateKey {
    /// The public half of the key file at `path`, as far as it can be read
    /// without a passphrase: an OpenSSH file has it in the clear.
    static func publicKeyBlob(atPath path: String) -> [UInt8]? {
        let file = (path as NSString).expandingTildeInPath
        return try? SSHTunnel.withKeyFile(atPath: file, displayPath: path) { bytes -> [UInt8]? in
            guard let start = bytes.baseAddress else { return nil }
            let contents = Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: start), count: bytes.count, deallocator: .none)
            if OpenSSHPrivateKeyFile.isOpenSSHKey(contents) {
                return try OpenSSHPrivateKeyFile.parseEnvelope(contents).publicKey.blob
            }
            guard case .decoded(let key) = try prepare(fileContents: contents, passphrase: nil) else { return nil }
            return key.publicKeyBlob
        }
    }
}
