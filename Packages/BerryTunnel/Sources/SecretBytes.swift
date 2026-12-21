import Foundation

/// Key material in memory this type alone owns, overwritten before it is
/// freed.
///
/// `[UInt8]` and `Data` copy on write: a copy made anywhere (a slice, a
/// value captured by a closure) can outlive the wipe of the original. This
/// buffer is never copied implicitly; readers borrow it through
/// `withUnsafeBytes`, and the last reference wipes it.
///
/// `@unchecked Sendable`: the bytes are written once, inside `init`, and
/// only read afterwards.
final class SecretBytes: @unchecked Sendable {
    /// At least one byte long, so the base address is never null.
    private let allocation: UnsafeMutableRawBufferPointer
    let count: Int

    /// A buffer of `count` bytes filled by `initialize`; on error the partly
    /// written bytes are wiped before the error propagates.
    init(count: Int, initialize: (UnsafeMutableRawBufferPointer) throws -> Void) rethrows {
        let allocation = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 1), alignment: 1)
        allocation.initializeMemory(as: UInt8.self, repeating: 0)
        do {
            try initialize(UnsafeMutableRawBufferPointer(rebasing: allocation[0..<count]))
        } catch {
            Self.release(allocation)
            throw error
        }
        self.allocation = allocation
        self.count = count
    }

    convenience init(copying bytes: UnsafeRawBufferPointer) {
        self.init(count: bytes.count) { $0.copyMemory(from: bytes) }
    }

    convenience init(copying bytes: [UInt8]) {
        self.init(count: bytes.count) { destination in
            bytes.withUnsafeBytes { destination.copyMemory(from: $0) }
        }
    }

    deinit {
        Self.release(allocation)
    }

    func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try body(UnsafeRawBufferPointer(rebasing: allocation[0..<count]))
    }

    private static func release(_ allocation: UnsafeMutableRawBufferPointer) {
        if let base = allocation.baseAddress {
            _ = memset_s(base, allocation.count, 0, allocation.count)
        }
        allocation.deallocate()
    }
}

extension SecretBytes: Equatable {
    /// Compares in time that depends only on the lengths.
    static func == (lhs: SecretBytes, rhs: SecretBytes) -> Bool {
        lhs.withUnsafeBytes { left in
            rhs.withUnsafeBytes { right in constantTimeEqual(left, right) }
        }
    }
}

/// Byte comparison whose running time does not depend on where the inputs
/// differ, for authentication tags and key material.
func constantTimeEqual(_ lhs: UnsafeRawBufferPointer, _ rhs: UnsafeRawBufferPointer) -> Bool {
    guard lhs.count == rhs.count else { return false }
    var difference: UInt8 = 0
    for index in 0..<lhs.count {
        difference |= lhs[index] ^ rhs[index]
    }
    return difference == 0
}

/// Overwrites the bytes of a `Data` the caller owns. Best effort, as for the
/// `[UInt8]` overload: a copy that shares the storage keeps its bytes.
func wipe(_ data: inout Data) {
    data.withUnsafeMutableBytes { buffer in
        if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
    }
}
