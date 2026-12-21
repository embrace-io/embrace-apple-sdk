//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import SwiftUI

/// The menu for manual use: the scenarios, with a status line and the done marker A2UITests waits for below them.
struct ContentView: View {
    @ObservedObject var model: HarnessModel

    var body: some View {
        NavigationView {
            List {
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
        // Outside the List, so the marker is always in the accessibility tree once it is set: a List row scrolled off
        // the screen is not, and a swipe that lands on the menu after a run can scroll it off.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.bar)
        }
    }
}
