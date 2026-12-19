# Third-Party Notices & Licenses

BerryDB incorporates or links to open-source software packages under various licenses. This document acknowledges and attributes these third-party components.

---

### 1. FreeTDS (libsybdb)
- **License:** GNU Lesser General Public License, version 2.1 (LGPL-2.1)
- **Project URL:** [https://www.freetds.org/](https://www.freetds.org/)
- **Notice:** BerryDB dynamically links `libsybdb` (FreeTDS DB-Library) at runtime to connect to Microsoft SQL Server. FreeTDS DB-Library is licensed under LGPL-2.1, and is used unmodified. See [`deploy/third-party-notices/LGPL-2.1.txt`](deploy/third-party-notices/LGPL-2.1.txt) and [`deploy/third-party-notices/NOTICE-FreeTDS.txt`](deploy/third-party-notices/NOTICE-FreeTDS.txt).
- **How LGPL-2.1 section 6 is satisfied:** BerryDB embeds its own copy of `libsybdb` rather than loading one already present on the user's system, and is signed with the macOS hardened runtime, whose library validation refuses a library signed by anyone else. Section 6(b) therefore does not apply. BerryDB relies on **6(a) and 6(d)**: the complete source of the work that uses the library is this repository, published under Apache-2.0, so anyone can modify `libsybdb`, rebuild, and run the result; and the complete source of the exact FreeTDS version shipped is published alongside every release, from the same place as the application download.
- **Pinned version:** the FreeTDS version is fixed in [`deploy/freetds-version.txt`](deploy/freetds-version.txt). `scripts/check-size.sh` fails the build if the library actually embedded is not that version, so what ships always matches the source offered. The source tarball's SHA-256 is pinned in [`deploy/freetds-source.sha256`](deploy/freetds-source.sha256), and the release refuses a download or a Homebrew formula that does not match it.

### 2. sqlite-vec
- **License:** MIT License
- **Copyright:** (c) 2024 Alex Garcia
- **Project URL:** [https://github.com/asg017/sqlite-vec](https://github.com/asg017/sqlite-vec)
- **Version:** v0.1.9, `sqlite-vec.c` and `sqlite-vec.h` unmodified from the release's amalgamation; their SHA-256 digests are recorded in [`deploy/upstreams.json`](deploy/upstreams.json) and checked in CI.
- **Notice:** Vendored in `Packages/BerryStore/Sources/CSQLiteVec` for vector search capabilities. Full license text located at [`Packages/BerryStore/Sources/CSQLiteVec/LICENSE`](Packages/BerryStore/Sources/CSQLiteVec/LICENSE).

### 3. Mermaid.js
- **License:** MIT License
- **Copyright:** (c) 2014 - 2024 Knut Sveidqvist and Mermaid Contributors
- **Project URL:** [https://github.com/mermaid-js/mermaid](https://github.com/mermaid-js/mermaid)
- **Version:** 10.9.3, `dist/mermaid.min.js` unmodified from the npm package; its SHA-256 digest is recorded in [`deploy/upstreams.json`](deploy/upstreams.json) and checked in CI.
- **Notice:** Embedded minified asset located at `Packages/BerryUI/Sources/Resources/mermaid.min.js`.

### 4. GRDB.swift
- **License:** MIT License
- **Copyright:** (c) 2015-2024 Gwendal Roué
- **Project URL:** [https://github.com/groue/GRDB.swift](https://github.com/groue/GRDB.swift)

### 5. PostgresNIO
- **License:** MIT License
- **Copyright:** (c) 2019 Tanner Nelson
- **Project URL:** [https://github.com/vapor/postgres-nio](https://github.com/vapor/postgres-nio)

### 6. MySQLNIO
- **License:** MIT License
- **Copyright:** (c) 2023 Qutheory, LLC
- **Project URL:** [https://github.com/vapor/mysql-nio](https://github.com/vapor/mysql-nio)

### 7. Valkey-Swift
- **License:** Apache License 2.0
- **Copyright:** (c) 2024 Valkey-Swift contributors
- **Project URL:** [https://github.com/valkey-io/valkey-swift](https://github.com/valkey-io/valkey-swift)

### 8. Citadel (SSH Client)
- **License:** MIT License
- **Copyright:** (c) 2020 Joannis Orlandos
- **Project URL:** [https://github.com/orlandos-nl/Citadel](https://github.com/orlandos-nl/Citadel)
- **Source:** BerryDB builds a fork, [quangtaned/Citadel](https://github.com/quangtaned/Citadel): upstream Citadel at `ae8562f` with its pull request [#135](https://github.com/orlandos-nl/Citadel/pull/135) (RFC 8332 rsa-sha2-256/512) applied, pinned to one revision in `Package.swift`. The fork is a temporary exception recorded in [`deploy/upstreams.json`](deploy/upstreams.json).

### 9. Sparkle Framework
- **License:** MIT License; the bundled bsdiff and `SUSignatureVerifier.m` are under 2-clause BSD licenses, sais-lite under the MIT License, and the portable Ed25519 implementation under the zlib License, as listed in the project's `LICENSE` file
- **Copyright:** (c) 2006-2013 Andy Matuschak, (c) 2009-2013 Elgato Systems GmbH, (c) 2011-2014 Kornel Lesiński, (c) 2015-2017 Mayur Pawashe, (c) 2014 C.W. Betts, (c) 2014 Petroules Corporation, (c) 2014 Big Nerd Ranch; bundled code (c) 2003-2005 Colin Percival (bsdiff), (c) 2008-2010 Yuta Mori (sais-lite), (c) 2015 Orson Peters (Ed25519), (c) 2011 Mark Hamlin (`SUSignatureVerifier.m`)
- **Project URL:** [https://github.com/sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle)

---

## Swift Package Dependencies

Resolved from `Package.resolved` and linked into the application binary. Each is
listed with the licence its own `LICENSE` file states.

### 10. Apache License 2.0

Full text: [https://www.apache.org/licenses/LICENSE-2.0](https://www.apache.org/licenses/LICENSE-2.0)

| Package | Copyright | Project URL |
| :--- | :--- | :--- |
| SwiftNIO | (c) 2017, 2018 The SwiftNIO Project | [apple/swift-nio](https://github.com/apple/swift-nio) |
| SwiftNIO SSL | (c) 2017, 2018 The SwiftNIO Project | [apple/swift-nio-ssl](https://github.com/apple/swift-nio-ssl) |
| SwiftNIO SSH | (c) The SwiftNIO Project authors | [Wellz26/swift-nio-ssh](https://github.com/Wellz26/swift-nio-ssh), a fork of [apple/swift-nio-ssh](https://github.com/apple/swift-nio-ssh) |
| SwiftNIO Transport Services | (c) The SwiftNIO Project authors | [apple/swift-nio-transport-services](https://github.com/apple/swift-nio-transport-services) |
| Swift Crypto | (c) 2019 The SwiftCrypto Project | [apple/swift-crypto](https://github.com/apple/swift-crypto) |
| SwiftASN1 | (c) 2022 The SwiftASN1 Project | [apple/swift-asn1](https://github.com/apple/swift-asn1) |
| Swift Collections | (c) The Swift project authors | [apple/swift-collections](https://github.com/apple/swift-collections) |
| Swift Algorithms | (c) The Swift project authors | [apple/swift-algorithms](https://github.com/apple/swift-algorithms) |
| Swift Async Algorithms | (c) The Swift project authors | [apple/swift-async-algorithms](https://github.com/apple/swift-async-algorithms) |
| Swift Atomics | (c) The Swift project authors | [apple/swift-atomics](https://github.com/apple/swift-atomics) |
| Swift Numerics | (c) The Swift project authors | [apple/swift-numerics](https://github.com/apple/swift-numerics) |
| Swift System | (c) The Swift project authors | [apple/swift-system](https://github.com/apple/swift-system) |
| Swift Log | (c) 2018, 2019 The SwiftLog Project | [apple/swift-log](https://github.com/apple/swift-log) |
| Swift Metrics | (c) 2018, 2019 The SwiftMetrics Project | [apple/swift-metrics](https://github.com/apple/swift-metrics) |
| Swift Configuration | (c) 2025 The SwiftConfiguration Project | [apple/swift-configuration](https://github.com/apple/swift-configuration) |
| Swift Service Context | (c) 2024 The Swift Service Context Project | [apple/swift-service-context](https://github.com/apple/swift-service-context) |
| Swift Service Lifecycle | (c) 2019-2023 The ServiceLifecycle Project | [swift-server/swift-service-lifecycle](https://github.com/swift-server/swift-service-lifecycle) |
| Swift Distributed Tracing | (c) The Swift Distributed Tracing project authors | [apple/swift-distributed-tracing](https://github.com/apple/swift-distributed-tracing) |

### 11. BigInt
- **License:** MIT License
- **Copyright:** (c) 2016-2017 Károly Lőrentey
- **Project URL:** [https://github.com/attaswift/BigInt](https://github.com/attaswift/BigInt)

### 12. Model Context Protocol Swift SDK
- **Version:** 0.12.1 (`a0ae212ebf6eab5f754c3129608bc5557637e605`)
- **License:** Apache License 2.0 and MIT License (upstream licensing transition); upstream documentation is CC-BY-4.0
- **Copyright:** (c) 2024-2025 Model Context Protocol, a Series of LF Projects, LLC
- **Project URL:** [https://github.com/modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk)

### 13. EventSource
- **Version:** 1.5.1 (`86b5096ac59ab46e66bd1f6377c604bc1dab0bc2`)
- **License:** MIT License
- **Copyright:** (c) 2025 Mattt
- **Project URL:** [https://github.com/mattt/eventsource](https://github.com/mattt/eventsource)

### 14. PostgreSQL client tools (libpq, psql, pg_restore)
- **License:** PostgreSQL License
- **Copyright:** (c) 1996-2026 PostgreSQL Global Development Group; (c) 1994 The Regents of the University of California
- **Project URL:** [https://www.postgresql.org/](https://www.postgresql.org/)
- **Notice:** BerryDB ships `psql` and `pg_restore` in `Contents/Helpers` and `libpq` in `Contents/Frameworks`, to run SQL files and custom-format dumps without any PostgreSQL installation (the App Sandbox cannot run tools outside the app). The licence text is at [`deploy/third-party-notices/LICENSE-PostgreSQL.txt`](deploy/third-party-notices/LICENSE-PostgreSQL.txt), taken from the `COPYRIGHT` file of the source release.
- **Build:** `scripts/build-pg-tools.sh` builds them, unmodified, from the source release pinned with its SHA-256 digest in [`deploy/postgresql-version.txt`](deploy/postgresql-version.txt). They are built **without GNU readline, ICU and GSSAPI/Kerberos** (and with LZ4 and Zstandard compression support): Homebrew's `psql` links readline (GPL-3.0), which cannot ship in this app, and `psql` only runs non-interactively here. `scripts/check-size.sh` fails the build if any bundled executable or library links `libreadline` or a Homebrew path.

### 15. OpenSSL
- **License:** Apache License 2.0
- **Project URL:** [https://www.openssl.org/](https://www.openssl.org/)
- **Notice:** `libssl` and `libcrypto` are embedded in `Contents/Frameworks`, linked by both FreeTDS and the PostgreSQL client library (the build uses the copy FreeTDS links). The licence text is at [`deploy/third-party-notices/LICENSE-OpenSSL.txt`](deploy/third-party-notices/LICENSE-OpenSSL.txt).
- **Pinned version:** [`deploy/openssl-version.txt`](deploy/openssl-version.txt). `scripts/check-size.sh` fails the release build if the embedded `libcrypto` is another release.

### 16. LZ4 (liblz4)
- **License:** BSD 2-Clause License (the `lib` directory of LZ4; its command-line programs are GPL-2.0-or-later and are not shipped)
- **Copyright:** (c) 2011-2020 Yann Collet
- **Project URL:** [https://github.com/lz4/lz4](https://github.com/lz4/lz4)
- **Notice:** `liblz4` is embedded in `Contents/Frameworks` for `pg_restore`, so archives made with `pg_dump -Z lz4` can be restored. Licence text: [`deploy/third-party-notices/LICENSE-lz4.txt`](deploy/third-party-notices/LICENSE-lz4.txt).
- **Pinned version:** [`deploy/lz4-version.txt`](deploy/lz4-version.txt), checked the same way.

### 17. Zstandard (libzstd)
- **License:** BSD 3-Clause License. Zstandard is dual-licensed under BSD-3-Clause or GPL-2.0; BerryDB uses it under the BSD-3-Clause option.
- **Copyright:** (c) Meta Platforms, Inc. and affiliates
- **Project URL:** [https://github.com/meta/zstd](https://github.com/meta/zstd)
- **Notice:** `libzstd` is embedded in `Contents/Frameworks` for `pg_restore`, so archives made with `pg_dump -Z zstd` can be restored. Licence text: [`deploy/third-party-notices/LICENSE-zstd.txt`](deploy/third-party-notices/LICENSE-zstd.txt).
- **Pinned version:** [`deploy/zstd-version.txt`](deploy/zstd-version.txt), checked the same way.
