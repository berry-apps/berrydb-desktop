import BerryDriverKit
import BerryDriverSQLServer
import CFreeTDS
import Foundation

/// Runs the SQL Server driver through the steps given as arguments and prints
/// one line for each:
///
/// - `open=<port>` connects to 127.0.0.1;
/// - `run=<sql>` runs a statement on the connection opened last;
/// - `call=ping` and `call=close` call that function of it;
/// - `login-seconds=<n>` bounds the logins after it, which the driver does
///   itself, with a longer time, at the first one.
///
/// A line is the step, `ok` or the case of the `DriverError`, and its text.
/// The last line is `end`: without it, something ended the process.
@main
enum SQLServerProbe {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        var connection: SQLServerConnection?
        for argument in CommandLine.arguments.dropFirst() {
            let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
            guard let step = parts.first, let value = parts.last, parts.count == 2 else {
                fatalError("not a step: \(argument)")
            }
            do {
                switch step {
                case "open":
                    connection = try await SQLServerConnection(config: ConnectionConfig(
                        driver: .sqlserver, name: "probe", host: "127.0.0.1", port: Int(value),
                        username: "sa", password: "not-a-password"
                    ))
                case "run":
                    guard let connection else { throw DriverError.notConnected }
                    for try await _ in connection.execute(value) {}
                case "call":
                    guard let connection else { throw DriverError.notConnected }
                    if value == "close" {
                        await connection.close()
                    } else if await !connection.ping() {
                        throw DriverError.notConnected
                    }
                case "login-seconds":
                    dbsetlogintime(Int32(value) ?? 1)
                default:
                    fatalError("not a step: \(argument)")
                }
                print("\(step)|ok|")
            } catch {
                print("\(step)|\(describe(error))")
            }
        }
        print("end")
    }

    private static func describe(_ error: any Error) -> String {
        switch error as? DriverError {
        case .connectionFailed(let text): "connectionFailed|\(text)"
        case .connectionLost(let text): "connectionLost|\(text)"
        case .queryFailed(let text, _): "queryFailed|\(text)"
        case .notConnected: "notConnected|"
        default: "other|\(error)"
        }
    }
}
