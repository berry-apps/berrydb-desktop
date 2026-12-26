import BerryTunnel

/// App-facing entry point for ending SSH processes left by an earlier run,
/// and for checking the open connections after the Mac woke. The app target
/// does not depend on BerryTunnel directly.
public enum SSHProcessCleanup {
    public static func macDidWake() { SSHTunnel.macDidWake() }

    public static func endProcessesLeftByEarlierRuns() {
        SSHTunnel.endProcessesLeftByEarlierRuns()
    }
}
