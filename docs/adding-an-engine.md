# Adding a database engine

Follow libSQL from the driver package to a running server. It reuses SQLite syntax, but it connects over HTTP and needs its own connection settings and server tests.

## Write the driver

Create `Sources` and `Tests` under `Packages/BerryDriver<Engine>/`. Start with the [driver contracts](../Packages/BerryDriverKit/Sources/Contracts.swift). The [libSQL package](../Packages/BerryDriverLibSQL/Sources) splits the work three ways.

| File | Responsibility |
| --- | --- |
| [LibSQLDriver.swift](../Packages/BerryDriverLibSQL/Sources/LibSQLDriver.swift) | Implement `DatabaseDriver`. Declare the ID, display name, capabilities and dialect. Open a connection from a `ConnectionConfig`. |
| [LibSQLConnection.swift](../Packages/BerryDriverLibSQL/Sources/LibSQLConnection.swift) | Implement `DriverConnection` as an actor. Serialize work on the connection and handle cancellation, database selection, ping and close. |
| [LibSQLIntrospector.swift](../Packages/BerryDriverLibSQL/Sources/LibSQLIntrospector.swift) | Implement `Introspector` and expose it through the connection. Read the catalog, including tables, views, columns and foreign keys. |

`execute(_:)` returns a stream of [result events](../Packages/BerryDriverKit/Sources/ResultEvent.swift). For a result set, send `.columns`, then zero or more batches of `.rows`, then `.complete`. A successful statement with no result set still sends `.complete`.

Keep `execute(_:)` and `cancelCurrentQuery()` `nonisolated` so callers can get the stream and request cancellation while the actor is busy. Match the capabilities to what the server supports. For example, libSQL can cancel its HTTP request but leaves `cancelQuery` set to `false`.

## Register it

1. Give the engine a stable `DriverID` in [Capabilities.swift](../Packages/BerryDriverKit/Sources/Capabilities.swift). Set its default port and decide whether server recognition applies.
2. In the root [Package.swift](../Package.swift), add a target for the sources and a test target for the tests. Follow `BerryDriverLibSQL` and `BerryDriverLibSQLTests` for the paths and dependencies. Add the driver to the dependencies of `BerryDriverBootstrap` too. If you add a third-party package, [update the notices](../CONTRIBUTING.md#dependencies-and-third-party-notices).
3. Import the module in [BerryDriverBootstrap.swift](../Packages/BerryDriverBootstrap/Sources/BerryDriverBootstrap.swift) and add the driver type to `sqlDrivers` in `registerAll(using:)`. The [app](../App/Shell/BerryDBApp.swift) calls this method at startup. For a data source or key-value driver, use the matching contract and list (`dataSourceDrivers` or `keyValueDrivers`).
4. Add the raw ID in the same position in [DriverRegistrationTests.swift](../App/Tests/DriverRegistrationTests.swift). For a SQL driver, `capabilities.transactions` must agree with `dialect.transactions.support == .sql`.

## Connect it to the app

- **SQL.** Implement [SQLDialect](../Packages/BerryDriverKit/Sources/SQLDialect.swift) or reuse one that fits. libSQL uses `SQLiteDialect`. List the types for the table designer in [SQLTypes.swift](../Packages/BerryCore/Sources/SQLTypes.swift). Add statement and function completions in [SQLStatements.swift](../Packages/BerryCore/Sources/SQLStatements.swift) and [SQLBuiltins.swift](../Packages/BerryCore/Sources/SQLBuiltins.swift). The [lexer](../Packages/BerryCore/Sources/SQLLexing/SQLLexer.swift) also needs the right quoting and parameter rules.
- **Connection.** Put the engine's configuration and endpoint parsing in [ConnectionConfig.swift](../Packages/BerryDriverKit/Sources/ConnectionConfig.swift). For example, `parseLibSQLEndpoint` resolves the host, port and TLS mode. In [ConnectionSheet.swift](../Packages/BerryUI/Sources/ConnectionSheet.swift), add the name and icon, show the relevant fields and validate them. Save a connection, reopen it and check the host, port and TLS mode.

From the repository root, `git grep -n -F '.libsql' -- App Packages` finds other places that distinguish engines, including CSV import. Check the defaults too. A switch with a default can compile while giving the new engine the wrong behavior.

## Test against a server

Use [DriverConformance](../Packages/BerryDriverTestKit/Sources/DriverConformance.swift) with a closure that opens a fresh connection. [LibSQLConformanceTests.swift](../Packages/BerryDriverLibSQL/Tests/LibSQLConformanceTests.swift) covers round trips, streaming, SQL errors, transactions and schema reads.

Install the [development prerequisites](../CONTRIBUTING.md#1-prerequisites) and Docker Compose. With Docker running, run these commands from the repository root to check registration and the libSQL server suite.

```sh
swift test --filter DriverRegistrationTests
scripts/test-docker.sh --service sqld -- swift test --filter LibSQLConformanceTests
```

The [test script](../scripts/test-docker.sh) starts `sqld` from [compose.yml](../Tests/docker/compose.yml), waits for `/v3/pipeline`, sets `BERRYDB_TEST_LIBSQL=127.0.0.1:18080` and stops the server afterwards. Run one Docker test job at a time. The script uses a fixed project name and ports.

Look for `Suite "libSQL driver conformance" passed` in the output. A plain `swift test` can pass with that suite skipped. [TestServers.swift](../Packages/BerryDriverTestKit/Sources/TestServers.swift) expects `host:port` for this container, without an `http://` prefix.

For a new engine, add the test service to the Compose file, parse its test variable in `TestServers.swift`, and add the service, variable, readiness check and required suite name to `scripts/test-docker.sh`. That lets `make test-docker` catch a skipped suite.

If the service has a Compose profile, add it to `COMPOSE_PROFILES` in that script so `docker compose down` removes the container. For example, the `sqld` service uses the `libsql` profile.

## Document support

Add a row to the [README compatibility matrix](../README.md#-database-compatibility-matrix) and the website’s home page table. The home page reads `ENGINES` from `home.*.js` in [`webapp/public/js`](../webapp/public/js). [Rebuild the website assets](../CONTRIBUTING.md#website-webapp) after editing the script. The build updates the filename and the pages that load it.

In [`webapp/docs.html`](../webapp/docs.html), update the driver table in `#drivers` and the MCP table in `#coding-agents`. Check schema caching and live reads separately.
