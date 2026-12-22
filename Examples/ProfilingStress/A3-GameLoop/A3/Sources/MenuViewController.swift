//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import ProfilingHarness
import UIKit

/// The menu for manual use: the scenarios, with a status line and the done marker A3UITests waits for below them. The
/// game itself goes on a window above this one while a scenario runs (A3Stage), and comes down when it ends.
final class MenuViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let model: HarnessModel
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private let statusLabel = UILabel()
    private let doneLabel = UILabel()

    init(model: HarnessModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "A3 game loop"
        view.backgroundColor = .systemGroupedBackground

        table.dataSource = self
        table.delegate = self
        table.register(UITableViewCell.self, forCellReuseIdentifier: "scenario")

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.numberOfLines = 0
        statusLabel.accessibilityIdentifier = "status"
        doneLabel.font = .preferredFont(forTextStyle: .footnote)
        doneLabel.accessibilityIdentifier = "profharness.done"
        doneLabel.isHidden = true

        // Outside the table, so the marker is always in the accessibility tree once it is set.
        let footer = UIStackView(arrangedSubviews: [statusLabel, doneLabel])
        footer.axis = .vertical
        footer.spacing = 4
        footer.isLayoutMarginsRelativeArrangement = true
        footer.layoutMargins = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        footer.backgroundColor = .secondarySystemBackground

        for subview in [table, footer] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])

        model.onChange = { [weak self] in self?.update() }
        update()
    }

    private func update() {
        statusLabel.text = model.status
        if let done = model.done {
            doneLabel.isHidden = false
            doneLabel.text = done.label
            doneLabel.accessibilityLabel = done.label
            doneLabel.accessibilityValue = done.value
        } else {
            doneLabel.isHidden = true
        }
        table.reloadData()
    }

    private func scenario(at indexPath: IndexPath) -> Scenario {
        model.sections[indexPath.section].scenarios[indexPath.row]
    }

    func numberOfSections(in tableView: UITableView) -> Int { model.sections.count }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { model.sections[section].title }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { model.sections[section].scenarios.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "scenario", for: indexPath)
        let scenario = scenario(at: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = scenario.name
        content.secondaryText = scenario.summary
        content.secondaryTextProperties.color = .secondaryLabel
        content.textProperties.color = model.isRunning ? .secondaryLabel : .label
        cell.contentConfiguration = content
        cell.selectionStyle = model.isRunning ? .none : .default
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !model.isRunning else { return }
        model.run(scenario(at: indexPath).name)
    }
}
