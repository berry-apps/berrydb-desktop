import BerryTunnel

/// App-facing entry point for ending SSH processes left by an earlier run.
/// The app target does not depend on BerryTunnel directly.
public enum SSHProcessCleanup {
    public static func endProcessesLeftByEarlierRuns() {
        SSHTunnel.endProcessesLeftByEarlierRuns()
    }
}
