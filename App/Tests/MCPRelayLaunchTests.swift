import Foundation
import Security
import Testing

@testable import BerryAppShell

@Suite("MCP relay launch")
struct MCPRelayLaunchTests {
    @Test func appStoreRequirementParses() {
        var requirement: SecRequirement?
        #expect(
            SecRequirementCreateWithString(MCPRelayLaunch.releasePeerRequirement as CFString, [], &requirement)
                == errSecSuccess
        )
        #expect(requirement != nil)
    }

    @Test func requirementNamesTheHelperAndBothSignatures() {
        let text = MCPRelayLaunch.releasePeerRequirement
        #expect(text.contains(#"identifier "dev.berrydb.mcp""#))
        #expect(text.contains("certificate leaf[field.1.2.840.113635.100.6.1.9]"))
        #expect(text.contains(#"certificate leaf[subject.OU] = "\#(MCPRelayLaunch.teamIdentifier)""#))
    }
}
