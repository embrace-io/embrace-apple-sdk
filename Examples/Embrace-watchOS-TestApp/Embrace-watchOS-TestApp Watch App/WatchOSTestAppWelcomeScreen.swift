//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceIO
import SwiftUI

/// Root screen: timeline, telemetry, background triggers and settings, one page each.
struct WatchOSTestAppWelcomeScreen: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    var body: some View {
        TabView {
            TimelineScreen()
            TelemetryScreen()
            TriggersScreen()
            SettingsScreen()
        }
        .tabViewStyle(.page)
        .onAppear { report(isLuminanceReduced) }
        .onChange(of: isLuminanceReduced) { report($0) }
    }

    private func report(_ reduced: Bool) {
        let log = LifecycleLog.shared
        log.luminanceReduced = reduced ? "reduced" : "normal"
        log.record(.swiftUI, "isLuminanceReduced → \(reduced)")
    }
}

// MARK: - Timeline

struct TimelineScreen: View {
    @ObservedObject private var log = LifecycleLog.shared
    @State private var onlyThisLaunch = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        List {
            Section {
                Toggle("This launch only", isOn: $onlyThisLaunch)
            } header: {
                Text("Timeline · launch #\(log.launch)")
            }
            ForEach(visibleEntries.reversed()) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(Self.timeFormatter.string(from: entry.time)) · L\(entry.launch) · \(entry.category.rawValue)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(entry.name)
                        .font(.system(size: 13, weight: .semibold))
                    if let detail = entry.detail {
                        Text(detail)
                            .font(.system(size: 11))
                            .lineLimit(4)
                    }
                    Text("app=\(entry.appState) phase=\(entry.scenePhase) lum=\(entry.luminanceReduced) sdk=\(entry.sdkUserSession)\(entry.mainThread ? "" : " bg")")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .listRowBackground(color(for: entry.category).opacity(0.18).clipShape(RoundedRectangle(cornerRadius: 8)))
            }
        }
    }

    private var visibleEntries: [LifecycleEntry] {
        onlyThisLaunch ? log.entries.filter { $0.launch == log.launch } : log.entries
    }

    private func color(for category: LifecycleEntry.Category) -> Color {
        switch category {
        case .process: return .purple
        case .delegate: return .blue
        case .notification: return .teal
        case .swiftUI: return .green
        case .background: return .orange
        case .sdk: return .pink
        case .telemetry: return .gray
        }
    }
}

// MARK: - Telemetry

struct TelemetryScreen: View {
    @ObservedObject private var actions = TelemetryActions.shared

    var body: some View {
        List {
            Section("Spans") {
                Button("Short span (0.5s)") { actions.shortSpan() }
                Button(actions.longSpanRunning ? "End long span" : "Start long span") { actions.toggleLongSpan() }
                Button("Open span (never ended)") { actions.openSpan() }
                Button("Auto-terminated span") { actions.autoTerminatedSpan() }
            }
            Section("Logs") {
                Button("Info log") { actions.log(.info) }
                Button("Warning log") { actions.log(.warn) }
                Button("Error log") { actions.log(.error) }
                Button("Breadcrumb") { actions.breadcrumb() }
            }
            Section("Network") {
                Button("GET") { actions.get() }
                Button("POST") { actions.post() }
                Button("Upload") { actions.upload() }
                Button("Download") { actions.download() }
            }
            Section("Memory") {
                Button("Allocate 50 MB (\(actions.allocatedMB) MB)") { actions.allocate50MB() }
            }
            Section("Crashes") {
                ForEach(EmbraceExampleCrash.allCases, id: \.self) { example in
                    Button("Crash: \(example.rawValue)", role: .destructive) { actions.crash(example) }
                }
                Button("Crash: NSException", role: .destructive) { actions.crashWithNSException() }
                Button("Crash: bad access", role: .destructive) { actions.crashWithBadAccess() }
            }
        }
    }
}

// MARK: - Background triggers

struct TriggersScreen: View {
    @State private var doWork = BackgroundTriggers.shared.doWorkInBackgroundRefresh

    var body: some View {
        List {
            Section("Background refresh") {
                Button("Refresh in 1 min") { BackgroundTriggers.shared.scheduleBackgroundRefresh(in: 60) }
                Button("Refresh in 15 min") { BackgroundTriggers.shared.scheduleBackgroundRefresh(in: 15 * 60) }
                Toggle("Do SDK work in refresh", isOn: $doWork)
                    .onChange(of: doWork) { BackgroundTriggers.shared.doWorkInBackgroundRefresh = $0 }
            }
            Section("Background URLSession") {
                Button("Start background download") { BackgroundTriggers.shared.startBackgroundDownload() }
            }
            Section("Local notification") {
                Button("Notify in 10s") { BackgroundTriggers.shared.scheduleLocalNotification(in: 10) }
                Button("Notify in 60s") { BackgroundTriggers.shared.scheduleLocalNotification(in: 60) }
            }
            Section {
                Text("Leave the app or lower your wrist after scheduling. Requested times are hints; watchOS decides when to run.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Settings

struct SettingsScreen: View {
    @ObservedObject private var log = LifecycleLog.shared
    @State private var moment = SDKStarter.configuredMoment
    @State private var confirmClear = false

    var body: some View {
        List {
            Section {
                Picker("Start SDK at", selection: $moment) {
                    ForEach(SDKStarter.Moment.allCases) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: moment) { SDKStarter.configuredMoment = $0 }
            } header: {
                Text("SDK")
            } footer: {
                Text("This launch: \(SDKStarter.moment.rawValue). Changes apply on the next launch.")
            }
            Section("Info") {
                LabeledContent("App ID", value: SDKStarter.appId)
                LabeledContent("SDK", value: EmbraceIO.sdkVersion)
                LabeledContent("State", value: "\(EmbraceIO.shared.state)")
                LabeledContent("Session", value: EmbraceIO.shared.currentUserSessionId.map { String($0.prefix(8)) } ?? "—")
                LabeledContent("Entries", value: "\(log.entries.count)")
            }
            Section {
                Button("Print timeline to console") { print(log.exportText()) }
                Button("Clear timeline", role: .destructive) { confirmClear = true }
            }
        }
        .confirmationDialog("Clear the whole timeline?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { log.clear() }
        }
    }
}

#Preview {
    WatchOSTestAppWelcomeScreen()
}
