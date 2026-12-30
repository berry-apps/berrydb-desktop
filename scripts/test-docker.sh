#!/usr/bin/env bash
# Runs the whole test suite against the Docker test servers of
# Tests/docker/compose.yml and Tests/docker/tls-tunnel/compose.yml, started
# as one compose project, and stops them again however the run ends.
#
#   scripts/test-docker.sh
#       Starts every service, exports every BERRYDB_TEST_* variable, runs
#       `swift test` in several parts, the SQL Server one beside the others, and
#       fails when a suite that needs a server was skipped instead of run.
#
#   scripts/test-docker.sh --service <name> [--service <name>...] [--expect-label] -- <command...>
#       Starts only the named services, exports only their variables (and
#       unsets the other variables of the table below, inherited ones
#       included), then runs <command> instead of the suite. A suite that runs
#       on several servers of one engine reads every variable that is set, so
#       a variable left over from the caller's shell would point it at a server
#       that is not running. --expect-label fails the run when no test case
#       named after one of those variables ran, which is what a wrong filter
#       or a suite that only reads another variable looks like.
#
# A full run also needs the pg_restore the app ships, which the suite
# "pg_restore of lz4 and zstd archives" runs: the build of
# scripts/build-pg-tools.sh, or a copy named by BERRYDB_TEST_PG_RESTORE.
# The suite "Client tools sign in with a password read from a file" runs
# the psql and the mysql client found on the machine, as the app would.
#
# The run takes several GB of memory and the fixed host ports of the compose
# files, so only one may run on a machine at a time; the project name is
# fixed for the same reason, and a run first removes what a killed run left.
#
# Environment:
#   BERRYDB_DOCKER_TEST_LOG           log file, default .build/test-docker.log
#   BERRYDB_DOCKER_TEST_MIN_FREE_MIB  memory Docker must have free before a
#                                     full run starts, default 10240
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT=berrydb-desktop-test
MAIN_FILE="$ROOT/Tests/docker/compose.yml"
TLS_FILE="$ROOT/Tests/docker/tls-tunnel/compose.yml"
# shellcheck source=scripts/ui-test-parts.sh
. "$ROOT/scripts/ui-test-parts.sh" || exit 1
LOG="${BERRYDB_DOCKER_TEST_LOG:-$ROOT/.build/test-docker.log}"
# Estimated from the services rather than measured on a full run: two SQL
# Servers need at least 2 GB each (https://learn.microsoft.com/en-us/sql/linux/sql-server-linux-setup#system-requirements),
# two Elasticsearch servers have a 512 MB heap each, four MySQL servers, two
# MariaDB, three MongoDB, three PostgreSQL, two Qdrant, dynamodb-local's JVM
# and the rest share what is left, and the tmpfs data directories count
# against the same memory. Every full run logs the project's own usage after
# start and after the tests to check it by.
MIN_FREE_MIB="${BERRYDB_DOCKER_TEST_MIN_FREE_MIB:-10240}"

# Profiles hold the services added after the original matrix, `latest` the
# newest release of each engine. Exported once, so `down` sees them too:
# without the profile it would leave those containers running
# (https://docs.docker.com/compose/how-tos/profiles/).
export COMPOSE_PROFILES=mariadb,kv,libsql,ssh,latest

# Service, variable, value. A service may export more than one variable; a
# service with none (the TLS servers behind the bastion) is absent.
SERVICE_TABLE="postgres16 BERRYDB_TEST_POSTGRES 127.0.0.1:54329:berry:berrypass:berrydb_test
mysql84 BERRYDB_TEST_MYSQL 127.0.0.1:33069:root:berrypass:berrydb_test
mariadb118 BERRYDB_TEST_MARIADB 127.0.0.1:33079:root:berrypass:berrydb_test
mssql BERRYDB_TEST_SQLSERVER 127.0.0.1:14339:sa:BerryDB_Test_2026!:master
qdrant BERRYDB_TEST_QDRANT 127.0.0.1:63339
elasticsearch BERRYDB_TEST_ELASTICSEARCH 127.0.0.1:19200
mongo BERRYDB_TEST_MONGO 127.0.0.1:27117:berry:berrypass:admin
mongo-rs BERRYDB_TEST_MONGO_RS 127.0.0.1:27127
dynamodb-local BERRYDB_TEST_DYNAMODB 127.0.0.1:48000
sshd BERRYDB_TEST_SSH 127.0.0.1:22229:berry:berrypass
valkey92 BERRYDB_TEST_REDIS 127.0.0.1:63799
valkey-busy BERRYDB_TEST_REDIS_BUSY 127.0.0.1:63809
sqld BERRYDB_TEST_LIBSQL 127.0.0.1:18080
tls-bastion BERRYDB_TEST_TLS_SSH 127.0.0.1:27341:berry:berrypass
tls-bastion BERRYDB_TEST_TLS_CA @CERTS@/ca.pem
ssh-keys BERRYDB_TEST_SSH_KEYS 127.0.0.1:22239:berry:
ssh-ecdsa-host BERRYDB_TEST_SSH_ECDSA_HOST 127.0.0.1:22249:berry:
ssh-rsa-host BERRYDB_TEST_SSH_RSA_HOST 127.0.0.1:22259:berry:
ssh-jump-edge BERRYDB_TEST_SSH_JUMP 127.0.0.1:22269:berry:
ssh-rekey BERRYDB_TEST_SSH_REKEY 127.0.0.1:22279:berry:
ssh-old-openssh BERRYDB_TEST_SSH_OLD_OPENSSH 127.0.0.1:22289:berry:
ssh-codes BERRYDB_TEST_SSH_CODES 127.0.0.1:22299:berry:berrypass
postgres19 BERRYDB_TEST_POSTGRES19 127.0.0.1:54339:berry:berrypass:berrydb_test
mysql97 BERRYDB_TEST_MYSQL97 127.0.0.1:33089:root:berrypass:berrydb_test
mysql2610 BERRYDB_TEST_MYSQL2610 127.0.0.1:33099:root:berrypass:berrydb_test
mariadb131 BERRYDB_TEST_MARIADB131 127.0.0.1:33109:root:berrypass:berrydb_test
mssql2025 BERRYDB_TEST_MSSQL2025 127.0.0.1:14349:sa:BerryDB_Test_2026!:master
mongo9 BERRYDB_TEST_MONGO9 127.0.0.1:27137:berry:berrypass:admin
qdrant120 BERRYDB_TEST_QDRANT120 127.0.0.1:63349
elasticsearch96 BERRYDB_TEST_ELASTICSEARCH96 127.0.0.1:19210"

# The family smoke suites, one per engine: suite, the line each case prints
# with the server's version, and the variables of the family list in
# TestServers.swift, in its order. Each runs reportsServerVersion(server:)
# once per server whose variable is set.
FAMILY_SMOKE="MySQL family smoke|MySQLFamilySmokeTests VERSION()|BERRYDB_TEST_MYSQL BERRYDB_TEST_MARIADB BERRYDB_TEST_MYSQL97 BERRYDB_TEST_MYSQL2610 BERRYDB_TEST_MARIADB131
Postgres family smoke|PostgresFamilySmokeTests version()|BERRYDB_TEST_POSTGRES BERRYDB_TEST_POSTGRES19
SQL Server family smoke|SQLServerFamilySmokeTests @@VERSION|BERRYDB_TEST_SQLSERVER BERRYDB_TEST_MSSQL2025
Mongo family smoke|MongoFamilySmokeTests buildInfo|BERRYDB_TEST_MONGO BERRYDB_TEST_MONGO9
Qdrant family smoke|QdrantFamilySmokeTests GET /|BERRYDB_TEST_QDRANT BERRYDB_TEST_QDRANT120
Elasticsearch family smoke|ElasticsearchFamilySmokeTests GET /|BERRYDB_TEST_ELASTICSEARCH BERRYDB_TEST_ELASTICSEARCH96"

# Suites that need a server. A full run fails when one of them reports
# "skipped" or never starts: a suite whose variable is missing is skipped
# without failing, so a green run says nothing about it otherwise. Names are
# the display names Swift Testing prints; renaming a suite means renaming it
# here, and the run fails until that is done.
REQUIRED_SUITES="Access change on real servers
Access change on SQL Server
AI explain on MySQL
AI explain on Postgres
Activity on MySQL and MariaDB
Activity on Postgres
Activity on SQL Server
Backup from libSQL
Backup of one moment on a server
Backup of one moment on SQL Server
Backup round trip
Client tools sign in with a password read from a file
Collections of MongoDB copied on servers
Collections of Qdrant copied on servers
Columns of a view on MySQL and MariaDB
Columns of a view on Postgres
Columns of a view on SQL Server
Comment plan on MySQL
Comment plan on Postgres
Comment plan on SQL Server
Comparison with the past on servers
Costly statements on MySQL and MariaDB
Costly statements on Postgres
Costly statements on SQL Server
CSV file into DynamoDB
CSV file into libSQL
CSV file into MySQL and MariaDB
CSV file into PostgreSQL
CSV file into SQL Server
CSV file into a new table, MySQL and MariaDB
CSV file into a new table, PostgreSQL
CSV file into a new table, SQL Server
CSV file into a new table, libSQL
CSV file into a new table, workspace on MySQL and MariaDB
CSV import over existing rows, MySQL and MariaDB
CSV import over existing rows, PostgreSQL
CSV import over existing rows, SQL Server
CSV import over existing rows, libSQL
Change of a busy table on MySQL and MariaDB
Change of a busy table on Postgres
Change of a busy table on SQL Server
Change of a column on MySQL
Change of a column on Postgres
Change of a column on SQL Server
Database of a statement on servers
Database workspace switching
Designer review on MySQL
Diagram loading on libSQL
Diagram loading on MySQL and MariaDB
Diagram loading on Postgres
Diagram loading on SQL Server
Document conflicts on servers
DynamoDB driver conformance
DynamoDB item requests on dynamodb-local
DynamoDB partition query conformance
Drop object on libSQL
Drop object on MySQL
Drop object on Postgres
Drop object on SQL Server
Editor routines on MySQL
Editor routines on SQL Server
Elasticsearch driver conformance
Elasticsearch family smoke
Elasticsearch queries on servers
Errors of MySQL and MariaDB in an editor tab
Errors of PostgreSQL in an editor tab
Errors of SQL Server in an editor tab
Explain side effects on MySQL
Explain side effects on Postgres
Function calls on MySQL
Function calls on Postgres
Harvest on Postgres
Harvest of changed rules on servers
Grid after a rollback on Postgres
Grid filter on DynamoDB
Grid filter on libSQL
Grid filter on MySQL
Grid filter on Postgres
Grid save on MySQL
Grid save on Postgres
Grid save on SQL Server
Indexes of Elasticsearch copied on servers
Keys and checks on MySQL and MariaDB
Keys and checks on Postgres
Keys and checks on SQL Server
Keys and indexes on MySQL and MariaDB
Keys on Postgres
KnownHosts over a real SSH connection
libSQL driver conformance
Load more rows from DynamoDB
Logins on SQL Server
Manual transaction on libSQL
MCP live reads on MySQL and MariaDB
MCP live reads on PostgreSQL
MCP partition queries on dynamodb-local
MCP privilege check on MySQL and MariaDB
MCP privilege check on PostgreSQL
Memory for the SQL Server catalog
Modules on SQL Server
Mongo driver conformance
Mongo family smoke
Mongo operations on servers
Mongo replica-set conformance (v1)
Mongo sign-in mechanisms
MongoDB explain on servers
MongoDB pages on servers
MongoDB value types on servers
MySQL backslash literal reproduction
MySQL backslash write paths
MySQL bulk introspection
MySQL cancel between prepare and execute
MySQL connection in read-only mode
MySQL connection lost during a statement
MySQL current database
MySQL definitions in every mode
MySQL driver conformance
MySQL errors told apart by number
MySQL family smoke
MySQL large result on servers
MySQL login with a password longer than the nonce
MySQL password with a backslash
MySQL purpose comment on a server
MySQL read-only connection
MySQL rows and statements above 16 MB
MySQL rows read by position
MySQL statements bounded one by one
MySQL timestamps in a non-UTC session
MySQL transaction scope
Object tabs on Postgres
Password change on real servers
Password change on SQL Server
Passwords in definitions of PostgreSQL
pg_restore of lz4 and zstd archives
Plan harvester on SQL Server
Plan summary on libSQL
Postgres aborted transaction reproduction
Postgres backslash write paths
Postgres bulk introspection
Postgres cancel target
Postgres catalog read scopes
Postgres client-side errors
Postgres columns without a binary form, on a server
Postgres connection in read-only mode
Postgres database switch
Postgres driver conformance
Postgres enumerated values
Postgres family smoke
Postgres plan connection
Postgres read-only connection
Postgres Save for Replay
Postgres temporal literals in a non-UTC session
Postgres transaction scope
Process monitor on MySQL
Process monitor on Postgres
Process monitor on SQL Server
Qdrant driver conformance
Qdrant family smoke
Qdrant vector queries on servers
Query plans on servers with EXPLAIN
Questions of an OpenSSH server
Quitting during a statement
Redis connections on their database
Redis console connection
Redis driver conformance
Reset times on Postgres
Routines and triggers on a server
Routines on Postgres
Row limit on MySQL
Row limit on Postgres
Row limit on SQL Server
Rules of a table on MySQL and MariaDB
Rules of a table on Postgres
Rules of a table on SQL Server
RuntimeHealthHarvester on MySQL
RuntimeHealthHarvester on Postgres
Schema comparison on servers
Schema facts on MySQL and MariaDB
Schema facts on Postgres
Schema facts on SQL Server
Schema scripts on servers
Scripts with routines on servers
Sizes of partitions on Postgres
SQL Server app transactions
SQL Server backup round trip
SQL Server bulk introspection
SQL Server change set and transaction scope
SQL Server connection turn
SQL Server current database
SQL Server driver conformance
SQL Server encryption on servers
SQL Server family smoke
SQL Server grid filter
SQL Server long value export
SQL Server long values
SQL Server lost connection
SQL Server plan connection
SQL Server query plans
SQL Server second connection
SQL Server session settings
SQL Server session smoke
SQL Server session state
SQL Server statement reproduction
SQL Server stop
SQL Server transaction scope
SQL Server Unicode through FreeTDS
SQL Server whole table export
SSH server with only an ECDSA host key
SSH server with only an RSA host key
SSH sign-in matrix in process
SSH sign-in matrix on the system ssh
SSH sign-in matrix with a password
SSH tunnel
SSH tunnel across key exchanges the server starts
SSH tunnel byte probe
SSH tunnel half-close
SSH tunnel public-key auth
SSH tunnel through a jump host
SSH tunnel through a jump host across key exchanges the server starts
SSH tunnel to the bastion itself
Skipped comments on MySQL
SQL Server read-only mode
Statement measurement on servers
Statement parameters on a server
Statistics on MySQL
Statistics on Postgres
Statistics on SQL Server
Structured plans on Postgres
Structured plans on MySQL
Structured plans on SQL Server
Stopped statements on servers
Stored diagram on servers
System SSH engine on the RSA-only bastion
System SSH engine on an sshd older than OpenSSH 7.2
System SSH engine on the three-key bastion
Table alteration on libSQL
Table alteration on MySQL
Table alteration on Postgres
Table alteration on SQL Server
TLS through an SSH tunnel
Transaction of a schema change on servers
Triggers on a libSQL server
User access on real servers
User access on SQL Server
User grants on real servers
User passwords in history on real servers
Views on two servers of PostgreSQL
Whole foreign keys on libSQL
Whole foreign keys on MySQL and MariaDB
Whole foreign keys on Postgres
Whole foreign keys on SQL Server
Whole table export
Workspace after USE on MySQL
Workspace after USE on SQL Server
Workspace Mongo data source
Workspace processes on Postgres
Workspace Qdrant data source
Workspace Redis key-value"

# Tests that need a server inside suites that do not, as Swift Testing
# prints them: a function name with the labels of its parameters, or a display
# name in quotes.
REQUIRED_TESTS="aKeyValueStoreComesBackInTheChosenDatabase()
aNeededCopyIsToldAndCanBeMadeByHand(server:checked:)
aParentTableIsNotScannedForEachPart()
aPostgresSessionGetsANamedReadOnlyConnection()
aPreparedStatementOfPostgresRunsAsWritten()
aSQLDatabaseComesBack()
aSearchStoreComesBack()
aTemporaryTableEndsWithTheCallThatMadeIt()
anAutomaticKeyValueStoreWithoutTLSComesBack()
answersGoAlongWithAnIndexAndACheck(server:)
checksOfMySQLNameTheirValues(server:)
checksOfPostgresNameTheirValues(server:)
checksOfSQLServerNameTheirValues(server:)
failedProbeDoesNotAbortATransactionTheTrackerMissed()
failedProbeDoesNotAbortUserTransaction()
keysOfTwoColumnsSeekOnPostgres()
keysOfTwoColumnsSeekOnSQLServer()
mongoOpensADatabaseOfTheServer(server:)
mysqlKeepsQueriesInTheirWorkspace(server:)
mysqlMetadataStatementsLeaveTheSessionUnbounded()
namesFollowOnlyWhatWasCommitted(server:)
namesGoAlongWithARenameThatWasCommitted(server:)
pgDumpInsertsOutputImports()
postgresCommitAfterFailedStatementIsReported()
postgresContinueOnErrorReportsEveryFailureAndRollsBack()
postgresKeepsQueriesInTheirWorkspace(server:)
postgresMetadataStatementsAreBoundedInATransactionOfTheirOwn()
postgresTakesEveryFormOfAFilterLeftOut(question:)
postgresTakesTheTypeOfTheField()
routinesTriggersAndRawBinaryValuesImport()
sqlServerEstimatesForTheValues()
sqlServerKeepsQueriesInTheirWorkspace(server:)
sqlServerMeasuresWithTheValues(server:)
writingACommentDoesNotMakeAConfirmationOld(server:)
\"Through a real SSH tunnel psql dials the port opened for it and reaches the server\""

usage() {
    echo "usage: $0" >&2
    echo "       $0 --service <name> [--service <name>...] [--expect-label] -- <command...>" >&2
    exit 2
}

SERVICES=""
EXPECT_LABEL=0
COMMAND_GIVEN=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --service)
            [ "$#" -ge 2 ] || usage
            SERVICES="$SERVICES $2"
            shift 2
            ;;
        --expect-label)
            EXPECT_LABEL=1
            shift
            ;;
        --)
            shift
            COMMAND_GIVEN=1
            break
            ;;
        *)
            usage
            ;;
    esac
done
SERVICES="${SERVICES# }"
if [ -n "$SERVICES" ]; then
    [ "$COMMAND_GIVEN" = 1 ] && [ "$#" -gt 0 ] || usage
else
    [ "$COMMAND_GIVEN" = 0 ] && [ "$EXPECT_LABEL" = 0 ] || usage
fi

mkdir -p "$(dirname "$LOG")"
: > "$LOG"

say() {
    printf '%s\n' "test-docker: $*" | tee -a "$LOG"
}

compose() {
    docker compose -p "$PROJECT" -f "$MAIN_FILE" -f "$TLS_FILE" "$@"
}

# A command runs in the background and the script waits for it, so a TERM
# sent to the script, as a supervisor's timeout sends one, runs the cleanup
# at once instead of after the command ends on its own: bash runs a trap only
# after the foreground command it is waiting for completes
# (https://www.gnu.org/software/bash/manual/html_node/Signals.html).
# The command gets its own process group, so the cleanup can stop everything
# it started: `swift test` runs the test binary as a child process of its own.
# Outside the terminal's foreground group a read from the terminal would stop
# the command, so its input is /dev/null, as bash gives a background command
# when job control is off.
RUN_PID=""
# The SQL Server tests, which run beside the others.
SQLSERVER_PID=""
run_logged() {
    set -m
    ( "$@" 2>&1 </dev/null | tee -a "$LOG"; exit "${PIPESTATUS[0]}" ) &
    RUN_PID=$!
    set +m
    wait "$RUN_PID"
    local status=$?
    RUN_PID=""
    return "$status"
}

stop_running_command() {
    local pid
    for pid in $RUN_PID $SQLSERVER_PID; do
        kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
    done
    RUN_PID=""
    SQLSERVER_PID=""
}

UP_ATTEMPTED=0
CERTS=""
# Runs once, on every exit path. INT and TERM only exit, so once `up` has
# been attempted this is the one place that calls `down`: a supervisor that
# sends TERM and then KILL after a grace period leaves only those seconds,
# and a second `down` would spend them twice. `-t 2` instead of Docker's
# 10-second default for the same reason. No `-v`: every VOLUME is a tmpfs.
# Further signals are ignored from here on: a supervisor may signal both
# `make` and this script, and a Ctrl-C can be followed by the supervisor's
# own TERM; either would otherwise end the script halfway through `down`
# and leave the certificates behind.
cleanup() {
    local status=$?
    trap - EXIT
    trap '' INT TERM HUP
    stop_running_command
    if [ "$UP_ATTEMPTED" = 1 ]; then
        say "stopping project $PROJECT"
        compose down -t 2 --remove-orphans 2>&1 | tee -a "$LOG"
    fi
    # Only a directory this run created is removed, whatever CERTS holds.
    case "$CERTS" in
        */berrydb-test-certs.?*) rm -rf "$CERTS" ;;
    esac
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# The TLS compose file cannot be read without BERRYDB_TLS_CERTS, `down`
# included, so the certificates exist before the first compose command and
# are removed only after the last.
# Before bash 5.3, macOS's bash 3.2 included, `cd ""` succeeds and stays in
# the current directory (bash 5.3 CHANGES: "a null pathname argument to `cd'
# is now an error"), so an unchecked empty result from mktemp would make
# CERTS the directory the run was started from, and the cleanup would
# remove it.
certs_dir="$(mktemp -d "${TMPDIR:-/tmp}/berrydb-test-certs.XXXXXX")" || certs_dir=""
[ -n "$certs_dir" ] && [ -d "$certs_dir" ] || { say "mktemp could not create a certificate directory"; exit 1; }
CERTS="$(cd "$certs_dir" && pwd -P)" || { say "cannot resolve $certs_dir"; exit 1; }
sh "$ROOT/Tests/docker/tls-tunnel/make-certs.sh" "$CERTS" || { say "make-certs.sh failed"; exit 1; }
export BERRYDB_TLS_CERTS="$CERTS"

table_rows() {
    printf '%s\n' "$SERVICE_TABLE" | sed "s|@CERTS@|$CERTS|"
}

# A run ended by KILL never reached its cleanup.
say "removing what an earlier run left in project $PROJECT"
compose down -t 2 --remove-orphans 2>&1 | tee -a "$LOG"

# Free memory, checked before a full run only. Containers of other projects
# share the memory Docker has; this script never stops them, it only names
# them.
mib_of() {
    # "1.5GiB" or "512MiB" or "300kB" to whole MiB.
    awk -v v="$1" 'BEGIN {
        n = v; sub(/[A-Za-z]+$/, "", n); u = substr(v, length(n) + 1)
        f["B"] = 1; f["kB"] = 1000; f["KiB"] = 1024; f["MB"] = 1000000; f["MiB"] = 1048576
        f["GB"] = 1000000000; f["GiB"] = 1073741824; f["TB"] = 1e12; f["TiB"] = 1099511627776
        printf "%d\n", n * (u in f ? f[u] : 1) / 1048576
    }'
}

container_usage() {
    # One "<MiB> <name>" line per running container, largest first.
    docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$@" 2>/dev/null |
        while read -r name used _; do
            printf '%s %s\n' "$(mib_of "$used")" "$name"
        done | sort -rn
}

project_usage() {
    local ids
    ids="$(compose ps -q 2>/dev/null)"
    [ -n "$ids" ] || return 0
    # shellcheck disable=SC2086
    say "memory used by project $PROJECT after $1: $(container_usage $ids | awk '{ s += $1 } END { print s + 0 }') MiB"
}

check_memory() {
    local total_bytes total used free
    total_bytes="$(docker info --format '{{.MemTotal}}')" || { say "docker info failed"; exit 1; }
    total=$((total_bytes / 1048576))
    used="$(container_usage | awk '{ s += $1 } END { print s + 0 }')"
    free=$((total - used))
    say "Docker memory: ${total} MiB total, ${used} MiB used by running containers, ~${free} MiB free (needs ${MIN_FREE_MIB})"
    if [ "$free" -lt "$MIN_FREE_MIB" ]; then
        say "not enough free memory for a full run; largest containers:"
        container_usage | head -5 | sed 's/^/  /' | tee -a "$LOG"
        exit 1
    fi
}

# Compose merges two services of the same name into one, with the ports and
# networks of both (see the header of Tests/docker/compose.yml), so a name
# used in both files is refused before anything starts.
check_service_names() {
    local main tls both duplicates
    main="$(docker compose -p "$PROJECT" -f "$MAIN_FILE" config --services | sort)" || exit 1
    tls="$(docker compose -p "$PROJECT" -f "$TLS_FILE" config --services | sort)" || exit 1
    both="$(compose config --services | sort)" || exit 1
    duplicates="$(comm -12 <(printf '%s\n' "$main") <(printf '%s\n' "$tls"))"
    if [ -n "$duplicates" ] || [ "$(printf '%s\n' "$both" | wc -l)" -ne "$(printf '%s\n%s\n' "$main" "$tls" | wc -l)" ]; then
        say "service names used in both compose files: $(echo $duplicates)"
        exit 1
    fi
    ALL_SERVICES="$both"
}

# A VOLUME without a tmpfs becomes an anonymous volume that `down` keeps
# (https://docs.docker.com/reference/cli/docker/compose/down/), one more
# per run.
check_tmpfs() {
    local id service image tmpfs volume missing=""
    for id in $(compose ps -q); do
        read -r service image tmpfs <<EOF
$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}} {{.Image}} {{range $p, $o := .HostConfig.Tmpfs}}{{$p}} {{end}}' "$id")
EOF
        for volume in $(docker image inspect --format '{{range $p, $v := .Config.Volumes}}{{$p}} {{end}}' "$image"); do
            case " $tmpfs " in
                *" $volume "*) ;;
                *) missing="$missing $service:$volume" ;;
            esac
        done
    done
    if [ -n "$missing" ]; then
        say "image VOLUME without a tmpfs in the compose file:$missing"
        exit 1
    fi
}

# sqld has no healthcheck command in its image; the driver's own
# endpoint answering 200 is the readiness signal.
wait_for_sqld() {
    local tries=0 code
    while [ "$tries" -lt 60 ]; do
        code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
            --data '{"requests":[{"type":"execute","stmt":{"sql":"SELECT 1"}},{"type":"close"}]}' \
            http://127.0.0.1:18080/v3/pipeline)"
        [ "$code" = 200 ] && return 0
        tries=$((tries + 1))
        sleep 1
    done
    say "sqld did not answer POST /v3/pipeline with 200 within 60 seconds"
    exit 1
}

# Exports the variables of the started services and unsets every other
# variable of the table.
export_variables() {
    local service variable value
    while read -r service variable value; do
        unset "$variable"
    done <<EOF
$(table_rows)
EOF
    EXPORTED=""
    while read -r service variable value; do
        case " $STARTED " in
            *" $service "*)
                export "$variable=$value"
                EXPORTED="$EXPORTED $variable"
                ;;
        esac
    done <<EOF
$(table_rows)
EOF
    EXPORTED="${EXPORTED# }"
    say "exported: $EXPORTED"
}

# What each started engine reports about itself, so a failure can
# be read against the exact server and FreeTDS versions it ran on.
version_of() {
    case "$1" in
        postgres16|postgres19|postgres)
            compose exec -T "$1" psql -U berry -d berrydb_test -tAc 'SELECT version()' ;;
        mysql84|mysql97|mysql2610|mysql)
            compose exec -T -e MYSQL_PWD=berrypass "$1" mysql -uroot -N -e 'SELECT VERSION()' ;;
        mariadb118|mariadb131)
            compose exec -T -e MYSQL_PWD=berrypass "$1" mariadb -uroot -N -e 'SELECT VERSION()' ;;
        mssql|mssql2025)
            compose exec -T "$1" sh -c '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -C -h -1 -Q "SET NOCOUNT ON; SELECT @@VERSION"' ;;
        mongo|mongo9)
            compose exec -T "$1" mongosh --quiet -u berry -p berrypass --authenticationDatabase admin --eval 'db.version()' ;;
        mongo-rs)
            compose exec -T mongo-rs mongosh --quiet --eval 'db.version()' ;;
        qdrant)
            curl -s --connect-timeout 2 --max-time 5 http://127.0.0.1:63339/ | grep -oE '"version" *: *"[^"]*"' ;;
        qdrant120)
            curl -s --connect-timeout 2 --max-time 5 http://127.0.0.1:63349/ | grep -oE '"version" *: *"[^"]*"' ;;
        elasticsearch)
            curl -s --connect-timeout 2 --max-time 5 http://127.0.0.1:19200/ | grep -oE '"number" *: *"[^"]*"' ;;
        elasticsearch96)
            curl -s --connect-timeout 2 --max-time 5 http://127.0.0.1:19210/ | grep -oE '"number" *: *"[^"]*"' ;;
        valkey92|valkey-busy|valkey)
            compose exec -T "$1" sh -c 'valkey-cli --tls --cacert /certs/ca.pem --sni valkey -h valkey INFO server 2>/dev/null || valkey-cli INFO server' | grep '^valkey_version' ;;
        sqld)
            compose exec -T sqld /bin/sqld --version ;;
        sshd|tls-bastion|ssh-keys|ssh-ecdsa-host|ssh-rsa-host|ssh-jump-edge|ssh-jump-inner|ssh-jump-target|ssh-rekey|ssh-old-openssh|ssh-codes)
            compose exec -T "$1" ssh -V ;;
        *)
            return 1 ;;
    esac
}

log_versions() {
    local service version
    say "freetds: $(brew list --versions freetds 2>/dev/null || echo 'not installed with Homebrew')"
    say "swift: $(swift --version 2>&1 | grep -m1 'Swift version')"
    compose images 2>&1 | tee -a "$LOG"
    for service in $STARTED; do
        version="$(version_of "$service" 2>&1 | tr -d '\r' | grep -v '^[[:space:]]*$' | head -3 | tr '\n' ' ')"
        [ -n "$version" ] && say "$service version: $version"
    done
}

# Whether the log shows that a suite or test ran: its start line, or the line
# with its result. `swift test` forwards the output of the test process in
# reads of at most 4096 bytes and drops a read that is not valid UTF-8 on its
# own, so a read that ends inside one of the multi-byte characters Swift
# Testing prints takes up to 8 KB of lines with it, without a message
# (https://github.com/swiftlang/swift-package-manager/issues/10636). Observed
# with Swift 6.4.4: two of six full runs lost lines, 81 start lines in one
# and 72 result lines in the other, and every test passed in both. The fix,
# pull request 10647 of that repository, is not in that toolchain; in a
# toolchain that has it the start line alone is enough again. A failed
# result counts as run as well: the exit status of `swift test` is what
# fails the run then.
# $1 is `Suite "<name>"` or `Test <name>`. A name ends in a quote or a
# parenthesis, so a longer name that starts the same way does not match.
ran_in_log() {
    grep -qF -e "$1 started" -e "$1 passed after " -e "$1 failed after " "$LOG"
}

# Full run only: the log is the only evidence that a suite or test ran.
check_full_log() {
    local failures="" name variable count suite line variables expected
    while read -r name; do
        if grep -qF "Suite \"$name\" skipped" "$LOG"; then
            failures="$failures
  skipped: $name"
        elif ! ran_in_log "Suite \"$name\""; then
            failures="$failures
  did not run: $name"
        fi
    done <<EOF
$REQUIRED_SUITES
EOF
    while read -r name; do
        if grep -qF "Test $name skipped" "$LOG"; then
            failures="$failures
  skipped: $name"
        elif ! ran_in_log "Test $name"; then
            failures="$failures
  did not run: $name"
        fi
    done <<EOF
$REQUIRED_TESTS
EOF

    # A parameterized suite whose argument list shrinks still passes, so each
    # family smoke suite must have run one case, and printed one version
    # line, for every server of its family this run exported. A variable is
    # matched together with the character after it, so that
    # BERRYDB_TEST_MYSQL does not also match BERRYDB_TEST_MYSQL97.
    while IFS='|' read -r suite line variables; do
        count=0
        expected=0
        for variable in $variables; do
            case " $EXPORTED " in *" $variable "*) ;; *) continue ;; esac
            expected=$((expected + 1))
            grep -qE "Test case passing .*→ $variable[ ,].*to reportsServerVersion\(server:\) started" "$LOG" &&
                count=$((count + 1))
            grep -qF -- "$line $variable: " "$LOG" || failures="$failures
  no $line line for $variable from $suite"
        done
        [ "$count" -eq "$expected" ] || failures="$failures
  $suite ran on $count servers, expected $expected"
    done <<EOF
$FAMILY_SMOKE
EOF
    # MariaDB answers the MySQL protocol under its own name; a MySQL server
    # behind a MariaDB variable would pass every check above.
    for variable in BERRYDB_TEST_MARIADB BERRYDB_TEST_MARIADB131; do
        case " $EXPORTED " in *" $variable "*) ;; *) continue ;; esac
        grep -E "^MySQLFamilySmokeTests VERSION\(\) $variable: .*MariaDB" "$LOG" >/dev/null ||
            failures="$failures
  no MariaDB VERSION() line for $variable from MySQL family smoke"
    done

    if [ -n "$failures" ]; then
        say "required suites did not run:$failures"
        return 1
    fi
    return 0
}

check_expected_labels() {
    local variable
    for variable in $EXPORTED; do
        grep -qE "Test case passing .*→ $variable[ ,].* started" "$LOG" && return 0
    done
    say "no test case named after $EXPORTED ran; the filter matched nothing, or the suite reads another variable"
    return 1
}

# A server that ended during the tests, or a test process that ended without
# its summary, explains failures that name neither. Reports only: the tests
# decide the result.
report_silent_ends() {
    local service id state code started ended
    while read -r service id state code; do
        # A service that only prepares another one ends with 0.
        case "$state $code" in "running "*|"exited 0"|" ") continue ;; esac
        say "server $service is not running: $state, exit code $code, $(docker inspect --format 'out of memory: {{.State.OOMKilled}}, at {{.State.FinishedAt}}' "$id" 2>&1)"
        compose logs --timestamps --tail 40 "$service" 2>&1 | tee -a "$LOG"
    done <<EOF
$(compose ps -a --format '{{.Service}} {{.ID}} {{.State}} {{.ExitCode}}' 2>/dev/null)
EOF
    started="$(grep -c 'Test run started\.' "$LOG")"
    ended="$(grep -cE 'Test run with [0-9]+ tests? .*(passed|failed) after' "$LOG")"
    [ "$started" -le "$ended" ] ||
        say "$((started - ended)) test process(es) without a summary: ended early, or swift test dropped the line (see ran_in_log)"
    if [ -s "$BERRYDB_EXIT_TRACE" ]; then
        say "test processes that something else ended (Tests/broken-pipe-guard):"
        tee -a "$LOG" < "$BERRYDB_EXIT_TRACE"
    fi
}

check_service_names
if [ -n "$SERVICES" ]; then
    for service in $SERVICES; do
        printf '%s\n' "$ALL_SERVICES" | grep -qxF "$service" || { say "no service named $service"; exit 2; }
    done
    STARTED="$SERVICES"
else
    check_memory
    STARTED="$(echo $ALL_SERVICES)"
    # A full run never sets the switch that enables the suites written to
    # hang a SQL Server connection on purpose.
    unset BERRYDB_TEST_SQLSERVER_HANG_PROBE
fi

say "starting: $STARTED"
UP_ATTEMPTED=1
# --build rebuilds the image of each service with a `build:` section, of
# which ssh-old-openssh is the only one. Without it compose starts the image
# an earlier run built, whatever its Dockerfile says now; with it, the build
# cache reuses every layer whose instruction and inputs are unchanged
# (https://docs.docker.com/reference/cli/docker/compose/up/,
# https://docs.docker.com/build/cache/). Observed with Docker 29.8.2 and
# Compose 5.5.0: a LABEL appended to the Dockerfile was on the started
# image, and the layers before it came from the cache.
if [ -n "$SERVICES" ]; then
    # shellcheck disable=SC2086
    run_logged compose up -d --wait --build $SERVICES || { say "compose up failed"; exit 1; }
else
    # Started together with every other server on a busy machine,
    # Elasticsearch missed its health check and SQL Server (emulated amd64)
    # exited, so these start first, alone.
    run_logged compose up -d --wait mssql mssql2025 elasticsearch elasticsearch96 ||
        { say "compose up failed"; exit 1; }
    run_logged compose up -d --wait --build || { say "compose up failed"; exit 1; }
fi
check_tmpfs
case " $STARTED " in *" sqld "*) wait_for_sqld ;; esac
export_variables
log_versions
project_usage "start"
export BERRYDB_EXIT_TRACE="$LOG.exit-trace"
rm -f "$BERRYDB_EXIT_TRACE"

if [ -n "$SERVICES" ]; then
    run_logged "$@"
    status=$?
    report_silent_ends
    if [ "$EXPECT_LABEL" = 1 ] && ! check_expected_labels; then
        [ "$status" -eq 0 ] && status=3
    fi
    exit "$status"
fi

# BerryMCPStdioTests runs in a process of its own and BerryUITests in several,
# as in CI (scripts/run-test-suite.sh, scripts/ui-test-parts.sh). The
# SQL Server suites run without parallelism: `.serialized` orders tests only
# within one suite and its children
# (https://github.com/swiftlang/swift-testing/blob/main/Sources/Testing/Testing.docc/Parallelization.md),
# and DB-Library's error and message handlers are process-global. The test
# process once exited with no summary while SQL Server tests ran concurrently;
# a lost connection did that by itself while the driver ran with DB-Library's
# default error handler (see SQLServerConformanceTests), so it says nothing
# against concurrent use, which has not been tried again. A suite that needs
# SQL Server has `SQLServer` in its name to be picked up here.
#
# They take about half of the time of all tests, so they run in their process
# while the others run in theirs. Everything is built first: SwiftPM locks the
# build folder for as long as the tests run, and --ignore-lock is safe only
# where nothing is built. Their output goes to a file of its own and joins the
# log at the end, so that no line of one process lands inside another's.
status=0
run_logged swift build --build-tests || { say "the build failed"; exit 1; }
sqlserver_log="$LOG.sqlserver"
set -m
swift test --skip-build --ignore-lock --filter SQLServer --no-parallel > "$sqlserver_log" 2>&1 </dev/null &
SQLSERVER_PID=$!
set +m
# Runs the tests that the options $@ choose. A failure does not stop the later
# parts, and the first one is the status of the run.
part() {
    run_logged swift test --skip-build --ignore-lock "$@" || { s=$?; [ "$status" -eq 0 ] && status=$s; }
}
ui_part() { part "$@" --skip SQLServer; }
part --skip BerryMCPStdioTests --skip SQLServer --skip "$ui_tests"
each_ui_part ui_part
part --filter BerryMCPStdioTests
wait "$SQLSERVER_PID" || { s=$?; [ "$status" -eq 0 ] && status=$s; }
SQLSERVER_PID=""
tee -a "$LOG" < "$sqlserver_log"
rm -f "$sqlserver_log"
project_usage "the tests"
report_silent_ends

check_full_log || { [ "$status" -eq 0 ] && status=1; }
exit "$status"
