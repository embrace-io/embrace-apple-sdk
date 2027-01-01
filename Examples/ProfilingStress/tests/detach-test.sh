#!/usr/bin/env bash
#
# Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
#
# Checks `run.sh <app> <scenario> --device <udid> --detach` without a device or Xcode, against a fake xcrun on PATH
# (and a fake PlistBuddy through run.sh's PLISTBUDDY): the launch without --console, the contract in its environment,
# and its pid (from the launch, a fallback key checked against the executable, or the executable alone), polling
# until the app exits, the report copied and judged, timeouts terminating the app (and killing it when terminate
# doesn't), a .deadlock marker, a run with no report, a failed launch, failed and malformed polls, the option's
# refusals, and the --console path left as it was. Needs jq. Runs in any bash 3.2 or later shell, on Linux or a Mac:
#
#     Examples/ProfilingStress/tests/detach-test.sh
#
# Exits 0 when every check passes, 1 when one fails. The two timeout cases wait run.sh's 5 s kill grace each.

set -uo pipefail

RUN_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/run.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAILURES=0

check() { # description command...
    local description=$1
    shift
    if "$@"; then
        echo "ok: $description"
    else
        echo "FAIL: $description"
        FAILURES=$((FAILURES + 1))
    fi
}

contains() { # text needle
    [[ $1 == *"$2"* ]]
}

lacks() { # text needle
    [[ $1 != *"$2"* ]]
}

command -v jq >/dev/null 2>&1 || { echo "detach-test.sh needs jq"; exit 1; }

mkdir -p "$WORK/bin" "$WORK/Fake.app"
: >"$WORK/Fake.app/Info.plist"
cat >"$WORK/plistbuddy" <<'EOF'
#!/usr/bin/env bash
case $2 in
    "Print :CFBundleIdentifier") echo io.embrace.profiling.Fake ;;
    "Print :CFBundleExecutable") echo Fake ;;
    "Print :DTPlatformName") echo iphoneos ;;
esac
EOF
# The fake xcrun: logs every devicectl call to $FAKE_STATE/calls and answers
#   device process launch     with FAKE_LAUNCH_PID (4242) in --json-output, under FAKE_PID_KEY's shape (`process`,
#                             `other` or `none`), saving --environment-variables to $FAKE_STATE/environment.json;
#                             or failing with status 3 when FAKE_LAUNCH_FAIL is set;
#   device info processes     with launchd, the app as FAKE_APP_PID (4242; executable .../Fake.app/Fake) for
#                             FAKE_ALIVE polls (a number, or `always`) until terminated, and FAKE_LAUNCH_PID as another
#                             executable when it differs; failing when FAKE_INFO_FAIL is set or the poll's number is in
#                             FAKE_INFO_FAIL_AT; with FAKE_INFO_SHAPE `empty` or `missing`, no running processes;
#   device copy from          with FAKE_REPORT in the destination's profiling-reports/: a report, a .deadlock marker
#                             or nothing;
#   device process terminate  by ending the process, unless FAKE_IGNORE_TERM is set and it isn't --kill.
cat >"$WORK/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
[[ $1 == devicectl ]] || exit 1
shift
echo "$*" >>"$FAKE_STATE/calls"
json="" destination="" environment=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    case ${args[$i]} in
        --json-output) json=${args[$((i + 1))]} ;;
        --destination) destination=${args[$((i + 1))]} ;;
        --environment-variables) environment=${args[$((i + 1))]} ;;
    esac
done
launch_pid=${FAKE_LAUNCH_PID:-4242}
app_pid=${FAKE_APP_PID:-4242}
case "$1 $2 $3" in
    "list devices "*) echo "Fake Phone      FAKE-UDID   available" ;;
    "device install app") ;;
    "device process launch")
        [[ " $* " == *" --console "* ]] && exit 0
        echo 0 >"$FAKE_STATE/polls"
        rm -f "$FAKE_STATE/terminated"
        printf '%s\n' "$environment" >"$FAKE_STATE/environment.json"
        [[ -z ${FAKE_LAUNCH_FAIL:-} ]] || exit 3
        case ${FAKE_PID_KEY:-process} in
            process) echo "{\"info\": {\"outcome\": \"success\"}, \"result\": {\"process\": {\"processIdentifier\": $launch_pid}}}" >"$json" ;;
            other) echo "{\"info\": {\"outcome\": \"success\"}, \"result\": {\"launched\": {\"processIdentifier\": $launch_pid}}}" >"$json" ;;
            none) echo '{"info": {"outcome": "success"}, "result": {}}' >"$json" ;;
        esac
        ;;
    "device info processes")
        polls=$(($(cat "$FAKE_STATE/polls") + 1))
        echo "$polls" >"$FAKE_STATE/polls"
        [[ -z ${FAKE_INFO_FAIL:-} && " ${FAKE_INFO_FAIL_AT:-} " != *" $polls "* ]] || exit 1
        case ${FAKE_INFO_SHAPE:-} in
            empty) echo '{"result": {"runningProcesses": []}}' >"$json"; exit 0 ;;
            missing) echo '{"info": {"outcome": "failed"}, "result": {}}' >"$json"; exit 0 ;;
        esac
        list='{"processIdentifier": 1, "executable": "file:///sbin/launchd"}'
        if [[ $launch_pid != "$app_pid" ]]; then list+=", {\"processIdentifier\": $launch_pid, \"executable\": \"file:///usr/libexec/decoy\"}"; fi
        if [[ ! -f $FAKE_STATE/terminated && (${FAKE_ALIVE:-0} == always || $polls -le ${FAKE_ALIVE:-0}) ]]; then
            list+=", {\"processIdentifier\": $app_pid, \"executable\": \"file:///private/var/containers/Bundle/Application/0A1B/Fake.app/Fake\"}"
        fi
        echo "{\"result\": {\"runningProcesses\": [$list]}}" >"$json"
        ;;
    "device copy from")
        mkdir -p "$destination/profiling-reports"
        now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
        case ${FAKE_REPORT:-none} in
            report) printf '{"outcome":"completed","passed":true,"run":{"scenario":"idle","startedAt":"%s"}}\n' "$now" >"$destination/profiling-reports/idle.json" ;;
            deadlock) echo 'PROFHARNESS_DEADLOCK {"outcome":"deadlock","scenario":"idle"}' >"$destination/profiling-reports/idle.deadlock" ;;
        esac
        ;;
    "device process terminate")
        if [[ -z ${FAKE_IGNORE_TERM:-} || " $* " == *" --kill "* ]]; then touch "$FAKE_STATE/terminated"; fi
        ;;
esac
exit 0
EOF
chmod +x "$WORK/plistbuddy" "$WORK/bin/xcrun"
export PATH="$WORK/bin:$PATH" PLISTBUDDY="$WORK/plistbuddy" PROFHARNESS_DETACH_POLL=0.2

# Runs `run.sh Fake.app idle` with the given options and fake settings (NAME=value words before `--`) into a fresh
# directory; sets OUT, STATUS, RECORD (run.json), CONSOLE and CALLS.
run_case() { # [NAME=value...] -- options...
    local -a settings=()
    while [[ $1 != -- ]]; do settings+=("$1"); shift; done
    shift
    OUT=$(mktemp -d "$WORK/out.XXXXXX")
    export FAKE_STATE="$OUT.state"
    mkdir -p "$FAKE_STATE"
    : >"$FAKE_STATE/calls"
    # ${a[@]+...}: bash 3.2 calls an empty array unbound under set -u.
    env FAKE_ALIVE=0 FAKE_REPORT=none ${settings[@]+"${settings[@]}"} "$RUN_SH" "$WORK/Fake.app" idle --out "$OUT" "$@" >"$OUT.log" 2>&1
    STATUS=$?
    RECORD=$(cat "$OUT"/*/run.json 2>/dev/null)
    CONSOLE=$(cat "$OUT"/*/console.log 2>/dev/null)
    CALLS=$(cat "$FAKE_STATE/calls")
}

result() { jq -r .result <<<"$RECORD"; }

# MARK: A normal exit

run_case FAKE_ALIVE=2 FAKE_REPORT=report -- --device FAKE-UDID --duration 5 --timeout 30 --detach
check "normal exit: the run passes" [ "$(result)" = pass ]
check "normal exit: exit status 0" [ "$STATUS" = 0 ]
check "normal exit: the report is collected" [ "$(jq -r .report <<<"$RECORD")" = reports/idle.json ]
check "normal exit: run.json records the detached launch" [ "$(jq -r .launch <<<"$RECORD")" = detached ]
check "normal exit: the launch has no --console and asks for JSON" \
    contains "$(grep '^device process launch' <<<"$CALLS")" "--device FAKE-UDID --terminate-existing --environment-variables"
check "normal exit: ... writes its JSON to a file and names the bundle last" \
    contains "$(grep '^device process launch' <<<"$CALLS")" "--json-output $OUT/001-idle/launch.devicectl.txt io.embrace.profiling.Fake"
check "normal exit: ... and no --console" lacks "$(grep '^device process launch' <<<"$CALLS")" "--console"
check "normal exit: polled until the process was gone" [ "$(grep -c '^device info processes' <<<"$CALLS")" = 3 ]
check "normal exit: nothing terminated" lacks "$CALLS" "process terminate"
check "normal exit: console.log says the run was detached" contains "$CONSOLE" "launched detached"
check "normal exit: console.log has the pid and the exit" contains "$CONSOLE" "pid 4242 exited"
check "normal exit: console.log has no literal console-line tokens" lacks "$CONSOLE" "PROFHARNESS_"
check "normal exit: no JSON beside run.json for summarize to trip on" [ "$(cd "$OUT" && find . -name '*.json' -not -path '*/reports/*')" = ./001-idle/run.json ]
check "normal exit: devicectl's launch output is kept" [ -s "$OUT/001-idle/launch.devicectl.txt" ]
check "normal exit: the note line says detached" contains "$(cat "$OUT.log")" "idle on Fake Phone (detached)"

# MARK: Timeouts

run_case FAKE_ALIVE=always -- --device FAKE-UDID --duration 1 --timeout 2 --detach
check "timeout: the run times out" [ "$(result)" = timeout ]
check "timeout: exit status 1" [ "$STATUS" = 1 ]
check "timeout: terminate is called with the pid" contains "$CALLS" "device process terminate --device FAKE-UDID --pid 4242"
check "timeout: no --kill when terminate worked" lacks "$CALLS" "--kill"
check "timeout: detail" [ "$(jq -r .detail <<<"$RECORD")" = "no report within 2s" ]

run_case FAKE_ALIVE=always FAKE_REPORT=report -- --device FAKE-UDID --duration 1 --timeout 2 --detach
check "timeout after a passing report: timeout" [ "$(result)" = timeout ]
check "timeout after a passing report: detail" [ "$(jq -r .detail <<<"$RECORD")" = "still running 2s after the start, after a passing report" ]

run_case FAKE_ALIVE=always FAKE_IGNORE_TERM=1 -- --device FAKE-UDID --duration 1 --timeout 2 --detach
check "timeout, terminate ignored: --kill follows" contains "$CALLS" "device process terminate --device FAKE-UDID --pid 4242 --kill"
check "timeout, terminate ignored: console.log says it was killed" contains "$CONSOLE" "terminated, then killed"

# MARK: Verdicts without a console

run_case FAKE_ALIVE=1 FAKE_REPORT=deadlock -- --device FAKE-UDID --timeout 30 --detach
check "a .deadlock marker and no report: deadlock" [ "$(result)" = deadlock ]

run_case FAKE_ALIVE=1 -- --device FAKE-UDID --timeout 30 --detach
check "no report: a crash" [ "$(result)" = crash ]
check "no report: the detail says detached" contains "$(jq -r .detail <<<"$RECORD")" "launched detached: no console output"

run_case FAKE_LAUNCH_FAIL=1 -- --device FAKE-UDID --timeout 30 --detach
check "failed launch: noReport" [ "$(result)" = noReport ]
check "failed launch: the detail gives devicectl's status" contains "$(jq -r .detail <<<"$RECORD")" "the launch failed (devicectl status 3)"
check "failed launch: no polling" lacks "$CALLS" "info processes"

# MARK: Polls

run_case FAKE_INFO_FAIL=1 FAKE_REPORT=report -- --device FAKE-UDID --timeout 3 --detach
check "failed polls: polling stops after 3 in a row" [ "$(grep -c '^device info processes' <<<"$CALLS")" = 3 ]
check "failed polls: console.log says why" contains "$CONSOLE" "stopped polling after 3 failed polls in a row"
check "failed polls: the timeout is waited out" contains "$CONSOLE" "after 3s"
check "failed polls: the report is still collected" [ "$(result)" = pass ]

run_case FAKE_INFO_FAIL=1 -- --device FAKE-UDID --timeout 2 --detach
check "failed polls and no report: noReport, not crash" [ "$(result)" = noReport ]
check "failed polls and no report: the detail says why" contains "$(jq -r .detail <<<"$RECORD")" "stopped polling after 3 failed polls in a row"

run_case FAKE_INFO_SHAPE=empty FAKE_REPORT=report -- --device FAKE-UDID --timeout 2 --detach
check "an empty running list is a failed poll, not an exit" contains "$CONSOLE" "stopped polling after 3 failed polls in a row"
run_case FAKE_INFO_SHAPE=missing FAKE_REPORT=report -- --device FAKE-UDID --timeout 2 --detach
check "a missing running list is a failed poll, not an exit" contains "$CONSOLE" "stopped polling after 3 failed polls in a row"
check "... and the log says so" grep -q "has no running processes" "$OUT/001-idle/devicectl-detached.log"

run_case FAKE_ALIVE=6 FAKE_INFO_FAIL_AT="1 2 4 5" FAKE_REPORT=report -- --device FAKE-UDID --timeout 30 --detach
check "a failure that recovers resets the count" contains "$CONSOLE" "pid 4242 exited"
check "... polling on to the exit" [ "$(grep -c '^device info processes' <<<"$CALLS")" = 7 ]

# MARK: Finding the pid

run_case FAKE_ALIVE=1 FAKE_REPORT=report FAKE_PID_KEY=other -- --device FAKE-UDID --timeout 30 --detach
check "a fallback-key pid whose executable is the app's is followed" contains "$CONSOLE" "following pid 4242"

run_case FAKE_ALIVE=2 FAKE_REPORT=report FAKE_PID_KEY=other FAKE_LAUNCH_PID=777 FAKE_APP_PID=4343 -- --device FAKE-UDID --timeout 30 --detach
check "a fallback-key pid of another executable is replaced by the app's" contains "$CONSOLE" "found the app as pid 4343 by its executable"
check "... which is followed to its exit" contains "$CONSOLE" "pid 4343 exited"

run_case FAKE_ALIVE=2 FAKE_REPORT=report FAKE_PID_KEY=none FAKE_APP_PID=4343 -- --device FAKE-UDID --timeout 30 --detach
check "no pid in the launch output: found by the executable" contains "$CONSOLE" "found the app as pid 4343 by its executable"
check "... and the run passes" [ "$(result)" = pass ]

run_case FAKE_PID_KEY=none -- --device FAKE-UDID --timeout 2 --detach
check "no pid anywhere and no report: a timeout, not a crash" [ "$(result)" = timeout ]
check "... saying why" contains "$(jq -r .detail <<<"$RECORD")" "found no pid for the app"
check "... after looking by the executable 3 times" [ "$(grep -c '^device info processes' <<<"$CALLS")" = 3 ]

# MARK: The contract

run_case FAKE_ALIVE=1 FAKE_REPORT=report -- --device FAKE-UDID --duration 5 --interval-ms 10 --timeout 30 --detach
environment="$FAKE_STATE/environment.json"
check "the environment carries the contract" \
    [ "$(jq -r '[.PROF_SCENARIO, .PROF_EXIT_WHEN_DONE, .PROF_DURATION, .PROF_INTERVAL_MS] | join(" ")' "$environment")" = "idle YES 5 10" ]
check "... and the run's own report root" [ "$(jq -r '.PROF_REPORT_DIR | startswith("profharness-runs/")' "$environment")" = true ]

# MARK: Refusals

run_case -- --detach
check "--detach without --device is refused" [ "$STATUS" = 2 ]
check "... saying why" contains "$(cat "$OUT.log")" "--detach needs --device"
run_case -- --sim SIM-UDID --detach
check "--detach with --sim is refused" [ "$STATUS" = 2 ]
"$RUN_SH" A3 matrix --dry-run --detach >"$WORK/matrix.log" 2>&1
check "the A3 matrix doesn't take --detach" [ $? = 2 ]

# MARK: The --console path

run_case FAKE_REPORT=report -- --device FAKE-UDID --timeout 30
check "without --detach: launched with --console" \
    contains "$(grep '^device process launch' <<<"$CALLS")" "--device FAKE-UDID --console --terminate-existing --environment-variables"
check "without --detach: no polling" lacks "$CALLS" "info processes"
check "without --detach: run.json has no launch field" [ "$(jq -r 'has("launch")' <<<"$RECORD")" = false ]
check "without --detach: the run passes on the copied report" [ "$(result)" = pass ]

if ((FAILURES > 0)); then
    echo "$FAILURES check(s) failed"
    exit 1
fi
echo "all checks passed"
