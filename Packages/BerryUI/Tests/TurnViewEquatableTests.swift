import BerryAI
import Foundation
import Testing

@testable import BerryUI

/// A streamed token rewrites the last turn only, but every visible
/// `TurnView` was re-rendered because its closures can never compare equal.
/// `==` compares the inputs that change what a turn shows.
@MainActor
@Suite("TurnView equality")
struct TurnViewEquatableTests {
    private let turn = AITurn(role: .user, text: "hello", messageID: UUID())

    @Test func closuresDoNotMakeTwoViewsOfTheSameTurnDiffer() {
        let first = TurnView(turn: turn, onOpenMermaidInTab: { _ in }, onLayoutChange: {})
        let second = TurnView(turn: turn, onOpenMermaidInTab: { _ in }, onLayoutChange: {})
        #expect(first == second)
    }

    @Test func aChangedTurnDiffers() {
        var edited = turn
        edited.text += " world"
        #expect(TurnView(turn: turn) != TurnView(turn: edited))
    }

    @Test func streamingEditingAndSiblingStateDiffer() {
        let base = TurnView(turn: turn)
        #expect(base != TurnView(turn: turn, isStreaming: true))
        #expect(base != TurnView(turn: turn, canEditMessages: false))
        #expect(base != TurnView(turn: turn, siblingIDs: [UUID(), UUID()]))
    }
}
