import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// The two saved connections that stand beside each other.
@MainActor
@Suite("Choosing two connections")
struct PairChoiceTests {
    /// The saved connections, which change while a choice is open.
    @MainActor private final class Saved {
        var profiles: [ConnectionProfile]
        init(_ profiles: [ConnectionProfile]) { self.profiles = profiles }
    }

    private let dev = ComparedShops.profile("Dev"), staging = ComparedShops.profile("Staging")
    private let store = ComparedShops.profile("Store", driver: "mysql"), branch = ComparedShops.profile("Branch", driver: "mysql")
    private let file = ComparedShops.profile("File", driver: "sqlite"), cache = ComparedShops.profile("Cache", driver: "redis")

    private func pair(
        _ saved: Saved, source: ConnectionProfile? = nil, isOffered: @escaping (DriverID) -> Bool = { _ in true }
    ) -> PairChoice {
        PairChoice(source: source?.id, profiles: { saved.profiles }, isOffered: isOffered)
    }

    @Test func onlyConnectionsOfOneEngineStandBesideEachOther() {
        let choice = pair(Saved([dev, staging, store, file, cache]), isOffered: { $0 != .sqlite })
        // Neither the engine that is not offered nor one without a schema.
        #expect(choice.connections(on: .source).map(\.name) == ["Dev", "Staging", "Store"])
        #expect(choice.connections(on: .target).map(\.name) == ["Dev", "Staging", "Store"])
        choice.source = dev.id
        #expect(choice.connections(on: .source).map(\.name) == ["Dev", "Staging", "Store"])
        #expect(choice.connections(on: .target).map(\.name) == ["Dev", "Staging"])
        // One that is not offered does not count.
        choice.target = store.id
        #expect(choice.target == nil && choice.profiles == nil)
        choice.target = staging.id
        #expect(choice.profiles == [.source: dev, .target: staging])
        #expect(pair(Saved([file]), source: file, isOffered: { $0 != .sqlite }).source == nil)
    }

    @Test func aSourceOfAnotherEngineTakesTheTargetAway() {
        let choice = pair(Saved([dev, staging, store, branch]), source: dev)
        choice.target = staging.id
        choice.source = staging.id
        #expect(choice.target == staging.id)
        choice.source = store.id
        #expect(choice.source == store.id && choice.target == nil)
        // It does not come back with an engine that it would fit.
        choice.source = dev.id
        #expect(choice.target == nil)
    }

    @Test func theSidesChangePlaces() {
        let choice = pair(Saved([dev, staging, store]), source: dev)
        choice.swap()
        #expect(choice.source == nil && choice.target == dev.id)
        choice.source = staging.id
        choice.swap()
        #expect(choice.source == dev.id && choice.target == staging.id)
    }

    @Test func connectionsOfOneNameAreToldApart() {
        let shop = ComparedShops.profile("Shop", host: "db1"), moved = ComparedShops.profile("Shop", host: "db2")
        let choice = pair(Saved([shop, moved, dev]))
        #expect(choice.label(of: shop) == "Shop (db1)" && choice.label(of: moved) == "Shop (db2)" && choice.label(of: dev) == "Dev")
    }

    @Test func twoAccountsOfOneServerAreTheSameTwice() {
        var admin = ComparedShops.profile("Admin", host: "DEV")
        admin.username = "admin"
        let archive = ComparedShops.profile("Archive", host: "dev", database: "archive")
        let choice = pair(Saved([dev, admin, archive]), source: dev)
        #expect(!choice.isSameTwice)
        choice.target = admin.id
        #expect(choice.isSameTwice && choice.profiles != nil)
        choice.target = archive.id
        #expect(!choice.isSameTwice)
        // The same connection on both sides can be chosen.
        choice.target = dev.id
        #expect(choice.target == dev.id && choice.isSameTwice)
    }

    @Test func aDeletedConnectionIsNoLongerChosen() {
        let saved = Saved([dev, staging])
        let choice = pair(saved, source: dev)
        choice.target = staging.id
        saved.profiles = [staging]
        #expect(choice.source == nil && choice.target == staging.id && choice.profiles == nil)
        saved.profiles = []
        #expect(choice.target == nil)
    }
}
