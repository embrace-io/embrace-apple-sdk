# Profiling stress apps

Test apps that run the profiling engine (`Sources/EmbraceProfiling`) through the same scenarios in
different app architectures (A1–A11), so their results compare. Each app embeds `ProfilingHarness`,
which owns the scenarios, the watchdog, the checks and the report; the app supplies only a minimal UI in
its own idiom and, for some runtimes, its own loop.

Internal only. The harness links the root package's `_EmbraceProfilingInternal` product, which is not a
supported API.

## The package

`ProfilingHarness/` is a Swift package that depends on this repository's root by relative path:

```swift
.package(path: "../ProfilingHarness"),   // from an app beside it
// target dependency:
.product(name: "ProfilingHarness", package: "ProfilingHarness")
```

| Target | What it holds |
| --- | --- |
| `ProfilingHarness` (Swift) | Option parsing, `ScenarioRunner`, the built-in scenarios, the watchdog, the checks, `Report.swift`, and the Swift half of the C ABI (`@_cdecl`). |
| `ProfilingHarnessC` (C, frame pointers kept, no sibling calls) | The marker functions, the lockStorm and cpuContention workloads, and the header `profharness.h`. |
| `profharness-schema` (macOS executable) | Prints `report-schema.json`. |

Platforms: iOS 15, tvOS 15 and macOS 13, as the root package. On watchOS, where the engine does nothing,
every source compiles to nothing.

Build and test it on the iOS simulator through the package's workspace (`xcodebuild` has no
`-packagePath`):

```bash
xcodebuild test -workspace Examples/ProfilingStress/ProfilingHarness/.swiftpm/xcode/package.xcworkspace \
  -scheme ProfilingHarness-Package -destination 'platform=iOS Simulator,OS=latest,name=iPhone 17' \
  -derivedDataPath DerivedData -skipPackagePluginValidation -skipMacroValidation
swift test --package-path Examples/ProfilingStress/ProfilingHarness   # macOS
```

`RealRunTests` also has two long runs, `test_longRun_idle` and `test_longRun_marker`: 1,000 s each at 10 ms (about
100,000 samples), checking that no cap is reached, every sample is retrieved once, and the footprint and report stay
bounded. They skip unless `PROFHARNESS_LONG_RUN=1` is set (`PROFHARNESS_LONG_RUN_SECONDS` changes the length), or the
tests are built with `-DPROFHARNESS_LONG_RUN`, which `xcodebuild` needs because a simulator's test runner gets no
environment from its command line:

```bash
xcodebuild test ... -only-testing:ProfilingHarnessTests/RealRunTests/test_longRun_idle \
  'OTHER_SWIFT_FLAGS=$(inherited) -DPROFHARNESS_LONG_RUN'
```

The `test_policyComparison_*` tests compare the engine's worker policies: cpuContention for 10 s at the engine's
default (realtime), under `interactive` and under `realtime` (`PROFHARNESS_POLICY_COMPARISON_REPEATS` times each,
default 2), and idle and lockStorm under `interactive` and `realtime`, each printing one `PROFHARNESS_POLICY_COMPARISON`
line of numbers. They skip unless `PROFHARNESS_POLICY_COMPARISON=1` is set or the tests are built with
`-DPROFHARNESS_POLICY_COMPARISON`.

## The app contract

Every app does the same, so one driver can run all of them.

1. **Reads its options**: launch arguments, else `PROF_` environment variables (for runtimes such as Dart
   that can't read launch arguments; `simctl` passes `SIMCTL_CHILD_PROF_*` through as `PROF_*`), else,
   inside an app extension, the App Group's shared `UserDefaults` (the host app writes the defaults keys).

   | Launch argument | Environment | Defaults key | `profharness_run` JSON | Meaning |
   | --- | --- | --- | --- | --- |
   | `-ProfScenario <name>` | `PROF_SCENARIO` | `ProfScenario` | `scenario` | The scenario. None: the app shows its menu. |
   | `-ProfDuration <s>` | `PROF_DURATION` | `ProfDuration` | `duration` | Seconds; default 10. |
   | `-ProfIntervalMs <n>` | `PROF_INTERVAL_MS` | `ProfIntervalMs` | `intervalMs` | Sampling interval; default the engine's (100). |
   | `-ProfStorage memory\|file` | `PROF_STORAGE` | `ProfStorage` | `storage` | `file` is the fileBacked modifier, on any scenario. |
   | `-ProfConfig <json>` | `PROF_CONFIG` | `ProfConfig` | `config` | Any `ProfilingConfiguration` field, by name. |
   | `-ProfExitWhenDone YES` | `PROF_EXIT_WHEN_DONE` | `ProfExitWhenDone` | `exitWhenDone` | Exit when the report is written. |
   | `-ProfCrashKind sigkill\|abort` | `PROF_CRASH_KIND` | `ProfCrashKind` | `crashKind` | How crashMidSession dies. |
   | `-ProfSeed <n>` | `PROF_SEED` | `ProfSeed` | `seed` | Repeats a run's random choices; the report records the seed. |
   | `-ProfReportDir <path>` | `PROF_REPORT_DIR` | `ProfReportDir` | `reportDir` | Overrides the writable root (tests, macOS tools). |
   | `-ProfWorkerPolicy realtime\|interactive` | `PROF_WORKER_POLICY` | `ProfWorkerPolicy` | `workerPolicy` | How the engine's worker is scheduled, passed as `ProfilingConfiguration.workerPolicy`, to compare policies. None: the engine's default, `realtime` (its DECISIONS.md SA-17); `interactive` is no longer the default. Also a `-ProfConfig` key, which this overrides. The report's `run.workerPolicy` records what was asked for and, from the engine's statistics, what the worker applied (`realtime`, `interactive` or `unchanged`), the realtime request's `kern_return_t`, and any demotion: the samples after which the kernel had demoted a realtime worker and whether it was still realtime as it exited. |

   A `-Prof` argument with no value, an unknown `-Prof` argument, an unknown `-ProfConfig` field and a
   value of the wrong type are errors, never ignored.

2. **Runs the scenario** through `ScenarioRunner`, adding its own scenarios to the built-in ones.
3. **Writes one report per run** to `profiling-reports/<timestamp>-<scenario>.json` under its writable
   root: `Documents` on iOS and macOS, `Caches` on tvOS, the App Group container in an extension. It also
   prints it as one line, `PROFHARNESS_REPORT <json>`, to standard output and `os_log` (subsystem
   `io.embrace.profharness`). The unified log truncates long messages, so a report over 800 bytes goes to
   `os_log` as `PROFHARNESS_REPORT_PART <id> <i>/<n> <chunk>` lines instead; standard output always gets
   the whole line. File-backed sessions live in `profiling-sessions/` beside the reports.
4. **Exits** with 0 when `-ProfExitWhenDone` is set and the run passed, 1 when it did not or the options
   were invalid (whichever source set `ExitWhenDone`). A run passes when it completed (or crashMidSession
   killed itself on purpose), no criterion or scenario check failed, and no error was recorded; the
   report's `failureReasons` says why not. On a detected deadlock the harness writes the report, then
   calls `abort()`, so the crash report holds every thread's stack, including
   `com.embrace.profiling.sampler`. If the watchdog itself gets stuck, an abort guard thread notices its
   heartbeat stop for 3 s, prints `PROFHARNESS_DEADLOCK {...}` to standard output and standard error,
   writes it to `profiling-reports/<timestamp>-<scenario>.deadlock`, and aborts.
5. **Names its architecture** and the versions of its runtime and third-party SDKs in `AppInfo`.

A native app does all of it in one call from its launch path, on the main thread:

```swift
import ProfilingHarness

let app = AppInfo.current(architecture: "uikit-objc", engineCommit: BuildInfo.engineCommit)
if !ProfilingHarness.runFromLaunchContract(app: app, scenarios: MyScenarios.all) {
    showScenarioMenu()   // no -ProfScenario: manual use
}
```

The engine commit is a build-time string the app passes in; the harness never runs git.

## Scenarios

| Scenario | Main thread does | Checks |
| --- | --- | --- |
| `idle` | Nothing | Baseline cost; the idle flag and waiting state shares (reported, not gated) |
| `marker` | Spins in `profharness_marker_spin`, 6 ms at a time | The marker hit rate reaches 95% of the time spent in the marker (see below) |
| `runtimeMarker` | App-driven: the app's runtime loops, calling `profharness_marker_leaf` each iteration | Marker hit rate against the measured duty cycle |
| `lockStorm` | malloc/free, `os_log`, ObjC sends in autorelease pools, `dlopen` `RTLD_NOLOAD`, `NSLock`, `pthread_mutex`, generic metadata, `dispatch_sync` (and one helper thread) | No deadlock; suspension budget |
| `cpuContention` | lockStorm, with 2x core count burner threads at `USER_INTERACTIVE` | Suspension budget under contention |
| `lifecycle` | Busy work, while three threads drive the whole engine API | Every result one `USAGE.md` allows; invariants |
| `crashMidSession` | Samples file-backed, then dies at a random moment, leaving `<id>.expect.json` | (the next run's `recoverCheck`) |
| `recoverCheck` | Lists, recovers and deletes previous sessions, then sweeps the directory | Recovery invariants; nothing left behind |
| `memoryPressure` | Allocates and touches memory until the first memory warning (or 1 GiB where none comes), then holds | Sampling continues; footprint |

An app scenario is a `Scenario` whose `run` closure starts work on the main thread. **Anything that keeps
the main thread busy returns to the run loop at least every 8 ms**, or the watchdog's pings go unanswered
and a stall means nothing; `ScenarioContext.loopOnMain` slices the work for you:

```swift
let scroll = Scenario(name: "scrollStorm", summary: "Scrolls a long table") { context in
    context.loopOnMain { deadline in
        while profharness_now_ns() < deadline { tableView.scrollStep() }
    }
}
```

## The C ABI

Unity, React Native, Flutter, .NET MAUI and Kotlin/Native use `profharness.h`
(`ProfilingHarness/Sources/ProfilingHarnessC/include/profharness.h`, which documents each function):

```c
void profharness_marker_spin(uint32_t milliseconds);
void profharness_marker_leaf(uint32_t microseconds);
typedef void (*profharness_report_cb)(const char *report_json, void *context);
int  profharness_run(const char *scenario_json, profharness_report_cb cb, void *context);  // PROFHARNESS_RUN_*
bool profharness_is_done(void);
char *profharness_take_report(void);          // caller frees; NULL until ready
const char *profharness_scenarios_json(void); // harness-owned
```

The callback runs on the main thread. A run that `profharness_run` accepted always ends with a report,
even when it could not start after all (another run holds the engine): then a failing one with outcome
`harnessError`.

For `runtimeMarker`, start the run, then loop in the runtime's own code on the main thread until
`profharness_is_done()` turns true, calling the leaf once per iteration and returning to the run loop at
least every 8 ms; then poll `profharness_take_report()` or wait for the callback:

```csharp
ProfHarness.profharness_run("{\"scenario\":\"runtimeMarker\",\"duration\":30,\"intervalMs\":10," +
                            "\"architecture\":\"unity-il2cpp\"}", IntPtr.Zero, IntPtr.Zero);
// in Update(), each frame:
if (!ProfHarness.profharness_is_done()) { for (var i = 0; i < 20; i++) { ProfHarness.profharness_marker_leaf(200); DoRuntimeWork(); } }
```

The markers are compiled into their own section (`__TEXT,__profh_marker`), and the hit check matches a
frame by that section's address range, so it works without symbols.

## The report

`ProfilingHarness/Sources/ProfilingHarness/Report.swift` defines it, with `schemaVersion`;
`report-schema.json` here is generated from it, and a test fails when they drift. After changing a field,
fill it in `HarnessReport.example` and regenerate:

```bash
swift run --package-path Examples/ProfilingStress/ProfilingHarness profharness-schema > Examples/ProfilingStress/report-schema.json
```

It holds the app, device (model, chip, OS, low-power and thermal state at start and end), the run's
scenario and configuration, the engine's statistics with the externally-suspended share per 3 s
sub-window, how long the runner's once-a-second retrieves took, the watchdog's pings and stall or deadlock events, invariant violations, stack quality
(marker hit rate and duty cycle, the share of walks reaching `main`, the terminal image of the walks that
don't, walk end reasons), footprint, scenario checks, and a pass/fail for each README criterion.

How the harness judges them, where it differs from a plain reading of the plan:

- **Errors fail the run.** Anything that kept the harness or a scenario from doing its job (an engine
  still active 5 s after `stop()`, a scenario thread that did not end, a recovery listing or directory
  sweep that failed, fewer cpuContention burners than asked for, a crash sidecar that could not be
  written, a report that could not be written) is in `errors`, and fails the run.
- **Criterion 3 (F1)** counts a stall whose main thread is seen suspended on 5 consecutive 10 ms reads at
  any point, so a stall that began with the main thread busy counts if the sampler suspended it later,
  and a single read landing in the sampler's normal microsecond suspension doesn't. A watchdog that never
  pinged fails it.
- **The watchdog** pings by writing a byte to a pipe that a dispatch source on the main queue reads, so
  it never waits on a run-loop lock the suspended main thread could hold (a Mach message would do too,
  but `mach_msg` is unavailable on tvOS); its loop neither allocates nor logs.

- **Suspension p99** is the engine histogram's estimate, the upper bound of a log2 bucket. A true p99
  anywhere in 128–250 µs reads as 256 µs, so the p99 budget is checked against 256 µs.
  Under 100 suspensions only the max is judged: the p99 of fewer than 100 values is the largest one, so one
  rare spike (about 1 in 1,000 suspensions takes 0.5–1 ms on an iPhone) would fail a short run by itself.
  The report also has the p99.9 (`p999Nanoseconds`), estimated the same way, for the tail of a long run; it is
  never judged, and under 1,000 suspensions it is the largest one.
- **Criterion 2 is judged only on A12-and-newer devices and on Macs** (`device.suspensionBudgetApplies`). On an
  older device, and on any simulator, it is informational. A simulator runs on the host's CPU, often a shared
  virtual machine: on CI's 3-core virtual M1 the p99 was 0.5–2 ms and the max 3–14 ms in every scenario, which
  measures the host, not the engine on a device.
- **Reaching main**: the walk's deepest frame is `main` or in dyld; or it resolves to no image and the frame
  above it is such a frame; or the two deepest frames resolve to no image and the frame above them is `main`.
  Truncated walks never count. On every iOS simulator checked (17.5, 18.6, 26.5, 27.3) a complete walk of the
  main thread ends the same way, at a null return address: `main`, then a frame in `dyld_sim`, which called
  `main`, then the host's `/usr/lib/dyld` `start`. They differ only in what `dladdr` places. It never places
  the host's dyld. The iOS 27 simulator places the `dyld_sim` frame, naming it `/usr/lib/dyld` and
  `dyld-internal`; the 17.5, 18.6 and 26.5 simulators place neither frame, and neither image is in their
  `_dyld_get_image_name` list, which matches the two unresolved addresses CI's iOS 26.2 simulator showed (the
  third rule counts those walks). On a device a walk should end in dyld's `start`; assumption A1 checks it.
- **marker and runtimeMarker** pass when the hit rate is at least 95% of the duty cycle, less three standard errors
  of the sampled share. Below 30 expected hits (duty cycle × samples) that allowance swallows the whole
  threshold, so the run fails as too little marker time to judge. `marker` is judged this way too, not
  against an absolute 95%: its run loop turns between spins, and in a SwiftUI app it spends only about
  94% of its time in the marker.
- **The sample count** must be 50%–110% + 2 of sampling time ÷ interval; the report names the bounds
  (`invariants.expectedSampleCount`).
- **Frame counts** are checked against `1...maxFramesPerSample`: the engine writes any walk with a frame,
  and `minFramesPerSample` is only the threshold of a fallback walker it doesn't wire. Shorter walks are
  counted under stack quality.

The driver script (`run.sh`, with `build-xcframework` and `summarize`), the sample app and the CI jobs
come next.
