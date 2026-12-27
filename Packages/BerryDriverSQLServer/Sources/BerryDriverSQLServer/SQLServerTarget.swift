import BerryDriverKit
import CFreeTDS
import Foundation

/// The server of one sign-in and what the TLS mode of the connection asks of
/// it, in the terms of FreeTDS.
///
/// The encryption level is set on the login record. DB-Library takes the CA
/// file and the name in the certificate only from a settings file
/// (https://www.freetds.org/userguide/freetdsconf.html), so each sign-in gets
/// one of its own, in every mode: FreeTDS reads the settings files of the home
/// folder and the system only while it has not found the server's section
/// (`tds_read_conf_file` in FreeTDS 1.6.6 `src/tds/config.c`).
struct SQLServerTarget: Equatable {
    /// The name of the section, which `dbopen` is given for the server. A
    /// name FreeTDS finds in no file is looked up as a host. This one has 64
    /// letters, and a label of a host name 63 at most
    /// (https://www.rfc-editor.org/rfc/rfc1035#section-2.3.4), so without the
    /// file the sign-in fails and reaches no server.
    static let section = "berrydb" + String(repeating: "x", count: 57)

    static let fileKind = ToolRunFile.Kind(namePrefix: "berrydb-sqlserver-", nameSuffix: ".conf", staleAge: 0)

    /// `TDSEROUTING`, the error of `deploy/freetds-routing.patch` for a server
    /// that names another address for the sign-in. The headers of an
    /// installed FreeTDS do not have it.
    static let anotherAddress: Int32 = 2501

    let host: String
    let port: Int
    let mode: TLSMode
    /// The server as the profile names it, which is not the dialed host
    /// through an SSH tunnel. The login carries it.
    let serverName: String
    /// The name the certificate has to hold, nil where it is not checked.
    let certificateName: String?
    let caCertPath: String?
    /// What to check against, for a server known by its certificates.
    let known: TrustedCertificate.LibraryCheck?

    init(_ config: ConnectionConfig) throws {
        guard let host = config.host, !host.isEmpty else {
            throw DriverError.connectionFailed("Missing host")
        }
        self.host = ConnectionConfig.unbracketed(host)
        port = config.port ?? 1433
        mode = config.tlsMode
        serverName = ConnectionConfig.unbracketed(config.certificateHostName ?? host)
        if !config.trustedCertificates.isEmpty {
            guard let check = config.trustedCertificates.libraryCheck, check.isForOpenSSL else {
                throw DriverError.connectionFailed(ServerQuestion.certificateNotUsable)
            }
            (known, certificateName, caCertPath) = (check, check.name, nil)
            return
        }
        known = nil
        caCertPath = mode.verifiesCertificate ? config.caCertPath : nil
        guard mode == .verifyFull else {
            certificateName = nil
            return
        }
        // The dialed host is then this Mac's end of the tunnel.
        guard !config.throughSSHTunnel || config.tlsServerName != nil else {
            throw DriverError.connectionFailed("TLS through an SSH tunnel needs the server's host name")
        }
        certificateName = serverName
    }

    /// The levels to sign in with, the next one where the server did not
    /// agree to the one before.
    ///
    /// `request` leaves the choice to the server, and one that does not force
    /// encryption then encrypts the login alone. `require` encrypts the whole
    /// session or ends before the login (`tds71_do_login` in FreeTDS 1.6.6
    /// `src/tds/login.c`), so `prefer` asks for that first.
    var encryptionLevels: [String] {
        switch mode {
        case .disable: ["off"]
        case .prefer: ["require", "request"]
        case .require, .verifyCA, .verifyFull: ["require"]
        }
    }

    /// Whether the next level can end otherwise. A server that cannot be
    /// reached or that refused the login says so, and would again. One that
    /// closes the connection may do so because of the level.
    static func goesOn(after failure: SQLServerErrorBox.LoginFailure?) -> Bool {
        guard let failure else { return false }
        return failure.isUnexplained || isHangUp(failure)
    }

    /// Which of the three it is depends on when the end of the connection
    /// arrives.
    private static func isHangUp(_ failure: SQLServerErrorBox.LoginFailure) -> Bool {
        [SYBESEOF, SYBEREAD, SYBEWRIT].contains(failure.code)
    }

    /// The roots the certificate is checked against, for
    /// `KeychainTrustRoots.removeFile(_:)` afterwards; nil where it is not
    /// checked. FreeTDS checks a certificate only when it has such a file
    /// (`tds_ssl_init` in FreeTDS 1.6.6 `src/tds/tls.c`). The connection's
    /// own file is copied, so that a path with any character works, and one
    /// that holds no certificate is named in the error.
    func writeTrustRoots(in directory: URL) throws -> URL? {
        guard mode.verifiesCertificate else { return nil }
        if let known {
            guard known.addsSystemRoots else {
                return try KeychainTrustRoots.writePEMFile(in: directory, certificates: known.roots)
            }
            return try KeychainTrustRoots.writePEMFile(in: directory, adding: known.intermediates)
        }
        guard let caCertPath else { return try KeychainTrustRoots.writePEMFile(in: directory) }
        let certificates = try ServerTrust.certificates(inPEMFile: caCertPath)
        return try KeychainTrustRoots.writePEMFile(in: directory, certificates: certificates)
    }

    /// The text of the settings file. It holds neither the login nor the
    /// password.
    ///
    /// `asa database` sets the server name of the login packet and nothing
    /// else, and no other option does. Without it FreeTDS sends its own
    /// default, "SYBASE" (`tds_parse_conf_section` in `src/tds/config.c` and
    /// `tds_alloc_login` in `src/tds/mem.c`, FreeTDS 1.6.6). Azure SQL
    /// Database finds the server by this name, or by one after `@` in the
    /// user name (error 40531 in
    /// https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-31000-to-41399),
    /// and DB-Library ends its own messages with it.
    func settings(trustRootsPath: String?) throws -> String {
        var lines = ["[\(Self.section)]"]
        lines.append(try Self.line("host", host))
        lines.append(try Self.line("port", String(port)))
        lines.append(try Self.line("asa database", serverName))
        if let trustRootsPath {
            lines.append(try Self.line("ca file", trustRootsPath))
            lines.append(try Self.line("check certificate hostname", certificateName == nil ? "no" : "yes"))
        }
        if let certificateName {
            lines.append(try Self.line("certificate hostname", certificateName))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Refuses a value that FreeTDS would read as another one: it ends a
    /// value at `;` and `#`, joins runs of spaces, and reads a line in pieces
    /// of 255 bytes, each as a line of its own (`tds_read_conf_section` in
    /// FreeTDS 1.6.6 `src/tds/config.c`).
    private static func line(_ option: String, _ value: String) throws -> String {
        let line = "\(option) = \(value)"
        let words = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let isPlain = value.unicodeScalars.allSatisfy { scalar in
            scalar.properties.generalCategory != .control && !";#[]".unicodeScalars.contains(scalar)
        }
        guard !value.isEmpty, words == value, isPlain, line.utf8.count < 250 else {
            throw DriverError.sqlServerSettingNotUsable(value)
        }
        return line
    }

    /// The address that `anotherAddress` begins with. It is the word of a
    /// server that may not be the right one, so nothing but the characters of
    /// a host and a port is shown, and no more than those of a DNS name.
    private static func address(in text: String) -> String {
        String(text.prefix { $0 != " " }.prefix(260).map { character in
            character.isASCII && (character.isLetter || character.isNumber || ".-_:\\".contains(character)) ? character : "?"
        })
    }

    /// What to show for a sign-in that failed. DB-Library gives no reason
    /// where the two sides did not agree on encryption or the certificate was
    /// refused, only that the connection failed. SQL Server ends the
    /// connection when it insists on encryption and the client has none
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/60f56408-0188-4cd5-8b90-25c6f2423868).
    func message(for failure: SQLServerErrorBox.LoginFailure?) -> String {
        guard let failure else { return "Could not connect to \(host):\(port)" }
        guard failure.code != Self.anotherAddress else {
            return DriverError.sqlServerNamesAnotherAddress(Self.address(in: failure.text))
        }
        guard failure.isUnexplained || (mode == .disable && Self.isHangUp(failure)) else { return failure.text }
        guard known == nil else { return ServerQuestion.anotherCertificate }
        return DriverError.sqlServerEncryptionFailure(mode: mode, certificateName: certificateName)
    }
}
