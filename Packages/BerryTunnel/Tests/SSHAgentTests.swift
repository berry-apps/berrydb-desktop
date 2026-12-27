import BerryDriverTestKit
import Crypto
import Darwin
import Foundation
import Security
import Testing
import _CryptoExtras

@testable import BerryTunnel

// MARK: - Helpers

private func decodedKey(_ type: String) throws -> SSHPrivateKey {
    guard case .decoded(let key) = try SSHPrivateKey.prepare(
        fileContents: try OpenSSHKeyFixtures.unencrypted(type), passphrase: nil)
    else { throw SSHKeyError.malformed }
    return key
}

/// Reads the SSH `string`, `uint32`, `byte` and `boolean` encodings of RFC
/// 4251 section 5 back out of an agent reply.
private struct Reader {
    let bytes: [UInt8]
    var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { offset == bytes.count }

    mutating func byte() throws -> UInt8 {
        try #require(offset < bytes.count)
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint32() throws -> Int {
        try #require(bytes.count - offset >= 4)
        defer { offset += 4 }
        return bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
    }

    mutating func string() throws -> [UInt8] {
        let length = try uint32()
        try #require(bytes.count - offset >= length)
        defer { offset += length }
        return Array(bytes[offset..<offset + length])
    }
}

private func string(_ text: String) -> [UInt8] { SSHWire.string(Array(text.utf8)) }

/// A host key made in the test, which signs the session identifier the way
/// a server signs the exchange hash, through CryptoKit rather than the code
/// under test.
private enum TestHostKey {
    case ed25519(Curve25519.Signing.PrivateKey)
    case p256(P256.Signing.PrivateKey)
    case p384(P384.Signing.PrivateKey)
    case p521(P521.Signing.PrivateKey)
    case rsa(_RSA.Signing.PrivateKey, algorithm: String)

    static let all: [TestHostKey] = [
        .ed25519(Curve25519.Signing.PrivateKey()), .p256(P256.Signing.PrivateKey()),
        .p384(P384.Signing.PrivateKey()), .p521(P521.Signing.PrivateKey()),
        .rsa(rsaHostKey, algorithm: "rsa-sha2-512"), .rsa(rsaHostKey, algorithm: "rsa-sha2-256"),
        .rsa(rsaHostKey, algorithm: "ssh-rsa"),
    ]

    static let rsaHostKey = try! _RSA.Signing.PrivateKey(keySize: .bits2048)

    var blob: [UInt8] {
        switch self {
        case .ed25519(let key):
            return string("ssh-ed25519") + SSHWire.string(Array(key.publicKey.rawRepresentation))
        case .p256(let key):
            return string("ecdsa-sha2-nistp256") + string("nistp256")
                + SSHWire.string(Array(key.publicKey.x963Representation))
        case .p384(let key):
            return string("ecdsa-sha2-nistp384") + string("nistp384")
                + SSHWire.string(Array(key.publicKey.x963Representation))
        case .p521(let key):
            return string("ecdsa-sha2-nistp521") + string("nistp521")
                + SSHWire.string(Array(key.publicKey.x963Representation))
        case .rsa(let key, _):
            let primitives = try! key.publicKey.getKeyPrimitives()
            return string("ssh-rsa") + SSHWire.mpint(Array(primitives.publicExponent))
                + SSHWire.mpint(Array(primitives.modulus))
        }
    }

    func sign(_ data: [UInt8]) throws -> [UInt8] {
        func ecdsa(_ name: String, _ raw: Data) -> [UInt8] {
            let half = raw.count / 2
            return string(name) + SSHWire.string(SSHWire.mpint(Array(raw.prefix(half))) + SSHWire.mpint(Array(raw.suffix(half))))
        }
        switch self {
        case .ed25519(let key):
            return string("ssh-ed25519") + SSHWire.string(Array(try key.signature(for: data)))
        case .p256(let key):
            return ecdsa("ecdsa-sha2-nistp256", try key.signature(for: data).rawRepresentation)
        case .p384(let key):
            return ecdsa("ecdsa-sha2-nistp384", try key.signature(for: data).rawRepresentation)
        case .p521(let key):
            return ecdsa("ecdsa-sha2-nistp521", try key.signature(for: data).rawRepresentation)
        case .rsa(let key, let algorithm):
            let signature: _RSA.Signing.RSASignature
            switch algorithm {
            case "rsa-sha2-512": signature = try key.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5)
            case "rsa-sha2-256": signature = try key.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5)
            default: signature = try key.signature(for: Insecure.SHA1.hash(data: data), padding: .insecurePKCS1v1_5)
            }
            return string(algorithm) + SSHWire.string(Array(signature.rawRepresentation))
        }
    }
}

/// An `SSH_MSG_USERAUTH_REQUEST` for public key sign-in, as ssh asks the
/// agent to sign it (RFC 4252 section 7; the host-bound variant adds the
/// server's host key, section 3.1 of PROTOCOL of OpenSSH 10.6p1,
/// "publickey-hostbound-v00@openssh.com").
private func userauthRequest(
    session: [UInt8], user: String, algorithm: String, keyBlob: [UInt8], hostBoundTo hostKey: [UInt8]? = nil,
    service: String = "ssh-connection"
) -> [UInt8] {
    var data = SSHWire.string(session) + [50] + string(user) + string(service)
    data += string(hostKey == nil ? "publickey" : "publickey-hostbound-v00@openssh.com") + [1]
    data += string(algorithm) + SSHWire.string(keyBlob)
    if let hostKey { data += SSHWire.string(hostKey) }
    return data
}

// The wire messages are built one part at a time: a single chain of `+`
// over byte arrays exceeds the type checker's time limit on Swift 6.1.
private func sessionBind(hostKey: [UInt8], session: [UInt8], signature: [UInt8], forwarding: Bool = false) -> [UInt8] {
    var data: [UInt8] = [27]
    data += string("session-bind@openssh.com")
    data += SSHWire.string(hostKey)
    data += SSHWire.string(session)
    data += SSHWire.string(signature)
    data.append(forwarding ? 1 : 0)
    return data
}

private func signRequest(keyBlob: [UInt8], data: [UInt8], flags: Int = 0) -> [UInt8] {
    [13] + SSHWire.string(keyBlob) + SSHWire.string(data) + SSHWire.uint32(flags)
}

/// Checks a signature blob the agent returned against the key's public half,
/// through CryptoKit and `_CryptoExtras` as `expectSignsForPublicKey` does.
private func expectValidSignature(_ blob: [UInt8], of data: [UInt8], by key: SSHPrivateKey, algorithm: String) throws {
    var reader = Reader(blob)
    #expect(String(decoding: try reader.string(), as: UTF8.self) == algorithm)
    let signature = try reader.string()
    #expect(reader.isAtEnd)
    let message = Data(data)
    let other = Data("another message".utf8)
    func ecdsaRaw(_ length: Int) throws -> Data {
        var inner = Reader(signature)
        func padded(_ value: [UInt8]) -> [UInt8] {
            let trimmed = Array(value.drop { $0 == 0 })
            return [UInt8](repeating: 0, count: max(0, length - trimmed.count)) + trimmed
        }
        let r = padded(try inner.string())
        let s = padded(try inner.string())
        #expect(inner.isAtEnd)
        return Data(r + s)
    }
    switch key.material {
    case .ed25519(_, let publicKey):
        let verifying = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        #expect(verifying.isValidSignature(signature, for: message))
        #expect(!verifying.isValidSignature(signature, for: other))
    case .ecdsa(.p256, _, let point):
        let verifying = try P256.Signing.PublicKey(x963Representation: point)
        let parsed = try P256.Signing.ECDSASignature(rawRepresentation: try ecdsaRaw(32))
        #expect(verifying.isValidSignature(parsed, for: message))
        #expect(!verifying.isValidSignature(parsed, for: other))
    case .ecdsa(.p384, _, let point):
        let verifying = try P384.Signing.PublicKey(x963Representation: point)
        let parsed = try P384.Signing.ECDSASignature(rawRepresentation: try ecdsaRaw(48))
        #expect(verifying.isValidSignature(parsed, for: message))
        #expect(!verifying.isValidSignature(parsed, for: other))
    case .ecdsa(.p521, _, let point):
        let verifying = try P521.Signing.PublicKey(x963Representation: point)
        let parsed = try P521.Signing.ECDSASignature(rawRepresentation: try ecdsaRaw(66))
        #expect(verifying.isValidSignature(parsed, for: message))
        #expect(!verifying.isValidSignature(parsed, for: other))
    case .rsa(let rsa):
        let verifying = try _RSA.Signing.PublicKey(n: rsa.modulus, e: rsa.publicExponent)
        #expect(signature.count == rsa.modulus.count)
        let parsed = _RSA.Signing.RSASignature(rawRepresentation: signature)
        switch algorithm {
        case "rsa-sha2-512":
            #expect(verifying.isValidSignature(parsed, for: SHA512.hash(data: message), padding: .insecurePKCS1v1_5))
            #expect(!verifying.isValidSignature(parsed, for: SHA256.hash(data: message), padding: .insecurePKCS1v1_5))
        case "rsa-sha2-256":
            #expect(verifying.isValidSignature(parsed, for: SHA256.hash(data: message), padding: .insecurePKCS1v1_5))
            #expect(!verifying.isValidSignature(parsed, for: SHA512.hash(data: message), padding: .insecurePKCS1v1_5))
        default:
            #expect(verifying.isValidSignature(
                parsed, for: Insecure.SHA1.hash(data: message), padding: .insecurePKCS1v1_5))
            #expect(!verifying.isValidSignature(
                parsed, for: Insecure.SHA1.hash(data: other), padding: .insecurePKCS1v1_5))
        }
    }
}

// MARK: - Framing

@Suite("SSH agent framing")
struct SSHAgentFramingTests {
    @Test func aFrameIsALengthThenThePayload() throws {
        #expect(SSHAgentFrames.frame([11]) == [0, 0, 0, 1, 11])
        var frames = SSHAgentFrames()
        frames.append([0, 0, 0, 1, 11, 0, 0, 0, 2, 13])
        #expect(try frames.next() == [11])
        #expect(try frames.next() == nil)
        frames.append([7])
        #expect(try frames.next() == [13, 7])
        #expect(try frames.next() == nil)
    }

    @Test func aFrameArrivingByteByByteIsReadOnceComplete() throws {
        var frames = SSHAgentFrames()
        for byte in SSHAgentFrames.frame([12, 1, 2, 3]).dropLast() {
            frames.append([byte])
            #expect(try frames.next() == nil)
        }
        frames.append([3])
        #expect(try frames.next() == [12, 1, 2, 3])
    }

    @Test func anEmptyFrameIsRefused() {
        var frames = SSHAgentFrames()
        frames.append([0, 0, 0, 0])
        #expect(throws: SSHAgentFrames.Malformed.self) { try frames.next() }
    }

    /// OpenSSH's agent refuses a message longer than 256 KiB
    /// (`AGENT_MAX_LEN` in ssh-agent.c of OpenSSH 10.6p1); the length alone
    /// is enough to refuse it, before any of the payload arrives.
    @Test func aFrameLongerThanTheLimitIsRefusedFromItsLength() throws {
        var frames = SSHAgentFrames()
        frames.append(SSHWire.uint32(SSHAgentFrames.maximumLength))
        #expect(try frames.next() == nil)
        var tooLong = SSHAgentFrames()
        tooLong.append(SSHWire.uint32(SSHAgentFrames.maximumLength + 1))
        #expect(throws: SSHAgentFrames.Malformed.self) { try tooLong.next() }
        var huge = SSHAgentFrames()
        huge.append([0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: SSHAgentFrames.Malformed.self) { try huge.next() }
    }
}

// MARK: - Signatures

@Suite("SSH agent signatures")
struct SSHAgentSignatureTests {
    @Test(arguments: [
        ("ed25519", 0, "ssh-ed25519"), ("ecdsa-p256", 0, "ecdsa-sha2-nistp256"),
        ("ecdsa-p384", 0, "ecdsa-sha2-nistp384"), ("ecdsa-p521", 0, "ecdsa-sha2-nistp521"),
        ("rsa", 2, "rsa-sha2-256"), ("rsa", 4, "rsa-sha2-512"), ("rsa", 0, "ssh-rsa"),
    ])
    func eachKeyTypeSignsWithTheAlgorithmItsFlagsName(type: String, flags: Int, algorithm: String) throws {
        let key = try decodedKey(type)
        #expect(SSHAgentSigner.algorithm(for: key, flags: UInt32(flags)) == algorithm)
        let data = Array("data to sign \(type) \(flags)".utf8)
        let blob = try SSHAgentSigner.signature(of: data, with: key, flags: UInt32(flags))
        try expectValidSignature(blob, of: data, by: key, algorithm: algorithm)
    }

    /// The decoder admits RSA keys from 1024 bits, the floor OpenSSH also
    /// enforces (`SSHPrivateKey.minimumRSAModulusBits`), and every key
    /// fixture is 3072 bits. The agent signs at that floor and at 2048 and
    /// 4096 bits, the common sizes, so a key the decoder admits does not
    /// fail only once ssh asks for a signature.
    @Test(arguments: [1024, 2048, 4096])
    func anRSAKeyOfAnotherSizeThanTheFixturesSigns(bits: Int) throws {
        let directory = NSTemporaryDirectory() + "berry-agent-rsa-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/id_rsa"
        _ = try LocalSSHServer.run(
            "/usr/bin/ssh-keygen", ["-q", "-t", "rsa", "-b", String(bits), "-N", "", "-C", "test", "-f", path])
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try Data(contentsOf: URL(fileURLWithPath: path)), passphrase: nil),
            case .rsa(let rsa) = key.material
        else {
            Issue.record("not a decoded RSA key")
            return
        }
        #expect(rsa.modulus.count * 8 == bits)
        let requests: [(flags: UInt32, algorithm: String)] = [
            (SSHAgentSigner.rsaSHA512, "rsa-sha2-512"), (SSHAgentSigner.rsaSHA256, "rsa-sha2-256"),
        ]
        for (flags, algorithm) in requests {
            let data = Array("data to sign \(bits) \(flags)".utf8)
            let blob = try SSHAgentSigner.signature(of: data, with: key, flags: flags)
            try expectValidSignature(blob, of: data, by: key, algorithm: algorithm)
        }
    }

    /// Flag 1 is reserved and 6 names two hashes at once; a key other than
    /// RSA takes no flags (draft-ietf-sshm-ssh-agent, "Signature flags").
    @Test(arguments: [("rsa", 1), ("rsa", 6), ("rsa", 8), ("ed25519", 2), ("ecdsa-p256", 4)])
    func flagsThatNameNoAlgorithmOfTheKeyAreRefused(type: String, flags: Int) throws {
        let key = try decodedKey(type)
        #expect(SSHAgentSigner.algorithm(for: key, flags: UInt32(flags)) == nil)
        #expect(throws: (any Error).self) { try SSHAgentSigner.signature(of: [1, 2, 3], with: key, flags: UInt32(flags)) }
    }

    @Test(arguments: 0..<TestHostKey.all.count)
    func aHostKeySignatureOverTheSessionIsVerified(index: Int) throws {
        let host = TestHostKey.all[index]
        let session = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let signature = try host.sign(session)
        #expect(SSHHostKeySignature.isValid(signature, of: session, by: host.blob))
        #expect(!SSHHostKeySignature.isValid(signature, of: session.reversed(), by: host.blob))
        // Another key of the same type does not verify it.
        let other = TestHostKey.all.first { $0.blob != host.blob && $0.blob.prefix(15) == host.blob.prefix(15) }
        if let other { #expect(!SSHHostKeySignature.isValid(signature, of: session, by: other.blob)) }
    }

    @Test func aSignatureWhoseAlgorithmDoesNotFitTheHostKeyIsRefused() throws {
        let ed = Curve25519.Signing.PrivateKey()
        let session = Array("session".utf8)
        let signature = try TestHostKey.ed25519(ed).sign(session)
        let p256 = TestHostKey.p256(P256.Signing.PrivateKey())
        #expect(!SSHHostKeySignature.isValid(signature, of: session, by: p256.blob))
        #expect(!SSHHostKeySignature.isValid([], of: session, by: TestHostKey.ed25519(ed).blob))
        #expect(!SSHHostKeySignature.isValid(signature + [0], of: session, by: TestHostKey.ed25519(ed).blob))
    }

    /// A host certificate (PROTOCOL.certkeys of OpenSSH 10.0p1) carries the
    /// plain key, which signs the exchange; the plain key is what is pinned.
    @Test func aHostCertificateIsReadAsItsPlainKey() throws {
        let key = Curve25519.Signing.PrivateKey()
        let plain = TestHostKey.ed25519(key).blob
        let certificate = string("ssh-ed25519-cert-v01@openssh.com") + SSHWire.string([UInt8](repeating: 7, count: 32))
            + SSHWire.string(Array(key.publicKey.rawRepresentation)) + [UInt8](repeating: 0, count: 8)
            + SSHWire.uint32(2) + string("host") + SSHWire.string([]) + [UInt8](repeating: 0, count: 16)
            + SSHWire.string([]) + SSHWire.string([]) + SSHWire.string([]) + SSHWire.string(plain)
            + SSHWire.string([1, 2, 3])
        #expect(SSHHostKeySignature.plainKey(of: certificate) == plain)
        #expect(SSHHostKeySignature.plainKey(of: plain) == plain)
        let session = Array("session".utf8)
        let signature = try TestHostKey.ed25519(key).sign(session)
        #expect(SSHHostKeySignature.isValid(signature, of: session, by: certificate))
    }
}

// MARK: - Session

private final class SeenKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var added: [SSHHostPublicKey] = []
    func add(_ key: SSHHostPublicKey) { lock.withLock { added.append(key) } }
    var keys: [SSHHostPublicKey] { lock.withLock { added } }
}

@Suite("SSH agent session")
struct SSHAgentSessionTests {
    let key: SSHPrivateKey
    let host = Curve25519.Signing.PrivateKey()
    let session = (0..<32).map { _ in UInt8.random(in: 0...255) }

    init() throws {
        key = try decodedKey("ed25519")
    }

    var hostBlob: [UInt8] { TestHostKey.ed25519(host).blob }

    func makeSession(
        user: String = "berry", key: SSHPrivateKey? = nil, allowsSHA1SignIn: Bool = false, trusts: Bool = true
    ) -> SSHAgentSession {
        SSHAgentSession(hop: SSHAgentHop(
            username: user, key: key ?? self.key, allowsSHA1SignIn: allowsSHA1SignIn, trustsHostKey: { _ in trusts }))
    }

    func bind(_ agent: SSHAgentSession) throws -> [UInt8] {
        agent.response(to: sessionBind(hostKey: hostBlob, session: session, signature: try TestHostKey.ed25519(host).sign(session)))
    }

    func validRequest(algorithm: String = "ssh-ed25519", hostBound: Bool = false) -> [UInt8] {
        userauthRequest(
            session: session, user: "berry", algorithm: algorithm, keyBlob: key.publicKeyBlob,
            hostBoundTo: hostBound ? hostBlob : nil)
    }

    @Test func theIdentitiesAreTheHopsKeyAlone() throws {
        let answer = makeSession().response(to: [11])
        var reader = Reader(answer)
        #expect(try reader.byte() == 12)
        #expect(try reader.uint32() == 1)
        #expect(try reader.string() == key.publicKeyBlob)
        _ = try reader.string()
        #expect(reader.isAtEnd)
    }

    @Test(arguments: [false, true])
    func aBoundSessionGetsTheSignatureOfItsUserauthRequest(hostBound: Bool) throws {
        let agent = makeSession()
        #expect(try bind(agent) == [6])
        let data = validRequest(hostBound: hostBound)
        let reply = agent.response(to: signRequest(keyBlob: key.publicKeyBlob, data: data))
        var reader = Reader(reply)
        #expect(try reader.byte() == 14)
        try expectValidSignature(try reader.string(), of: data, by: key, algorithm: "ssh-ed25519")
        #expect(reader.isAtEnd)
    }

    /// ssh asks with the plain key for a sign-in that names the certificate.
    /// The plain key itself, SHA-1 and another certificate are not signed.
    @Test(arguments: [("ed25519", 0, "ssh-ed25519"), ("rsa-2048", 2, "rsa-sha2-256"), ("rsa-2048", 4, "rsa-sha2-512")])
    func onlyTheCertificateIsSignedInWith(type: String, flags: Int, algorithm: String) async throws {
        let files = try SSHTestCertificates()
        let path = try files.makeKey("me", type: type)
        let certificate = try SSHCertificate.read(atPath: try files.sign("me"))
        let other = try SSHCertificate.read(atPath: try files.sign("me", identity: "other"))
        let own = try await SSHTunnel.loadPrivateKey(atPath: path, passphrase: nil)
        let identity = SSHIdentity(signer: .file(own), certificate: certificate)
        func reply(_ name: String, _ blob: [UInt8], flags: Int) throws -> [UInt8] {
            let agent = SSHAgentSession(hop: SSHAgentHop(
                username: "berry", identity: identity, allowsSHA1SignIn: true, trustsHostKey: { _ in true }))
            #expect(try bind(agent) == [6])
            let data = userauthRequest(
                session: session, user: "berry", algorithm: name, keyBlob: blob, hostBoundTo: hostBlob)
            return agent.response(to: signRequest(keyBlob: own.publicKeyBlob, data: data, flags: flags))
        }
        let name = algorithm + SSHCertificate.suffix
        let signed = try reply(name, certificate.blob, flags: flags)
        #expect(signed.first == 14)
        #expect(try reply(name, other.blob, flags: flags) == [5])
        #expect(try reply(algorithm, own.publicKeyBlob, flags: flags) == [5])
        #expect(try reply(name, own.publicKeyBlob, flags: flags) == [5])
        guard type.hasPrefix("rsa") else { return }
        #expect(try reply("ssh-rsa" + SSHCertificate.suffix, certificate.blob, flags: 0) == [5])
        #expect(try reply("ssh-rsa", own.publicKeyBlob, flags: 0) == [5])
    }

    @Test(arguments: [(2, "rsa-sha2-256"), (4, "rsa-sha2-512"), (0, "ssh-rsa")])
    func anRSAKeySignsWithTheAlgorithmOfTheFlags(flags: Int, algorithm: String) throws {
        let rsa = try decodedKey("rsa")
        let agent = makeSession(key: rsa, allowsSHA1SignIn: true)
        #expect(try bind(agent) == [6])
        let data = userauthRequest(session: session, user: "berry", algorithm: algorithm, keyBlob: rsa.publicKeyBlob)
        var reader = Reader(agent.response(to: signRequest(keyBlob: rsa.publicKeyBlob, data: data, flags: flags)))
        #expect(try reader.byte() == 14)
        try expectValidSignature(try reader.string(), of: data, by: rsa, algorithm: algorithm)
    }

    /// A SHA-1 `ssh-rsa` signature (flags 0) is made only for a server the
    /// user allowed SHA-1 sign-in for, whatever the ssh configuration says;
    /// SHA-2 signatures and other key types are not affected.
    @Test func anRSAKeySignsWithSHA1OnlyForAServerAllowedIt() throws {
        let rsa = try decodedKey("rsa")
        func reply(allowed: Bool, flags: Int, algorithm: String) throws -> [UInt8] {
            let agent = makeSession(key: rsa, allowsSHA1SignIn: allowed)
            #expect(try bind(agent) == [6])
            let data = userauthRequest(session: session, user: "berry", algorithm: algorithm, keyBlob: rsa.publicKeyBlob)
            return agent.response(to: signRequest(keyBlob: rsa.publicKeyBlob, data: data, flags: flags))
        }
        #expect(try reply(allowed: false, flags: 0, algorithm: "ssh-rsa") == [5])
        #expect(try reply(allowed: true, flags: 0, algorithm: "ssh-rsa").first == 14)
        #expect(try reply(allowed: false, flags: 2, algorithm: "rsa-sha2-256").first == 14)
        #expect(try reply(allowed: false, flags: 4, algorithm: "rsa-sha2-512").first == 14)

        let agent = makeSession()
        #expect(try bind(agent) == [6])
        #expect(agent.response(to: signRequest(keyBlob: key.publicKeyBlob, data: validRequest())).first == 14)
    }

    /// The person's agent is asked for the same signatures and no others:
    /// after a verified bind, for the hop's user and key, with SHA-2.
    @Test func aKeyOfThePersonsAgentSignsOnlyTheSignIn() throws {
        let rsa = try decodedKey("rsa")
        let fake = try FakeSSHAgent.holding([key, rsa])
        let outcome = SSHAgentOutcome()
        let agent = SSHAgentSession(hop: SSHAgentHop(
            username: "berry", identity: try fake.identity(1), allowsSHA1SignIn: true, outcome: outcome,
            trustsHostKey: { _ in true }))
        let asked = fake.requests.count
        func reply(user: String = "berry", blob: [UInt8], flags: Int, algorithm: String) -> [UInt8] {
            let data = userauthRequest(session: session, user: user, algorithm: algorithm, keyBlob: blob)
            return agent.response(to: signRequest(keyBlob: blob, data: data, flags: flags))
        }

        #expect(reply(blob: rsa.publicKeyBlob, flags: 4, algorithm: "rsa-sha2-512") == [5])
        #expect(try bind(agent) == [6])
        #expect(reply(blob: rsa.publicKeyBlob, flags: 0, algorithm: "ssh-rsa") == [5])
        #expect(reply(user: "root", blob: rsa.publicKeyBlob, flags: 4, algorithm: "rsa-sha2-512") == [5])
        #expect(reply(blob: key.publicKeyBlob, flags: 0, algorithm: "ssh-ed25519") == [5])
        #expect(fake.requests.count == asked)

        for (flags, algorithm) in [(2, "rsa-sha2-256"), (4, "rsa-sha2-512")] {
            #expect(reply(blob: rsa.publicKeyBlob, flags: flags, algorithm: algorithm).first == 14)
        }
        #expect(fake.requests.count == asked + 2)
        #expect(outcome.problem == nil)
    }

    /// An agent that ignores the hash flags answers with a SHA-1 signature,
    /// which goes no further.
    @Test func aSHA1SignatureOfThePersonsAgentIsRefused() throws {
        let rsa = try decodedKey("rsa")
        let fake = try FakeSSHAgent.holding([rsa], flags: 0)
        let outcome = SSHAgentOutcome()
        let agent = SSHAgentSession(hop: SSHAgentHop(
            username: "berry", identity: try fake.identity(), outcome: outcome, trustsHostKey: { _ in true }))
        #expect(try bind(agent) == [6])
        let data = userauthRequest(
            session: session, user: "berry", algorithm: "rsa-sha2-512", keyBlob: rsa.publicKeyBlob)
        #expect(agent.response(to: signRequest(keyBlob: rsa.publicKeyBlob, data: data, flags: 4)) == [5])
        #expect(outcome.problem == .malformed)
    }

    @Test func aSignatureIsRefusedBeforeASessionBind() throws {
        #expect(makeSession().response(to: signRequest(keyBlob: key.publicKeyBlob, data: validRequest())) == [5])
    }

    @Test func aBindWithABadSignatureRefusesItAndEverySignatureAfter() throws {
        let agent = makeSession()
        var signature = try TestHostKey.ed25519(host).sign(session)
        signature[signature.count - 1] ^= 1
        #expect(agent.response(to: sessionBind(hostKey: hostBlob, session: session, signature: signature)) == [5])
        #expect(try bind(agent) == [5])
        #expect(agent.response(to: signRequest(keyBlob: key.publicKeyBlob, data: validRequest())) == [5])
    }

    @Test func aBindToAHostKeyThatDoesNotMatchThePinIsRefused() throws {
        let agent = makeSession(trusts: false)
        #expect(try bind(agent) == [5])
        #expect(agent.response(to: signRequest(keyBlob: key.publicKeyBlob, data: validRequest())) == [5])
    }

    @Test func theTrustCheckSeesThePlainHostKey() throws {
        let seen = SeenKeys()
        let agent = SSHAgentSession(hop: SSHAgentHop(username: "berry", key: key, trustsHostKey: { key in
            seen.add(key)
            return true
        }))
        #expect(try bind(agent) == [6])
        #expect(seen.keys.map(\.wireBlob) == [Data(hostBlob)])
    }

    @Test func aForwardingBindAndASecondBindAreRefused() throws {
        let forwarding = makeSession()
        let signature = try TestHostKey.ed25519(host).sign(session)
        #expect(forwarding.response(to: sessionBind(hostKey: hostBlob, session: session, signature: signature, forwarding: true)) == [5])
        #expect(forwarding.response(to: signRequest(keyBlob: key.publicKeyBlob, data: validRequest())) == [5])

        let twice = makeSession()
        #expect(try bind(twice) == [6])
        #expect(try bind(twice) == [5])
        #expect(twice.response(to: signRequest(keyBlob: key.publicKeyBlob, data: validRequest())) == [5])
    }

    @Test func aPayloadOtherThanAUserauthRequestIsRefused() throws {
        let agent = makeSession()
        #expect(try bind(agent) == [6])
        let request = SSHWire.string(session) + [50] + string("berry") + string("ssh-connection")
        var passwordMethod: [UInt8] = request
        passwordMethod += string("password") + [0]
        passwordMethod += string("x")
        var keyQuery: [UInt8] = request
        keyQuery += string("publickey") + [0]
        keyQuery += string("ssh-ed25519")
        keyQuery += SSHWire.string(key.publicKeyBlob)
        let otherHost: [UInt8] = TestHostKey.ed25519(Curve25519.Signing.PrivateKey()).blob
        let otherKey: [UInt8] = try decodedKey("ecdsa-p256").publicKeyBlob
        var refused: [[UInt8]] = [Array("not a userauth request".utf8)]
        // Another session.
        refused.append(userauthRequest(
            session: session.reversed(), user: "berry", algorithm: "ssh-ed25519", keyBlob: key.publicKeyBlob))
        // Another user.
        refused.append(userauthRequest(
            session: session, user: "root", algorithm: "ssh-ed25519", keyBlob: key.publicKeyBlob))
        // Another service.
        refused.append(userauthRequest(
            session: session, user: "berry", algorithm: "ssh-ed25519", keyBlob: key.publicKeyBlob, service: "x"))
        // Another key named in the payload.
        refused.append(userauthRequest(
            session: session, user: "berry", algorithm: "ssh-ed25519", keyBlob: otherKey))
        // An algorithm that is not the key's.
        refused.append(userauthRequest(
            session: session, user: "berry", algorithm: "ecdsa-sha2-nistp256", keyBlob: key.publicKeyBlob))
        // Bound to another host key.
        refused.append(userauthRequest(
            session: session, user: "berry", algorithm: "ssh-ed25519", keyBlob: key.publicKeyBlob,
            hostBoundTo: otherHost))
        // Bytes after the request.
        refused.append(validRequest() + [0])
        // Another method.
        refused.append(passwordMethod)
        // A query of whether the key would be accepted, which carries no signature.
        refused.append(keyQuery)
        for data in refused {
            #expect(agent.response(to: signRequest(keyBlob: key.publicKeyBlob, data: data)) == [5])
        }
        // The session stays usable for the real request.
        #expect(agent.response(to: signRequest(keyBlob: key.publicKeyBlob, data: validRequest())).first == 14)
    }

    @Test func aSignRequestForAnotherKeyIsRefused() throws {
        let agent = makeSession()
        #expect(try bind(agent) == [6])
        let other = try decodedKey("ecdsa-p256")
        #expect(agent.response(to: signRequest(keyBlob: other.publicKeyBlob, data: validRequest())) == [5])
    }

    @Test func rsaFlagsThatDoNotMatchThePayloadsAlgorithmAreRefused() throws {
        let rsa = try decodedKey("rsa")
        let agent = makeSession(key: rsa)
        #expect(try bind(agent) == [6])
        let data = userauthRequest(session: session, user: "berry", algorithm: "rsa-sha2-512", keyBlob: rsa.publicKeyBlob)
        for flags in [0, 2, 1, 6] {
            #expect(agent.response(to: signRequest(keyBlob: rsa.publicKeyBlob, data: data, flags: flags)) == [5])
        }
    }

    @Test func anUnknownExtensionGetsAnExtensionFailure() {
        let agent = makeSession()
        #expect(agent.response(to: [27] + string("query")) == [28])
        #expect(agent.response(to: [27] + string("restrict-destination-v00@openssh.com")) == [28])
    }

    @Test func everyOtherMessageIsRefused() {
        let agent = makeSession()
        // Add identity, remove all identities, lock, and an unassigned number.
        for message: [UInt8] in [[17, 0, 0], [19], [22] + string("x"), [200], []] {
            #expect(agent.response(to: message) == [5])
        }
    }
}

// MARK: - Peer check

@Suite("SSH agent peer check")
struct SSHAgentPeerCheckTests {
    private static func ownRequirement() throws -> String {
        var me: SecCode?
        #expect(SecCodeCopySelf([], &me) == errSecSuccess)
        var staticMe: SecStaticCode?
        #expect(SecCodeCopyStaticCode(try #require(me), [], &staticMe) == errSecSuccess)
        var requirement: SecRequirement?
        #expect(SecCodeCopyDesignatedRequirement(try #require(staticMe), [], &requirement) == errSecSuccess)
        var text: CFString?
        #expect(SecRequirementCopyString(try #require(requirement), [], &text) == errSecSuccess)
        return try #require(text) as String
    }

    private static func socketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        // A program that another test starts would hold the end open.
        for fd in fds { try #require(fcntl(fd, F_SETFD, FD_CLOEXEC) == 0) }
        return (fds[0], fds[1])
    }

    @Test func aPeerThatMeetsTheRequirementInTheProcessGroupIsAdmitted() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        #expect(try SSHAgentPeerCheck(requirement: Self.ownRequirement(), processGroup: getpgrp()).admits(a))
    }

    /// The test process is not Apple's ssh.
    @Test func aPeerThatIsNotTheSystemSSHIsRefused() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        #expect(!(try SSHAgentPeerCheck(requirement: SSHAgentPeerCheck.systemSSH, processGroup: getpgrp()).admits(a)))
    }

    @Test func aPeerInAnotherProcessGroupIsRefused() throws {
        let (a, b) = try Self.socketPair()
        defer { close(a); close(b) }
        let check = try SSHAgentPeerCheck(requirement: Self.ownRequirement(), processGroup: getpgrp() + 1)
        #expect(!check.admits(a))
    }

    /// A peer that is gone is not taken for another program.
    @Test func aPeerThatHasEndedIsToldFromAnotherProgram() async throws {
        let check = try SSHAgentPeerCheck(requirement: SSHAgentPeerCheck.systemSSH, processGroup: getpgrp())
        let (a, b) = try Self.socketPair()
        defer { close(a) }
        #expect(check.peer(of: a) == .foreign)
        close(b)
        // A program that was started before the flag was set has a copy.
        let end = ContinuousClock.now + .seconds(150)
        while check.peer(of: a) != .ended, .now < end { try await Task.sleep(for: .milliseconds(20)) }
        #expect(check.peer(of: a) == .ended)
    }

    @Test func aDescriptorThatIsNotAUnixSocketIsRefused() throws {
        let check = try SSHAgentPeerCheck(requirement: Self.ownRequirement(), processGroup: getpgrp())
        var ends: [Int32] = [0, 0]
        try #require(pipe(&ends) == 0)
        defer { close(ends[0]); close(ends[1]) }
        #expect(!check.admits(ends[0]))
    }

    static func requirementForTests() throws -> String { try ownRequirement() }
}

// MARK: - Server

/// The agent on real sockets: listening sockets bound and listened on here,
/// as the supervisor does, and a client in this process, which meets the
/// peer check because the check is given this process's own requirement and
/// process group.
@Suite("SSH agent server", .serialized)
struct SSHAgentServerTests {
    final class Folder {
        let path = "/tmp/bag-\(UUID().uuidString.prefix(8))"
        init() throws { try #require(mkdir(path, 0o700) == 0) }
        deinit { try? FileManager.default.removeItem(atPath: path) }
        func socket(_ index: Int) -> String { path + "/a\(index)" }
    }

    private static func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
        }
        return address
    }

    private static func bindAndListen(_ descriptor: Int32, at path: String) throws {
        var address = address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(descriptor, 4) == 0)
    }

    private static func connectTo(_ path: String) -> Int32? {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        // A write after the agent closed the connection fails with EPIPE
        // rather than ending the test process. The options are set before
        // connect: the agent can accept and close the connection before
        // connect returns here, and setsockopt then fails with EINVAL, as
        // it does on any socket whose peer is gone (observed on macOS 27.3),
        // so a later write raised SIGPIPE.
        var on: Int32 = 1
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else {
            close(descriptor)
            return nil
        }
        var address = address(path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    /// Waits up to two minutes for the agent to close `descriptor`'s
    /// connection; true once it has.
    private static func waitForClose(_ descriptor: Int32) -> Bool {
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 120_000) == 1 else { return false }
        var byte: UInt8 = 0
        return recv(descriptor, &byte, 1, MSG_PEEK) == 0
    }

    /// Sends one message and reads one reply; nil when the agent closed the
    /// connection instead.
    private static func exchange(_ descriptor: Int32, _ message: [UInt8]) -> [UInt8]? {
        let frame = SSHAgentFrames.frame(message)
        guard frame.withUnsafeBytes({ write(descriptor, $0.baseAddress, $0.count) }) == frame.count else { return nil }
        var frames = SSHAgentFrames()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if let reply = try? frames.next() { return reply }
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0 else { return nil }
            frames.append(Array(buffer[0..<count]))
        }
    }

    private func start(_ folder: Folder, hops: [SSHAgentHop], processGroup: pid_t = getpgrp()) throws -> SSHAgentServer {
        let server = try SSHAgentServer(hops: hops)
        for (index, descriptor) in server.descriptors.enumerated() {
            try Self.bindAndListen(descriptor, at: folder.socket(index))
        }
        server.start(peerCheck: try SSHAgentPeerCheck(
            requirement: SSHAgentPeerCheckTests.requirementForTests(), processGroup: processGroup))
        return server
    }

    @Test func eachSocketServesItsOwnHopsKey() throws {
        let folder = try Folder()
        let first = try decodedKey("ed25519")
        let second = try decodedKey("rsa")
        let server = try start(folder, hops: [
            SSHAgentHop(username: "a", key: first, trustsHostKey: { _ in true }),
            SSHAgentHop(username: "b", key: second, trustsHostKey: { _ in true }),
        ])
        defer { server.close() }
        for (index, key) in [first, second].enumerated() {
            let client = try #require(Self.connectTo(folder.socket(index)))
            defer { close(client) }
            var reader = Reader(try #require(Self.exchange(client, [11])))
            #expect(try reader.byte() == 12)
            #expect(try reader.uint32() == 1)
            #expect(try reader.string() == key.publicKeyBlob)
        }
    }

    @Test func aBindAndASignatureOverTheSocket() throws {
        let folder = try Folder()
        let key = try decodedKey("ecdsa-p384")
        let host = Curve25519.Signing.PrivateKey()
        let session = Array(repeating: UInt8(3), count: 32)
        let server = try start(folder, hops: [SSHAgentHop(username: "berry", key: key, trustsHostKey: { _ in true })])
        defer { server.close() }
        let client = try #require(Self.connectTo(folder.socket(0)))
        defer { close(client) }
        let hostBlob = TestHostKey.ed25519(host).blob
        #expect(Self.exchange(client, sessionBind(
            hostKey: hostBlob, session: session, signature: try TestHostKey.ed25519(host).sign(session))) == [6])
        let data = userauthRequest(session: session, user: "berry", algorithm: key.keyType, keyBlob: key.publicKeyBlob)
        var reader = Reader(try #require(Self.exchange(client, signRequest(keyBlob: key.publicKeyBlob, data: data))))
        #expect(try reader.byte() == 14)
        try expectValidSignature(try reader.string(), of: data, by: key, algorithm: key.keyType)
    }

    @Test func aFrameOverTheLimitEndsTheConnection() throws {
        let folder = try Folder()
        let server = try start(folder, hops: [SSHAgentHop(username: "berry", key: try decodedKey("ed25519"), trustsHostKey: { _ in true })])
        defer { server.close() }
        let client = try #require(Self.connectTo(folder.socket(0)))
        defer { close(client) }
        let header = SSHWire.uint32(SSHAgentFrames.maximumLength + 1)
        _ = header.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
        var byte: UInt8 = 0
        #expect(read(client, &byte, 1) == 0)
    }

    @Test func aPeerInAnotherProcessGroupIsDisconnectedUnanswered() throws {
        let folder = try Folder()
        let server = try start(
            folder, hops: [SSHAgentHop(username: "berry", key: try decodedKey("ed25519"), trustsHostKey: { _ in true })],
            processGroup: getpgrp() + 1)
        defer { server.close() }
        let client = try #require(Self.connectTo(folder.socket(0)))
        defer { close(client) }
        // The request is written only once the agent has closed the
        // connection, the order a busy machine produced at random.
        #expect(Self.waitForClose(client))
        #expect(Self.exchange(client, [11]) == nil)
    }

    /// The agent closes once ssh has signed in: the open connection ends and
    /// no new one is accepted, so a request after readiness gets nothing.
    ///
    /// A connect after `close` can still succeed. A process that another
    /// thread of this process spawns at that moment holds a copy of every
    /// descriptor, the listener included, until its exec closes them. With
    /// a thread spawning `/usr/bin/true` in a loop, 273 of 1300 connects
    /// made right after `close` succeeded, and 0 of 300 without it (macOS
    /// 27.3). Each of those connections ended without being accepted, so
    /// the test requires the end, not a refused connect. A request goes out
    /// first, so an agent that still served a late connection would answer
    /// it and fail the test however soon it closed the connection.
    @Test func closingEndsOpenConnectionsAndTheListener() throws {
        let folder = try Folder()
        let server = try start(folder, hops: [SSHAgentHop(username: "berry", key: try decodedKey("ed25519"), trustsHostKey: { _ in true })])
        let client = try #require(Self.connectTo(folder.socket(0)))
        defer { close(client) }
        #expect(Self.exchange(client, [11])?.first == 12)

        server.close()
        #expect(Self.exchange(client, [11]) == nil)
        if let late = Self.connectTo(folder.socket(0)) {
            defer { close(late) }
            // The write fails with EPIPE when the connection has already
            // ended; either way no reply may arrive before the end.
            let request = SSHAgentFrames.frame([11])
            _ = request.withUnsafeBytes { write(late, $0.baseAddress, $0.count) }
            #expect(Self.waitForClose(late))
        }
        server.close()
    }
}

// MARK: - Host key trust of the system SSH engine

/// The host key decision the agent applies for each server, the same one
/// ssh is configured to make for it.
@Suite("System ssh agent host key trust")
struct SystemSSHAgentTrustTests {
    private static func key(_ byte: UInt8) -> SSHHostPublicKey {
        SSHHostPublicKey(wireBlob: Data(string("ssh-ed25519") + SSHWire.string([UInt8](repeating: byte, count: 32))))!
    }

    @Test func aPinnedKeyTrustsThatKeyAlone() {
        #expect(SystemSSHEngine.trusts(Self.key(1), check: .pinnedKey(Self.key(1))))
        #expect(!SystemSSHEngine.trusts(Self.key(2), check: .pinnedKey(Self.key(1))))
    }

    @Test func aPinnedFingerprintTrustsAKeyWithThatFingerprint() {
        let check = SystemSSHConfig.HostKeyCheck.pinnedFingerprint(Self.key(1).fingerprint)
        #expect(SystemSSHEngine.trusts(Self.key(1), check: check))
        #expect(!SystemSSHEngine.trusts(Self.key(2), check: check))
    }

    /// Nothing is signed for a server nobody has agreed to, even if ssh asked.
    @Test func aServerWithoutAPinIsSignedInToWithNothing() {
        #expect(!SystemSSHEngine.trusts(Self.key(1), check: .unknown))
    }
}
