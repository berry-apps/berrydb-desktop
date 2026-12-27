import Foundation

/// What a request does on the server, which decides what happens when the
/// connection goes before its answer is there.
///
/// A server closes a connection that was idle for a while, and the close can
/// cross the next request on the way. Qdrant does so after 5 seconds
/// (https://github.com/qdrant/qdrant/blob/v1.20.4/config/config.yaml#L403-L405),
/// a load balancer in front of a server after its own idle time, 60 seconds on
/// AWS
/// (https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html);
/// Elasticsearch documents no such limit of its own
/// (https://www.elastic.co/docs/reference/elasticsearch/configuration-reference/networking-settings).
/// URLSession cannot tell whether the request arrived, so it leaves repeating
/// anything but an idempotent method to the app
/// (https://developer.apple.com/library/archive/qa/qa1941/_index.html).
/// On macOS 27.3 it repeated a GET, and no POST, PUT or DELETE.
public enum HTTPRequestEffect: Sendable {
    /// Saves nothing, whatever its method: a search is a POST. Sent once more.
    case reads
    /// Leaves the same behind when it is carried out twice, such as a
    /// document written under a known id. Sent once more.
    case writesTheSame
    /// The server refuses it once it has been carried out, such as the
    /// creation of a collection. Sent once more, but any refusal then does
    /// not tell whether the first request did it.
    case writesOnce
    /// Any other write. Never sent again.
    case writes
    /// Part of an open transaction, which is undone with the connection.
    /// Never sent again.
    case undoneWhenLost

    private var isRepeated: Bool {
        switch self {
        case .reads, .writesTheSame, .writesOnce: true
        case .writes, .undoneWhenLost: false
        }
    }

    private var leavesDoubt: Bool {
        switch self {
        case .writesTheSame, .writesOnce, .writes: true
        case .reads, .undoneWhenLost: false
        }
    }

    /// Throws when the answer does not tell what became of the write. A
    /// gateway answers 502 or 504 for a request it has passed on
    /// (https://www.rfc-editor.org/rfc/rfc9110#section-15.6.3), and a refusal
    /// of the second request can be about what the first one did or is still
    /// doing.
    private func checked(_ answer: (Data, URLResponse), afterFirst: Bool) throws -> (Data, URLResponse) {
        let status = (answer.1 as? HTTPURLResponse)?.statusCode ?? 0
        let isOpen = switch self {
        case .reads, .undoneWhenLost: false
        case .writesOnce where afterFirst: status >= 400
        case .writesTheSame where afterFirst: [409, 429].contains(status) || status >= 500
        case .writesOnce, .writesTheSame, .writes: [502, 504].contains(status)
        }
        if isOpen { throw DriverError.writeOutcomeUnknown }
        return answer
    }

    /// Failures from before a request is sent. After any other one the
    /// server may have it.
    private static let failuresToConnect: Set<URLError.Code> = [
        .badURL, .unsupportedURL, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet,
        .dataNotAllowed, .internationalRoamingOff, .callIsActive, .appTransportSecurityRequiresSecureConnection,
        .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
        .clientCertificateRequired,
    ]

    /// Sends `request` through `send`, and once more where that is safe.
    /// The second argument of `send` asks for a connection that no request
    /// has used: every pooled one can have been idle as long as the lost one.
    /// Throws `DriverError` only.
    public func send(
        _ request: URLRequest,
        through send: (_ request: URLRequest, _ onNewConnection: Bool) async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        let started = ContinuousClock.now
        do {
            do {
                return try checked(await send(request, false), afterFirst: false)
            } catch let lost as URLError where lost.code == .networkConnectionLost && isRepeated {
                // Both attempts share the time limit of one.
                var second = request
                second.timeoutInterval -= started.duration(to: .now) / .seconds(1)
                guard second.timeoutInterval > 0 else { throw lost }
                try Task.checkCancellation()
                do {
                    return try checked(await send(second, true), afterFirst: true)
                } catch let error as URLError where leavesDoubt && error.code != .cancelled {
                    // Whatever stopped the second request, the first one can
                    // have been carried out.
                    throw lost
                }
            }
        } catch let error as DriverError {
            throw error
        } catch let error where error is CancellationError || (error as? URLError)?.code == .cancelled {
            throw DriverError.cancelled
        } catch let error as URLError where leavesDoubt && !Self.failuresToConnect.contains(error.code) {
            throw DriverError.writeOutcomeUnknown
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            throw DriverError.answerTooLong
        } catch {
            throw DriverError.connectionFailed(error.localizedDescription)
        }
    }
}
