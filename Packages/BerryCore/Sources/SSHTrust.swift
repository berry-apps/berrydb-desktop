import BerryTunnel
import Foundation

/// UI-facing entry point for the SSH known-hosts pin.
/// BerryUI doesn't depend on BerryTunnel directly, so the "trust the changed
/// key" action is exposed here on the standard store.
public enum SSHTrust {
    /// Records the presented host key as trusted — used only after the user
    /// explicitly confirms a changed key out of band.
    public static func trustHostKey(host: String, port: Int, fingerprint: String) {
        KnownHostsStore.standard().trust(host: host, port: port, fingerprint: fingerprint)
    }

    /// Allows `algorithms`, outdated ones the system ssh offers only when
    /// told to, for the SSH server at `host:port` alone, after the user
    /// agreed. Names outside the store's fixed list are ignored.
    public static func allowLegacyAlgorithms(_ algorithms: [String], host: String, port: Int) {
        KnownHostsStore.standard().allowLegacyAlgorithms(algorithms, host: host, port: port)
    }

    /// The outdated algorithms allowed for `host:port`, empty when none is.
    public static func legacyAlgorithms(host: String, port: Int) -> [String] {
        KnownHostsStore.standard().legacyAlgorithms(host: host, port: port)
    }

    /// Withdraws the outdated algorithms allowed for `host:port`; the next
    /// connection that needs one asks again.
    public static func revokeLegacyAlgorithms(host: String, port: Int) {
        KnownHostsStore.standard().revokeLegacyAlgorithms(host: host, port: port)
    }
}
