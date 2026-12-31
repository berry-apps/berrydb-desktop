.PHONY: build test test-docker notices run app clean watch bench size release upload dev-sign-setup

build:
	swift build

test:
	swift test

# The whole suite against the Docker test servers (Tests/docker/compose.yml
# and Tests/docker/tls-tunnel/compose.yml): starts them, exports every
# BERRYDB_TEST_* variable, runs the tests, fails when a suite that needs a
# server was skipped, and stops the servers however the run ends. Needs
# Docker with several GB of memory free; see scripts/test-docker.sh.
test-docker:
	scripts/test-docker.sh

# Bring the third-party notices up to date after a change of a Swift package,
# a Dependabot pull request included, then commit what it changes. It stops
# when a license or a source file has to be read by a person first; the header
# of the script explains that, and how to update Mermaid's notices.
notices:
	swift package resolve --package-path "$${BERRYDB_PACKAGE_PATH:-.}"
	python3 -I scripts/third-party/generate-notices.py --update

# Performance benchmarks against the Docker matrix.
# Reports throughput / connect latency / memory; needs the test containers up
# (Tests/docker/compose.yml). Override row count with BENCH_ROWS=..., the
# schema graph scale suite's table count with BENCH_TABLES=..., and the number
# of tables it generates on the Postgres server with BENCH_PG_TABLES=...
# A budget a measurement is known to miss is reported as a known issue.
bench:
	BERRYDB_BENCH=1 \
	BERRYDB_BENCH_ROWS=$${BENCH_ROWS:-200000} \
	BERRYDB_BENCH_TABLES=$${BENCH_TABLES:-20000} \
	BERRYDB_TEST_POSTGRES=$${BERRYDB_TEST_POSTGRES:-127.0.0.1:54329:berry:berrypass:berrydb_test} \
	BERRYDB_TEST_MYSQL=$${BERRYDB_TEST_MYSQL:-127.0.0.1:33069:root:berrypass:berrydb_test} \
	swift test --filter 'Benchmarks|EditorLineNumberSpeedTests' 2>&1 | grep -E 'BENCH |Test .* (passed|failed)|Suite|known issue'

# Build once and (re)launch the app — no file watching. Stops a previous dev
# instance first so you always see the fresh build.
run:
	scripts/run.sh

# Run under LLDB to automatically capture backtrace on any NSTableView reentrancy
run-trace:
	bash scripts/run-trace.sh


# Rebuild + relaunch the app on every source change (build status via
# terminal + macOS notifications). Ctrl-C to stop.
watch:
	scripts/dev-watch.sh

# One-time: stable self-signed identity so Keychain doesn't re-prompt for the
# DB password on every rebuild (a fresh binary hash looks like a new app
# otherwise). Idempotent — safe to run again, a no-op once set up.
dev-sign-setup:
	scripts/dev-sign-setup.sh

app:
	scripts/build-products.sh release
	BERRYDB_KEEP_LOCAL_SYMBOLS=1 scripts/make_app.sh release

# Signed + notarized release zip (needs .env — see deploy/README.md).
# Usage: make release 0.2.0 (VERSION=0.2.0 still works too).
release:
	bash deploy/release.sh $(or $(filter-out $@,$(MAKECMDGOALS)),$(VERSION))

# Swallows the version positional arg above so Make doesn't try to build it
# as a target too (e.g. "make release 0.2.0" would otherwise also fail with
# "No rule to make target '0.2.0'").
%:
	@:

# Publish the last release to R2 with a signed appcast, the same stages
# release.yml runs: prepare (reads the history and old DMGs over HTTPS, builds
# deltas), sign (the Sparkle key from the login Keychain), publish (refuses a
# feed whose signature does not verify with SU_PUBLIC_ED_KEY), then check the
# live feed. prepare and the signing script need only the standard library and
# run with python3 -I; PYTHON, the venv from deploy/README.md, runs publish
# only, so boto3 is not on the path while the key is in use. The public values
# come from deploy/release-values.txt, and render and prepare read no
# credential from deploy/.env, so the R2 credentials stay out of every stage
# but publish here too. SU_PUBLIC_ED_KEY in the environment wins over the file
# in this target only, and SU_FEED_URL with it: the release that changes the
# key needs both (deploy/README.md, "Rotate the EdDSA key"), and the key of
# the file is then the second one the checks accept. REMOVED names releases taken out of the
# published history on purpose ("The history and the live feed").
PYTHON ?= python3
with_values = scripts/release-values.sh exec $(if $(SU_PUBLIC_ED_KEY),env SU_PUBLIC_ED_KEY="$(SU_PUBLIC_ED_KEY)" SU_PREVIOUS_PUBLIC_ED_KEY="$$(scripts/release-values.sh get SU_PUBLIC_ED_KEY)" $(if $(SU_FEED_URL),SU_FEED_URL="$(SU_FEED_URL)"))
upload:
	$(with_values) python3 -I deploy/upload-release.py prepare $(foreach version,$(REMOVED),--removed $(version))
	$(with_values) sh scripts/sign-appcast.sh dist/appcast
	$(with_values) $(PYTHON) deploy/upload-release.py publish
	$(with_values) sh -c 'scripts/verify-live-appcast.sh "$$SU_FEED_URL" dist/appcast/appcast.xml'

# Guard the app-size + zero-runtime-deps targets: fail if the
# release .app exceeds 200 MB or links a non-system runtime.
size:
	sh scripts/check-size.sh

clean:
	rm -rf .build dist
