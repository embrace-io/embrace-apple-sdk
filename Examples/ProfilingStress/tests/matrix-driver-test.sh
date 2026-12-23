#!/usr/bin/env bash
#
# Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
#
# Checks `run.sh A3 matrix` without a device or Xcode: the plan and its counts (--dry-run), option normalisation, and,
# through run.sh's PROFHARNESS_MATRIX_RUN and PROFHARNESS_SUMMARIZE hooks with a fake runner and a fake exclusion check,
# the retry, failed runs, exclusions in matrix.json, resuming, fresh attempt directories, refusing another device's
# matrix, and stopping after failed runs in a row. Runs in any bash 3.2 or later shell, on Linux or a Mac:
#
#     Examples/ProfilingStress/tests/matrix-driver-test.sh
#
# Exits 0 when every check passes, 1 when one fails.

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

# True when the command fails; its output is dropped.
fails() { # command...
    ! "$@" >/dev/null 2>&1
}

# The manifest's line for a run (run.sh writes one line per run).
manifest_run() { # out id
    grep -F "\"id\": \"$2\"" "$1/matrix.json"
}

# A fake run.sh: logs the run and its attempt directory, then writes a run.json and a report, or for the runs named in
# FAKE_FAIL_ALWAYS (and in FAKE_FAIL_ONCE on their first attempt) a run.json with no report.
cat >"$WORK/runner.sh" <<'EOF'
#!/usr/bin/env bash
out="" engine=on interval=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --out) out=$2; shift 2 ;;
        --engine) engine=$2; shift 2 ;;
        --interval-ms) interval=$2; shift 2 ;;
        *) shift ;;
    esac
done
id=$(basename "$(dirname "$out")")
number=${id%%-*}
echo "$id $(basename "$out") $engine $interval" >>"$FAKE_LOG"
mkdir -p "$out/001-frameLoad/reports"
if [[ " ${FAKE_FAIL_ALWAYS:-} " == *" $number "* || (" ${FAKE_FAIL_ONCE:-} " == *" $number "* && $(basename "$out") == attempt-1) ]]; then
    printf '{\n  "result": "crash",\n  "report": null,\n  "detail": "ended without a report"\n}\n' >"$out/001-frameLoad/run.json"
    exit 1
fi
echo "{\"fake\": \"$id\"}" >"$out/001-frameLoad/reports/r.json"
printf '{\n  "result": "pass",\n  "report": "reports/r.json",\n  "detail": null\n}\n' >"$out/001-frameLoad/run.json"
EOF
# A fake exclusion check: run 006's report is excluded.
cat >"$WORK/summarize.sh" <<'EOF'
#!/usr/bin/env bash
[[ $1 == --a3-exclusions ]] || exit 2
if grep -q '"006-' "$2"; then echo "Low Power Mode was on"; fi
exit 0
EOF
chmod +x "$WORK/runner.sh" "$WORK/summarize.sh"
export PROFHARNESS_MATRIX_RUN="$WORK/runner.sh" PROFHARNESS_SUMMARIZE="$WORK/summarize.sh"

# MARK: The plan

plan=$("$RUN_SH" A3 matrix --dry-run)
check "default plan: 48 runs, 18 off, 15 per interval" contains "$plan" "48 runs in 3 group(s): 18 engine-off, 30 engine-on (15 at 100 ms, 15 at 10 ms)"
order=$(grep -Eo '0(0[1-7])-120hz-load30-[a-z0-9]+' <<<"$plan" | sed 's/^0..-120hz-load30-//' | tr '\n' ' ')
check "first group: off 100 10 off 10 100 off" [ "$order" = "off 100ms 10ms off 10ms 100ms off " ]
check "an on-run's neighbours are the off-runs either side of its block" contains "$(grep '005-120hz-load30-10ms' <<<"$plan")" "004 and 007"
full=$("$RUN_SH" A3 matrix --rates 120,60 --dry-run)
check "full matrix: 96 runs" contains "$full" "96 runs in 6 group(s): 36 engine-off, 60 engine-on (30 at 100 ms, 30 at 10 ms)"
check "full matrix: 60 Hz after 120 Hz" contains "$full" "096-60hz-load85-off"
normalised=$("$RUN_SH" A3 matrix --rates 0120 --loads 030,60.50 --intervals 010 --reps 1 --dry-run)
check "values are normalised (0120, 030, 60.50, 010)" contains "$normalised" "005-120hz-load60.5-10ms"
check "a value given twice after normalising is refused" fails "$RUN_SH" A3 matrix --loads 60,060 --dry-run

# MARK: Running, retrying, failing, excluding

out="$WORK/matrix"
export FAKE_LOG="$WORK/log1" FAKE_FAIL_ONCE=003 FAKE_FAIL_ALWAYS=005
"$RUN_SH" A3 matrix --sim SIM-1 --loads 30 --reps 3 --cooldown 0 --out "$out" >/dev/null 2>&1
status=$?
check "a failed run makes the exit status 1" [ "$status" = 1 ]
check "every planned run was tried" [ "$(cut -d' ' -f1 "$WORK/log1" | sort -u | wc -l | tr -d ' ')" = 10 ]
check "a run without a report is retried once" contains "$(manifest_run "$out" 003-120hz-load30-10ms)" '"status": "completed", "attempts": 2, "result": "pass", "report": "runs/003-120hz-load30-10ms/attempt-2/'
check "a run without a report after the retry is failed" contains "$(manifest_run "$out" 005-120hz-load30-10ms)" '"status": "failed", "attempts": 2'
check "an exclusion is recorded" contains "$(manifest_run "$out" 006-120hz-load30-100ms)" '"excluded": true, "exclusions": ["Low Power Mode was on"]'
check "the planned options are recorded" contains "$(manifest_run "$out" 002-120hz-load30-100ms)" '"scenarioOptions": {"loadPercent": "30", "rateHz": "120", "warmupSeconds": "10"}'
check "the off-run neighbours are recorded" contains "$(manifest_run "$out" 002-120hz-load30-100ms)" '"offNeighbours": ["001-120hz-load30-off", "004-120hz-load30-off"]'

# MARK: Resuming

export FAKE_LOG="$WORK/log2" FAKE_FAIL_ONCE="" FAKE_FAIL_ALWAYS=""
"$RUN_SH" A3 matrix --sim SIM-1 --loads 30 --reps 3 --cooldown 0 --out "$out" >/dev/null 2>&1
status=$?
check "resuming runs only the failed run, in a fresh attempt" [ "$(cat "$WORK/log2")" = "005-120hz-load30-10ms attempt-3 on 10" ]
check "the resumed matrix exits 0" [ "$status" = 0 ]
check "the resumed run is completed" contains "$(manifest_run "$out" 005-120hz-load30-10ms)" '"status": "completed", "attempts": 3'
check "another device's resume is refused" fails "$RUN_SH" A3 matrix --sim SIM-2 --loads 30 --reps 3 --cooldown 0 --out "$out"

# An invocation interrupted during a try leaves its attempt directory and no state; the next try starts past it.
fresh="$WORK/interrupted"
mkdir -p "$fresh/runs/001-120hz-load30-off/attempt-1"
export FAKE_LOG="$WORK/log3"
"$RUN_SH" A3 matrix --sim SIM-1 --loads 30 --intervals 100 --reps 1 --cooldown 0 --out "$fresh" >/dev/null 2>&1
check "a try never reuses a left-over attempt directory" [ "$(head -n 1 "$WORK/log3")" = "001-120hz-load30-off attempt-2 off " ]

# MARK: Stopping

export FAKE_LOG="$WORK/log4" FAKE_FAIL_ALWAYS="002 003 004"
"$RUN_SH" A3 matrix --sim SIM-1 --loads 30 --reps 3 --cooldown 0 --out "$WORK/stopping" >/dev/null 2>&1
status=$?
check "3 failed runs in a row stop the matrix with status 1" [ "$status" = 1 ]
check "no run is tried after the stop" fails grep -q "^005-" "$WORK/log4"

if ((FAILURES > 0)); then
    echo "$FAILURES check(s) failed"
    exit 1
fi
echo "all checks passed"
