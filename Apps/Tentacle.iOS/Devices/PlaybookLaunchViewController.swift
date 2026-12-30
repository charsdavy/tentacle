import UIKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit

@MainActor
final class PlaybookLaunchViewController: UITableViewController {
    private let connection: HostConnection
    private let cwd: String
    private let sourceSessionID: String?
    private let onCreated: (AgentRun) -> Void

    private var playbooks: [PlaybookTemplate] = []
    private var selectedIndex: Int = 0
    private var goalField = UITextField()
    private var submitting = false

    init(
        connection: HostConnection,
        cwd: String,
        sourceSessionID: String? = nil,
        onCreated: @escaping (AgentRun) -> Void
    ) {
        self.connection = connection
        self.cwd = cwd
        self.sourceSessionID = sourceSessionID
        self.onCreated = onCreated
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.string(.multiAgentPlaybooksLaunch)
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancelTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: L10n.string(.multiAgentAttentionSendReply), style: .done, target: self, action: #selector(launchTapped))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "PlaybookCell")
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "GoalCell")

        Task {
            if let loaded = try? await HostClient(connection: connection).playbooks(cwd: cwd) {
                playbooks = loaded
                tableView.reloadData()
            }
        }
    }

    @objc private func cancelTapped() { dismiss(animated: true) }

    @objc private func launchTapped() {
        guard !submitting, playbooks.indices.contains(selectedIndex) else { return }
        let goal = (goalField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else { return }
        submitting = true
        let pb = playbooks[selectedIndex]
        let payload = CreateRunPayload(
            sourceSessionId: sourceSessionID,
            title: pb.name,
            topology: pb.topology,
            playbookId: pb.id,
            goal: goal,
            cwd: cwd.isEmpty ? nil : cwd,
            maxRounds: pb.maxRounds
        )
        Task {
            defer { submitting = false }
            do {
                let run = try await HostClient(connection: connection).createRun(payload)
                onCreated(run)
                dismiss(animated: true)
            } catch {
                let alert = UIAlertController(title: L10n.string(.commonAlertTitle), message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: L10n.string(.commonOk), style: .default))
                present(alert, animated: true)
            }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? L10n.string(.multiAgentPlaybooksSection) : L10n.string(.relayGoalLabel)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? playbooks.count : 1
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            let cell = tableView.dequeueReusableCell(withIdentifier: "PlaybookCell", for: indexPath)
            let pb = playbooks[indexPath.row]
            var cfg = cell.defaultContentConfiguration()
            cfg.text = pb.name
            cfg.secondaryText = pb.description
            cfg.secondaryTextProperties.numberOfLines = 2
            cfg.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = cfg
            cell.accessoryType = indexPath.row == selectedIndex ? .checkmark : .none
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "GoalCell", for: indexPath)
        cell.selectionStyle = .none
        if goalField.superview == nil {
            goalField.placeholder = L10n.string(.relayGoalPlaceholder)
            goalField.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(goalField)
            NSLayoutConstraint.activate([
                goalField.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 12),
                goalField.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -12),
                goalField.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16),
                goalField.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16),
            ])
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard indexPath.section == 0 else { return }
        selectedIndex = indexPath.row
        tableView.reloadSections(IndexSet(integer: 0), with: .none)
    }
}
