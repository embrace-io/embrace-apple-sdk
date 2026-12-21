//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness
import ProfilingHarnessC
import SwiftUI

/// SwiftUI's own main-thread work (the attribute graph, view bodies, layout) as the workload: system frames compiled
/// with frame pointers, and no async code, so these are the synchronous baseline for reaching main.
enum ViewScenarios {
    static var viewGraph: Scenario {
        let counters = A2Counters()
        return Scenario(
            name: "viewGraph",
            summary: "A LazyVStack of 1,000 rows and a 100x100 grid, every cell reading shared state that changes 60 times a second.",
            collectsStacks: true,
            assess: { assessment in [rendered(counters), A2Checks.asyncSplit(assessment)] },
            run: { context in
                MainActor.assumeIsolated { startViewGraph(context, counters: counters) }
            })
    }

    @MainActor
    static func startViewGraph(_ context: ScenarioContext, counters: A2Counters) {
        let model = A2TickModel()
        let bodies = A2BodyCounter()
        A2Stage.shared.present(A2ViewGraphView(model: model, bodies: bodies), for: context)
        bodies.reset()  // the first layout's bodies are not an update's
        addRenderTeardown(context, counters: counters)
        var ticks = 0
        A2Ticker.start(context, interval: 1.0 / 60) {
            ticks += 1
            model.tick &+= 1
            if ticks % 30 == 0 { model.scrollTarget = Int(context.random(in: 0...999)) }
            A2Render.timed(counters, bodies: bodies)
        }
    }

    static var observation: Scenario { makeObservation(name: "observation", forceFallback: false) }

    /// observation on the ObservableObject path whatever the OS, so an iOS 17+ simulator covers the fallback too.
    static var observationFallback: Scenario { makeObservation(name: "observationFallback", forceFallback: true) }

    static func makeObservation(name: String, forceFallback: Bool) -> Scenario {
        let counters = A2Counters()
        return Scenario(
            name: name,
            summary: forceFallback
                ? "observation, always through ObservableObject (the path below iOS 17)."
                : "50 models of 100 properties (5,000), all changed in one transaction 10 times a second, observed by 2,000 views: Observation on iOS 17 and later, ObservableObject below.",
            collectsStacks: true,
            assess: { assessment in [rendered(counters), A2Checks.asyncSplit(assessment)] },
            run: { context in
                MainActor.assumeIsolated { startObservation(context, counters: counters, forceFallback: forceFallback) }
            })
    }

    static let observationModels = 50
    static let observationViews = 2000

    @MainActor
    static func startObservation(_ context: ScenarioContext, counters: A2Counters, forceFallback: Bool) {
        addRenderTeardown(context, counters: counters)
        let bodies = A2BodyCounter()
        if #available(iOS 17, *), !forceFallback {
            context.setDetail("observationPath", "Observation")
            let models = (0..<observationModels).map { _ in A2ObservedModel() }
            A2Stage.shared.present(A2ObservedGrid(models: models, bodies: bodies), for: context)
            bodies.reset()
            A2Ticker.start(context, interval: 0.1) {
                for model in models { model.bumpAll() }
                A2Render.timed(counters, bodies: bodies)
            }
        } else {
            context.setDetail("observationPath", forceFallback ? "ObservableObject (forced)" : "ObservableObject")
            let models = (0..<observationModels).map { _ in A2PublishedModel() }
            A2Stage.shared.present(A2PublishedGrid(models: models, bodies: bodies), for: context)
            bodies.reset()
            A2Ticker.start(context, interval: 0.1) {
                for model in models { model.bumpAll() }
                A2Render.timed(counters, bodies: bodies)
            }
        }
    }

    /// At the run's end: the render numbers into the report's details, and the views off the screen.
    static func addRenderTeardown(_ context: ScenarioContext, counters: A2Counters) {
        context.addTeardown {
            let renders = counters.value("renders") ?? 0
            context.setDetail("renders", String(Int(renders)))
            context.setDetail("cellBodies", String(Int(counters.value("cellBodies") ?? 0)))
            context.setDetail("renderMeanMs", String(format: "%.2f", renders > 0 ? (counters.value("renderTotalMs") ?? 0) / renders : 0))
            context.setDetail("renderMaxMs", String(format: "%.2f", counters.value("renderMaxMs") ?? 0))
            Task { @MainActor in A2Stage.shared.dismiss() }
        }
    }

    /// The updates reached the views: their cells' bodies ran again after the first layout. The spec's hitch time ratio
    /// against engine-off needs the display's frame times on a device (A3 defines the method); the report has each
    /// update's duration instead.
    static func rendered(_ counters: A2Counters) -> ScenarioCheck {
        let renders = Int(counters.value("renders") ?? 0)
        let bodies = Int(counters.value("cellBodies") ?? 0)
        return ScenarioCheck(
            name: "rendered", status: bodies > 0 ? .pass : .fail,
            detail: String(
                format: "%d cell bodies over %d updates (pass at more than 0), mean %.2f ms, max %.2f ms per update", bodies, renders,
                renders > 0 ? (counters.value("renderTotalMs") ?? 0) / Double(renders) : 0, counters.value("renderMaxMs") ?? 0))
    }
}

/// How many times the scenario's cells ran their `body`: what says an update reached the views, rather than how many
/// layout passes were asked for. Main actor only, like the bodies; ``A2Render/timed(_:bodies:)`` copies it into the
/// scenario's counters after each update.
@MainActor
final class A2BodyCounter {
    private(set) var count = 0

    func increment() {
        count &+= 1
    }

    func reset() {
        count = 0
    }
}

/// A repeating main-thread timer, in the run loop's common modes so it keeps firing while a view scrolls. It stops
/// when the run ends.
enum A2Ticker {
    @MainActor
    static func start(_ context: ScenarioContext, interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: interval, repeats: true) { timer in
            guard !context.isFinished else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
}

/// ``A2Stage/render()``, timed into a scenario's counters, with the cell bodies run so far when it counts them.
enum A2Render {
    @MainActor
    static func timed(_ counters: A2Counters, bodies: A2BodyCounter? = nil) {
        let start = profharness_now_ns()
        A2Stage.shared.render()
        let ms = Double(profharness_now_ns() - start) / 1e6
        counters.add("renders", 1)
        counters.add("renderTotalMs", ms)
        counters.set("renderMaxMs", max(counters.value("renderMaxMs") ?? 0, ms))
        if let bodies { counters.set("cellBodies", Double(bodies.count)) }
    }
}

// MARK: - viewGraph

final class A2TickModel: ObservableObject {
    @Published var tick = 0
    @Published var scrollTarget = 0
}

struct A2ViewGraphView: View {
    @ObservedObject var model: A2TickModel
    let bodies: A2BodyCounter

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(0..<1000, id: \.self) { row in
                            A2TickRow(model: model, row: row, bodies: bodies).id(row)
                        }
                    }
                }
                .onChange(of: model.scrollTarget) { target in proxy.scrollTo(target, anchor: .top) }
            }
            .accessibilityIdentifier("viewGraph.rows")
            Divider()
            ScrollView([.horizontal, .vertical]) {
                // 10,000 cells, none of them lazy: hidden from accessibility, so a UI test's snapshot of the screen
                // doesn't walk them all on a busy main thread. The scroll view keeps its identifier.
                A2TickGrid(model: model, bodies: bodies)
                    .accessibilityHidden(true)
            }
            .accessibilityIdentifier("viewGraph.grid")
        }
    }
}

struct A2TickRow: View {
    @ObservedObject var model: A2TickModel
    let row: Int
    let bodies: A2BodyCounter

    var body: some View {
        bodies.increment()
        return Text("Row \(row): \((model.tick &+ row) % 100)")
            .font(.footnote)
            .frame(height: 24)
    }
}

struct A2TickGrid: View {
    @ObservedObject var model: A2TickModel
    let bodies: A2BodyCounter

    var body: some View {
        if #available(iOS 16, *) {
            Grid(horizontalSpacing: 1, verticalSpacing: 1) {
                ForEach(0..<100, id: \.self) { row in
                    GridRow {
                        ForEach(0..<100, id: \.self) { column in
                            A2TickCell(model: model, index: row * 100 + column, bodies: bodies)
                        }
                    }
                }
            }
        } else {
            VStack(spacing: 1) {
                ForEach(0..<100, id: \.self) { row in
                    HStack(spacing: 1) {
                        ForEach(0..<100, id: \.self) { column in
                            A2TickCell(model: model, index: row * 100 + column, bodies: bodies)
                        }
                    }
                }
            }
        }
    }
}

struct A2TickCell: View {
    @ObservedObject var model: A2TickModel
    let index: Int
    let bodies: A2BodyCounter

    var body: some View {
        bodies.increment()
        return Text("\((model.tick &+ index) % 10)")
            .font(.system(size: 8))
            .frame(width: 10, height: 10)
    }
}

// MARK: - observation

/// 2,000 views over the models, each reading one property of one model. Like viewGraph's grid, the stack is hidden from
/// accessibility (none of it is lazy); the scroll view keeps its identifier.
@available(iOS 17, *)
struct A2ObservedGrid: View {
    let models: [A2ObservedModel]
    let bodies: A2BodyCounter

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<ViewScenarios.observationViews, id: \.self) { index in
                    A2ObservedCell(model: models[index % models.count], property: (index / models.count) % 100, index: index, bodies: bodies)
                }
            }
            .accessibilityHidden(true)
        }
        .accessibilityIdentifier("observation.views")
    }
}

@available(iOS 17, *)
struct A2ObservedCell: View {
    let model: A2ObservedModel
    let property: Int
    let index: Int
    let bodies: A2BodyCounter

    var body: some View {
        bodies.increment()
        return Text("\(index): \(model.value(property))")
            .font(.system(size: 9))
            .frame(height: 11)
    }
}

/// The same 2,000 views through ObservableObject: each observes its whole model.
struct A2PublishedGrid: View {
    let models: [A2PublishedModel]
    let bodies: A2BodyCounter

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<ViewScenarios.observationViews, id: \.self) { index in
                    A2PublishedCell(model: models[index % models.count], property: (index / models.count) % 100, index: index, bodies: bodies)
                }
            }
            .accessibilityHidden(true)
        }
        .accessibilityIdentifier("observation.views")
    }
}

struct A2PublishedCell: View {
    @ObservedObject var model: A2PublishedModel
    let property: Int
    let index: Int
    let bodies: A2BodyCounter

    var body: some View {
        bodies.increment()
        return Text("\(index): \(model.value(property))")
            .font(.system(size: 9))
            .frame(height: 11)
    }
}
