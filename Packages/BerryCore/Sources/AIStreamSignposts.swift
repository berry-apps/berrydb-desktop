import Foundation
import os

/// Signposts of the AI reply stream, from the bytes arriving to the blocks
/// drawn, for Instruments. They show where the time goes when the panel falls
/// behind the stream, which the diagnostic log only shows as a gap between
/// two counts. Cheap enough to stay in release builds: the system skips a
/// signpost nobody records.
///
/// A signpost carries event kinds, counts and sequence numbers, never text
/// from the conversation.
public enum AIStreamSignposts {
    public static let signposter = OSSignposter(subsystem: "dev.berrydb.app", category: "AIStream")

    /// Runs `body` inside an interval named `name`.
    public static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, state) }
        return try body()
    }
}
