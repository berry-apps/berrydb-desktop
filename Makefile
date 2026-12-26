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
	swift package resolve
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
	swift build -c release
	scripts/make_app.sh release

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
# only, so boto3 is not on the path while the key is in use. Only the two
# public values the signing and checking scripts need are read from
# deploy/.env, render does not load that file and prepare takes only
# DOWNLOAD_BASE_URL from it, so the R2 credentials stay out of every stage but
# publish here too; the environment wins over the file, as in
# upload-release.py.
PYTHON ?= python3
env_value = $(shell sed -n 's/^$(1)=//p' deploy/.env 2>/dev/null | tail -1)
SU_PUBLIC_ED_KEY ?= $(call env_value,SU_PUBLIC_ED_KEY)
SU_FEED_URL ?= $(call env_value,SU_FEED_URL)
upload:
	python3 -I deploy/upload-release.py prepare
	SU_PUBLIC_ED_KEY="$(SU_PUBLIC_ED_KEY)" sh scripts/sign-appcast.sh dist/appcast
	$(PYTHON) deploy/upload-release.py publish
	SU_PUBLIC_ED_KEY="$(SU_PUBLIC_ED_KEY)" sh scripts/verify-live-appcast.sh "$(SU_FEED_URL)" dist/appcast/appcast.xml

# Guard the app-size + zero-runtime-deps targets: fail if the
# release .app exceeds 200 MB or links a non-system runtime.
size:
	sh scripts/check-size.sh

clean:
	rm -rf .build dist
