//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import Darwin
    import Foundation

    /// Where reports go, and what the harness can learn about the process and the device.
    public enum HarnessEnvironment {
        /// True inside an app extension (A10), which gets no launch arguments and reads the contract from its
        /// App Group's shared `UserDefaults`.
        public static var isAppExtension: Bool {
            Bundle.main.bundleURL.pathExtension == "appex"
        }

        /// The writable root that `profiling-reports/` and `profiling-sessions/` go under: `override` when
        /// given; inside an app extension, the App Group's container; otherwise `Documents` on iOS and macOS,
        /// and `Caches` on tvOS, where `Documents` isn't writable. A relative `override` is under that default root,
        /// which is how a driver that can't know the container's path on a device (run.sh) gives each run its own
        /// directory.
        public static func writableRoot(appGroup: String? = nil, override: String? = nil, fileManager: FileManager = .default) -> URL {
            if let override {
                if override.hasPrefix("/") {
                    return URL(fileURLWithPath: override, isDirectory: true)
                }
                return writableRoot(appGroup: appGroup, fileManager: fileManager).appendingPathComponent(override, isDirectory: true)
            }
            if isAppExtension, let appGroup, let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
                return container
            }
            #if os(tvOS)
                let directory = FileManager.SearchPathDirectory.cachesDirectory
            #else
                let directory = FileManager.SearchPathDirectory.documentDirectory
            #endif
            return fileManager.urls(for: directory, in: .userDomainMask).first ?? fileManager.temporaryDirectory
        }

        /// `<root>/profiling-reports`.
        public static func reportsDirectory(root: URL) -> URL {
            root.appendingPathComponent("profiling-reports", isDirectory: true)
        }

        /// `<root>/profiling-sessions`: file-backed sessions, and the sidecar crashMidSession leaves for
        /// recoverCheck.
        public static func sessionsDirectory(root: URL) -> URL {
            root.appendingPathComponent("profiling-sessions", isDirectory: true)
        }

        // MARK: Process

        /// `phys_footprint` from `TASK_VM_INFO`: the number Jetsam judges the process by.
        public static func footprintBytes() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return result == KERN_SUCCESS ? info.phys_footprint : 0
        }

        /// `os_proc_available_memory()` on iOS and tvOS devices; nil elsewhere (macOS, simulators), where it
        /// means nothing.
        public static func availableMemoryBytes() -> UInt64? {
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(simulator)
                return UInt64(os_proc_available_memory())
            #else
                return nil
            #endif
        }

        public static var thermalState: ThermalStateName {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: return .nominal
            case .fair: return .fair
            case .serious: return .serious
            case .critical: return .critical
            @unknown default: return .unknown
            }
        }

        public static var isLowPowerModeEnabled: Bool {
            ProcessInfo.processInfo.isLowPowerModeEnabled
        }

        // MARK: Device

        /// A `sysctlbyname` string, or nil.
        public static func sysctlString(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
            let value = String(cString: buffer)
            return value.isEmpty ? nil : value
        }

        public static var isSimulator: Bool {
            #if targetEnvironment(simulator)
                return true
            #else
                return false
            #endif
        }

        /// The device, with the power and thermal state at the run's start (and, until `finishing` updates
        /// them, at its end).
        static func deviceInfo(lowPowerAtStart: Bool, thermalAtStart: ThermalStateName) -> DeviceInfo {
            let environment = ProcessInfo.processInfo.environment
            let machine = sysctlString("hw.machine") ?? "unknown"
            let model = isSimulator ? (environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine) : (machine.hasPrefix("x86") || machine.hasPrefix("arm") ? (sysctlString("hw.model") ?? machine) : machine)
            let version = ProcessInfo.processInfo.operatingSystemVersion
            #if os(iOS)
                let osName = "iOS"
            #elseif os(tvOS)
                let osName = "tvOS"
            #elseif os(macOS)
                let osName = "macOS"
            #else
                let osName = "unknown"
            #endif
            return DeviceInfo(
                model: model,
                hardwareModel: sysctlString("hw.model"),
                chip: chipName(model: model),
                suspensionBudgetApplies: suspensionBudgetApplies(model: model),
                isSimulator: isSimulator,
                osName: osName,
                osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
                osBuild: sysctlString("kern.osversion"),
                processorCount: ProcessInfo.processInfo.processorCount,
                activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
                physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                lowPowerModeAtStart: lowPowerAtStart,
                lowPowerModeAtEnd: lowPowerAtStart,
                thermalStateAtStart: thermalAtStart,
                thermalStateAtEnd: thermalAtStart)
        }

        /// The chip: `machdep.cpu.brand_string` where the OS has it (macOS, and simulators, which report the
        /// Mac's), else from the model identifier for iPhones, the case the suspension budget turns on.
        static func chipName(model: String) -> String? {
            if let brand = sysctlString("machdep.cpu.brand_string") { return brand }
            guard let major = identifierMajor(model, prefix: "iPhone") else { return nil }
            let chips: [Int: String] = [
                8: "A9", 9: "A10", 10: "A11", 11: "A12", 12: "A13", 13: "A14", 14: "A15", 15: "A16", 16: "A17 Pro", 17: "A18"
            ]
            return chips[major] ?? (major > 17 ? "A19 or newer" : nil)
        }

        /// README criterion 2's budget is for A12-and-newer devices. True for iPhones from iPhone11 (XS, XR) on,
        /// iPads and Apple TVs with an A12 or newer, and any Mac; false for the older devices it knows, for an
        /// identifier it can't place, and on a simulator, which runs on the host's CPU (in CI, a shared virtual
        /// Mac), so its suspensions measure the host rather than a device.
        static func suspensionBudgetApplies(model: String, isSimulator: Bool = HarnessEnvironment.isSimulator) -> Bool {
            if isSimulator { return false }
            #if os(macOS)
                return true
            #else
                if let major = identifierMajor(model, prefix: "iPhone") { return major >= 11 }
                if let major = identifierMajor(model, prefix: "AppleTV") { return major >= 11 }
                if let major = identifierMajor(model, prefix: "iPad") {
                    // iPad7,11/12 (A10) are the last pre-A12 iPads; iPad8 (A12X) and up are A12 class.
                    return major >= 8
                }
                if identifierMajor(model, prefix: "iPod") != nil { return false }
                return false
            #endif
        }

        static func identifierMajor(_ model: String, prefix: String) -> Int? {
            guard model.hasPrefix(prefix) else { return nil }
            let rest = model.dropFirst(prefix.count)
            guard let comma = rest.firstIndex(of: ",") else { return nil }
            return Int(rest[rest.startIndex..<comma])
        }
    }

    /// ISO 8601 with milliseconds, UTC.
    enum HarnessClock {
        static func iso8601(_ date: Date) -> String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            formatter.timeZone = TimeZone(identifier: "UTC")
            return formatter.string(from: date)
        }

        /// The report file's timestamp: `20261217-120000-123`, UTC.
        static func fileStamp(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            return formatter.string(from: date)
        }
    }
#endif
