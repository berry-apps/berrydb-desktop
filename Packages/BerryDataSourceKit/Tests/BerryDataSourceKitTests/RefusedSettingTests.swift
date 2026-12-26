import BerryDataSourceKit
import Testing

@Suite("Settings a server refuses")
struct RefusedSettingTests {
    /// A server that knows `known` and answers with the first of the others,
    /// or without a name.
    private func refused(_ names: [String], known: Set<String>, saysWhich: Bool) async throws -> [String] {
        try await RefusedSetting.leavingOut(names.map { ($0, .int(1)) }) { settings in
            guard let unknown = settings.first(where: { !known.contains($0.name) }) else { return }
            throw DataSourceError.queryFailed(saysWhich ? "unknown setting [\(unknown.name)] please check" : "Bad request")
        }.map(\.name)
    }

    @Test func onlyWhatIsRefusedIsLeftOut() async throws {
        let names = ["index.a", "index.b", "index.c", "index.d"]
        #expect(try await refused(names, known: Set(names), saysWhich: true).isEmpty)
        #expect(try await refused(names, known: ["index.a", "index.b", "index.d"], saysWhich: false) == ["index.c"])
        #expect(try await refused(names, known: ["index.a", "index.d"], saysWhich: true) == ["index.b", "index.c"])
        // Nothing tells which: the collection is made without any.
        #expect(try await refused(names, known: ["index.a", "index.d"], saysWhich: false) == names)
    }

    /// The fields that use what was left out go too, and the others stay.
    @Test func aSettingIsFoundByTheValueTheServerNames() async throws {
        let uses = BerryDocument.object([("type", .string("text")), ("analyzer", .string("folding"))])
        let plain = BerryDocument.object([("type", .string("text"))])
        let settings: RefusedSetting.Settings = [
            ("mappings.properties.note", plain), ("mappings.properties.title", uses), ("mappings.properties.body", uses),
        ]
        let refused = try await RefusedSetting.leavingOut(settings) { settings in
            guard !settings.contains(where: { $0.value == uses }) else {
                throw DataSourceError.queryFailed("analyzer [folding] has not been configured in mappings")
            }
        }
        #expect(refused.map(\.name) == ["mappings.properties.title", "mappings.properties.body"])
        #expect(refused.allSatisfy { $0.reason.contains("folding") })
    }

    @Test func aLostConnectionIsNoRefusal() async throws {
        await #expect(throws: DataSourceError.self) {
            _ = try await RefusedSetting.leavingOut([("a", .int(1))]) { _ in throw DataSourceError.connectionLost("cut") }
        }
        // What fails without any setting is not about them.
        await #expect(throws: DataSourceError.self) {
            _ = try await RefusedSetting.leavingOut([("a", .int(1))]) { _ in throw DataSourceError.queryFailed("exists") }
        }
    }
}
