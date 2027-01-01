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
| `ProfilingHarnessSummary`, `profharness-summarize` (macOS executable) | `run.sh summarize`: one table from a directory of reports. |

Products: `ProfilingHarness` for Swift apps, and `ProfilingHarnessKit`, the same targets as one dynamic library,
which `run.sh build-xcframework` packages for the cross-platform apps.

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
   | `-ProfReportDir <path>` | `PROF_REPORT_DIR` | `ProfReportDir` | `reportDir` | Overrides the writable root (tests, macOS tools, run.sh). A relative path is under the default root. |
   | `-ProfWorkerPolicy realtime\|interactive` | `PROF_WORKER_POLICY` | `ProfWorkerPolicy` | `workerPolicy` | How the engine's worker is scheduled, passed as `ProfilingConfiguration.workerPolicy`, to compare policies. None: the engine's default, `realtime` (its DECISIONS.md SA-17); `interactive` is no longer the default. Also a `-ProfConfig` key, which this overrides. The report's `run.workerPolicy` records what was asked for and, from the engine's statistics, what the worker applied (`realtime`, `interactive` or `unchanged`), the realtime request's `kern_return_t`, and any demotion: the samples after which the kernel had demoted a realtime worker and whether it was still realtime as it exited. |
   | `-ProfEngine on\|off` | `PROF_ENGINE` | `ProfEngine` | `engine` | `off` runs the scenario, the watchdog and every check without starting the engine, for the no-profiling baseline a run is compared with. Only for a scenario whose engine the runner starts, and not crashMidSession, which needs a session to kill; any other fails the run. Default `on`. The report records it as `run.engine` (absent in earlier reports: on). |
   | `-ProfScenarioOptions <json>` | `PROF_SCENARIO_OPTIONS` | `ProfScenarioOptions` | `scenarioOptions` | The scenario's own settings, as a JSON object of strings, numbers and booleans (A3's `{"loadPercent": 85, "rateHz": 60}`). The harness keeps them as text (booleans as `YES`/`NO`), passes them to the scenario as `ScenarioContext.options.scenarioOptions`, and records them as `run.scenarioOptions`. A key the scenario doesn't name in `Scenario.optionKeys` fails the run. |

   A `-Prof` argument with no value, an unknown `-Prof` argument, an unknown `-ProfConfig` field, an unknown
   scenario option and a value of the wrong type are errors, never ignored.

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

A scenario that takes settings of its own names them in `optionKeys` and reads them from
`context.options.scenarioOptions` (`-ProfScenarioOptions`). One created with `collectsSampleTimes: true` gets every
sample's timestamp, flags and thread state in `assess` (`ScenarioAssessment.sampleTimes`, up to 500,000), on the
clock of `profharness_now_ns()` and `context.runStartNs`, to relate them to its own timeline; the report keeps no
sample timestamps. `assess` may record details (`context.setDetail`) as well as return checks.

## The C ABI

Unity, React Native, Flutter, .NET MAUI and Kotlin/Native use `profharness.h`
(`ProfilingHarness/Sources/ProfilingHarnessC/include/profharness.h`, which documents each function):

```c
void profharness_marker_spin(uint32_t milliseconds);
void profharness_marker_leaf(uint32_t microseconds);
void profharness_marker_work(uint64_t iterations);  // fixed work, which a suspension lengthens; counts as leaf time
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
sub-window and the largest gap between consecutive samples (`largestSampleGap`: how long, when, and how many gaps of a
second or more), how long the runner's once-a-second retrieves took, the watchdog's pings and stall or deadlock events, invariant violations, stack quality
(marker hit rate and duty cycle, the share of walks reaching `main`, the terminal image of the walks that
don't, walk end reasons, and for a scenario that collects its stacks the async-frame split below), footprint, scenario
checks, and a pass/fail for each README criterion.

`thermal` is the thermal state over the run: `changes` (the state at the start, at 0, then each change, at most 256;
`changesDropped` counts the rest), `secondsInState`, and, for a scenario whose one session the runner owns,
`suspensionsByState`: the suspension histogram split by the state the suspensions happened in. Each watchdog event
carries the `thermalState` at its start. Changes are seen by notification or by the once-a-second tick.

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
- **Async frames.** The engine counts the frame records it walked through a Swift async frame pointer
  (`statistics.asyncFramesWalked`) for the whole run; no sample carries an async flag. A scenario created with
  `collectsStacks: true` keeps every distinct stack (up to 50,000), and its report gets `stackQuality.asyncFrames`:
  the samples with an async frame and how many of them, and of the rest, reach `main`. A frame is async when its
  symbol is an async resume partial function (`TQn_`, `TYn_`) or demangles (`swift_demangle`) to a signature that is
  itself `async`, not one that only takes an async closure (`View.task`); a reabstraction thunk is async when the type
  it converts to is `@async`. The concurrency runtime's own async entry points (`swift_task_switch`,
  `swift_task_future_wait`, `swift_taskGroup_wait_next_throwing`, `swift_asyncLet_wait`, `swift_continuation_await`
  and the rest of `SwiftAsyncSymbols.runtimeAsyncEntryPoints`) carry the tag too, under a C name or the C++ name of
  their `...Impl`; on an iOS 17.5 simulator `swift_task_switch` holds most of actorHop's tagged frames. The deepest
  frame isn't counted, as the engine doesn't check its record. `asyncFramesBySymbol` beside the engine's
  `asyncFramesWalked` says how well the symbols found the frames the tag marked, and `symbolSplitReliable` is false
  when the two differ by more than 20% of the engine's count (scaled to the samples classified), or 2 frames if more:
  the split then misfiles samples, as where a device's shared cache has no local symbols. `assess` gets the stacks too
  (`ScenarioAssessment.stacks`), with the watchdog's report.

## The sample app

`SampleApp/` is a throwaway SwiftUI app, the seed of A1. It follows the contract with
`ProfilingHarness.runFromLaunchContract`, names its architecture `native-swiftui-sample`, and drives
`runtimeMarker` with its own Swift loop on the main thread. Without `-ProfScenario` it shows the scenarios and a
status line. Its bundle id is `io.embrace.profiling.SampleApp`.

It is a Tuist project. The harness comes in through Xcode's own package integration (`packages:` in
`Project.swift`), because Tuist's integration of a local package pulls in the root package's test targets and
fails. Generate it and build it for the simulator from the repository root:

```bash
(cd Examples/ProfilingStress/SampleApp && tuist install && tuist generate --no-open)
xcodebuild build -workspace Examples/ProfilingStress/SampleApp/SampleApp.xcworkspace -scheme SampleApp \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData \
  PROF_ENGINE_COMMIT=$(git rev-parse --short HEAD)
```

`PROF_ENGINE_COMMIT` is optional; it goes into the report as `app.engineCommit`. The generated `.xcodeproj` and
`.xcworkspace` are ignored by git. For a device, build with `-destination 'generic/platform=iOS'` and your own
`DEVELOPMENT_TEAM`.

## A2: SwiftUI and Swift concurrency

`A2-SwiftUIConcurrency/` is stress app A2: SwiftUI with `async`/`await`, `@MainActor` models and `.task`, in Swift 6
language mode with complete concurrency checking and an iOS 15 deployment target. It asks whether samples inside async
code reach `main` as often as the rest now that the walker clears the async tag (the engine's DECISIONS.md SW-7), whether
their time is attributed to the right function, and how much main-thread time a realistic app spends in async code
(README Q2). Its architecture is `swiftui-concurrency`; its bundle id is `io.embrace.profiling.A2`.

| Part | What it holds |
| --- | --- |
| `A2Scenarios/` | A Swift package (tools 6.0): the scenarios, their views and checks (library `A2Scenarios`), and `A2ScenariosTests`, which runs every scenario through the harness in the test runner's main thread on a simulator, without the app. |
| `Project.swift`, `A2/` | The Tuist app: the menu, the launch contract and the `profharness.done` marker (below the menu's list, so it never scrolls out of the accessibility tree). Links `ProfilingHarness` and `A2Scenarios` (which bring in `_EmbraceProfilingInternal`), nothing else. |
| `A2UITests/` | The driver: launches the app per scenario, waits for `profharness.done`, reads the result from it; viewGraph and realistic get real swipes (by coordinate) and taps while their own views are up. The background trips (below) send an idle run to the Home Screen and back. |

| Scenario | The main thread does | Checks beyond the README's |
| --- | --- | --- |
| `asyncMarker` | A `@MainActor async` loop: `profharness_marker_leaf` calls for 5 ms, then `await Task.yield()` | `attributionBelowMarker`: 95% of marker samples have the async function as the marker's caller |
| `asyncLongSync` | An async function with no suspension point spins in the marker for up to 5 s per call (past the 8 ms rule, so the watchdog logs stalls, which fail nothing) | as asyncMarker |
| `asyncBody` | A spin loop in an async function's own body | `walkContinuesPastBody`: samples with the PC in the body walk on (the tag is on the saved `fp`, not the live one); no watchdog event |
| `taskGroup` | `withTaskGroup` rounds of 64 children, half `@MainActor` in the marker, half nonisolated on the pool | `poolHalfUnsampled`: the pool children ran, and no sample holds their function; no watchdog event |
| `asyncStream` | A `for await` consumer of a 1 kHz `AsyncStream` from a background thread, updating `@Published` state a view shows | `consumerSampled`: at least 30 samples hold the consumer |
| `actorHop` | Awaits a custom actor's method over and over, unpaced (two hops per await) | `hopRate` at least 10,000 a second; no watchdog event. The engine-off comparison is between runs, below |
| `viewGraph` | A `LazyVStack` of 1,000 rows and a 100x100 grid, every cell reading state that changes 60 times a second | `rendered`: the cells' bodies ran after the first layout (`cellBodies`; each update's duration is in the details) |
| `observation` | 50 `@Observable` models of 100 properties, all changed in one transaction 10 times a second, read by 2,000 views; `ObservableObject` below iOS 17. `scenarioDetails.observationPath` says which ran | `rendered` |
| `observationFallback` | observation, always through `ObservableObject`, so an iOS 17+ simulator covers the fallback | `rendered` |
| `realistic` | A feed, scripted at 20 Hz: a `.task` that fetches and decodes on the main actor, `List` rows loading thumbnails in `.task`, navigation pushes with a detail `.task`, a `Task {}` per tap, scrolling | `scriptRan` |

Every A2 scenario collects its stacks, so its report has `stackQuality.asyncFrames`. `asyncTagPresent` is the spec's
disassembly check, done at run time: the engine walked tagged frame records, and they are the app's own async code's,
not only the concurrency runtime's, whose entry points carry the tag whatever the app's build does. In asyncMarker,
asyncLongSync, asyncBody and taskGroup, where the app's async function holds most samples above synchronous runtime
frames, it asks for at least 0.5 tagged records per sample (engine) and at least 50% of samples with an async frame in
the app's own image (symbols). In asyncStream and actorHop, whose async share is small, it asks for an async frame of
the app's by symbol, and for the symbols' count not to be above the engine's by as many frames as the app's: were the
app's frames untagged, the symbols would count them on top of every frame the engine found. A run that fails it says
nothing about async frames. In realistic, whose async share is about 0.1% of its samples, it is informational. The
checks find functions by name in the frames' symbols, so they need a build with local symbols, as any Debug build has.

A2 drives the built-in `runtimeMarker` with SampleApp's Swift loop (`A2Scenarios.builtInOverrides`), so `run.sh A2 all`
and the menu run it like SampleApp does; the harness's own runtimeMarker leaves the loop to the app.

actorHop's "within 10% of engine-off" needs the engine off, which a run can't do, so it compares runs at 10 ms with
runs at 1000 ms (one sample a second). A2ScenariosTests' `test_actorHop` runs 10, 1000, 10 and 1000 ms and passes when
the best `hopsPerSecond` at 10 ms is at least 80% of the best at 1000 ms: the spec's 10%, and as much again for the
runs' spread (single runs of one interval spread up to 9% on simulators; the best of two came within 2% of each
other). On a device, do the same with run.sh and compare `scenarioDetails.hopsPerSecond` in the reports by hand:

```bash
Examples/ProfilingStress/run.sh A2 actorHop --device <udid> --duration 30 --interval-ms 10 --repeat 2 --out Examples/ProfilingStress/out/hops
Examples/ProfilingStress/run.sh A2 actorHop --device <udid> --duration 30 --interval-ms 1000 --repeat 2 --out Examples/ProfilingStress/out/hops
```

The SwiftUI scenarios put their views on a window of their own above the app's (`A2Stage`), and lay it out after each
change, so the same work runs where no scene draws the window: in the test runner, where SwiftUI still runs every body
and layout pass, but nothing reaches the screen (`scenarioDetails.viewsOnScreen` says which).

Run the scenarios on a simulator without the app (on a Mac whose Tuist doesn't work, too):

```bash
xcodebuild test -workspace Examples/ProfilingStress/A2-SwiftUIConcurrency/A2Scenarios/.swiftpm/xcode/package.xcworkspace \
  -scheme A2Scenarios -destination 'platform=iOS Simulator,OS=latest,name=iPhone 17' -derivedDataPath DerivedData \
  -skipPackagePluginValidation -skipMacroValidation
```

Each test prints `PROFHARNESS_REPORT` and an `A2_RESULT` line of the Q2 numbers, and writes the report to
`A2-SwiftUIConcurrency/A2Scenarios/.build/a2-reports/ios-<version>/`. Each run is 8 s, test_actorHop's four runs 32 s
(it prints `A2_HOP_RATIO`); a build with `'OTHER_SWIFT_FLAGS=$(inherited) -DA2_LONG_RUN'` runs 30 s each.

Generate, build and run the app like the sample app:

```bash
(cd Examples/ProfilingStress/A2-SwiftUIConcurrency && tuist install && tuist generate --no-open)
xcodebuild build -workspace Examples/ProfilingStress/A2-SwiftUIConcurrency/A2.xcworkspace -scheme A2 \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData PROF_ENGINE_COMMIT=$(git rev-parse --short HEAD)
Examples/ProfilingStress/run.sh A2 all --sim <udid> --duration 30 --interval-ms 10
xcodebuild test -workspace Examples/ProfilingStress/A2-SwiftUIConcurrency/A2.xcworkspace -scheme A2 \
  -destination 'platform=iOS Simulator,OS=latest,name=iPhone 17' -derivedDataPath DerivedData
```

### Background trips

Whether the kernel demotes the engine's realtime worker while the app is in the background, and whether iOS suspends
the app at all, needs a trip to the Home Screen in the middle of a run. A2UITests takes it with nobody at the phone:
`test_backgroundTrip_short_realtime` and `test_backgroundTrip_long_realtime` run the built-in `idle` scenario at 10 ms
with `-ProfWorkerPolicy realtime`, and press Home 30 s into the run (`XCUIDevice.shared.press(.home)`). After 5 s or
60 s they bring the app back with `activate()`, and the run goes on for another 30 s.
`test_backgroundTrip_short_interactive` and `test_backgroundTrip_long_interactive` do the same with `interactive`. The
5 s trip is meant as the sample of an app in the background and still running, the 60 s trip as the one iOS has
suspended; `stateBeforeActivate` (below) says which each actually was.

The device must be cabled, unlocked, and set to Auto-Lock Never (Settings, Display & Brightness), so it doesn't lock
during a run; a lock in the middle of one is a trip of its own. Run one:

```bash
(cd Examples/ProfilingStress/A2-SwiftUIConcurrency && tuist install && tuist generate --no-open)
xcodebuild test -workspace Examples/ProfilingStress/A2-SwiftUIConcurrency/A2.xcworkspace -scheme A2 \
  -destination 'platform=iOS,id=<udid>' -derivedDataPath DerivedData \
  -only-testing:A2UITests/A2UITests/test_backgroundTrip_long_realtime \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates PROF_ENGINE_COMMIT=$(git rev-parse --short HEAD)
```

Repeat `-only-testing:` for more than one; the long trips take about 2.5 minutes each with the launch. Demotion or a gap
in the samples fails nothing, since they are the measurement. A trip fails only when the run didn't complete around
it, and `completion` says how: `endedBeforeTrip`, `appGone` (the app wasn't running when the trip was over, so the test
didn't bring it back), `relaunched` (the report's run started after the Home press), `unknownStart` (the report's
`startedAt` is missing or unreadable, so a relaunch can't be ruled out; `startedAtParsed` is false), or
`noDoneElement`. The run's own verdict is not the result either: `doneLabel` and `summary.passed` can read `failed`
after a trip, since a suspended run falls below the sample-count floor and its watchdog logs a stall as long as the
suspension.

Each test prints an `A2UITEST_BACKGROUND_TRIP {json}` line in the xcodebuild log and attaches the same JSON to the
result bundle: first a partial one just before `activate()` (`"partial": true`, attachment `backgroundTrip <seconds> s
<policy> before activate`), so what the trip saw survives a failure after it, then the full one (`... result`). Read,
in order:

- `stateBeforeActivate`: the app's `XCUIApplication.state` just before `activate()`. `runningBackgroundSuspended`
  means iOS suspended the app, `runningBackground` that it kept running. This answers the open question: whether an
  app XCUITest launched gets suspended at all, or the test's connection keeps it running, as devicectl's `--console`
  does. `suspendedAfterSeconds` is how long after the Home press the app was first seen suspended (absent when it
  wasn't within the trip).
- `missingPingSeconds` and `missingRetrieveSeconds`: the watchdog's pings (`pingsSent` against `expectedPings`, one
  per 10 ms of the run) and the runner's once-a-second retrieves (`retrieves` against `expectedRetrieves`, one per
  second of sampling), as seconds lost. Both stop only when the whole process does, so a suspended app loses about
  the trip in both, and a worker that was merely starved loses neither. Each is good to a second or so.
- `largestSampleGapSeconds` and `largestSampleGapStartSeconds`: the longest time between two consecutive samples, and
  when it began, in seconds from the session's start. Compare it with `tripStartFromRunStartSeconds` and
  `tripEndFromRunStartSeconds`, the Home press and the return from the report's `startedAt` (the test runner runs on
  the device, so both are the device's clock; the session starts shortly after the run). A gap about as
  long as the trip, starting at it, means sampling stopped while the app was away. `samples` against
  `expectedSamples` (`samplingDuration / interval`) and `missingSamplingSeconds` say the same from the count.
- `applied`, `realtimeKernReturn`, `realtimeAtExit` and `realtimeDemotedSamples`, from the report's `run.workerPolicy`:
  under realtime, whether the worker got it, whether it still had it when it exited, and how many samples it took while
  the kernel had it demoted to timeshare (0: at none). Neither places a demotion in time: `realtimeDemotedSamples` is a
  count over the whole run, and `realtimeAtExit` is read once, about 30 s after the return, so a demotion the kernel
  lifted when the app came back shows only in the count.
- `suspensionMaxMs`, the longest main-thread suspension for a sample, and `summary`, the whole of the done marker's
  value, which has the report's file on the device.

The full report stays on the device, under the app's `Documents/profiling-reports/` (`summary.reportFile` has its
path). Copy it off with `devicectl device copy from`. The copy holds every report the app has written since it was
installed, named `<timestamp>-<scenario>.json`, so the newest idle report is the last trip's:

```bash
xcrun devicectl device copy from --device <udid> --domain-type appDataContainer --domain-identifier io.embrace.profiling.A2 \
  --source Documents/profiling-reports --destination Examples/ProfilingStress/out/background-trips
jq '{workerPolicy: .run.workerPolicy, gap: .statistics.largestSampleGap, subWindows: .statistics.externallySuspendedSubWindows}' \
  "$(find Examples/ProfilingStress/out/background-trips -name '*-idle.json' | sort | tail -1)"
```

`externallySuspendedSubWindows` lists every 3 s sub-window with its sample count, so the trip shows as sub-windows
with few samples or none.

Whether the app is suspended decides what the trip measures. Suspended, every thread stops, the worker with it, so the
gap is the trip and the realtime question is only whether the worker comes back realtime (`realtimeAtExit`). Kept
running, the worker goes on sampling in the background, and `realtimeDemotedSamples` says whether the kernel demoted it
there. run.sh's `--detach` is the other way to take the trip, by hand.

## A3: a 120 Hz game loop

`A3-GameLoop/` is stress app A3: a game loop that draws with Metal from a `CADisplayLink` on the main thread, in UIKit
(no SwiftUI, no MTKView), Swift 6 language mode and an iOS 15 deployment target. It asks what the engine costs a frame
loop at 10 ms and 100 ms on a 120 Hz device, whether the dropped frames line up with samples, and whether the sampler
is phase-locked to the frame (apps/a03-game-loop.md). Its architecture is `uikit-metal-game-loop`; its bundle id is
`io.embrace.profiling.A3`.

| Part | What it holds |
| --- | --- |
| `A3Scenarios/` | A Swift package (tools 6.0): the render loop, the frame accounting, the scenarios and their checks (library `A3Scenarios`), the sprite shader, and `A3ScenariosTests`, which runs every scenario through the harness in the test runner on a simulator, without the app, and checks the accounting on synthetic timestamps. |
| `Project.swift`, `A3/` | The Tuist app: a UIKit scene, the menu, the launch contract and the `profharness.done` marker (below the menu's table). Info.plist sets `CADisableMinimumFrameDurationOnPhone`, without which an iPhone gives a display link at most 60 Hz. Links `ProfilingHarness` and `A3Scenarios` (which bring in `_EmbraceProfilingInternal`), nothing else. |
| `A3UITests/` | The driver: launches the app per scenario, waits for `profharness.done`, reads the result from it. |

**The loop.** A view controller owns a `CAMetalLayer`, on a window of its own above the app's (`A3Stage`). A
`CADisplayLink` on the main run loop in `.common` mode asks for the rate with `preferredFrameRateRange`: at 120 Hz
minimum 80, maximum and preferred 120 (the spec's); at another rate above 60 Hz, minimum the larger of 60 and two thirds
of it; at 60 Hz and below, exactly the rate. Each callback reads `mach_absolute_time`, does the load's share of
`expected` as CPU work in the marker section (`profharness_marker_work`), draws the sprites (one instanced draw of a
quad, 256 by default) into the layer's next drawable, presents it and commits, and writes one record into storage
allocated before the run. The callback allocates nothing, logs nothing and takes no lock.

The load is a number of iterations, not a spin to a deadline as `profharness_marker_leaf` does: a deadline spin ends on
time however long the sampler kept the thread suspended inside it, which would hide the suspension from the callback's
length and the engine's cost from the frame timing. Fixed work takes as much longer as the thread was off the CPU, as a
game's update does. Spinning to a thread-CPU-time deadline would do too, at a Mach call per check.

How many iterations a microsecond of load takes is measured before the first callback (`loadWorkLaunchIterationsPerUs`,
the fastest of several trials after 30 ms of warm-up), but that is only the starting point. On a device the core has
not ramped its clock yet (DVFS): on an iPhone Pro at 120 Hz that one calibration gave 50-80% of the asked load, and a
different share in each run, which swamps the difference between engine-off and engine-on runs. So during the run's
warm-up (`warmupSeconds`) the loop corrects the rate from every callback: it measures the rate the core runs at now
(iterations over the update's time), takes the median of the last 15 measurements, and moves a quarter of the way to
it, at most 5% per callback. When the warm-up ends the rate is frozen for the measured window, so a core that slows
later (thermal throttling) lengthens the work, as it would a game's. burstLoad's 30% and 110% phases each have their
own rate and converge on their own share, since a core's clock follows how busy it has been: with one rate for both,
the simulator ran the 30% phase 18% long and the 110% phase on target. Even with its own rate the light phase can
drift after the warm-up (on the simulator it came out 4-15% long across runs after a 4 s warm-up), which
`load30AchievedPermille` shows. Without a warm-up the
launch rate stays, and the frame check says the load is uncalibrated against the running clock. **On a device, run
with a warm-up of at least 5 s** (`run.sh --warmup 10`, with the duration that much longer; the matrix uses 10 s).
The engine samples during the warm-up too, so the calibration also absorbs any steady slowdown it causes the update
(its suspensions, about 16 µs per 10 ms sample on an iPhone Pro, are 0.2% of the time): the engine's cost shows in the
measured window's hitches and callback tails against an engine-off run, not in `updateP50Ms`.

The details say how it went: `loadCalibration` (closed loop or launch only), `loadWorkIterationsPerUs` (the rate the
measured window used), `loadWorkAdjustments` (warm-up callbacks that moved it), `updateP50Ms`, and
`loadAchievedPermille`, the measured window's median update over its median `expected` (burstLoad:
`load30AchievedPermille` and `load110AchievedPermille`, and each phase's `load<percent>WorkIterationsPerUs` and
`load<percent>WorkAdjustments`). The frame check says so when an achieved load is more than 10%
(relative) off the asked one. The shader (`Shaders/Sprites.metal`) ships as
a resource and is compiled when the run starts, so a Mac without Xcode's Metal Toolchain builds the app too. The loop
keeps a callback past the 8 ms rule above when the load's share of the frame is longer than 8 ms (60 Hz at more than 48%,
or burstLoad's 110%): the game's frame is the unit of work here. The watchdog's pings wait for it, and nothing is near
its 250 ms stall threshold.

**The frame accounting** is the spec's, over the callbacks after the warm-up. For each pair of consecutive callbacks,
`actual` is the difference of their `timestamp`s and `expected` is the earlier one's `targetTimestamp − timestamp` (so a
rate the system caps, as Low Power Mode does, moves `expected` with it). A frame is dropped when `actual > 1.5 ×
expected`; its hitch time is `actual − expected`. (The later callback's own target describes the interval after it, so
judging by it would count a step from 60 Hz to 120 Hz as a dropped frame.) An interval over 250 ms, the watchdog's
stall threshold, is a paused link or a stalled main thread, which the watchdog judges: it is left out of the frames and
the hitch time and counted in `excludedLongIntervals` and `excludedLongIntervalsMs`. The hitch ratio is the hitch time
in ms per second measured, the run's span less those intervals (Apple's bands: good up to 5, critical over 10). Callback time is the callback's own `mach_absolute_time` span. The achieved rate
is frames per second measured. The display link's timestamps are on `mach_absolute_time`'s clock and the engine's
samples on `profharness_now_ns()`'s; the offset between them is read when the run starts and again when it ends
(`clockOffsetDriftUs`).

| Scenario | What it runs | Checks beyond the README's |
| --- | --- | --- |
| `frameLoad` | The loop at 120 Hz, 60% load, 256 sprites | `frameTiming` (informational), `droppedFrameAttribution` (informational) |
| `frameLoadFile` | frameLoad, file-backed (`-ProfStorage file` always) | as frameLoad, and `fileStorageHitches` (informational): its hitch ratio, to compare with frameLoad's |
| `sampleAlignment` | frameLoad; run it at `--interval-ms 10` and `100` | `notPhaseLocked`: the share of samples that found the main thread not running is within 5 points (or three binomial standard deviations, when a short run's few samples make that wider) of the share of time the main thread spent outside the callbacks. It needs the sampler's wake-up jitter (#927): without it, 100 ms lands on the same point of every frame |
| `lowPower` | frameLoad, with Low Power Mode on (set by hand: Settings > Battery) | `expectedTracksCap`: with Low Power Mode on for the whole run and the rate capped (the median `actual` over 1.25 times the period of the lower of the rate asked for and the screen's maximum), the cap is not counted as hitches: at most 5% of frames dropped and a hitch ratio of at most 10 ms/s, what an uncapped run at a load the frame has room for shows. A cap counted as hitches reads near 100% and hundreds of ms/s. With Low Power Mode off, or on without a cap, notApplicable; changed during the run, informational |
| `burstLoad` | The load alternates between 30% and 110% every 2 s | `burstPhases` (informational): frames, dropped frames by cause and hitch ratio per load (`load<percent>Dropped<Cause>`) |

**Options**, through `-ProfScenarioOptions` (`run.sh --load`, `--rate`, `--warmup` or `--scenario-options`), recorded in
`run.scenarioOptions`: `loadPercent` (above 0, up to 200, default 60; burstLoad takes none), `rateHz` (1–240, default 120),
`sprites` (default 256) and `warmupSeconds` (left out of the accounting, default 0). A value out of range fails the run.

**What each check reports:**

- **`frameTiming`** sums up the run; it fails only when the display link delivered fewer than 2 callbacks after the
  warm-up, or the recorder ran out of room (`callbacksNotKept`), which ends the measured window early. The details hold
  the numbers: `frames`, `droppedFrames`, `hitchMs`, `hitchRatioMsPerS`, `measuredSeconds`, `achievedHz`,
  `expectedMedianMs`, `actualMedianMs`, `callbackP50Ms`, `callbackP99Ms`, `callbackMaxMs`, `updateP50Ms`, `mainBusyShare` (callback
  time less the wait for a drawable, over the time measured), `drawableWaitMs`, `callbacksWithoutDrawable`, and the
  run's setup: `requestedRateHz`, `preferredFrameRateRange`, `load`, `sprites`, `warmupSeconds`, `screenMaximumHz`,
  `minimumFrameDurationDisabled` and `viewOnScreen`. `droppedFrameWindows` lists the dropped frames' start and end in
  seconds from the run's start (the 200 longest, in time order; `droppedFrameWindowsListed` says how many of how many), and
  `frameWindowStartSeconds` and `frameWindowEndSeconds` bound the time measured, so the follow-up analysis can relate
  them to the run's other timelines. Low Power Mode and the thermal state are in the report's `device` and `thermal`.
- **Why each frame dropped.** Each callback's record already holds what tells a late system from a slow frame: its
  start lateness (its start's `mach_absolute_time` less `link.timestamp`, both on the uptime clock, since
  `CACurrentMediaTime()` is `mach_absolute_time()` through the timebase), its update, its drawable wait, and the rest of
  its draw (encoding, present and commit). The link fires at a steady offset after `timestamp` (about 5 ms at 60 Hz on
  the iOS 27.3 simulator; `startLatenessP50Ms`), and a callback that runs past the frame delays the next ones, so what
  counts as late is the excess lateness: the start past the later of `timestamp` plus the run's median lateness and the
  end of the callback before. A dropped frame is classified from the callback inside it (`P`, the one at its start)
  against its `expected` (`E`), with `P`'s excess lateness:
  - `P` finished within the frame (its lateness plus its duration at most `E`): **lateLink**. The next callback didn't
    come at the next vsync though the loop had nothing left to do: the system delivered it late, or the main thread was
    busy outside the callback.
  - `P` ran past the frame with a drawable wait or a late start of more than a quarter of `E` (2.1 ms at 120 Hz), the
    larger deciding: **drawableWait**, or **lateLink** (`P` itself came late).
  - `P` ran past the frame otherwise and its update took at least as long as its draw: **slowUpdate**, the load's own
    work (burstLoad's 110%, a slow core, a suspension inside the update).
  - Otherwise (the draw, present and commit took the frame, or `P`'s timing is missing): **unknown**.

  The details count them (`droppedLateLink`, `droppedSlowUpdate`, `droppedDrawableWait`, `droppedUnknown`, which sum to
  `droppedFrames`), and the on-time frames whose callback started late in excess (`onTimeLateStart`) or waited for a drawable
  (`onTimeLongDrawableWait`) by more than a quarter of `E` without costing the frame. `startLatenessP50Ms`,
  `startLatenessP99Ms` and `drawableWaitP99Ms` give the usual values to judge the threshold by. For the listed dropped
  frames, lists parallel to `droppedFrameWindows` (same order, comma-separated) give each one's cause
  (`droppedFrameWindowCauses`), `P`'s start lateness raw and in excess, update and drawable wait
  (`droppedFrameWindowStartLatenessMs`, `droppedFrameWindowStartExcessLatenessMs`, `droppedFrameWindowUpdateMs`,
  `droppedFrameWindowDrawableWaitMs`) and the start lateness of the callback that ended it
  (`droppedFrameWindowEndLatenessMs`, `droppedFrameWindowEndExcessLatenessMs`), in ms. An excess below 0 is a start
  earlier than usual: after a skipped vsync the link often fires right at `timestamp`. `frameTiming`'s detail has the split too.
- **`droppedFrameAttribution`** counts the dropped frames with a sample in their first `expected`, against the on-time
  frames (`droppedWithSample`, `droppedWithoutSample`, `onTimeWithSample`, `onTimeWithoutSample`). Only the first
  `expected` counts so both kinds have the same exposure: a dropped frame is at least 1.5 times as long, and counting
  all of it would find a sample in it more often by chance (at 10 ms and 120 Hz an on-time frame holds one about 83% of
  the time, a dropped one always), blaming the engine whatever it did. With samples unrelated to the drops the two
  shares match. The dropped frames are split by cause as well (`droppedWithSample<Cause>`,
  `droppedWithoutSample<Cause>`), to show whether samples go with one cause only. It is done in the run, since the report keeps no sample timestamps (the scenarios collect them:
  `collectsSampleTimes`). A dropped frame with a sample is not proof the sample caused it; the engine's cost is the
  difference from an engine-off run.
- **`notPhaseLocked`** (sampleAlignment only) uses the thread state the engine read before suspending the main thread:
  not running is any state other than running, and samples with no state are left out (`alignmentUnknownState`). It
  is judged against the measured share of time outside the callbacks (`expectedNotRunningShare`), not the nominal
  `1 − load` (`nominalNotRunningShare`), since the draw and the run loop's own work take part of the frame too. It
  also reports the deviation in each 3 s sub-window (`alignmentWindows`) and fails with fewer than 30 samples.
  Every scenario records the alignment details; only sampleAlignment judges them.

**With the engine off** (`--engine off`) every A3 scenario runs as before, with no statistics block in its report; `droppedFrameAttribution` and
`notPhaseLocked` are notApplicable, as are criteria 2, 4 and 5, and summarize puts the runs in cells of their own.
The engine's cost is the difference between the two, which the matrix below measures.

In the test runner the game's window is on no scene (`viewOnScreen` says so), but the display link still fires and the
loop still draws into the layer's drawables. A simulator's display runs at 60 Hz whatever the request.

Run the scenarios on a simulator without the app (on a Mac whose Tuist doesn't work, too):

```bash
xcodebuild test -workspace Examples/ProfilingStress/A3-GameLoop/A3Scenarios/.swiftpm/xcode/package.xcworkspace \
  -scheme A3Scenarios -destination 'platform=iOS Simulator,OS=latest,name=iPhone 17' -derivedDataPath DerivedData \
  -skipPackagePluginValidation -skipMacroValidation
```

Each run is 10 s; each prints `PROFHARNESS_REPORT` and an `A3_RESULT` line, and writes the report to
`A3-GameLoop/A3Scenarios/.build/a3-reports/ios-<version>/`. They check the mechanics (the loop ran, frames were counted,
samples were taken or not), never a hitch budget.

Generate, build and run the app like A2; on a device, sign it for your team:

```bash
(cd Examples/ProfilingStress/A3-GameLoop && tuist install && tuist generate --no-open)
xcodebuild build -workspace Examples/ProfilingStress/A3-GameLoop/A3.xcworkspace -scheme A3 \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData PROF_ENGINE_COMMIT=$(git rev-parse --short HEAD)
Examples/ProfilingStress/run.sh A3 all --sim <udid> --duration 30 --interval-ms 10
xcodebuild build -workspace Examples/ProfilingStress/A3-GameLoop/A3.xcworkspace -scheme A3 \
  -destination 'generic/platform=iOS' -derivedDataPath DerivedData -allowProvisioningUpdates \
  DEVELOPMENT_TEAM=<team> PROF_ENGINE_COMMIT=$(git rev-parse --short HEAD)
Examples/ProfilingStress/run.sh A3 frameLoad --device <udid> --duration 40 --warmup 10 --interval-ms 10 --load 85 --rate 120
Examples/ProfilingStress/run.sh A3 frameLoad --device <udid> --duration 40 --warmup 10 --engine off --load 85 --rate 120
Examples/ProfilingStress/run.sh A3 sampleAlignment --device <udid> --duration 40 --warmup 10 --interval-ms 100
xcodebuild test -workspace Examples/ProfilingStress/A3-GameLoop/A3.xcworkspace -scheme A3 \
  -destination 'platform=iOS Simulator,OS=latest,name=iPhone 17' -derivedDataPath DerivedData
```

### The matrix

The engine's cost on frame pacing comes from many paired runs on a device. Drops there are rare (on a ProMotion
iPhone at 120 Hz, a burst of drops in some runs and none in others), so one engine-on run against one engine-off run
can't tell the engine from chance. `run.sh A3 matrix` runs frameLoad with the engine off and on at each rate, load and
interval, 5 engine-on runs per cell by default, and `run.sh summarize` turns them into the engine's cost per cell:

```bash
Examples/ProfilingStress/run.sh A3 matrix --device <udid> --dry-run        # the plan and its time, nothing run
Examples/ProfilingStress/run.sh A3 matrix --device <udid> --out Examples/ProfilingStress/out/a3-matrix-iphone
Examples/ProfilingStress/run.sh A3 matrix --device <udid> --rates 120,60 --out Examples/ProfilingStress/out/a3-matrix-full
Examples/ProfilingStress/run.sh summarize Examples/ProfilingStress/out/a3-matrix-iphone
```

- **What it runs.** The defaults are the first device pass: 120 Hz, loads 30, 60 and 85%, the engine off and on at
  100 and 10 ms, 5 engine-on runs per cell, each run 130 s with a 10 s warm-up (120 s measured). That is 48 runs,
  about 2 h 6 min. `--rates 120,60` is the spec's full matrix, 96 runs, about 4 h 13 min. `--loads`, `--intervals`,
  `--reps`, `--duration`, `--warmup` and `--cooldown` change the rest; `--dry-run` prints every run and the estimate
  (each run's duration plus about 25 s to launch it and collect its report, plus the cooldowns).
- **The order.** For each rate, then each load: an engine-off run, then 5 blocks of the engine-on intervals, each block
  followed by an engine-off run; odd blocks take the intervals as given and even ones reversed (off, 100, 10, off, 10,
  100, off, ...). Every engine-on run has an engine-off run on each side of its block, which is its pair, and two
  neighbouring blocks share the off-run between them, so a group of 5 reps and 2 intervals is 10 engine-on runs and 6
  engine-off ones rather than 10 of each. A steady drift in the phone's state (its temperature, its battery) shifts the
  two neighbours' mean as much as the run between them, give or take half a run's drift either way, which the
  reversed blocks cancel (exactly for an even `--reps`; with 5, to a tenth of a run's drift). Runs within a group go back to back; `--cooldown` (60 s) is a pause before each group after
  the first, where no off-run is shared.
- **The device.** Before each run run.sh reminds you to keep the phone on its cable or Wi-Fi with Auto-Lock off (Never),
  Low Power Mode off and no other app open. It installs the app once, at the start.
- **Resuming and failures.** `--out` holds `matrix.json` (the plan in order: each run's rate, load, engine, interval
  and scenario options, its position in its block, its off-run neighbours, and its status, attempts, report and
  exclusions, rewritten after every run) and `runs/<run>/attempt-<n>/`, one run directory per try. Running the same
  command with the same `--out` skips the runs that have a report; run.sh refuses an `--out` that holds a matrix with
  other options or another device. Rates, loads and intervals are taken in base 10 without leading zeros (`060` is
  60). A run that ends without a report is tried once more, then marked failed, and the matrix goes on; after 3 failed
  runs in a row it stops, since the phone is likely gone, and a rerun tries the failed ones again. Every try gets a new
  attempt directory, and only the report `matrix.json` names counts, so an interrupted try never counts twice.
- **Testing the driver.** `tests/matrix-driver-test.sh` checks the plan, the retry, resuming and the rest through
  fake runs, with no device or Xcode, and `tests/detach-test.sh` checks `--detach` against a fake `xcrun`; both run
  in any bash shell, on Linux or a Mac.
- **Exclusions.** A run is kept on disk but left out of the analysis, with its reason in `matrix.json` and in the
  summary, when its thermal state changed (`thermal.changes` lists more than the start), a frame interval over 250 ms
  was left out of its timing (`excludedLongIntervals` > 0), Low Power Mode was on or changed, or its achieved load
  (`loadAchievedPermille`) is more than 10% off the asked load, relative to it. run.sh checks each report as it
  comes in (`profharness-summarize --a3-exclusions <report>`), and summarize decides again from the reports.

**Reading the analysis.** summarize finds a matrix by its `matrix.json`, or, in any directory, by A3 runs at a
constant load with the engine both on and off (their neighbours are then the nearest engine-off runs of the same
options by start time). After its usual tables, which give the matrix's runs a column per load and a row per interval,
it adds `### A3 engine cost`, one row per rate, load and interval:

- **Engine cost** is each valid engine-on run's hitch ratio minus the mean of its valid engine-off neighbours,
  averaged over the cell's runs, with a 95% bootstrap interval: 10,000 resamples of the runs' differences with a
  fixed seed, so the same reports give the same interval. The same paired difference is given for the dropped
  frames per 60 s, as a share of frames, and for the callback p99. An engine-on run whose neighbours are both excluded
  or missing is listed and left out.
- **The verdict** compares the interval with the spec's budgets: 100 ms at 30% and 60%, hitch cost ≤ 0.5 ms/s and
  no increase in dropped frames beyond the repetition noise; 100 ms at 85%, ≤ 1 ms/s and ≤ 1 extra drop per 60 s;
  10 ms at 30% and 60%, ≤ 2 ms/s and extra drops ≤ 1% of frames; 10 ms at 85% reported, not gated. A budget passes
  when the interval's upper end is within it, fails when its lower end is above it, and is inconclusive when the
  interval straddles it (or with fewer than 2 paired runs). "No increase beyond the noise" is the extra drops per 60 s
  against 0: it fails when the interval's lower end is above 0 and passes when the interval includes 0 or lies below
  it. A cell passes when all its budgets pass and fails when one fails. A simulator's cells get no verdict
  (`simulator: no verdict`), since its display link follows no real panel. With 5 runs a percentile bootstrap interval is on the
  narrow side, and neighbouring runs that share an off-run are not independent, so read an interval that only just
  clears a budget as inconclusive.
- **Causes**: dropped frames per 60 s by cause (lateLink, slowUpdate, drawableWait, unknown), over the cell's paired
  engine-on runs against the engine-off runs they were paired with.
- **Attribution**, pooled over the cell's engine-on runs: the dropped frames with a sample in their first `expected`
  against the on-time frames with one, overall and by cause, with a one-sided Fisher's exact test of the dropped frames
  having a sample more often. A small p says samples go with the drops; the engine cost says whether they add any.
- **Suspension** p99 and max: the worst over the cell's engine-on runs.
- **Excluded runs**, each with its reasons, and the planned runs that failed.

`--json` carries the same as `a3Matrix`, with each engine-on run's differences and the off-runs it was paired with.

## run.sh

`run.sh` runs an app through the contract, collects its reports, builds the XCFramework, and summarizes. It runs
on a Mac with Xcode; `run.sh --help` lists every option.

### Running scenarios

(A3's matrix, `run.sh A3 matrix`, is described in A3's section, "The matrix".)

```bash
Examples/ProfilingStress/run.sh SampleApp all --sim <udid> --duration 10 --interval-ms 10
Examples/ProfilingStress/run.sh SampleApp marker                  # the booted simulator
Examples/ProfilingStress/run.sh SampleApp crashMidSession --repeat 20
Examples/ProfilingStress/run.sh path/to/Other.app lockStorm --device <udid>
Examples/ProfilingStress/run.sh path/to/MacApp.app idle          # macOS: runs the executable
Examples/ProfilingStress/run.sh SampleApp idle --device <udid> --duration 1000 --interval-ms 10   # a long run
Examples/ProfilingStress/run.sh SampleApp cpuContention --repeat 3 --worker-policy interactive    # another worker policy
Examples/ProfilingStress/run.sh SampleApp idle --device <udid> --duration 180 --interval-ms 10 --detach --timeout 420
```

A **long run** (`--duration 1000 --interval-ms 10`, about 100,000 samples) is for the suspension tail: the report's
p99.9, and the histogram's counts over 1 ms and 16 ms. The default timeout, the duration plus 120 s, covers it: the
launch and the teardown take seconds whatever the duration, and the runner's memory and its report stay bounded
(the harness's own long runs, `RealRunTests.test_longRun_*`, check both).

**`--worker-policy realtime|interactive`** passes `-ProfWorkerPolicy`, so the engine's worker runs under that policy
(`ProfilingConfiguration.workerPolicy`) instead of the engine's default, `realtime`, to compare them. Without it
run.sh asks for none.

**`--engine off`** passes `-ProfEngine off`: the run does everything but start the engine, for the no-profiling
baseline. run.sh refuses it for crashMidSession, recoverCheck and lifecycle, which need the engine's session, and
leaves them out of `all`. **`--scenario-options <json>`** passes `-ProfScenarioOptions`; for A3, `--load <percent>`, `--rate <hz>` and
`--warmup <s>` build it (`{"loadPercent": "85", "rateHz": 60, "warmupSeconds": "10"}`; `--load` takes a percentage above 0),
and can't be combined with `--scenario-options`.

**`--detach`** (with `--device` only) launches the app without devicectl's `--console`. An attached console keeps iOS
from suspending the app, so with it a run sent to the Home Screen keeps sampling and the realtime worker is never
demoted. Detached, you can background the app by hand during the run (a long `--duration`, and a `--timeout` that
leaves room) and see whether the kernel demotes the realtime worker: the report's `run.workerPolicy.realtimeDemotedSamples`
and `realtimeAtExit`. What it loses is the console: `console.log` only says the run was detached, so there is no
`PROFHARNESS_REPORT` line to fall back on and no `PROFHARNESS_DEADLOCK` or `PROFHARNESS_ERROR` line; the verdict comes
from the report and the `.deadlock` marker copied from the device, and a run that writes neither is a crash. It needs
`jq` (macOS 15 and later have it). crashMidSession and recoverCheck work as usual. The A3 matrix doesn't take it.

- **The app** is `SampleApp`, `A2` or `A3`, which run.sh finds in `DerivedData/Build/Products` at the repository root (or in
  `$PROFHARNESS_DERIVED_DATA`), or a path: an iOS or tvOS `.app` for `--sim` and `--device`, a macOS `.app`,
  or a macOS executable. Without `--sim` or `--device` an iOS app runs on the booted simulator.
- **The scenario** is any scenario the app knows, or `all` for every built-in one in order (crashMidSession is
  followed by the recoverCheck that recovers its session), then for `A2` and `A3` the app's own (`run.sh scenarios A2`
  and `run.sh scenarios A3` list them).
- **`--repeat n`** runs the scenario n times. For crashMidSession or recoverCheck it runs the pair
  crashMidSession, recoverCheck n times. recoverCheck finds a session only right after crashMidSession in the
  same invocation, since that is the only time the two share a report root (below).
- **Each run has its own report root**: run.sh passes `-ProfReportDir profharness-runs/<invocation>-<n>`
  (relative, so under the app's `Documents`, or `Caches` on tvOS), and the app writes `profiling-reports/` and
  `profiling-sessions/` there. Only that directory's reports are collected, so a report from another run can't
  be taken for this one's. recoverCheck shares the root of the crashMidSession before it. A macOS app that isn't
  sandboxed gets a root in `$TMPDIR` instead, so it needs no access to `Documents`. run.sh removes the roots on
  the simulator and the Mac when the run is done; on a device they stay until the app is deleted.
- **Simulator**: run.sh boots the simulator if needed, installs the app and launches it with
  `xcrun simctl launch --console-pty`, passing the contract as launch arguments and as `SIMCTL_CHILD_PROF_*`
  variables. It waits for the app to exit, and stops it after the duration plus 120 s (`--timeout`).
- **Device**: run.sh installs and launches with `xcrun devicectl`, passing the contract only as
  `--environment-variables` (devicectl would read app arguments as its own options), and copies the run's
  report root from the app's data container with `devicectl device copy from`, logging to
  `devicectl-copy.log`. The app must be signed for the device. With `--detach` the launch returns at once: run.sh
  reads the app's pid from `devicectl device process launch --json-output` (`result.process.processIdentifier`;
  one found under another key is checked against the app's executable), or failing that finds it in
  `devicectl device info processes` by its executable (`.../<App>.app/<executable>`). It then checks every 5 s whether
  the pid is still among the running processes (time measured on the clock, so slow polls stretch the timeout by
  at most one poll), and on the timeout runs `devicectl device process terminate`, then `--kill` 5 s later if the
  app is still there. A poll that fails or has no running processes is a failed poll; after 3 in a row run.sh stops
  polling, waits out the timeout and then collects the report, and a run that leaves none is `noReport` with the
  reason. So is a failed launch. With no pid found at all, run.sh waits out the timeout, and a run that leaves no
  report timed out. devicectl's output goes to `devicectl-detached.log`, and `run.json` carries `"launch": "detached"`.
- **macOS**: run.sh runs the executable with the arguments and the `PROF_*` variables.

Each run gets a new directory under `--out` (default `Examples/ProfilingStress/out/<UTC time>/`, ignored by
git); run.sh never reuses one that exists, so an earlier run's files can't stand in for a run that wrote none:

| File | What it is |
| --- | --- |
| `console.log` | The app's standard output and error; with `--detach`, only a note that the run was detached, its pid and how it ended. |
| `reports/` | The report files and `.deadlock` markers the run wrote in its report root. A file that isn't this run's report (another scenario, a start before the run's, or cut short) is renamed `*.rejected`. |
| `report.json` | Only when `reports/` has no report of the run: the console's `PROFHARNESS_REPORT` line, if it is a complete report of the run. A line cut short goes to `report.json.partial` instead. |
| `crash/` | Crash reports for the app written during the run (simulator and macOS). After a crash or a deadlock run.sh waits up to 10 s for one. |
| `devicectl-detached.log`, `launch.devicectl.txt`, `processes.devicectl.txt` | With `--detach`: devicectl's output and run.sh's notes on each poll, devicectl's launch JSON (the pid), and its last `info processes` JSON. Named `.txt` so `summarize` doesn't read them as reports. |
| `run.json` | run.sh's record: app, scenario, device, exit status where known, result, the report it judged by, and why. |

The report files are written atomically, so run.sh prefers them to the console line, which a crash can cut
short. It checks a report without a JSON parser: the file must be one complete JSON object, its `run.scenario`
the run's scenario, and its `run.startedAt` no earlier than the run's start (with 60 s of slack for a device's
clock).

The result is `pass`, `fail` (the report failed), `deadlock` (the report says so, or the abort guard's
`PROFHARNESS_DEADLOCK` line or marker), `crash`, `timeout`, or `noReport`. `simctl` and `devicectl` don't
pass the app's exit status through, so on a simulator or device the report decides; a run that ends with
no report and no `PROFHARNESS_ERROR` line is counted as a crash. A run still going after its timeout gets
SIGTERM, then SIGKILL 5 s later. run.sh exits 0 when every run passed (crashMidSession killing itself on purpose
passes), 1 when one did not, and 2 for a usage or setup error (a simulator that doesn't boot, an install that
fails, no data container); a setup error during a run is recorded in its `run.json` too. Known findings don't
change run.sh's exit status; `summarize` is where they are left out.

### Summarizing

```bash
Examples/ProfilingStress/run.sh summarize Examples/ProfilingStress/out/<run> [--json] [--known-finding <scenario>]...
```

This builds and runs `profharness-summarize`, which reads every report, `run.json` and `.deadlock` marker under
the directory, counts each run once, and prints a Markdown table: one row per architecture and device, one
column per scenario, each cell `pass`, `FAIL` (or another result), or `2/3 pass` for repeated runs. A details
table follows with the sample count, the suspension p99 and max, the suspension p99.9, the marker hit rate against
its duty cycle, the share of walks reaching `main`, the async frames per sample (and, for scenarios that collect their
stacks, the share of samples in async code and how many of those and of the rest reach `main`, with `split unreliable
in n of m runs` where the symbols disagree with the engine's count), F1 stalls, the thermal state and the failure reasons. `--json` prints the same as JSON.
The thermal column is the hottest state any run of the cell reached and the largest share of a run's time above
nominal (`nominal`, `serious 38%`), and the F1 stalls column counts by state the stalls that began above nominal. The
column is left out when no report has `thermal`.
A run that asked for a worker policy other than the engine's default (`--worker-policy interactive`), or didn't get
the one it asked for, carries it in its architecture (`native-swiftui-sample (worker interactive)`,
`... (worker realtime, applied interactive)`, or `(worker default, applied interactive)` when the engine's default
realtime was refused), so runs under different policies get cells of their own; a run at the
engine's default carries none. A run with the engine off (`--engine off`) carries `(engine off)` in its architecture
for the same reason. Runs with different scenario options get cells of their own, the options in the scenario's
column (`frameLoad (loadPercent=30, rateHz=120)`; a matrix's run with no report takes the options `matrix.json`
planned for it), and A3's engine-on runs (or any with scenario options) of one architecture on one device at more than
one sampling interval carry it in their architecture (`uikit-metal-game-loop (interval 10 ms)`); every other app's
runs share their rows whatever their intervals. A directory with A3
runs both on and off also gets A3's engine cost (A3's section, "The matrix"). A run
is counted once: every report under a run's directory is that run's, and when the report its `run.json` names
doesn't decode, the newest decodable report of its scenario there stands in for it.

It exits 0 when every run passed and 1 when one did not. `--known-finding <scenario>` (repeatable) names a
scenario whose failure is a known finding rather than a regression (an open question not decided yet): a run
of it whose report failed still shows its result and numbers, marked `FAIL (known finding)`, but doesn't count
against the exit status. A crash, deadlock, timeout or missing report in that scenario is not the known finding
and still counts.

### The XCFramework

```bash
Examples/ProfilingStress/run.sh build-xcframework [--out <dir>] [--platforms ios,ios-simulator,tvos,tvos-simulator,macos]
```

This archives the `ProfilingHarnessKit` product (the engine and the harness, as one dynamic library) for each
platform (by default iOS and the iOS simulator), adds `profharness.h`, an umbrella header and a module map to
each framework, and combines them with their dSYMs into `ProfilingHarnessKit.xcframework` (default
`Examples/ProfilingStress/out/xcframework/`). Embed it in the app and call the C ABI: `#include
<ProfilingHarnessKit/profharness.h>` from C, or `import ProfilingHarnessKit` from Swift. Only the C ABI is
exported as an interface; the framework has no Swift module.

The archive signs the simulator slices as bundles (ad hoc), which seals the framework's files, and SwiftPM has no
step between linking and signing to add the headers in. So run.sh signs each framework that came out with a
bundle signature again, ad hoc (`codesign --force --sign -`), after adding them, and verifies it. Slices with
only the linker's signature seal no files and are left as they are. An app re-signs the framework when it embeds
it.

## CI

- **Build Example Apps** (`build-example-apps.yml`, every pull request) builds the harness for the iOS
  simulator, then generates the sample app with Tuist and builds it.
- **Profiling Harness** (`profiling-harness.yml`) runs nightly, on demand (with a duration per scenario), and
  on a pull request labeled `ci:stress`. It builds the sample app, boots an iOS simulator, runs
  `run.sh SampleApp all`, writes the `summarize` table to the job summary, and uploads every run's directory as
  the `profiling-harness-reports` artifact. Its verdict is summarize's, with the scenarios in the workflow's
  `KNOWN_FINDINGS` passed as `--known-finding`. The list is empty today. cpuContention was on it while the
  profiler's worker ran at `USER_INITIATED` and its `USER_INTERACTIVE` burners starved it; since the worker runs
  realtime by default (the engine's DECISIONS.md SA-17) it passes, and a failure of it fails the job.
  The job fails when run.sh exits 2 (a setup error), when summarize exits non-zero (a run failed other than as
  a known finding, or summarize itself failed), or when run.sh and summarize disagree other than over known
  findings: the runs run.sh didn't pass must be just the known-finding runs summarize counted, one run per
  `run.json`.
