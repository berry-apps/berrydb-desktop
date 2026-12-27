import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// URI-paste convenience for the Mongo connection sheet (task 3,
/// ``) — pure parser, no SwiftUI/Docker involved.
@Suite("Mongo connection URI parsing")
struct MongoConnectionURITests {
    @Test func userPassHostPortDatabase() {
        let result = MongoConnectionURI.parse("mongodb://alice:s3cret@db.example.com:27018/mydb")
        let fields = try! result.get()
        #expect(fields.host == "db.example.com")
        #expect(fields.port == 27018)
        #expect(fields.username == "alice")
        #expect(fields.password == "s3cret")
        #expect(fields.database == "mydb")
        #expect(fields.tlsMode == nil)
    }

    @Test func noAuthDefaultsPort() {
        let fields = try! MongoConnectionURI.parse("mongodb://localhost/mydb").get()
        #expect(fields.host == "localhost")
        #expect(fields.port == 27017)
        #expect(fields.username == nil)
        #expect(fields.password == nil)
        #expect(fields.database == "mydb")
    }

    @Test func hostOnlyNoDatabaseNoTrailingSlash() {
        let fields = try! MongoConnectionURI.parse("mongodb://localhost").get()
        #expect(fields.host == "localhost")
        #expect(fields.port == 27017)
        #expect(fields.database == nil)
    }

    @Test func hostOnlyWithTrailingSlashAndNoDatabase() {
        let fields = try! MongoConnectionURI.parse("mongodb://localhost/").get()
        #expect(fields.host == "localhost")
        #expect(fields.database == nil)
    }

    @Test func customPortWithoutAuth() {
        let fields = try! MongoConnectionURI.parse("mongodb://10.0.0.5:27000").get()
        #expect(fields.host == "10.0.0.5")
        #expect(fields.port == 27000)
    }

    @Test func percentEncodedCredentialsAreDecoded() {
        // "p@ss:word" -> "p%40ss%3Aword"
        let fields = try! MongoConnectionURI.parse("mongodb://us%20er:p%40ss%3Aword@host/db").get()
        #expect(fields.username == "us er")
        #expect(fields.password == "p@ss:word")
    }

    @Test func plusSignInCredentialIsNotDecodedAsSpace() {
        // RFC 3986 percent-decoding, not form/application-x-www-form-urlencoded:
        // a literal '+' must survive untouched.
        let fields = try! MongoConnectionURI.parse("mongodb://user:pa+ss@host/db").get()
        #expect(fields.password == "pa+ss")
    }

    /// The user is looked up in `authSource`, else in the database of the
    /// path, else in "admin". The path alone says where the connection works.
    @Test(arguments: [
        ("user:pass@host/appdb?authSource=admin", "appdb", "admin"),
        ("user:pass@host/appdb", "appdb", nil),
        ("user:pass@host/?authSource=people", nil, "people"),
        ("user:pass@host", nil, "admin"),
        ("host/appdb", "appdb", nil),
        ("host", nil, nil),
    ] as [(String, String?, String?)])
    func theWorkingAndTheAuthenticationDatabaseAreReadApart(uri: String, database: String?, authDatabase: String?) throws {
        let fields = try MongoConnectionURI.parse("mongodb://" + uri).get()
        #expect(fields.database == database)
        #expect(fields.authDatabase == authDatabase)
    }

    @Test func pathDatabaseUsedWhenNoAuthSource() {
        let fields = try! MongoConnectionURI.parse("mongodb://host/appdb?retryWrites=true").get()
        #expect(fields.database == "appdb")
    }

    @Test func tlsTrueSetsRequireMode() {
        let fields = try! MongoConnectionURI.parse("mongodb://host/db?tls=true").get()
        #expect(fields.tlsMode == .require)
    }

    @Test func sslTrueSetsRequireMode() {
        let fields = try! MongoConnectionURI.parse("mongodb://host/db?ssl=true").get()
        #expect(fields.tlsMode == .require)
    }

    @Test(arguments: [
        ("tls=false", TLSMode.disable), ("ssl=False", .disable), ("tls=false&ssl=true", .require),
        ("tls=true&ssl=false", .require), ("tls=maybe", nil),
    ] as [(String, TLSMode?)])
    func aURICanSayThatThereIsNoTLS(options: String, mode: TLSMode?) throws {
        #expect(try MongoConnectionURI.parse("mongodb://host/db?" + options).get().tlsMode == mode)
    }

    @Test func noTLSParamLeavesTLSModeNil() {
        let fields = try! MongoConnectionURI.parse("mongodb://host/db?retryWrites=true").get()
        #expect(fields.tlsMode == nil)
    }

    @Test func srvSchemeIsRejectedExplicitly() {
        let result = MongoConnectionURI.parse("mongodb+srv://user:pass@cluster0.example.mongodb.net/mydb")
        #expect(result == .failure(.srvNotSupported))
    }

    @Test func multiHostBecomesHostPlusAdditionalHosts() {
 // Replica set support (v1) — the first host
        // becomes host/port, the rest become normalized "host:port" additionalHosts.
        let fields = try! MongoConnectionURI.parse("mongodb://host1:27017,host2:27018,host3/mydb").get()
        #expect(fields.host == "host1")
        #expect(fields.port == 27017)
        #expect(fields.additionalHosts == ["host2:27018", "host3:27017"])
        #expect(fields.database == "mydb")
    }

    @Test func replicaSetQueryParamIsParsed() {
        let fields = try! MongoConnectionURI.parse("mongodb://host1:27017,host2:27017/mydb?replicaSet=rs0").get()
        #expect(fields.replicaSet == "rs0")
        #expect(fields.additionalHosts == ["host2:27017"])
    }

    @Test func singleHostHasNoAdditionalHosts() {
        let fields = try! MongoConnectionURI.parse("mongodb://localhost:27017/mydb").get()
        #expect(fields.additionalHosts.isEmpty)
        #expect(fields.replicaSet == nil)
    }

    @Test func wrongSchemeIsRejected() {
        let result = MongoConnectionURI.parse("postgres://user:pass@host:5432/db")
        #expect(result == .failure(.notMongoDBScheme))
    }

    @Test func garbageInputIsRejected() {
        let result = MongoConnectionURI.parse("not a uri at all")
        #expect(result == .failure(.notMongoDBScheme))
    }

    @Test func emptyAfterSchemeIsMissingHost() {
        let result = MongoConnectionURI.parse("mongodb://")
        #expect(result == .failure(.missingHost))
    }

    @Test func whitespaceIsTrimmed() {
        let fields = try! MongoConnectionURI.parse("  mongodb://localhost:27017/db  \n").get()
        #expect(fields.host == "localhost")
        #expect(fields.port == 27017)
    }

    // MARK: - User information that is not percent-encoded

    @Test func passwordWithUnencodedSlashIsParsed() throws {
        let fields = try MongoConnectionURI.parse("mongodb://app:abc/def==@db.example.com:27018/shop?tls=true").get()
        #expect(fields.host == "db.example.com")
        #expect(fields.port == 27018)
        #expect(fields.username == "app")
        #expect(fields.password == "abc/def==")
        #expect(fields.database == "shop")

        let withoutDatabase = try MongoConnectionURI.parse("mongodb://app:abc/def@db.example.com").get()
        #expect(withoutDatabase.host == "db.example.com")
        #expect(withoutDatabase.password == "abc/def")
        #expect(withoutDatabase.database == nil)
    }

    /// An "@" in the options belongs to an option, here the application name
    /// Azure puts in its connection strings.
    @Test func anAtSignInTheOptionsIsNotUserinfo() throws {
        let fields = try MongoConnectionURI.parse("mongodb://db.example.com/shop?appName=@account@").get()
        #expect(fields.host == "db.example.com")
        #expect(fields.username == nil)
        #expect(fields.database == "shop")
    }

    /// The specification's list also has three URIs with an unescaped "/" in
    /// the user information. They are accepted, which it allows for
    /// compatibility.
    @Test(arguments: [
        "mongodb://localhost::27017", "mongodb://::", "mongodb://localhost,localhost::",
        "mongodb://localhost:-1", "mongodb://localhost:0/", "mongodb://localhost:65536",
        "mongodb://localhost:foo", "mongodb://[::1]:-1", "mongodb://[::1]:0/", "mongodb://[::1]:foo",
        "mongodb://alice:foo:bar@127.0.0.1", "mongodb://alice@@127.0.0.1", "mongodb://alice@foo:bar@127.0.0.1",
        "mongodb://alice%foo:bar@127.0.0.1", "mongodb://user%20%:password@localhost", "mongodb://user%w:password@localhost",
    ])
    func rejectsTheInvalidURIsOfTheConnectionStringSpecification(uri: String) {
        #expect(throws: MongoConnectionURI.ParseError.self) { try MongoConnectionURI.parse(uri).get() }
    }

    @Test func hostsOfTheConnectionStringSpecificationAreRead() throws {
        let literal = try MongoConnectionURI.parse("mongodb://bob:bar@[::1]:27018/admin").get()
        #expect(literal.host == "[::1]" && literal.port == 27018)
        let several = try MongoConnectionURI.parse("mongodb://alice:secret@example.com,[::1]:27019/admin").get()
        #expect(several.host == "example.com" && several.additionalHosts == ["[::1]:27019"])
        let subDelimiters = try MongoConnectionURI.parse("mongodb://!$&'()*+,;=:!$&'()*+,;=@127.0.0.1/admin").get()
        #expect(subDelimiters.username == "!$&'()*+,;=" && subDelimiters.password == "!$&'()*+,;=")
        #expect(subDelimiters.host == "127.0.0.1")
    }

    /// Both readings are possible: a host with a database name that has an
    /// "@", or a user name or password with a "/". A guess could send the
    /// password to the wrong server.
    @Test(arguments: [
        "mongodb://db1:27017/a@b.example.com", "mongodb://alice/bob@b.example.com",
        "mongodb://alice:secret@db1/a@b.example.com", "mongodb://alice:p@ss@db1/shop",
    ])
    func ambiguousUserinfoIsRejectedWithEncodingHint(uri: String) {
        let result = MongoConnectionURI.parse(uri)
        #expect(result == .failure(.credentialsNotEncoded))
        #expect(MongoConnectionURI.ParseError.credentialsNotEncoded.message.contains("percent-encoded"))
    }

    /// An unescaped "?" ends the user information early, so its password is
    /// read as a port.
    @Test func aQuestionMarkInThePasswordPointsAtTheEncoding() {
        let result = MongoConnectionURI.parse("mongodb://alice:se?cret=1@db1/shop")
        #expect(result == .failure(.invalidHosts))
        #expect(MongoConnectionURI.ParseError.invalidHosts.message.contains("percent-encoded"))
    }

    /// The part of the password before the "?" can also be a valid port, so
    /// the hosts alone do not show the mistake. The "@" that ends the user
    /// information then stands in an option's name, which never holds one.
    @Test(arguments: [
        "mongodb://alice:123?cret@db1/shop", "mongodb://alice:123?cret@db1:27017/?tls=true&appName=x",
        "mongodb://alice:12/3?cret@db1/shop", "mongodb://alice:se?cret@db1/shop",
    ])
    func aPasswordThatStartsLikeAPortIsNotReadAsOne(uri: String) {
        #expect(MongoConnectionURI.parse(uri) == .failure(.credentialsNotEncoded))
    }

    /// Option values of the specification's valid URIs, with characters
    /// that end the user information or the hosts elsewhere.
    @Test func reservedCharactersInOptionValuesAreAccepted() throws {
        let replicaSet = try MongoConnectionURI.parse("mongodb://alice:secret@example.com/admin?replicaset=my@replicaset").get()
        #expect(replicaSet.replicaSet == "my@replicaset" && replicaSet.host == "example.com")
        let withoutUser = try MongoConnectionURI.parse("mongodb://example.com:27017?replicaset=my@replicaset").get()
        #expect(withoutUser.replicaSet == "my@replicaset" && withoutUser.port == 27017)
        #expect(
            MongoConnectionURI.parse(
                "mongodb://localhost?authMechanism=MONGODB-OIDC&authMechanismProperties="
                    + "TOKEN_RESOURCE:mongodb://host1%2Chost2,ENVIRONMENT:azure"
            ) == .failure(.unsupportedAuthMechanism("MONGODB-OIDC"))
        )
    }

    // MARK: - Sign-in options

    @Test func parsesAuthMechanismAndAppName() throws {
        let fields = try MongoConnectionURI.parse(
            "mongodb://alice:secret@db1/shop?AUTHMechanism=scram-sha-1&appname=back%20office"
        ).get()
        #expect(fields.authMechanism == .scramSHA1)
        #expect(fields.appName == "back office")
        #expect(fields.database == "shop")

        let without = try MongoConnectionURI.parse("mongodb://alice:secret@db1/shop?w=1").get()
        #expect(without.authMechanism == nil)
        #expect(without.appName == nil)
    }

    /// The error names a mechanism of the specification and repeats no
    /// other text of the URI.
    @Test func unusableAuthMechanismsAreRejected() {
        #expect(
            MongoConnectionURI.parse("mongodb://alice@db1/?authMechanism=mongodb-x509")
                == .failure(.unsupportedAuthMechanism("MONGODB-X509"))
        )
        #expect(MongoConnectionURI.ParseError.unsupportedAuthMechanism("PLAIN").message.contains("PLAIN"))
        #expect(MongoConnectionURI.parse("mongodb://alice@db1/?authMechanism=hunter2") == .failure(.unknownAuthMechanism))
    }

    /// The shape Azure Cosmos DB for MongoDB gives a connection string, with
    /// a made-up account and key.
    @Test func parsesCosmosStyleConnectionString() throws {
        let fields = try MongoConnectionURI.parse(
            "mongodb://example-account:q83vEjRW/7q+ze8SNFZ4kA==@example-account.mongo.cosmos.example:10255/"
                + "?ssl=true&replicaSet=globaldb&retrywrites=false&maxIdleTimeMS=120000&appName=@example-account@"
        ).get()
        #expect(fields.host == "example-account.mongo.cosmos.example")
        #expect(fields.port == 10255)
        #expect(fields.username == "example-account")
        #expect(fields.password == "q83vEjRW/7q+ze8SNFZ4kA==")
        #expect(fields.database == nil)
        #expect(fields.tlsMode == .require)
        #expect(fields.replicaSet == "globaldb")
        #expect(fields.appName == "@example-account@")
        #expect(fields.authMechanism == nil)
    }

    @Test func percentEncodedCosmosKeyRoundTrips() throws {
        let key = "q83v+jRW/7q+ze8SNFZ4kA=="
        let encoded = try #require(key.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        #expect(try MongoConnectionURI.parse("mongodb://acc:\(encoded)@db1:10255/").get().password == key)
        // "+" stands for itself in a connection string, escaped or not.
        let plusUnescaped = encoded.replacingOccurrences(of: "%2B", with: "+")
        #expect(try MongoConnectionURI.parse("mongodb://acc:\(plusUnescaped)@db1:10255/").get().password == key)
    }

    @Test func theSheetKeepsAStoredMechanismItDoesNotKnow() {
        #expect(ConnectionSheet.mongoAuthMechanismNames(including: "") == ["SCRAM-SHA-256", "SCRAM-SHA-1"])
        #expect(ConnectionSheet.mongoAuthMechanismNames(including: "SCRAM-SHA-1") == ["SCRAM-SHA-256", "SCRAM-SHA-1"])
        #expect(ConnectionSheet.mongoAuthMechanismNames(including: "NEWER") == ["SCRAM-SHA-256", "SCRAM-SHA-1", "NEWER"])
    }
}

@MainActor
@Suite("MongoDB connection pictures", .enabled(if: ViewSnapshot.folder != nil))
struct MongoConnectionPictures {
    @Test func theAuthenticationDatabase() async throws {
        let sheet = ConnectionSheet(
            profile: ConnectionProfile(
                driverID: "mongodb", name: "Shop", host: "db.example", port: 27017, username: "app", database: "shop",
                mongoAuthDatabase: "admin"
            ),
            availableDrivers: [.mongodb],
            onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) }, onSave: { _, _ in true }
        )
        try await ViewSnapshot.write("mongo-editor", size: CGSize(width: 540, height: 900), sheet)
    }
}
