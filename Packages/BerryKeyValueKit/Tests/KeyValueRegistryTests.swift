import BerryDriverKit
import Foundation
import Testing

@testable import BerryKeyValueKit

private struct FakeKeyValueDriver: KeyValueDriver {
    static let id: DriverID = .redis
    static let displayName = "Fake"
    static let capabilities = KeyValueCapabilities()
    init() {}
    func connect(_ config: ConnectionConfig) async throws -> any KeyValueConnection {
        fatalError("not exercised by these tests")
    }
}

@Suite("KeyValueRegistry")
struct KeyValueRegistryTests {
    @Test func registeredDriverIsFindableByID() {
        KeyValueRegistry.register(FakeKeyValueDriver.self)
        #expect(KeyValueRegistry.registered.contains(.redis))
        #expect(KeyValueRegistry.driverType(for: .redis) is FakeKeyValueDriver.Type)
    }

    @Test func unregisteredDriverReturnsNil() {
        // Compared through the driver's id, not as a metatype. For
        // `#expect(metatype == nil)` Swift 6.2 infers the right operand as
        // `(any (~Copyable & ~Escapable).Type)?`, the parameter type of the
        // standard library's metatype `==`. The Swift runtime in macOS 15
        // returns no metadata for that type as a generic argument, so the
        // test process built by Xcode 26.3 died on SIGSEGV in
        // swift_checkMetadataState below `__checkBinaryOperation` (crash
        // report of a release-mode run on the macos-15 runner). Runtime fix:
        // https://github.com/swiftlang/swift/pull/84921, not in macOS 15.
        // The inference is tracked in
        // https://github.com/swiftlang/swift/issues/89402; the macOS 15 crash
        // is reported there in
        // https://github.com/swiftlang/swift/issues/89402#issuecomment-7912168525,
        // and https://github.com/swiftlang/swift/pull/89400 would stop the
        // compiler emitting this metadata. The plain comparison can return
        // once the oldest macOS the tests run on has the runtime fix, or the
        // toolchain no longer infers the type.
        #expect(KeyValueRegistry.driverType(for: .mongodb)?.id == nil)
    }
}
