import BerryCore
import BerryDriverKit
import Foundation
import Testing

@testable import BerryKeyValueKit

@Suite("KeyValueDangerGuard")
struct KeyValueDangerGuardTests {
    private let target = WriteTarget(sessionID: UUID(), connectionName: "Cache", databaseName: nil, driver: nil)
    private let production = ProtectionPolicy(isProduction: true, softDeletionConfirms: true)
    private let unlabelled = ProtectionPolicy(isProduction: false, softDeletionConfirms: true)

    private func level(_ change: KeyValueChangeSet, _ policy: ProtectionPolicy) -> DangerLevel {
        ProtectionGate.level(
            for: [KeyValueDangerGuard.classify(change, display: "shown")], policy: policy, target: target
        )
    }

    @Test(arguments: [KeyValueChangeSet.delete(key: "session:1"), .expire(key: "session:1", ttl: 60),
                       .expireAt(key: "session:1", date: .distantFuture)])
    func deleteIsTypedOnProduction(_ change: KeyValueChangeSet) {
        let operations = KeyValueDangerGuard.classify(change, display: "shown")
        #expect(operations.map(\.effect) == [.schemaDrop(.drop)])
        #expect(operations.map(\.display) == ["shown"])
        #expect(level(change, production) == .typedConfirm(objectName: "session:1", reason: .dropOnProduction))
        #expect(level(change, unlabelled) == .confirm(.dropObject))
    }

    @Test(arguments: [
        KeyValueChangeSet.hashFieldDelete(key: "h", field: "f"),
        .listRemove(key: "l", index: 0, value: "v"),
        .setRemove(key: "s", member: "m"),
        .sortedSetRemove(key: "z", member: "m"),
    ])
    func removingOneElementIsABoundedDelete(_ change: KeyValueChangeSet) {
        #expect(KeyValueDangerGuard.classify(change, display: "shown").map(\.effect)
            == [.dataWrite(.delete, hasTopLevelWhere: true)])
        #expect(level(change, production) == .confirm(.writeOnProduction))
        #expect(level(change, unlabelled) == .confirm(.deleteData))
    }

    @Test(arguments: [
        KeyValueChangeSet.create(key: "k", value: "v", ttl: nil),
        .create(key: "k", value: "v", ttl: 30),
        .hashFieldSet(key: "h", field: "f", value: "v"),
        .stringReplace(key: "k", value: "v", expected: "u"),
        .persist(key: "k"),
        .hashFieldReplace(key: "h", field: "f", value: "v", expected: "u"),
        .sortedSetScore(key: "z", member: "m", score: 2, expected: 1),
        .listPush(key: "l", value: "v", end: .tail),
        .setAdd(key: "s", member: "m"),
        .sortedSetAdd(key: "z", member: "m", score: 1),
        .streamAdd(key: "x", field: "f", value: "v"),
    ])
    func everyOtherWriteAsksOnProductionOnly(_ change: KeyValueChangeSet) {
        #expect(level(change, production) == .confirm(.writeOnProduction))
        #expect(level(change, unlabelled) == .safe)
    }
}
