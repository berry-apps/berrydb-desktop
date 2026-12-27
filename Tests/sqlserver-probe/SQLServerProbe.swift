import BerryDriverKit
import BerryDriverSQLServer
import CFreeTDS
import Foundation

/// Runs the SQL Server driver through the steps given as arguments and prints
/// one line for each:
///
/// - `open=<port>` connects to 127.0.0.1;
/// - `tls=<mode>` and `ca=<path>` set the TLS mode and the CA file of the
///   connections after it;
/// - `host=<name>` makes them ones to that host whose SSH tunnel ends at
///   127.0.0.1;
/// - `known=<path>` holds them to the certificate in that file;
/// - `run=<sql>` runs a statement on the connection opened last;
/// - `login-seconds=<n>` bounds the logins after it, which the driver does
///   itself, with a longer time, at the first one;
/// - `handler=default` puts DB-Library's own error handler back, after a
///   login, so that the next one that fails ends the process;
/// - `signal=<number>` sends the process a signal, and goes on after a while
///   if it is ignored.
///
/// A line is the step, `ok` or the case of the `DriverError`, and its text.
/// The last line is `end`: without it, something ended the process.
///
/// Without any step the program returns from `main`, as the helper of
/// `swift test` does. With steps it calls exit() itself.
@main
enum SQLServerProbe {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard CommandLine.arguments.count > 1 else {
            print("end")
            return
        }
        Task {
            await runSteps()
            print("end")
            exit(0)
        }
        dispatchMain()
    }

    private static func runSteps() async {
        var connection: SQLServerConnection?
        var tlsMode = TLSMode.prefer
        var caCertPath: String?
        var tunneledHost: String?
        var known: Data?
        for argument in CommandLine.arguments.dropFirst() {
            let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
            guard let step = parts.first, let value = parts.last, parts.count == 2 else {
                fatalError("not a step: \(argument)")
            }
            do {
                switch step {
                case "open":
                    var config = ConnectionConfig(
                        driver: .sqlserver, name: "probe", host: tunneledHost ?? "127.0.0.1", port: Int(value),
                        username: "sa", password: "not-a-password", tlsMode: tlsMode, caCertPath: caCertPath
                    )
                    if tunneledHost != nil { config = config.replacingEndpoint(host: "127.0.0.1", port: Int(value) ?? 0) }
                    if let known {
                        let trusted = TrustedCertificate(certificate: known, authority: known, name: nil)
                        config = config.recognised(as: .trusted([trusted]))
                    }
                    connection = try await SQLServerConnection(config: config)
                case "tls":
                    guard let mode = TLSMode(rawValue: value) else { fatalError("not a TLS mode: \(value)") }
                    tlsMode = mode
                case "ca":
                    caCertPath = value
                case "known":
                    known = try ServerTrust.certificates(inPEMFile: value).first
                case "host":
                    tunneledHost = value
                case "run":
                    guard let connection else { throw DriverError.notConnected }
                    for try await _ in connection.execute(value) {}
                case "login-seconds":
                    dbsetlogintime(Int32(value) ?? 1)
                case "handler":
                    dberrhandle(nil)
                case "signal":
                    kill(getpid(), Int32(value) ?? SIGTERM)
                    // Another thread may be the one that gets it.
                    sleep(2)
                default:
                    fatalError("not a step: \(argument)")
                }
                print("\(step)|ok|")
            } catch {
                print("\(step)|\(describe(error))")
            }
        }
    }

    private static func describe(_ error: any Error) -> String {
        switch error as? DriverError {
        case .connectionFailed(let text): "connectionFailed|\(text)"
        case .connectionLost(let text): "connectionLost|\(text)"
        case .queryFailed(let text, _, _): "queryFailed|\(text)"
        case .notConnected: "notConnected|"
        default: "other|\(error)"
        }
    }
}
