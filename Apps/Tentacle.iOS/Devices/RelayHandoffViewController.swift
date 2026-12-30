import UIKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit

@MainActor
final class RelayHandoffViewController: UITableViewController {
    private let connection: HostConnection
    private let sourceSession: RemoteSession
    private let siblingSessions: [RemoteSession]
    private let onCreated: (HandoffPacket) -> Void

    private var targetIsNewTab = true
    private var selectedPreset: NewTerminalPreset = .codex
    private var selectedTargetSessionID: String = ""
    private var triggerOnIdle = false
    private var includeEvidence = true

    private let goalField = UITextField()
    private let summaryField = UITextField()
    private let titleField = UITextField()
    private let nextTextView = UITextView()
    private var submitting = false

    private var otherRunningSessions: [RemoteSession] {
        siblingSessions.filter { $0.id != sourceSession.id && $0.state.lowercased() == "running" }
    }

    init(
        connection: HostConnection,
        sourceSession: RemoteSession,
        siblingSessions: [RemoteSession],
        onCreated: @escaping (HandoffPacket) -> Void
    ) {
        self.connection = connection
        self.sourceSession = sourceSession
        self.siblingSessions = siblingSessions
        self.onCreated = onCreated
        super.init(style: .insetGrouped)
        if let current = TerminalAgent(rawIdentifier: sourceSession.agent) {
            selectedPreset = current == .codex ? .claudeCode : .codex
        }
        selectedTargetSessionID = otherRunningSessions.first?.id ?? ""
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.relaySheetTitle)
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel,
            target: self,
            action: #selector(cancelTapped)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: L10n.string(.relaySubmitImmediate),
            style: .done,
            target: self,
            action: #selector(submitTapped)
        )

        goalField.placeholder = L10n.string(.relayGoalPlaceholder)
        goalField.font = .preferredFont(forTextStyle: .body)
        summaryField.placeholder = L10n.string(.relaySummaryPlaceholder)
        summaryField.font = .preferredFont(forTextStyle: .body)
        titleField.placeholder = L10n.string(.relayTargetTitlePlaceholder)
        titleField.font = .preferredFont(forTextStyle: .body)

        nextTextView.font = .preferredFont(forTextStyle: .body)
        nextTextView.backgroundColor = .clear
        nextTextView.isScrollEnabled = false
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func submitTapped() {
        guard !submitting else { return }
        let trimmedGoal = (goalField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSummary = (summaryField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNext = (nextTextView.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveGoal = trimmedGoal.isEmpty ? trimmedNext : trimmedGoal
        guard !effectiveGoal.isEmpty else {
            showAlert(L10n.string(.relayGoalPlaceholder))
            return
        }
        if !targetIsNewTab && selectedTargetSessionID.isEmpty {
            showAlert(L10n.string(.relayTargetNoOtherTabs))
            return
        }

        submitting = true
        navigationItem.rightBarButtonItem?.isEnabled = false

        let payload = CreateHandoffPayload(
            sourceSessionId: sourceSession.id,
            triggerMode: triggerOnIdle ? "on_source_idle" : "immediate",
            minConfidence: triggerOnIdle ? "observed" : nil,
            targetMode: targetIsNewTab ? "new_session" : "existing_session",
            targetSessionId: targetIsNewTab ? nil : selectedTargetSessionID,
            targetPreset: targetIsNewTab ? presetHostKey(selectedPreset) : nil,
            targetTitle: (titleField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : titleField.text?.trimmingCharacters(in: .whitespacesAndNewlines),
            goal: effectiveGoal,
            summary: trimmedSummary.isEmpty ? nil : trimmedSummary,
            nextInstruction: trimmedNext.isEmpty ? nil : trimmedNext,
            autoCollect: includeEvidence ? ["diff", "transcript", "terminalTail"] : ["terminalTail"]
        )

        Task {
            do {
                let client = HostClient(connection: connection)
                let packet = try await client.createHandoff(payload)
                onCreated(packet)
                dismiss(animated: true)
            } catch {
                submitting = false
                navigationItem.rightBarButtonItem?.isEnabled = true
                showAlert(error.localizedDescription)
            }
        }
    }

    private func showAlert(_ message: String) {
        let alert = UIAlertController(title: L10n.string(.relaySheetTitle), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.string(.commonClose), style: .default))
        present(alert, animated: true)
    }

    private func presetHostKey(_ preset: NewTerminalPreset) -> String {
        switch preset {
        case .terminal: "terminal"
        case .antigravity: "agy"
        case .codex: "codex"
        case .claudeCode: "claude"
        case .grok: "grok"
        }
    }

    private func presetLabel(_ preset: NewTerminalPreset) -> String {
        preset.agent?.displayName ?? L10n.string(.menuTerminal)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: L10n.string(.relaySectionTarget)
        case 1: L10n.string(.relaySectionTrigger)
        default: L10n.string(.relaySectionTask)
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: targetIsNewTab ? 3 : 2
        case 1: 1
        default: 4
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        cell.selectionStyle = .none

        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            let seg = UISegmentedControl(items: [L10n.string(.relayTargetNewTab), L10n.string(.relayTargetExistingTab)])
            seg.selectedSegmentIndex = targetIsNewTab ? 0 : 1
            seg.addAction(UIAction { [weak self] _ in
                self?.targetIsNewTab = seg.selectedSegmentIndex == 0
                self?.tableView.reloadSections(IndexSet(integer: 0), with: .automatic)
            }, for: .valueChanged)
            embedFullWidth(seg, in: cell.contentView, insetY: 8)

        case (0, 1):
            if targetIsNewTab {
                cell.selectionStyle = .default
                cell.accessoryType = .disclosureIndicator
                cell.textLabel?.text = L10n.string(.relayTargetPreset)
                cell.detailTextLabel?.text = presetLabel(selectedPreset)
            } else if otherRunningSessions.isEmpty {
                cell.textLabel?.text = L10n.string(.relayTargetNoOtherTabs)
                cell.textLabel?.textColor = .secondaryLabel
            } else {
                cell.selectionStyle = .default
                cell.accessoryType = .disclosureIndicator
                cell.textLabel?.text = L10n.string(.relayTargetTab)
                let chosen = otherRunningSessions.first { $0.id == selectedTargetSessionID }
                cell.detailTextLabel?.text = chosen?.title.isEmpty == false ? chosen?.title : chosen?.cwd
            }

        case (0, 2):
            embedFullWidth(titleField, in: cell.contentView, insetY: 11)

        case (1, 0):
            let seg = UISegmentedControl(items: [L10n.string(.relayTriggerImmediate), L10n.string(.relayTriggerOnIdle)])
            seg.selectedSegmentIndex = triggerOnIdle ? 1 : 0
            seg.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.triggerOnIdle = seg.selectedSegmentIndex == 1
                self.navigationItem.rightBarButtonItem?.title = L10n.string(self.triggerOnIdle ? .relaySubmitScheduled : .relaySubmitImmediate)
            }, for: .valueChanged)
            embedFullWidth(seg, in: cell.contentView, insetY: 8)

        case (2, 0):
            embedFullWidth(goalField, in: cell.contentView, insetY: 11)

        case (2, 1):
            embedFullWidth(summaryField, in: cell.contentView, insetY: 11)

        case (2, 2):
            nextTextView.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(nextTextView)
            NSLayoutConstraint.activate([
                nextTextView.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 8),
                nextTextView.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -8),
                nextTextView.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 12),
                nextTextView.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -12),
                nextTextView.heightAnchor.constraint(greaterThanOrEqualToConstant: 88),
            ])

        default:
            cell.textLabel?.text = L10n.string(.relayIncludeDiffToggle)
            let toggle = UISwitch()
            toggle.isOn = includeEvidence
            toggle.addAction(UIAction { [weak self] _ in
                self?.includeEvidence = toggle.isOn
            }, for: .valueChanged)
            cell.accessoryView = toggle
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 0, indexPath.row == 1 else { return }
        if targetIsNewTab {
            let sheet = UIAlertController(title: L10n.string(.relayTargetPreset), message: nil, preferredStyle: .actionSheet)
            for preset in NewTerminalPreset.allCases {
                sheet.addAction(UIAlertAction(title: presetLabel(preset), style: .default) { [weak self] _ in
                    self?.selectedPreset = preset
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                })
            }
            sheet.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
            sheet.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath)
            present(sheet, animated: true)
        } else if !otherRunningSessions.isEmpty {
            let sheet = UIAlertController(title: L10n.string(.relayTargetTab), message: nil, preferredStyle: .actionSheet)
            for session in otherRunningSessions {
                let label = session.title.isEmpty ? session.cwd : session.title
                sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                    self?.selectedTargetSessionID = session.id
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                })
            }
            sheet.addAction(UIAlertAction(title: L10n.string(.commonCancel), style: .cancel))
            sheet.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath)
            present(sheet, animated: true)
        }
    }

    private func embedFullWidth(_ subview: UIView, in container: UIView, insetY: CGFloat) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(subview)
        NSLayoutConstraint.activate([
            subview.topAnchor.constraint(equalTo: container.topAnchor, constant: insetY),
            subview.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -insetY),
            subview.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            subview.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
        ])
    }
}

@MainActor
final class RelayHandoffDetailViewController: UIViewController {
    private let connection: HostConnection
    private let handoff: HandoffPacket
    private let segmented = UISegmentedControl(items: [
        L10n.string(.relayDetailTabBrief),
        L10n.string(.relayDetailTabDiff),
        L10n.string(.relayDetailTabTranscript),
        L10n.string(.relayDetailTabTail),
    ])
    private let textView = UITextView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var detail: HandoffDetail?

    init(connection: HostConnection, handoff: HandoffPacket) {
        self.connection = connection
        self.handoff = handoff
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = L10n.string(.relayDetailTitle)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(doneTapped)
        )

        segmented.selectedSegmentIndex = 0
        segmented.addAction(UIAction { [weak self] _ in self?.renderSelectedTab() }, for: .valueChanged)
        segmented.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.translatesAutoresizingMaskIntoConstraints = false

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()

        view.addSubview(segmented)
        view.addSubview(textView)
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            segmented.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            segmented.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            segmented.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            textView.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 10),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            spinner.centerXAnchor.constraint(equalTo: textView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: textView.centerYAnchor),
        ])

        Task {
            do {
                detail = try await HostClient(connection: connection).handoffDetail(id: handoff.id)
                spinner.stopAnimating()
                renderSelectedTab()
            } catch {
                spinner.stopAnimating()
                textView.text = error.localizedDescription
            }
        }
    }

    private func renderSelectedTab() {
        guard let detail else { return }
        let raw: String
        switch segmented.selectedSegmentIndex {
        case 0: raw = detail.brief ?? ""
        case 1: raw = detail.diff ?? ""
        case 2: raw = detail.transcriptDigest ?? ""
        default: raw = detail.terminalTail ?? ""
        }
        textView.text = raw.isEmpty ? L10n.string(.relayDetailEmpty) : raw
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }
}
