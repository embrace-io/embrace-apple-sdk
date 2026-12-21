//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import SwiftUI

/// The menu for manual use: a status line, the scenarios, and the done marker A2UITests waits for.
struct ContentView: View {
    @ObservedObject var model: HarnessModel

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(model.status)
                        .font(.footnote)
                        .accessibilityIdentifier("status")
                    if let done = model.done {
                        Text(done.label)
                            .font(.footnote.bold())
                            .accessibilityIdentifier("profharness.done")
                            .accessibilityLabel(done.label)
                            .accessibilityValue(done.value)
                    }
                }
                ForEach(model.sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.scenarios, id: \.name) { scenario in
                            Button {
                                model.run(scenario.name)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(scenario.name)
                                    Text(scenario.summary)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .disabled(model.isRunning)
                        }
                    }
                }
            }
            .navigationTitle("A2 SwiftUI and concurrency")
        }
        .navigationViewStyle(.stack)
    }
}
