#!/bin/sh
# Checks how the release and appcast-watch workflows hand out secrets.
#
# The Sparkle private key may appear only in the build step (for the key check
# and the DMG signature) and the signing step; the signing step may hold no R2
# or Cloudflare credential; the one prepare step holds no secret and runs on
# dry runs too, reading the published history as a release does; no Python
# package is installed until both steps that hold the key have run, so no
# pip-installed code can change the files the signing step runs; the pip
# install runs with no secret; the upload step may hold no key; the signing
# step runs on dry runs too; and the daily appcast check needs no secret,
# reads only, and pins its actions by full SHA. A workflow edit that moves a
# secret or an install into the wrong step passes every other check, so it is
# tested here. So is the step that starts the signed ssh supervisor in the
# App Sandbox, which must follow the sandbox check and run on dry runs, and
# the CI step that runs the release's linkage gates on a pull request, with
# the flag that only warns on a Homebrew major release move, which no release
# path passes. The jobs of ci.yml run at the same time, so a step that needs
# another one's result has to follow it in the same job, and the scripts of the
# job that reports for all of them, and of the step that runs two test scripts
# at once, are run here. The files are parsed with Ruby's Psych, as
# scripts/check-dependency-sources.sh does.
set -eu

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"

exec ruby -ryaml -rjson -rtmpdir - "$ROOT" <<'RUBY'
root = ARGV.fetch(0)
$failures = 0
def check(name, ok, detail = "")
  if ok
    puts "ok   - #{name}"
  else
    puts "FAIL - #{name}"
    puts "       #{detail}" unless detail.empty?
    $failures += 1
  end
end

release = YAML.load_file(File.join(root, ".github/workflows/release.yml"))
steps = release.fetch("jobs").fetch("release").fetch("steps")
names = steps.map { |s| s["name"] }
step = ->(name) { steps.find { |s| s["name"] == name } or abort("no step named #{name.inspect}") }
text = ->(s) { [s["env"], s["run"], s["with"]].compact.map(&:to_s).join("\n") }
index = ->(name) { names.index(name) }

build = step.("Build, sign, notarize and package")
prepare = step.("Prepare the deltas and the appcast inputs")
install = step.("Install the upload dependencies")
sign = step.("Sign the deltas and the appcast")
publish = step.("Publish to R2 and refresh the appcast")
live = step.("Verify the live appcast")

holders = steps.select { |s| text.(s).include?("SPARKLE_PRIVATE_ED_KEY") }.map { |s| s["name"] }
check("only the build and signing steps hold SPARKLE_PRIVATE_ED_KEY",
      holders.sort == [build["name"], sign["name"]].sort, "held by: #{holders.inspect}")

sign_env = sign.fetch("env", {})
check("the signing step's environment is the key, the public key and SPARKLE_BIN",
      sign_env.keys.sort == %w[SPARKLE_BIN SPARKLE_PRIVATE_ED_KEY SU_PUBLIC_ED_KEY],
      "env: #{sign_env.keys.inspect}")
check("the signing step reads no other secret",
      text.(sign).scan(/secrets\.(\w+)/).flatten == ["SPARKLE_PRIVATE_ED_KEY"], text.(sign))
check("SPARKLE_BIN is the exact sign_update of the Sparkle artifact",
      sign_env["SPARKLE_BIN"] == ".build/artifacts/sparkle/Sparkle/bin/sign_update", sign_env["SPARKLE_BIN"].inspect)
check("the signing step installs nothing",
      !(sign["run"].to_s =~ /pip|venv|boto3|brew|npm/), sign["run"].to_s)
installers = steps.select { |s| s["run"].to_s =~ /pip"? install|-m venv/ }.map { |s| s["name"] }
check("only the install step runs pip or creates a venv",
      installers == [install["name"]], "steps: #{installers.inspect}")
check("Python packages are installed only after the signing step",
      index.(install["name"]) > index.(sign["name"]) && index.(install["name"]) > index.(build["name"]),
      names.inspect)
check("the install step holds no secret and no environment",
      !install.key?("env") && !text.(install).include?("secrets."), text.(install))
check("the install step is skipped on dry runs", install["if"].to_s.include?("dry_run != 'true'"), install["if"].inspect)
check("the prepare step holds no secret", !text.(prepare).include?("secrets."), text.(prepare))
check("the prepare step runs python3 isolated from the environment",
      prepare["run"].to_s.strip == "python3 -I deploy/upload-release.py prepare", prepare["run"].inspect)
check("the prepare step's environment is DOWNLOAD_BASE_URL alone",
      prepare.fetch("env", {}).keys == %w[DOWNLOAD_BASE_URL], prepare["env"].inspect)
check("the signing step runs on dry runs too", !sign.key?("if"), sign["if"].inspect)

check("the publish step holds the R2 and Cloudflare credentials",
      %w[R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY CF_ZONE_ID CF_API_TOKEN].all? { |k| publish.fetch("env", {}).key?(k) },
      publish["env"].inspect)
check("the publish step verifies with SU_PUBLIC_ED_KEY", publish.fetch("env", {}).key?("SU_PUBLIC_ED_KEY"), publish["env"].inspect)
check("the publish step is skipped on dry runs", publish["if"].to_s.include?("dry_run != 'true'"), publish["if"].inspect)
# The dry run reads the published history and the old DMGs and builds deltas
# as a release does, so a release is not the first run of that path.
check("the prepare step runs on dry runs too", !prepare.key?("if"), prepare["if"].inspect)
preparers = steps.select { |s| s["run"].to_s.include?("upload-release.py prepare") }.map { |s| s["name"] }
check("only one step runs prepare, and never with --local",
      preparers == [prepare["name"]] && !prepare["run"].to_s.include?("--local"), preparers.inspect)

check("the key is checked before release.sh builds anything",
      (k = build["run"].to_s.index("check-key")) && (r = build["run"].to_s.index("deploy/release.sh")) && k < r,
      build["run"].to_s)
gh_release = step.("Create the GitHub Release")
live_failed = step.("Fail the job if the live appcast check failed")
check("prepare, sign, install, publish, verify, the GitHub Release and the live check's verdict run in that order",
      index.(prepare["name"]) < index.(sign["name"]) &&
        index.(sign["name"]) < index.(install["name"]) && index.(install["name"]) < index.(publish["name"]) &&
        index.(publish["name"]) < index.(live["name"]) &&
        index.(live["name"]) < index.(gh_release["name"]) && index.(gh_release["name"]) < index.(live_failed["name"]),
      names.inspect)
# Once publish has run, the DMG and the feed are live. A live check that times
# out must not keep the GitHub Release from being created, and rerunning the
# job to get it would rebuild and overwrite the DMG on R2.
check("a failed live check does not stop the GitHub Release",
      live["continue-on-error"] == true && !live["id"].to_s.empty?, live.inspect)
check("the job still fails when the live check failed",
      !live["id"].to_s.empty? &&
        live_failed["if"].to_s.include?("steps.#{live["id"]}.outcome == 'failure'") &&
        live_failed["run"].to_s.include?("exit 1"),
      live_failed.inspect)
check("the live check's verdict step holds no secret", !text.(live_failed).include?("secrets."), text.(live_failed))
check("the live feed check holds no secret", !text.(live).include?("secrets."), text.(live))
check("the live feed check compares with the signed file",
      live["run"].to_s.include?("verify-live-appcast.sh") && live["run"].to_s.include?("dist/appcast/appcast.xml"), live["run"].to_s)

# The jobs of ci.yml share no files, so "after" means later in the same job:
# place returns the job and the position of the first step that matches, and
# follows compares two of those.
ci = YAML.load_file(File.join(root, ".github/workflows/ci.yml"))
ci_triggers = ci["on"] || ci[true]
ci_jobs = ci.fetch("jobs")
ci_steps = ci_jobs.values.flat_map { |j| j.fetch("steps", []) }
place = lambda do |wanted|
  ci_jobs.each do |id, job|
    at = job.fetch("steps", []).index { |s| wanted.(s["run"].to_s) }
    return [id, at] if at
  end
  nil
end
follows = ->(later, earlier) { !later.nil? && !earlier.nil? && later[0] == earlier[0] && later[1] > earlier[1] }
line = ->(command) { ->(run) { run.lines.map(&:strip).include?(command) } }

# ci.yml runs the signing tests after `swift build`, where the real
# sign_update must exist: with REQUIRE_REAL_SIGN_UPDATE=1 a missing binary
# fails instead of skipping the cases that sign with it. appcast-watch.yml's
# pull request job builds nothing, so it must not require it.
signing_tests = ci_steps.find { |s| s["run"].to_s.include?("scripts/test-appcast-signing.sh") }
signing_place = place.(->(run) { run.include?("scripts/test-appcast-signing.sh") })
# The build into .build, with Sparkle. The App Store variant is built without
# sign_update and into another directory, where these tests do not look.
debug_build = place.(line.("swift build -c debug"))
check("ci.yml requires the real sign_update in the signing tests",
      signing_tests && signing_tests.fetch("env", {})["REQUIRE_REAL_SIGN_UPDATE"].to_s == "1",
      signing_tests.inspect)
check("ci.yml runs the signing tests after swift build, in the same job",
      follows.(signing_place, debug_build), [debug_build, signing_place].inspect)

# Every script test of the release path runs in CI, and a change to the script
# or its test starts CI.
%w[scripts/build-delta.sh scripts/test-build-delta.sh].each do |path|
  %w[push pull_request].each do |event|
    filter = ci_triggers.fetch(event).fetch("paths")
    check("ci.yml #{event} paths include #{path}", filter.include?(path), filter.inspect)
  end
end
check("ci.yml runs scripts/test-build-delta.sh",
      ci_steps.any? { |s| s["run"].to_s.lines.map(&:strip).include?("scripts/test-build-delta.sh") }, "")

# The linkage gates check-size.sh runs at release time also run on the App
# Store bundle CI builds, after make_app.sh, so a gate that refuses a
# legitimate bundle fails a pull request first. CI passes --pull-request,
# which only warns when an embedded OpenSSL, LZ4 or Zstd is another major
# release than its pin; the release paths must not pass it, so a release
# still fails on that.
check("ci.yml pull_request paths include scripts/check-bundle-linkage.sh",
      ci_triggers.fetch("pull_request").fetch("paths").include?("scripts/check-bundle-linkage.sh"), "")
app_store_build = place.(->(run) { run.include?("BERRYDB_APP_STORE=1") && run.include?("scripts/make_app.sh") })
linkage = place.(->(run) { run.strip == "sh scripts/check-bundle-linkage.sh --pull-request dist/BerryDB.app" })
check("ci.yml runs the linkage gates on the App Store bundle it builds",
      follows.(linkage, app_store_build), [app_store_build, linkage].inspect)
check("check-size.sh runs the same linkage gates",
      File.read(File.join(root, "scripts/check-size.sh")).include?('sh "$(dirname "$0")/check-bundle-linkage.sh" "$APP"'), "")
["scripts/check-size.sh", ".github/workflows/release.yml", "deploy/app-store.sh"].each do |path|
  check("#{path} never runs the linkage gates with --pull-request",
        !File.read(File.join(root, path)).include?("--pull-request"), "")
end

# The third-party notices: check-size.sh fails a release or App Store bundle
# without them, and CI runs the same gate on the App Store bundle it builds,
# so a packaging change that drops them fails a pull request first. Whether
# the notices list every dependency is checked in dependency-sources.yml,
# which has no path filter, so a pull request that changes only
# Package.resolved or deploy/upstreams.json is checked too. ci.yml compares
# the license texts with the packages once they are resolved, from the
# committed pins.
bundle_notices = place.(->(run) { run.strip == "sh scripts/check-bundle-notices.sh dist/BerryDB.app" })
check("ci.yml checks the notices in the App Store bundle it builds",
      follows.(bundle_notices, app_store_build), [app_store_build, bundle_notices].inspect)
check("check-size.sh runs the same notices gate",
      File.read(File.join(root, "scripts/check-size.sh")).include?('sh "$(dirname "$0")/check-bundle-notices.sh" "$APP"'), "")
%w[THIRD-PARTY-NOTICES.md deploy/third-party-notices/** deploy/third-party/** scripts/third-party/** scripts/check-third-party-notices.sh scripts/check-bundle-notices.sh scripts/make_app.sh].each do |path|
  check("ci.yml pull_request paths include #{path}", ci_triggers.fetch("pull_request").fetch("paths").include?(path), "")
end
launch = place.(->(run) { run.strip == "sh scripts/launch-smoke.sh dist/BerryDB.app 30" })
check("ci.yml launches the App Store bundle it builds",
      follows.(launch, app_store_build), [app_store_build, launch].inspect)
pins_checked = place.(->(run) { run.strip == "scripts/check-resolved-pins.sh" })
license_texts = ci_steps.find { |s| s["run"].to_s.include?("scripts/check-third-party-notices.sh") }
license_place = place.(->(run) { run.include?("scripts/check-third-party-notices.sh") })
check("ci.yml compares the license texts with the packages after resolving them, from the committed pins",
      license_texts && follows.(license_place, pins_checked) &&
        license_texts["run"].to_s.include?("git show HEAD:Package.resolved") &&
        license_texts["run"].to_s.include?("--checkouts .build/checkouts"),
      license_texts.inspect)
check("ci.yml compares the generator's records with the same packages",
      license_texts && license_texts["run"].to_s.include?("scripts/third-party/generate-notices.py --check"), license_texts.inspect)
["deploy/release.sh", "deploy/app-store.sh"].each do |path|
  lines = File.readlines(File.join(root, path)).map(&:strip)
  notices = lines.index { |l| l.start_with?("python3 -I scripts/third-party/generate-notices.py --check") }
  built = lines.index { |l| l.start_with?("swift build") }
  check("#{path} checks the notices before it builds, and so before it signs", notices && built && notices < built, [notices, built].inspect)
end
sources = YAML.load_file(File.join(root, ".github/workflows/dependency-sources.yml"))
sources_triggers = sources["on"] || sources[true]
sources_lines = sources.fetch("jobs").values.flat_map { |j| j.fetch("steps", []) }.flat_map { |s| s["run"].to_s.lines.map(&:strip) }
check("dependency-sources.yml runs the notices check and its tests",
      ["scripts/check-third-party-notices.sh", "scripts/test-check-third-party-notices.sh", "python3 -I scripts/third-party/generate-notices.py --check",
       "python3 -I scripts/third-party/test_generate_notices.py"].all? { |line| sources_lines.include?(line) },
      sources_lines.inspect)
check("dependency-sources.yml has no path filter",
      %w[push pull_request].none? { |event| sources_triggers.fetch(event, {}).to_h.key?("paths") }, sources_triggers.inspect)

# The signed supervisor is started in the App Sandbox and runs ssh -G on the
# fixture of the longest route, right after the sandbox entitlements are
# checked and on dry runs too, so a release is not the first run of ssh
# under the sandbox on the oldest macOS CI has.
sandboxed = step.("Check the app, the helper and the tools are sandboxed")
ssh_check = step.("Check the signed supervisor starts ssh in the App Sandbox")
check("the sandboxed ssh check follows the sandbox entitlement check",
      index.(ssh_check["name"]) == index.(sandboxed["name"]) + 1, names.inspect)
check("the sandboxed ssh check runs on dry runs too", !ssh_check.key?("if"), ssh_check["if"].inspect)
check("the sandboxed ssh check holds no secret and no environment",
      !ssh_check.key?("env") && !text.(ssh_check).include?("secrets."), text.(ssh_check))
# The debug symbols exist only while the object files of the build do, and
# belong to one build. Both scripts collect them right after the build and
# compare them with the signed app before Apple gets it, and both workflows
# keep them: release.yml before it publishes, app-store.yml also after a
# failed upload, which may have arrived.
{ "deploy/release.sh" => "xcrun notarytool submit", "deploy/app-store.sh" => "productbuild " }.each do |path, handed_over|
  lines = File.readlines(File.join(root, path)).map(&:strip).reject { |l| l.empty? || l.start_with?("#", "echo ") }
  at = ->(start) { lines.index { |l| l.start_with?(start) } }
  places = [at.("swift build -c release"), at.("make_symbols "), at.("verify_profile "), at.("keep_symbols "), at.(handed_over)]
  check("#{path} collects the debug symbols right after the build and compares them with the signed app",
        places.none?(&:nil?) && places[1] == places[0] + 1 && places[3] == places[2] + 1 && places[3] < places[4], places.inspect)
end
symbols = step.("Keep the debug symbols")
check("release.yml keeps the debug symbols after the build and before it publishes, on dry runs too",
      !symbols.key?("if") && index.(symbols["name"]) > index.(build["name"]) && index.(symbols["name"]) < index.(prepare["name"]), names.inspect)
store_steps = YAML.load_file(File.join(root, ".github/workflows/app-store.yml")).fetch("jobs").fetch("app-store").fetch("steps")
store_build = store_steps.find { |s| s["run"].to_s.include?("deploy/app-store.sh") } || {}
store_symbols = store_steps.find { |s| s["name"] == "Keep the debug symbols" } || {}
check("app-store.yml keeps the debug symbols after the upload, also when that failed",
      !store_build["id"].to_s.empty? && store_symbols["if"] == "${{ !cancelled() && steps.#{store_build["id"]}.outcome != 'skipped' }}" &&
        store_steps.index(store_symbols).to_i > store_steps.index(store_build).to_i, store_symbols.inspect)
[symbols, store_symbols].each do |kept|
  with = kept.fetch("with", {})
  check("#{with["name"]} is kept for 90 days and has to exist",
        kept["uses"].to_s.start_with?("actions/upload-artifact@") && with["if-no-files-found"] == "error" &&
          with["path"].to_s.end_with?(".dSYM.zip") && with["retention-days"].to_s.include?("90"), kept.inspect)
  check("#{with["name"]} holds no secret", !text.(kept).include?("secrets."), text.(kept))
end
check("ci.yml runs deploy/test-symbols.sh, also when only that script changed",
      ci_steps.any? { |s| s["run"].to_s.lines.map(&:strip).include?("deploy/test-symbols.sh") } &&
        %w[deploy/symbols.sh deploy/test-symbols.sh].all? { |path| ci_triggers.fetch("pull_request").fetch("paths").include?(path) }, "")

fixture = "Packages/BerryTunnel/Tests/Fixtures/SystemSSHConfig"
check("the sandboxed ssh check runs the script on the signed bundle and the route fixture",
      ssh_check["run"].to_s.include?("scripts/check-sandboxed-ssh.sh dist/BerryDB.app") &&
        ssh_check["run"].to_s.include?(fixture) && ssh_check["run"].to_s.include?("route.config") &&
        ssh_check["run"].to_s.include?("route.expected"),
      ssh_check["run"].to_s)
check("release.yml runs on macos-15, the oldest macOS the app supports",
      release.fetch("jobs").fetch("release")["runs-on"] == "macos-15", release.fetch("jobs").fetch("release")["runs-on"].inspect)

%w[scripts/check-sandboxed-ssh.sh scripts/sandboxed-ssh-launcher.swift scripts/test-check-sandboxed-ssh.sh].each do |path|
  %w[push pull_request].each do |event|
    filter = ci_triggers.fetch(event).fetch("paths")
    check("ci.yml #{event} paths include #{path}", filter.include?(path), filter.inspect)
  end
end
sandbox_tests = place.(line.("scripts/test-check-sandboxed-ssh.sh"))
check("ci.yml runs scripts/test-check-sandboxed-ssh.sh after swift build, which makes the supervisor it signs",
      follows.(sandbox_tests, debug_build), [debug_build, sandbox_tests].inspect)
suite = place.(line.("scripts/run-test-suite.sh"))
check("ci.yml builds and runs the test suite after the package pins are checked, in the same job",
      follows.(debug_build, pins_checked) && follows.(suite, debug_build), [pins_checked, debug_build, suite].inspect)

# People and tools read one check for all the jobs of ci.yml. GitHub's
# documentation says that a job skipped because a job it needs failed "may
# not block merging", and to use always() in such a check
# (https://docs.github.com/en/pull-requests/how-tos/merge-and-close-pull-requests/troubleshooting-required-status-checks),
# so this job has to run whatever the others did, and to pass only when each
# of them succeeded.
reporters = ci_jobs.select { |_, job| job["name"] == "Build & Test (macOS)" }
check("ci.yml has one job named Build & Test (macOS)", reporters.size == 1, reporters.keys.inspect)
reporter_id, reporter = reporters.first || ["", {}]
parts = ci_jobs.reject { |id, _| id == reporter_id }
check("that job waits for every other job of ci.yml",
      !parts.empty? && Array(reporter["needs"]).sort == parts.keys.sort, [reporter["needs"], parts.keys].inspect)
check("that job runs whatever the others did", reporter["if"].to_s.gsub(/[\s${}]/, "") == "always()", reporter["if"].inspect)
check("that job takes no macOS runner", !reporter["runs-on"].to_s.include?("macos"), reporter["runs-on"].inspect)
verdict = reporter.fetch("steps", []).first || {}
check("that job is one step, which reads the results of the jobs it waits for",
      reporter.fetch("steps", []).size == 1 && verdict["env"] == { "NEEDS" => "${{ toJSON(needs) }}" } && !verdict.key?("if"),
      verdict["env"].inspect)

# Runs a step's script as the runner does when the step names no shell, and
# returns whether it passed and what it printed.
def run_step(script, env, dir)
  log = IO.popen([env, "bash", "-e", "-c", script.to_s, { chdir: dir, in: File::NULL, err: [:child, :out] }], &:read)
  [$?.success?, log]
end
Dir.mktmpdir do |dir|
  passes = ->(needs) { run_step(verdict["run"], { "NEEDS" => needs }, dir).first }
  results = lambda do |*list|
    JSON.generate(list.each_with_index.map { |r, i| ["part#{i}", { "result" => r, "outputs" => {} }] }.to_h)
  end
  check("that job passes when every part succeeded", passes.(results.("success", "success")), verdict["run"].inspect)
  %w[failure cancelled skipped].each do |result|
    check("that job fails when the result of a part is #{result}",
          !passes.(results.("success", result)) && !passes.(results.(result, "success")), verdict["run"].inspect)
  end
  check("that job fails when it gets no results", ["", "{}", "null"].none?(&passes), verdict["run"].inspect)
end

lenient = ci_jobs.select { |_, job| job.key?("continue-on-error") }.keys
check("no job of ci.yml counts as passed after a failure", lenient.empty?, lenient.inspect)
lenient_steps = ci_steps.select { |s| s.key?("continue-on-error") }.map { |s| s["name"] }
check("only the record of the embedded library releases may fail without failing its job",
      lenient_steps == ["Record the embedded OpenSSL, LZ4 and Zstd releases"], lenient_steps.inspect)
# An account runs at most five macOS jobs at once on every plan below
# Enterprise (https://docs.github.com/en/actions/reference/limits).
macos = ci_jobs.select { |_, job| job["runs-on"].to_s.include?("macos") }.keys
check("ci.yml uses at most three macOS jobs", macos.size.between?(1, 3), macos.inspect)
unlimited = ci_jobs.reject { |_, job| job["timeout-minutes"].is_a?(Integer) }.keys
check("every job of ci.yml has a time limit", unlimited.empty?, unlimited.inspect)
# Before any swift command, so SwiftPM never fetches a package from a source
# that is not allowed.
unchecked = parts.reject do |_, job|
  first, second = job.fetch("steps", []).map(&:to_h)
  first && second && first["uses"].to_s.start_with?("actions/checkout@") &&
    second["run"].to_s.strip == "scripts/check-dependency-sources.sh" && !second.key?("if")
end.keys
check("every other job checks the dependency sources right after the checkout", unchecked.empty?, unchecked.inspect)

# One step runs two test scripts at the same time. It is run on stand-ins for
# them: the failure of either has to fail it, and its log has to hold what
# both printed.
pair = %w[scripts/test-check-size.sh scripts/test-test-docker.sh]
side_by_side = ci_steps.find { |s| pair.all? { |path| s["run"].to_s.include?(path) } } || {}
[[0, 0], [1, 0], [0, 1]].each do |statuses|
  Dir.mktmpdir do |dir|
    Dir.mkdir(File.join(dir, "scripts"))
    pair.zip(statuses) do |path, status|
      File.write(File.join(dir, path), "#!/bin/sh\necho 'output of #{path}'\necho 'error of #{path}' >&2\nexit #{status}\n")
      File.chmod(0o755, File.join(dir, path))
    end
    passed, log = run_step(side_by_side["run"], { "RUNNER_TEMP" => dir }, dir)
    check("the step with two test scripts #{statuses.sum.zero? ? "passes" : "fails"} when they exit #{statuses.join(" and ")}, and logs both",
          passed == statuses.sum.zero? && pair.all? { |path| log.include?("output of #{path}") && log.include?("error of #{path}") }, log)
  end
end

watch_path = File.join(root, ".github/workflows/appcast-watch.yml")
watch_text = File.read(watch_path)
watch = YAML.load_file(watch_path)
triggers = watch["on"] || watch[true]
check("appcast-watch runs on a daily schedule",
      triggers.is_a?(Hash) && triggers["schedule"].to_a.any? { |c| c["cron"].to_s.split[2..4] == ["*", "*", "*"] },
      triggers.inspect)
check("appcast-watch only reads", watch["permissions"] == { "contents" => "read" }, watch["permissions"].inspect)
check("appcast-watch uses no secret", !watch_text.include?("secrets."), "")
uses = watch_text.scan(/uses:\s*(\S+)/).flatten
check("appcast-watch pins every action by full SHA",
      !uses.empty? && uses.all? { |u| u =~ /@[0-9a-f]{40}\z/ }, uses.inspect)
check("appcast-watch does not require a built sign_update",
      !watch_text.include?("REQUIRE_REAL_SIGN_UPDATE"), "")
check("appcast-watch reads the public key from the repository variable",
      watch_text.include?("SU_PUBLIC_ED_KEY: ${{ vars.SU_PUBLIC_ED_KEY }}"), "")

puts
if $failures.zero?
  puts "All release workflow tests passed."
else
  puts "#{$failures} test(s) failed."
  exit 1
end
RUBY
