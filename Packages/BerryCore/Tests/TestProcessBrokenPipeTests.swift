import Darwin
import Testing

/// SIGPIPE's default action kills a test run without naming the test that
/// wrote, and an ignored SIGPIPE lets a test pass over the write unnoticed.
/// Every test bundle links a handler, installed when the bundle loads, that
/// lets the write fail with EPIPE and fails the run at exit.
@Suite("Test process SIGPIPE handler")
struct TestProcessBrokenPipeTests {
    @Test func aSIGPIPEIsCaughtNotLeftToItsDefaultAction() {
        var action = sigaction()
        #expect(sigaction(SIGPIPE, nil, &action) == 0)
        let handler = unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
        #expect(handler != unsafeBitCast(SIG_DFL, to: Int.self), "SIGPIPE still ends the test process unreported")
        #expect(handler != unsafeBitCast(SIG_IGN, to: Int.self), "an ignored SIGPIPE hides the write that raised it")
    }
}
