import SwiftUI
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

enum WorkspaceChrome {
    static func canvas(for theme: TerminalTheme) -> Color {
        theme.background.swiftUIColor
    }
    static func sidebar(for theme: TerminalTheme) -> Color {
        theme.sidebarBackground.swiftUIColor
    }
    static func surface(for theme: TerminalTheme) -> Color {
        theme.surfaceBackground.swiftUIColor
    }
    static func foreground(for theme: TerminalTheme) -> Color {
        theme.foreground.swiftUIColor
    }
    static func border(for theme: TerminalTheme) -> Color {
        theme.foreground.swiftUIColor.opacity(theme.isDark ? 0.12 : 0.10)
    }
    static func selection(for theme: TerminalTheme) -> Color {
        theme.accent.swiftUIColor.opacity(theme.isDark ? 0.16 : 0.11)
    }
    static func hover(for theme: TerminalTheme) -> Color {
        theme.foreground.swiftUIColor.opacity(theme.isDark ? 0.06 : 0.045)
    }
    static func focus(for theme: TerminalTheme) -> Color {
        theme.symbolColor(theme.accent).swiftUIColor
    }
    static func positive(for theme: TerminalTheme) -> Color {
        theme.ansi.count > 2 ? theme.symbolColor(theme.ansi[2]).swiftUIColor : .green
    }
    static func warning(for theme: TerminalTheme) -> Color {
        theme.ansi.count > 3 ? theme.symbolColor(theme.ansi[3]).swiftUIColor : .orange
    }
    static func destructive(for theme: TerminalTheme) -> Color {
        theme.ansi.count > 1 ? theme.symbolColor(theme.ansi[1]).swiftUIColor : .red
    }
    static func info(for theme: TerminalTheme) -> Color {
        theme.ansi.count > 4 ? theme.symbolColor(theme.ansi[4]).swiftUIColor : theme.accent.swiftUIColor
    }
    static func cyan(for theme: TerminalTheme) -> Color {
        theme.ansi.count > 6 ? theme.symbolColor(theme.ansi[6]).swiftUIColor : theme.accent.swiftUIColor
    }
}

/// Keep actionable symbols distinct from secondary text and disabled controls.
struct WorkspaceIcon: View {
    @Environment(\.terminalTheme) private var terminalTheme
    @Environment(\.isEnabled) private var isEnabled
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .foregroundStyle(isEnabled ? WorkspaceChrome.focus(for: terminalTheme) : WorkspaceChrome.foreground(for: terminalTheme).opacity(0.38))
    }
}

/// Uniform rounded hover/active highlight matching the tab bar's "+" button for
/// icon and compact label buttons across the macOS workspace chrome.
struct WorkspaceButtonHover: ViewModifier {
    @Environment(\.terminalTheme) private var terminalTheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    var isActive: Bool = false
    var cornerRadius: CGFloat = 6

    private var fill: Color {
        if isActive {
            return WorkspaceChrome.selection(for: terminalTheme)
        }
        return isEnabled && hovered ? WorkspaceChrome.hover(for: terminalTheme) : .clear
    }

    func body(content: Content) -> some View {
        content
            .background(
                fill,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .onHover { isHovering in
                withAnimation(.easeOut(duration: 0.10)) {
                    hovered = isHovering
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { hovered = false }
            }
    }
}

extension View {
    func workspaceButtonHover(isActive: Bool = false, cornerRadius: CGFloat = 6) -> some View {
        modifier(WorkspaceButtonHover(isActive: isActive, cornerRadius: cornerRadius))
    }
}

private struct SidebarRowHighlight: ViewModifier {
    @Environment(\.terminalTheme) private var terminalTheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    var selected = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(
                        selected
                            ? WorkspaceChrome.selection(for: terminalTheme)
                            : (isEnabled && hovered ? WorkspaceChrome.hover(for: terminalTheme) : .clear)
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            }
            .onHover { hovered = $0 }
    }
}

struct SidebarActivityDot: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let pending: Bool

    var body: some View {
        if pending {
            Circle()
                .fill(WorkspaceChrome.destructive(for: terminalTheme))
                .frame(width: 8, height: 8)
                .padding(.trailing, 3)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct CompactActivityButton: View {
    let model: WorkspaceModel
    @Binding var isPresented: Bool
    let openInbox: () -> Void

    var body: some View {
        let pending = model.activityStore.hasPendingActivity(in: model.connections)
        Button { isPresented.toggle() } label: {
            WorkspaceIcon(systemName: "waveform.path.ecg")
                .frame(width: 30, height: 26)
                .overlay(alignment: .topTrailing) { SidebarActivityDot(pending: pending) }
                .contentShape(Rectangle())
        }
        .workspaceButtonHover(isActive: isPresented)
        .help(L10n.string(.activityTitle))
        .accessibilityLabel(L10n.string(.activityTitle))
        .accessibilityValue(L10n.string(.activityBlocked), isEnabled: pending)
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            ActivitySidebar(model: model, openInbox: {
                isPresented = false
                openInbox()
            }, onOpenSession: { isPresented = false })
            .font(.body)
            .frame(width: 320, height: 420)
        }
    }
}

struct SidebarFooter: View {
    let compact: Bool
    let direct: () -> Void
    let connect: () -> Void
    let tokenUsage: () -> Void

    var body: some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        VStack(spacing: 0) {
            if !compact { Divider() }
            layout {
                if compact {
                    Button(action: direct) { icon("plus") }
                        .workspaceButtonHover()
                        .help(L10n.string(.sidebarAddMachine))
                        .accessibilityLabel(L10n.string(.sidebarAddMachine))
                }
                Button(action: connect) {
                    if compact {
                        icon("network")
                    } else {
                        Label { Text(L10n.string(.connectNavTitle)) } icon: { WorkspaceIcon(systemName: "network") }
                            .padding(.horizontal, 7)
                            .frame(height: 26)
                            .contentShape(Rectangle())
                    }
                }
                .workspaceButtonHover()
                .help(L10n.string(.sidebarConnectTooltip))
                .accessibilityLabel(L10n.string(.connectNavTitle))
                if !compact { Spacer(minLength: 0) }
                Button(action: tokenUsage) { icon("chart.bar.xaxis") }
                    .workspaceButtonHover()
                    .help(L10n.string(.tokenUsageTitle))
                    .accessibilityLabel(L10n.string(.tokenUsageTitle))
                    .accessibilityIdentifier("token-usage-entry")
                SettingsLink { icon("gearshape") }
                    .workspaceButtonHover()
                    .help(L10n.string(.commonSettings))
                    .accessibilityLabel(L10n.string(.commonSettings))
                    .accessibilityIdentifier("settings-entry")
            }
            .padding(.leading, compact ? 0 : 6)
            .padding(.trailing, compact ? 0 : 8)
            .frame(height: compact ? nil : 34)
        }
        .buttonStyle(.plain)
        .font(.system(size: compact ? 13 : 12, design: .monospaced))
        .padding(.bottom, compact ? 10 : 0)
    }

    private func icon(_ name: String) -> some View {
        WorkspaceIcon(systemName: name)
            .frame(width: compact ? 30 : 26, height: 26)
            .contentShape(Rectangle())
    }
}

struct WorkspaceSidebar: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("workspace.collapsedMachines") private var collapsedMachinesJSON = "[]"
    @AppStorage("workspace.collapsedDeviceSections") private var collapsedSectionsJSON = "[]"
    @AppStorage("workspace.collapsedTerminalGroups") private var collapsedTerminalGroupsJSON = "[]"
    let model: WorkspaceModel
    let edit: (String) -> Void
    let direct: () -> Void
    let local: () -> Void
    let onSystemScreenShare: (HostConnection) -> Void
    let localBusy: Bool
    @State private var forgetting: HostConnection?
    @State private var tailscale = EmbeddedTailscaleManager.shared
    @State private var connectingPeerID: String?

    private var devicePartitions: SidebarDevicePartitions {
        SidebarDevicePartitions(connections: model.connections)
    }

    private var terminalPartitions: SidebarTerminalPartitions {
        SidebarTerminalPartitions(connections: model.connections) { host in
            host.id == model.selectedHostID ? model.sessions : model.hosts[host.id]?.sessions ?? []
        }
    }

    private var discoveredTailscalePeers: [TailscalePeerDevice] {
        guard tailscale.isRunning else { return [] }
        return tailscale.peers.filter { peer in
            !HostManager.isLocalTailscalePeer(peer) && model.existingConnection(for: peer) == nil
        }
    }

    private var collapsedMachines: Set<String> {
        SidebarCollapsedStorage.decode(collapsedMachinesJSON)
    }

    private var collapsedSections: Set<String> {
        SidebarCollapsedStorage.decode(collapsedSectionsJSON)
    }

    private var collapsedTerminalGroups: Set<String> {
        SidebarCollapsedStorage.decode(collapsedTerminalGroupsJSON)
    }

    private var localHomeDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    var body: some View {
        VSplitView {
            SidebarMachineSection(
                model: model,
                localMachines: devicePartitions.local,
                remoteMachines: devicePartitions.remote,
                discoveredTailscalePeers: discoveredTailscalePeers,
                collapsedMachines: collapsedMachines,
                collapsedSections: collapsedSections,
                localHomeDirectory: localHomeDirectory,
                localBusy: localBusy,
                connectingPeerID: connectingPeerID,
                onToggleMachine: toggleMachine,
                onToggleSection: toggleSection,
                onSelectMachine: select,
                onOpenLocal: local,
                onAddMachine: direct,
                onEdit: edit,
                onForget: { forgetting = $0 },
                onSystemScreenShare: onSystemScreenShare,
                onConnectPeer: connectPeer
            )
            .padding(.top, -2)
            .frame(minHeight: 160, idealHeight: 380)

            SidebarTerminalSection(
                model: model,
                partitions: terminalPartitions,
                collapsedSections: collapsedSections,
                collapsedGroups: collapsedTerminalGroups,
                localHomeDirectory: localHomeDirectory,
                onToggleSection: toggleSection,
                onToggleGroup: toggleTerminalGroup
            )
            .frame(minHeight: 100, idealHeight: 230)
        }
        .font(.system(size: 12, design: .monospaced))
        .buttonStyle(.plain)
        .alert(
            L10n.string(.sidebarRemoveConnectionTitle),
            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })
        ) {
            Button(L10n.string(.commonCancel), role: .cancel) { forgetting = nil }
            Button(L10n.string(.commonRemove), role: .destructive) {
                if let host = forgetting { model.forget(host.id) }
                forgetting = nil
            }
        } message: {
            Text(L10n.string(.sidebarRemoveConnectionMessage))
        }
    }

    private func connectPeer(_ peer: TailscalePeerDevice) {
        guard connectingPeerID == nil else { return }
        connectingPeerID = peer.id
        Task {
            defer { connectingPeerID = nil }
            do {
                _ = try await model.connectTailscalePeer(peer)
            } catch {
                model.error = error.localizedDescription
            }
        }
    }

    private func select(_ host: HostConnection) {
        if host.isLocal && model.hosts[host.id]?.phase != .online { local() }
        else { model.selectedHostID = host.id }
    }

    private func toggleMachine(_ id: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            collapsedMachinesJSON = SidebarCollapsedStorage.toggling(id, in: collapsedMachinesJSON)
        }
    }

    private func toggleSection(_ id: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            collapsedSectionsJSON = SidebarCollapsedStorage.toggling(id, in: collapsedSectionsJSON)
        }
    }

    private func toggleTerminalGroup(_ id: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            collapsedTerminalGroupsJSON = SidebarCollapsedStorage.toggling(id, in: collapsedTerminalGroupsJSON)
        }
    }
}

private struct SidebarScopeHeader: View {
    let title: String
    let count: Int?
    let isCollapsed: Bool
    let isCollapsible: Bool
    let isHighlighted: Bool
    let onToggle: () -> Void

    private var toggleLabel: String {
        L10n.string(isCollapsed ? .sidebarExpandSection : .sidebarCollapseSection)
    }

    var body: some View {
        VStack(spacing: 0) {
            if isCollapsible {
                Button(action: onToggle) {
                    headerContent
                }
                .modifier(SidebarRowHighlight(selected: isCollapsed && isHighlighted))
                .help(toggleLabel)
                .accessibilityLabel("\(title), \(toggleLabel)")
            } else {
                headerContent
            }
        }
    }

    private var headerContent: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let count, count > 0 {
                Text("\(count)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if isCollapsible {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 14, height: 14)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .contentShape(Rectangle())
    }
}

private struct SidebarMachineSection: View {
    private static let localSectionKey = "machines.local"
    private static let remoteSectionKey = "machines.remote"

    let model: WorkspaceModel
    let localMachines: [HostConnection]
    let remoteMachines: [HostConnection]
    let discoveredTailscalePeers: [TailscalePeerDevice]
    let collapsedMachines: Set<String>
    let collapsedSections: Set<String>
    let localHomeDirectory: String
    let localBusy: Bool
    let connectingPeerID: String?
    let onToggleMachine: (String) -> Void
    let onToggleSection: (String) -> Void
    let onSelectMachine: (HostConnection) -> Void
    let onOpenLocal: () -> Void
    let onAddMachine: () -> Void
    let onEdit: (String) -> Void
    let onForget: (HostConnection) -> Void
    let onSystemScreenShare: (HostConnection) -> Void
    let onConnectPeer: (TailscalePeerDevice) -> Void

    private var localCollapsed: Bool {
        collapsedSections.contains(Self.localSectionKey)
    }

    private var remoteCollapsed: Bool {
        collapsedSections.contains(Self.remoteSectionKey)
    }

    private var remoteDeviceCount: Int {
        remoteMachines.count + discoveredTailscalePeers.count
    }

    private var localContainsSelection: Bool {
        localMachines.contains { $0.id == model.selectedHostID }
    }

    private var remoteContainsSelection: Bool {
        remoteMachines.contains { $0.id == model.selectedHostID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.string(.sidebarMachines))
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onAddMachine) {
                    WorkspaceIcon(systemName: "plus")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .workspaceButtonHover()
                .fixedSize()
                .help(L10n.string(.sidebarAddMachine))
                .accessibilityLabel(L10n.string(.sidebarAddMachine))
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .frame(height: 30)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    SidebarScopeHeader(
                        title: L10n.string(.sidebarLocalDevices),
                        count: nil,
                        isCollapsed: localCollapsed,
                        isCollapsible: true,
                        isHighlighted: localContainsSelection,
                        onToggle: { onToggleSection(Self.localSectionKey) }
                    )

                    if !localCollapsed {
                        if localMachines.isEmpty {
                            Button(action: onOpenLocal) {
                                HStack(spacing: 7) {
                                    WorkspaceIcon(systemName: "laptopcomputer")
                                    Text(DevicePlatform.localComputerName).lineLimit(1)
                                    Spacer(minLength: 0)
                                    if localBusy { ProgressView().controlSize(.mini) }
                                }
                                .padding(.horizontal, 8)
                                .frame(height: 28)
                                .contentShape(Rectangle())
                            }
                            .modifier(SidebarRowHighlight())
                            .disabled(localBusy)
                            .help(L10n.string(.sidebarOpenLocalHelp))
                        } else {
                            ForEach(localMachines) { host in
                                SidebarMachineRow(
                                    model: model,
                                    host: host,
                                    isCollapsed: collapsedMachines.contains(host.id),
                                    localHomeDirectory: localHomeDirectory,
                                    onToggle: { onToggleMachine(host.id) },
                                    onSelect: { onSelectMachine(host) },
                                    onOpenLocal: onOpenLocal,
                                    onEdit: onEdit,
                                    onForget: { onForget(host) },
                                    onSystemScreenShare: nil
                                )
                            }
                        }
                    }

                    Divider()
                        .opacity(0.45)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)

                    SidebarScopeHeader(
                        title: L10n.string(.sidebarRemoteDevices),
                        count: remoteDeviceCount > 0 ? remoteDeviceCount : nil,
                        isCollapsed: remoteCollapsed,
                        isCollapsible: remoteDeviceCount > 0,
                        isHighlighted: remoteContainsSelection,
                        onToggle: { onToggleSection(Self.remoteSectionKey) }
                    )

                    if !remoteCollapsed {
                        if remoteDeviceCount == 0 {
                            Button(action: onAddMachine) {
                                HStack(spacing: 6) {
                                    WorkspaceIcon(systemName: "plus.circle")
                                        .font(.system(size: 11))
                                    Text(L10n.string(.sidebarNoRemoteDevices))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 12)
                                .padding(.trailing, 8)
                                .frame(height: 26)
                                .contentShape(Rectangle())
                            }
                            .modifier(SidebarRowHighlight())
                            .help(L10n.string(.sidebarAddMachine))
                        } else {
                            ForEach(remoteMachines) { host in
                                SidebarMachineRow(
                                    model: model,
                                    host: host,
                                    isCollapsed: collapsedMachines.contains(host.id),
                                    localHomeDirectory: localHomeDirectory,
                                    onToggle: { onToggleMachine(host.id) },
                                    onSelect: { onSelectMachine(host) },
                                    onOpenLocal: onOpenLocal,
                                    onEdit: onEdit,
                                    onForget: { onForget(host) },
                                    onSystemScreenShare: { onSystemScreenShare(host) }
                                )
                            }
                            ForEach(discoveredTailscalePeers) { peer in
                                SidebarTailscalePeerRow(
                                    peer: peer,
                                    connectingPeerID: connectingPeerID,
                                    onConnect: { onConnectPeer(peer) }
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 4)
                .background(AppScrollbarStyle())
            }

            Button { onEdit("workspace") } label: {
                HStack(spacing: 6) {
                    WorkspaceIcon(systemName: "plus")
                    Text(L10n.string(.sidebarNewWorkspace))
                    Spacer(minLength: 0)
                    if let host = model.selectedConnection {
                        HostLabelText(connection: host)
                            .lineLimit(1)
                            .font(.caption2)
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .modifier(SidebarRowHighlight())
            .padding(.horizontal, 4)
            .disabled(!model.workspaceSupported || model.isSaving)
        }
    }
}

private struct SidebarMachineRow: View {
    let model: WorkspaceModel
    let host: HostConnection
    let isCollapsed: Bool
    let localHomeDirectory: String
    let onToggle: () -> Void
    let onSelect: () -> Void
    let onOpenLocal: () -> Void
    let onEdit: (String) -> Void
    let onForget: () -> Void
    let onSystemScreenShare: (() -> Void)?

    private var snapshot: WorkspaceHostSnapshot? { model.hosts[host.id] }
    private var workspaces: [RemoteWorkspace] {
        host.id == model.selectedHostID ? model.document.workspaces : snapshot?.document.workspaces ?? []
    }
    private var sessions: [RemoteSession] {
        host.id == model.selectedHostID ? model.sessions : snapshot?.sessions ?? []
    }
    private var toggleLabel: String {
        L10n.string(isCollapsed ? .sidebarExpandMachine : .sidebarCollapseMachine)
    }
    private var displayName: String {
        SidebarDeviceFormatting.sectionScopedName(
            for: host,
            fallbackLocalName: DevicePlatform.localComputerName
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button(action: onToggle) {
                    WorkspaceIcon(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9))
                        .frame(width: 16, height: 28)
                        .contentShape(Rectangle())
                }
                .help(toggleLabel)
                .accessibilityLabel(toggleLabel)

                Button(action: onSelect) {
                    HStack(spacing: 6) {
                        WorkspaceIcon(systemName: host.isLocal ? "laptopcomputer" : "desktopcomputer")
                        Text(displayName)
                            .fontWeight(host.id == model.selectedHostID ? .semibold : .regular)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        MachineStatusIndicator(phase: snapshot?.phase ?? .idle)
                    }
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .help(host.localizedDisplayLabel)
            }
            .padding(.horizontal, 4)
            .modifier(SidebarRowHighlight(selected: model.selectedHostID == host.id && isCollapsed))
            .contextMenu {
                if !host.isLocal, let onSystemScreenShare {
                    Button(L10n.string(.screenSharingSystemAppAction), systemImage: "macwindow", action: onSystemScreenShare)
                    Divider()
                }
                Button(L10n.string(.menuReconnect)) {
                    if host.isLocal { onOpenLocal() }
                    else { Task { await model.refreshHost(host.id) } }
                }
                Button(L10n.string(.sidebarRemoveConnectionEllipsis), role: .destructive, action: onForget)
            }

            if !isCollapsed {
                if snapshot?.phase == .failed {
                    HStack {
                        Text(L10n.string(.sidebarConnectionFailed)).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            if host.isLocal { onOpenLocal() }
                            else { Task { await model.refreshHost(host.id) } }
                        } label: {
                            Text(L10n.string(.commonRetry))
                                .padding(.horizontal, 6)
                                .frame(height: 22)
                                .contentShape(Rectangle())
                        }
                        .workspaceButtonHover(cornerRadius: 5)
                    }
                    .font(.caption2)
                    .padding(.leading, 27)
                    .padding(.trailing, 8)
                    .frame(height: 26)
                    .help(snapshot?.error ?? "")
                }

                ForEach(workspaces) { workspace in
                    SidebarWorkspaceRow(
                        model: model,
                        host: host,
                        workspace: workspace,
                        sessions: sessions,
                        localHomeDirectory: localHomeDirectory,
                        onEdit: onEdit
                    )
                }

                let grouped = Set(workspaces.flatMap { $0.tabs.flatMap(\.sessionIds) })
                if sessions.contains(where: { !grouped.contains($0.id) }) {
                    Button { model.focus(hostID: host.id, workspaceID: nil) } label: {
                        HStack {
                            WorkspaceIcon(systemName: "square.grid.2x2")
                            Text(L10n.string(.sidebarAllTerminals))
                            Spacer()
                            Text("\(sessions.count)")
                        }
                        .foregroundStyle(.secondary)
                        .padding(.leading, 28)
                        .padding(.trailing, 8)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                        .modifier(SidebarRowHighlight(selected: model.selectedHostID == host.id && model.selectedWorkspaceID == nil))
                    }
                }

                if workspaces.isEmpty && sessions.isEmpty && snapshot?.phase == .online {
                    Text(L10n.string(.sidebarNoWorkspaces))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 28)
                        .padding(.vertical, 6)
                }
            }
        }
    }
}

private struct SidebarWorkspaceRow: View {
    let model: WorkspaceModel
    let host: HostConnection
    let workspace: RemoteWorkspace
    let sessions: [RemoteSession]
    let localHomeDirectory: String
    let onEdit: (String) -> Void

    var body: some View {
        let selected = model.selectedHostID == host.id && model.selectedWorkspaceID == workspace.id
        let metadata = SidebarTerminalMetadata.resolveWorkspace(
            workspace: workspace,
            sessions: sessions,
            selectedSessionID: model.selectedHostID == host.id ? model.selectedSessionID : nil,
            rememberedSessionID: model.rememberedSessionID(hostID: host.id, workspace: workspace)
        )
        let displayPath = SidebarTerminalMetadata.displayPath(
            metadata.path,
            homeDirectory: host.isLocal ? localHomeDirectory : nil
        )
        let tooltip = SidebarTerminalMetadata.tooltip(path: metadata.path, gitBranch: metadata.gitBranch)
        Button { model.focus(hostID: host.id, workspaceID: workspace.id) } label: {
            HStack(alignment: .top, spacing: 7) {
                WorkspaceIcon(systemName: "folder")
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(workspace.name)
                            .fontWeight(selected ? .semibold : .regular)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(workspace.tabs.reduce(0) { $0 + $1.sessionIds.count })")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if !displayPath.isEmpty {
                        Text(displayPath)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let branch = metadata.gitBranch {
                        GitBranchBadge(branch: branch)
                            .padding(.top, 1)
                    }
                }
            }
            .padding(.leading, 27)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .modifier(SidebarRowHighlight(selected: selected))
        }
        .contextMenu {
            Button(L10n.string(.sidebarRenameWorkspace)) {
                model.focus(hostID: host.id, workspaceID: workspace.id)
                onEdit("rename-workspace")
            }
            Button(L10n.string(.menuNewTab)) {
                model.focus(hostID: host.id, workspaceID: workspace.id)
                onEdit("quick-tab")
            }
            Button(L10n.string(.sidebarRemoveWorkspaceKeepTerminals)) {
                model.focus(hostID: host.id, workspaceID: workspace.id)
                Task { await model.editWorkspace(id: workspace.id, name: "", remove: true) }
            }
        }
        .help(tooltip)
    }
}

private struct SidebarTailscalePeerRow: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let peer: TailscalePeerDevice
    let connectingPeerID: String?
    let onConnect: () -> Void

    private var onlineColor: Color {
        (terminalTheme.ansi.count > 2 ? terminalTheme.ansi[2].swiftUIColor : Color.green).opacity(0.85)
    }

    var body: some View {
        Button(action: onConnect) {
            HStack(spacing: 6) {
                Color.clear.frame(width: 16, height: 28)
                WorkspaceIcon(systemName: "desktopcomputer")
                Text(peer.displayName).lineLimit(1)
                Spacer(minLength: 0)
                if connectingPeerID == peer.id {
                    ProgressView().controlSize(.mini).frame(width: 14)
                } else {
                    Circle()
                        .fill(peer.online ? onlineColor : Color.secondary.opacity(0.4))
                        .frame(width: 5, height: 5)
                        .frame(width: 14)
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .modifier(SidebarRowHighlight())
        .disabled(connectingPeerID != nil)
        .help(peer.ipv4.map { "\(peer.displayName) · \($0)" } ?? peer.displayName)
    }
}

private struct SidebarTerminalSection: View {
    private static let localSectionKey = "terminals.local"
    private static let remoteSectionKey = "terminals.remote"

    let model: WorkspaceModel
    let partitions: SidebarTerminalPartitions
    let collapsedSections: Set<String>
    let collapsedGroups: Set<String>
    let localHomeDirectory: String
    let onToggleSection: (String) -> Void
    let onToggleGroup: (String) -> Void

    private var localSectionCollapsed: Bool {
        collapsedSections.contains(Self.localSectionKey)
    }

    private var remoteSectionCollapsed: Bool {
        collapsedSections.contains(Self.remoteSectionKey)
    }

    private var localSessionCount: Int {
        partitions.local.reduce(0) { $0 + $1.sessions.count }
    }

    private var remoteSessionCount: Int {
        partitions.remote.reduce(0) { $0 + $1.sessions.count }
    }

    private var localContainsSelectedSession: Bool {
        partitions.local.contains { $0.contains(selectedHostID: model.selectedHostID, selectedSessionID: model.selectedSessionID) }
    }

    private var remoteContainsSelectedSession: Bool {
        partitions.remote.contains { $0.contains(selectedHostID: model.selectedHostID, selectedSessionID: model.selectedSessionID) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.string(.sidebarTerminals))
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                if partitions.totalSessionCount > 0 {
                    Text("\(partitions.totalSessionCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if partitions.isEmpty {
                        Text(L10n.string(.sidebarNoTerminals))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        if !partitions.local.isEmpty {
                            SidebarScopeHeader(
                                title: L10n.string(.sidebarLocalDevices),
                                count: localSessionCount,
                                isCollapsed: localSectionCollapsed,
                                isCollapsible: true,
                                isHighlighted: localContainsSelectedSession,
                                onToggle: { onToggleSection(Self.localSectionKey) }
                            )
                            if !localSectionCollapsed {
                                ForEach(partitions.local) { group in
                                    SidebarTerminalDeviceGroup(
                                        model: model,
                                        group: group,
                                        isCollapsed: collapsedGroups.contains(group.id),
                                        localHomeDirectory: localHomeDirectory,
                                        onToggle: { onToggleGroup(group.id) }
                                    )
                                }
                            }
                        }

                        if !partitions.local.isEmpty && !partitions.remote.isEmpty {
                            Divider()
                                .opacity(0.45)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                        }

                        if !partitions.remote.isEmpty {
                            SidebarScopeHeader(
                                title: L10n.string(.sidebarRemoteDevices),
                                count: remoteSessionCount,
                                isCollapsed: remoteSectionCollapsed,
                                isCollapsible: true,
                                isHighlighted: remoteContainsSelectedSession,
                                onToggle: { onToggleSection(Self.remoteSectionKey) }
                            )
                            if !remoteSectionCollapsed {
                                ForEach(partitions.remote) { group in
                                    SidebarTerminalDeviceGroup(
                                        model: model,
                                        group: group,
                                        isCollapsed: collapsedGroups.contains(group.id),
                                        localHomeDirectory: localHomeDirectory,
                                        onToggle: { onToggleGroup(group.id) }
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 4)
                .background(AppScrollbarStyle())
            }
        }
    }
}

private struct SidebarTerminalDeviceGroup: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let model: WorkspaceModel
    let group: SidebarTerminalGroup
    let isCollapsed: Bool
    let localHomeDirectory: String
    let onToggle: () -> Void

    private var containsSelectedSession: Bool {
        group.contains(selectedHostID: model.selectedHostID, selectedSessionID: model.selectedSessionID)
    }

    private var deviceName: String {
        SidebarDeviceFormatting.sectionScopedName(
            for: group.host,
            fallbackLocalName: DevicePlatform.localComputerName
        )
    }

    private var toggleLabel: String {
        L10n.string(isCollapsed ? .sidebarExpandTerminalGroup : .sidebarCollapseTerminalGroup)
    }

    private var workspaces: [RemoteWorkspace] {
        group.host.id == model.selectedHostID
            ? model.document.workspaces
            : model.hosts[group.host.id]?.document.workspaces ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 4) {
                    WorkspaceIcon(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9))
                        .frame(width: 16, height: 26)
                    HStack(spacing: 6) {
                        WorkspaceIcon(systemName: group.isLocal ? "laptopcomputer" : "desktopcomputer")
                        Text(deviceName)
                            .fontWeight(containsSelectedSession ? .semibold : .regular)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if group.runningCount > 0 {
                            Circle()
                                .fill((terminalTheme.ansi.count > 2 ? terminalTheme.ansi[2].swiftUIColor : Color.green).opacity(0.85))
                                .frame(width: 5, height: 5)
                        }
                        Text("\(group.sessions.count)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(WorkspaceChrome.foreground(for: terminalTheme).opacity(0.06), in: Capsule())
                    }
                    .frame(height: 26)
                }
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .modifier(SidebarRowHighlight(selected: isCollapsed && containsSelectedSession))
            .help("\(group.host.localizedDisplayLabel) · \(toggleLabel)")
            .accessibilityLabel("\(deviceName), \(group.sessions.count), \(toggleLabel)")

            if !isCollapsed {
                ForEach(group.sessions) { session in
                    let matchedWorkspace = workspace(for: session.id)
                    let title = TerminalTabTitle.resolve(session: session, workspace: matchedWorkspace)
                    SidebarTerminalRow(
                        host: group.host,
                        session: session,
                        title: title,
                        workspaceName: matchedWorkspace?.name ?? "—",
                        localHomeDirectory: localHomeDirectory,
                        isSelected: model.selectedHostID == group.host.id && model.selectedSessionID == session.id,
                        onSelect: { model.focus(hostID: group.host.id, sessionID: session.id) }
                    )
                }
            }
        }
    }

    private func workspace(for sessionID: String) -> RemoteWorkspace? {
        TerminalTabTitle.workspace(
            for: sessionID,
            in: workspaces,
            preferredWorkspace: group.host.id == model.selectedHostID ? model.selectedWorkspace : nil
        )
    }
}

private struct SidebarTerminalRow: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let host: HostConnection
    let session: RemoteSession
    let title: String
    let workspaceName: String
    let localHomeDirectory: String
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        let displayPath = SidebarTerminalMetadata.displayPath(
            session.cwd,
            homeDirectory: host.isLocal ? localHomeDirectory : nil
        )
        let branch = SidebarTerminalMetadata.normalizedBranch(session.gitBranch)
        let agent = TerminalAgentIdentity(rawIdentifier: session.agent)
        let tokenBadgeText = TokenUsageFormatter.compactSessionWithContext(session.tokenUsage)
        let activityTime = SessionActivityFormatter.relativeTime(session.lastOutputAt)
        let tooltip = SidebarTerminalMetadata.tooltip(
            path: session.cwd,
            gitBranch: branch,
            hostLabel: host.localizedDisplayLabel,
            workspaceName: workspaceName,
            agentName: agent?.displayName,
            tokenUsage: session.tokenUsage,
            lastOutputAt: session.lastOutputAt
        )
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 7) {
                HStack(spacing: 5) {
                    Group {
                        if let agent {
                            TerminalAgentIconView(identity: agent, selected: isSelected)
                        } else {
                            Image(systemName: "terminal")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isSelected ? WorkspaceChrome.focus(for: terminalTheme) : WorkspaceChrome.foreground(for: terminalTheme).opacity(0.65))
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(width: 14, height: 14)

                    Circle()
                        .fill(
                            session.state == "running"
                                ? (terminalTheme.ansi.count > 2 ? terminalTheme.ansi[2].swiftUIColor : Color.green).opacity(0.85)
                                : session.state == "dormant"
                                    ? (terminalTheme.ansi.count > 3 ? terminalTheme.ansi[3].swiftUIColor : Color.orange).opacity(0.75)
                                    : Color.secondary
                        )
                        .frame(width: 5, height: 5)
                }
                .frame(height: 15)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(title)
                            .fontWeight(isSelected ? .semibold : .regular)
                            .foregroundStyle(session.state.lowercased() == "lost" ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(0)
                        if session.state.lowercased() == "lost" {
                            Text(L10n.string(.terminalSessionStateLost))
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(WorkspaceChrome.foreground(for: terminalTheme).opacity(0.06), in: Capsule())
                        } else if session.state.lowercased() == "dormant" {
                            Text(L10n.string(.terminalSessionStateDormant))
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(WorkspaceChrome.foreground(for: terminalTheme).opacity(0.06), in: Capsule())
                        }
                        if let tokenBadgeText {
                            Spacer(minLength: 2)
                            SidebarTokenUsageBadge(text: tokenBadgeText)
                                .layoutPriority(1)
                        }
                    }
                    if !displayPath.isEmpty {
                        Text(displayPath)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if workspaceName != "—" {
                        Text(workspaceName)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if branch != nil || agent != nil || activityTime != nil {
                        HStack(spacing: 5) {
                            if let branch {
                                GitBranchBadge(branch: branch)
                            }
                            if let agent {
                                Text(agent.displayName)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 2)
                            if let activityTime {
                                Text(activityTime)
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.top, 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .modifier(SidebarRowHighlight(selected: isSelected))
        }
        .help(tooltip)
    }
}

private struct GitBranchBadge: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let branch: String

    private var tint: Color {
        terminalTheme.ansi.count > 4
            ? terminalTheme.ansi[4].swiftUIColor
            : terminalTheme.accent.swiftUIColor
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 8.5, weight: .semibold))
            Text(branch)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(tint.opacity(terminalTheme.isDark ? 0.14 : 0.10), in: Capsule())
        .accessibilityLabel(branch)
    }
}

private struct SidebarTokenUsageBadge: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let text: String

    private var tint: Color {
        terminalTheme.ansi.count > 2
            ? terminalTheme.ansi[2].swiftUIColor
            : terminalTheme.foreground.swiftUIColor
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "chart.bar.fill")
                .font(.system(size: 8, weight: .semibold))
            Text(text)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(tint.opacity(terminalTheme.isDark ? 0.14 : 0.10), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(L10n.string(.tokenUsageCountFormat, text))
    }
}

struct MachineStatusIndicator: View {
    @Environment(\.terminalTheme) private var terminalTheme
    let phase: WorkspaceHostSnapshot.Phase
    var body: some View {
        Group {
            switch phase {
            case .connecting: ProgressView().controlSize(.mini)
            case .online:
                Circle()
                    .fill((terminalTheme.ansi.count > 2 ? terminalTheme.ansi[2].swiftUIColor : Color.green).opacity(0.85))
                    .frame(width: 5, height: 5)
                    .accessibilityLabel(L10n.string(.sidebarStatusConnected))
            case .failed:
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(terminalTheme.ansi.count > 3 ? terminalTheme.ansi[3].swiftUIColor : .orange)
                    .accessibilityLabel(L10n.string(.sidebarConnectionFailed))
            case .idle: Circle().stroke(Color.secondary, lineWidth: 1).frame(width: 5, height: 5).accessibilityLabel(L10n.string(.sidebarStatusDisconnected))
            }
        }.frame(width: 14)
    }
}

struct CompactWorkspaceSidebar: View {
    @Environment(\.terminalTheme) private var terminalTheme
    @AppStorage("workspace.collapsedTerminalGroups") private var collapsedTerminalGroupsJSON = "[]"
    @State private var tailscale = EmbeddedTailscaleManager.shared
    @State private var connectingPeerID: String?
    @State private var forgetting: HostConnection?
    let model: WorkspaceModel
    let local: () -> Void
    let onSystemScreenShare: (HostConnection) -> Void
    let expand: () -> Void
    @Binding var showingActivity: Bool
    let openInbox: () -> Void

    private var devicePartitions: SidebarDevicePartitions {
        SidebarDevicePartitions(connections: model.connections)
    }

    private var terminalPartitions: SidebarTerminalPartitions {
        SidebarTerminalPartitions(connections: model.connections) { host in
            host.id == model.selectedHostID ? model.sessions : model.hosts[host.id]?.sessions ?? []
        }
    }

    private var collapsedTerminalGroups: Set<String> {
        SidebarCollapsedStorage.decode(collapsedTerminalGroupsJSON)
    }

    private var discoveredTailscalePeers: [TailscalePeerDevice] {
        guard tailscale.isRunning else { return [] }
        return tailscale.peers.filter { peer in
            !HostManager.isLocalTailscalePeer(peer) && model.existingConnection(for: peer) == nil
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            Button(action: expand) {
                WorkspaceIcon(systemName: "sidebar.left")
                    .frame(width: 30, height: 26)
                    .contentShape(Rectangle())
            }
            .workspaceButtonHover()
            .help(L10n.string(.sidebarExpandSidebar))
            .accessibilityLabel(L10n.string(.sidebarExpandSidebar))
            CompactActivityButton(model: model, isPresented: $showingActivity, openInbox: openInbox)
            VSplitView {
                ScrollView {
                    VStack(spacing: 4) {
                        if devicePartitions.local.isEmpty {
                            Button(action: local) {
                                WorkspaceIcon(systemName: "laptopcomputer")
                                    .frame(width: 32, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .workspaceButtonHover()
                            .help(L10n.string(.sidebarOpenLocalHelp))
                            .accessibilityLabel(L10n.string(.sidebarOpenLocalLabel))
                            .padding(.vertical, 2)
                        } else {
                            ForEach(devicePartitions.local) { host in
                                compactHostEntry(host)
                            }
                        }

                        if !devicePartitions.remote.isEmpty || !discoveredTailscalePeers.isEmpty {
                            Divider().padding(.vertical, 2)
                        }

                        ForEach(devicePartitions.remote) { host in
                            compactHostEntry(host)
                            Divider()
                        }

                        ForEach(discoveredTailscalePeers) { peer in
                            Button {
                                guard connectingPeerID == nil else { return }
                                connectingPeerID = peer.id
                                Task {
                                    defer { connectingPeerID = nil }
                                    do { _ = try await model.connectTailscalePeer(peer) }
                                    catch { model.error = error.localizedDescription }
                                }
                            } label: {
                                Group {
                                    if connectingPeerID == peer.id {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        WorkspaceIcon(systemName: "desktopcomputer")
                                    }
                                }
                                .frame(width: 32, height: 28)
                            }
                            .modifier(SidebarRowHighlight())
                            .disabled(connectingPeerID != nil)
                            .help(peer.displayName)
                            .accessibilityLabel(peer.displayName)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .background(AppScrollbarStyle())
                }
                .frame(minHeight: 100)

                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(terminalPartitions.ordered) { group in
                            let isCollapsed = collapsedTerminalGroups.contains(group.id)
                            let containsSelected = group.contains(selectedHostID: model.selectedHostID, selectedSessionID: model.selectedSessionID)
                            let toggleLabel = L10n.string(isCollapsed ? .sidebarExpandTerminalGroup : .sidebarCollapseTerminalGroup)
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    collapsedTerminalGroupsJSON = SidebarCollapsedStorage.toggling(group.id, in: collapsedTerminalGroupsJSON)
                                }
                            } label: {
                                WorkspaceIcon(systemName: group.isLocal ? "laptopcomputer" : "desktopcomputer")
                                    .font(.system(size: 11))
                                    .frame(width: 30, height: 24)
                                    .modifier(SidebarRowHighlight(selected: isCollapsed && containsSelected))
                            }
                            .help("\(group.host.localizedDisplayLabel) (\(group.sessions.count)) · \(toggleLabel)")
                            .accessibilityLabel("\(group.host.localizedDisplayLabel), \(group.sessions.count), \(toggleLabel)")

                            if !isCollapsed {
                                let workspaces = group.host.id == model.selectedHostID
                                    ? model.document.workspaces
                                    : model.hosts[group.host.id]?.document.workspaces ?? []
                                ForEach(Array(group.sessions.enumerated()), id: \.element.id) { index, session in
                                    let title = TerminalTabTitle.resolve(
                                        session: session,
                                        workspaces: workspaces,
                                        preferredWorkspace: group.host.id == model.selectedHostID ? model.selectedWorkspace : nil
                                    )
                                    let agent = TerminalAgentIdentity(rawIdentifier: session.agent)
                                    let detail = SidebarTerminalMetadata.tooltip(
                                        path: session.cwd,
                                        gitBranch: session.gitBranch,
                                        hostLabel: group.host.localizedDisplayLabel,
                                        workspaceName: TerminalTabTitle.folderName(from: session.cwd) == title ? nil : title,
                                        agentName: agent?.displayName,
                                        tokenUsage: session.tokenUsage,
                                        lastOutputAt: session.lastOutputAt
                                    )
                                    Button { model.focus(hostID: group.host.id, sessionID: session.id) } label: {
                                        Text("\(index + 1)")
                                            .foregroundStyle(session.state == "running" ? WorkspaceChrome.focus(for: terminalTheme) : Color.secondary)
                                            .frame(width: 30, height: 26)
                                            .modifier(SidebarRowHighlight(selected: model.selectedHostID == group.host.id && model.selectedSessionID == session.id))
                                    }
                                    .help(detail.isEmpty ? "\(group.host.localizedDisplayLabel) · \(title)" : detail)
                                    .accessibilityLabel(title)
                                }
                            }
                            Divider()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .background(AppScrollbarStyle())
                }
                .frame(minHeight: 80)
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, design: .monospaced))
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .alert(
            L10n.string(.sidebarRemoveConnectionTitle),
            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })
        ) {
            Button(L10n.string(.commonCancel), role: .cancel) { forgetting = nil }
            Button(L10n.string(.commonRemove), role: .destructive) {
                if let host = forgetting { model.forget(host.id) }
                forgetting = nil
            }
        } message: {
            Text(L10n.string(.sidebarRemoveConnectionMessage))
        }
    }

    @ViewBuilder
    private func compactHostEntry(_ host: HostConnection) -> some View {
        Button {
            if host.isLocal && model.hosts[host.id]?.phase != .online { local() }
            else { model.selectedHostID = host.id }
        } label: {
            WorkspaceIcon(systemName: host.isLocal ? "laptopcomputer" : "desktopcomputer")
                .frame(width: 32, height: 28)
        }
        .modifier(SidebarRowHighlight(selected: model.selectedHostID == host.id))
        .contextMenu {
            if !host.isLocal {
                Button(L10n.string(.screenSharingSystemAppAction), systemImage: "macwindow") {
                    onSystemScreenShare(host)
                }
                Divider()
            }
            Button(L10n.string(.menuReconnect)) {
                if host.isLocal { local() }
                else { Task { await model.refreshHost(host.id) } }
            }
            Button(L10n.string(.sidebarRemoveConnectionEllipsis), role: .destructive) {
                forgetting = host
            }
        }
        .help(host.localizedDisplayLabel)
        .accessibilityLabel(host.localizedDisplayLabel)

        let workspaces = host.id == model.selectedHostID
            ? model.document.workspaces
            : model.hosts[host.id]?.document.workspaces ?? []
        ForEach(Array(workspaces.enumerated()), id: \.element.id) { index, workspace in
            Button { model.focus(hostID: host.id, workspaceID: workspace.id) } label: {
                Text("\(index + 1)")
                    .frame(width: 30, height: 26)
                    .modifier(SidebarRowHighlight(selected: model.selectedHostID == host.id && model.selectedWorkspaceID == workspace.id))
            }
            .help(workspace.name)
            .accessibilityLabel(workspace.name)
        }
    }
}
