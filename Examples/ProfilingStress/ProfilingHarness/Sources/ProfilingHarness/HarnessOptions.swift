//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import Foundation

    /// Where a run's samples live: the `-ProfStorage` launch argument.
    public enum StorageKind: String, Codable, CaseIterable, Sendable, SchemaEnum {
        case memory
        case file
    }

    /// How `crashMidSession` kills the process: the `-ProfCrashKind` launch argument.
    public enum CrashKind: String, Codable, CaseIterable, Sendable, SchemaEnum {
        case sigkill
        case abort
    }

    /// How the engine's worker thread is scheduled: the `-ProfWorkerPolicy` launch argument, passed to the engine as
    /// `ProfilingConfiguration.workerPolicy`, to compare policies. Without one, a run leaves the choice to the engine,
    /// whose default is `realtime` (the engine's DECISIONS.md SA-17); `interactive` is no longer the default.
    public enum WorkerPolicy: String, Codable, CaseIterable, Sendable, SchemaEnum {
        /// A time-constraint (realtime) policy on the worker's Mach thread, the engine's default.
        case realtime
        /// `QOS_CLASS_USER_INTERACTIVE`, the main thread's QoS: the engine's kill switch for realtime.
        case interactive
    }

    /// Whether the runner starts the engine: the `-ProfEngine` launch argument. `off` runs a `.runner` scenario exactly as
    /// usual (the watchdog, the scenario, its checks) but never starts the engine, so the run is the baseline an
    /// engine-on run is compared with (A3's engine cost).
    public enum EngineMode: String, Codable, CaseIterable, Sendable, SchemaEnum {
        case on
        case off
    }

    /// The fields of `-ProfConfig <json>`: any `ProfilingConfiguration` field, by its Swift name.
    public struct ConfigurationOverrides: Codable, Equatable, Sendable {
        /// The keys `-ProfConfig` accepts; any other is an error, not silently ignored.
        public static let keys: Set<String> = ["samplingIntervalMs", "minSamplingIntervalMs", "maxFramesPerSample", "bufferCapacityBytes", "workerPolicy"]

        public var samplingIntervalMs: UInt32?
        public var minSamplingIntervalMs: UInt32?
        public var maxFramesPerSample: UInt32?
        public var bufferCapacityBytes: UInt32?
        /// `ProfilingConfiguration.workerPolicy` (``WorkerPolicy``); nil leaves it to the engine (realtime).
        public var workerPolicy: WorkerPolicy?

        public init(
            samplingIntervalMs: UInt32? = nil, minSamplingIntervalMs: UInt32? = nil, maxFramesPerSample: UInt32? = nil, bufferCapacityBytes: UInt32? = nil,
            workerPolicy: WorkerPolicy? = nil
        ) {
            self.samplingIntervalMs = samplingIntervalMs
            self.minSamplingIntervalMs = minSamplingIntervalMs
            self.maxFramesPerSample = maxFramesPerSample
            self.bufferCapacityBytes = bufferCapacityBytes
            self.workerPolicy = workerPolicy
        }
    }

    /// One field of the app contract, and the names it goes by in each place an app can pass it.
    public enum HarnessOptionKey: String, CaseIterable, Sendable {
        case scenario = "Scenario"
        case duration = "Duration"
        case intervalMs = "IntervalMs"
        case storage = "Storage"
        case config = "Config"
        case exitWhenDone = "ExitWhenDone"
        case crashKind = "CrashKind"
        case reportDirectory = "ReportDir"
        case seed = "Seed"
        case workerPolicy = "WorkerPolicy"
        case engine = "Engine"
        case scenarioOptions = "ScenarioOptions"

        /// The launch argument: `-ProfIntervalMs`.
        public var argument: String { "-Prof" + rawValue }

        /// The key in an App Group's shared `UserDefaults`: `ProfIntervalMs`.
        public var defaultsKey: String { "Prof" + rawValue }

        /// The environment variable: `PROF_INTERVAL_MS`. `run.sh` passes it to `simctl` as
        /// `SIMCTL_CHILD_PROF_INTERVAL_MS`.
        public var environmentVariable: String {
            var out = "PROF_"
            for (index, character) in rawValue.enumerated() {
                if character.isUppercase && index > 0 { out.append("_") }
                out.append(contentsOf: character.uppercased())
            }
            return out
        }

        /// The key in `profharness_run`'s JSON: `intervalMs`.
        public var jsonKey: String { rawValue.prefix(1).lowercased() + rawValue.dropFirst() }
    }

    /// A launch argument, environment variable or JSON field the harness could not use.
    public enum HarnessOptionsError: Error, Equatable, CustomStringConvertible {
        case invalidValue(key: String, value: String, expected: String)
        case invalidJSON(String)
        /// A `-Prof` launch argument with no value after it.
        case missingValue(key: String)
        /// A `-Prof` launch argument, or a `-ProfConfig` field, the harness does not know.
        case unknownKey(key: String, known: String)

        public var description: String {
            switch self {
            case let .invalidValue(key, value, expected):
                return "\(key): '\(value)' is not \(expected)"
            case let .invalidJSON(reason):
                return "invalid JSON: \(reason)"
            case let .missingValue(key):
                return "\(key) has no value"
            case let .unknownKey(key, known):
                return "unknown \(key); known: \(known)"
            }
        }
    }

    /// What a run is asked to do: the app contract's launch arguments, parsed.
    public struct HarnessOptions: Equatable, Sendable {
        /// The scenario to run. Nil means the app shows its menu for manual use.
        public var scenario: String?
        /// How long the scenario runs, in seconds.
        public var durationSeconds: Double
        /// `-ProfIntervalMs`: the sampling interval, overriding `-ProfConfig`'s.
        public var samplingIntervalMs: UInt32?
        public var storage: StorageKind
        public var configOverrides: ConfigurationOverrides
        /// Exit when the report is written: 0 when every criterion passed, 1 otherwise.
        public var exitWhenDone: Bool
        public var crashKind: CrashKind
        /// Overrides the writable root that `profiling-reports/` and `profiling-sessions/` go under (tests, macOS
        /// tools, run.sh's per-run directories). A relative path is under the default root.
        public var reportDirectory: String?
        /// Seeds the scenarios' random choices (crashMidSession's moment, lifecycle's call order). Nil
        /// picks one at random; the report records the seed used.
        public var seed: UInt64?
        /// Where the scenario name came from: `arguments`, `environment`, `appGroup`, `json` or `api`.
        public var source: String
        /// `-ProfWorkerPolicy`: the engine worker's scheduling, overriding `-ProfConfig`'s `workerPolicy`.
        public var workerPolicy: WorkerPolicy?
        /// `-ProfEngine`: `off` keeps the runner from starting the engine (``EngineMode``).
        public var engine: EngineMode
        /// `-ProfScenarioOptions <json>`: the scenario's own options (an A3 frame loop's load and rate, say), each value
        /// as text. The scenario names the keys it takes (``Scenario/optionKeys``); any other fails the run.
        public var scenarioOptions: [String: String]

        public static let defaultDurationSeconds: Double = 10

        /// The worker policy the run asks for: `-ProfWorkerPolicy`, then `-ProfConfig`'s. Nil asks for none, so the
        /// engine runs its own default, realtime.
        public var resolvedWorkerPolicy: WorkerPolicy? { workerPolicy ?? configOverrides.workerPolicy }

        public init(
            scenario: String? = nil, durationSeconds: Double = HarnessOptions.defaultDurationSeconds, samplingIntervalMs: UInt32? = nil,
            storage: StorageKind = .memory, configOverrides: ConfigurationOverrides = ConfigurationOverrides(), exitWhenDone: Bool = false,
            crashKind: CrashKind = .sigkill, reportDirectory: String? = nil, seed: UInt64? = nil, source: String = "api", workerPolicy: WorkerPolicy? = nil,
            engine: EngineMode = .on, scenarioOptions: [String: String] = [:]
        ) {
            self.scenario = scenario
            self.durationSeconds = durationSeconds
            self.samplingIntervalMs = samplingIntervalMs
            self.storage = storage
            self.configOverrides = configOverrides
            self.exitWhenDone = exitWhenDone
            self.crashKind = crashKind
            self.reportDirectory = reportDirectory
            self.seed = seed
            self.source = source
            self.workerPolicy = workerPolicy
            self.engine = engine
            self.scenarioOptions = scenarioOptions
        }

        /// The engine configuration: the engine's defaults, then `-ProfConfig`, then `-ProfIntervalMs` and
        /// `-ProfWorkerPolicy`. No worker policy leaves `workerPolicy` nil, the engine's default (realtime).
        public func configuration() throws -> ProfilingConfiguration {
            let interval = samplingIntervalMs ?? configOverrides.samplingIntervalMs ?? ProfilingConfiguration.default.samplingIntervalMs
            return try ProfilingConfiguration(
                samplingIntervalMs: interval,
                minSamplingIntervalMs: configOverrides.minSamplingIntervalMs,
                maxFramesPerSample: configOverrides.maxFramesPerSample ?? ProfilingConfiguration.default.maxFramesPerSample,
                bufferCapacityBytes: configOverrides.bufferCapacityBytes ?? ProfilingConfiguration.default.bufferCapacityBytes,
                workerPolicy: resolvedWorkerPolicy?.engineValue)
        }

        // MARK: Parsing

        /// Reads the contract from launch arguments (`-ProfScenario marker`), then `PROF_`-prefixed environment
        /// variables, then `defaults` (an App Group's shared `UserDefaults`, for app extensions, which get no
        /// launch arguments). The first place that has a field wins.
        ///
        /// A `-Prof` argument with no value after it (at the end, or followed by another `-Prof` argument) and an
        /// unknown `-Prof` argument are errors, as are an unknown `-ProfConfig` field and any value of the wrong
        /// type.
        public static func parse(arguments: [String], environment: [String: String], defaults: UserDefaults? = nil) throws -> HarnessOptions {
            var argumentValues: [String: String] = [:]
            var index = 0
            while index < arguments.count {
                let argument = arguments[index]
                guard argument.hasPrefix("-Prof") else {
                    index += 1
                    continue
                }
                guard let key = HarnessOptionKey.allCases.first(where: { $0.argument == argument }) else {
                    throw HarnessOptionsError.unknownKey(key: argument, known: HarnessOptionKey.allCases.map(\.argument).joined(separator: ", "))
                }
                guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-Prof") else {
                    throw HarnessOptionsError.missingValue(key: argument)
                }
                argumentValues[key.rawValue] = arguments[index + 1]
                index += 2
            }

            func lookup(_ key: HarnessOptionKey) -> (value: String, source: String)? {
                if let value = argumentValues[key.rawValue] { return (value, "arguments") }
                if let value = environment[key.environmentVariable] { return (value, "environment") }
                if let defaults, let object = defaults.object(forKey: key.defaultsKey) {
                    if let string = object as? String { return (string, "appGroup") }
                    if let number = object as? NSNumber {
                        // A Bool stored with set(_:forKey:) comes back as an NSNumber; keep it a word.
                        if CFGetTypeID(number) == CFBooleanGetTypeID() { return (number.boolValue ? "YES" : "NO", "appGroup") }
                        return (number.stringValue, "appGroup")
                    }
                    if let data = object as? Data, let string = String(data: data, encoding: .utf8) { return (string, "appGroup") }
                }
                return nil
            }

            var options = HarnessOptions(source: "none")
            if let found = lookup(.scenario) {
                options.scenario = found.value.isEmpty ? nil : found.value
                options.source = found.source
            }
            if let found = lookup(.duration) { options.durationSeconds = try parseDuration(found.value, key: HarnessOptionKey.duration.argument) }
            if let found = lookup(.intervalMs) { options.samplingIntervalMs = try parseUInt32(found.value, key: HarnessOptionKey.intervalMs.argument) }
            if let found = lookup(.storage) { options.storage = try parseEnum(found.value, key: HarnessOptionKey.storage.argument) }
            if let found = lookup(.config) { options.configOverrides = try parseConfig(found.value, key: HarnessOptionKey.config.argument) }
            if let found = lookup(.exitWhenDone) { options.exitWhenDone = try parseBool(found.value, key: HarnessOptionKey.exitWhenDone.argument) }
            if let found = lookup(.crashKind) { options.crashKind = try parseEnum(found.value, key: HarnessOptionKey.crashKind.argument) }
            if let found = lookup(.reportDirectory) { options.reportDirectory = found.value.isEmpty ? nil : found.value }
            if let found = lookup(.seed) { options.seed = try parseUInt64(found.value, key: HarnessOptionKey.seed.argument) }
            if let found = lookup(.workerPolicy) { options.workerPolicy = try parseEnum(found.value, key: HarnessOptionKey.workerPolicy.argument) }
            if let found = lookup(.engine) { options.engine = try parseEnum(found.value, key: HarnessOptionKey.engine.argument) }
            if let found = lookup(.scenarioOptions) {
                options.scenarioOptions = try parseScenarioOptions(found.value, key: HarnessOptionKey.scenarioOptions.argument)
            }
            return options
        }

        /// Whether any source asks to exit when done, read leniently for when parsing failed: the key is present
        /// in the launch arguments, the environment or `defaults` with any value but a clear "no" (a trailing
        /// `-ProfExitWhenDone` included). A run asked to exit must not hang on bad options.
        public static func exitWhenDoneRequested(arguments: [String], environment: [String: String], defaults: UserDefaults? = nil) -> Bool {
            let key = HarnessOptionKey.exitWhenDone
            func asks(_ value: String?) -> Bool {
                guard let value else { return true }
                return (try? parseBool(value, key: key.argument)) ?? true
            }
            if let index = arguments.firstIndex(of: key.argument) {
                return asks(index + 1 < arguments.count ? arguments[index + 1] : nil)
            }
            if let value = environment[key.environmentVariable] { return asks(value) }
            if let defaults, let object = defaults.object(forKey: key.defaultsKey) {
                if let number = object as? NSNumber { return number.boolValue }
                return asks(object as? String)
            }
            return false
        }

        /// What `profharness_run`'s JSON says about the app, beyond the run's own options.
        public struct AppFields: Equatable, Sendable {
            public var appName: String?
            public var architecture: String?
            public var runtimeVersions: [String: String] = [:]
            public var sdkVersions: [String: String] = [:]
            public var engineCommit: String?
        }

        /// Parses `profharness_run`'s JSON: the launch arguments' fields under their `jsonKey`, plus the app's.
        public static func parse(json: String) throws -> (options: HarnessOptions, app: AppFields) {
            guard let data = json.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data),
                let fields = object as? [String: Any]
            else {
                throw HarnessOptionsError.invalidJSON("expected a JSON object")
            }

            func string(_ name: String) throws -> String? {
                guard let value = fields[name], !(value is NSNull) else { return nil }
                if let string = value as? String { return string }
                if let number = value as? NSNumber {
                    if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "YES" : "NO" }
                    return number.stringValue
                }
                throw HarnessOptionsError.invalidValue(key: name, value: "\(value)", expected: "a string, number or boolean")
            }

            func stringMap(_ name: String) throws -> [String: String] {
                guard let value = fields[name], !(value is NSNull) else { return [:] }
                guard let map = value as? [String: Any] else {
                    throw HarnessOptionsError.invalidValue(key: name, value: "\(value)", expected: "an object of strings")
                }
                var out: [String: String] = [:]
                for (key, entry) in map {
                    guard let text = entry as? String else {
                        throw HarnessOptionsError.invalidValue(key: "\(name).\(key)", value: "\(entry)", expected: "a string")
                    }
                    out[key] = text
                }
                return out
            }

            var options = HarnessOptions(source: "json")
            options.scenario = try string(HarnessOptionKey.scenario.jsonKey).flatMap { $0.isEmpty ? nil : $0 }
            if let value = try string(HarnessOptionKey.duration.jsonKey) { options.durationSeconds = try parseDuration(value, key: HarnessOptionKey.duration.jsonKey) }
            if let value = try string(HarnessOptionKey.intervalMs.jsonKey) { options.samplingIntervalMs = try parseUInt32(value, key: HarnessOptionKey.intervalMs.jsonKey) }
            if let value = try string(HarnessOptionKey.storage.jsonKey) { options.storage = try parseEnum(value, key: HarnessOptionKey.storage.jsonKey) }
            if let value = fields[HarnessOptionKey.config.jsonKey], !(value is NSNull) {
                // Either a nested object or a string holding one, as on the command line.
                if let text = value as? String {
                    options.configOverrides = try parseConfig(text, key: HarnessOptionKey.config.jsonKey)
                } else if JSONSerialization.isValidJSONObject(value), let nested = try? JSONSerialization.data(withJSONObject: value) {
                    options.configOverrides = try parseConfig(String(decoding: nested, as: UTF8.self), key: HarnessOptionKey.config.jsonKey)
                } else {
                    throw HarnessOptionsError.invalidValue(key: HarnessOptionKey.config.jsonKey, value: "\(value)", expected: "a configuration object")
                }
            }
            if let value = try string(HarnessOptionKey.exitWhenDone.jsonKey) { options.exitWhenDone = try parseBool(value, key: HarnessOptionKey.exitWhenDone.jsonKey) }
            if let value = try string(HarnessOptionKey.crashKind.jsonKey) { options.crashKind = try parseEnum(value, key: HarnessOptionKey.crashKind.jsonKey) }
            options.reportDirectory = try string("reportDir")
            if let value = try string(HarnessOptionKey.seed.jsonKey) { options.seed = try parseUInt64(value, key: HarnessOptionKey.seed.jsonKey) }
            if let value = try string(HarnessOptionKey.workerPolicy.jsonKey) {
                options.workerPolicy = try parseEnum(value, key: HarnessOptionKey.workerPolicy.jsonKey)
            }
            if let value = try string(HarnessOptionKey.engine.jsonKey) { options.engine = try parseEnum(value, key: HarnessOptionKey.engine.jsonKey) }
            if let value = fields[HarnessOptionKey.scenarioOptions.jsonKey], !(value is NSNull) {
                // Either a nested object or a string holding one, as on the command line.
                let key = HarnessOptionKey.scenarioOptions.jsonKey
                if let text = value as? String {
                    options.scenarioOptions = try parseScenarioOptions(text, key: key)
                } else if let object = value as? [String: Any] {
                    options.scenarioOptions = try scenarioOptions(from: object, key: key)
                } else {
                    throw HarnessOptionsError.invalidValue(key: key, value: "\(value)", expected: "an object of strings, numbers or booleans")
                }
            }

            var app = AppFields()
            app.appName = try string("appName")
            app.architecture = try string("architecture")
            app.runtimeVersions = try stringMap("runtimeVersions")
            app.sdkVersions = try stringMap("sdkVersions")
            app.engineCommit = try string("engineCommit")
            return (options, app)
        }

        // MARK: Values

        static func parseBool(_ value: String, key: String) throws -> Bool {
            switch value.lowercased() {
            case "yes", "true", "1": return true
            case "no", "false", "0": return false
            default: throw HarnessOptionsError.invalidValue(key: key, value: value, expected: "YES or NO")
            }
        }

        static func parseDuration(_ value: String, key: String) throws -> Double {
            guard let seconds = Double(value), seconds.isFinite, seconds > 0 else {
                throw HarnessOptionsError.invalidValue(key: key, value: value, expected: "a positive number of seconds")
            }
            return seconds
        }

        static func parseUInt32(_ value: String, key: String) throws -> UInt32 {
            guard let number = UInt32(value) else {
                throw HarnessOptionsError.invalidValue(key: key, value: value, expected: "a whole number")
            }
            return number
        }

        static func parseUInt64(_ value: String, key: String) throws -> UInt64 {
            guard let number = UInt64(value) else {
                throw HarnessOptionsError.invalidValue(key: key, value: value, expected: "a whole number")
            }
            return number
        }

        static func parseEnum<T: RawRepresentable & CaseIterable>(_ value: String, key: String) throws -> T where T.RawValue == String {
            guard let parsed = T(rawValue: value.lowercased()) ?? T.allCases.first(where: { $0.rawValue.lowercased() == value.lowercased() }) else {
                throw HarnessOptionsError.invalidValue(key: key, value: value, expected: T.allCases.map(\.rawValue).joined(separator: " or "))
            }
            return parsed
        }

        /// `-ProfScenarioOptions`: a JSON object whose values are strings, numbers or booleans, kept as text (a boolean as
        /// `YES` or `NO`, as elsewhere in the contract). The scenario parses each value itself.
        static func parseScenarioOptions(_ value: String, key: String) throws -> [String: String] {
            guard let data = value.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data), let fields = object as? [String: Any]
            else {
                throw HarnessOptionsError.invalidValue(key: key, value: value, expected: "a JSON object")
            }
            return try scenarioOptions(from: fields, key: key)
        }

        static func scenarioOptions(from fields: [String: Any], key: String) throws -> [String: String] {
            var out: [String: String] = [:]
            for (name, entry) in fields {
                if let text = entry as? String {
                    out[name] = text
                } else if let number = entry as? NSNumber {
                    out[name] = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "YES" : "NO") : number.stringValue
                } else {
                    throw HarnessOptionsError.invalidValue(key: "\(key) field '\(name)'", value: "\(entry)", expected: "a string, number or boolean")
                }
            }
            return out
        }

        static func parseConfig(_ value: String, key: String) throws -> ConfigurationOverrides {
            guard let data = value.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data), let fields = object as? [String: Any]
            else {
                throw HarnessOptionsError.invalidValue(key: key, value: value, expected: "a JSON object")
            }
            if let unknown = fields.keys.sorted().first(where: { !ConfigurationOverrides.keys.contains($0) }) {
                throw HarnessOptionsError.unknownKey(key: "\(key) field '\(unknown)'", known: ConfigurationOverrides.keys.sorted().joined(separator: ", "))
            }
            do {
                return try JSONDecoder().decode(ConfigurationOverrides.self, from: data)
            } catch {
                throw HarnessOptionsError.invalidValue(key: key, value: value, expected: "a JSON object of ProfilingConfiguration fields")
            }
        }
    }
#endif
