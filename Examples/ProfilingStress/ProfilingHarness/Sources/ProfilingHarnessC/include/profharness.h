//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

/// The ProfilingHarness C ABI: how apps whose code is not Swift (Unity, React Native, Flutter, .NET MAUI,
/// Kotlin/Native) run harness scenarios and mark their own code for the stack-quality check.
///
/// The marker functions are C, compiled with frame pointers and without sibling-call optimization, and
/// live in their own text section (`__TEXT,__profh_marker`), so the harness matches a sampled frame to
/// them by address range rather than by symbol name. The run functions are Swift (`@_cdecl`).
///
/// On watchOS, where the profiling engine does nothing, none of this exists.

#ifndef profharness_h
#define profharness_h

#include <TargetConditionals.h>

#if !TARGET_OS_WATCH

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - Markers

/// Spins on the calling thread for `milliseconds`, then returns. Noinline, frame pointer kept, never
/// tail-called. A caller on the main thread must keep each call at or under 8 ms so the harness watchdog's
/// pings are answered (the built-in `marker` scenario calls it in 6 ms slices).
void profharness_marker_spin(uint32_t milliseconds);

/// Spins on the calling thread for `microseconds`, then returns. Call it once per iteration of the
/// runtime's own loop in `runtimeMarker`; the harness measures the time spent inside it (the duty cycle)
/// and compares the marker hit rate with it.
void profharness_marker_leaf(uint32_t microseconds);

/// Runs `iterations` of the marker's arithmetic, then returns: a fixed amount of CPU work rather than a
/// deadline, so time the thread spends suspended in the middle lengthens the call, as it would a real
/// update's. Its time counts as leaf time for the duty cycle. Calibrate iterations per microsecond on the
/// device first (A3's frame loop does).
void profharness_marker_work(uint64_t iterations);

// MARK: - Running a scenario

/// `profharness_run` accepted the run.
#define PROFHARNESS_RUN_STARTED 0
/// The JSON did not parse, or a field had a value of the wrong type or out of range.
#define PROFHARNESS_RUN_INVALID_JSON (-1)
/// The JSON named no scenario, or one the harness does not know.
#define PROFHARNESS_RUN_UNKNOWN_SCENARIO (-2)
/// A run is already in progress in this process; the engine samples one session at a time.
#define PROFHARNESS_RUN_IN_PROGRESS (-3)

/// Receives the finished report: one JSON object, UTF-8, valid only for the duration of the call. Called
/// once per run, on the main thread. A run accepted with `PROFHARNESS_RUN_STARTED` that then cannot start
/// (another run holds the engine) still gets one: a failing report with outcome `harnessError`.
typedef void (*profharness_report_cb)(const char *report_json, void *context);

/// Runs a scenario. `scenario_json` holds the same fields as the launch arguments, named without the
/// `-Prof` prefix in lower camel case (`{"scenario": "runtimeMarker", "duration": 20, "intervalMs": 10,
/// "storage": "memory", "config": {...}, "exitWhenDone": false}`), plus what the report says about the
/// app: `architecture`, `appName`, `runtimeVersions` and `sdkVersions` (objects of name to version
/// string) and `engineCommit`.
///
/// Starts the engine, the watchdog and the scenario timer, and returns. For `runtimeMarker` and other
/// app-driven scenarios the app then runs its own loop on the main thread, returning to its run loop at
/// least every 8 ms, until `profharness_is_done()` is true. The report arrives through `cb` (which may be
/// NULL), through `profharness_take_report`, and on the usual `PROFHARNESS_REPORT` log line.
///
/// Callable from any thread; the run starts on the main thread. Returns one of `PROFHARNESS_RUN_*`.
int profharness_run(const char *scenario_json, profharness_report_cb cb, void *context);

/// True once the current run's duration is over, or the run could not start, or no run was ever started:
/// an app-driven loop stops when it turns true. The report follows shortly after, once the engine has
/// stopped (at once for a run that could not start).
bool profharness_is_done(void);

/// The latest finished run's report, once: returns NULL until it is ready and after it was taken. The
/// caller frees the string with `free`. For runtimes that must not be called back on a thread they don't
/// know (Unity's Boehm GC).
char *profharness_take_report(void);

/// The built-in scenarios as a JSON array of objects with `name`, `summary` and `appDriven`. Owned by the
/// harness; never free it.
const char *profharness_scenarios_json(void);

#ifdef __cplusplus
}
#endif

#endif /* !TARGET_OS_WATCH */

#endif /* profharness_h */
