#!/usr/bin/env bash
#
# Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
#
# Drives the profiling stress apps (Examples/ProfilingStress/README.md): runs an app's scenarios through the app
# contract on a simulator, a device or macOS and collects the reports; builds the harness as an XCFramework for the
# cross-platform apps; and turns a directory of reports into one table.
#
#   run.sh <app> <scenario|all> [--sim <udid> | --device <udid>] [--repeat n] [--duration s] [--interval-ms n]
#          [--storage memory|file] [--config <json>] [--crash-kind sigkill|abort] [--seed n]
#          [--worker-policy realtime|interactive] [--engine on|off] [--scenario-options <json>]
#          [--load <percent>] [--rate <hz>] [--timeout s] [--out <dir>]
#   run.sh build-xcframework [--out <dir>] [--platforms ios,ios-simulator,tvos,tvos-simulator,macos]
#   run.sh summarize <dir> [--json] [--known-finding <scenario>]...
#   run.sh scenarios [A2|A3]
#
# Run `run.sh --help` for the details.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
HARNESS_DIR="$SCRIPT_DIR/ProfilingHarness"
HARNESS_WORKSPACE="$HARNESS_DIR/.swiftpm/xcode/package.xcworkspace"

# The harness's built-in scenarios, in BuiltInScenarios.all's order (ReportSummaryTests checks they match). `all`
# runs them in this order, so crashMidSession is followed by the recoverCheck that recovers its session.
BUILTIN_SCENARIOS=(idle marker runtimeMarker lockStorm cpuContention lifecycle crashMidSession recoverCheck memoryPressure)

# A2's own scenarios, in A2Scenarios.all's order (A2ScenariosTests checks they match). `run.sh A2 all` runs them after
# the built-in ones.
A2_SCENARIOS=(asyncMarker asyncLongSync asyncBody taskGroup asyncStream actorHop viewGraph observation observationFallback realistic)

# A3's own scenarios, in A3Scenarios.all's order (A3ScenariosTests checks they match). `run.sh A3 all` runs them after
# the built-in ones.
A3_SCENARIOS=(frameLoad frameLoadFile sampleAlignment lowPower burstLoad)

# Seconds a run may take beyond its duration before run.sh stops it, and then to stop on SIGTERM before SIGKILL.
TIMEOUT_MARGIN=120
KILL_GRACE=5

# Seconds to wait for a crash report after a crash or a deadlock: ReportCrash writes it after the process is gone.
CRASH_REPORT_WAIT=10

# How far a device's clock may be behind this Mac's when run.sh checks that a report is from the run.
DEVICE_CLOCK_SLACK=60

usage() {
    cat <<'EOF'
usage:
  run.sh <app> <scenario|all> [options]   install and launch <app> with the app contract, once per run, and
                                          collect each run's report, console and crash report into --out
  run.sh build-xcframework [options]      build ProfilingHarnessKit.xcframework: the engine and the harness as
                                          one dynamic framework with the C ABI header, for the cross-platform apps
  run.sh summarize <dir> [--json] [--known-finding <scenario>]...
                                          one table of every report under <dir>: architecture x scenario x device;
                                          a failing report of a --known-finding scenario doesn't count against
                                          its exit status
  run.sh scenarios [A2|A3]                list the built-in scenarios, and with A2 or A3 then the app's own

<app> is one of:
  SampleApp           the sample app in SampleApp/, built into $PROFHARNESS_DERIVED_DATA (default <repo>/DerivedData)
                      as the README says (Debug or Release, iphonesimulator or iphoneos)
  A2                  stress app A2 (SwiftUI and Swift concurrency) in A2-SwiftUIConcurrency/, built the same way
  A3                  stress app A3 (a 120 Hz Metal game loop) in A3-GameLoop/, built the same way
  path/to/Some.app    an app bundle: iOS or tvOS for --sim and --device, a macOS app otherwise
  path/to/executable  a macOS executable, run directly

<scenario> is a scenario name (built-in or the app's own), or `all` for every built-in scenario in order, followed
for A2 and A3 by the app's own.

Run options:
  --sim <udid>          run on this simulator, booting it if needed (default: the booted one, for an iOS or tvOS app)
  --device <udid>       run on this device through devicectl (the app must be signed for it)
  --repeat <n>          run the scenario n times; crashMidSession and recoverCheck run as pairs, crashMidSession
                        then recoverCheck, n times
  --duration <s>        -ProfDuration (the harness default is 10)
  --interval-ms <n>     -ProfIntervalMs
  --storage memory|file -ProfStorage
  --config <json>       -ProfConfig, any ProfilingConfiguration field
  --crash-kind <kind>   -ProfCrashKind sigkill|abort, for crashMidSession
  --seed <n>            -ProfSeed
  --worker-policy <p>   -ProfWorkerPolicy realtime|interactive: how the engine's worker is scheduled, to compare
                        policies (default: none, so the engine runs its default, realtime)
  --engine on|off       -ProfEngine: off runs the scenario, the watchdog and the checks without starting the engine,
                        the baseline an engine-on run is compared with (default: on); not for crashMidSession,
                        recoverCheck or lifecycle, which need the engine's session (`all` leaves them out)
  --scenario-options <json>
                        -ProfScenarioOptions, the scenario's own options (A3: loadPercent, rateHz, sprites,
                        warmupSeconds); a key the scenario doesn't take fails the run
  --load <percent>      A3: the frame loop's load, above 0 and up to 200, as {"loadPercent": "<percent>"} in
                        -ProfScenarioOptions
  --rate <hz>           A3: the frame rate asked for, as {"rateHz": <hz>} in -ProfScenarioOptions
  --warmup <s>          A3: seconds of warm-up, run but not measured, during which the load is calibrated against the
                        running clock, as {"warmupSeconds": "<s>"} in -ProfScenarioOptions (on a device: 5 or more)
                        (scenario options go to every scenario of the invocation, and the built-in ones take none,
                        so pass them with one of A3's scenarios rather than `all`)
  --timeout <s>         stop a run after this many seconds (default: the duration plus 120, for the launch and the
                        teardown, which don't grow with the duration)
  --out <dir>           where runs go (default: Examples/ProfilingStress/out/<UTC time>); one directory per run

build-xcframework options:
  --out <dir>           where the archives and the framework go (default: Examples/ProfilingStress/out/xcframework)
  --platforms <list>    comma-separated: ios, ios-simulator, tvos, tvos-simulator, macos (default: ios,ios-simulator)

Examples:
  run.sh SampleApp all --sim <udid> --duration 10 --interval-ms 10
  run.sh A2 realistic --sim <udid> --duration 30 --interval-ms 10
  run.sh A3 frameLoad --device <udid> --duration 30 --interval-ms 10 --load 85 --rate 60
  run.sh A3 frameLoad --device <udid> --duration 130 --interval-ms 10 --engine off \
                        --scenario-options '{"loadPercent": 85, "rateHz": 120, "warmupSeconds": 10}'
  run.sh SampleApp idle --device <udid> --duration 1000 --interval-ms 10
                        a long run: about 100,000 samples, for the suspension tail (the report's p99.9); stopped
                        if still going after 1,121 s
  run.sh summarize Examples/ProfilingStress/out/<run>

Exit status: 0 when every run passed (crashMidSession killing itself on purpose counts as a pass), 1 when one
did not, 2 for a usage or setup error.
EOF
}

die() {
    echo "run.sh: $*" >&2
    exit 2
}

note() {
    echo "run.sh: $*" >&2
}

is_uint() {
    [[ $1 =~ ^[0-9]+$ ]]
}

is_number() {
    [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]
}

# Dies unless option $1 has a value ($2 is the count of arguments left, from the option on) of the kind $4: any,
# uint, positive, number, or a |-separated list of words.
check_value() { # option argc value kind
    [[ $2 -ge 2 ]] || die "$1 needs a value"
    case $4 in
        any) ;;
        uint) is_uint "$3" || die "$1 needs a whole number, not '$3'" ;;
        positive) if ! is_uint "$3" || ((10#$3 == 0)); then die "$1 needs a positive whole number, not '$3'"; fi ;;
        number) is_number "$3" || die "$1 needs a number of seconds, not '$3'" ;;
        *) [[ "|$4|" == *"|$3|"* ]] || die "$1 needs one of ${4//|/, }, not '$3'" ;;
    esac
}

# A JSON string literal for $1.
json_string() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '"%s"' "$s"
}

# A JSON string literal for $1, or null when it is empty.
json_string_or_null() {
    if [[ -n $1 ]]; then json_string "$1"; else printf 'null'; fi
}

utc_now() {
    date -u +%Y-%m-%dT%H:%M:%SZ
}

# The UTC time $1 seconds since the epoch, as utc_now writes it (BSD date, then GNU and busybox date).
utc_at() {
    date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

# A whole number from an option, in base 10 whatever its leading zeros (bash reads 08 as bad octal).
decimal() {
    echo $((10#$1))
}

# The first value of a string or boolean field in a report, read without a JSON parser (macOS has none a script
# can count on for a report's 64-bit seeds): a report is written with sorted keys, so `outcome` and `passed` are
# the top-level fields, and `scenario`, `startedAt` and `createdAt` come from `run` and the top level, the only
# objects with those keys. A key inside a string value is escaped and doesn't match. `run.sh summarize` decodes the
# report properly; this is only for run.sh's own verdict.
report_field() { # key file
    grep -Eo "\"$1\" ?: ?(\"[^\"\\\\]*\"|true|false)" "$2" | head -n 1 | sed -E 's/^"[^"]+" ?: ?"?([^"]*)"?$/\1/' || true
}

# True when the file holds one complete JSON object: it ends in its closing brace, with every string closed and
# every bracket matched. A console line cut short by a crash fails this.
json_complete() { # file
    awk '
        {
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (in_string) {
                    if (escaped) escaped = 0
                    else if (c == "\\") escaped = 1
                    else if (c == "\"") in_string = 0
                    continue
                }
                if (c == "\"") in_string = 1
                else if (c == "{" || c == "[") { depth++; opened = 1 }
                else if (c == "}" || c == "]") { depth--; if (depth < 0) bad = 1 }
                if (c != " " && c != "\t" && c != "\r") last = c
            }
        }
        END { exit !(opened && !bad && !in_string && depth == 0 && last == "}") }
    ' "$1"
}

# True when $1 is a complete report of scenario $2 from a run that started at or after $3 (utc_now's form): its
# run.startedAt, or, for the minimal report the harness writes when it can't encode the full one, its createdAt.
report_is_from_run() { # file scenario since
    local scenario started
    json_complete "$1" || return 1
    scenario=$(report_field scenario "$1")
    started=$(report_field startedAt "$1")
    [[ -n $started ]] || started=$(report_field createdAt "$1")
    [[ $scenario == "$2" && -n $started ]] || return 1
    # ISO 8601 UTC compares as text; to the second, as utc_now writes it.
    [[ ! ${started:0:19} < ${3:0:19} ]]
}

plist_value() { # key plist
    "${PLISTBUDDY:-/usr/libexec/PlistBuddy}" -c "Print :$1" "$2" 2>/dev/null || true
}

# MARK: - Subcommands

summarize() {
    [[ $# -ge 1 ]] || die "usage: run.sh summarize <dir> [--json] [--known-finding <scenario>]..."
    exec swift run --quiet --package-path "$HARNESS_DIR" profharness-summarize "$@"
}

list_scenarios() { # [app]
    printf '%s\n' "${BUILTIN_SCENARIOS[@]}"
    case ${1:-} in
        A2) printf '%s\n' "${A2_SCENARIOS[@]}" ;;
        A3) printf '%s\n' "${A3_SCENARIOS[@]}" ;;
    esac
}

# MARK: build-xcframework

# Adds the C ABI's header and a module map to a framework the archive built (SwiftPM's dynamic products come out
# with neither), in the versioned layout on macOS.
add_framework_headers() { # framework
    local framework=$1 contents=$1
    if [[ -d $framework/Versions/A ]]; then
        contents=$framework/Versions/A
    fi
    mkdir -p "$contents/Headers" "$contents/Modules"
    cp "$HARNESS_DIR/Sources/ProfilingHarnessC/include/profharness.h" "$contents/Headers/profharness.h"
    cat >"$contents/Headers/ProfilingHarnessKit.h" <<'EOF'
// ProfilingHarnessKit: the profiling engine and ProfilingHarness as one framework. Its interface is the C ABI in
// profharness.h; see Examples/ProfilingStress/README.md in embrace-apple-sdk.
#include "profharness.h"
EOF
    cat >"$contents/Modules/module.modulemap" <<'EOF'
framework module ProfilingHarnessKit {
    umbrella header "ProfilingHarnessKit.h"
    export *
}
EOF
    if [[ $contents != "$framework" ]]; then
        ln -sfn Versions/Current/Headers "$framework/Headers"
        ln -sfn Versions/Current/Modules "$framework/Modules"
    fi
}

# The archive signs some slices as bundles (the simulators', ad hoc), sealing the framework's files; the headers and
# module map added after it break that seal. SwiftPM gives no step between linking and signing to add them in, so
# a framework that came out with a bundle signature is signed again, ad hoc, as the archive signed it. One with
# only the linker's signature (the device slices) seals no files and is left alone; an app re-signs the framework
# when it embeds it either way.
resign_framework() { # framework
    local framework=$1 contents=$1
    if [[ -d $framework/Versions/A ]]; then
        contents=$framework/Versions/A
    fi
    [[ -d $contents/_CodeSignature ]] || return 0
    command -v codesign >/dev/null 2>&1 || die "codesign is needed to re-sign $framework after adding its headers"
    codesign --force --sign - --timestamp=none "$framework" || die "could not re-sign $framework"
    codesign --verify --strict "$framework" || die "$framework does not verify after re-signing"
}

build_xcframework() {
    local out="$SCRIPT_DIR/out/xcframework" platforms="ios,ios-simulator"
    while [[ $# -gt 0 ]]; do
        case $1 in
            --out) [[ $# -ge 2 ]] || die "--out needs a directory"; out=$2; shift 2 ;;
            --platforms) [[ $# -ge 2 ]] || die "--platforms needs a list"; platforms=$2; shift 2 ;;
            -h | --help) usage; exit 0 ;;
            *) die "build-xcframework: unknown option $1" ;;
        esac
    done
    local -a platform_list=() destinations=()
    local platform destination archive framework dsym index
    IFS=',' read -r -a platform_list <<<"$platforms"
    [[ ${#platform_list[@]} -gt 0 ]] || die "--platforms needs at least one platform"
    for platform in "${platform_list[@]}"; do
        case $platform in
            ios) destinations+=("generic/platform=iOS") ;;
            ios-simulator) destinations+=("generic/platform=iOS Simulator") ;;
            tvos) destinations+=("generic/platform=tvOS") ;;
            tvos-simulator) destinations+=("generic/platform=tvOS Simulator") ;;
            macos) destinations+=("generic/platform=macOS") ;;
            *) die "build-xcframework: unknown platform '$platform' (ios, ios-simulator, tvos, tvos-simulator, macos)" ;;
        esac
    done
    mkdir -p "$out/archives"
    out=$(cd "$out" && pwd)
    local derived="$out/DerivedData" output="$out/ProfilingHarnessKit.xcframework"
    local -a create_args=()
    for index in "${!platform_list[@]}"; do
        platform=${platform_list[$index]}
        destination=${destinations[$index]}
        archive="$out/archives/$platform.xcarchive"
        rm -rf "$archive"
        note "archiving ProfilingHarnessKit for $destination"
        # No BUILD_LIBRARY_FOR_DISTRIBUTION: the framework's interface is the C header, and it ships no Swift module,
        # so library evolution would buy nothing and only warn on every switch over an engine enum.
        xcodebuild archive \
            -workspace "$HARNESS_WORKSPACE" -scheme ProfilingHarnessKit -configuration Release \
            -destination "$destination" -archivePath "$archive" -derivedDataPath "$derived" \
            -skipPackagePluginValidation -skipMacroValidation -quiet \
            SKIP_INSTALL=NO
        framework=$(find "$archive/Products" -type d -name ProfilingHarnessKit.framework -prune | head -n 1)
        [[ -n $framework ]] || die "no ProfilingHarnessKit.framework in $archive"
        add_framework_headers "$framework"
        resign_framework "$framework"
        create_args+=(-framework "$framework")
        dsym="$archive/dSYMs/ProfilingHarnessKit.framework.dSYM"
        if [[ -d $dsym ]]; then
            create_args+=(-debug-symbols "$dsym")
        fi
    done
    rm -rf "$output"
    xcodebuild -create-xcframework "${create_args[@]}" -output "$output"
    note "built $output"
}

# MARK: - Running an app

# Set by resolve_app.
APP_PATH=""
APP_KIND=""         # bundle (iOS or tvOS), macos-bundle, macos-executable
BUNDLE_ID=""
EXECUTABLE=""
APP_ROOT_SUBDIR=""  # the harness's default writable root, under an iOS or tvOS app's data container
MACOS_SANDBOXED=0   # a sandboxed macOS app, whose files are in its container

resolve_known_app() { # name target
    local name=$1 target=$2 derived=${PROFHARNESS_DERIVED_DATA:-$REPO_ROOT/DerivedData} sdk candidate newest=""
    case $target in
        simulator) sdk=iphonesimulator ;;
        device) sdk=iphoneos ;;
        *) die "$name is an iOS app; run it with --sim or --device" ;;
    esac
    for candidate in "$derived"/Build/Products/*-"$sdk"/"$name".app; do
        [[ -d $candidate ]] || continue
        if [[ -z $newest || $candidate -nt $newest ]]; then newest=$candidate; fi
    done
    [[ -n $newest ]] || die "no $name.app for $sdk under $derived/Build/Products; build it first (Examples/ProfilingStress/README.md)"
    echo "$newest"
}

# True when the macOS app at $1 has the App Sandbox entitlement, or a container already.
macos_app_is_sandboxed() { # app
    if command -v codesign >/dev/null 2>&1 &&
        codesign -d --entitlements :- "$1" 2>/dev/null | tr -d ' \t\n' | grep -q '<key>com.apple.security.app-sandbox</key><true/>'; then
        return 0
    fi
    [[ -n $BUNDLE_ID && -d $HOME/Library/Containers/$BUNDLE_ID ]]
}

resolve_app() { # app target
    local app=$1 target=$2
    case $app in
        SampleApp | A2 | A3) APP_PATH=$(resolve_known_app "$app" "$target") ;;
        *) [[ -e $app ]] || die "no app at '$app' (and it is not a known name: SampleApp, A2, A3)"; APP_PATH=$app ;;
    esac
    APP_PATH=$(cd "$(dirname "$APP_PATH")" && pwd)/$(basename "$APP_PATH")
    if [[ -d $APP_PATH/Contents/MacOS ]]; then
        APP_KIND=macos-bundle
        BUNDLE_ID=$(plist_value CFBundleIdentifier "$APP_PATH/Contents/Info.plist")
        EXECUTABLE="$APP_PATH/Contents/MacOS/$(plist_value CFBundleExecutable "$APP_PATH/Contents/Info.plist")"
        if macos_app_is_sandboxed "$APP_PATH"; then
            [[ -n $BUNDLE_ID ]] || die "no CFBundleIdentifier in $APP_PATH/Contents/Info.plist"
            MACOS_SANDBOXED=1
        fi
    elif [[ -d $APP_PATH ]]; then
        APP_KIND=bundle
        [[ -f $APP_PATH/Info.plist ]] || die "$APP_PATH has no Info.plist"
        BUNDLE_ID=$(plist_value CFBundleIdentifier "$APP_PATH/Info.plist")
        EXECUTABLE=$(plist_value CFBundleExecutable "$APP_PATH/Info.plist")
        [[ -n $BUNDLE_ID ]] || die "no CFBundleIdentifier in $APP_PATH/Info.plist"
        case $(plist_value DTPlatformName "$APP_PATH/Info.plist") in
            appletv*) APP_ROOT_SUBDIR="Library/Caches" ;;
            *) APP_ROOT_SUBDIR="Documents" ;;
        esac
    elif [[ -x $APP_PATH ]]; then
        APP_KIND=macos-executable
        EXECUTABLE=$APP_PATH
    else
        die "$APP_PATH is neither an app bundle nor an executable"
    fi
    if [[ $APP_KIND == bundle && $target == macos ]]; then
        die "$APP_PATH is an iOS or tvOS app; run it with --sim or --device"
    fi
    if [[ $APP_KIND != bundle && $target != macos ]]; then
        die "$APP_PATH is a macOS app; run it without --sim or --device"
    fi
}

# Set per run.
CONTRACT_ARGS=()
CONTRACT_ENV=()     # NAME=value, PROF_ names
RUN_STATUS=0
RUN_TIMED_OUT=0
RUN_NAME=""
RUN_DIR=""
RUN_STARTED=""
RUN_SINCE=""        # the earliest startedAt a report of this run can have
# The run's report root (-ProfReportDir), which the app writes profiling-reports/ and profiling-sessions/ under: a
# directory of its own, so no other run's report can be taken for its; recoverCheck shares crashMidSession's, whose
# session it recovers. ROOT_ARG is what the app gets (relative: under its default root, Documents or Caches);
# ROOT_HOST is where that is on this Mac (empty on a device).
ROOT_REL=""
ROOT_ARG=""
ROOT_HOST=""

build_contract() { # scenario
    CONTRACT_ARGS=(-ProfScenario "$1" -ProfExitWhenDone YES -ProfReportDir "$ROOT_ARG")
    CONTRACT_ENV=("PROF_SCENARIO=$1" "PROF_EXIT_WHEN_DONE=YES" "PROF_REPORT_DIR=$ROOT_ARG")
    if [[ -n $OPT_DURATION ]]; then CONTRACT_ARGS+=(-ProfDuration "$OPT_DURATION"); CONTRACT_ENV+=("PROF_DURATION=$OPT_DURATION"); fi
    if [[ -n $OPT_INTERVAL ]]; then CONTRACT_ARGS+=(-ProfIntervalMs "$OPT_INTERVAL"); CONTRACT_ENV+=("PROF_INTERVAL_MS=$OPT_INTERVAL"); fi
    if [[ -n $OPT_STORAGE ]]; then CONTRACT_ARGS+=(-ProfStorage "$OPT_STORAGE"); CONTRACT_ENV+=("PROF_STORAGE=$OPT_STORAGE"); fi
    if [[ -n $OPT_CONFIG ]]; then CONTRACT_ARGS+=(-ProfConfig "$OPT_CONFIG"); CONTRACT_ENV+=("PROF_CONFIG=$OPT_CONFIG"); fi
    if [[ -n $OPT_CRASH_KIND ]]; then CONTRACT_ARGS+=(-ProfCrashKind "$OPT_CRASH_KIND"); CONTRACT_ENV+=("PROF_CRASH_KIND=$OPT_CRASH_KIND"); fi
    if [[ -n $OPT_SEED ]]; then CONTRACT_ARGS+=(-ProfSeed "$OPT_SEED"); CONTRACT_ENV+=("PROF_SEED=$OPT_SEED"); fi
    if [[ -n $OPT_WORKER_POLICY ]]; then
        CONTRACT_ARGS+=(-ProfWorkerPolicy "$OPT_WORKER_POLICY")
        CONTRACT_ENV+=("PROF_WORKER_POLICY=$OPT_WORKER_POLICY")
    fi
    if [[ -n $OPT_ENGINE ]]; then CONTRACT_ARGS+=(-ProfEngine "$OPT_ENGINE"); CONTRACT_ENV+=("PROF_ENGINE=$OPT_ENGINE"); fi
    if [[ -n $OPT_SCENARIO_OPTIONS ]]; then
        CONTRACT_ARGS+=(-ProfScenarioOptions "$OPT_SCENARIO_OPTIONS")
        CONTRACT_ENV+=("PROF_SCENARIO_OPTIONS=$OPT_SCENARIO_OPTIONS")
    fi
}

# Runs a command with its output in a log, stopping it after a timeout: SIGTERM, then SIGKILL if it is still there
# KILL_GRACE seconds later. Sets RUN_STATUS (the command's exit status, 128 + the signal when a signal ended it)
# and RUN_TIMED_OUT.
run_logged() { # seconds log command...
    local seconds=$1 log=$2 pid waited=0 grace
    shift 2
    RUN_TIMED_OUT=0
    RUN_STATUS=0
    "$@" >"$log" 2>&1 </dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if ((waited >= seconds)); then
            RUN_TIMED_OUT=1
            kill -TERM "$pid" 2>/dev/null || true
            grace=0
            while kill -0 "$pid" 2>/dev/null && ((grace < KILL_GRACE)); do
                sleep 1
                grace=$((grace + 1))
            done
            if kill -0 "$pid" 2>/dev/null; then
                note "still running ${KILL_GRACE}s after SIGTERM; sending SIGKILL"
                kill -KILL "$pid" 2>/dev/null || true
            fi
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    wait "$pid" || RUN_STATUS=$?
}

# The names of the report files in a directory, one per line.
list_dir() {
    if [[ -d $1 ]]; then (cd "$1" && find . -maxdepth 1 -type f \( -name '*.json' -o -name '*.deadlock' \) | sed 's|^\./||' | sort); fi
}

# Copies the files of $2 not listed in $1 (a list_dir snapshot) into $3.
copy_new_files() { # before source destination
    local before=$1 source=$2 destination=$3 name
    [[ -d $source ]] || return 0
    while IFS= read -r name; do
        [[ -n $name ]] || continue
        if ! grep -Fxq -- "$name" <<<"$before"; then
            mkdir -p "$destination"
            cp "$source/$name" "$destination/$name"
        fi
    done < <(list_dir "$source")
}

# Copies crash reports for the executable written since the marker file into $3. True when there is one.
copy_crash_reports() { # executable marker destination
    local name directory file found=1
    name=$(basename "$1")
    [[ -n $name ]] || return 1
    for directory in "$HOME/Library/Logs/DiagnosticReports" "$HOME/Library/Logs/DiagnosticReports/Retired"; do
        [[ -d $directory ]] || continue
        while IFS= read -r file; do
            mkdir -p "$3"
            cp "$file" "$3/"
            found=0
        done < <(find "$directory" -maxdepth 1 -type f \( -name "$name-*.ips" -o -name "${name}_*.ips" -o -name "$name-*.crash" \) -newer "$2" 2>/dev/null)
    done
    return $found
}

# A setup step failed in the middle of a run: record it, then stop with status 2.
setup_failed() { # message
    RESULT=noReport
    DETAIL="setup failed: $1"
    REPORT_REL=""
    write_record
    die "$1"
}

# MARK: Targets

SIM_UDID=""
SIM_NAME=""

prepare_simulator() {
    local line state
    if [[ -z $SIM_UDID || $SIM_UDID == booted ]]; then
        SIM_UDID=$(xcrun simctl list devices booted | grep -Eo '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}' | head -n 1 || true)
        [[ -n $SIM_UDID ]] || die "no simulator is booted; boot one or pass --sim <udid>"
    fi
    SIM_UDID=$(tr '[:lower:]' '[:upper:]' <<<"$SIM_UDID")
    line=$(xcrun simctl list devices | grep -F "($SIM_UDID)" | head -n 1 || true)
    [[ -n $line ]] || die "no simulator $SIM_UDID (xcrun simctl list devices)"
    SIM_NAME=$(sed -E 's/^ *(.*) \([0-9A-F-]{36}\).*$/\1/' <<<"$line")
    state=$(grep -Eo '\((Booted|Shutdown|Booting|Shutting Down)\)' <<<"$line" | tr -d '()' || true)
    if [[ $state != Booted ]]; then
        note "booting $SIM_NAME ($SIM_UDID)"
        xcrun simctl boot "$SIM_UDID" || true
    fi
    xcrun simctl bootstatus "$SIM_UDID" -b >/dev/null || die "$SIM_NAME ($SIM_UDID) did not boot"
    note "installing $APP_PATH on $SIM_NAME"
    xcrun simctl install "$SIM_UDID" "$APP_PATH" || die "could not install $APP_PATH on $SIM_NAME ($SIM_UDID)"
}

# The run's root on the simulator is a host path inside the app's data container, which run.sh reads directly.
place_root_on_simulator() {
    local container
    if ! container=$(xcrun simctl get_app_container "$SIM_UDID" "$BUNDLE_ID" data) || [[ -z $container ]]; then
        setup_failed "no data container for $BUNDLE_ID on $SIM_NAME ($SIM_UDID)"
    fi
    ROOT_ARG=$ROOT_REL
    ROOT_HOST="$container/$APP_ROOT_SUBDIR/$ROOT_REL"
}

run_on_simulator() { # timeout
    local entry
    local -a env_args=()
    for entry in "${CONTRACT_ENV[@]}"; do env_args+=("SIMCTL_CHILD_$entry"); done
    run_logged "$1" "$RUN_DIR/console.log" \
        env "${env_args[@]}" xcrun simctl launch --console-pty --terminate-running-process "$SIM_UDID" "$BUNDLE_ID" "${CONTRACT_ARGS[@]}"
    if ((RUN_TIMED_OUT)); then
        xcrun simctl terminate "$SIM_UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
    fi
}

DEVICE_UDID=""
DEVICE_NAME=""

prepare_device() {
    # The name is the first column of devicectl's table; names can hold single spaces, columns are wider apart.
    DEVICE_NAME=$(xcrun devicectl list devices 2>/dev/null | grep -F "$DEVICE_UDID" | head -n 1 | sed -E 's/  +.*$//' || true)
    note "installing $APP_PATH on device $DEVICE_UDID"
    xcrun devicectl device install app --device "$DEVICE_UDID" "$APP_PATH" || die "could not install $APP_PATH on device $DEVICE_UDID"
}

# The run's root on a device is relative: the harness puts it under its default root in the app's data container,
# whose path on the device run.sh can't know.
place_root_on_device() {
    ROOT_ARG=$ROOT_REL
    ROOT_HOST=""
}

# Copies a directory of the app's data container on the device into $2, logging devicectl's output to $3.
copy_from_device() { # source destination log
    mkdir -p "$2"
    xcrun devicectl device copy from --device "$DEVICE_UDID" --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
        --source "$1" --destination "$2" >>"$3" 2>&1
}

# The directory devicectl copied a directory into: itself or its contents, depending on the destination.
copied_dir() { # destination name
    if [[ -d $1/$2 ]]; then echo "$1/$2"; else echo "$1"; fi
}

# devicectl gets the contract as environment variables only: app arguments after the bundle id would be read as
# devicectl's own options, and the harness reads PROF_ variables the same as launch arguments.
run_on_device() { # timeout reused_root
    local seconds=$1 reused=$2 scratch environment="{" entry separator="" source before=""
    local log="$RUN_DIR/devicectl-copy.log"
    source="$APP_ROOT_SUBDIR/$ROOT_REL/profiling-reports"
    scratch=$(mktemp -d)
    # A fresh root has nothing in it yet; recoverCheck's holds crashMidSession's report, which isn't this run's.
    if [[ $reused == 1 ]]; then
        if copy_from_device "$source" "$scratch/before" "$log"; then
            before=$(list_dir "$(copied_dir "$scratch/before" profiling-reports)")
        else
            note "could not list the reports already in $source on the device (see $log); the run's check of each report's scenario and start still applies"
        fi
    fi
    for entry in "${CONTRACT_ENV[@]}"; do
        environment+="$separator$(json_string "${entry%%=*}"):$(json_string "${entry#*=}")"
        separator=","
    done
    environment+="}"
    run_logged "$seconds" "$RUN_DIR/console.log" \
        xcrun devicectl device process launch --device "$DEVICE_UDID" --console --terminate-existing \
        --environment-variables "$environment" "$BUNDLE_ID"
    if copy_from_device "$source" "$scratch/after" "$log"; then
        copy_new_files "$before" "$(copied_dir "$scratch/after" profiling-reports)" "$RUN_DIR/reports"
    else
        note "could not copy $source from the device (see $log)"
    fi
    rm -rf "$scratch"
}

# A sandboxed macOS app gets a relative root, which is in its container; any other gets one in the temporary
# directory, so the app needs no access to the user's Documents and two runs never share one.
place_root_on_macos() {
    if ((MACOS_SANDBOXED)); then
        ROOT_ARG=$ROOT_REL
        ROOT_HOST="$HOME/Library/Containers/$BUNDLE_ID/Data/Documents/$ROOT_REL"
    else
        local tmp=${TMPDIR:-/tmp}
        ROOT_HOST="${tmp%/}/$ROOT_REL"
        ROOT_ARG=$ROOT_HOST
    fi
}

run_on_macos() { # timeout
    run_logged "$1" "$RUN_DIR/console.log" env "${CONTRACT_ENV[@]}" "$EXECUTABLE" "${CONTRACT_ARGS[@]}"
}

# MARK: Verdict

RESULT=""
DETAIL=""
REPORT_REL=""

# Finds the run's report and sets REPORT_REL. The files the app wrote atomically in its root (now in reports/)
# come first; a report that isn't of this run's scenario, or started before it, or is cut short is set aside as
# `.rejected`, where summarize doesn't read it. Only when none is left does the console's PROFHARNESS_REPORT line
# count, and only when it holds a complete report of this run, which goes to report.json.
pick_report() {
    local file line
    REPORT_REL=""
    rm -f "$RUN_DIR/report.json"
    for file in "$RUN_DIR"/reports/*.json; do
        [[ -f $file ]] || continue
        if report_is_from_run "$file" "$RUN_NAME" "$RUN_SINCE"; then
            REPORT_REL=${file#"$RUN_DIR"/}
        else
            note "$(basename "$file") is not this $RUN_NAME run's report (another scenario, an earlier start, or cut short); set aside as $(basename "$file").rejected"
            mv "$file" "$file.rejected"
        fi
    done
    [[ -z $REPORT_REL ]] || return 0
    line=$(grep -a '^PROFHARNESS_REPORT {' < <(tr -d '\r' <"$RUN_DIR/console.log") | tail -n 1 || true)
    [[ -n $line ]] || return 0
    printf '%s\n' "${line#PROFHARNESS_REPORT }" >"$RUN_DIR/report.json.partial"
    if report_is_from_run "$RUN_DIR/report.json.partial" "$RUN_NAME" "$RUN_SINCE"; then
        mv "$RUN_DIR/report.json.partial" "$RUN_DIR/report.json"
        REPORT_REL=report.json
    else
        note "the console's report line is not this $RUN_NAME run's report (cut short, or another run's); left in report.json.partial"
    fi
}

# Decides how a run ended from its report, console, markers and exit status. The exit status counts only where the
# launcher passes the app's through (macOS); simctl and devicectl don't, so there the report decides.
classify() { # status_known
    local status_known=$1 report="" outcome passed deadlock="" harness_error file
    RESULT=""
    DETAIL=""
    [[ -z $REPORT_REL ]] || report="$RUN_DIR/$REPORT_REL"
    if grep -aq '^PROFHARNESS_DEADLOCK ' < <(tr -d '\r' <"$RUN_DIR/console.log"); then deadlock=console; fi
    for file in "$RUN_DIR"/reports/*.deadlock; do
        if [[ -f $file ]]; then deadlock=marker; fi
    done
    # The harness prints PROFHARNESS_ERROR when it can't start a run (invalid options, an unknown scenario).
    harness_error=$(grep -a '^PROFHARNESS_ERROR ' < <(tr -d '\r' <"$RUN_DIR/console.log") | head -n 1 || true)

    if [[ -n $report ]]; then
        outcome=$(report_field outcome "$report")
        passed=$(report_field passed "$report")
        if [[ $outcome == deadlock ]]; then
            RESULT=deadlock
            DETAIL="the watchdog detected a deadlock"
        elif [[ $passed == true ]]; then
            if ((RUN_TIMED_OUT)); then
                RESULT=timeout
                DETAIL="still running ${OPT_TIMEOUT_USED}s after the start, after a passing report"
            elif [[ $status_known == 1 && $RUN_STATUS != 0 && $outcome != killedOnPurpose ]]; then
                RESULT=crash
                DETAIL="exited with status $RUN_STATUS after a passing report"
            else
                RESULT=pass
            fi
        else
            RESULT=fail
            DETAIL="the report failed (outcome ${outcome:-unknown}); see its failureReasons"
        fi
    elif [[ -n $deadlock ]]; then
        RESULT=deadlock
        DETAIL="the abort guard reported a deadlock ($deadlock) and no report was written"
    elif [[ -n $harness_error ]]; then
        RESULT=noReport
        DETAIL=$harness_error
    elif ((RUN_TIMED_OUT)); then
        RESULT=timeout
        DETAIL="no report within ${OPT_TIMEOUT_USED}s"
    elif [[ $status_known == 1 && $RUN_STATUS -ge 128 ]]; then
        RESULT=crash
        DETAIL="killed by signal $((RUN_STATUS - 128)) before writing a report"
    elif [[ $status_known == 1 ]]; then
        RESULT=noReport
        DETAIL="exited with status $RUN_STATUS without a report"
    else
        RESULT=crash
        DETAIL="ended without a report (launcher exit status $RUN_STATUS); see console.log and crash/"
    fi
}

TARGET=""
DEVICE_ID=""
DEVICE_LABEL=""
STATUS_KNOWN=0

write_record() {
    local exit_json=null
    if [[ $STATUS_KNOWN == 1 ]]; then exit_json=$RUN_STATUS; fi
    {
        printf '{\n'
        printf '  "app": %s,\n' "$(json_string "$OPT_APP")"
        printf '  "bundleIdentifier": %s,\n' "$(json_string_or_null "$BUNDLE_ID")"
        printf '  "scenario": %s,\n' "$(json_string "$RUN_NAME")"
        printf '  "target": %s,\n' "$(json_string "$TARGET")"
        printf '  "deviceId": %s,\n' "$(json_string_or_null "$DEVICE_ID")"
        printf '  "deviceName": %s,\n' "$(json_string_or_null "$DEVICE_LABEL")"
        printf '  "startedAt": %s,\n' "$(json_string "$RUN_STARTED")"
        printf '  "exitStatus": %s,\n' "$exit_json"
        printf '  "result": %s,\n' "$(json_string "$RESULT")"
        printf '  "report": %s,\n' "$(json_string_or_null "$REPORT_REL")"
        printf '  "detail": %s\n' "$(json_string_or_null "$DETAIL")"
        printf '}\n'
    } >"$RUN_DIR/run.json"
}

# MARK: run

OPT_APP=""
OPT_DURATION=""
OPT_INTERVAL=""
OPT_STORAGE=""
OPT_CONFIG=""
OPT_CRASH_KIND=""
OPT_SEED=""
OPT_WORKER_POLICY=""
OPT_ENGINE=""
OPT_SCENARIO_OPTIONS=""
OPT_TIMEOUT=""
OPT_TIMEOUT_USED=""

# Makes a run directory that didn't exist, numbered from $3 on; sets RUN_DIR and NEXT_RUN_NUMBER. A directory
# that is already there (an earlier invocation's, or a concurrent one's) is never reused.
make_run_dir() { # out name number
    local number=$3 tries=0
    while :; do
        RUN_DIR="$1/$(printf '%03d' "$number")-$2"
        number=$((number + 1))
        if mkdir "$RUN_DIR" 2>/dev/null; then break; fi
        tries=$((tries + 1))
        ((tries < 1000)) || die "could not make a run directory in $1"
    done
    NEXT_RUN_NUMBER=$number
}

# Removes a run's root from this Mac (a device's stay in the app's container until it is deleted).
remove_root() { # host path
    if [[ -n $1 ]]; then rm -rf "$1"; fi
}

run_app() {
    [[ $# -ge 2 ]] || { usage >&2; exit 2; }
    OPT_APP=$1
    local scenario=$2 target="" repeat=1 repeat_given=0 out="" load="" rate="" warmup=""
    shift 2
    while [[ $# -gt 0 ]]; do
        case $1 in
            --sim) check_value "$1" $# "${2:-}" any; [[ -z $target ]] || die "pass one of --sim and --device"; target=simulator; SIM_UDID=$2; shift 2 ;;
            --device) check_value "$1" $# "${2:-}" any; [[ -z $target ]] || die "pass one of --sim and --device"; target=device; DEVICE_UDID=$2; shift 2 ;;
            --repeat) check_value "$1" $# "${2:-}" positive; repeat=$(decimal "$2"); repeat_given=1; shift 2 ;;
            --duration) check_value "$1" $# "${2:-}" number; OPT_DURATION=$2; shift 2 ;;
            --interval-ms) check_value "$1" $# "${2:-}" uint; OPT_INTERVAL=$(decimal "$2"); shift 2 ;;
            --storage) check_value "$1" $# "${2:-}" "memory|file"; OPT_STORAGE=$2; shift 2 ;;
            --config) check_value "$1" $# "${2:-}" any; OPT_CONFIG=$2; shift 2 ;;
            --crash-kind) check_value "$1" $# "${2:-}" "sigkill|abort"; OPT_CRASH_KIND=$2; shift 2 ;;
            --seed) check_value "$1" $# "${2:-}" uint; OPT_SEED=$(decimal "$2"); shift 2 ;;
            --worker-policy) check_value "$1" $# "${2:-}" "realtime|interactive"; OPT_WORKER_POLICY=$2; shift 2 ;;
            --engine) check_value "$1" $# "${2:-}" "on|off"; OPT_ENGINE=$2; shift 2 ;;
            --scenario-options) check_value "$1" $# "${2:-}" any; OPT_SCENARIO_OPTIONS=$2; shift 2 ;;
            --load)
                check_value "$1" $# "${2:-}" any
                if ! is_number "$2" || [[ $2 =~ ^0*([.]0*)?$ ]]; then die "--load needs a percentage above 0 (up to 200), not '$2'"; fi
                load=$2
                shift 2
                ;;
            --rate) check_value "$1" $# "${2:-}" positive; rate=$(decimal "$2"); shift 2 ;;
            --warmup) check_value "$1" $# "${2:-}" number; warmup=$2; shift 2 ;;
            --timeout) check_value "$1" $# "${2:-}" positive; OPT_TIMEOUT=$(decimal "$2"); shift 2 ;;
            --out) check_value "$1" $# "${2:-}" any; out=$2; shift 2 ;;
            -h | --help) usage; exit 0 ;;
            *) die "unknown option $1" ;;
        esac
    done

    # --load, --rate and --warmup are shorthands for -ProfScenarioOptions keys; the JSON itself carries any others. Load
    # and warm-up go as JSON strings, which the harness keeps as text: a value like 085 is no JSON number.
    if [[ -n $load || -n $rate || -n $warmup ]]; then
        [[ -z $OPT_SCENARIO_OPTIONS ]] || die "pass --load, --rate and --warmup as keys of --scenario-options when you pass that too"
        local -a keys=()
        if [[ -n $load ]]; then keys+=("\"loadPercent\": $(json_string "$load")"); fi
        if [[ -n $rate ]]; then keys+=("\"rateHz\": $rate"); fi
        if [[ -n $warmup ]]; then keys+=("\"warmupSeconds\": $(json_string "$warmup")"); fi
        local joined
        joined=$(printf ', %s' "${keys[@]}")
        OPT_SCENARIO_OPTIONS="{${joined:2}}"
    fi

    # With the engine off there is no session to kill, recover or drive: refuse those scenarios up front, and leave them
    # out of `all`.
    local -a needs_engine=(crashMidSession recoverCheck lifecycle)
    if [[ $OPT_ENGINE == off && $scenario != all && " ${needs_engine[*]} " == *" $scenario "* ]]; then
        die "--engine off can't run $scenario: it needs the engine's session"
    fi

    # An app bundle with no --sim or --device runs on the booted simulator, a macOS app on this Mac.
    if [[ -z $target ]]; then
        if [[ $OPT_APP == SampleApp || $OPT_APP == A2 || $OPT_APP == A3 || (-d $OPT_APP && ! -d $OPT_APP/Contents/MacOS) ]]; then target=simulator; else target=macos; fi
    fi
    resolve_app "$OPT_APP" "$target"

    local -a base=() scenarios=()
    if [[ $scenario == all ]]; then base=("${BUILTIN_SCENARIOS[@]}"); else base=("$scenario"); fi
    if [[ $scenario == all && $OPT_ENGINE == off ]]; then
        local -a kept=()
        local each
        for each in "${base[@]}"; do
            if [[ " ${needs_engine[*]} " != *" $each "* ]]; then kept+=("$each"); fi
        done
        base=("${kept[@]}")
        note "--engine off: leaving out ${needs_engine[*]}, which need the engine's session"
    fi
    if [[ $scenario == all && $OPT_APP == A2 ]]; then base+=("${A2_SCENARIOS[@]}"); fi
    if [[ $scenario == all && $OPT_APP == A3 ]]; then base+=("${A3_SCENARIOS[@]}"); fi
    local round name
    for ((round = 0; round < repeat; round++)); do
        for name in "${base[@]}"; do
            if [[ $scenario != all && $repeat_given == 1 && ($name == crashMidSession || $name == recoverCheck) ]]; then
                scenarios+=(crashMidSession recoverCheck)
            else
                scenarios+=("$name")
            fi
        done
    done

    if [[ -z $out ]]; then out="$SCRIPT_DIR/out/$(date -u +%Y%m%d-%H%M%S)"; fi
    mkdir -p "$out" || die "could not make $out"
    out=$(cd "$out" && pwd)
    local duration_whole=${OPT_DURATION%.*}
    OPT_TIMEOUT_USED=${OPT_TIMEOUT:-$((10#${duration_whole:-10} + 1 + TIMEOUT_MARGIN))}

    TARGET=$target
    case $target in
        simulator) prepare_simulator; DEVICE_ID=$SIM_UDID; DEVICE_LABEL=$SIM_NAME ;;
        device) prepare_device; DEVICE_ID=$DEVICE_UDID; DEVICE_LABEL=$DEVICE_NAME ;;
        macos) STATUS_KNOWN=1; DEVICE_LABEL=$(hostname -s 2>/dev/null || hostname) ;;
    esac

    local index=0 failures=0 marker before total=${#scenarios[@]} reused previous="" kept_rel="" kept_host="" start_epoch slack=0 waited
    local invocation
    invocation="$(date -u +%Y%m%d-%H%M%S)-$$"
    if [[ $target == device ]]; then slack=$DEVICE_CLOCK_SLACK; fi
    NEXT_RUN_NUMBER=$(($(find "$out" -mindepth 1 -maxdepth 1 -type d | wc -l) + 1))
    for name in "${scenarios[@]}"; do
        index=$((index + 1))
        make_run_dir "$out" "$name" "$NEXT_RUN_NUMBER"
        RUN_NAME=$name
        start_epoch=$(date +%s)
        RUN_STARTED=$(utc_at "$start_epoch")
        RUN_SINCE=$(utc_at $((start_epoch - slack)))
        RUN_STATUS=0
        RUN_TIMED_OUT=0
        reused=0
        if [[ $name == recoverCheck && $previous == crashMidSession && -n $kept_rel ]]; then
            ROOT_REL=$kept_rel
            reused=1
        else
            remove_root "$kept_host"
            ROOT_REL="profharness-runs/$invocation-$(printf '%03d' "$index")"
        fi
        kept_rel=""
        kept_host=""
        case $target in
            simulator) place_root_on_simulator ;;
            device) place_root_on_device ;;
            macos) place_root_on_macos ;;
        esac
        before=""
        if [[ -n $ROOT_HOST ]]; then
            if [[ $reused == 0 ]]; then rm -rf "$ROOT_HOST"; fi
            mkdir -p "$ROOT_HOST" || setup_failed "could not make the run's report root $ROOT_HOST"
            before=$(list_dir "$ROOT_HOST/profiling-reports")
        fi
        build_contract "$name"
        marker="$RUN_DIR/.started"
        : >"$marker"
        note "[$index/$total] $name on ${DEVICE_LABEL:-$target}"
        case $target in
            simulator) run_on_simulator "$OPT_TIMEOUT_USED" ;;
            device) run_on_device "$OPT_TIMEOUT_USED" "$reused" ;;
            macos) run_on_macos "$OPT_TIMEOUT_USED" ;;
        esac
        if [[ -n $ROOT_HOST ]]; then copy_new_files "$before" "$ROOT_HOST/profiling-reports" "$RUN_DIR/reports"; fi
        pick_report
        classify "$STATUS_KNOWN"
        if [[ $target != device ]]; then
            waited=0
            # ReportCrash writes a crash report a moment after the process dies; wait a little for one.
            until copy_crash_reports "${EXECUTABLE:-}" "$marker" "$RUN_DIR/crash"; do
                if [[ $RESULT != crash && $RESULT != deadlock ]] || ((waited >= CRASH_REPORT_WAIT)); then break; fi
                sleep 1
                waited=$((waited + 1))
            done
        fi
        rm -f "$marker"
        write_record
        # crashMidSession's root stays for the recoverCheck after it; every other run's goes.
        if [[ $name == crashMidSession ]]; then
            kept_rel=$ROOT_REL
            kept_host=$ROOT_HOST
        else
            remove_root "$ROOT_HOST"
        fi
        previous=$name
        if [[ $RESULT == pass ]]; then
            note "[$index/$total] $name: pass"
        else
            failures=$((failures + 1))
            note "[$index/$total] $name: $RESULT: $DETAIL ($RUN_DIR)"
        fi
    done
    remove_root "$kept_host"
    note "$((total - failures)) of $total run(s) passed; reports in $out (run.sh summarize $out)"
    ((failures == 0)) || exit 1
}

# MARK: - Main

case ${1:-} in
    build-xcframework) shift; build_xcframework "$@" ;;
    summarize) shift; summarize "$@" ;;
    scenarios) shift; list_scenarios "$@" ;;
    -h | --help | help) usage ;;
    "") usage >&2; exit 2 ;;
    *) run_app "$@" ;;
esac
