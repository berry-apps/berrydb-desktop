import NIOCore
import NIOSSH

extension NIOSSHUserAuthenticationOffer.Offer {
    /// Offers the key of `identity`, with a signature `signIn` makes. SwiftNIO
    /// SSH sends the key and the signature unread, so any kind of key works.
    static func signed(by identity: SSHIdentity, in signIn: SSHServerSignIn) -> Self {
        let signer = NIOSSHUserAuthenticationOffer.Offer.PublicKeySigner(
            algorithm: identity.signInAlgorithm(identity.ownAlgorithm),
            publicKey: ByteBuffer(bytes: identity.signInKey)
        ) { data, promise in
            signIn.sign(Array(data.readableBytesView), with: identity) { result in
                promise.completeWith(result.map { ByteBuffer(bytes: $0) })
            }
        }
        return .publicKeySigner(signer)
    }
}

/// Passes the user authentication of SwiftNIO SSH on to an
/// `SSHServerSignIn`, which knows none of the library's types.
///
/// SwiftNIO SSH keeps this object while the connection stands
/// (`ActiveState.role` at 0.15.5) and calls it no more once the server has
/// let the client in. The key and the password go as the sign-in ends, so a
/// tunnel does not hold them for as long as it is open. A later sign-in reads
/// the key again.
///
/// `@unchecked Sendable`: SwiftNIO SSH calls the delegate on the
/// connection's event loop only, where the sign-in ends too.
final class NIOSSHSignInDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private var offer: NIOSSHUserAuthenticationOffer.Offer?
    private var password: String?
    private let signIn: SSHServerSignIn
    /// Set between the two calls that report a partial success.
    private var acceptedPart = false

    /// `offer` is the one for the credential of `hop`.
    init(_ hop: SSHHop, offer: NIOSSHUserAuthenticationOffer.Offer, signIn: SSHServerSignIn) {
        username = hop.username
        password = hop.passwordToSend
        self.offer = offer
        self.signIn = signIn
        signIn.onEnd = { [weak self] in
            self?.offer = nil
            self?.password = nil
        }
    }

    var holdsSecrets: Bool { offer != nil || password != nil }

    func authenticationPartiallySucceeded(remainingMethods: NIOSSHAvailableUserAuthenticationMethods) {
        acceptedPart = true
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        var listed: SSHServerMethods = []
        if availableMethods.contains(.publicKey) { listed.insert(.key) }
        if availableMethods.contains(.password) { listed.insert(.password) }
        if availableMethods.contains(.keyboardInteractive) { listed.insert(.questions) }
        let wasAccepted = acceptedPart
        acceptedPart = false
        do {
            let next: NIOSSHUserAuthenticationOffer.Offer
            switch try signIn.next(listed, acceptedPart: wasAccepted) {
            case .list: next = .none
            case .key: next = offer ?? NIOSSHUserAuthenticationOffer.Offer.none
            case .password: next = .password(.init(password: password ?? ""))
            case .questions: next = .keyboardInteractive
            case .typedPassword:
                return signIn.askPassword { [self] typed in
                    guard let typed else { return nextChallengePromise.fail(CancellationError()) }
                    nextChallengePromise.succeed(request(.password(.init(password: typed))))
                }
            }
            nextChallengePromise.succeed(request(next))
        } catch {
            nextChallengePromise.fail(error)
        }
    }

    /// The service name is not sent: SwiftNIO SSH always asks for
    /// ssh-connection (`SSHMessage.UserAuthRequestMessage.init(request:sessionID:)`).
    private func request(_ offer: NIOSSHUserAuthenticationOffer.Offer) -> NIOSSHUserAuthenticationOffer {
        NIOSSHUserAuthenticationOffer(username: username, serviceName: "ssh-connection", offer: offer)
    }

    /// The library drops an answer that comes too late, and has already
    /// answered a request without prompts.
    func keyboardInteractiveRequestReceived(
        _ request: NIOSSHKeyboardInteractiveRequest,
        responsePromise: EventLoopPromise<NIOSSHKeyboardInteractiveResponse>
    ) {
        let prompts = request.prompts.map { SSHServerQuestion.Prompt(text: $0.prompt, echoes: $0.echo) }
        signIn.received(name: request.name, instruction: request.instruction, prompts: prompts) { answers in
            responsePromise.succeed(NIOSSHKeyboardInteractiveResponse(answers: answers))
        }
    }
}
