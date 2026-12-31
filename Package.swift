// swift-tools-version: 6.0
// BerryDB — native database manager for macOS.
// Pure Swift 6, AppKit & SwiftUI native architecture.
import PackageDescription

// BERRYDB_APP_STORE=1 selects the Mac App Store variant: no Sparkle package or
// product, and the APP_STORE compilation condition on the targets that branch
// on it. The store distributes updates itself, and a bundle embedding another
// updater is rejected at review. SwiftPM caches the evaluated manifest, so a
// build that flips the variable needs its own `--scratch-path` (or a
// `swift package reset`) to pick the change up.
let appStore = Context.environment["BERRYDB_APP_STORE"] == "1"

// The Info.plist linked into berrydb-mcp. A release passes a copy stamped
// with its version (scripts/stamp-helper-info-plist.sh); any other build
// embeds the committed file, which carries no version, so the helper
// reports "dev".
let helperInfoPlist = Context.environment["BERRYDB_HELPER_INFO_PLIST"]
    ?? Context.packageDirectory + "/MCP/Info.plist"

// Where FreeTDS is. The release, the App Store build and CI set
// BERRYDB_NATIVE_LIBS to the prefix scripts/build-native-libs.sh builds from
// the pinned sources; unset or empty, a build uses Homebrew's.
let nativeLibs: String = Context.environment["BERRYDB_NATIVE_LIBS"] ?? ""
let freetdsPrefixes: [String] = nativeLibs.isEmpty
    ? ["/opt/homebrew/opt/freetds", "/usr/local/opt/freetds"] : [nativeLibs]
let freetdsIncludes: [String] = freetdsPrefixes.map { "-I" + $0 + "/include" }
let freetdsClangIncludes: [String] = freetdsIncludes.flatMap { ["-Xcc", $0] }
let freetdsLibraries: [String] = freetdsPrefixes.map { "-L" + $0 + "/lib" }

let appStoreSettings: [SwiftSetting] = appStore ? [.define("APP_STORE")] : []

let package = Package(
    name: "BerryDB",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "BerryApp", targets: ["BerryApp"]),
        .executable(name: "berrydb-mcp", targets: ["BerryDBMCP"]),
        .executable(name: "berrydb-ssh-supervisor", targets: ["BerrySSHSupervisor"]),
        .library(name: "BerryDriverKit", targets: ["BerryDriverKit"]),
        .library(name: "BerryDataSourceKit", targets: ["BerryDataSourceKit"]),
        .library(name: "BerryCore", targets: ["BerryCore"]),
        .library(name: "BerryCredentials", targets: ["BerryCredentials"]),
        .library(name: "BerryMCP", targets: ["BerryMCP"]),
        .library(name: "BerryMCPServer", targets: ["BerryMCPServer"]),
        .library(name: "BerryMCPRelay", targets: ["BerryMCPRelay"]),
        .library(name: "BerryAppGroup", targets: ["BerryAppGroup"]),
        .library(name: "BerryMCPTransport", targets: ["BerryMCPTransport"]),
        .library(name: "BerryDriverBootstrap", targets: ["BerryDriverBootstrap"]),
        .library(name: "BerryAppShell", targets: ["BerryAppShell"]),
        .library(name: "BerryUI", targets: ["BerryUI"]),
        .library(name: "BerryStore", targets: ["BerryStore"]),
        .library(name: "BerryGraph", targets: ["BerryGraph"]),
        .library(name: "BerryDiagram", targets: ["BerryDiagram"]),
        .library(name: "BerryLicense", targets: ["BerryLicense"]),
        // Stand-ins for a connection, for tests.
        .library(name: "BerryDriverTestKit", targets: ["BerryDriverTestKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/vapor/postgres-nio.git", from: "1.21.0"),
        // 1.10.0 is the first release whose `MySQLConnection.connect` takes
        // `enforceTLS`: with it set, a server greeting that lacks CLIENT_SSL
        // fails the handshake with `MySQLError.secureConnectionRequired`
        // before the login is written
        // (https://github.com/vapor/mysql-nio/pull/140). Earlier releases
        // answer such a greeting with a plaintext login.
        //
        // From a fork in the project owner's account: vapor/mysql-nio 1.10.0
        // plus one change written for this project, which
        // THIRD-PARTY-NOTICES.md describes and which was reported to the
        // upstream project. Switch back to vapor/mysql-nio once a release
        // has the same.
        .package(
            url: "https://github.com/quangtaned/mysql-nio.git",
            revision: "57697742d2a4e127791274bd1a25a51b5affc4bb"
        ),
        // Redis/Valkey driver. RediStack (the original pick) is deprecated by
        // the Swift Server Workgroup in favor of this: https://forums.swift.org/t/deprecating-redistack-
        // transitioning-to-valkey-swift/86172. Valkey is the Linux Foundation's
        // wire-compatible fork of Redis (post relicensing); valkey-swift is 1.0,
        // Swift 6 native, and connects to real Redis servers too (compatible up
        // to the v7.2.4 fork point). Requires macOS 15+ (its own AvailabilityMacro)
        // — BerryDriverRedis is @available(macOS 15, *) throughout; the app's own
 // minimum is macOS 15 as well.
        //
        // Below 1.6.0, which needs Swift 6.2
        // (https://github.com/valkey-io/valkey-swift/pull/404); CI compiles
        // with Swift 6.1. Since 1.5.0 a connection that closes before the
        // server has answered HELLO fails that command. Earlier releases drop
        // its promise, which ends a debug build
        // (https://github.com/valkey-io/valkey-swift/pull/401).
        .package(url: "https://github.com/valkey-io/valkey-swift.git", "1.5.0" ..< "1.6.0"),
        // Already in the graph through the database drivers; named here so
        // BerryDriverTestKit can run a TLS stub server for their tests.
        // Not 2.105.2 to 2.106.0: on macOS 27 they report the end of a TCP
        // connection before what was still to be read, and the SSH tunnel
        // relies on the other order (taken back by
        // https://github.com/apple/swift-nio/pull/3824).
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.1"),
        // Below 2.38.0, which needs Swift 6.2
        // (https://github.com/apple/swift-nio-ssl/pull/626); CI compiles with
        // Swift 6.1.
        .package(url: "https://github.com/apple/swift-nio-ssl.git", "2.37.8" ..< "2.38.0"),
        // Already in the graph through the SSH transport; named here for two
        // products. `_CryptoExtras` has the ChaCha20 keystream that reads
        // private keys encrypted with chacha20-poly1305@openssh.com, and the
        // RSA keys the ssh-agent of BerryTunnel signs and checks signatures
        // with. `Crypto` has the Ed25519 and ECDSA keys that BerryTunnel and
        // the test SSH server sign with.
        // Exactly this version: 4.5.2 and later refuse to build an RSA key
        // below 2048 bits from its numbers, which the SSH agent does for keys
        // from 1024 bits on, the size OpenSSH accepts. Version 5 needs
        // Swift 6.2.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.1"),
        // The SSH transport of the in-process engine, from a fork in the
        // project owner's account: apple/swift-nio-ssh 0.15.5 plus fixes
        // written for this project, which THIRD-PARTY-NOTICES.md lists. The
        // tunnel needs them: without them a write made during a key exchange
        // is lost, a channel cannot send its EOF after the server's, a server
        // cannot ask for a one-time code, and RSA keys, keys in an agent and
        // certificates cannot sign in. 0.15.5 includes the fix for
        // GHSA-998x-vgvp-xwpc, first released in 0.14.1
        // (https://github.com/apple/swift-nio-ssh/security/advisories/GHSA-998x-vgvp-xwpc).
        // Switch back to apple/swift-nio-ssh once a release fixes the same.
        .package(
            url: "https://github.com/quangtaned/swift-nio-ssh.git",
            revision: "b1ed3a86ef1cd3ad6d3ae8e3f9e100f6ccfba1be"
        ),
        // Sparkle auto-update — present in every ordinary build
        // (`swift build`/`swift test`/`swift run`), so `canImport(Sparkle)` in
        // AppUpdater.swift is true there, not only in a packaged release.
        // scripts/check-size.sh's runtime-dependency guard sanctions
        // Sparkle.framework as a permanent embedded exception and
        // deploy/release.sh embeds and signs it. Only the App Store variant
        // (BERRYDB_APP_STORE=1) leaves it out. See deploy/README.md.
        // It is appended after this list, conditionally.
        //
        // The floor is 2.11.1 because an update is installed by the Sparkle
        // inside the copy already on the user's machine, not by the one in
        // the new release (the installer launcher takes the installer tool
        // from its own bundle, SUInstallerLauncher.m in Sparkle 2.11.1), so
        // every release has to carry the fixes the next update relies on.
        // 2.11.0 is the first stable release that fixes GHSA-rw5q-p75w-q253,
        // a sandboxed app directing the installer to launch a bundle
        // validated only against a key it supplies
        // (https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-rw5q-p75w-q253),
        // and it includes the earlier fixes for GHSA-gmj2-gq3j-vqmj (2.9.5),
        // GHSA-3x7w-j75x-ppq5 and GHSA-4v99-qgq9-6pxp (2.9.6). 2.11.1 adds
        // the bounds checks for applying a delta
        // (https://github.com/sparkle-project/Sparkle/pull/2984 and
        // https://github.com/sparkle-project/Sparkle/pull/2987). The direct
        // download build is sandboxed and enables the installer launcher
        // service, the configuration GHSA-rw5q-p75w-q253 concerns.
        // Official Model Context Protocol Swift SDK. Pre-1.0 releases are
        // pinned exactly so a protocol or API change cannot enter implicitly.
        .package(
            url: "https://github.com/modelcontextprotocol/swift-sdk.git",
            exact: "0.12.1"
        ),
    ] + (appStore ? [] : [
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.11.1"),
    ]),
    targets: [
        // MARK: Credential storage — Security.framework only, no UI dependencies
        .target(
            name: "BerryCredentials",
            dependencies: ["BerryAppGroup"],
            path: "Packages/BerryCredentials/Sources"
        ),

 // MARK: Driver contracts — no dependencies
        .target(
            name: "BerryDriverKit",
            path: "Packages/BerryDriverKit/Sources",
            resources: [.process("Resources")]
        ),

 // MARK: NoSQL/vector contracts — sibling of
        // BerryDriverKit, for data with no SQL shape (Mongo, Qdrant). DynamoDB
        // implements DatabaseDriver instead (PartiQL) and stays in BerryDriverKit's
        // family, not this one.
        .target(
            name: "BerryDataSourceKit",
            dependencies: ["BerryDriverKit"],
            path: "Packages/BerryDataSourceKit/Sources",
            resources: [.process("Resources")]
        ),

 // MARK: Key-value contracts — third driver
        // family, sibling of BerryDriverKit/BerryDataSourceKit, for a
        // schemaless key space with no SQL and no "collection" shape (Redis).
        // No dependency on any concrete client library — stays usable at the
        // app's deployment target so the connection picker
        // can query KeyValueRegistry.registered unconditionally.
        .target(
            name: "BerryKeyValueKit",
            dependencies: ["BerryDriverKit"],
            path: "Packages/BerryKeyValueKit/Sources"
        ),

        // MARK: SQLite driver (system libsqlite3)
        .target(
            name: "BerryDriverSQLite",
            dependencies: ["BerryDriverKit"],
            path: "Packages/BerryDriverSQLite/Sources",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),

        // MARK: libSQL driver (URLSession Hrana v3 HTTP pipeline — zero vendor dependencies)
        .target(
            name: "BerryDriverLibSQL",
            dependencies: ["BerryDriverKit"],
            path: "Packages/BerryDriverLibSQL/Sources"
        ),

        // MARK: PostgreSQL driver (PostgresNIO, pure Swift)
        .target(
            name: "BerryDriverPostgres",
            dependencies: [
                "BerryDriverKit",
                .product(name: "PostgresNIO", package: "postgres-nio"),
            ],
            path: "Packages/BerryDriverPostgres/Sources"
        ),

        // MARK: MySQL/MariaDB driver (MySQLNIO, pure Swift)
        .target(
            name: "BerryDriverMySQL",
            dependencies: [
                "BerryDriverKit",
                .product(name: "MySQLNIO", package: "mysql-nio"),
            ],
            path: "Packages/BerryDriverMySQL/Sources"
        ),

 // MARK: Qdrant driver — zero vendored deps,
 // plain REST/JSON over URLSession (same pattern as the AI client).
        .target(
            name: "BerryDriverQdrant",
            dependencies: ["BerryDataSourceKit", "BerryDriverKit"],
            path: "Packages/BerryDriverQdrant/Sources"
        ),

 // MARK: Elasticsearch driver — zero vendored
        // deps, plain REST/JSON over URLSession (same pattern as
        // BerryDriverQdrant — no maintained/production-ready Swift ES client
 // exists).
        .target(
            name: "BerryDriverElasticsearch",
            dependencies: ["BerryDataSourceKit", "BerryDriverKit"],
            path: "Packages/BerryDriverElasticsearch/Sources"
        ),

 // MARK: MongoDB driver — zero vendored deps,
        // hand-rolled OP_MSG wire protocol + BSON + SCRAM-SHA-256 (CryptoKit,
        // an Apple platform framework, not a new SwiftPM package). The design
        // doc's first choice, `mongo-swift-driver`, was tried and rejected:
        // even its latest tag still wraps the C `libmongoc` driver
        // (`CLibMongoC` target) — no pure-Swift rewrite ever shipped, and the
        // project has been in "Development Pause" (EOL, no further commits) since 2023.
        .target(
            name: "BerryDriverMongo",
            dependencies: ["BerryDataSourceKit", "BerryDriverKit"],
            path: "Packages/BerryDriverMongo/Sources"
        ),

        // MARK: DynamoDB driver — PartiQL over the existing DatabaseDriver contract.
        // Zero vendored dependency: hand-rolled AWS SigV4 (CryptoKit, an Apple platform
        // framework) + plain REST/JSON over URLSession, keeping the binary lean.
        .target(
            name: "BerryDriverDynamoDB",
            dependencies: ["BerryDriverKit"],
            path: "Packages/BerryDriverDynamoDB/Sources"
        ),

        // MARK: SQL Server driver
        // The one deliberate exception to this app's pure-Swift/no-FFI rule: TDS
        // has no REST/JSON surface to reuse the way DynamoDB/Qdrant do, and no
        // production-viable pure-Swift TDS implementation exists yet (both
        // candidates found in research are alpha-stage, evaluated and
        // rejected). Bridges to FreeTDS's DB-Library C API (`-lsybdb`), which
        // is LGPL and must stay dynamically linked (NOTICE requirement).
        // FreeTDS installs no pkg-config file, hence the explicit include and
        // library search paths (freetdsPrefixes above) instead of `pkgConfig:`.
        .systemLibrary(name: "CFreeTDS", path: "Packages/BerryDriverSQLServer/Sources/CFreeTDS"),
        .target(
            name: "BerryDriverSQLServer",
            dependencies: ["BerryDriverKit", "CFreeTDS"],
            path: "Packages/BerryDriverSQLServer/Sources/BerryDriverSQLServer",
            cSettings: [.unsafeFlags(freetdsIncludes)],
            swiftSettings: [.unsafeFlags(freetdsClangIncludes)],
            linkerSettings: [
                .unsafeFlags(freetdsLibraries),
                .linkedLibrary("sybdb"),
            ]
        ),

        // MARK: Redis/Valkey driver
        // Implements KeyValueDriver (BerryKeyValueKit), the third contract
        // family, on top of valkey-swift. @available(macOS 15, *) throughout (see
        // RedisDriver.swift's doc comment).
        .target(
            name: "BerryDriverRedis",
            dependencies: [
                "BerryDriverKit",
                "BerryKeyValueKit",
                .product(name: "Valkey", package: "valkey-swift"),
            ],
            path: "Packages/BerryDriverRedis/Sources"
        ),

        // MARK: Concrete driver composition shared by executable roots
        //
        // This target deliberately sits above the contract and concrete-driver
        // modules. Keeping it separate preserves BerryCore's dependency rule:
        // business logic never imports concrete drivers.
        .target(
            name: "BerryDriverBootstrap",
            dependencies: [
                "BerryDriverKit", "BerryDataSourceKit", "BerryKeyValueKit",
                "BerryDriverSQLite", "BerryDriverLibSQL", "BerryDriverPostgres", "BerryDriverMySQL",
                "BerryDriverSQLServer", "BerryDriverDynamoDB",
                "BerryDriverQdrant", "BerryDriverMongo", "BerryDriverElasticsearch",
                // BerryDriverRedis is @available(macOS 15, *) throughout; the
                // package's macOS 15 deployment target lets this composition
                // target depend on it unconditionally.
                "BerryDriverRedis",
            ],
            path: "Packages/BerryDriverBootstrap/Sources"
        ),

        // MARK: SSH tunnel — local forwarder over SwiftNIO SSH or the system ssh
        .target(
            name: "BerryTunnel",
            dependencies: [
                "BerryAppGroup",
                "BerryDriverKit",
                "BerrySSHSupervisorCore",
                "CBcryptPBKDF",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ],
            path: "Packages/BerryTunnel/Sources",
            exclude: ["CBcryptPBKDF"],
            // libbsm: `audit_token_to_pid`, for the peer check of the
            // ssh-agent socket the system SSH engine serves.
            linkerSettings: [.linkedLibrary("bsm")]
        ),

        // MARK: ssh supervisor — runs /usr/bin/ssh for the system SSH engine
        // The helper the app starts for each tunnel on the system engine:
        // it binds the agent sockets the app serves, runs ssh, answers
        // ssh's host key question as its askpass program, and ends ssh
        // when the app goes away. It runs in the app's sandbox (the inherit
        // entitlement), so it links nothing but the system libraries and
        // this core, which BerryTunnel shares for the parts both sides of
        // the pipe between them must agree on.
        .target(
            name: "BerrySSHSupervisorCore",
            path: "Packages/BerrySSHSupervisor/Sources/BerrySSHSupervisorCore"
        ),
        .executableTarget(
            name: "BerrySSHSupervisor",
            dependencies: ["BerrySSHSupervisorCore"],
            path: "Packages/BerrySSHSupervisor/Sources/BerrySSHSupervisor"
        ),

        // MARK: sandbox gate — a test tool, never packaged
        // Opens a tunnel from inside the App Sandbox so scripts/sandbox-gate.sh
        // can check the signed, sandboxed system ssh engine: see
        // Tests/sandbox-gate/README.md. A target of this package, not a
        // package of its own, so it resolves the same pins and CI compiles it;
        // scripts/make_app.sh copies only the executables it names.
        .executableTarget(
            name: "BerryDBSandboxGate",
            dependencies: ["BerryTunnel", "BerryDriverKit"],
            path: "Tests/sandbox-gate/Sources"
        ),

        // MARK: SQL Server probe — a test tool, never packaged
        // DB-Library ends the process it runs in when an error handler tells
        // it to, or when none is installed. SQLServerLostConnectionTests runs
        // the driver in this process instead of its own, so such an end is a
        // failed test and not a test run without a summary.
        .executableTarget(
            name: "SQLServerProbe",
            dependencies: ["TestBrokenPipeGuard", "BerryDriverSQLServer", "BerryDriverKit", "CFreeTDS"],
            path: "Tests/sqlserver-probe"
        ),

        // MARK: bcrypt_pbkdf (vendored C from OpenSSH 10.6p2)
        // The key derivation function of passphrase-protected OpenSSH
        // private keys. Provenance, file hashes and licences:
        // Packages/BerryTunnel/Sources/CBcryptPBKDF/README.md.
        .target(
            name: "CBcryptPBKDF",
            path: "Packages/BerryTunnel/Sources/CBcryptPBKDF",
            exclude: ["README.md"]
        ),

        // MARK: Business logic — no UI, no concrete drivers
        .target(
            name: "BerryCore",
            dependencies: ["BerryAppGroup", "BerryDriverKit", "BerryTunnel"],
            path: "Packages/BerryCore/Sources"
        ),

        // MARK: sqlite-vec (vendored C amalgamation, v0.1.9)
        // Statically linked vector-search SQLite extension for local
        // chat-message RAG. SQLITE_CORE links it directly against the
        // system libsqlite3 symbols instead of the loadable-extension API, so
        // it can be registered once via sqlite3_auto_extension without
        // shipping/loading a separate .dylib.
        .target(
            name: "CSQLiteVec",
            path: "Packages/BerryStore/Sources/CSQLiteVec",
            // build.c includes it.
            exclude: ["sqlite-vec.c", "LICENSE"],
            cSettings: [.define("SQLITE_CORE")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),

        // MARK: Local persistence — profiles/history/prefs
        .target(
            name: "BerryStore",
            dependencies: [
                "BerryAppGroup",
                "BerryCore",
                "BerryDriverKit",
                "CSQLiteVec",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Packages/BerryStore/Sources",
            exclude: ["CSQLiteVec"]
        ),

        // MARK: Licensing & commercialization client
        // Offline Ed25519 verification + activation/trial/pricing against
        // berrydb-backend. No driver/UI dependencies.
        .target(
            name: "BerryLicense",
            dependencies: ["BerryAppGroup", "BerryCredentials"],
            path: "Packages/BerryLicense/Sources",
            swiftSettings: appStoreSettings
        ),

        // MARK: Database Intelligence graph
        // In-memory schema graph, pure-Swift algorithms over it, and the
        // harvesters that fill it. Depends on the driver contracts for schema
        // types, on BerryStore, which persists the graph, and on BerryCore.
        .target(
            name: "BerryGraph",
            dependencies: ["BerryDriverKit", "BerryStore", "BerryCore", "BerryDiagram"],
            path: "Packages/BerryGraph/Sources",
            resources: [.process("Resources")]
        ),

        // MARK: Entity relationship diagram
        // The model, layout and drawing of a diagram. Core Graphics and Core
        // Text only, no AppKit and no store: a process without a user
        // interface can use it, and its tests need no database.
        .target(
            name: "BerryDiagram",
            dependencies: ["BerryDriverKit"],
            path: "Packages/BerryDiagram/Sources"
        ),

        // MARK: AI agent client
        // SSE consumer + tool executor. Tools run through BerryCore
        // (QueryService/SchemaCatalog); the Bearer token comes from
        // BerryLicense. BerryGraph backs the local graph_query tool.
        // BerryStore holds the local chat history and the sqlite-vec RAG
        // index. It is already reachable through BerryGraph; the direct edge
        // is there because AISession and search_conversation use it directly.
        .target(
            name: "BerryAI",
            dependencies: ["BerryCore", "BerryDriverKit", "BerryLicense", "BerryGraph", "BerryStore"],
            path: "Packages/BerryAI/Sources",
            resources: [.process("Resources")]
        ),

        // MARK: UI (SwiftUI + AppKit) — never imports drivers directly.
        // BerryGraph backs harvest-on-refresh + the graph_query tool.
        .target(
            name: "BerryUI",
            // BerryDataSourceKit: the Mongo/Qdrant sidebar/tab/grid path
 // touches only the DataSourceDriver
            // protocol surface — never a concrete driver package, same
            // registry-pattern discipline as the SQL side. BerryKeyValueKit:
 // the Redis key-browser path — same
            // discipline again, only the KeyValueDriver protocol surface,
            // never BerryDriverRedis (which is macOS-15-gated and app-target-
            // only). BerryTunnel: connectDataSource/connectKeyValue need
            // SSHTunnel directly (BerryCore's ConnectionManager.prepareEndpoint
            // has no DataSourceDriver/KeyValueDriver equivalent to reuse).
            // BerryMCP: MCP project settings canonicalize workspace roots,
            // compare project names and recognize a name the helper would
            // read as a project ID with the same functions the berrydb-mcp
            // helper selects projects by (`MCPProjectSelector.canonicalPath`,
            // `MCPProjectSelector.namesMatch`, `MCPProjectReference`); it adds
            // no module the UI did not already link. BerryAppGroup: the pane
            // writes the relay settings the helper reads.
            dependencies: [
                "BerryCore", "BerryCredentials", "BerryStore", "BerryLicense", "BerryAI", "BerryGraph",
                "BerryDataSourceKit", "BerryKeyValueKit", "BerryTunnel", "BerryMCP", "BerryAppGroup",
                "BerryDiagram",
            ],
            path: "Packages/BerryUI/Sources",
            // Resources include mermaid-version.txt, the provenance record of
            // the vendored mermaid.min.js: `MermaidRenderer` reads its SHA-256
            // line and refuses to run a script that differs.
            resources: [.process("Resources")],
            swiftSettings: appStoreSettings
        ),

        // MARK: App shell — the app's scenes and launch steps, and the only
        // place that wires drivers into the registry
        .target(
            name: "BerryAppShell",
            // BerryMCPRelay serves MCP sessions to the berrydb-mcp helper over
            // a local socket; BerryMCP and BerryStore compose those sessions;
            // BerryAppGroup locates the socket the helper connects to.
            // BerryLicense: the App Store build redeems purchases from launch.
            dependencies: [
                "BerryUI", "BerryCore", "BerryDriverBootstrap", "BerryMCP", "BerryMCPRelay", "BerryStore",
                "BerryAppGroup", "BerryCredentials", "BerryLicense",
            ] + (appStore ? [] : [
                // See the Sparkle dependency comment above.
                .product(name: "Sparkle", package: "Sparkle"),
            ]),
            path: "App/Shell",
            swiftSettings: appStoreSettings
        ),
        // MARK: App target — starts the shell
        .executableTarget(
            name: "BerryApp",
            dependencies: ["BerryAppShell"],
            path: "App/Sources"
        ),
        .target(
            name: "BerryMCP",
            dependencies: [
                "BerryAppGroup", "BerryCredentials", "BerryCore", "BerryDiagram", "BerryDriverKit", "BerryGraph", "BerryStore",
                "BerryTunnel",
            ],
            path: "Packages/BerryMCP/Sources"
        ),
        // MCP wire layer: stdio transport, tool/resource catalog and session context.
        // BerryMCP stays protocol-independent; the SDK is imported only here and
        // by the berrydb-mcp executable, which stops the server on a signal.
        .target(
            name: "BerryMCPServer",
            dependencies: [
                "BerryMCP", "BerryStore", "BerryGraph", "BerryDiagram", "BerryDriverKit", "BerryMCPTransport",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Packages/BerryMCPServer/Sources"
        ),
        // Serves MCP sessions inside the app to helpers that connect over a
        // Unix socket, and holds the per-session composition of each.
        .target(
            name: "BerryMCPRelay",
            dependencies: [
                "BerryAppGroup", "BerryCredentials", "BerryMCP", "BerryMCPServer", "BerryMCPTransport", "BerryStore",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Packages/BerryMCPRelay/Sources"
        ),
        // What the app and the berrydb-mcp helper share through the
        // application group: its identifier, and the relay's socket and
        // settings files. Foundation and Security only, because the helper
        // links it.
        .target(
            name: "BerryAppGroup",
            path: "Packages/BerryAppGroup/Sources"
        ),
        // Transports that make the pinned MCP SDK accept every supported
        // host's messages. Depends on the SDK only, so the helper can serve
        // its fallback session with them.
        .target(
            name: "BerryMCPTransport",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Packages/BerryMCPTransport/Sources"
        ),
        // The helper coding agents launch. It only relays bytes between its
        // standard streams and the app's socket, so it links no driver, no
        // store and no Keychain code, and its sandbox needs nothing beyond
        // the group container. A sandboxed executable outside a bundle
        // carries its Info.plist in a __TEXT,__info_plist section; signed
        // with the sandbox entitlement but without one, the helper was
        // killed during sandbox setup before main (exit status 133,
        // observed on macOS 27.2).
        .executableTarget(
            name: "BerryDBMCP",
            dependencies: [
                "BerryAppGroup", "BerryMCPTransport",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "MCP/Sources",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                    "-Xlinker", helperInfoPlist,
                ]),
            ]
        ),
        // The app shell's tests. Sparkle itself can't be driven in a test, but
        // the decision of *when* to call `startIfNeeded()` can, via an injected
        // scheduler and a recording UpdaterControlling double (UpdaterAutoStart).
        .testTarget(
            name: "BerryAppTests",
            dependencies: ["TestBrokenPipeGuard", "BerryAppShell", "BerryDriverBootstrap", "BerryUI", "BerryCore"],
            path: "App/Tests"
        ),

        // MARK: Tests
        // A SIGPIPE handler that every test bundle links. Each test target
        // lists it first in its dependencies; TestProcessBrokenPipeTests
        // fails when one does not. BrokenPipeGuard.c says why.
        .target(name: "TestBrokenPipeGuard", path: "Tests/broken-pipe-guard"),
        .target(
            name: "BerryDriverTestKit",
            dependencies: [
                "BerryDriverKit",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOTLS", package: "swift-nio"),
                // LoopbackSSHServer, the in-process SSH server of the tunnel tests.
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Packages/BerryDriverTestKit/Sources"
        ),
        .testTarget(
            name: "BerryCredentialsTests",
            dependencies: ["TestBrokenPipeGuard", "BerryCredentials"],
            path: "Packages/BerryCredentials/Tests"
        ),
        .testTarget(
            name: "BerryDriverKitTests",
            dependencies: ["TestBrokenPipeGuard", "BerryDriverKit", "BerryDriverTestKit"],
            path: "Packages/BerryDriverKit/Tests"
        ),
        .testTarget(
            name: "BerryDataSourceKitTests",
            // BerryCore: the tests hold each classification to what the
            // protection policy asks for it.
            dependencies: ["TestBrokenPipeGuard", "BerryDataSourceKit", "BerryDriverKit", "BerryCore"],
            path: "Packages/BerryDataSourceKit/Tests/BerryDataSourceKitTests"
        ),
        .testTarget(
            name: "BerryKeyValueKitTests",
            dependencies: ["TestBrokenPipeGuard", "BerryKeyValueKit", "BerryDriverKit", "BerryCore"],
            path: "Packages/BerryKeyValueKit/Tests"
        ),
        .testTarget(
            name: "BerryDriverSQLiteTests",
            dependencies: ["TestBrokenPipeGuard", "BerryDriverSQLite", "BerryDriverKit", "BerryDriverTestKit"],
            path: "Packages/BerryDriverSQLite/Tests"
        ),
        .testTarget(
            name: "BerryDriverLibSQLTests",
            dependencies: ["TestBrokenPipeGuard", "BerryDriverLibSQL", "BerryDriverKit", "BerryDriverTestKit"],
            path: "Packages/BerryDriverLibSQL/Tests"
        ),
        .testTarget(
            name: "BerryDriverPostgresTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryDriverPostgres", "BerryDriverKit", "BerryDriverTestKit",
                .product(name: "PostgresNIO", package: "postgres-nio"),
            ],
            path: "Packages/BerryDriverPostgres/Tests"
        ),
        .testTarget(
            name: "BerryDriverSQLServerTests",
            // SQLServerProbe: built for the lost connection tests, which run it.
            dependencies: [
                "TestBrokenPipeGuard", "BerryDriverSQLServer", "BerryDriverKit", "BerryDriverTestKit", "SQLServerProbe",
            ],
            path: "Packages/BerryDriverSQLServer/Tests",
            cSettings: [.unsafeFlags(freetdsIncludes)],
            swiftSettings: [.unsafeFlags(freetdsClangIncludes)],
            linkerSettings: [
                .unsafeFlags(freetdsLibraries),
                .linkedLibrary("sybdb"),
            ]
        ),
        .testTarget(
            name: "BerryDriverMySQLTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryDriverMySQL", "BerryDriverKit", "BerryDriverTestKit",
                .product(name: "MySQLNIO", package: "mysql-nio"),
            ],
            path: "Packages/BerryDriverMySQL/Tests"
        ),
        .testTarget(
            name: "BerryDriverQdrantTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryDriverQdrant", "BerryDataSourceKit", "BerryDriverKit", "BerryDriverTestKit",
            ],
            path: "Packages/BerryDriverQdrant/Tests"
        ),
        .testTarget(
            name: "BerryDriverElasticsearchTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryDriverElasticsearch", "BerryDataSourceKit", "BerryDriverKit", "BerryDriverTestKit",
            ],
            path: "Packages/BerryDriverElasticsearch/Tests"
        ),
        .testTarget(
            name: "BerryDriverDynamoDBTests",
            dependencies: ["TestBrokenPipeGuard", "BerryDriverDynamoDB", "BerryDriverKit", "BerryDriverTestKit"],
            path: "Packages/BerryDriverDynamoDB/Tests"
        ),
        .testTarget(
            name: "BerryDriverRedisTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryDriverRedis", "BerryKeyValueKit", "BerryDriverKit", "BerryDriverTestKit",
                .product(name: "Valkey", package: "valkey-swift"),
            ],
            path: "Packages/BerryDriverRedis/Tests"
        ),
        .testTarget(
            name: "BerryDriverMongoTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryDriverMongo", "BerryDataSourceKit", "BerryDriverKit", "BerryDriverTestKit",
            ],
            path: "Packages/BerryDriverMongo/Tests"
        ),
        .testTarget(
            name: "BerrySSHSupervisorTests",
            // The executable is a dependency so that `swift test` builds
            // the binary the lifecycle tests run.
            dependencies: ["TestBrokenPipeGuard", "BerrySSHSupervisorCore", "BerrySSHSupervisor"],
            path: "Packages/BerrySSHSupervisor/Tests"
        ),
        .testTarget(
            name: "BerryTunnelTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryTunnel", "BerryDriverKit", "BerryDriverTestKit",
                // Built for the suites that run the system SSH engine.
                "BerrySSHSupervisor",
                "BerryDriverPostgres",
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ],
            path: "Packages/BerryTunnel/Tests",
            // Private keys written by ssh-keygen, read from the source tree
            // through #filePath. Not a resource: make_app.sh copies every
            // resource bundle in the build directory into the app, and test
            // keys must never ship.
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "BerryCoreTests",
            // BerryDriverSQLite: integration tests apply ChangeSets to a real
            // in-process database.
            // BerryDriverPostgres, BerryDriverMySQL, BerryDriverTestKit: tests read the statement bound of a
            // metadata connection from a real server.
            // BerryTunnel: a session's client tool invocation is checked
            // against a real SSH tunnel, opened through BerryDriverTestKit's
            // LoopbackSSHServer, so it needs no docker bastion.
            // BerryDriverRedis: TLS through a real SSH tunnel is checked for
            // the key-value driver too.
            // BerryDriverSQLServer: the SQL Server session smoke test opens a
            // BerryCore session on a real server. A dependency of this target
            // rather than a new test target, so CI builds no extra target.
            // BerryDriverDynamoDB: PartiQLDialect is the one dialect without
            // a LIMIT clause, which decides how QueryService bounds a read.
            // BerryDriverLibSQL: a table's design is altered on a real sqld.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryCore", "BerryDriverKit", "BerryDriverSQLite",
                "BerryDriverPostgres", "BerryDriverMySQL", "BerryDriverRedis", "BerryDriverTestKit", "BerryTunnel",
                "BerryDriverSQLServer", "BerryDriverDynamoDB", "BerryDriverLibSQL",
            ],
            path: "Packages/BerryCore/Tests",
            // Plans recorded from PostgreSQL, read from the source tree
            // through #filePath. Not a resource: make_app.sh copies every
            // resource bundle in the build directory into the app.
            exclude: ["Plans/Fixtures"]
        ),
        .testTarget(
            name: "BerryStoreTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryStore", "BerryDriverKit",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Packages/BerryStore/Tests"
        ),
        .testTarget(
            name: "BerryLicenseTests",
            // BerryDriverTestKit: LoopbackHTTPStub, the servers of a redirect.
            dependencies: ["TestBrokenPipeGuard", "BerryLicense", "BerryDriverTestKit"],
            path: "Packages/BerryLicense/Tests",
            // StoreKit configuration for trying purchases in Xcode. It is
            // not a test resource: `SKTestSession(contentsOf:)` aborts in
            // `-[SKTestSession bundleID]` inside a SwiftPM xctest bundle,
            // which has no host app (observed with Swift 6.4 on macOS 27.2).
            exclude: ["Resources/Credit.storekit"]
        ),
        .testTarget(
            name: "BerryGraphTests",
            // Postgres/MySQL + TestKit: the harvester test builds the DSG from a
            // real schema on the Docker matrix (skips when env is unset).
 // BerryDriverSQLite: the Query Analyzer plans EXPLAIN output
            // against an in-process SQLite database — deterministic, no Docker.
            // GRDB: the reader tests record the statements the store runs.
            // BerryDriverSQLServer: the plan harvester runs on a real SQL
            // Server session.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryGraph", "BerryDriverKit", "BerryStore", "BerryCore", "BerryDiagram",
                "BerryDriverPostgres", "BerryDriverMySQL", "BerryDriverSQLite",
                "BerryDriverTestKit", "BerryDriverSQLServer",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Packages/BerryGraph/Tests"
        ),
        .testTarget(
            name: "BerryDiagramTests",
            dependencies: ["TestBrokenPipeGuard", "BerryDiagram", "BerryDriverKit"],
            path: "Packages/BerryDiagram/Tests"
        ),
        .testTarget(
            name: "BerryUITests",
            // BerryDriverSQLite: harvest-on-refresh + graph_query wiring is
            // exercised end-to-end against an in-process SQLite schema.
            // BerryDataSourceKit/BerryDriverMongo/BerryDriverQdrant/
            // BerryDriverTestKit: the Mongo/Qdrant workspace wiring
 // has its own Docker-gated conformance
            // suite here, same pattern as the SQLite one above.
            // BerryKeyValueKit/BerryDriverRedis: the Redis workspace wiring
 // has its own Docker/local-server-gated
            // conformance suite here too, same pattern as Mongo/Qdrant above.
            // BerryLicense: the schema embedding consent rule takes a licence
            // status.
            // BerryDriverPostgres: Save for Replay runs through the
            // workspace on a real PostgreSQL server.
            // BerryDriverDynamoDB: a table tab and an editor result load
            // more rows after the row limit, the dialect without a LIMIT
            // clause being DynamoDB's.
            // BerryDriverMySQL, BerryDriverSQLServer: what the sidebar, the table
            // tabs and the designers do after a USE in the editor.
            // BerryDriverLibSQL: a diagram read from a real server.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryUI", "BerryCore", "BerryCredentials", "BerryStore", "BerryGraph", "BerryAI", "BerryLicense",
                "BerryDriverKit", "BerryDriverSQLite", "BerryAppGroup",
                "BerryDataSourceKit", "BerryDriverMongo", "BerryDriverQdrant", "BerryDriverElasticsearch",
                "BerryDriverTestKit",
                "BerryKeyValueKit", "BerryDriverRedis", "BerryDriverPostgres", "BerryDriverDynamoDB",
                "BerryDriverMySQL", "BerryDriverSQLServer", "BerryDriverLibSQL",
            ],
            path: "Packages/BerryUI/Tests",
            // Fixtures/Mermaid: the diagram sources `MermaidCorpusTests`
            // draws, each with the outcome it expects.
            resources: [.copy("Fixtures")],
            // The tests that tell the two builds apart branch on APP_STORE
            // the same way BerryUI does.
            swiftSettings: appStoreSettings
        ),
        .testTarget(
            name: "BerryAITests",
            // BerryDriverSQLite: the tool executor runs SQL against a real
            // in-process database through QueryService. BerryStore/BerryGraph:
            // the graph_query tool reads a persisted DSG.
            // BerryDriverPostgres, BerryDriverMySQL, BerryDriverTestKit: only
            // these engines run the statement an EXPLAIN analyzes, so the
            // explain tool is checked with their dialects and servers.
            // BerryDriverSQLServer: its dialect asks for a plan in several
            // batches.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryAI", "BerryCore", "BerryDriverKit", "BerryDriverSQLite",
                "BerryDriverPostgres", "BerryDriverMySQL", "BerryDriverSQLServer", "BerryDriverTestKit",
                "BerryLicense", "BerryStore", "BerryGraph",
            ],
            path: "Packages/BerryAI/Tests"
        ),
        .testTarget(
            name: "BerryMCPServerTests",
            // GRDB: a test breaks a store's tables to make every read fail.
            // BerryDriverKit: a scripted read-only connection serves live reads.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryMCPServer", "BerryMCP", "BerryCredentials", "BerryStore", "BerryGraph", "BerryDiagram", "BerryDriverKit",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Packages/BerryMCPServer/Tests"
        ),
        .testTarget(
            name: "BerryAppGroupTests",
            dependencies: ["TestBrokenPipeGuard", "BerryAppGroup"],
            path: "Packages/BerryAppGroup/Tests"
        ),
        .testTarget(
            name: "BerryMCPTransportTests",
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryMCPTransport",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Packages/BerryMCPTransport/Tests"
        ),
        .testTarget(
            name: "BerryMCPRelayTests",
            // BerryCredentials: key stores that never touch the login Keychain.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryMCPRelay", "BerryMCPServer", "BerryMCP", "BerryCredentials", "BerryStore",
            ],
            path: "Packages/BerryMCPRelay/Tests"
        ),
        .testTarget(
            name: "BerryMCPTests",
            // GRDB: a test breaks a store's tables to make every read fail.
            // BerryDriverDynamoDB: the live suite drives the real DynamoDB
            // driver through the helper's services.
            // BerryCore: a test reads the registry of the app's own server
            // sessions, which the SQL factory writes to.
            // BerryTunnel: a test makes the error of a missing SSH password.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryMCP", "BerryCore", "BerryCredentials", "BerryDriverKit", "BerryGraph", "BerryStore",
                "BerryTunnel",
                "BerryDriverSQLite",
                "BerryDriverTestKit", "BerryDriverPostgres", "BerryDriverMySQL", "BerryDriverDynamoDB",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Packages/BerryMCP/Tests"
        ),
        .testTarget(
            name: "BerryDBMCPTests",
            // The stdio tests run the built helper against a relay served in
            // the test process: BerryMCPRelay serves it, BerryStore and
            // BerryMCP write the store it reads, and BerryCredentials gives
            // it key stores that never touch the login Keychain.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryDBMCP", "BerryAppGroup", "BerryCredentials", "BerryMCP", "BerryMCPRelay", "BerryStore",
            ],
            path: "MCP/Tests"
        ),

        // MARK: Performance benchmarks
        // Opt-in via `make bench` (BERRYDB_BENCH=1 + Docker matrix); skipped
        // otherwise.
        .testTarget(
            name: "BerryBenchmarks",
            // GRDB: the schema graph scale suite writes a store in an earlier
            // schema version and runs the store's migrator on it.
            dependencies: [
                "TestBrokenPipeGuard",
                "BerryCore", "BerryDriverKit", "BerryDriverTestKit",
                "BerryDriverPostgres", "BerryDriverMySQL",
                "BerryStore", "BerryGraph", "BerryMCP", "BerryDiagram",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Benchmarks"
        ),
    ]
)

