//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness
import ProfilingHarnessC
import SwiftUI

/// Structured concurrency, streams and actor hops on the main actor: whether the sampler copes with the runtime's own
/// machinery (task groups, executor enqueues under runtime locks) while it suspends the main thread.
enum ConcurrencyScenarios {
    static var taskGroup: Scenario {
        Scenario(
            name: "taskGroup",
            summary: "withTaskGroup of 64 children, round after round: half @MainActor (on main, in the marker), half nonisolated (on the cooperative pool, never sampled).",
            marker: .dutyCycle,
            collectsStacks: true,
            assess: { assessment in
                [A2Checks.asyncTagPresent(assessment), A2Checks.noWatchdogEvents(assessment), poolHalfUnsampled(assessment), A2Checks.asyncSplit(assessment)]
            },
            run: { context in
                A2Tasks.startOnMain(context) { await a2TaskGroupRounds(context) }
            })
    }

    /// Only the main thread is sampled, so no sample may hold the pool children's function. The marker, which only the
    /// main-actor children call, is judged against its duty cycle by criterion 5.
    static func poolHalfUnsampled(_ assessment: ScenarioAssessment) -> ScenarioCheck {
        let pool = A2Checks.samples(assessment, inFunction: "a2PoolChildWork")
        let main = A2Checks.samples(assessment, inFunction: "a2MainChildWork")
        return ScenarioCheck(
            name: "poolHalfUnsampled", status: pool.total > 0 && pool.matching == 0 ? .pass : .fail,
            detail: "\(pool.matching) of \(pool.total) samples hold the pool children's a2PoolChildWork (expected 0); \(main.matching) hold the main-actor children's a2MainChildWork"
        )
    }

    static var asyncStream: Scenario {
        let counters = A2Counters()
        return Scenario(
            name: "asyncStream",
            summary: "A background thread yields into an AsyncStream at 1 kHz; a @MainActor consumer takes each element with for await and updates @Published state a SwiftUI view shows.",
            collectsStacks: true,
            assess: { assessment in
                [A2Checks.asyncTagPresent(assessment), consumerSampled(assessment, counters: counters), A2Checks.asyncSplit(assessment)]
            },
            run: { context in startStream(context, counters: counters) })
    }

    static func startStream(_ context: ScenarioContext, counters: A2Counters) {
        var captured: AsyncStream<Int>.Continuation?
        let stream = AsyncStream<Int>(bufferingPolicy: .bufferingNewest(4096)) { captured = $0 }
        guard let continuation = captured else {
            context.recordError("AsyncStream did not hand out its continuation")
            return
        }
        context.startThread(name: "streamProducer", qos: .userInitiated) { context in
            var produced = 0
            var deadline = profharness_now_ns()
            while !context.isFinished {
                continuation.yield(produced)
                produced += 1
                deadline += 1_000_000
                let now = profharness_now_ns()
                if deadline > now {
                    usleep(UInt32((deadline - now) / 1000))
                } else if now - deadline > 50_000_000 {
                    deadline = now  // fell far behind: don't burst to catch up
                }
            }
            counters.set("produced", Double(produced))
            continuation.finish()
        }
        context.addTeardown {
            context.setDetail("streamProduced", String(Int(counters.value("produced") ?? 0)))
            context.setDetail("streamReceived", String(Int(counters.value("received") ?? 0)))
        }
        A2Tasks.startOnMain(context) {
            let model = A2StreamModel()
            A2Stage.shared.present(A2StreamView(model: model))
            // @Sendable, so the closure isn't main-actor isolated: the runner calls teardowns off the main thread.
            context.addTeardown { @Sendable in Task { @MainActor in A2Stage.shared.dismiss() } }
            await a2StreamConsumerLoop(stream, model: model, counters: counters)
        }
    }

    static func consumerSampled(_ assessment: ScenarioAssessment, counters: A2Counters) -> ScenarioCheck {
        let consumer = A2Checks.samples(assessment, inFunction: "a2StreamConsume")
        let produced = Int(counters.value("produced") ?? 0)
        let received = Int(counters.value("received") ?? 0)
        return ScenarioCheck(
            name: "consumerSampled", status: consumer.matching > 0 && received > 0 ? .pass : .fail,
            detail: "\(consumer.matching) of \(consumer.total) samples hold the consumer (a2StreamConsume); \(received) of \(produced) elements received")
    }

    static var actorHop: Scenario {
        let counters = A2Counters()
        return Scenario(
            name: "actorHop",
            summary: "A @MainActor loop awaits a custom actor's method over and over: two hops (main to actor and back) per await, as fast as it goes.",
            collectsStacks: true,
            assess: { assessment in
                [A2Checks.asyncTagPresent(assessment), A2Checks.noWatchdogEvents(assessment), hopRate(counters), A2Checks.asyncSplit(assessment)]
            },
            run: { context in
                A2Tasks.startOnMain(context) { await a2ActorHopLoop(context, counters: counters) }
                context.addTeardown {
                    context.setDetail("hops", String(Int(counters.value("hops") ?? 0)))
                    context.setDetail("hopsPerSecond", String(format: "%.0f", counters.value("hopsPerSecond") ?? 0))
                }
            })
    }

    /// The spec asks for 10,000 hops a second, within 10% of engine-off. The loop is unpaced, so its rate is the most the
    /// main actor and the actor's executor manage with the sampler running; the engine-off comparison is a second run at
    /// `-ProfIntervalMs 1000` (one sample a second), since a run cannot switch the engine off.
    static func hopRate(_ counters: A2Counters) -> ScenarioCheck {
        let rate = counters.value("hopsPerSecond") ?? 0
        return ScenarioCheck(
            name: "hopRate", status: rate >= 10_000 ? .pass : .fail,
            detail: String(
                format: "%.0f hops per second (pass at 10,000); compare with a run at -ProfIntervalMs 1000 for the spec's engine-off ratio", rate))
    }
}

/// actorHop's actor: a counter on its own executor.
actor A2HopActor {
    private var value = 0

    func hop() -> Int {
        value &+= 1
        return value
    }
}

/// taskGroup: rounds of 64 children until the run ends.
@MainActor @inline(never)
func a2TaskGroupRounds(_ context: ScenarioContext) async {
    var rounds = 0
    while !context.isFinished && !Task.isCancelled {
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                if index.isMultiple(of: 2) {
                    group.addTask { @MainActor in a2MainChildWork(milliseconds: 2) }
                } else {
                    group.addTask { _ = a2PoolChildWork(milliseconds: 2) }
                }
            }
        }
        rounds += 1
    }
    context.setDetail("taskGroupRounds", String(rounds))
}

/// A main-actor child: marker calls for `milliseconds`.
@MainActor @inline(never)
func a2MainChildWork(milliseconds: UInt64) {
    let end = profharness_now_ns() + milliseconds * 1_000_000
    repeat {
        profharness_marker_leaf(250)
    } while profharness_now_ns() < end
}

/// A pool child: its own spin, never the marker (the marker's duty cycle counts every thread's time in it).
@inline(never)
func a2PoolChildWork(milliseconds: UInt64) -> UInt64 {
    a2Spin(nanoseconds: milliseconds * 1_000_000)
}

/// asyncStream's consumer.
@MainActor @inline(never)
func a2StreamConsumerLoop(_ stream: AsyncStream<Int>, model: A2StreamModel, counters: A2Counters) async {
    for await value in stream {
        a2StreamConsume(value, model: model)
        counters.add("received", 1)
        if Task.isCancelled { break }
    }
}

/// One element: the @Published update and a little work, as a view model's handler does.
@MainActor @inline(never)
func a2StreamConsume(_ value: Int, model: A2StreamModel) {
    model.receive(value)
    _ = a2Spin(nanoseconds: 150_000)
}

/// actorHop: hops until the run ends, then records the rate.
@MainActor @inline(never)
func a2ActorHopLoop(_ context: ScenarioContext, counters: A2Counters) async {
    let actor = A2HopActor()
    let start = profharness_now_ns()
    var hops = 0
    while !context.isFinished && !Task.isCancelled {
        for _ in 0..<50 { _ = await actor.hop() }
        hops += 100
        // As it goes, so the numbers are there when the run's teardown and checks read them.
        if hops % 10_000 == 0 {
            let seconds = Double(profharness_now_ns() - start) / 1e9
            counters.set("hops", Double(hops))
            counters.set("hopsPerSecond", seconds > 0 ? Double(hops) / seconds : 0)
        }
    }
}

/// Busy work that is no marker: arithmetic, with a clock read every 1,024 iterations.
@inline(never)
func a2Spin(nanoseconds: UInt64) -> UInt64 {
    let end = profharness_now_ns() + nanoseconds
    var accumulator: UInt64 = 0
    repeat {
        var index: UInt64 = 0
        while index < 1024 {
            accumulator = accumulator &* 31 &+ index
            index &+= 1
        }
    } while profharness_now_ns() < end
    return accumulator
}

/// Named numbers a scenario's threads record and its checks read. Thread-safe.
final class A2Counters: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Double] = [:]

    func set(_ key: String, _ value: Double) {
        lock.lock()
        values[key] = value
        lock.unlock()
    }

    func add(_ key: String, _ amount: Double) {
        lock.lock()
        values[key, default: 0] += amount
        lock.unlock()
    }

    func value(_ key: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }
}

/// asyncStream's view model.
@MainActor
final class A2StreamModel: ObservableObject {
    @Published private(set) var latest = 0

    func receive(_ value: Int) {
        latest = value
    }
}

struct A2StreamView: View {
    @ObservedObject var model: A2StreamModel

    var body: some View {
        VStack(spacing: 12) {
            Text("asyncStream").font(.headline)
            Text("Latest element \(model.latest)").monospacedDigit()
        }
    }
}
