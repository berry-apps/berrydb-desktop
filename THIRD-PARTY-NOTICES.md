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
- **Copyright:** (c) 2014 - 2022 Knut Sveidqvist
- **Project URL:** [https://github.com/mermaid-js/mermaid](https://github.com/mermaid-js/mermaid)
- **Version:** 11.17.2, the unmodified `dist/mermaid.min.js` of the npm registry tarball [`mermaid-11.17.2.tgz`](https://registry.npmjs.org/mermaid/-/mermaid-11.17.2.tgz).
- **Notice:** Embedded minified asset located at `Packages/BerryUI/Sources/Resources/mermaid.min.js`. The file is one bundle that also contains code from more than 70 other packages, and keeps the license comments of only a few of them. Their versions, licenses, copyright holders and full license texts are in [`deploy/third-party-notices/NOTICE-Mermaid.txt`](deploy/third-party-notices/NOTICE-Mermaid.txt), which is copied into every app bundle. The list comes from the source maps published with mermaid 11.17.2 and @mermaid-js/parser 1.2.1, plus the packages that roughjs, vscode-uri, cytoscape and @upsetjs/venn.js inline into their own builds, and each license text from that package's own npm registry tarball. In summary:
  - MIT: @braintree/sanitize-url, @iconify/utils, @mermaid-js/parser, @upsetjs/venn.js, chevrotain-allstar, cose-base, cytoscape with heap and lodash, cytoscape-cose-bilkent, cytoscape-fcose, dagre-d3-es, dayjs, es-toolkit, fastdom, js-yaml, katex, khroma, langium, layout-base, lodash-es, marked, roughjs with hachure-fill, path-data-parser, points-on-curve and points-on-path, stylis, ts-dedent, uuid, vscode-jsonrpc, vscode-languageserver-protocol, vscode-languageserver-textdocument, vscode-languageserver-types, and vscode-uri with path-browserify.
  - ISC: d3, the d3-* modules not listed under BSD-3-Clause, internmap.
  - BSD-3-Clause: d3-array 2.12.1, d3-ease, d3-path 1.0.9, d3-sankey, d3-shape 1.3.7, fmin (inside @upsetjs/venn.js).
  - Apache-2.0: chevrotain, @chevrotain/gast, @chevrotain/regexp-to-ast, @chevrotain/utils; DOMPurify 3.4.12, offered under MPL-2.0 or Apache-2.0 and used under Apache-2.0.
- **Pinned version:** the version, source URL, registry integrity value and SHA-256 digest are recorded in [`Packages/BerryUI/Sources/Resources/mermaid-version.txt`](Packages/BerryUI/Sources/Resources/mermaid-version.txt). `MermaidVendoredScriptTests` fails if the bundled file does not match that record, if the recorded version is older than the first release that fixes every published Mermaid advisory, or if `NOTICE-Mermaid.txt` was written for another release.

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

### 8. Sparkle Framework
- **License:** MIT License; the bundled bsdiff and `SUSignatureVerifier.m` are under 2-clause BSD licenses, sais-lite under the MIT License, and the portable Ed25519 implementation under the zlib License, as listed in the project's `LICENSE` file
- **Copyright:** (c) 2006-2013 Andy Matuschak, (c) 2009-2013 Elgato Systems GmbH, (c) 2011-2014 Kornel Lesiński, (c) 2015-2017 Mayur Pawashe, (c) 2014 C.W. Betts, (c) 2014 Petroules Corporation, (c) 2014 Big Nerd Ranch; bundled code (c) 2003-2005 Colin Percival (bsdiff), (c) 2008-2010 Yuta Mori (sais-lite), (c) 2015 Orson Peters (Ed25519), (c) 2011 Mark Hamlin (`SUSignatureVerifier.m`)
- **Project URL:** [https://github.com/sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle)

---

## Swift Package Dependencies

Resolved from `Package.resolved` and linked into the application binary. Each is
listed with the licence its own `LICENSE` file states.

### 9. Apache License 2.0

Full text: [https://www.apache.org/licenses/LICENSE-2.0](https://www.apache.org/licenses/LICENSE-2.0)

| Package | Copyright | Project URL |
| :--- | :--- | :--- |
| SwiftNIO | (c) 2017, 2018 The SwiftNIO Project | [apple/swift-nio](https://github.com/apple/swift-nio) |
| SwiftNIO SSL | (c) 2017, 2018 The SwiftNIO Project | [apple/swift-nio-ssl](https://github.com/apple/swift-nio-ssl) |
| SwiftNIO SSH | (c) The SwiftNIO Project authors | [quangtaned/swift-nio-ssh](https://github.com/quangtaned/swift-nio-ssh), a fork of [apple/swift-nio-ssh](https://github.com/apple/swift-nio-ssh); see the note below |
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

SwiftNIO SSH comes from the project owner's fork, pinned to commit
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

### 10. Model Context Protocol Swift SDK
- **Version:** 0.12.1 (`a0ae212ebf6eab5f754c3129608bc5557637e605`)
- **License:** Apache License 2.0 and MIT License (upstream licensing transition); upstream documentation is CC-BY-4.0
- **Copyright:** (c) 2024-2025 Model Context Protocol, a Series of LF Projects, LLC
- **Project URL:** [https://github.com/modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk)

### 11. EventSource
- **Version:** 1.5.1 (`86b5096ac59ab46e66bd1f6377c604bc1dab0bc2`)
- **License:** MIT License
- **Copyright:** (c) 2025 Mattt
- **Project URL:** [https://github.com/mattt/eventsource](https://github.com/mattt/eventsource)

### 12. PostgreSQL client tools (libpq, psql, pg_restore)
- **License:** PostgreSQL License
- **Copyright:** (c) 1996-2026 PostgreSQL Global Development Group; (c) 1994 The Regents of the University of California
- **Project URL:** [https://www.postgresql.org/](https://www.postgresql.org/)
- **Notice:** BerryDB ships `psql` and `pg_restore` in `Contents/Helpers` and `libpq` in `Contents/Frameworks`, to run SQL files and custom-format dumps without any PostgreSQL installation (the App Sandbox cannot run tools outside the app). The licence text is at [`deploy/third-party-notices/LICENSE-PostgreSQL.txt`](deploy/third-party-notices/LICENSE-PostgreSQL.txt), taken from the `COPYRIGHT` file of the source release.
- **Build:** `scripts/build-pg-tools.sh` builds them, unmodified, from the source release pinned with its SHA-256 digest in [`deploy/postgresql-version.txt`](deploy/postgresql-version.txt). They are built **without GNU readline, ICU and GSSAPI/Kerberos** (and with LZ4 and Zstandard compression support): Homebrew's `psql` links readline (GPL-3.0), which cannot ship in this app, and `psql` only runs non-interactively here. `scripts/check-size.sh` fails the build if any bundled executable or library links `libreadline` or a Homebrew path.

### 13. OpenSSL
- **License:** Apache License 2.0
- **Project URL:** [https://www.openssl.org/](https://www.openssl.org/)
- **Notice:** `libssl` and `libcrypto` are embedded in `Contents/Frameworks`, linked by both FreeTDS and the PostgreSQL client library (the build uses the copy FreeTDS links). The licence text is at [`deploy/third-party-notices/LICENSE-OpenSSL.txt`](deploy/third-party-notices/LICENSE-OpenSSL.txt).
- **Pinned version:** [`deploy/openssl-version.txt`](deploy/openssl-version.txt). `scripts/check-size.sh` fails the release build if the embedded `libcrypto` is another release.

### 14. LZ4 (liblz4)
- **License:** BSD 2-Clause License (the `lib` directory of LZ4; its command-line programs are GPL-2.0-or-later and are not shipped)
- **Copyright:** (c) 2011-2020 Yann Collet
- **Project URL:** [https://github.com/lz4/lz4](https://github.com/lz4/lz4)
- **Notice:** `liblz4` is embedded in `Contents/Frameworks` for `pg_restore`, so archives made with `pg_dump -Z lz4` can be restored. Licence text: [`deploy/third-party-notices/LICENSE-lz4.txt`](deploy/third-party-notices/LICENSE-lz4.txt).
- **Pinned version:** [`deploy/lz4-version.txt`](deploy/lz4-version.txt), checked the same way.

### 15. Zstandard (libzstd)
- **License:** BSD 3-Clause License. Zstandard is dual-licensed under BSD-3-Clause or GPL-2.0; BerryDB uses it under the BSD-3-Clause option.
- **Copyright:** (c) Meta Platforms, Inc. and affiliates
- **Project URL:** [https://github.com/meta/zstd](https://github.com/meta/zstd)
- **Notice:** `libzstd` is embedded in `Contents/Frameworks` for `pg_restore`, so archives made with `pg_dump -Z zstd` can be restored. Licence text: [`deploy/third-party-notices/LICENSE-zstd.txt`](deploy/third-party-notices/LICENSE-zstd.txt).
- **Pinned version:** [`deploy/zstd-version.txt`](deploy/zstd-version.txt), checked the same way.

### 16. OpenSSH bcrypt_pbkdf and Blowfish
- **Version:** OpenSSH 10.6p2 (tag `V_10_6_P2`, commit `d449e662b6b8b8cb20e852d8084c269af1c5e8f1`)
- **License:** ISC License (`bcrypt_pbkdf.c`); BSD 3-Clause License (`blowfish.c`, `blf.h`)
- **Copyright:** (c) 2013 Ted Unangst (`bcrypt_pbkdf.c`); (c) 1997 Niels Provos (`blowfish.c`, `blf.h`)
- **Project URL:** [https://github.com/openssh/openssh-portable](https://github.com/openssh/openssh-portable)
- **Notice:** Three files from `openbsd-compat/` are vendored unmodified in `Packages/BerryTunnel/Sources/CBcryptPBKDF` to derive the key of passphrase-protected OpenSSH private keys. Their SHA-256 digests are recorded in that directory's `README.md` and checked by `VendoredBcryptTests`. Licence text, also shipped in the app bundle: [`deploy/third-party-notices/LICENSE-OpenSSH-bcrypt.txt`](deploy/third-party-notices/LICENSE-OpenSSH-bcrypt.txt).

---

## Website (db.berryhub.app)

These files ship only with the website in `webapp/`, not with the BerryDB app. Each one is served from the site itself; nothing is loaded from another origin. [`webapp/deploy/third-party-assets.tsv`](webapp/deploy/third-party-assets.tsv) records the version, official source, sha256 and upstream integrity check of every one of them, and `webapp/deploy/test-third-party-assets.sh` fails the deploy if a served file differs from that record. Every entry below except GSAP is also committed to this repository.

### 17. Tailwind CSS
- **Version:** 3.4.17
- **License:** MIT License
- **Copyright:** (c) Tailwind Labs, Inc.
- **Project URL:** [https://github.com/tailwindlabs/tailwindcss](https://github.com/tailwindlabs/tailwindcss)
- **Notice:** The site stylesheet `webapp/public/css/site.*.css` is compiled by Tailwind CSS (with Autoprefixer, MIT, as a build tool only) from the npm package pinned in `webapp/deploy/package-lock.json`, and contains Tailwind's base styles and utilities. Licence text: [`webapp/public/vendor/tailwindcss/3.4.17/LICENSE`](webapp/public/vendor/tailwindcss/3.4.17/LICENSE).

### 18. GSAP and ScrollTrigger
- **Version:** 3.12.5
- **License:** GreenSock's Standard "No Charge" License, as it applied to GSAP 3.12.5 when GreenSock released it in 2024. Each file's header says it is "Subject to the terms at https://gsap.com/standard-license", and the package README calls those terms GreenSock's standard "no charge" license. The licence now published at that address (Webflow, Inc., effective 30 April 2025) says in section VI that earlier versions stay under the terms that applied to them before. **Not open source, and not covered by this repository's Apache-2.0 licence.**
- **Not redistributed here:** the current licence grants use, reproduction and display of GSAP on websites, not distribution of its files, and requires destroying every copy on termination, which a public repository cannot do for its clones. GSAP is therefore not committed: `.gitignore` excludes `webapp/public/vendor/gsap/`, and only each file's sha256 is recorded. For a deploy, `webapp/deploy/fetch-vendored.sh` downloads the `gsap@3.12.5` tarball from registry.npmjs.org, checks it against the sha512 in `webapp/deploy/package-lock.json`, and checks each extracted file against its recorded sha256. For local work, `npm ci` and `node build-assets.mjs` in `webapp/deploy/` copy the same files from the npm package. The files are served unmodified, so the copyright notice at the top of each stays as published.
- **Copyright:** (c) 2024 GreenSock, as stated in each file's header. The licence page now names Webflow, Inc. as the owner.
- **Project URL:** [https://gsap.com](https://gsap.com)
- **Notice:** `gsap.min.js` and `ScrollTrigger.min.js` from the npm package `gsap@3.12.5`, served by the website from `/public/vendor/gsap/3.12.5/`, animate the home page.

### 19. Inter
- **Version:** 4.1
- **License:** SIL Open Font License 1.1
- **Copyright:** (c) 2016 The Inter Project Authors
- **Project URL:** [https://github.com/rsms/inter](https://github.com/rsms/inter)
- **Notice:** `webapp/public/fonts/inter-4.1/` holds subsets of `InterVariable.woff2` from the v4.1 tag, with the optical-size axis fixed at its default, built by `webapp/deploy/build-fonts.py`. Licence text: [`webapp/public/fonts/inter-4.1/LICENSE.txt`](webapp/public/fonts/inter-4.1/LICENSE.txt).

### 20. JetBrains Mono
- **Version:** 2.304
- **License:** SIL Open Font License 1.1
- **Copyright:** (c) 2020 The JetBrains Mono Project Authors
- **Project URL:** [https://github.com/JetBrains/JetBrainsMono](https://github.com/JetBrains/JetBrainsMono)
- **Notice:** `webapp/public/fonts/jetbrains-mono-2.304/` holds subsets of `JetBrainsMono[wght].ttf` from the v2.304 tag, built by `webapp/deploy/build-fonts.py`. Licence text: [`webapp/public/fonts/jetbrains-mono-2.304/OFL.txt`](webapp/public/fonts/jetbrains-mono-2.304/OFL.txt).

### 21. Plus Jakarta Sans
- **Version:** 2.7.1
- **License:** SIL Open Font License 1.1
- **Copyright:** (c) 2020 The Plus Jakarta Sans Project Authors
- **Project URL:** [https://github.com/tokotype/PlusJakartaSans](https://github.com/tokotype/PlusJakartaSans)
- **Notice:** `webapp/public/fonts/plus-jakarta-sans-2.7.1/` holds subsets of `PlusJakartaSans[wght].ttf` from the 2.7.1 tag, built by `webapp/deploy/build-fonts.py`. Licence text: [`webapp/public/fonts/plus-jakarta-sans-2.7.1/OFL.txt`](webapp/public/fonts/plus-jakarta-sans-2.7.1/OFL.txt).
