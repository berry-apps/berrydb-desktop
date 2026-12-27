import BerryAppGroup
import BerryDriverKit
import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// A host public key in the SSH wire encoding of RFC 4253 section 6.6: a
/// length-prefixed algorithm name followed by the key material. The same
/// bytes, base64-encoded, are the key field of an OpenSSH `known_hosts` line,
/// so a key kept here can pin the host for any SSH implementation, not only
/// the one that first saw it.
public struct SSHHostPublicKey: Hashable, Sendable {
    /// The key type named inside the blob, e.g. `ssh-ed25519`.
    public let algorithm: String
    public let wireBlob: Data

    /// Accepts a blob that starts with a well-formed algorithm name and has
    /// key material after it. The key material itself is not parsed, so a
    /// key type this build cannot use for a connection can still be stored.
    public init?(wireBlob: Data) {
        guard let algorithm = Self.algorithmName(in: wireBlob) else { return nil }
        self.algorithm = algorithm
        self.wireBlob = wireBlob
    }

    /// nil when the key's wire encoding cannot be read (`wireBlob(of:)`).
    public init?(_ key: NIOSSHPublicKey) {
        guard let blob = Self.wireBlob(of: key) else { return nil }
        self.init(wireBlob: blob)
    }

    /// The key's SSH wire encoding. SwiftNIO SSH 0.15.5 makes it public only
    /// inside an OpenSSH public key line, `<algorithm> <base64 of the wire
    /// encoding>` (`String(openSSHPublicKey:)`, written with the same
    /// `writeSSHHostKey` its key exchange signs over), so it is read back
    /// from there. The fingerprints of the ed25519 and ECDSA host key
    /// fixtures match `ssh-keygen -lf` through this path
    /// (`SSHHostKeyFingerprintTests`). nil when the line holds no second
    /// field that decodes to at least one byte: there is then no key to
    /// check, and the host key check fails.
    static func wireBlob(of key: NIOSSHPublicKey) -> Data? {
        wireBlob(fromOpenSSHLine: String(openSSHPublicKey: key))
    }

    static func wireBlob(fromOpenSSHLine line: String) -> Data? {
        let fields = line.split(separator: " ")
        guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])), !blob.isEmpty else { return nil }
        return blob
    }

    /// The fingerprint `KnownHostsStore` pins, in the `SHA256:<base64>` form
    /// `ssh-keygen -l` prints.
    public var fingerprint: String { KnownHostsStore.fingerprint(ofWireBlob: wireBlob) }

    /// The key's type as `ssh-keygen -l` prints it in parentheses
    /// (`sshkey_type()` in sshkey.c of OpenSSH); the algorithm for a type
    /// that has no such name here.
    public var typeName: String {
        switch algorithm {
        case "ssh-ed25519": "ED25519"
        case "ssh-rsa": "RSA"
        case _ where algorithm.hasPrefix("ecdsa-sha2-"): "ECDSA"
        default: algorithm
        }
    }

    /// `<algorithm> <base64>`, as in an OpenSSH public key or known_hosts line.
    public var openSSHString: String { "\(algorithm) \(wireBlob.base64EncodedString())" }

    /// The leading SSH string of the blob. RFC 4251 section 6 limits
    /// algorithm names to 64 printable US-ASCII characters without commas or
    /// whitespace, which also keeps the name safe as a field in the store
    /// file and in an exported known_hosts line.
    private static func algorithmName(in blob: Data) -> String? {
        let bytes = [UInt8](blob)
        guard bytes.count > 4 else { return nil }
        let length = bytes[0..<4].reduce(0) { $0 << 8 | Int($1) }
        guard (1...64).contains(length), bytes.count > 4 + length else { return nil }
        let name = bytes[4..<(4 + length)]
        guard name.allSatisfy({ (0x21...0x7E).contains($0) && $0 != UInt8(ascii: ",") }) else { return nil }
        return String(decoding: name, as: UTF8.self)
    }
}

extension SSHHostPublicKey {
    /// Whether OpenSSH can load this key from a known_hosts line. `ssh` skips
    /// a line it cannot load ("parse error in hostkeys file"), so such a line
    /// pins nothing for `ssh`. The rules follow `sshkey_from_blob()` in
    /// sshkey.c of OpenSSH 10.6p1 and were checked case by case against
    /// `ssh-keygen -l` from OpenSSH 10.6: ssh-ed25519 with a 32-byte key;
    /// ecdsa-sha2-nistp256, -nistp384 and -nistp521 whose curve name matches
    /// and whose point is on that curve; ssh-rsa with a modulus of at least
    /// 1024 bits (`sshkey_check_rsa_length()` in sshkey.c) and at most 16384
    /// bits (`SSHBUF_MAX_BIGNUM`, applied by
    /// `sshbuf_get_bignum2_bytes_direct()` in sshbuf-getput-basic.c); in
    /// every case no bytes after the key.
    /// Any other key type is reported as not loadable, which can only leave a
    /// line out of the export.
    var isLoadableByOpenSSH: Bool {
        var reader = WireReader(bytes: [UInt8](wireBlob))
        guard reader.string() != nil else { return false }
        switch algorithm {
        case "ssh-ed25519":
            guard reader.string()?.count == 32 else { return false }
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard let curve = reader.string(), "ecdsa-sha2-" + String(decoding: curve, as: UTF8.self) == algorithm,
                  let point = reader.string(), Self.isPoint(point, onCurveOf: algorithm)
            else { return false }
        case "ssh-rsa":
            guard reader.mpint() != nil, let modulus = reader.mpint(), let top = modulus.first,
                  (1024...16384).contains((modulus.count - 1) * 8 + (8 - top.leadingZeroBitCount))
            else { return false }
        default:
            return false
        }
        return reader.isAtEnd
    }

    private static func isPoint(_ point: [UInt8], onCurveOf algorithm: String) -> Bool {
        switch algorithm {
        case "ecdsa-sha2-nistp256": (try? P256.Signing.PublicKey(x963Representation: point)) != nil
        case "ecdsa-sha2-nistp384": (try? P384.Signing.PublicKey(x963Representation: point)) != nil
        case "ecdsa-sha2-nistp521": (try? P521.Signing.PublicKey(x963Representation: point)) != nil
        default: false
        }
    }

    /// Reads the SSH string and mpint encodings of RFC 4251 section 5.
    private struct WireReader {
        let bytes: [UInt8]
        var offset = 0

        var isAtEnd: Bool { offset == bytes.count }

        mutating func string() -> [UInt8]? {
            guard bytes.count - offset >= 4 else { return nil }
            let length = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard bytes.count - offset - 4 >= length else { return nil }
            defer { offset += 4 + length }
            return Array(bytes[(offset + 4)..<(offset + 4 + length)])
        }

        /// The magnitude of a non-negative mpint without leading zero bytes.
        /// OpenSSH refuses a negative value and an encoding longer than 2049
        /// bytes (`sshbuf_get_bignum2_bytes_direct()` in sshbuf-getput-basic.c).
        mutating func mpint() -> [UInt8]? {
            guard let raw = string(), raw.count <= 2049, raw.first.map({ $0 & 0x80 == 0 }) ?? true else { return nil }
            return Array(raw.drop { $0 == 0 })
        }
    }
}

/// The SSH host keys the person agreed to, keyed by `host:port`. Nothing is
/// added here without that, or without a setting or a file of theirs that says
/// so (`SSHTunnel.settlingHostKeys`).
/// Host public keys are not secret, so this is a plain file like OpenSSH's
/// `known_hosts`, never the Keychain. Each host is pinned by its SHA-256
/// fingerprint; the full key is kept beside it so the pins can be exported as
/// an OpenSSH `known_hosts` file. `openSSHKnownHostsLines()` describes where
/// `ssh` reading that file trusts differently.
public struct KnownHostsStore: Sendable {
    public enum Decision: Equatable, Sendable {
        /// Presented key matches the stored one.
        case trusted
        /// Nothing is pinned for the server. Rejected and not recorded.
        case unknown
        /// A DIFFERENT key than stored — rejected (possible MITM). Not recorded.
        case mismatch(stored: String)
    }

    private let fileURL: URL
    var path: String { fileURL.path }
    /// Reads the person's own `known_hosts`, nil without access to it.
    private let readUserFile: @Sendable () -> SSHUserKnownHosts?
    /// Serializes the read-modify-write in `evaluate` across concurrent opens.
    private static let lock = NSLock()

    public init(fileURL: URL, userFile: @escaping @Sendable () -> SSHUserKnownHosts? = { nil }) {
        self.fileURL = fileURL
        readUserFile = userFile
    }

    /// Where the stores made by `standard()` read the person's own
    /// `known_hosts`. Set once, at launch.
    private static let standardUserFile = NIOLockedValueBox<@Sendable () -> SSHUserKnownHosts?>({ nil })
    public static func readUserFile(with read: @escaping @Sendable () -> SSHUserKnownHosts?) {
        standardUserFile.withLockedValue { $0 = read }
    }

    /// Default store at `known_hosts` in `DataDirectory.current()`.
    public static func standard() -> KnownHostsStore {
        let dir = DataDirectory.current()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return KnownHostsStore(
            fileURL: dir.appendingPathComponent("known_hosts"), userFile: { standardUserFile.withLockedValue { $0 }() })
    }

    /// OpenSSH-style SHA-256 fingerprint of a host key: `SHA256:<base64>` over
    /// the key's SSH wire encoding, nil when that cannot be read.
    public static func fingerprint(of key: NIOSSHPublicKey) -> String? {
        SSHHostPublicKey.wireBlob(of: key).map(fingerprint(ofWireBlob:))
    }

    static func fingerprint(ofWireBlob blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        let base64 = Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:\(base64)"
    }

    /// Compares a presented key with the pin. A pin recorded before full
    /// keys were stored gains the key here, when the presented key hashes to
    /// the pinned fingerprint. The fingerprint is a SHA-256 over these exact
    /// bytes, so storing the key during host-key validation, before the
    /// connection finishes, trusts nothing the pin did not already trust.
    public func evaluate(host: String, port: Int, key: SSHHostPublicKey) -> Decision {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var entries = readEntries()
        let id = Self.key(host: host, port: port)
        let presented = key.fingerprint
        if var stored = entries[id] {
            guard stored.fingerprint == presented else { return .mismatch(stored: stored.fingerprint) }
            // Rewrite only to add the missing key: a trusted connect otherwise
            // leaves the file alone.
            if stored.key == nil, Self.canWriteKeyLine(host: host) {
                stored.key = key
                entries[id] = stored
                // The pin counts without it, and the next connect tries again.
                _ = writeEntries(entries)
            }
            return .trusted
        }
        return .unknown
    }

    /// Pins `fingerprint` for a server without a pin, or in place of
    /// `replaced`: the person agreed to a new or a changed key, or a setting
    /// or file of theirs did. Nothing changes when another key has been
    /// pinned meanwhile, which is not the one they were asked about: the next
    /// connect reports that one. Returns why the key could not be saved.
    ///
    /// A stored full key is kept only if it is the key this fingerprint
    /// names; otherwise the export would still pin the replaced key. The next
    /// connect stores the new key in full.
    @discardableResult
    public func trust(
        host: String, port: Int, fingerprint: String, replacing replaced: String? = nil, on date: Date = .now
    ) -> DriverError? {
        guard ServerAddressRule.allows(host) else { return .sshHostNotAllowed }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let file = readFile()
        var entries = file.entries
        let id = Self.key(host: host, port: port)
        if let pinned = entries[id]?.fingerprint, pinned != fingerprint, pinned != replaced { return nil }
        let kept = entries[id].flatMap { $0.fingerprint == fingerprint ? $0.key : nil }
        entries[id] = Entry(
            host: host, port: port, fingerprint: fingerprint, key: kept,
            added: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)))
        return writeEntries(entries, removed: file.removed.subtracting([Server(host: host, port: port)]))
    }

    /// A server of the list, for a person to look through.
    public struct TrustedServer: Sendable, Hashable, Identifiable {
        public let host: String
        public let port: Int
        /// Nil until a connection has shown the whole key.
        public let keyType: String?
        public let fingerprint: String
        /// Nil for a server trusted before dates were kept.
        public let added: Date?

        public var id: String { "\(host):\(port)" }

        public init(host: String, port: Int, keyType: String?, fingerprint: String, added: Date?) {
            self.host = host
            self.port = port
            self.keyType = keyType
            self.fingerprint = fingerprint
            self.added = added
        }
    }

    public func trustedServers() -> [TrustedServer] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return Self.sorted(readEntries()).map {
            TrustedServer(host: $0.host, port: $0.port, keyType: $0.key?.typeName, fingerprint: $0.fingerprint, added: $0.added)
        }
    }

    /// Forgets the server: the next connection to it asks about its key, and
    /// about an outdated algorithm it needs. That it was removed is kept until
    /// its key is trusted again (`wasRemoved`). Returns why it is still there.
    @discardableResult
    public func remove(host: String, port: Int) -> DriverError? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let file = readFile()
        let id = Self.key(host: host, port: port)
        return writeEntries(
            file.entries.filter { $0.key != id }, legacy: file.legacy.filter { $0.key != id },
            removed: file.removed.union([Server(host: host, port: port)]))
    }

    /// Whether the person took the server off the list and has not trusted a
    /// key of it since. Its key is then a question for them, also where a
    /// setting or their own `known_hosts` would answer for a new server.
    func wasRemoved(host: String, port: Int) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return readFile().removed.contains(Server(host: host, port: port))
    }

    /// Throws when the file is there and cannot be read, and for a host that
    /// it cannot hold. The other readers here find no server in such a file,
    /// so every sign-in asks this first.
    func requireReadable(for hosts: [String]) throws {
        guard hosts.allSatisfy(ServerAddressRule.allows) else { throw DriverError.sshHostNotAllowed }
        if let problem = readProblem() { throw problem }
    }

    /// Why the file cannot be read, nil when it can or is not there yet.
    public func readProblem() -> DriverError? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return contents() == nil ? .trustedServersUnreadable(path: path) : nil
    }

    /// The person's own `known_hosts` as it is now.
    func userFile() -> SSHUserKnownHosts? { readUserFile() }

    public func storedFingerprint(host: String, port: Int) -> String? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return readEntries()[Self.key(host: host, port: port)]?.fingerprint
    }

    /// The full key pinned for `host:port`, when the store has it. It always
    /// hashes to `storedFingerprint(host:port:)`.
    func storedKey(host: String, port: Int) -> SSHHostPublicKey? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return readEntries()[Self.key(host: host, port: port)]?.key
    }

    /// The outdated algorithms allowed for `host:port`, empty when none is.
    /// Each one is in the list only because the user allowed that algorithm
    /// for this server.
    public func legacyAlgorithms(host: String, port: Int) -> [String] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return readFile().legacy[Self.key(host: host, port: port)]?.algorithms ?? []
    }

    /// Allows `algorithms` for `host:port`, each replacing an earlier one of
    /// its family. Names outside `SSHLegacyAlgorithm`'s list are ignored.
    /// Returns why they could not be saved.
    @discardableResult
    public func allowLegacyAlgorithms(_ algorithms: [String], host: String, port: Int) -> DriverError? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let file = readFile()
        var legacy = file.legacy
        let id = Self.key(host: host, port: port)
        let record = LegacyRecord(host: host, port: port, algorithms: (legacy[id]?.algorithms ?? []) + algorithms)
        guard !record.algorithms.isEmpty, Self.canWriteKeyLine(host: host) else { return nil }
        legacy[id] = record
        return writeEntries(file.entries, legacy: legacy)
    }

    /// Forgets the outdated algorithms allowed for `host:port`; the host key
    /// pin is kept. Returns why they are still allowed.
    @discardableResult
    public func revokeLegacyAlgorithms(host: String, port: Int) -> DriverError? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard contents() != nil else { return .trustedServersUnreadable(path: path) }
        let file = readFile()
        var legacy = file.legacy
        guard legacy.removeValue(forKey: Self.key(host: host, port: port)) != nil else { return nil }
        return writeEntries(file.entries, legacy: legacy)
    }

    /// The pinned hosts as OpenSSH `known_hosts` lines, `<host pattern>
    /// <algorithm> <base64 key>`, sorted by host and port. The host pattern
    /// follows `put_host_port()` in OpenSSH's misc.c: the bare host for port
    /// 22, including a bare IPv6 address, and `[host]:port` for any other
    /// port (checked with `ssh-keygen -F` from OpenSSH 10.6).
    ///
    /// Left out, so that `ssh` with `StrictHostKeyChecking yes` refuses the
    /// host rather than trusting the wrong key:
    /// - pins with only a fingerprint, which a known_hosts line cannot hold;
    /// - pins to a key `ssh` cannot load (`SSHHostPublicKey.isLoadableByOpenSSH`),
    ///   such as an unknown key type or an RSA key under 1024 bits. The store
    ///   keeps such keys, but `ssh` would skip their line;
    /// - hosts that OpenSSH would read as something other than one literal
    ///   host name, such as a wildcard, a negation, a comma-separated list, an
    ///   `@` marker, a hashed `|` entry or a second field. Only ASCII letters,
    ///   digits and `.-_:%` are written; an internationalized name has to be
    ///   stored in its ASCII (punycode) form to be exported;
    /// - hosts pinned to different fingerprints under names that differ only
    ///   in letter case on the same port. This store keeps them apart, but
    ///   OpenSSH compares host names without regard to case (checked with
    ///   `ssh-keygen -F bastion` against a `Bastion` line), so exporting both
    ///   would let `ssh` accept either key for each name;
    /// - the port-22 line of a name when another port of that name is pinned
    ///   to a different fingerprint but gets no line of its own, for one of
    ///   the reasons above.
    ///
    /// The last rule exists because `ssh` checks a port other than 22 that
    /// has no `[host]:port` line against the bare host line, unless
    /// `HostKeyAlias` is set (`check_host_key()` in OpenSSH's sshconnect.c;
    /// `ssh` from OpenSSH 10.6 logs "checking without port identifier" and
    /// accepts the port-22 key). A `[host]:port` line stops this, whatever
    /// its key type, only when `ssh` can load it: `ssh` then reports a changed
    /// key. A line `ssh` cannot load is skipped with "parse error in hostkeys
    /// file" and the port falls back to the bare line, which is why such
    /// lines are left out above. `ssh-keygen -F` does
    /// not fall back, so only `ssh` itself shows the behaviour. As a result,
    /// a port the store has never pinned is held to the port-22 key by `ssh`,
    /// where this app asks.
    public func openSSHKnownHostsLines() -> [String] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let entries = Self.sorted(readEntries())
        var fingerprintsByName: [String: Set<String>] = [:]
        for entry in entries {
            fingerprintsByName[Self.caseInsensitiveName(entry), default: []].insert(entry.fingerprint)
        }
        let lines: [(entry: Entry, line: String?)] = entries.map { entry in
            guard let key = entry.key, key.isLoadableByOpenSSH,
                  let pattern = Self.knownHostsPattern(host: entry.host, port: entry.port),
                  fingerprintsByName[Self.caseInsensitiveName(entry)]?.count == 1
            else { return (entry, nil) }
            return (entry, "\(pattern) \(key.openSSHString)")
        }

        // Ports other than 22 that `ssh` would check against the bare host
        // line: those where no case of the name got a `[host]:port` line.
        // Ports outside the TCP range are skipped, since no client connects
        // to them.
        var exportedPorts = Set<String>()
        for (entry, line) in lines where line != nil {
            exportedPorts.insert(Self.caseInsensitiveName(entry))
        }
        var fallbackFingerprints: [String: Set<String>] = [:]
        for entry in entries where entry.port != 22 && (1...65535).contains(entry.port)
            && !exportedPorts.contains(Self.caseInsensitiveName(entry)) {
            fallbackFingerprints[entry.host.lowercased(), default: []].insert(entry.fingerprint)
        }

        return lines.compactMap { entry, line in
            guard let line else { return nil }
            if entry.port == 22,
               fallbackFingerprints[entry.host.lowercased()]?.contains(where: { $0 != entry.fingerprint }) == true {
                return nil
            }
            return line
        }
    }

    // MARK: - File format
    //
    // A pin is one line, "host\tport\tfingerprint". Earlier builds split it at
    // the first two tabs and read everything after them as the fingerprint,
    // so this line never gains another field: an older build on the same
    // data folder would see a different fingerprint and report a changed key.
    //
    // The full key of a pinned host is a second line,
    // "host\tkey\tport\talgorithm\tbase64-wire-blob". Its second field is not
    // a number, so earlier builds skip it, and drop it when they rewrite the
    // file; the next connect that presents the pinned key adds it back.
    //
    // A key line counts only when its algorithm matches the blob and the blob
    // hashes to the pin's fingerprint. A damaged, stale or orphaned key line
    // therefore leaves the host pinned by its fingerprint alone and never pins
    // a host by itself. Lines that parse as neither are skipped, as before, and
    // every write replaces the whole file atomically.
    //
    // When the person agreed to the key is a line
    // "host\tadded\tport\tseconds-since-1970", with the same consequences for
    // earlier builds. A pin without one has no date.
    //
    // The outdated algorithms allowed for a server are another kind of line,
    // "host\tlegacy\tport\tname,name", which earlier builds skip for the same
    // reason and drop when they rewrite the file; the next connect then asks
    // again. It stands without a pin, since a server that shares no algorithm
    // with ssh fails before it shows a host key, and it pins nothing.
    //
    // A server that was taken off the list is a line "host\tremoved\tport",
    // with the same consequences for earlier builds.

    private struct Entry {
        let host: String
        let port: Int
        let fingerprint: String
        /// Set only when `key.fingerprint == fingerprint`.
        var key: SSHHostPublicKey?
        var added: Date?
    }

    private static let keyLineMarker = "key"
    private static let addedLineMarker = "added"
    private static let legacyLineMarker = "legacy"
    private static let removedLineMarker = "removed"

    private struct Server: Hashable {
        let host: String
        let port: Int
    }

    /// The outdated algorithms allowed for one server, at most one per
    /// family, in the order of `SSHLegacyAlgorithmFamily.allCases`.
    private struct LegacyRecord {
        let host: String
        let port: Int
        let algorithms: [String]

        init(host: String, port: Int, algorithms: [String]) {
            self.host = host
            self.port = port
            var byFamily: [SSHLegacyAlgorithmFamily: String] = [:]
            for name in algorithms {
                if let family = SSHLegacyAlgorithm.family(of: name) { byFamily[family] = name }
            }
            self.algorithms = SSHLegacyAlgorithmFamily.allCases.compactMap { byFamily[$0] }
        }
    }

    private static func key(host: String, port: Int) -> String { "\(host):\(port)" }

    /// The file as it is, empty while there is none; nil when it cannot be
    /// read or is not UTF-8.
    private func contents() -> String? {
        do {
            return String(data: try Data(contentsOf: fileURL), encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return ""
        } catch {
            return nil
        }
    }

    private func readEntries() -> [String: Entry] { readFile().entries }

    private func readFile() -> (entries: [String: Entry], legacy: [String: LegacyRecord], removed: Set<Server>) {
        guard let text = contents() else { return ([:], [:], []) }
        var out: [String: Entry] = [:]
        var keys: [String: SSHHostPublicKey] = [:]
        var legacy: [String: LegacyRecord] = [:]
        var dates: [String: Date] = [:]
        var removed: Set<Server> = []
        for line in text.split(separator: "\n") {
            if let (id, key) = Self.parseKeyLine(line) {
                keys[id] = key
                continue
            }
            if let record = Self.parseLegacyLine(line) {
                legacy[Self.key(host: record.host, port: record.port)] = record
                continue
            }
            if let (id, date) = Self.parseAddedLine(line) {
                dates[id] = date
                continue
            }
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3, parts[1] == Self.removedLineMarker, let port = Int(parts[2]) {
                removed.insert(Server(host: String(parts[0]), port: port))
                continue
            }
            guard parts.count == 3, let port = Int(parts[1]) else { continue }
            let host = String(parts[0])
            out[Self.key(host: host, port: port)] = Entry(host: host, port: port, fingerprint: String(parts[2]), key: nil)
        }
        for (id, key) in keys where out[id]?.fingerprint == key.fingerprint {
            out[id]?.key = key
        }
        for (id, date) in dates { out[id]?.added = date }
        return (out, legacy, removed)
    }

    /// "host\tlegacy\tport\tname,name". Names outside
    /// `SSHLegacyAlgorithm`'s list are dropped, and a line left with none
    /// is skipped.
    private static func parseLegacyLine(_ line: Substring) -> LegacyRecord? {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[1] == legacyLineMarker, let port = Int(parts[2]) else { return nil }
        let record = LegacyRecord(
            host: String(parts[0]), port: port, algorithms: parts[3].split(separator: ",").map(String.init))
        return record.algorithms.isEmpty ? nil : record
    }

    private static func parseAddedLine(_ line: Substring) -> (id: String, date: Date)? {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[1] == addedLineMarker, let port = Int(parts[2]), let seconds = Int(parts[3])
        else { return nil }
        return (Self.key(host: String(parts[0]), port: port), Date(timeIntervalSince1970: Double(seconds)))
    }

    private static func parseKeyLine(_ line: Substring) -> (id: String, key: SSHHostPublicKey)? {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[1] == keyLineMarker, let port = Int(parts[2]),
              let blob = Data(base64Encoded: String(parts[4])),
              let key = SSHHostPublicKey(wireBlob: blob), key.algorithm == parts[3]
        else { return nil }
        return (Self.key(host: String(parts[0]), port: port), key)
    }

    /// A host with a tab or line break cannot be written back as the same
    /// host; it keeps its fingerprint pin only.
    private static func canWriteKeyLine(host: String) -> Bool {
        !host.isEmpty && !host.contains(where: { $0 == "\t" || $0.isNewline })
    }

    private static func sorted(_ entries: [String: Entry]) -> [Entry] {
        entries.values.sorted { ($0.host, $0.port) < ($1.host, $1.port) }
    }

    private static func caseInsensitiveName(_ entry: Entry) -> String {
        key(host: entry.host.lowercased(), port: entry.port)
    }

    private static let literalHostCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:%")

    private static func knownHostsPattern(host: String, port: Int) -> String? {
        guard !host.isEmpty, host.allSatisfy(literalHostCharacters.contains), (1...65535).contains(port) else {
            return nil
        }
        return port == 22 ? host : "[\(host)]:\(port)"
    }

    /// Writes `entries`, keeping the outdated-algorithm records and the
    /// removed servers the file holds unless `legacy` and `removed` replace
    /// them. A file that cannot be read is left as it is, since what it holds
    /// would be lost. Returns why nothing was written.
    private func writeEntries(
        _ entries: [String: Entry], legacy: [String: LegacyRecord]? = nil, removed: Set<Server>? = nil
    ) -> DriverError? {
        guard contents() != nil else { return .trustedServersUnreadable(path: path) }
        let file = readFile()
        let legacy = legacy ?? file.legacy
        let removed = removed ?? file.removed
        var lines: [String] = []
        for entry in Self.sorted(entries) {
            lines.append("\(entry.host)\t\(entry.port)\t\(entry.fingerprint)")
            if let added = entry.added, Self.canWriteKeyLine(host: entry.host) {
                let seconds = String(Int(added.timeIntervalSince1970))
                lines.append([entry.host, Self.addedLineMarker, String(entry.port), seconds].joined(separator: "\t"))
            }
            if let key = entry.key, Self.canWriteKeyLine(host: entry.host) {
                let fields = [entry.host, Self.keyLineMarker, String(entry.port), key.algorithm,
                              key.wireBlob.base64EncodedString()]
                lines.append(fields.joined(separator: "\t"))
            }
        }
        for record in legacy.values.sorted(by: { ($0.host, $0.port) < ($1.host, $1.port) })
        where Self.canWriteKeyLine(host: record.host) && !record.algorithms.isEmpty {
            lines.append([record.host, Self.legacyLineMarker, String(record.port),
                          record.algorithms.joined(separator: ",")].joined(separator: "\t"))
        }
        for server in removed.sorted(by: { ($0.host, $0.port) < ($1.host, $1.port) })
        where Self.canWriteKeyLine(host: server.host) {
            lines.append([server.host, Self.removedLineMarker, String(server.port)].joined(separator: "\t"))
        }
        do {
            try (lines.joined(separator: "\n") + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return .trustedServersNotSaved(path: path, reason: error.localizedDescription)
        }
    }
}

/// SwiftNIO SSH host key delegate that accepts only the key pinned in a
/// `KnownHostsStore`. Keeps what it refused so the caller can raise a precise
/// `DriverError.sshHostKeyChanged` or `sshHostKeyUnknown`.
final class PinnedHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let store: KnownHostsStore
    private let host: String
    private let port: Int
    private let lock = NSLock()
    private var capturedMismatch: (stored: String, presented: String)?

    init(store: KnownHostsStore, host: String, port: Int) {
        self.store = store
        self.host = host
        self.port = port
    }

    private var capturedUnreadableKey = false
    private var capturedUnknown: SSHHostPublicKey?

    /// The key of a server that has none pinned.
    var unknownKey: SSHHostPublicKey? {
        lock.lock()
        defer { lock.unlock() }
        return capturedUnknown
    }

    /// Whether the server presented a host key whose wire encoding could
    /// not be read, which fails the check.
    var unreadableKey: Bool {
        lock.lock()
        defer { lock.unlock() }
        return capturedUnreadableKey
    }

    var mismatch: (stored: String, presented: String)? {
        lock.lock()
        defer { lock.unlock() }
        return capturedMismatch
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        validate(SSHHostPublicKey(hostKey), promise: validationCompletePromise)
    }

    /// The check of a presented key, nil when its wire encoding could not
    /// be read. Such a key fails the check without touching the store: a
    /// fingerprint of no bytes would be asked about, or reported as a changed
    /// key, for a key that was never seen.
    func validate(_ key: SSHHostPublicKey?, promise validationCompletePromise: EventLoopPromise<Void>) {
        guard let key else {
            lock.lock()
            capturedUnreadableKey = true
            lock.unlock()
            validationCompletePromise.fail(UnreadableHostKey())
            return
        }
        switch store.evaluate(host: host, port: port, key: key) {
        case .trusted:
            validationCompletePromise.succeed(())
        case .unknown:
            lock.lock()
            capturedUnknown = key
            lock.unlock()
            validationCompletePromise.fail(HostKeyMismatch())
        case let .mismatch(stored):
            lock.lock()
            capturedMismatch = (stored, key.fingerprint)
            lock.unlock()
            validationCompletePromise.fail(HostKeyMismatch())
        }
    }
}

private struct HostKeyMismatch: Error {}
private struct UnreadableHostKey: Error {}
