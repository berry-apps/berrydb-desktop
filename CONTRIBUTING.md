# Contributing to BerryDB 🫐

Thank you for your interest in contributing to BerryDB! We welcome contributions from developers of all skill levels to help make BerryDB the fastest, most reliable native database client on macOS.

---

## Code of Conduct

All contributors and participants are expected to uphold our [Code of Conduct](CODE_OF_CONDUCT.md). Please be kind, welcoming, and respectful.

---

## How Can I Contribute?

- **Reporting Bugs:** Open an issue with steps to reproduce, macOS version, database engine, and expected vs actual behavior.
- **Suggesting Features:** Share ideas for new database drivers, UI improvements, or performance optimizations via an issue.
- **Submitting Pull Requests:** Fix a bug, add unit tests, improve documentation, or implement an approved feature.

---

## Local Development Setup

### 1. Prerequisites

- macOS 15.0 (Sequoia) or later
- **Xcode 16.0+** (with Swift 6 toolchain)
- **FreeTDS** C library (for TDS / SQL Server driver):
  ```sh
  brew install freetds
  ```

### 2. Fork and Clone

```sh
# Clone your fork
git clone https://github.com/<your-username>/berrydb-desktop.git
cd berrydb-desktop

# Setup local environment
cp .env.example .env
```

### 3. Build & Run

BerryDB provides convenient Make targets for development:

```sh
# Run the debug app
make run

# Run in watch mode (auto-rebuilds and restarts on Swift source changes)
make watch

# Run test suite
make test
```

> **Tip:** If you see repeated macOS Keychain prompts for database passwords across development rebuilds, run `make dev-sign-setup` once to configure a stable local code-signing identity.

---

## Your First Pull Request

You need a Mac, Xcode and FreeTDS as above, but no database server and no Docker. Tests that need a server are skipped when none is configured.

1. Pick an issue with the label [`good first issue`](https://github.com/berry-apps/berrydb-desktop/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22) and leave a comment, so that nobody else starts on it.
2. Run `make run` once and choose **Open Sample Database**. It is an SQLite file that the app builds itself.
3. Find the package. Each folder in `Packages/` is a module with its own `Sources` and `Tests`:

   | Folder | What is in it |
   | --- | --- |
   | `BerryUI` | Windows, tabs, the data grid and the texts of the app |
   | `BerryCore` | Sessions, queries, edits, import and export |
   | `BerryDriver…` | One package for each database engine |
   | `BerryGraph`, `BerryDiagram` | What BerryDB finds in a schema, and how it draws it |
   | `BerryTunnel` | SSH |

   For a new database driver, follow [Adding a database engine](docs/adding-an-engine.md) from the driver package through registration and server tests.

4. While you work, run only the tests of that package. This runs those of the SQLite driver:

   ```sh
   swift test --filter BerryDriverSQLiteTests
   ```

   The first build takes a while, since it compiles every module. CI runs the whole suite on your pull request.
5. Open the pull request early, as a draft if you like. Say what you checked and what you could not check.

---

## Development Guidelines

### Architecture Principles

1. **Pure Native & Lightweight**: BerryDB avoids Electron or web wrappers for its desktop client core. Code should be written in clean, idiomatic Swift 6 using SwiftUI and AppKit.
2. **Strict Concurrency**: The codebase complies with Swift 6 strict concurrency checks (`Sendable`, `@MainActor`, actors). Avoid unsafe concurrency workarounds.
3. **Keychain-Only Secrets**: Never store raw credentials, passwords, or private keys on disk. Use the macOS Keychain via `BerryCore` / `BerryTunnel`.
4. **Performance First**: Virtualized lists (`NSTableView`), lazy loading, and streaming data feeds are preferred over loading massive datasets directly into memory.

### Website (`webapp/`)

The files in `webapp/` load nothing from another origin; Cloudflare adds the script of the visitor statistics in front of the site. The stylesheet is compiled ahead of time, so a page edit that adds or changes a Tailwind class, or a new page, needs the stylesheet rebuilt and committed with it. The build needs the Node.js version in `webapp/deploy/.node-version`; `npm ci` refuses any other, so that the stylesheet rebuilds byte for byte.

```sh
cd webapp/deploy
npm ci                      # pinned tools from package-lock.json; install scripts are disabled
node build-assets.mjs       # writes public/css/site.<hash>.css, points every page at it, copies GSAP
bash test-third-party-assets.sh --rebuild
bash test-third-party-assets-mutations.sh   # when changing the checks themselves
```

GSAP is not open source and is not committed (see `THIRD-PARTY-NOTICES.md`). `node build-assets.mjs` copies it from the npm package, or `bash webapp/deploy/fetch-vendored.sh` downloads it without Node.js. The pages load their assets from the site root (`/public/...`), so preview them through a local web server, not as files: `python3 -m http.server --directory webapp`.

The pages name the app version only as `{{BERRYDB_VERSION}}`; `webapp/deploy/deploy.sh` fills in the released version at deploy, so a local preview shows the placeholder. Use the placeholder for a new version label too: `webapp/deploy/test-deploy-version.sh` fails on a literal `v<x.y.z>` or `softwareVersion` in a committed page.

`webapp/deploy/build-fonts.py` rebuilds the self-hosted fonts with the Python version in `webapp/deploy/.python-version`; its header explains how. `webapp/deploy/third-party-assets.tsv` records the source and sha256 of every third-party file the site serves.

### Dependencies and third-party notices

The app ships `THIRD-PARTY-NOTICES.md` and the license text of every component. They are generated. After a change of a Swift package, including a Dependabot pull request, run one command and commit what it changes:

```sh
make notices
```

It resolves the packages, reads the license, notice and copyright lines of each pinned version, and writes the notices. CI fails until that is done. It needs the Swift toolchain of Xcode 26 or later, because older ones rewrite `Package.resolved`.

The command stops, and writes nothing, when a person has to read something first: a license text nobody has read before, a new copyright holder or a link to another project's code in a package's sources, or a package from a new repository. The message names the file and the entry to change in `deploy/third-party/manifest.json`. Never enter a license that the files do not state.

After `scripts/vendor-mermaid.py`, run `python3 -I scripts/third-party/generate-notices.py --update-mermaid`. For the embedded libraries, see "Third-party notices" in [`deploy/README.md`](deploy/README.md). The header of [`scripts/third-party/generate-notices.py`](scripts/third-party/generate-notices.py) explains every mode.

### Git & Pull Request Workflow

1. Create a descriptive feature branch from `main`:
   ```sh
   git checkout -b feat/support-new-engine
   # or
   git checkout -b fix/grid-scrolling-glitch
   ```
2. Make your changes and ensure all tests pass:
   ```sh
   make test
   ```
3. Commit using conventional commit format:
   - `feat: ...` for new features
   - `fix: ...` for bug fixes
   - `perf: ...` for performance improvements
   - `docs: ...` for documentation changes
   - `test: ...` for test additions
4. Push your branch to GitHub and open a Pull Request against `main`.
5. Clearly describe the problem, the solution, and attach screenshots or videos for UI changes.

---

## License

By contributing to BerryDB, you agree that your contributions will be licensed under the [Apache License 2.0](LICENSE).
