import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverKit

/// What a certificate that this Mac cannot verify is remembered as, and which
/// certificates pass for the same server afterwards.
@Suite("Known servers", .serialized)
struct KnownServerTests {
    private static let host = "db.example.test"

    private func shown(_ paths: [String], host: String = host) throws -> ServerCertificate {
        let chain = try paths.flatMap { try TestCertificateAuthority.chain($0) }
        return try #require(ServerCertificate(chain: chain, host: host))
    }

    private func config(_ driver: DriverID, host: String = host, throughSSHTunnel: Bool = false) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: "db", host: throughSSHTunnel ? "127.0.0.1" : host, throughSSHTunnel: throughSSHTunnel,
            tlsServerName: throughSSHTunnel ? host : nil)
    }

    @Test("A certificate the server issued itself is the only root")
    func selfSigned() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }

        let shown = try shown([ca.caPath])

        #expect(shown.problem == .selfSigned)
        #expect(shown.trusted.isSelfSigned)
        #expect(shown.trusted.libraryCheck == .init(roots: [shown.trusted.certificate]))
        #expect(shown.known(for: config(.sqlserver)) == .trusted([shown.trusted]))
    }

    @Test("An authority that the server shows is remembered with the name of the host")
    func shownAuthority() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:other.example.test,DNS:\(Self.host),IP:10.0.0.5")
        let authority = try TestCertificateAuthority.chain(ca.caPath).first

        let shown = try shown([leaf.certPath, ca.caPath])

        #expect(shown.problem == .unknownAuthority)
        #expect(shown.trusted.libraryCheck == .init(roots: [try #require(authority)], name: Self.host))
        // Reached by its address, it is still known by a name of its own.
        let byAddress = try self.shown([leaf.certPath, ca.caPath], host: "10.0.0.5")
        #expect(byAddress.trusted.name == "other.example.test")
    }

    @Test("Without its authority a certificate is a root of its own, which FreeTDS does not take")
    func authorityNotShown() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:\(Self.host)")

        let shown = try shown([leaf.certPath])

        #expect(shown.trusted.authority == nil)
        #expect(shown.trusted.libraryCheck == .init(roots: [shown.trusted.certificate], addsSystemRoots: true, name: Self.host))
        #expect(shown.known(for: config(.mysql)) != nil)
        #expect(shown.known(for: config(.sqlserver)) == nil)
        #expect(shown.known(for: config(.postgres)) != nil)
    }

    /// SwiftNIO SSL compares an address with the one it is connected to,
    /// which behind a tunnel is not the server's.
    @Test("Behind a tunnel an address is no name for the drivers on SwiftNIO SSL")
    func addressBehindATunnel() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "IP:10.0.0.5")
        let shown = try shown([leaf.certPath, ca.caPath], host: "10.0.0.5")

        #expect(shown.known(for: config(.mysql, host: "10.0.0.5")) != nil)
        #expect(shown.known(for: config(.mysql, host: "10.0.0.5", throughSSHTunnel: true)) == nil)
        #expect(shown.known(for: config(.postgres, host: "10.0.0.5", throughSSHTunnel: true)) != nil)
    }

    @Test("The same certificate passes, and a new one of the same authority and name")
    func whatPasses() throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:\(Self.host)")
        let renewed = try ca.issue("renewed", subjectAltName: "DNS:\(Self.host)")
        let neighbour = try ca.issue("neighbour", subjectAltName: "DNS:web.example.test")
        let stranger = try other.issue("stranger", subjectAltName: "DNS:\(Self.host)")
        let known = [try shown([leaf.certPath, ca.caPath]).trusted]

        func passes(_ path: String) throws -> Bool {
            known.accepts(chain: try TestCertificateAuthority.chain(path), host: Self.host)
        }

        #expect(try passes(leaf.certPath))
        #expect(try passes(renewed.certPath))
        #expect(try !passes(neighbour.certPath))
        #expect(try !passes(stranger.certPath))
        #expect(try !passes(other.caPath))
        #expect(!known.accepts(chain: [], host: Self.host))
        // Without the authority only the certificate itself is known.
        let alone = [try shown([leaf.certPath]).trusted]
        #expect(alone.accepts(chain: try TestCertificateAuthority.chain(leaf.certPath), host: Self.host))
        #expect(!alone.accepts(chain: try TestCertificateAuthority.chain(renewed.certPath), host: Self.host))
    }

    @Test("What is remembered survives being stored")
    func isStored() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let trusted = try shown([ca.caPath]).trusted
        let other = TrustedCertificate(certificate: Data([1]), authority: nil, name: "a", isPublic: true, missing: [Data([2])])
        for server in [KnownServer.verified, .withoutTLS, .unchecked, .trusted([trusted, other]), .encryptedOnly(subject: nil), .encryptedOnly(subject: Data([7]))] {
            #expect(try JSONDecoder().decode(KnownServer.self, from: JSONEncoder().encode(server)) == server)
        }
    }

    @Test("Every node of a cluster keeps its place, up to eight, and one check fits them all")
    func severalCertificates() throws {
        let first = try TestCertificateAuthority(), second = try TestCertificateAuthority()
        defer { first.remove(); second.remove() }
        let nodes = [try shown([first.caPath]).trusted, try shown([second.caPath]).trusted]

        let known = [nodes[0]].adding(nodes[1])
        #expect(known == nodes)
        #expect(known.adding(nodes[0]) == known)
        #expect(known.libraryCheck == .init(roots: [nodes[1].certificate, nodes[0].certificate]))
        #expect(known.accepts(chain: [nodes[0].certificate], host: Self.host))
        #expect(known.accepts(chain: [nodes[1].certificate], host: Self.host))

        let many = (0..<10).map { TrustedCertificate(certificate: Data([$0]), authority: nil, name: nil) }
        let none: [TrustedCertificate] = []
        let kept = many.reduce(none) { $0.adding($1) }
        #expect(kept == Array(many.suffix(8)))
        // An unreadable one is no way to check a server.
        #expect(kept.libraryCheck == nil)
    }

    @Test("A renewed certificate takes the place of the old one")
    func renewal() {
        let authority = Data([9])
        func issued(_ number: UInt8, _ name: String) -> TrustedCertificate {
            TrustedCertificate(certificate: Data([number]), authority: authority, name: name)
        }
        let known = [issued(1, "a")].adding(issued(2, "b"))
        #expect(known.adding(issued(3, "a")) == [issued(2, "b"), issued(3, "a")])
    }

    @Test("Certificates of one authority with different names are held by the authority")
    func differentNames() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let nodes = try ["a", "b"].map { node in
            let leaf = try ca.issue(node, subjectAltName: "DNS:\(node).example.test")
            return try shown([leaf.certPath, ca.caPath], host: "10.0.0.5").trusted
        }
        let authority = try TestCertificateAuthority.chain(ca.caPath)[0]
        #expect(nodes.libraryCheck == .init(roots: [authority]))
        // The person is told so, for the drivers that cannot do better.
        for (driver, isWide) in [(DriverID.mysql, true), (.postgres, false)] {
            #expect(nodes.passesAnyName(on: driver) == isWide)
            #expect(![nodes[0]].passesAnyName(on: driver))
        }
        // One without a name that was there before changes nothing for them.
        let old = try TestCertificateAuthority()
        defer { old.remove() }
        let own = try shown([old.caPath]).trusted
        #expect(([own] + nodes).libraryCheck == nodes.libraryCheck)
    }

    @Test("A name that all certificates have is checked, also with several of them")
    func nameInCommon() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let nodes = try ["a", "b"].map { node in
            let leaf = try ca.issue(node, subjectAltName: "DNS:\(node).example.test,DNS:*.cluster.test,DNS:\(Self.host)")
            return try shown([leaf.certPath, ca.caPath], host: "10.0.0.5").trusted
        }
        let authority = try TestCertificateAuthority.chain(ca.caPath)[0]
        #expect(nodes.map(\.name) == ["a.example.test", "b.example.test"])
        #expect(nodes.libraryCheck == .init(roots: [authority], name: Self.host))
        #expect(!nodes.passesAnyName(on: .mysql))
        // Nothing is to be learned from meeting one of them again.
        #expect(nodes.adding(nodes[0]) == nodes)
    }

    @Test("A self-signed certificate that was replaced takes no name away")
    func replacedSelfSigned() throws {
        let ca = try TestCertificateAuthority(), old = try TestCertificateAuthority()
        defer { ca.remove(); old.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:\(Self.host)")
        let issued = try shown([leaf.certPath, ca.caPath]).trusted, own = try shown([old.caPath]).trusted
        let known = [own].adding(issued)

        #expect(known == [own, issued])
        #expect(known.libraryCheck == issued.libraryCheck)
        #expect(known.adding(issued) == known)
        // The server of the old one is met again: that check comes first.
        #expect(known.adding(own) == [issued, own])
        #expect([issued, own].libraryCheck == own.libraryCheck)
        #expect(!known.passesAnyName(on: .mysql))
    }

    @Test("A certificate for all names of a domain is checked by one of them")
    func wildcard() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:*.example.test")
        let shown = try shown([leaf.certPath, ca.caPath], host: "10.0.0.5")
        let name = try #require(shown.trusted.name)
        #expect(!name.contains("*"))
        #expect([shown.trusted].accepts(chain: try TestCertificateAuthority.chain(leaf.certPath, ca.caPath), host: "10.0.0.5"))
        #expect(TrustedCertificate.names(try TestCertificateAuthority.certificate(pemFile: leaf.certPath), include: name))
    }

    @Test("Encryption without a check is a state of its own, over a network too")
    func encryptedOnly() throws {
        for driver in [DriverID.postgres, .redis, .mongodb, .elasticsearch, .sqlserver] {
            let config = config(driver).recognised(as: .encryptedOnly(subject: nil))
            #expect(config.takesAnyCertificate && config.tlsMode == .require)
            try config.checkTLSChoice()
            let tool = try config.forClientTool { _ in "" }
            #expect(tool.tlsMode == .require)
        }
        let near = config(.postgres, host: "localhost").recognised(as: .encryptedOnly(subject: nil))
        #expect(try near.forClientTool { _ in "" }.tlsMode == .prefer)
        var asking = near
        asking.asksForTLS = true
        #expect(try asking.withApplicationName("tool").forClientTool { _ in "" }.tlsMode == .require)
    }

    @Test("A client tool checks the name only where it dials that name")
    func clientTools() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:\(Self.host)")
        let authority = try TestCertificateAuthority.chain(ca.caPath)[0]
        for (host, mode) in [(Self.host, TLSMode.verifyFull), ("10.0.0.5", .verifyCA)] {
            let known = try shown([leaf.certPath, ca.caPath], host: host).trusted
            var written: [Data] = []
            let tool = try config(.postgres, host: host).recognised(as: .trusted([known])).forClientTool {
                written = $0
                return "/roots.pem"
            }
            #expect(tool.tlsMode == mode && tool.caCertPath == "/roots.pem" && written == [authority])
        }
    }

    @Test("A certificate that the system vouches for needs no root of its own")
    func publicCertificate() {
        let other = TrustedCertificate(
            certificate: Data([1]), authority: nil, name: "db.provider.example", isPublic: true, missing: [Data([5])])
        let check = TrustedCertificate.LibraryCheck(addsSystemRoots: true, name: "db.provider.example", intermediates: [Data([5])])
        #expect(other.libraryCheck == check && check.isForOpenSSL)
        let renewed = TrustedCertificate(certificate: Data([2]), authority: nil, name: "db.provider.example", isPublic: true)
        #expect([other].adding(renewed) == [renewed])
    }

    @Test("A remembered root and name need a way that shows the driver no address")
    func socketWithoutAddress() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:\(Self.host),IP:10.0.0.5")
        let named = try shown([leaf.certPath, ca.caPath]).trusted
        let own = try shown([ca.caPath]).trusted
        #expect(config(.mysql).recognised(as: .trusted([named])).needsSocketWithoutAddress)
        #expect(!config(.mysql).recognised(as: .trusted([own])).needsSocketWithoutAddress)
        #expect(!config(.postgres).recognised(as: .trusted([named])).needsSocketWithoutAddress)
    }

    @Test("No driver signs in before the server is recognised")
    func notMetYet() throws {
        var config = config(.postgres)
        config.recognition = .new
        #expect(throws: DriverError.self) { try config.checkTLSChoice() }
        // Any certificate will do only where there is no network before it.
        #expect(throws: DriverError.self) { try config.recognised(as: .unchecked).checkTLSChoice() }
        try self.config(.postgres, host: "localhost").recognised(as: .unchecked).checkTLSChoice()
        try config.recognised(as: .verified).checkTLSChoice()
        #expect(config.recognised(as: .verified).tlsMode == .verifyFull)
        #expect(config.recognised(as: .withoutTLS).tlsMode == .disable)
        let copy = config.recognised(as: .verified).replacingEndpoint(host: "127.0.0.1", port: 5)
        #expect(copy.recognition == .known(.verified))
    }
}
