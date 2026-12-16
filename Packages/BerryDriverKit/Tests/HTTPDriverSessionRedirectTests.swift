import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverKit

@Suite("HTTP driver session redirects")
struct HTTPDriverSessionRedirectTests {
    @Test("A redirect is not followed, so the request and its credentials stay on the endpoint")
    func redirectNotFollowed() async throws {
        let origin = "origin-\(UUID().uuidString)".lowercased()
        let elsewhere = "elsewhere-\(UUID().uuidString)".lowercased()
        let target = try #require(URL(string: "http://\(elsewhere)/stolen"))
        let urlSession = RedirectingStubURLProtocol.session(redirecting: origin, to: target)
        defer { urlSession.invalidateAndCancel() }
        let session = HTTPDriverSession(session: urlSession)

        var request = URLRequest(url: try #require(URL(string: "http://\(origin)/_search")))
        request.setValue("secret", forHTTPHeaderField: "api-key")
        let (_, response) = try await session.data(for: request)

        #expect(RedirectingStubURLProtocol.requests(to: elsewhere).isEmpty)
        #expect((response as? HTTPURLResponse)?.statusCode == 302)
    }
}
