import Foundation
import MCP
import Testing

@testable import BerryMCPTransport

@Suite("Host-compatible transport")
struct HostCompatibleTransportTests {
    @Test func incomingMessagesAreSanitizedOverAnyBase() async throws {
        let (client, server) = await InMemoryTransport.createConnectedPair()
        let transport = HostCompatibleTransport(base: server)
        try await client.connect()
        try await transport.connect()

        // Captured from Codex 0.154.0: an object-valued experimental entry.
        let codex = Data(
            #"{"id":1,"jsonrpc":"2.0","method":"initialize","params":{"capabilities":{"experimental":{"codex/auth-change":{}}},"clientInfo":{"name":"codex-mcp-client","version":"0.154.0"},"protocolVersion":"2025-06-18"}}"#.utf8
        )
        let plain = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        try await client.send(codex)
        try await client.send(plain)

        var received: [Data] = []
        for try await message in await transport.receive() {
            received.append(message)
            if received.count == 2 { break }
        }
        #expect(received == [HostCompatibleStdioTransport.sanitizeIncomingMessage(codex), plain])
        #expect(received[0] != codex)

        try await transport.send(plain)
        var echoed: Data?
        for try await message in await client.receive() {
            echoed = message
            break
        }
        #expect(echoed == plain)
        await transport.disconnect()
        await client.disconnect()
    }
}
