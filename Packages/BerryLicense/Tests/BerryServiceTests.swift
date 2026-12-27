import BerryDriverTestKit
import CryptoKit
import Foundation
import Testing

@testable import BerryLicense

extension BerryService {
    /// `BerryService.local`, which a release build leaves out. The tests run
    /// in both configurations.
    static let onThisMac = BerryService(
        address: URL(string: "http://127.0.0.1:8787")!,
        licenseKeyBase64: "QO61pbhIAIDcPXg6qAfoNzLXZWIozEEJ9offnvoc1Xk="
    )
}

/// Which server and which license key a copy of the app uses.
@Suite("The BerryDB service of a build")
struct BerryServiceTests {
    private static let address = "https://service.example.com"
    private static let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
    private static let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()

    private static func values(_ address: String?, _ key: String?) -> [String: String] {
        var values: [String: String] = [:]
        values["BERRYDB_BACKEND_URL"] = address
        values["BERRYDB_LICENSE_PUBLIC_KEY"] = key
        return values
    }

    private static func release(_ info: [String: String], environment: [String: String] = [:]) -> BerryService? {
        BerryService.read(info: { info[$0] }, environment: environment, development: nil)
    }

    private static func development(_ info: [String: String], environment: [String: String] = [:]) -> BerryService? {
        BerryService.read(info: { info[$0] }, environment: environment, development: .onThisMac)
    }

    @Test func aReleaseReadsInfoPlistAndNotTheEnvironment() {
        let environment = Self.values("https://other.example.com", Self.otherKey)
        let service = Self.release(Self.values(Self.address, Self.key), environment: environment)
        #expect(service?.address.absoluteString == Self.address)
        #expect(service?.licenseKeyBase64 == Self.key)
        #expect(Self.release([:], environment: environment) == nil)
    }

    @Test(arguments: [
        nil, "", "http://127.0.0.1:8787", "http://service.example.com", "https://", "service.example.com",
    ] as [String?])
    func aReleaseNeedsAnHTTPSAddress(address: String?) {
        #expect(Self.release(Self.values(address, Self.key)) == nil)
    }

    @Test(arguments: [nil, "", "not base64", "c2hvcnQ="] as [String?])
    func aReleaseNeedsAWholeKey(key: String?) {
        #expect(Self.release(Self.values(Self.address, key)) == nil)
    }

    @Test func aDebugBuildTakesTheEnvironmentFirst() {
        let service = Self.development(
            Self.values(Self.address, Self.key), environment: Self.values("http://localhost:9000", Self.otherKey)
        )
        #expect(service?.address.absoluteString == "http://localhost:9000")
        #expect(service?.licenseKeyBase64 == Self.otherKey)
    }

    @Test func aDebugBuildFallsBackToThisMac() {
        #if DEBUG
        #expect(BerryService.local == .onThisMac)
        #endif
        #expect(Self.development([:]) == .onThisMac)
        #expect(Self.development(Self.values("http://service.example.com", nil)) == .onThisMac)
        #expect(Self.development(Self.values("not a url", nil)) == .onThisMac)
        #expect(Self.development(Self.values(Self.address, nil))?.address.absoluteString == Self.address)
    }

    @Test(arguments: ["http://127.0.0.1:8787", "http://localhost:8787", "http://[::1]:8787"])
    func aDebugBuildMayUseHTTPOnThisMac(address: String) {
        #expect(Self.development(Self.values(address, nil))?.address.absoluteString == address)
    }

    // MARK: - Payment page

    private static let production = URL(string: "https://api-db.berryhub.app")!

    @Test(arguments: [
        "https://api-db.berryhub.app/checkout?_ptxn=txn_1", "https://berryhub.app/checkout",
        "https://DB.BerryHub.app/checkout",
    ])
    func thePaymentPageOfTheProjectOpens(address: String) {
        #expect(BerryService.paymentPage(address, service: Self.production)?.absoluteString == address)
    }

    @Test(arguments: [
        "http://api-db.berryhub.app/checkout", "file:///Applications/Example.app", "berrydb://checkout",
        "https://example.com/checkout", "https://notberryhub.app/checkout", "https://berryhub.app.example.com/",
        "https://api-db.berryhub.app@example.com/", "https://user@api-db.berryhub.app/checkout",
        "https://example.com%2f.berryhub.app/", "https:///checkout", "checkout", "",
    ])
    func anyOtherPaymentAddressDoesNot(address: String) {
        #expect(BerryService.paymentPage(address, service: Self.production) == nil)
    }

    @Test func aServiceOnThisMacMayNameATunnel() {
        let local = BerryService.onThisMac.address
        #expect(BerryService.paymentPage("https://tunnel.example.com/checkout", service: local) != nil)
        #expect(BerryService.paymentPage("http://tunnel.example.com/checkout", service: local) == nil)
        #expect(BerryService.paymentPage("https://api-db.berryhub.app/checkout", service: nil) == nil)
    }

    @MainActor
    @Test func aTopUpWithAnUnknownPaymentPageFails() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"checkout_url":"file:///Applications/Example.app"}"#) }
        defer { server.stop() }
        let client = LicenseClient(baseURL: URL(string: "http://127.0.0.1:\(server.port)")!)
        let manager = LicenseManager(client: client, publicKeyBase64: Self.key)

        let page = await manager.startTopup(amountCents: 499, token: "token")

        #expect(page == nil)
        #expect(manager.lastError == LicenseManager.unknownPaymentPageCode)
        #expect(!manager.isAwaitingTopup)
    }
}

/// On sockets, because what URLSession sends again after a 307 shows only
/// there.
@Suite("Requests to the BerryDB service")
struct ServiceSessionTests {
    private static func url(_ server: LoopbackHTTPStub, _ path: String = "") -> URL {
        URL(string: "http://127.0.0.1:\(server.port)\(path)")!
    }

    @Test(arguments: [301, 302, 303, 307, 308])
    func aRedirectToAnotherServerIsAnError(status: Int) async throws {
        let other = try LoopbackHTTPStub { _ in .answer("{}") }
        defer { other.stop() }
        let target = Self.url(other, "/elsewhere").absoluteString
        let service = try LoopbackHTTPStub { _ in .answer("", status: status, headers: ["Location": target]) }
        defer { service.stop() }

        await #expect(throws: ServiceRequestError.redirected) {
            _ = try await LicenseClient(baseURL: Self.url(service)).topup(amountCents: 499, token: "token")
        }
        #expect(service.requests.count == 1)
        #expect(other.requests.isEmpty)
    }

    @Test func aRedirectOnTheSameServerIsFollowed() async throws {
        let service = try LoopbackHTTPStub { request in
            request.line.contains("/moved") ? .answer("{}") : .answer("", status: 307, headers: ["Location": "/moved"])
        }
        defer { service.stop() }
        let (data, _) = try await ServiceSession().data(for: URLRequest(url: Self.url(service, "/start")))
        #expect(String(decoding: data, as: UTF8.self) == "{}")
    }

    @Test func withoutAnAddressNothingIsSent() async {
        await #expect(throws: ServiceRequestError.noAddress) {
            _ = try await LicenseClient(baseURL: nil).refresh(token: "token")
        }
        await #expect(throws: ServiceRequestError.noAddress) {
            _ = try await ServiceSession().data(for: URLRequest(url: URL(fileURLWithPath: "/")))
        }
    }
}
