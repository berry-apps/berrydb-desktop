# BerryDB — Release & Distribution

Guide for signing, notarizing, and releasing BerryDB with automated updates via Sparkle.
All secrets reside in `deploy/.env` (gitignored) — see `deploy/.env.example`. **NEVER commit real credentials.**

## 1. One-Time Setup: Sparkle Update Keys (EdDSA)

```sh
# Generate key pair from a Sparkle checkout or Sparkle release:
./bin/generate_keys            # Saves private key into Keychain, prints public key
```

- Public key -> Set `SU_PUBLIC_ED_KEY` in `deploy/.env` (embedded into `Info.plist`).
- Private key resides in Keychain, used by `sign_update` during release packaging and to sign the appcast. On GitHub Actions it is the secret `SPARKLE_PRIVATE_ED_KEY`.
- `scripts/sign-update.sh` runs `.build/artifacts/sparkle/Sparkle/bin/sign_update`, the binary SwiftPM unpacks from the pinned Sparkle release. Set `SPARKLE_BIN` to use another one. It never searches `.build`: the same artifact also holds `old_dsa_scripts/sign_update`, a DSA script that takes other arguments.

## 2. In-App Updater (Sparkle Framework)

Sparkle is a dependency of every build except the App Store variant: the
`.package(...)` entry and the `BerryApp` target's `Sparkle` product in
`Package.swift` are active unless `BERRYDB_APP_STORE=1`, so
`#if canImport(Sparkle)` in `App/Sources/AppUpdater.swift` compiles the real
`SparkleUpdater` for `swift build`/`swift test`/`swift run`, not only a
packaged release. `scripts/check-size.sh`'s
runtime-dependency guard already allowlists `Sparkle.framework` as a
permanent embedded exception (see the comment next to its `FOREIGN` check),
so there is nothing to opt into or add here.

The App Store variant has no updater. Build it into its own scratch path,
because flipping the variable inside an existing `.build` left `BerryApp`
linked against Sparkle:

```sh
export BERRYDB_APP_STORE=1 BERRYDB_BUILD_DIR=.build-app-store
scripts/check-resolved-pins.sh --scratch-path "$BERRYDB_BUILD_DIR" --allow-removed sparkle
swift build -c debug --scratch-path "$BERRYDB_BUILD_DIR"
sh scripts/make_app.sh debug
sh scripts/check-app-store-bundle.sh dist/BerryDB.app
```

`scripts/check-resolved-pins.sh` resolves the packages and fails unless every
pin stays as committed in `Package.resolved`; here it allows only the Sparkle
pin to go. An App Store build rewrites `Package.resolved` without that pin; do
not commit that change, run `git checkout Package.resolved` afterwards.

`make_app.sh` refuses a set `SU_PUBLIC_ED_KEY` in this mode and runs
`check-app-store-bundle.sh` on the finished bundle. That check fails on an embedded `Sparkle.framework`, any `SU*`
Info.plist key, a binary linking Sparkle, or a missing
`LSApplicationCategoryType`.

`scripts/make_app.sh` copies any `.framework` produced by the build into
`Contents/Frameworks/` when it assembles the `.app`. For a release build,
`deploy/release.sh` embeds `Sparkle.framework` from the release build
directory, and `sign_app` in `deploy/sign.sh` signs the whole bundle from the
inside out: the dylibs in `Contents/Frameworks`, the other executables in
`Contents/Helpers`, Sparkle's XPC services, `Autoupdate`, `Updater.app` and
the framework, then the `berrydb-mcp` helper with its own identifier and
entitlements, and the app last. `verify_app` then fails the release unless
every Mach-O in the bundle carries `APPLE_TEAM_ID`, the hardened runtime and a
secure timestamp. To repeat the signing by hand, source `deploy/sign.sh` from
the repository root and run
`sign_app dist/BerryDB.app "$SIGNING_IDENTITY"` and
`verify_app dist/BerryDB.app "$APPLE_TEAM_ID"`.

Whether `SparkleUpdater` is actually used at runtime is a separate check in
`makeUpdater()` (`App/Sources/AppUpdater.swift`): it only returns
`SparkleUpdater` for a real `.app` bundle whose `Info.plist` carries a
non-empty `SUFeedURL` — `scripts/make_app.sh` only writes that key when
`SU_PUBLIC_ED_KEY` is set (a real release build). Everything else, including
a plain `swift run` or a dev build packaged by `scripts/run.sh`, gets
`NoopUpdater` and the *Check for Updates…* menu item is a no-op, even though
the real Sparkle class is compiled in either way.

## 3. Release Process

Push a tag. Everything else is automatic.

```sh
git tag v1.1.0
git push --tags
```

`.github/workflows/release.yml` then builds, signs, notarizes, checks the app size, publishes the DMG and appcast to R2, creates a GitHub Release and updates the website's version. Credentials come from GitHub Secrets, not from `deploy/.env`. A separate workflow then announces a tag-pushed release on Telegram and a Facebook Page once a reviewer approves (see section 8).

To rehearse without publishing, run the workflow manually from the Actions tab with `dry_run` enabled: it builds, signs and notarizes, runs the same prepare step a release runs (it reads the published `releases.json` and the old DMGs over HTTPS from `DOWNLOAD_BASE_URL` and builds the deltas, with no credential), signs and verifies the deltas and the appcast in the same signing step a release uses, then stops before R2 and before creating the Release, and attaches the DMG as a workflow artifact. The signed feed and deltas stay on the runner. A dry run is therefore also the check that the published history can be read and that the key and `sign_update` work before a real release. It does not cover the publish step: the check that the history prepare read is the one in R2 needs the R2 credentials, so a real release runs it first.

### Both builds from one tag

A `v*` tag starts two workflows on the same commit:

| Workflow | Produces | Secrets and variables |
| :--- | :--- | :--- |
| `release.yml` | The Developer ID DMG, notarized, on R2 with the appcast and a GitHub Release | `MACOS_CERT_P12_BASE64`, `MACOS_CERT_PASSWORD`, `KEYCHAIN_PASSWORD`, `SIGNING_IDENTITY`, `MACOS_PROVISION_PROFILE_BASE64`, `APPLE_TEAM_ID`, `APPLE_ID`, `APP_SPEC_PASSWORD`, `SPARKLE_PRIVATE_ED_KEY`, the R2 and Cloudflare secrets; variables `SU_PUBLIC_ED_KEY`, `SU_FEED_URL`, `BERRYDB_BACKEND_URL`, `BERRYDB_LICENSE_PUBLIC_KEY`, `R2_BUCKET`, `DOWNLOAD_BASE_URL` |
| `app-store.yml` | The Mac App Store package, validated by App Store Connect and uploaded to TestFlight | `MACOS_APPSTORE_DISTRIBUTION_P12_BASE64`, `MACOS_APPSTORE_DISTRIBUTION_P12_PASSWORD`, `MACOS_APPSTORE_INSTALLER_P12_BASE64`, `MACOS_APPSTORE_INSTALLER_P12_PASSWORD`, `MACOS_APPSTORE_PROFILE_BASE64`, `KEYCHAIN_PASSWORD`, `APPLE_TEAM_ID`, `APPLE_ID`, `APP_SPEC_PASSWORD`; variables `BERRYDB_BACKEND_URL`, `BERRYDB_LICENSE_PUBLIC_KEY` |

`app-store.yml` runs `deploy/app-store.sh <version> <build>`, which:

1. builds the App Store variant (`BERRYDB_APP_STORE=1`, no Sparkle) with `swift build -c release` into `.build-app-store`, after `scripts/check-resolved-pins.sh` confirms that resolving keeps every committed pin but Sparkle's and after stamping the helper's version as `release.sh` does. The script takes no build configuration: a debug build lets the app's MCP relay admit any local process;
2. packages it with `scripts/make_app.sh release`, checks that the helper embeds the version, writes the build toolchain keys Xcode puts in an app's Info.plist (`DTXcode`, `DTXcodeBuild`, `DTSDKName`, `DTSDKBuild`, `DTPlatformName`, `DTPlatformVersion`, `DTPlatformBuild`, `DTCompiler`, `BuildMachineOSBuild`) from `xcodebuild -version`, `xcrun --sdk macosx` and `sw_vers` of the build machine, which App Store Connect validation reads and `make_app.sh` does not write, and runs `scripts/check-app-store-bundle.sh`;
3. embeds the Mac App Store profile (`BERRYDB_APPSTORE_PROFILE`), signs with the Apple Distribution identity (`sign_app`), and runs `verify_app` and `verify_profile`, which for this build requires a Mac App Store distribution profile;
4. runs `scripts/check-size.sh` on the signed bundle;
5. wraps the app with `productbuild` and the Mac installer identity into `dist/BerryDB-<version>.pkg`, and checks its signature with `pkgutil`;
6. validates the package with `xcrun altool --validate-app`, and uploads it with `xcrun altool --upload-package` only when `BERRYDB_UPLOAD=1`. The password reaches `altool` as `-p @env:APP_SPEC_PASSWORD`, never as an argument.

The version and the build number must each be one to three period-separated integers, as App Store Connect requires, so a tag such as `v1.2.0-rc1` fails before the build. The workflow sets the build number (`CFBundleVersion`) to `run_number * 100 + run_attempt`: App Store Connect refuses a build number it has already received, and this one grows with every run and every rerun. A tag push uploads. A manual run, from any branch, takes a `version`, builds, signs, packages and validates; when it does not upload, it attaches the `.pkg` as an artifact kept for 3 days. With `testflight` set, a manual run on `main` also uploads the build to TestFlight, without publishing the DMG; on any other branch that input fails the run before it builds. This puts a build in testers' hands before the tag that publishes the DMG. A later tag of the same version uploads again with a larger build number. Tag pushes and manual runs use separate concurrency groups, and each manual TestFlight upload from `main` runs in a group of its own, so no other run cancels an upload waiting in the queue.

A TestFlight upload starts from a `v*` tag push, or from a manual run on `main` with `testflight` set. Limit tag creation to maintainers with a tag ruleset (Settings, Rules); running a workflow already needs write access to the repository. The check for `main` lives in the workflow file, so it prevents mistakes, not a determined writer: anyone who can push a branch can edit the workflow on it. Putting the job in a GitHub environment whose deployment branches are `main` and `v*` tags, with the signing secrets stored on that environment, would enforce it. Neither is a setting this workflow changes.

The workflow looks up the two identity names in the imported keychain by certificate type, so they follow the certificates in the secrets. The Info.plist does not set `ITSAppUsesNonExemptEncryption`; the export compliance questions are answered in App Store Connect for the first build. Review submission stays a manual step in App Store Connect. No workflow learns when App Review releases a build, so the website does not either: once a build is out, run **Deploy BerryDB WebApp** by hand with `app_store_version` set to its version. The site's `version.json` then carries it as `appStoreVersion`, next to `version` for the DMG, and every later deploy keeps it until the next such run.

Running `deploy/app-store.sh` by hand needs the identities in the login keychain and the variables above in the environment. It does not read `deploy/.env`, which holds the Sparkle key it refuses. It checks the pins with `scripts/check-resolved-pins.sh` before building. The build rewrites `Package.resolved` without the Sparkle pin; run `git checkout Package.resolved` afterwards. Its tests run with `deploy/test-app-store.sh` and stub every build and Apple tool.

**Fallback — releasing by hand.** Still supported and unchanged, for when Actions is unavailable:

The lock needs Python 3.11 or later: python-dateutil 4.0.0 declares `Requires-Python >=3.11`, and boto3, botocore, s3transfer and urllib3 at their locked versions declare `>=3.10`. The `/usr/bin/python3` that Xcode and its Command Line Tools provide was 3.9.6 when this was checked, and on it pip finds no matching distribution for `boto3==1.45.5`; check `python3 --version`, and use Homebrew's `python3` when it is older.

```sh
# One-time. A venv, not a global install: a Homebrew-managed python3 refuses
# the latter under PEP 668.
python3 -m venv .venv-release
.venv-release/bin/pip install --require-hashes --only-binary=:all: -r deploy/requirements.txt

make release 1.1.0
make upload PYTHON=.venv-release/bin/python
```

`make upload` runs only `publish` with that venv. `prepare` and the signing script need only the standard library and run with `python3 -I`, so boto3 is not on the path while the key is in use.

- `deploy/release.sh` produces `dist/BerryDB-<version>.dmg` (drag-and-drop installer for Applications, notarized and stapled) and `deploy/last-release.json`. The inner app is stapled for offline execution. It signs the update through `scripts/sign-update.sh`, which reads the private key from the Keychain locally and from `SPARKLE_PRIVATE_ED_KEY` on a runner.
- `release.sh` requires `BERRYDB_PROVISION_PROFILE`, the path of a Developer ID provisioning profile for `CAJ8TACZKD.dev.berrydb.app` (the workflow decodes the secret `MACOS_PROVISION_PROFILE_BASE64` to a file). `embed_profile` copies it to `Contents/embedded.provisionprofile` before signing, and `verify_profile` fails the release, naming the cause, if the profile has expired, belongs to another team or app, or does not allow an entitlement of the app other than the sandbox ones. The profile allows the Keychain access group `CAJ8TACZKD.dev.berrydb`, which moves saved secrets to the data-protection keychain. The workflow then starts the signed app on the runner and fails if it exits within 15 seconds.
- The bundle includes the `berrydb-mcp` helper that coding agents launch: `scripts/make_app.sh` copies it to `Contents/Helpers/berrydb-mcp` (and refuses to package without it). The helper only relays an agent's MCP session to the app over a socket in the application group container, so it links system libraries only and runs in the App Sandbox. `sign_app` signs it with the identifier `dev.berrydb.mcp`, which the app's relay requires of every connecting process, and `deploy/berrydb-mcp.entitlements` (the App Sandbox and the `CAJ8TACZKD.dev.berrydb` group); `verify_app` fails the release unless it carries both. Before building, `release.sh` stamps the release's version into a copy of `MCP/Info.plist` (`scripts/stamp-helper-info-plist.sh`), which the helper embeds and reports to agents, and fails the release unless the packaged helper carries that version; a plain `swift build` embeds the committed file, which has no version, so the helper reports `dev`. The workflow's size check (`scripts/check-size.sh`) fails a bundle whose helper is missing or links anything but system libraries. The bundle also includes `berrydb-ssh-supervisor`, which runs `/usr/bin/ssh` for a tunnel whose route has a server that signs in with an RSA key or shares no algorithm with SwiftNIO SSH, one ssh for each server of the route, and ends them when the app exits. The decrypted key stays in the app, which serves ssh's agent requests itself on sockets the supervisor binds, and no ssh-agent or ssh-add runs. `make_app.sh` refuses to package without the supervisor, and the size check holds it to the same system-libraries-only rule.
- `make upload` publishes in the stages section 3a describes: `upload-release.py prepare`, `scripts/sign-appcast.sh`, `upload-release.py publish`, then `scripts/verify-live-appcast.sh`. It uploads the DMG to Cloudflare R2 with an alias `BerryDB-latest.dmg` for static download links, uploads the signed appcast, and purges the CDN cache. **The release history lives in R2**, not in the tracked `deploy/releases.json` — that file only seeds the very first run, and editing it afterwards changes nothing. `prepare` reads it over HTTPS from `DOWNLOAD_BASE_URL/releases.json`, where clients download releases, with no credential. Only a 404 there counts as no history yet and seeds from the tracked file; any other status or a network error fails `prepare`. `publish` reads `releases.json` from R2 with its credentials and refuses, before the first write, a plan whose history is not that one with the new release merged in, so a stale CDN copy or a wrong base URL cannot shorten the history.
- `prepare` also calls `generate_deltas()`, which reconstructs each of the last `DELTA_WINDOW` (5, matching Sparkle's own `generate_appcast` default) prior `.dmg` releases by downloading them over HTTPS from `DOWNLOAD_BASE_URL` and mounting them (`scripts/extract-app-from-dmg.sh`) and diffs each against the freshly built `dist/BerryDB.app` with Sparkle's `BinaryDelta` tool (`scripts/build-delta.sh`). The signing step signs each delta, and each appears in the newest appcast item as a `sparkle:deltaFrom` enclosure alongside the full-DMG one. `sparkle:deltaFrom` holds the old release's build number, the value its item carries as `sparkle:version`: Sparkle picks a delta by the installed copy's `CFBundleVersion` (`Sparkle/SUAppcastDriver.m` and `Sparkle/SUHost.m` at 2.11.0), which `scripts/make_app.sh` sets to the build number, so a short version such as `1.1.1` there matches no installed copy. A delta that can't be built (old DMG missing or failing to download, a downloaded DMG whose size is not the `length` the history records, `BinaryDelta` unavailable or failing) is logged and skipped, since the full-DMG item is what every client without a matching delta falls back to. A delta that was built but cannot be signed fails the signing step: that means the key or `sign_update` is broken, and skipping such deltas is how every release from 1.1.1 on shipped without any, because the signing step had no key and the failure was only a log line.

### Debug symbols

A crash report names a place in the app as an offset and the UUID of the build. The shipped binary turns that into the name of a function; the file and the line are in the debug symbols (dSYM), which can be made only while the object files of that build exist. `release.sh` and `app-store.sh` therefore collect them right after `swift build` with `deploy/symbols.sh`, compare their UUID with the signed app, and stop when there are none or they belong to another build. The zip lies beside the bundle, `dist/BerryDB-<version>-<build>-direct.dSYM.zip` or `…-app-store.dSYM.zip`, and is in neither the DMG nor the `.pkg`.

Both workflows keep it as an artifact, `berrydb-symbols-direct-…` and `berrydb-symbols-app-store-…`: 90 days for a build that is published or uploaded, the longest GitHub allows for a public repository, and 3 days for a dry run. A build is in use for longer than that, so download the artifacts of each release and keep them (`gh run download <run id> --pattern 'berrydb-symbols-*'`).

To resolve a line of a report, take the zip whose UUID the report lists under "Binaries" for BerryDB (`dwarfdump --uuid <dSYM>`), then:

```bash
atos -arch arm64 -offset -o <dSYM>/Contents/Resources/DWARF/BerryApp 0x<offset>
```

The app is an arm64 binary, also when the report gives `arm64e` as the processor of the Mac.

### 3a. Signed appcast

The appcast is signed with the same EdDSA key as the DMGs: `sign_update` appends a `sparkle-signatures` comment holding the signature and the signed length to `appcast.xml`, and adds a comment at the top saying the file was signed. The app does not require the signature yet. `SURequireSignedFeed` is deliberately not set, so a feed without a valid signature is still accepted; the signature is produced, checked before upload, checked again live and checked every day, so that turning the requirement on later is a change to `Info.plist` only, made once signed feeds have been published for a while.

`release.yml` publishes in separate steps of one job, so that the Sparkle private key never shares a step's environment with the R2 or Cloudflare credentials, and so that no Python package is installed until both steps that hold the key have run: pip-installed code therefore cannot have changed the scripts, `upload-release.py` or `sign_update` before the signing step runs them. The steps run on the same runner, so this does not isolate the key from code that ran earlier in the job, such as the Homebrew formulas and the Swift packages the build compiles and tests.

| Step | Secrets | Does |
| :--- | :--- | :--- |
| Build, sign, notarize and package | `SPARKLE_PRIVATE_ED_KEY` among the signing secrets | First runs `scripts/sparkle-feed-signature.swift check-key`, which derives the public key from the private key (read from stdin) with CryptoKit and fails unless it is `SU_PUBLIC_ED_KEY`; then `release.sh` signs the DMG. |
| Prepare | none | `python3 -I`, standard library only. Reads the history and the old DMGs over HTTPS from `DOWNLOAD_BASE_URL`, following a redirect only to another `https://` URL, builds deltas, writes `dist/appcast/plan.json`. Runs on dry runs too. |
| Sign the deltas and the appcast | `SPARKLE_PRIVATE_ED_KEY` only | `scripts/sign-appcast.sh`: signs each delta (`sign_update -p`, key on stdin), checks each signature with `SU_PUBLIC_ED_KEY`, renders `appcast.xml` with the standard-library `upload-release.py render` under `python3 -I`, signs it (`sign_update` without `-p`, key on stdin) and verifies it. On any failure no `appcast.xml` is left. Runs on dry runs too. |
| Install the upload dependencies | none | Creates a venv and installs the hash-locked `deploy/requirements.txt` (boto3), wheels only. Runs after the signing step. |
| Publish to R2 | R2 and Cloudflare, no key | `upload-release.py publish`: refuses a feed that does not verify with `SU_PUBLIC_ED_KEY` or that lacks an `edSignature` on any enclosure, and a plan whose history is not `releases.json` in R2 with this release merged in, before the first write. Then uploads the DMG, its alias, the FreeTDS source, the deltas and `releases.json`, copies the live `appcast.xml` to `appcast.prev.xml` when it differs from the new one and does not list this release's DMG yet (on a rerun it already does, and copying it would overwrite the feed that was live before the release), and uploads the bytes of the signed file last. Purges the feed, the DMG, its alias and `releases.json` from the CDN cache. |
| Verify the live appcast | none | `scripts/verify-live-appcast.sh` waits until `SU_FEED_URL` serves exactly the signed file, then verifies it again. A failure here does not stop the next step, creating the GitHub Release; the last step of the job then fails it. |

Every check uses `scripts/sparkle-feed-signature.swift` with the public key alone. `sign_update --verify` cannot stand in for it: it loads the private key and checks against the public key derived from that, so it never compares with the key the app embeds. `.github/workflows/appcast-watch.yml` runs the same verification on the live feed every day, with the repository variable `SU_PUBLIC_ED_KEY` and no secret, and fails when the signature does not verify or an enclosure has no `edSignature`. It fails until the first feed signed this way is live.

A failure before the publish step leaves R2 as it was; rerun the job. A failure inside it can leave new files on R2 that no feed points to yet, since `appcast.xml` goes up last; rerunning the job builds and uploads them again, the feed that goes up last matches the new files, and the existing `appcast.prev.xml` is kept.

A failure of the live check comes after the DMG and the feed are live and after the GitHub Release is created; the failed job holds back the website update. Do not rerun the job then: it rebuilds and re-notarizes, overwrites `BerryDB-<version>.dmg` on R2 with new bytes while the live feed still carries the old `edSignature` until the new feed is up, and `gh release create` fails on the existing release. Find out why the check failed instead: run **Appcast Watch** by hand (`workflow_dispatch`), or `SU_PUBLIC_ED_KEY=… scripts/verify-live-appcast.sh "$SU_FEED_URL"` locally. A CDN that was slow to purge passes on a later try. A feed that does not verify is fixed with the re-sign runbook below. Once the live feed verifies, run **Deploy BerryDB WebApp** by hand with `force_version` set to the release's version, and run **Announce Release** by hand (section 8), since the Release run stays failed and does not start the announcement.

**Runbook.**

- **Never edit `appcast.xml` on R2 by hand.** Any byte changed after signing invalidates the signature, and `appcast-watch.yml` fails the next day. Every change goes through re-signing.
- **Re-sign, upload, purge.** To change the feed (for example to remove a broken release from `releases.json` in R2), check out the release's tag, put its DMG at the path in `deploy/last-release.json`, and run `make upload`: `prepare` rebuilds the plan from the published history (after an edit to `releases.json` in R2, purge `releases.json` in Cloudflare first, or `publish` refuses the plan because a cached copy differs from R2), the signing step signs with the Keychain key, `publish` refuses an unverified feed, uploads and purges the CDN cache, and the last stage checks the live feed. Or rerun the release workflow's failed job when it failed before the live check (see above).
- **Restore the previous feed.** `appcast.prev.xml` is the feed that was live before the last publish, byte for byte. After the first release published by this pipeline it is the last feed from before feed signing, which has no signature; restoring that one is still a working rollback, since the app does not require a signed feed yet, but the verification at the end of this step and the daily `appcast-watch.yml` fail until a signed feed is live again. From the second release on it is a signed feed. Copy it over `appcast.xml` in the bucket unchanged (a server-side copy, for example `aws s3 cp s3://$R2_BUCKET/appcast.prev.xml s3://$R2_BUCKET/appcast.xml --endpoint-url https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com --metadata-directive REPLACE --content-type application/xml --cache-control max-age=300`; without `--metadata-directive REPLACE` an S3-to-S3 copy keeps the source's metadata and ignores the other two), purge `appcast.xml` in Cloudflare, then run `SU_PUBLIC_ED_KEY=… scripts/verify-live-appcast.sh "$SU_FEED_URL"` (expected to fail for the unsigned copy described above). The history in `releases.json` still lists the newer release; remove it there as well, or the next publish brings it back.
- **Rotate the EdDSA key.** The pipeline holds one key pair (`SPARKLE_PRIVATE_ED_KEY` and `SU_PUBLIC_ED_KEY`), so the release that changes the key is published by hand, with the same Developer ID as every release before it. Its `Info.plist` carries the new public key and its DMG is signed with the new key: build it with `make release` with the new key in the Keychain and `SU_PUBLIC_ED_KEY` set to the new public key. The feed is signed with the old key, which installed copies still hold: run `make upload` with the old key in the Keychain and `SU_PUBLIC_ED_KEY` set to the old public key, so the signing step and every check use the old pair, and the deltas it signs carry the old key too, which is the one installed copies check a delta with. An installed copy accepts the new-key DMG through Sparkle's fallback for key rotation, which, when the EdDSA check fails, accepts a DMG whose Developer ID team matches the installed app's (`Autoupdate/AppInstaller.m` and `Sparkle/SUUpdateValidator.m` at 2.11.0). Then set the secret and the variable to the new pair; from the next release on everything is signed with it, and `appcast-watch.yml` reads the new variable.

## 4. Pre-Release Security Checklist

- [ ] **Verify License Public Key**: Set `LicenseManager.devPublicKeyBase64` (`Packages/BerryLicense/Sources/LicenseManager.swift`) to the production backend's public key.
- [ ] **Production Backend HTTPS**: Ensure production backend uses HTTPS (`BERRYDB_BACKEND_URL=https://...`) — client rejects non-loopback `http://`.
- [ ] **Database TLS**: Encourage users to use certificate validation for production database connections.

## 5. Required Environment Variables (`deploy/.env`)

| Category | Variables | Description |
| :--- | :--- | :--- |
| **Apple Signing & Notarization** | `APPLE_ID`, `APP_SPEC_PASSWORD`, `SIGNING_IDENTITY`, `APPLE_TEAM_ID` | Developer ID cert and notarization credentials |
| **Sparkle Updates** | `SU_PUBLIC_ED_KEY`, `SU_FEED_URL`, `SPARKLE_BIN` | Public EdDSA verification key and feed URL (`make upload` verifies the signed feed with them); `SPARKLE_BIN` overrides the `sign_update` path |
| **Cloudflare R2** | `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET` | S3-compatible credentials and release bucket |
| **CDN Cache Purge** | `CF_ZONE_ID`, `CF_API_TOKEN` | Purges Cloudflare cache upon upload |
| **Download URL** | `DOWNLOAD_BASE_URL` | Base URL for generated download links |

## 6. App Icon

Place `deploy/icon-1024.png` (1024x1024) in the deploy directory. `scripts/make_app.sh` renders `AppIcon.icns` using `sips` and `iconutil` and bundles it into the app.

## 7. Notes

- BerryDB runs in the App Sandbox with the Hardened Runtime. `deploy/BerryDB.entitlements` (Developer ID) and `deploy/BerryDB-AppStore.entitlements` (Mac App Store, the same set without the Sparkle installer exception) explain each entitlement; `sign_app` picks the store file when `BERRYDB_APP_STORE=1`. `psql`, `pg_restore`, `berrydb-ssh-supervisor` and any other tool in `Contents/Helpers` except `berrydb-mcp` are signed with `deploy/pg-tool.entitlements` (the App Sandbox and `inherit`, nothing else), and `verify_entitlements` fails the release unless the app, the helper and every tool carry exactly their set.
- `scripts/make_app.sh` copies `deploy/container-migration.plist` into `Contents/Resources`. On the first launch of a sandboxed build, macOS moves `~/Library/Application Support/BerryDB` into the app's container, where the app's own data migration then copies it into the application group container. After that move an older, unsandboxed version opened after a downgrade no longer finds that folder.
- A sandboxed build must be checked by hand before it ships: see `deploy/SANDBOX-CHECKLIST.md`.
- Appcast and release manifest (`releases.json`) are generated automatically during the release pipeline. Builds that carry `SUPublicEDKey` also set `SUVerifyUpdateBeforeExtraction`, so Sparkle checks a download's EdDSA signature before extracting it (`scripts/make_app.sh` says why; `scripts/test-make-app-sparkle-keys.sh` checks it).

## 8. Release Announcements

When a tag-pushed Release run succeeds, `.github/workflows/announce-release.yml` posts the release to a Telegram channel and to a Facebook Page, once a person approves. X is posted by hand. Facebook Groups and personal profiles are posted by hand too; the workflow posts only to a Page.

Two cases are not announced automatically; announce them by running **Announce Release** by hand (below):

- A release started with *Run workflow* on the Release workflow, a dry run included.
- A tag-pushed Release run that fails after it has published the release, for example in the website step or in the live appcast check. Re-running the failed job also starts the announcement when the run then succeeds (GitHub documents only the `requested` activity type as not occurring on a re-run), or run **Announce Release** yourself. After a failed live appcast check, do not re-run the job (section 3a says why); run **Announce Release** yourself.

### What is posted, and when

The announcement is its own workflow, triggered by the Release run completing (`workflow_run`), for three reasons:

- `release.yml` creates the GitHub Release with the workflow's `GITHUB_TOKEN`, and events caused by `GITHUB_TOKEN` do not start new workflow runs, so an `on: release` workflow would never fire ([GitHub docs](https://docs.github.com/en/actions/using-workflows/triggering-a-workflow#triggering-a-workflow-from-a-workflow)).
- The wait for approval belongs to the announcement's own run. Inside `release.yml` it would keep that run unfinished, and GitHub's concurrency rules allow one run in progress per group: the next release run would be pending behind it, and a newly queued run cancels the one already pending ([GitHub docs](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)).
- A failed announcement fails only its own run. The Release run and the release it published stay green.

On `workflow_run` the announcement runs only for a Release run that:

- succeeded;
- was started by a tag push (`event` is `push`), and whose `head_branch`, which is then the tag, starts with `v`;
- ran the file `.github/workflows/release.yml`. `workflow_run` selects a workflow by its name, not its file, so the file's `path` is checked too. The REST run objects of releases v1.0.8 and v1.0.6 and of a dispatched run all carry that path (`gh api repos/<owner>/<repo>/actions/runs/<id>`); it has not been seen in a live `workflow_run` event payload yet.

Other Release runs start an Announce Release run whose jobs are skipped. GitHub runs a `workflow_run` workflow from the default branch and only triggers it when the workflow file is on the default branch ([GitHub docs](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflow_run)), so a change to this workflow takes effect once merged.

The workflow has two jobs:

1. `preview` renders the exact message for each channel into the run's job summary. It posts nothing and receives no channel secret.
2. `post` is bound to the `release-announcement` environment, so it waits for a reviewer before it starts. The reviewer reads the preview's summary, then approves or rejects. The release notes are read again when `post` runs, so editing the Release before approving changes what is posted.

The messages:

- **Telegram**: the release name, the release notes as plain text (headings without `#`, list items as bullets, bold markers removed, links kept), and the release page URL last. Telegram limits a message to 4096 characters ([Bot API](https://core.telegram.org/bots/api#sendmessage)), so a long body is shortened with an ellipsis and the URL is never cut. No `parse_mode` is sent, so release text cannot trip Telegram's Markdown parser. The link preview card is set to the release page with `link_preview_options` ([Bot API](https://core.telegram.org/bots/api#linkpreviewoptions)); without it Telegram previews the first URL in the text.
- **Facebook Page**: the same name and notes as the post text, with the release page attached as the post's link.

GitHub's generated release notes lose their bookkeeping first: the ` by @author in <pull request URL>` ending of each entry, which keeps its title; the `## New Contributors` section (its `* @author made their first contribution in <pull request URL>` bullets and, once nothing is left under it, the heading); and the `**Full Changelog**: ...` line. Only this repository's own URLs match, and hand-written text is left alone, including a section of that name that has other content.

### Announcing by hand, and retrying one channel

Run **Announce Release** from the Actions tab, on `main`, with:

- `tag`: the release tag, for example `v1.0.8`;
- `channels`: `telegram,facebook` (the default), or one of them. The same selection is the script's `--only` option.

If one channel failed, start a new manual run naming only that channel, for example `facebook`, rather than using *Re-run failed jobs*, which posts to every configured channel again, including one that already succeeded. A named channel without a complete pair of secrets posts nothing; the log says so only when none of the named channels is configured. Runs for the same tag share one concurrency group: a manual run started while another run for that tag waits for approval stays pending behind it, and a third run for that tag cancels the pending one. A manual run from another branch still renders the preview, but its `post` job is expected to be refused by the environment's branch rule (setup step 3).

### One-time setup

Do these in this order. The order matters because GitHub creates an environment that a workflow references but that does not exist, with no protection rules and no secrets, and anyone who can edit workflows can cause that; only repository admins can configure it afterwards ([GitHub docs](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments)). An unprotected `post` job starts without waiting for anyone.

1. **Create the environment** `release-announcement` (Settings, Environments, New environment) before the workflow is merged. The name must match exactly.
2. **Add required reviewers** to it. The release owner is the reviewer.
3. **Limit deployment branches and tags** to *Selected branches and tags*, with one rule: the branch `main`. This is required, not optional. The workflow file can be edited on any branch, and a collaborator with write access could dispatch the edited copy from there; if that copy keeps `environment: release-announcement`, its `post` job gets the secrets as soon as someone approves that run. The branch rule makes the environment refuse runs from any other branch. A `workflow_run` job runs on the default branch (GitHub's event table lists the default branch as its `GITHUB_REF`), so the rule is expected to admit it. That GitHub evaluates the rule against the default branch for `workflow_run` runs is not verified; the first real release confirms it, and a refused `post` job says so in the run and posts nothing.
4. **Only then add the four secrets**, under *Environment secrets* of that environment.
5. **Never create repository or organization secrets with these names.** GitHub resolves a secret name across organization, repository and environment, and the lowest level takes precedence ([GitHub docs](https://docs.github.com/en/actions/reference/security/secrets)); a workflow in the repository can access its repository secrets, with no environment and no approval involved. A repository or organization secret with one of these names would therefore sit outside the approval gate.

| Secret | Value |
| :--- | :--- |
| `TELEGRAM_BOT_TOKEN` | The bot's token |
| `TELEGRAM_CHAT_ID` | The channel as `@channelusername`, or its numeric id |
| `FACEBOOK_PAGE_ID` | The Page's id |
| `FACEBOOK_PAGE_ACCESS_TOKEN` | A Page access token, see below |

A channel is posted to only when both of its secrets are set. Setting one without the other fails the run before anything is posted; setting neither skips that channel, so the two channels can be enabled independently.

What follows from the order: a run before step 4 finds no secrets and posts nothing, and a run after step 4 waits for a reviewer. GitHub releases an environment's secrets only to a job that uses the environment, and only after its protection rules pass.

### Telegram

1. Message [@BotFather](https://t.me/BotFather) to create a bot and receive its token ([Telegram docs](https://core.telegram.org/bots)). Anyone holding the token controls the bot, so it goes only into the environment secret.
2. Add the bot to the channel as an administrator that is allowed to post messages (`can_post_messages` in the [Bot API](https://core.telegram.org/bots/api#chatmemberadministrator)).
3. Set `TELEGRAM_CHAT_ID` to `@channelusername` for a public channel. For a private channel use its numeric id, which appears as `chat.id` in the bot's `channel_post` updates ([`getUpdates`](https://core.telegram.org/bots/api#getupdates)) after something is posted in the channel.

### Facebook Page

None of this has been tested against a real Page or app. The statements about Meta's behavior are quoted from its documentation.

1. Create an app on [Meta for Developers](https://developers.facebook.com/). New apps start in Development mode, where the app can only request permissions from role users. Add the person who manages the Page as a role user ([App modes](https://developers.facebook.com/docs/development/build-and-test/app-modes)).
2. As a person who can manage the Page and has a role on the app, authorize the app through Facebook Login with the `pages_manage_posts` permission, plus the others Meta lists for publishing ([Pages API: posts](https://developers.facebook.com/docs/pages-api/posts)).
3. Exchange that short-lived user token for a long-lived one, then request the Page's token with `GET /{user-id}/accounts` ([long-lived tokens](https://developers.facebook.com/docs/facebook-login/guides/access-tokens/get-long-lived)). Meta documents that a Page access token obtained from a long-lived user token has no expiration date, and that it can still be invalidated under certain conditions. When posting starts failing with an OAuth error, generate a new token and replace the secret.
4. Set `FACEBOOK_PAGE_ID` to the Page's id and `FACEBOOK_PAGE_ACCESS_TOKEN` to the Page token. The Graph API version is the `GRAPH_API_VERSION` constant in `deploy/announce-release.py`.
5. **Switch the app to Live mode once the token works.** Meta's App modes page states that data generated while an app is in Development mode, such as test posts, can only be seen by role users. A post made while the app is in Development mode can therefore report success while the public sees nothing. The same page says that this data becomes visible to non-role users once the app is switched to Live mode, and that app administrators switch modes with the app mode toggle in the App Dashboard toolbar.
   What Meta documents for Live mode: an app in Live mode can request permissions from anyone, but only permissions approved through App Review; only features approved through App Review are active for app users; and an app should be switched to Live mode only after app development and App Review are complete. For consumer apps the page also separates permissions with Advanced Access, which can be requested from anyone, from those with Standard Access, which can only be requested from role users. Which of these applies to `pages_manage_posts` for this app, and whether App Review is needed here, is not something this document can state; check Meta's documentation for the permission.
6. **Confirm it is public.** After the first announcement, open the post on the Page in a browser where you are logged out of Facebook, such as a private window. If the post is not visible there, it is not public, whatever the workflow reported.

The script's tests run with `python3 -m unittest deploy/test_announce_release.py` and never touch the network. To see what the next announcement would look like without posting anything: `GH_TOKEN=$(gh auth token) GITHUB_REPOSITORY=berry-apps/berrydb-desktop python3 deploy/announce-release.py --tag v1.0.8 --preview`, optionally with `--only telegram` or `--only facebook`.

## 9. Third-Party Sources and Pins

Every third-party input comes from its official upstream. [`deploy/upstreams.json`](upstreams.json) lists each one with its canonical upstream, the owner allowed to supply it and how it is pinned, and `scripts/check-dependency-sources.sh` fails CI when `Package.resolved`, `Package.swift`, a workflow's `uses:` line, `deploy/requirements.in`, its lock `deploy/requirements.txt` or a vendored file names a source the file does not allow, or when the file lists something no longer used. The check runs on every pull request and push to `main` in `.github/workflows/dependency-sources.yml`, which has no path filter, and again at the start of the release and App Store workflows. A fork is allowed only as an exception bound to one package, with the condition that removes it; no package needs one.

- **Swift packages.** CI and both release pipelines run `scripts/check-resolved-pins.sh` before they build or test. It runs `swift package resolve` and fails, printing the diff, when a pin would move away from the `Package.resolved` committed at HEAD, so that file decides every version. It stands in for `--force-resolved-versions`, which on Swift 6.1, the default toolchain of the `macos-15` runner, rejects the committed file because a dependency that only an unused package trait needs counts as added ([swiftlang/swift-package-manager#8852](https://github.com/swiftlang/swift-package-manager/pull/8852), fixed in Swift 6.2); the script's header names the pins Swift 6.1 may add or drop and when to return to the flag. Update `Package.resolved` with `swift package update` (or a Dependabot pull request) and commit it.
- **GitHub Actions.** Pinned by full commit SHA with the release tag in a comment. Dependabot updates both weekly. Each workflow is also parsed as YAML (with Ruby, which macOS and the runners ship), and a `uses` key in any form other than a one-line `- uses:` fails. A local action or reusable workflow that a `uses: ./...` or `uses: $/...` line names is read the same way, wherever it is in the repository. CI, the release and the App Store workflows run the check with `--verify-remote`, which asks each action's upstream with `git ls-remote` which commit the tag in the comment names and fails unless it is the pinned SHA: commits pushed to any repository in a fork network can be reached from the upstream repository ([GitHub: permissions of forks](https://docs.github.com/en/pull-requests/reference/forks#permissions-of-forks)), so the SHA alone does not prove where it came from.
- **Binary targets.** A `.binaryTarget` in `Package.swift` downloads an archive that `Package.resolved` never records. A remote one must match a `binary_targets` entry by URL and checksum; a local one must be a vendored file listed under `native`. There are none today.
- **Libraries from Homebrew.** The release and App Store builds fail when the embedded library is not the pinned release, and print the versions they read: FreeTDS against `deploy/freetds-version.txt` (`scripts/check-size.sh`), OpenSSL, LZ4 and Zstd against `deploy/openssl-version.txt`, `deploy/lz4-version.txt` and `deploy/zstd-version.txt` (`scripts/check-bundled-library-versions.sh`). CI prints them without failing. The log also records each embedded file's SHA-256 and LC_UUID. libssl carries no version string and its dylib version names only the major release, so `scripts/make_app.sh` fails unless libssl and libcrypto are copied from the same OpenSSL directory, and whenever two different files with the same name would be embedded (`scripts/check-embed-source.sh`). When Homebrew moves one, review that release's notes and security advisories, then update the pin. An OpenSSL, LZ4 or Zstd update also needs a line in `deploy/<name>-source.sha256` with the SHA-256 of the new source tarball, checked against the `.sha256` file published with the release and, where the project signs it, against the signature: the source build that `.github/workflows/native-libs-pilot.yml` runs downloads that tarball, and `scripts/test-build-native-libs.sh`, which CI runs, fails while a pinned version has no digest. The comment at the top of each file names the download URL and how the current digest was checked.
- **Embedded libraries.** `scripts/check-bundle-linkage.sh`, which `scripts/check-size.sh` runs, fails the release and App Store builds when `Contents/Frameworks` holds anything but `libsybdb.5.dylib`, `libpq.5.dylib`, the `libssl` and `libcrypto` of the OpenSSL major release pinned in `deploy/openssl-version.txt`, the `liblz4` and `libzstd` of the pinned LZ4 and Zstd major releases and, only when the app links it, `Sparkle.framework`; when any Mach-O in `Contents/MacOS`, `Contents/Helpers` or `Contents/Frameworks` loads a library, or a dylib there carries an install name, outside `/usr/lib`, `/System/Library`, `@rpath` and `@loader_path`, or a path naming `/opt/homebrew` or holding `..`; when a dylib at the top of `Contents/Frameworks` is not named `@rpath/<its file name>`; when code built from C sources has an rpath other than `@loader_path` or `@executable_path`; and when a library or helper built from C sources has a weak import, which a newer SDK than the deployment target introduces and which can crash an older macOS unless the call is guarded. CI runs the same script with `--pull-request` on the App Store bundle it builds for each pull request. That flag splits the gates by cause: when the only embedded `libssl`, `libcrypto`, `liblz4` or `libzstd` file carries another major release than its pin, which follows the runner's Homebrew rather than the pull request, the step prints a warning and passes; everything else above still fails it, including a library missing or embedded in two major releases and a missing pin. The release and App Store builds never pass the flag, so they fail on that mismatch too. Adding, removing or renaming an embedded library updates that list in the same change; moving a pin to another major release updates the expected names by itself.
- **FreeTDS source.** A FreeTDS update also needs a line in `deploy/freetds-source.sha256`: the SHA-256 of `https://www.freetds.org/files/stable/freetds-<version>.tar.bz2`, which must equal the `checksum` that `brew info --json=v2 freetds` reports. `scripts/fetch-freetds-source.sh` refuses the release's source download otherwise, and also when the formula applies a patch (its `patches` or `local_patch_checksums` is not empty), because the tarball alone would then not be the complete source of the shipped library. It prints the formula revision into the release log.
- **Python packages.** `deploy/requirements.in` names what the release upload needs (boto3); `deploy/requirements.txt` locks it and everything it pulls in to one version each, with the SHA-256 of every file PyPI publishes for that version. The release installs it with `pip install --require-hashes --only-binary=:all:`, so pip refuses any other package or file. Every locked package is listed in `deploy/upstreams.json`. Dependabot updates the lock weekly; to regenerate it by hand, install pip-tools in a virtual environment and run `pip-compile --allow-unsafe --generate-hashes --no-emit-index-url --output-file=deploy/requirements.txt --strip-extras deploy/requirements.in` from the repository root, then list any new package in `deploy/upstreams.json`.
- **PostgreSQL client tools.** Built from the source release and SHA-256 in `deploy/postgresql-version.txt` (`scripts/build-pg-tools.sh`).
- **Website files.** The website loads nothing from another origin, so `deploy/upstreams.json` lists none of its files. [`webapp/deploy/third-party-assets.tsv`](../webapp/deploy/third-party-assets.tsv) records the source and SHA-256 of every third-party file it serves, `webapp/deploy/package-lock.json` pins its build tools with their sha512, and `webapp/deploy/requirements-fonts.txt` pins the font tools with the hashes PyPI publishes. `webapp/deploy/test-third-party-assets.sh` fails when a served file differs from its record, when a package in the npm lock resolves from anywhere but registry.npmjs.org, or when a page loads anything from another host. `.github/workflows/webapp-assets.yml` runs it on pull requests that change `webapp/` and before every website deploy, and installs the font tools with `pip install --require-hashes`. The actions in that workflow are pinned and checked like every other workflow's.
- **Vendored files.** sqlite-vec, Mermaid and the OpenSSH `bcrypt_pbkdf.c`, `blowfish.c` and `blf.h` are copied unmodified from an upstream release, and `deploy/upstreams.json` records where each comes from. The SHA-256 of each sqlite-vec file is in `deploy/upstreams.json`. Mermaid's and the OpenSSH files' digests are not repeated there: `scripts/check-dependency-sources.sh` reads them from the record next to the files, which the Swift tests also compare them with: `Packages/BerryUI/Sources/Resources/mermaid-version.txt` for Mermaid, `Packages/BerryTunnel/Sources/CBcryptPBKDF/README.md` for the OpenSSH files. Replace a file only with one from an upstream release, and update its record in the same change. The upstream watch (`scripts/upstream-watch.py`) reads Mermaid's version from the same record and also checks the file against its digest. `scripts/vendor-mermaid.py <version>` replaces Mermaid: it checks the registry's signature over the release, the tarball's integrity value and the release's SLSA provenance (built from `mermaid-js/mermaid`), then writes `mermaid.min.js` and its record; `python3 -I scripts/third-party/generate-notices.py --update-mermaid` then writes `NOTICE-Mermaid.txt` for the new release, from the source maps in the tarball, Mermaid's lockfile at that tag and the npm registry.
- **Third-party notices.** `scripts/third-party/generate-notices.py` writes [`THIRD-PARTY-NOTICES.md`](../THIRD-PARTY-NOTICES.md), `NOTICE-SwiftPackages.txt` and `NOTICE-Mermaid.txt`, from what the packages themselves state and from `deploy/third-party/manifest.json`, which holds what cannot be read from them. After an update of a Swift package, `make notices` is the only command to run. `scripts/make_app.sh` has the same script write `Contents/Resources/Acknowledgements/` of every bundle: the notices, the license texts, and `Acknowledgements.json`, the list of the components of that build. Three checks keep them in step with what ships:
  - `generate-notices.py --check` fails when a package comes from another repository than the manifest says, when a pin, a vendored file or the Mermaid bundle changed without its notices, when a license text is missing, and when a license comment in `mermaid.min.js` names code that is not listed. It uses no network. `.github/workflows/dependency-sources.yml` runs it on every pull request, and `deploy/release.sh` and `deploy/app-store.sh` before they build. With `--checkouts .build/checkouts`, as CI runs it after the pin check, it also reads the packages again.
  - `scripts/check-third-party-notices.sh` reads the written notices on its own: every pin and every `native` entry of `deploy/upstreams.json` has an entry at the pinned version, every text is named, and every C-family source, script, stylesheet, font, image or prebuilt library under `Packages`, `App` or `MCP` is a recorded vendored file or listed in the script as written for BerryDB. With `--checkouts` it compares every `LICENSE` and `NOTICE` file of the pinned packages with the texts.
  - `scripts/check-bundle-notices.sh`, which `scripts/check-size.sh` runs on the release and App Store bundles and CI on the App Store bundle of each pull request, fails a bundle whose `Acknowledgements` folder lacks the notices or a license text, holds another text than the repository's, or whose `Acknowledgements.json` lacks a component of that build or lists one it does not hold.

  The generator does not read the sources of the embedded libraries and tools. Code under another license inside them is listed by hand: the UTF-8 decoder in FreeTDS, the suffix array sorter in Zstandard, four parts of the PostgreSQL client tools and one OpenSSL file. It was found by reading the license headers of the pinned sources and by looking for the symbols of those files in the built `psql`, `pg_restore`, `libpq`, `libzstd`, `libcrypto` and `libsybdb`. When one of those pins moves, `--check` fails until `reviewed` in the manifest names the new release: read the headers again, bring `NOTICE-FreeTDS.txt`, `NOTICE-zstd.txt`, `NOTICE-PostgreSQL.txt` or `NOTICE-OpenSSL-CRYPTOGAMS.txt` up to date, set `reviewed`, and run the script with `--write`. For the Swift packages, the update itself stops at a copyright holder, or a link into another project's code, that was not there before.
