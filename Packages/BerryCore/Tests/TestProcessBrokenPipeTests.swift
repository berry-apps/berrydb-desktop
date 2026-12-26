import Darwin
import Foundation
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

    /// A test target that does not link the handler runs unprotected when
    /// SwiftPM builds one bundle per target, as it does locally. The manifest
    /// lists the dependency in each target rather than adding it in a loop,
    /// because scripts/check-dependency-sources.sh refuses any use of the
    /// `package` constant past its declaration.
    @Test func everyTestTargetLinksTheHandler() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        let blocks = manifest.components(separatedBy: ".testTarget(").dropFirst()
        #expect(!blocks.isEmpty)
        for block in blocks {
            let declaration = block.components(separatedBy: "\n        ),").first ?? block
            let name = declaration.firstMatch(of: /name: "([^"]+)"/)?.1 ?? "unnamed"
            #expect(declaration.contains("\"TestBrokenPipeGuard\""), "\(name) does not link TestBrokenPipeGuard")
        }
    }
}
