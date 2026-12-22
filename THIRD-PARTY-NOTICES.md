# Third-Party Notices & Licenses

BerryDB incorporates or links to open-source software packages under various licenses. This document acknowledges and attributes these third-party components: every one the app ships, with the version shipped, its license and its copyright notice.

## Where these notices ship

- **In the app.** Every build carries this file at `BerryDB.app/Contents/Resources/Acknowledgements/THIRD-PARTY-NOTICES.md`. The license texts it names under `deploy/third-party-notices/` are in `Acknowledgements/licenses/` beside it, under the same file names; the sqlite-vec license is `licenses/LICENSE-sqlite-vec.txt`. `scripts/make_app.sh` copies them, and `scripts/check-bundle-notices.sh` fails a bundle that lacks one or carries another text than the repository's.
- **Two builds.** The app is published on the Mac App Store and as a direct download from the BerryDB website. Both contain every component below except Sparkle, which is only in the direct download.
- **Fonts and images.** The app bundle contains no third-party font or image. Its text uses the fonts and symbols of macOS, which are not copied into the bundle, and its only image is the app's own icon. The one third-party script is Mermaid, in section 8.
- **Kept current.** `scripts/check-third-party-notices.sh` fails when a package in `Package.resolved` or an input recorded in `deploy/upstreams.json` has no entry here, or when an entry names another version than the one pinned. It also fails for a C-family source, script, stylesheet, font, image or prebuilt library in the app's sources that is neither recorded as a vendored file nor listed in the script as written for BerryDB. A change that adds, removes or updates a dependency updates this file and the license texts in the same pull request.

---

## Libraries, tools and vendored code in the app

### 1. FreeTDS (libsybdb)
- **Version:** 1.6.5, the release pinned in [`deploy/freetds-version.txt`](deploy/freetds-version.txt). `scripts/check-size.sh` fails the build if the library actually embedded is not that version, so what ships always matches the source offered. The source tarball's SHA-256 is pinned in [`deploy/freetds-source.sha256`](deploy/freetds-source.sha256), and the release refuses a download or a Homebrew formula that does not match it.
- **License:** GNU Library General Public License, version 2 or, at the recipient's option, any later version, as the headers of the FreeTDS library sources and its `COPYING_LIB.txt` state. BerryDB uses and distributes the library under version 2.1 of that license, the GNU Lesser General Public License (LGPL-2.1). The library also contains a UTF-8 decoder under the MIT License (`src/utils/bjoern-utf8.c` and its header in the FreeTDS sources), whose notice is reproduced in `NOTICE-FreeTDS.txt`.
- **Copyright:** (C) 1998-2005 Brian Bruns, (C) 2006-2015 Frediano Ziglio (header of `src/dblib/dblib.c`); other source files name further authors, listed in the project's `AUTHORS.md`; (c) 2008-2010 Bjoern Hoehrmann (the UTF-8 decoder)
- **Project URL:** [https://www.freetds.org/](https://www.freetds.org/), sources at [https://github.com/FreeTDS/freetds](https://github.com/FreeTDS/freetds)
- **Notice:** BerryDB dynamically links `libsybdb` (FreeTDS DB-Library) at runtime to connect to Microsoft SQL Server. The library is used unmodified. See [`deploy/third-party-notices/LGPL-2.1.txt`](deploy/third-party-notices/LGPL-2.1.txt) and [`deploy/third-party-notices/NOTICE-FreeTDS.txt`](deploy/third-party-notices/NOTICE-FreeTDS.txt). The command-line tools FreeTDS also contains are under the GPL and are not shipped.
- **How LGPL-2.1 section 6 is satisfied:** BerryDB embeds its own copy of `libsybdb` rather than loading one already present on the user's system, and is signed with the macOS hardened runtime, whose library validation refuses a library signed by anyone else. Section 6(b) therefore does not apply. BerryDB relies on **6(a) and 6(d)**: the complete source of the work that uses the library is this repository, published under Apache-2.0, so anyone can modify `libsybdb`, rebuild, and run the result; and the complete source of the exact FreeTDS version shipped is published alongside every release, from the same place as the application download.

### 2. OpenSSL (libssl, libcrypto)
- **Version:** 4.1.1, the release pinned in [`deploy/openssl-version.txt`](deploy/openssl-version.txt). `scripts/check-size.sh` fails the release build if the embedded `libcrypto` is another release.
- **License:** Apache License 2.0. One file built into `libcrypto` for arm64, `crypto/poly1305/asm/poly1305-armv9-sve2.pl`, states that license and also carries the BSD-style notice of the CRYPTOGAMS code it derives from; the notice is reproduced in [`deploy/third-party-notices/NOTICE-OpenSSL-CRYPTOGAMS.txt`](deploy/third-party-notices/NOTICE-OpenSSL-CRYPTOGAMS.txt).
- **Copyright:** (c) 1998-2026 The OpenSSL Project Authors; (c) 1995-1998 Eric A. Young, Tim J. Hudson; (c) 2025 Iakov Polyak and (c) 2006 CRYPTOGAMS (the file named above)
- **Project URL:** [https://www.openssl.org/](https://www.openssl.org/), sources at [https://github.com/openssl/openssl](https://github.com/openssl/openssl)
- **Notice:** `libssl` and `libcrypto` are embedded in `Contents/Frameworks`, linked by both FreeTDS and the PostgreSQL client library (the build uses the copy FreeTDS links). The licence text is at [`deploy/third-party-notices/LICENSE-OpenSSL.txt`](deploy/third-party-notices/LICENSE-OpenSSL.txt), the `LICENSE.txt` of that release.

### 3. PostgreSQL client tools (libpq, psql, pg_restore)
- **Version:** 19.0, the source release pinned with its SHA-256 digest in [`deploy/postgresql-version.txt`](deploy/postgresql-version.txt)
- **License:** PostgreSQL License. Four parts of the sources built into the three files carry a notice of their own, reproduced in [`deploy/third-party-notices/NOTICE-PostgreSQL.txt`](deploy/third-party-notices/NOTICE-PostgreSQL.txt): `src/port/snprintf.c` and the sort routine of `src/include/lib/sort_template.h` (BSD 3-Clause License), `src/port/inet_net_ntop.c` (ISC License), and the archive reader of `pg_restore` (`src/bin/pg_dump/pg_backup_archiver.c` and the files beside it, whose notice allows any use as long as it is kept).
- **Copyright:** (c) 1996-2026 PostgreSQL Global Development Group; (c) 1994 The Regents of the University of California; in the parts named above, (c) 1983, 1995, 1996 Eric P. Allman and (c) 1988, 1993 The Regents of the University of California (`snprintf.c`), (c) 1992, 1993 The Regents of the University of California (the sort routine), (c) 2004 Internet Systems Consortium, Inc. and (c) 1996, 1999 Internet Software Consortium (`inet_net_ntop.c`), (c) 2000 Philip Warner (the archive reader)
- **Project URL:** [https://www.postgresql.org/](https://www.postgresql.org/)
- **Notice:** BerryDB ships `psql` and `pg_restore` in `Contents/Helpers` and `libpq` in `Contents/Frameworks`, to run SQL files and custom-format dumps without any PostgreSQL installation (the App Sandbox cannot run tools outside the app). The licence text is at [`deploy/third-party-notices/LICENSE-PostgreSQL.txt`](deploy/third-party-notices/LICENSE-PostgreSQL.txt), taken from the `COPYRIGHT` file of the source release.
- **Build:** `scripts/build-pg-tools.sh` builds them, unmodified, from that source release. They are built **without GNU readline, ICU and GSSAPI/Kerberos** (and with LZ4 and Zstandard compression support): Homebrew's `psql` links readline (GPL-3.0), which cannot ship in this app, and `psql` only runs non-interactively here. `scripts/check-size.sh` fails the build if any bundled executable or library links `libreadline` or a Homebrew path.

### 4. LZ4 (liblz4)
- **Version:** 1.11.1, the release pinned in [`deploy/lz4-version.txt`](deploy/lz4-version.txt) and checked like the OpenSSL pin
- **License:** BSD 2-Clause License (the `lib` directory of LZ4; its command-line programs are GPL-2.0-or-later and are not shipped)
- **Copyright:** (c) 2011-2020 Yann Collet
- **Project URL:** [https://github.com/lz4/lz4](https://github.com/lz4/lz4)
- **Notice:** `liblz4` is embedded in `Contents/Frameworks` for `pg_restore`, so archives made with `pg_dump -Z lz4` can be restored. Licence text: [`deploy/third-party-notices/LICENSE-lz4.txt`](deploy/third-party-notices/LICENSE-lz4.txt), the `lib/LICENSE` of that release.

### 5. Zstandard (libzstd)
- **Version:** 1.6.0, the release pinned in [`deploy/zstd-version.txt`](deploy/zstd-version.txt) and checked like the OpenSSL pin
- **License:** BSD 3-Clause License. Zstandard is dual-licensed under BSD-3-Clause or GPL-2.0; BerryDB uses it under the BSD-3-Clause option. The library's dictionary builder contains a suffix array sorter under the MIT License (`lib/dictBuilder/divsufsort.c` and its header), whose notice is reproduced in [`deploy/third-party-notices/NOTICE-zstd.txt`](deploy/third-party-notices/NOTICE-zstd.txt).
- **Copyright:** (c) Meta Platforms, Inc. and affiliates; (c) 2003-2008 Yuta Mori (the suffix array sorter)
- **Project URL:** [https://github.com/meta/zstd](https://github.com/meta/zstd)
- **Notice:** `libzstd` is embedded in `Contents/Frameworks` for `pg_restore`, so archives made with `pg_dump -Z zstd` can be restored. Licence text: [`deploy/third-party-notices/LICENSE-zstd.txt`](deploy/third-party-notices/LICENSE-zstd.txt), the `LICENSE` of that release.

### 6. sqlite-vec
- **Version:** v0.1.9, `sqlite-vec.c` and `sqlite-vec.h` unmodified from the release's amalgamation; their SHA-256 digests are recorded in [`deploy/upstreams.json`](deploy/upstreams.json) and checked in CI.
- **License:** MIT License
- **Copyright:** (c) 2024 Alex Garcia
- **Project URL:** [https://github.com/asg017/sqlite-vec](https://github.com/asg017/sqlite-vec)
- **Notice:** Vendored in `Packages/BerryStore/Sources/CSQLiteVec` for vector search capabilities. Full license text located at [`Packages/BerryStore/Sources/CSQLiteVec/LICENSE`](Packages/BerryStore/Sources/CSQLiteVec/LICENSE), the `LICENSE-MIT` of that release.

### 7. OpenSSH bcrypt_pbkdf and Blowfish
- **Version:** OpenSSH 10.6p2 (tag `V_10_6_P2`, commit `d449e662b6b8b8cb20e852d8084c269af1c5e8f1`)
- **License:** ISC License (`bcrypt_pbkdf.c`); BSD 3-Clause License (`blowfish.c`, `blf.h`)
- **Copyright:** (c) 2013 Ted Unangst (`bcrypt_pbkdf.c`); (c) 1997 Niels Provos (`blowfish.c`, `blf.h`)
- **Project URL:** [https://github.com/openssh/openssh-portable](https://github.com/openssh/openssh-portable)
- **Notice:** Three files from `openbsd-compat/` are vendored unmodified in `Packages/BerryTunnel/Sources/CBcryptPBKDF` to derive the key of passphrase-protected OpenSSH private keys. Their SHA-256 digests are recorded in that directory's `README.md` and checked by `VendoredBcryptTests`. Licence text: [`deploy/third-party-notices/LICENSE-OpenSSH-bcrypt.txt`](deploy/third-party-notices/LICENSE-OpenSSH-bcrypt.txt).

### 8. Mermaid
- **Version:** 11.17.2, the unmodified `dist/mermaid.min.js` of the npm registry tarball [`mermaid-11.17.2.tgz`](https://registry.npmjs.org/mermaid/-/mermaid-11.17.2.tgz). The version, source URL, registry integrity value and SHA-256 digest are recorded in [`Packages/BerryUI/Sources/Resources/mermaid-version.txt`](Packages/BerryUI/Sources/Resources/mermaid-version.txt). `MermaidVendoredScriptTests` fails if the bundled file does not match that record, if the recorded version is older than the first release that fixes every published Mermaid advisory, or if `NOTICE-Mermaid.txt` was written for another release.
- **License:** MIT License
- **Copyright:** (c) 2014 - 2022 Knut Sveidqvist
- **Project URL:** [https://github.com/mermaid-js/mermaid](https://github.com/mermaid-js/mermaid)
- **Notice:** Embedded minified asset located at `Packages/BerryUI/Sources/Resources/mermaid.min.js`. The file is one bundle that also contains code from more than 70 other packages, and keeps the license comments of only a few of them. Their versions, licenses, copyright holders and full license texts are in [`deploy/third-party-notices/NOTICE-Mermaid.txt`](deploy/third-party-notices/NOTICE-Mermaid.txt), which is copied into every app bundle. The list comes from the source maps published with mermaid 11.17.2 and @mermaid-js/parser 1.2.1, plus the packages that roughjs, vscode-uri, cytoscape and @upsetjs/venn.js inline into their own builds, and each license text from that package's own npm registry tarball. In summary:
  - MIT: @braintree/sanitize-url, @iconify/utils, @mermaid-js/parser, @upsetjs/venn.js, chevrotain-allstar, cose-base, cytoscape with heap and lodash, cytoscape-cose-bilkent, cytoscape-fcose, dagre-d3-es, dayjs, es-toolkit, fastdom, js-yaml, katex, khroma, langium, layout-base, lodash-es, marked, roughjs with hachure-fill, path-data-parser, points-on-curve and points-on-path, stylis, ts-dedent, uuid, vscode-jsonrpc, vscode-languageserver-protocol, vscode-languageserver-textdocument, vscode-languageserver-types, and vscode-uri with path-browserify.
  - ISC: d3, the d3-* modules not listed under BSD-3-Clause, internmap.
  - BSD-3-Clause: d3-array 2.12.1, d3-ease, d3-path 1.0.9, d3-sankey, d3-shape 1.3.7, fmin (inside @upsetjs/venn.js).
  - Apache-2.0: chevrotain, @chevrotain/gast, @chevrotain/regexp-to-ast, @chevrotain/utils; DOMPurify 3.4.12, offered under MPL-2.0 or Apache-2.0 and used under Apache-2.0.

---

## Swift packages

### 9. Packages pinned in Package.resolved

Compiled into the application binary, except Sparkle, which is embedded as `Sparkle.framework`. Each row gives the version `Package.resolved` pins, the license the package's own `LICENSE` file states and the copyright line of its `NOTICE` or `LICENSE` file; for a package with neither line, the copyright spans the years in the headers of its source files. The commit of each pin, every package's `NOTICE` file and every license text are in [`deploy/third-party-notices/NOTICE-SwiftPackages.txt`](deploy/third-party-notices/NOTICE-SwiftPackages.txt), copied unchanged from the packages at the pinned commits.

| Package | Version | License | Copyright |
| :--- | :--- | :--- | :--- |
| [EventSource](https://github.com/mattt/eventsource) | 1.5.1 | MIT | 2025 Mattt (https://mat.tt) |
| [GRDB.swift](https://github.com/groue/GRDB.swift) | 7.11.1 | MIT | (C) 2015-2025 Gwendal Roué |
| [MySQLNIO](https://github.com/vapor/mysql-nio) | 1.10.0 | MIT | (c) 2023 Qutheory, LLC |
| [PostgresNIO](https://github.com/vapor/postgres-nio) | 1.33.0 | MIT | (c) 2019 Tanner Nelson; (c) 2017-2023 Vapor project authors |
| [Sparkle](https://github.com/sparkle-project/Sparkle), direct download build only | 2.11.0 | MIT; the bundled bsdiff and `SUSignatureVerifier.m` are BSD-2-Clause, sais-lite MIT and the portable Ed25519 implementation Zlib | (c) 2006-2013 Andy Matuschak; (c) 2009-2013 Elgato Systems GmbH; (c) 2011-2014 Kornel Lesiński; (c) 2015-2017 Mayur Pawashe; (c) 2014 C.W. Betts; (c) 2014 Petroules Corporation; (c) 2014 Big Nerd Ranch; bundled code 2003-2005 Colin Percival (bsdiff), (c) 2008-2010 Yuta Mori (sais-lite), (c) 2015 Orson Peters (Ed25519), (c) 2011 Mark Hamlin (`SUSignatureVerifier.m`) |
| [Swift Algorithms](https://github.com/apple/swift-algorithms) | 1.2.1 | Apache-2.0 with Runtime Library Exception | (c) 2020-2021 Apple Inc. and the Swift project authors |
| [SwiftASN1](https://github.com/apple/swift-asn1) | 1.7.1 | Apache-2.0 | 2022 The SwiftASN1 Project |
| [Swift Async Algorithms](https://github.com/apple/swift-async-algorithms) | 1.1.5 | Apache-2.0 with Runtime Library Exception | (c) 2021-2026 Apple Inc. and the Swift project authors |
| [Swift Atomics](https://github.com/apple/swift-atomics) | 1.3.1 | Apache-2.0 with Runtime Library Exception | (c) 2020-2025 Apple Inc. and the Swift project authors |
| [Swift Collections](https://github.com/apple/swift-collections) | 1.6.0 | Apache-2.0 with Runtime Library Exception | (c) 2019-2026 Apple Inc. and the Swift project authors |
| [Swift Configuration](https://github.com/apple/swift-configuration) | 1.2.0 | Apache-2.0 | 2025 The SwiftConfiguration Project |
| [Swift Crypto](https://github.com/apple/swift-crypto) | 3.15.1 | Apache-2.0; contains BoringSSL, see section 10 | 2019 The SwiftCrypto Project |
| [Swift Distributed Tracing](https://github.com/apple/swift-distributed-tracing) | 1.4.1 | Apache-2.0 | (c) 2020-2026 Apple Inc. and the Swift Distributed Tracing project authors |
| [Swift Log](https://github.com/apple/swift-log) | 1.14.0 | Apache-2.0 | 2018, 2019 The SwiftLog Project |
| [Swift Metrics](https://github.com/apple/swift-metrics) | 2.11.0 | Apache-2.0 | 2018, 2019 The SwiftMetrics Project |
| [SwiftNIO](https://github.com/apple/swift-nio) | 2.101.3 | Apache-2.0; contains llhttp, a SHA-1 implementation and `cpp_magic.h`, see section 10 | 2017, 2018 The SwiftNIO Project |
| [SwiftNIO SSH](https://github.com/quangtaned/swift-nio-ssh), a fork of [apple/swift-nio-ssh](https://github.com/apple/swift-nio-ssh); see the note below | `4466f6e7717a8bd5e48b09bced52fa62d84220cd` | Apache-2.0 | (c) 2019-2021 Apple Inc. and the SwiftNIO project authors |
| [SwiftNIO SSL](https://github.com/apple/swift-nio-ssl) | 2.37.2 | Apache-2.0; contains BoringSSL, see section 10 | 2017, 2018 The SwiftNIO Project |
| [SwiftNIO Transport Services](https://github.com/apple/swift-nio-transport-services) | 1.28.0 | Apache-2.0 | (c) 2017-2025 Apple Inc. and the SwiftNIO project authors |
| [Swift Numerics](https://github.com/apple/swift-numerics) | 1.1.1 | Apache-2.0 with Runtime Library Exception | (c) 2017-2025 Apple Inc. and the Swift Numerics project authors |
| [Model Context Protocol Swift SDK](https://github.com/modelcontextprotocol/swift-sdk) | 0.12.1 | Apache-2.0 and MIT (upstream licensing transition); upstream documentation is CC-BY-4.0 | (c) 2024-2025 Model Context Protocol a Series of LF Projects, LLC |
| [Swift Service Context](https://github.com/apple/swift-service-context) | 1.3.0 | Apache-2.0 | 2024 The Swift Service Context Project |
| [Swift Service Lifecycle](https://github.com/swift-server/swift-service-lifecycle) | 2.11.0 | Apache-2.0 | 2019-2023 The ServiceLifecycle Project |
| [Swift System](https://github.com/apple/swift-system) | 1.7.4 | Apache-2.0 with Runtime Library Exception | (c) 2020-2026 Apple Inc. and the Swift System project authors |
| [Valkey-Swift](https://github.com/valkey-io/valkey-swift) | 1.4.0 | Apache-2.0 | 2025 The valkey-swift Project |

**Sparkle** installs updates for the direct download build. The Mac App Store build is compiled without the package and its bundle holds no `Sparkle.framework`; `scripts/check-app-store-bundle.sh` fails an App Store bundle that does.

**SwiftNIO SSH** comes from the project owner's fork, pinned to commit
`4466f6e7717a8bd5e48b09bced52fa62d84220cd` on its branch
`berrydb/0.15.5-patched`. It is apple/swift-nio-ssh release 0.15.5
(`e5c5ca7f3a57d8a5361e8c773c9ef98d8db3ca7e`) with these upstream pull
requests, none merged upstream yet, and tests of them:

- [#253](https://github.com/apple/swift-nio-ssh/pull/253): child channel writes and window adjustments made during a key exchange are held back and sent after it, instead of dropped.
- [#267](https://github.com/apple/swift-nio-ssh/pull/267): a channel's CHANNEL_EOF may follow the peer's.
- [#277](https://github.com/apple/swift-nio-ssh/pull/277): `NIOSSHHandler` passes `channelInactive` on.
- [#278](https://github.com/apple/swift-nio-ssh/pull/278): closing a child channel fails the writes still queued on it.

The changes keep the upstream licence, Apache License 2.0. The build
returns to apple/swift-nio-ssh once a release includes all four pull
requests.

### 10. Code inside the Swift packages

Some packages carry code from other projects in their sources. The code below is compiled for macOS and has a license of its own. Each row describes the code as the package version in section 9 carries it. The license texts are in [`deploy/third-party-notices/NOTICE-SwiftPackages.txt`](deploy/third-party-notices/NOTICE-SwiftPackages.txt) with the packages' own.

| Code | Version | Inside | License | Copyright |
| :--- | :--- | :--- | :--- | :--- |
| [BoringSSL](https://boringssl.googlesource.com/boringssl) | revision `817ab07ebb53da35afea409ab9328f578492832d` | SwiftNIO SSL, `Sources/CNIOBoringSSL` | OpenSSL License, SSLeay License and ISC License; its fiat-crypto code is MIT | (c) 1998-2011 The OpenSSL Project; (C) 1995-1998 Eric Young; 2015 The BoringSSL Authors; (c) 2015-2020 the fiat-crypto authors |
| [BoringSSL](https://boringssl.googlesource.com/boringssl) | revision `0226f30467f540a3f62ef48d453f93927da199b6` | Swift Crypto, `Sources/CCryptoBoringSSL` | Apache-2.0, as is its fiat-crypto code | The OpenSSL Project Authors; The BoringSSL Authors; 2015-2020 the fiat-crypto authors |
| [llhttp](https://github.com/nodejs/llhttp) | 9.3.0 | SwiftNIO, `Sources/CNIOLLHTTP` | MIT | Fedor Indutny, 2018 |
| `sha1.c` and `sha1.h` from [FreeBSD](https://github.com/freebsd/freebsd-src) | none; the copy SwiftNIO carries | SwiftNIO, `Sources/CNIOSHA1` | BSD-3-Clause | (C) 1995, 1996, 1997, and 1998 WIDE Project |
| `cpp_magic.h` from [uSHET](https://github.com/18sg/uSHET) | commit `c09e0acafd86720efe42dc15c63e0cc228244c32` | SwiftNIO, `Sources/CNIOAtomics` | MIT | (c) 2014 Thomas Nixon, Jonathan Heathcote |
| Inflection rules of [Rails](https://github.com/rails/rails) Active Support | commit `b2eb1d1c55a59fee1e6c4cba7030d8ceb524267c` | GRDB.swift, `GRDB/Utils/Inflections+English.swift` | MIT | (c) 2005-2019 David Heinemeier Hansson |
| Parts of the [Swift](https://github.com/swiftlang/swift) standard library | none; the parts GRDB.swift carries | GRDB.swift, `GRDB/Core/Cursor.swift` | Apache-2.0 with Runtime Library Exception | (c) 2014 - 2018 Apple Inc. and the Swift project authors |
| Snake case key conversion of [swift-corelibs-foundation](https://github.com/apple/swift-corelibs-foundation) | commit `8d6398d76eaf886a214e0bb2bd7549d968f7b40e` | GRDB.swift, `GRDB/Record/EncodableRecord.swift` and `GRDB/Record/FetchableRecord.swift` | Apache-2.0 with Runtime Library Exception | (c) 2014 - 2020 Apple Inc. and the Swift project authors |
| [crc16](https://redis.io/docs/reference/cluster-spec/#appendix-a-crc16-reference-implementation-in-ansi-c) by Georges Menie, in the Redis coding style | none; the derivation Valkey-Swift carries | Valkey-Swift, `Sources/Valkey/Cluster/HashSlot.swift` | BSD-3-Clause | 2001-2010 Georges Menie; 2010 Salvatore Sanfilippo |
| Hash slot and RESP3 code derived from [RediStack](https://github.com/swift-server/RediStack) | commit `2df32390e2366b58cc15c2612bb324b3fc37a190` | Valkey-Swift, `Sources/Valkey` | Apache-2.0 | (c) 2023 Apple Inc. and the RediStack project authors; 2019 The RediStack Project |
| `SplitStringSequences.swift` adapted from [Hummingbird](https://github.com/hummingbird-project/hummingbird) | commit `814c496c25132e2f0a892c404ed90740f45cc154` | Valkey-Swift, `Sources/Valkey/Utils` | Apache-2.0 | (c) the Hummingbird authors; 2024 The Hummingbird Project |
| Retry timing and hash slot update logic adopted from [valkey-glide](https://github.com/valkey-io/valkey-glide) | none; Valkey-Swift names no commit | Valkey-Swift, `Sources/Valkey` | Apache-2.0 | 2023 Amazon.com, Inc. or its affiliates |
| `ConnectionPoolModule` of [PostgresNIO](https://github.com/vapor/postgres-nio) | none; the copy Valkey-Swift carries | Valkey-Swift, `Sources/ValkeyConnectionPool` | MIT | (c) 2019 Tanner Nelson |
| `NIOLock.swift` and `NIOLockedValueBox.swift` from [SwiftNIO](https://github.com/apple/swift-nio) | none; the copies those packages carry | PostgresNIO, `Sources/ConnectionPoolModule`; Valkey-Swift, `Sources/ValkeyConnectionPool` | Apache-2.0 | (c) 2017-2022 Apple Inc. and the SwiftNIO project authors |
| Lock implementation derived from [SwiftNIO](https://github.com/apple/swift-nio) | none; the copy Swift Distributed Tracing carries | Swift Distributed Tracing, `Sources/Instrumentation/Locks.swift` | Apache-2.0 | (c) 2017-2026 Apple Inc. and the SwiftNIO project authors |
| `_TinyArray.swift` derived from [SwiftCertificates](https://github.com/apple/swift-certificates) | none; the copy Swift Async Algorithms carries | Swift Async Algorithms, `Sources/AsyncAlgorithms/Internal` | Apache-2.0 | (c) 2023 Apple Inc. and the SwiftCertificates project authors |
| Combine-latest sequence derived from [Swift Async Algorithms](https://github.com/apple/swift-async-algorithms) | none; the copy Swift Configuration carries | Swift Configuration, `Sources/Configuration/Utilities/AsyncAlgos` | Apache-2.0 with Runtime Library Exception | (c) 2025 Apple Inc. and the Swift project authors |

Each package records the BoringSSL revision it carries in the `hash.txt` beside those sources. The two revisions are under different licenses: BoringSSL moved to Apache-2.0 between them. The packages do not carry BoringSSL's `LICENSE` file, so both texts are taken from the BoringSSL repository at the revision named. The headers of the BoringSSL source files name further copyright holders.

GRDB.swift and Valkey-Swift name the code they derive from other projects in the headers of the files concerned, and Valkey-Swift also in its `NOTICE`. The Rails license text is copied from the header of the GRDB.swift file. The `NOTICE` files of RediStack, Hummingbird and valkey-glide are reproduced from those projects' repositories; Valkey-Swift names the RediStack commit only, so the Hummingbird commit is the last change to the adapted file before Valkey-Swift adapted it. The crc16 license text is in Valkey-Swift's `NOTICE`. Sparkle's `LICENSE` includes the licenses of the code Sparkle bundles.

The last three rows are files that name another Apple project in their header, in packages whose `NOTICE` does not name that code or that have no `NOTICE`. SwiftNIO, SwiftNIO SSL, Swift Crypto, Swift Log, Swift Metrics and Swift Service Lifecycle carry further files derived from Apache-2.0 projects (SwiftNIO, SwiftCertificates, Swift System, AsyncHTTPClient, Swift Package Manager, swift-extras-base64, grpc-swift); each of those packages names them in its own `NOTICE`, which is reproduced in full.

---

## Website (db.berryhub.app)

These files ship only with the website in `webapp/`, not with the BerryDB app. Each one is served from the site itself; nothing is loaded from another origin. [`webapp/deploy/third-party-assets.tsv`](webapp/deploy/third-party-assets.tsv) records the version, official source, sha256 and upstream integrity check of every one of them, and `webapp/deploy/test-third-party-assets.sh` fails the deploy if a served file differs from that record. Every entry below except GSAP is also committed to this repository.

### 11. Tailwind CSS
- **Version:** 3.4.17
- **License:** MIT License
- **Copyright:** (c) Tailwind Labs, Inc.
- **Project URL:** [https://github.com/tailwindlabs/tailwindcss](https://github.com/tailwindlabs/tailwindcss)
- **Notice:** The site stylesheet `webapp/public/css/site.*.css` is compiled by Tailwind CSS (with Autoprefixer, MIT, as a build tool only) from the npm package pinned in `webapp/deploy/package-lock.json`, and contains Tailwind's base styles and utilities. Licence text: [`webapp/public/vendor/tailwindcss/3.4.17/LICENSE`](webapp/public/vendor/tailwindcss/3.4.17/LICENSE).

### 12. GSAP and ScrollTrigger
- **Version:** 3.12.5
- **License:** GreenSock's Standard "No Charge" License, as it applied to GSAP 3.12.5 when GreenSock released it in 2024. Each file's header says it is "Subject to the terms at https://gsap.com/standard-license", and the package README calls those terms GreenSock's standard "no charge" license. The licence now published at that address (Webflow, Inc., effective 30 April 2025) says in section VI that earlier versions stay under the terms that applied to them before. **Not open source, and not covered by this repository's Apache-2.0 licence.**
- **Not redistributed here:** the current licence grants use, reproduction and display of GSAP on websites, not distribution of its files, and requires destroying every copy on termination, which a public repository cannot do for its clones. GSAP is therefore not committed: `.gitignore` excludes `webapp/public/vendor/gsap/`, and only each file's sha256 is recorded. For a deploy, `webapp/deploy/fetch-vendored.sh` downloads the `gsap@3.12.5` tarball from registry.npmjs.org, checks it against the sha512 in `webapp/deploy/package-lock.json`, and checks each extracted file against its recorded sha256. For local work, `npm ci` and `node build-assets.mjs` in `webapp/deploy/` copy the same files from the npm package. The files are served unmodified, so the copyright notice at the top of each stays as published.
- **Copyright:** (c) 2024 GreenSock, as stated in each file's header. The licence page now names Webflow, Inc. as the owner.
- **Project URL:** [https://gsap.com](https://gsap.com)
- **Notice:** `gsap.min.js` and `ScrollTrigger.min.js` from the npm package `gsap@3.12.5`, served by the website from `/public/vendor/gsap/3.12.5/`, animate the home page.

### 13. Inter
- **Version:** 4.1
- **License:** SIL Open Font License 1.1
- **Copyright:** (c) 2016 The Inter Project Authors
- **Project URL:** [https://github.com/rsms/inter](https://github.com/rsms/inter)
- **Notice:** `webapp/public/fonts/inter-4.1/` holds subsets of `InterVariable.woff2` from the v4.1 tag, with the optical-size axis fixed at its default, built by `webapp/deploy/build-fonts.py`. Licence text: [`webapp/public/fonts/inter-4.1/LICENSE.txt`](webapp/public/fonts/inter-4.1/LICENSE.txt).

### 14. JetBrains Mono
- **Version:** 2.304
- **License:** SIL Open Font License 1.1
- **Copyright:** (c) 2020 The JetBrains Mono Project Authors
- **Project URL:** [https://github.com/JetBrains/JetBrainsMono](https://github.com/JetBrains/JetBrainsMono)
- **Notice:** `webapp/public/fonts/jetbrains-mono-2.304/` holds subsets of `JetBrainsMono[wght].ttf` from the v2.304 tag, built by `webapp/deploy/build-fonts.py`. Licence text: [`webapp/public/fonts/jetbrains-mono-2.304/OFL.txt`](webapp/public/fonts/jetbrains-mono-2.304/OFL.txt).

### 15. Plus Jakarta Sans
- **Version:** 2.7.1
- **License:** SIL Open Font License 1.1
- **Copyright:** (c) 2020 The Plus Jakarta Sans Project Authors
- **Project URL:** [https://github.com/tokotype/PlusJakartaSans](https://github.com/tokotype/PlusJakartaSans)
- **Notice:** `webapp/public/fonts/plus-jakarta-sans-2.7.1/` holds subsets of `PlusJakartaSans[wght].ttf` from the 2.7.1 tag, built by `webapp/deploy/build-fonts.py`. Licence text: [`webapp/public/fonts/plus-jakarta-sans-2.7.1/OFL.txt`](webapp/public/fonts/plus-jakarta-sans-2.7.1/OFL.txt).
