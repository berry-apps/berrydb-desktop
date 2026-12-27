import CryptoKit
import Foundation

/// Where the BerryDB service is, which answers for licenses, the account and
/// the AI assistant, and the public key its licenses are signed with.
public struct BerryService: Equatable, Sendable {
    public let address: URL
    public let licenseKeyBase64: String

    /// The service of this copy of the app, nil when it was built without
    /// one. Every request then fails with `ServiceRequestError.noAddress`.
    ///
    /// `scripts/make_app.sh` writes both values into Info.plist. A debug
    /// build, which tests are too, takes them from its environment first
    /// (`.env`, see `.env.example`) and otherwise uses a server on this Mac.
    public static let current: BerryService? = {
        #if DEBUG
        let development: BerryService? = .local
        #else
        let development: BerryService? = nil
        #endif
        return read(
            info: { Bundle.main.object(forInfoDictionaryKey: $0) as? String },
            environment: ProcessInfo.processInfo.environment, development: development
        )
    }()

    #if DEBUG
    /// A berrydb-api on this Mac, which signs with this key unless
    /// `BERRYDB_LICENSE_SEED` is set there.
    static let local = BerryService(
        address: URL(string: "http://127.0.0.1:8787")!,
        licenseKeyBase64: "QO61pbhIAIDcPXg6qAfoNzLXZWIozEEJ9offnvoc1Xk="
    )
    #endif

    /// Without `development`, as in a release build, only `info` counts:
    /// whoever starts the app chooses its environment, and the service gets
    /// the account's token and what the assistant reads. The address must be
    /// https and the key 32 bytes; one alone is no service.
    ///
    /// With `development` the environment comes first and an unusable value
    /// is replaced by that of `development`.
    static func read(
        info: (String) -> String?, environment: [String: String], development: BerryService?
    ) -> BerryService? {
        func value(_ name: String) -> String? {
            let own = development == nil ? nil : environment[name]
            if let own, !own.isEmpty { return own }
            return info(name)
        }
        let address = value("BERRYDB_BACKEND_URL").flatMap {
            serviceAddress($0, allowsThisMac: development != nil)
        }
        let key = value("BERRYDB_LICENSE_PUBLIC_KEY").flatMap { isSigningKey($0) ? $0 : nil }
        guard let address = address ?? development?.address,
              let key = key ?? development?.licenseKeyBase64
        else { return nil }
        return BerryService(address: address, licenseKeyBase64: key)
    }

    /// `http` would send the token in clear text, so it is taken only for a
    /// server on this Mac, and there only during development.
    private static func serviceAddress(_ text: String, allowsThisMac: Bool) -> URL? {
        guard let url = URL(string: text), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        switch url.scheme?.lowercased() {
        case "https": return url
        case "http": return allowsThisMac && ["127.0.0.1", "localhost", "::1"].contains(host) ? url : nil
        default: return nil
        }
    }

    private static func isSigningKey(_ base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64) else { return false }
        return (try? Curve25519.Signing.PublicKey(rawRepresentation: data)) != nil
    }

    /// The payment page named by an answer of the service, nil when the app
    /// must not open it: anything but https, a user name in the address, or
    /// a host outside the service and the project's own domain. Checkouts
    /// open on the service's `/checkout` page.
    ///
    /// A service on this Mac is reached by the payment provider through a
    /// tunnel with a name of its own, so every https host counts there.
    static func paymentPage(_ text: String, service: URL?) -> URL? {
        guard let service, let parts = URLComponents(string: text), let url = parts.url,
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased(), !host.isEmpty,
              host.utf8.allSatisfy({ isHostByte($0) })
        else { return nil }
        if service.scheme?.lowercased() == "http" { return url }
        let isKnown = host == service.host?.lowercased() || host == domain || host.hasSuffix("." + domain)
        return isKnown ? url : nil
    }

    private static let domain = "berryhub.app"

    /// `URLComponents.host` is decoded, so an escaped `/` or `@` would
    /// otherwise count as part of a name.
    private static func isHostByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: "-"):
            true
        default:
            false
        }
    }
}

/// Why a request to the BerryDB service has no answer. The description is a
/// code, as for `LicenseClientError`; the app holds the words for it.
public enum ServiceRequestError: String, LocalizedError, Sendable {
    case noAddress = "service_no_address"
    case redirected = "service_redirected"

    public var errorDescription: String? { rawValue }
}

/// Sends every request to the BerryDB service. They carry the account's
/// token, and those of the assistant what was asked and read, so they go to
/// the server they were written for and to no other.
public struct ServiceSession: Sendable {
    private let session: URLSession

    public init(_ session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try Self.checkAddress(of: request)
        let (data, response) = try await session.data(for: request, delegate: SameServerRedirects.shared)
        try Self.checkAnswer(response)
        return (data, response)
    }

    public func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try Self.checkAddress(of: request)
        let (bytes, response) = try await session.bytes(for: request, delegate: SameServerRedirects.shared)
        try Self.checkAnswer(response)
        return (bytes, response)
    }

    /// A request made without a service has a path and no host.
    private static func checkAddress(of request: URLRequest) throws {
        guard let host = request.url?.host, !host.isEmpty else { throw ServiceRequestError.noAddress }
    }

    private static func checkAnswer(_ response: URLResponse) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { return }
        if (300...399).contains(status) { throw ServiceRequestError.redirected }
    }
}

/// Follows a redirect only to the same scheme, host and port. For any other,
/// nil hands the redirect itself back as the response
/// (https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/urlsession(_:task:willperformhttpredirection:newrequest:completionhandler:)).
private final class SameServerRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = SameServerRedirects()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let from = Self.server(task.originalRequest?.url)
        let to = Self.server(request.url)
        completionHandler(from != nil && from == to ? request : nil)
    }

    private static func server(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }
}
