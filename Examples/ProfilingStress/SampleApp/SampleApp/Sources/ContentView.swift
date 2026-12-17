//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import SwiftUI

/// The menu for manual use: the scenarios, and a status line.
struct ContentView: View {
    @ObservedObject var model: HarnessModel

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(model.status)
                        .font(.footnote)
                        .accessibilityIdentifier("status")
                }
                Section("Scenarios") {
                    ForEach(model.scenarios, id: \.name) { scenario in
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
            .navigationTitle("Profiling harness")
        }
        .navigationViewStyle(.stack)
    }
}
