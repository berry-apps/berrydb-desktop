# shellcheck shell=bash
# Divides the tests of BerryUI into several calls of swift test. Read with `.`
# by scripts/run-test-suite.sh and scripts/test-docker.sh, so that both divide
# them alike.
#
# Swift Testing starts all tests of a process at once. Most of these need the
# main actor, which a process has once, and the time limit of a test runs
# while it waits for its turn. With 2,379 of them in one process on slow
# cores, about 30 went over a limit of 60 s with nothing wrong in what they
# test. The first six calls take the suites by the first letter of their
# type. The seventh has all that these leave out, so a new suite or a test
# without a suite runs there whatever its name begins with. Each has 600 to
# 900 tests; one that comes to more than 900 should be divided again.
#
# WindowFitTests has a call to itself. It lays out whole windows for minutes on
# the main actor, for which the time limits of the others leave no room.

# Matches every test that each_ui_part runs, for the call with the others to
# skip.
# shellcheck disable=SC2034
ui_tests='BerryUITests\.'
# The call whose tests print too little for its output to show their progress.
window_tests='BerryUITests\.WindowFitTests'

# Calls the function $1 once for each part, with the options that choose it.
each_ui_part() {
    local first='BerryUITests\.[AB]' second='BerryUITests\.[CD]' third='BerryUITests\.[E-J]' fourth='BerryUITests\.[K-O]'
    local fifth='BerryUITests\.[P-R]' sixth='BerryUITests\.S'
    "$1" --filter "$first"
    "$1" --filter "$second"
    "$1" --filter "$third"
    "$1" --filter "$fourth"
    "$1" --filter "$fifth"
    "$1" --filter "$sixth"
    "$1" --filter "$ui_tests" --skip "$first" --skip "$second" --skip "$third" --skip "$fourth" --skip "$fifth" --skip "$sixth" --skip "$window_tests"
    "$1" --filter "$window_tests"
}
