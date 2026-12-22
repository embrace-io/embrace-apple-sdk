//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness
import ProfilingHarnessC
import SwiftUI
import UIKit

/// What real SwiftUI apps do, scripted: a feed loaded by a `.task` that fetches and decodes, a `List` whose rows load
/// their thumbnails in `.task` the way `AsyncImage` does, navigation pushes whose detail view loads in its own `.task`,
/// and a `Task {}` per tap. Its share of main-thread time in async code is the number Q2 is decided on.
///
/// The script (a 20 Hz main-thread timer) scrolls, taps, pushes and pops and loads more pages by itself, so the
/// scenario runs in a test runner too; in the app, A2UITests adds real swipes and taps on top.
enum RealisticScenario {
    static var realistic: Scenario {
        let counters = A2Counters()
        return Scenario(
            name: "realistic",
            summary: "A feed app, scripted: .task fetch and decode, List rows loading thumbnails in .task, navigation pushes, a Task {} per tap.",
            collectsStacks: true,
            assess: { assessment in [A2Checks.asyncTagPresent(assessment, evidence: .informational), scriptRan(counters), A2Checks.asyncSplit(assessment)] },
            run: { context in
                MainActor.assumeIsolated { start(context, counters: counters) }
            })
    }

    @MainActor
    static func start(_ context: ScenarioContext, counters: A2Counters) {
        let model = A2FeedModel(counters: counters, context: context)
        A2Stage.shared.present(A2FeedView(model: model), for: context)
        // @Sendable, so the closure isn't main-actor isolated: the runner calls teardowns off the main thread.
        context.addTeardown { @Sendable in
            for key in ["pagesLoaded", "itemsDecoded", "taps", "likes", "pushes", "detailsLoaded", "thumbnails", "renders"] {
                context.setDetail(key, String(Int(counters.value(key) ?? 0)))
            }
            Task { @MainActor in A2Stage.shared.dismiss() }
        }
        A2Ticker.start(context, interval: 0.05) {
            model.step()
            A2Render.timed(counters)
        }
    }

    static func scriptRan(_ counters: A2Counters) -> ScenarioCheck {
        let pages = Int(counters.value("pagesLoaded") ?? 0)
        let taps = Int(counters.value("taps") ?? 0)
        let pushes = Int(counters.value("pushes") ?? 0)
        return ScenarioCheck(
            name: "scriptRan", status: pages > 0 && taps > 0 && pushes > 0 ? .pass : .fail,
            detail:
                "\(pages) pages loaded (\(Int(counters.value("itemsDecoded") ?? 0)) items decoded), \(taps) taps (\(Int(counters.value("likes") ?? 0)) likes back), \(pushes) pushes (\(Int(counters.value("detailsLoaded") ?? 0)) details loaded), \(Int(counters.value("thumbnails") ?? 0)) thumbnails"
        )
    }
}

// MARK: - Model

struct A2FeedItem: Codable, Identifiable, Hashable, Sendable {
    struct Author: Codable, Hashable, Sendable {
        var name: String
        var handle: String
    }

    var id: Int
    var title: String
    var body: String
    var likes: Int
    var tags: [String]
    var author: Author
    var postedAt: Date
}

struct A2FeedDetail: Codable, Sendable {
    var id: Int
    var paragraphs: [String]
    var related: [Int]
}

/// The "server": JSON built off the main thread after a simulated network wait.
enum A2Backend {
    static func feedPage(_ page: Int, count: Int) async throws -> Data {
        try await Task.sleep(nanoseconds: 40_000_000)
        let items = (0..<count).map { offset -> A2FeedItem in
            let id = page * count + offset
            return A2FeedItem(
                id: id, title: "Post \(id)", body: String(repeating: "Something happened at the place \(id). ", count: 1 + id % 4), likes: id * 7 % 1000,
                tags: ["tag\(id % 5)", "tag\(id % 7)", "tag\(id % 11)"], author: .init(name: "Author \(id % 30)", handle: "@author\(id % 30)"),
                postedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(id) * 60))
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(items)
    }

    static func detail(_ id: Int) async throws -> Data {
        try await Task.sleep(nanoseconds: 60_000_000)
        let detail = A2FeedDetail(id: id, paragraphs: (0..<20).map { "Paragraph \($0) of post \(id), with enough words to wrap." }, related: (1...10).map { id + $0 })
        return try JSONEncoder().encode(detail)
    }

    static func like(_ id: Int) async throws -> Int {
        try await Task.sleep(nanoseconds: 20_000_000)
        return id * 7 % 1000 + 1
    }
}

/// A thumbnail: an immutable `CGImage`, safe to hand across threads.
struct A2Thumbnail: @unchecked Sendable {
    let image: CGImage
}

/// Draws and caches the rows' thumbnails off the main thread, as an image loader would decode them.
actor A2ThumbnailLoader {
    static let shared = A2ThumbnailLoader()
    private var cache: [Int: A2Thumbnail] = [:]

    func thumbnail(for id: Int) -> A2Thumbnail? {
        if let cached = cache[id] { return cached }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 44, height: 44))
        let image = renderer.image { context in
            UIColor(hue: CGFloat(id % 36) / 36, saturation: 0.6, brightness: 0.9, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 44, height: 44))
            UIColor.white.setFill()
            for index in 0..<12 {
                context.fill(CGRect(x: CGFloat((id * 13 + index * 7) % 40), y: CGFloat((id * 5 + index * 11) % 40), width: 4, height: 4))
            }
        }
        guard let cgImage = image.cgImage else { return nil }
        if cache.count > 300 { cache.removeAll() }
        let thumbnail = A2Thumbnail(image: cgImage)
        cache[id] = thumbnail
        return thumbnail
    }
}

/// The feed's view model: main-actor state, async loads that decode on the main actor (as many apps do), and a
/// `Task {}` per tap.
@MainActor
final class A2FeedModel: ObservableObject {
    static let pageSize = 40

    @Published private(set) var items: [A2FeedItem] = []
    @Published private(set) var liked: Set<Int> = []
    @Published var detailItem: A2FeedItem?
    @Published var scrollTarget: Int?

    let counters: A2Counters
    /// The run's seeded generator (`-ProfSeed`), so a run's script repeats with its seed.
    private let context: ScenarioContext
    private var tick = 0
    private var nextPage = 1
    private var pushedAtTick = 0

    init(counters: A2Counters, context: ScenarioContext) {
        self.counters = counters
        self.context = context
    }

    /// A random item, from the run's generator.
    private func randomItem() -> A2FeedItem {
        items[Int(context.random(in: 0...UInt64(items.count - 1)))]
    }

    /// The first page, from the list's `.task`.
    func loadFirstPage() async {
        await a2RealisticLoadPage(0, into: self)
    }

    func append(_ page: Int, _ decoded: [A2FeedItem]) {
        items = page == 0 ? decoded : Array((items + decoded).suffix(400))
        counters.add("pagesLoaded", 1)
        counters.add("itemsDecoded", Double(decoded.count))
    }

    /// A tap on a row's button: a task per tap, as a SwiftUI button action starts one.
    func tap(_ item: A2FeedItem) {
        counters.add("taps", 1)
        Task { await a2RealisticLike(item, in: self) }
    }

    func markLiked(_ id: Int) {
        liked.insert(id)
        if liked.count > 200 { liked.removeAll() }
        counters.add("likes", 1)
    }

    /// One step of the script, 20 times a second.
    func step() {
        tick += 1
        guard !items.isEmpty else { return }
        if tick % 6 == 0 { scrollTarget = randomItem().id }
        if tick % 4 == 0 { tap(randomItem()) }
        if detailItem == nil && tick % 30 == 0 {
            detailItem = randomItem()
            pushedAtTick = tick
            counters.add("pushes", 1)
        } else if detailItem != nil && tick - pushedAtTick >= 14 {
            detailItem = nil
        }
        if tick % 40 == 0 {
            let page = nextPage
            nextPage += 1
            Task { await a2RealisticLoadPage(page, into: self) }
        }
    }
}

/// Fetches a page, then decodes it on the main actor.
@MainActor @inline(never)
func a2RealisticLoadPage(_ page: Int, into model: A2FeedModel) async {
    guard let data = try? await A2Backend.feedPage(page, count: A2FeedModel.pageSize) else { return }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let decoded = try? decoder.decode([A2FeedItem].self, from: data) else { return }
    model.append(page, decoded)
}

/// What a tap's task does: a request, then main-actor state and a little formatting.
@MainActor @inline(never)
func a2RealisticLike(_ item: A2FeedItem, in model: A2FeedModel) async {
    guard let likes = try? await A2Backend.like(item.id) else { return }
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    _ = formatter.string(from: NSNumber(value: likes))
    model.markLiked(item.id)
}

// MARK: - Views

struct A2FeedView: View {
    @ObservedObject var model: A2FeedModel

    var body: some View {
        NavigationView {
            ScrollViewReader { proxy in
                List(model.items) { item in
                    A2FeedRow(item: item, liked: model.liked.contains(item.id), counters: model.counters) { model.tap(item) }
                        .id(item.id)
                }
                .listStyle(.plain)
                .accessibilityIdentifier("realistic.list")
                .onChange(of: model.scrollTarget) { target in
                    if let target { proxy.scrollTo(target, anchor: .top) }
                }
            }
            .background(
                NavigationLink(
                    isActive: Binding(get: { model.detailItem != nil }, set: { if !$0 { model.detailItem = nil } }),
                    destination: { A2FeedDetailView(item: model.detailItem, counters: model.counters) },
                    label: { EmptyView() })
            )
            .navigationTitle("Feed")
            .task { await model.loadFirstPage() }
        }
        .navigationViewStyle(.stack)
    }
}

struct A2FeedRow: View {
    let item: A2FeedItem
    let liked: Bool
    let counters: A2Counters
    let onTap: () -> Void
    @State private var thumbnail: A2Thumbnail?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let thumbnail {
                    Image(decorative: thumbnail.image, scale: 1)
                } else {
                    Color.gray.opacity(0.3)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.headline)
                Text(item.author.handle).font(.caption).foregroundColor(.secondary)
                Text(item.body).font(.footnote).lineLimit(2)
            }
            Spacer()
            Button(liked ? "Liked" : "Like", action: onTap)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("realistic.like")
        }
        .task(id: item.id) {
            thumbnail = await A2ThumbnailLoader.shared.thumbnail(for: item.id)
            counters.add("thumbnails", 1)
        }
    }
}

struct A2FeedDetailView: View {
    let item: A2FeedItem?
    let counters: A2Counters
    @State private var detail: A2FeedDetail?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(item?.title ?? "").font(.title2)
                if let detail {
                    ForEach(Array(detail.paragraphs.enumerated()), id: \.offset) { _, paragraph in Text(paragraph) }
                    Text("Related: \(detail.related.map(String.init).joined(separator: ", "))").font(.caption)
                } else {
                    ProgressView()
                }
            }
            .padding()
        }
        .task {
            guard let item else { return }
            detail = await a2RealisticLoadDetail(item.id)
            if detail != nil { counters.add("detailsLoaded", 1) }
        }
    }
}

/// A detail view's load: a request, decoded on the main actor.
@MainActor @inline(never)
func a2RealisticLoadDetail(_ id: Int) async -> A2FeedDetail? {
    guard let data = try? await A2Backend.detail(id) else { return nil }
    return try? JSONDecoder().decode(A2FeedDetail.self, from: data)
}
