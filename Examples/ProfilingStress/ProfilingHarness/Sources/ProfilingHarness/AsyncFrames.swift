//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import Darwin
    import Foundation

    // The engine counts the frame records it walked through a Swift async frame (`asyncFramesWalked`, W0b), but only
    // for the whole run: a sample carries no async flag. So the per-sample split (did samples inside async code reach
    // main as often as the others?) comes from the samples' symbols, after the run, for scenarios that ask for it
    // (``Scenario/collectsStacks``). The engine's count is the check on that estimate: when the two totals agree, the
    // symbols found the frames the tag marked.

    /// The distinct stacks of a run, each with its sample count, kept while samples arrive (no symbolication then).
    /// Past `limit` distinct stacks, a new stack's samples are only counted in ``samplesNotKept``.
    public struct StackCollector: Sendable {
        public static let defaultLimit = 50_000

        public struct Key: Hashable, Sendable {
            public var frames: [UInt]
            public var isTruncated: Bool
        }

        public let limit: Int
        public private(set) var counts: [Key: Int] = [:]
        public private(set) var samplesKept = 0
        public private(set) var samplesNotKept = 0

        public init(limit: Int = StackCollector.defaultLimit) {
            self.limit = limit
        }

        public mutating func add(_ sample: HarnessSample) {
            guard !sample.frames.isEmpty else { return }
            let key = Key(frames: sample.frames, isTruncated: sample.isTruncated)
            if let count = counts[key] {
                counts[key] = count + 1
            } else if counts.count < limit {
                counts[key] = 1
            } else {
                samplesNotKept += 1
                return
            }
            samplesKept += 1
        }
    }

    /// A run's distinct stacks, for a scenario's ``Scenario/assess`` and the async-frame analysis, with a resolver that
    /// looks each address up once. Not thread-safe; used after the run on one thread.
    public final class CollectedStacks {
        public struct Stack {
            /// Top of the stack first, as the engine wrote them.
            public let frames: [UInt]
            public let isTruncated: Bool
            /// Samples with exactly this stack.
            public let count: Int
        }

        public let stacks: [Stack]
        /// Samples whose stack was not kept, because the run had more distinct stacks than the collector's limit.
        public let samplesNotKept: Int
        private let resolver: SymbolResolver
        private var cache: [UInt: ResolvedSymbol?] = [:]
        private var asyncCache: [UInt: Bool] = [:]

        public init(_ collector: StackCollector, resolver: SymbolResolver) {
            self.stacks = collector.counts.map { Stack(frames: $0.key.frames, isTruncated: $0.key.isTruncated, count: $0.value) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.frames.lexicographicallyPrecedes($1.frames) }
            self.samplesNotKept = collector.samplesNotKept
            self.resolver = resolver
        }

        public var samplesKept: Int { stacks.reduce(0) { $0 + $1.count } }

        /// The symbol of frame `index`: frame 0 is the PC and is looked up as is; every other frame is a return
        /// address, looked up one byte back, at its call.
        public func symbol(_ stack: Stack, frame index: Int) -> ResolvedSymbol? {
            let address = index == 0 ? stack.frames[index] : stack.frames[index] &- 1
            return resolve(address)
        }

        public func resolve(_ address: UInt) -> ResolvedSymbol? {
            if let known = cache[address] { return known }
            let resolved = resolver.resolve(address)
            cache[address] = resolved
            return resolved
        }

        /// The stack-quality rule for a walk reaching main (``StackQualityAccumulator/reachesMain(deepest:aboveDeepest:twoAboveDeepest:)``);
        /// a truncated walk never does.
        public func reachesMain(_ stack: Stack) -> Bool {
            guard !stack.isTruncated, !stack.frames.isEmpty else { return false }
            let last = stack.frames.count - 1
            return StackQualityAccumulator.reachesMain(
                deepest: symbol(stack, frame: last), aboveDeepest: last > 0 ? symbol(stack, frame: last - 1) : nil,
                twoAboveDeepest: last > 1 ? symbol(stack, frame: last - 2) : nil)
        }

        /// The frames of `stack` whose function is a Swift async function, by symbol (``SwiftAsyncSymbols``). Only the
        /// frames whose own record the engine walked count: every frame but the deepest, the same frames whose saved
        /// frame pointer the engine checks for the tag.
        public func asyncFrameIndices(_ stack: Stack) -> [Int] {
            guard stack.frames.count > 1 else { return [] }
            return (0..<(stack.frames.count - 1)).filter { isAsync(stack, frame: $0) }
        }

        /// Whether frame `index`'s function is a Swift async function (``SwiftAsyncSymbols/isAsyncFunction(_:)``).
        public func isAsync(_ stack: Stack, frame index: Int) -> Bool {
            let address = index == 0 ? stack.frames[index] : stack.frames[index] &- 1
            if let known = asyncCache[address] { return known }
            let isAsync = SwiftAsyncSymbols.isAsyncFunction(resolve(address)?.symbol)
            asyncCache[address] = isAsync
            return isAsync
        }
    }

    /// Recognizes a Swift async function by its symbol, as `dladdr` returns it (mangled, no leading underscore).
    public enum SwiftAsyncSymbols {
        /// The rule, in words, for the report.
        public static let rule =
            "a frame is async when dladdr names a Swift symbol that is an async resume partial function (TQn_ or TYn_ suffix) or whose demangled signature says async after its parameters (outside every bracket, before the result's arrow and a closure's ' in '; a reabstraction thunk by the type it converts to), or one of the concurrency runtime's own async entry points (swift_task_switch, swift_task_future_wait, swift_taskGroup_wait_next_throwing, swift_asyncLet_wait, swift_continuation_await and the like, by their C name or their C++ Impl); the deepest frame is not counted, as the engine does not check its record"

        /// The concurrency runtime's entry points with the Swift async calling convention (`SWIFT_CC(swiftasync)` in
        /// the runtime's `Concurrency.h`). Their prologue sets the async tag like a Swift async function's, but their
        /// symbols are C names, or the C++ name of the `...Impl` function the exported one jumps to
        /// (`_ZL21swift_task_switchImplPN5swift12AsyncContext...`), so the Swift rule misses them. swift_task_switch is
        /// the one collected stacks show (actorHop and asyncStream on an iOS 17.5 simulator: with it, the symbols find
        /// every frame the engine counted); the rest share its convention.
        public static let runtimeAsyncEntryPoints: Set<String> = [
            "swift_task_switch", "swift_task_future_wait", "swift_task_future_wait_throwing", "swift_taskGroup_wait_next_throwing", "swift_taskGroup_waitAll",
            "swift_asyncLet_wait", "swift_asyncLet_wait_throwing", "swift_asyncLet_get", "swift_asyncLet_get_throwing", "swift_asyncLet_consume",
            "swift_asyncLet_consume_throwing", "swift_asyncLet_finish", "swift_continuation_await"
        ]

        /// Whether `symbol` names a Swift async function: one of the resume partial functions the compiler splits an async
        /// function into (`TQ<n>_`, `TY<n>_`), a function, closure, thunk or forwarder whose own signature is `async`, or
        /// one of the runtime's async entry points (``runtimeAsyncEntryPoints``). A sync function that only takes an
        /// async closure (`View.task`, `Task.init`) is not one, which is why this demangles instead of looking for `Ya`
        /// in the mangled name. Functions whose symbols are stripped (local symbols in a device's shared cache, where
        /// `dladdr` names a neighbouring export) are missed or misnamed, so the report sets the count beside the
        /// engine's and says when they disagree (``AsyncFramesReport/symbolSplitReliable``).
        public static func isAsyncFunction(_ symbol: String?) -> Bool {
            guard let symbol else { return false }
            guard symbol.hasPrefix("$s") else { return isRuntimeAsyncEntryPoint(symbol) }
            if hasResumeSuffix(symbol) { return true }
            guard let demangled = demangle(symbol) else { return false }
            return demangledSignatureIsAsync(demangled)
        }

        /// A C name in ``runtimeAsyncEntryPoints``, or an Itanium-mangled C++ function (`_Z<length><name>...` or
        /// `_ZL...`, internal linkage) whose name is one of them, or one of them followed by `Impl`.
        static func isRuntimeAsyncEntryPoint(_ symbol: String) -> Bool {
            if runtimeAsyncEntryPoints.contains(symbol) { return true }
            var rest = Substring(symbol)
            guard rest.hasPrefix("_Z") else { return false }
            rest = rest.dropFirst(2)
            if rest.hasPrefix("L") { rest = rest.dropFirst() }
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard let length = Int(digits), length > 0 else { return false }
            rest = rest.dropFirst(digits.count)
            guard rest.count >= length else { return false }
            var name = String(rest.prefix(length))
            if name.hasSuffix("Impl") { name.removeLast(4) }
            return runtimeAsyncEntryPoints.contains(name)
        }

        /// The demangled text's own signature says `async`. A closure's own type is the part before ` in ` (the rest is
        /// the function it is in); brackets hold parameter, generic and result types, and the result follows the arrow,
        /// so an `async` in either belongs to a closure passed in or returned. A reabstraction thunk's own type is the
        /// one it converts to, after ` to `, where the convention is spelled `@async`. An operator's name (`<`, `>>`,
        /// `..<`, before ` infix`, ` prefix` or ` postfix`) is no bracket.
        static func demangledSignatureIsAsync(_ demangled: String) -> Bool {
            if demangled.contains("resume partial function for ") { return true }
            var text = Substring(demangled)
            for prefix in ["partial apply forwarder for ", "merged ", "specialized "] where text.hasPrefix(prefix) {
                text = text.dropFirst(prefix.count)
            }
            let isThunk = text.hasPrefix("reabstraction thunk")
            var outside = ""
            var depth = 0
            var previous: Character = " "
            for character in withoutOperatorNames(text) {
                switch character {
                case "(", "<", "[":
                    depth += 1
                case ")", "]":
                    depth = max(0, depth - 1)
                case ">" where previous != "-":
                    depth = max(0, depth - 1)
                default:
                    if depth == 0 { outside.append(character) }
                }
                previous = character
            }
            if isThunk {
                guard let range = outside.range(of: " to ", options: .backwards) else { return false }
                outside = String(outside[range.upperBound...])
            } else if text.hasPrefix("closure #") || text.hasPrefix("implicit closure #"), let range = outside.range(of: " in ") {
                outside = String(outside[..<range.lowerBound])
            }
            // The own `async` follows the parameter list, before the result's arrow; one after it is a returned closure's.
            if let arrow = outside.range(of: "->") { outside = String(outside[..<arrow.lowerBound]) }
            return outside.contains(" async") || outside.contains("@async")
        }

        /// `text` with every operator name (the operator characters just before ` infix`, ` prefix` or ` postfix`)
        /// replaced by `op`, so its `<` and `>` don't count as brackets.
        static func withoutOperatorNames(_ text: Substring) -> [Character] {
            let operatorCharacters = Set("/=-+!*%<>&|^~?.")
            var characters = Array(text)
            for fixity in [" infix", " prefix", " postfix"].map(Array.init) {
                var end = characters.count - fixity.count
                while end >= 0 {
                    defer { end -= 1 }
                    guard Array(characters[end..<(end + fixity.count)]) == fixity else { continue }
                    var start = end
                    while start > 0 && operatorCharacters.contains(characters[start - 1]) { start -= 1 }
                    if start < end {
                        characters.replaceSubrange(start..<end, with: Array("op"))
                        end = start
                    }
                }
            }
            return characters
        }

        /// `TQ<digits>_` or `TY<digits>_` at the end: an await or suspend resume partial function.
        static func hasResumeSuffix(_ symbol: String) -> Bool {
            let bytes = Array(symbol.utf8)
            guard bytes.count >= 4, bytes[bytes.count - 1] == UInt8(ascii: "_") else { return false }
            var index = bytes.count - 2
            while index > 0 && bytes[index] >= UInt8(ascii: "0") && bytes[index] <= UInt8(ascii: "9") { index -= 1 }
            guard index >= 1 else { return false }
            return bytes[index - 1] == UInt8(ascii: "T") && (bytes[index] == UInt8(ascii: "Q") || bytes[index] == UInt8(ascii: "Y"))
        }

        /// `swift_demangle(mangledName, length, outputBuffer, outputBufferSize, flags)`.
        private typealias DemangleFunction =
            @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?

        /// The Swift runtime's own demangler, `swift_demangle`, exported by libswiftCore.
        private static let demangleFunction: DemangleFunction? = {
            guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }  // RTLD_DEFAULT
            return unsafeBitCast(address, to: DemangleFunction.self)
        }()

        /// `symbol` demangled, or nil when the runtime's demangler is missing or doesn't know it.
        public static func demangle(_ symbol: String) -> String? {
            guard let demangleFunction else { return nil }
            return symbol.withCString { pointer -> String? in
                guard let result = demangleFunction(pointer, strlen(pointer), nil, nil, 0) else { return nil }
                defer { free(result) }
                return String(cString: result)
            }
        }
    }

    /// The async-frame numbers of a run (``AsyncFramesReport``).
    public enum AsyncFrameAnalysis {
        /// The symbols' count may differ from the engine's (scaled to the classified samples) by this share of it, or
        /// ``agreementSlackFrames`` if more, before the split is marked unreliable: past that, the symbol rule misses (or
        /// invents) enough of the frames the tag marked that the async and other samples are not told apart. The two
        /// count the same frames of the same samples, so they differ only where the rule is wrong (a stripped or
        /// unknown runtime symbol), not by sampling noise; 20% leaves room for a few such frames in a mostly-async run.
        public static let agreementTolerance = 0.2
        public static let agreementSlackFrames = 2.0

        /// Whether `bySymbol` agrees with the engine's `walked` within the tolerance, the engine's count scaled down by
        /// the share of samples classified. Nil without the engine's count.
        public static func symbolSplitReliable(bySymbol: Int, walked: UInt64?, classified: Int, notClassified: Int) -> Bool? {
            guard let walked else { return nil }
            let total = classified + notClassified
            let expected = total > 0 ? Double(walked) * Double(classified) / Double(total) : Double(walked)
            return abs(Double(bySymbol) - expected) <= max(agreementSlackFrames, agreementTolerance * expected)
        }

        public static func report(_ stacks: CollectedStacks, asyncFramesWalked: UInt64?, samplesWritten: UInt64?) -> AsyncFramesReport {
            var symbolFrames = 0
            var asyncSamples = 0
            var asyncReaching = 0
            var syncSamples = 0
            var syncReaching = 0
            var terminalImages: [String: Int] = [:]
            var asyncSymbols: [String: Int] = [:]
            for stack in stacks.stacks {
                let indices = stacks.asyncFrameIndices(stack)
                let reaches = stacks.reachesMain(stack)
                symbolFrames += indices.count * stack.count
                if indices.isEmpty {
                    syncSamples += stack.count
                    if reaches { syncReaching += stack.count }
                    continue
                }
                asyncSamples += stack.count
                if reaches {
                    asyncReaching += stack.count
                } else if stack.isTruncated {
                    terminalImages["(truncated)", default: 0] += stack.count
                } else {
                    terminalImages[stacks.symbol(stack, frame: stack.frames.count - 1)?.image ?? "(unresolved)", default: 0] += stack.count
                }
                // The topmost async frame: the function the time is attributed to.
                if let top = indices.first {
                    asyncSymbols[StackQualityAccumulator.name(stacks.symbol(stack, frame: top)), default: 0] += stack.count
                }
            }
            let classified = asyncSamples + syncSamples
            func share(_ part: Int, _ whole: Int) -> Double? { whole > 0 ? Double(part) / Double(whole) : nil }
            let top = asyncSymbols.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(10)
            return AsyncFramesReport(
                samplesClassified: classified,
                samplesNotClassified: stacks.samplesNotKept,
                distinctStacks: stacks.stacks.count,
                asyncFramesWalked: asyncFramesWalked,
                asyncFramesPerSample: asyncFramesWalked.flatMap { walked in samplesWritten.flatMap { $0 > 0 ? Double(walked) / Double($0) : nil } },
                asyncFramesBySymbol: symbolFrames,
                symbolSplitReliable: symbolSplitReliable(bySymbol: symbolFrames, walked: asyncFramesWalked, classified: classified, notClassified: stacks.samplesNotKept),
                asyncSamples: asyncSamples,
                asyncSampleShare: share(asyncSamples, classified),
                asyncReachesMain: asyncReaching,
                asyncReachesMainShare: share(asyncReaching, asyncSamples),
                syncSamples: syncSamples,
                syncReachesMain: syncReaching,
                syncReachesMainShare: share(syncReaching, syncSamples),
                asyncTerminalImages: terminalImages,
                topAsyncSymbols: Dictionary(uniqueKeysWithValues: top.map { ($0.key, $0.value) }),
                rule: SwiftAsyncSymbols.rule)
        }
    }
#endif
