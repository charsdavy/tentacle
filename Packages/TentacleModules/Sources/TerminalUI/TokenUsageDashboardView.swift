import SwiftUI
import Charts
import TentacleKit
import ConnectAPI
import MultiPlatformKit

public enum TokenUsageRange: Int, CaseIterable, Identifiable, Sendable {
    case sevenDays = 7
    case thirtyDays = 30
    case ninetyDays = 90
    case allTime = 0

    public var id: Int { rawValue }

    public var labelKey: L10nKey {
        switch self {
        case .sevenDays: .tokenUsageRange7d
        case .thirtyDays: .tokenUsageRange30d
        case .ninetyDays: .tokenUsageRange90d
        case .allTime: .tokenUsageRangeAll
        }
    }
}

private enum TokenUsageChartMetric: String, CaseIterable, Identifiable {
    case tokens
    case cost

    var id: String { rawValue }

    var labelKey: L10nKey {
        switch self {
        case .tokens: .tokenUsageMetricTokens
        case .cost: .tokenUsageMetricCost
        }
    }
}

public struct TokenUsageDashboardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(LightTerminalThemePreset.storageKey) private var lightThemeRaw = LightTerminalThemePreset.standard.rawValue
    @AppStorage(DarkTerminalThemePreset.storageKey) private var darkThemeRaw = DarkTerminalThemePreset.standard.rawValue

    public let model: WorkspaceModel
    public let initialHostID: String?
    public let onClose: (() -> Void)?

    @State private var selectedHostID: String?
    @State private var selectedRange: TokenUsageRange = .thirtyDays
    @State private var chartMetric: TokenUsageChartMetric = .tokens
    @State private var scopeState = TokenUsageHostScopeState()
    @State private var isLoading = false
    @State private var reloadToken = 0

    public init(
        model: WorkspaceModel,
        initialHostID: String? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.model = model
        self.initialHostID = initialHostID
        self.onClose = onClose
    }

    private var effectiveHostID: String? {
        if let selectedHostID, model.connections.contains(where: { $0.id == selectedHostID }) {
            return selectedHostID
        }
        if let initialHostID, model.connections.contains(where: { $0.id == initialHostID }) {
            return initialHostID
        }
        if let current = model.selectedHostID, model.connections.contains(where: { $0.id == current }) {
            return current
        }
        return model.connections.first?.id
    }

    private var selectedConnection: HostConnection? {
        guard let hostID = effectiveHostID else { return nil }
        return model.connections.first { $0.id == hostID }
    }

    private var displayedUsage: RemoteHostTokenUsage? {
        scopeState.displayedUsage(for: effectiveHostID)
    }

    private var liveAgentSessions: [RemoteSession] {
        guard let hostID = effectiveHostID else { return [] }
        return model.liveTokenUsageSessions(for: hostID)
    }

    private var effectiveWorkspaces: [RemoteWorkspace] {
        guard let hostID = effectiveHostID else { return [] }
        return model.workspaces(for: hostID)
    }

    private var resolvedIsDark: Bool {
        switch AppAppearance.resolve(appearanceRaw) {
        case .dark: return true
        case .light: return false
        case .system: return colorScheme == .dark
        }
    }

    private var activeTheme: TerminalTheme {
        TerminalTheme.resolved(
            isDark: resolvedIsDark,
            lightPreset: LightTerminalThemePreset.resolve(lightThemeRaw),
            darkPreset: DarkTerminalThemePreset.resolve(darkThemeRaw)
        )
    }

    private var surfaceBackground: Color {
        #if os(macOS)
        activeTheme.background.swiftUIColor
        #else
        activeTheme.sidebarBackground.swiftUIColor
        #endif
    }

    private var cardBackground: Color {
        activeTheme.surfaceBackground.swiftUIColor
    }

    private var cardBorder: Color {
        activeTheme.foreground.swiftUIColor.opacity(activeTheme.isDark ? 0.11 : 0.08)
    }

    private var chromeDividerColor: Color {
        activeTheme.foreground.swiftUIColor.opacity(activeTheme.isDark ? 0.12 : 0.10)
    }

    private var hairlineWidth: CGFloat {
        1 / max(displayScale, 1)
    }

    private var warningColor: Color {
        activeTheme.ansi.count > 3 ? activeTheme.ansi[3].swiftUIColor : .orange
    }

    private var costColor: Color {
        activeTheme.ansi.count > 2 ? activeTheme.ansi[2].swiftUIColor : .green
    }

    private var primaryInk: Color {
        activeTheme.foreground.swiftUIColor
    }

    public var body: some View {
        Group {
            #if os(iOS)
            NavigationStack {
                mainContent
                    .scrollContentBackground(.hidden)
                    .background(surfaceBackground.ignoresSafeArea())
                    .navigationTitle(L10n.string(.tokenUsageTitle))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarBackground(surfaceBackground, for: .navigationBar)
                    .toolbarBackground(.visible, for: .navigationBar)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(L10n.string(.commonDone)) {
                                close()
                            }
                        }
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                reloadToken += 1
                            } label: {
                                if isLoading {
                                    ProgressView()
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .disabled(isLoading)
                            .accessibilityLabel(L10n.string(.commonRefresh))
                        }
                    }
            }
            #else
            VStack(spacing: 0) {
                macHeaderBar
                chromeDivider
                mainContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .scrollContentBackground(.hidden)
                chromeDivider
                macFooterBar
            }
            .background(surfaceBackground.ignoresSafeArea())
            #endif
        }
        .tint(activeTheme.accent.swiftUIColor)
        #if os(macOS)
        .frame(minWidth: 660, idealWidth: 740, minHeight: 560, idealHeight: 740)
        #endif
        .onAppear {
            if selectedHostID == nil {
                selectedHostID = initialHostID ?? model.selectedHostID ?? model.connections.first?.id
            }
        }
        .task(id: "\(effectiveHostID ?? "")|\(selectedRange.rawValue)|\(reloadToken)") {
            await loadUsage()
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        if effectiveHostID == nil {
            emptyState(
                icon: "desktopcomputer.trianglebadge.exclamationmark",
                title: L10n.string(.tokenUsageNoHostTitle),
                description: L10n.string(.tokenUsageNoHostDescription)
            )
        } else if scopeState.isUnsupported {
            emptyState(
                icon: "arrow.triangle.2.circlepath.circle",
                title: L10n.string(.tokenUsageUnsupportedTitle),
                description: L10n.string(.tokenUsageUnsupportedDescription)
            )
        } else if isLoading && displayedUsage == nil {
            VStack(spacing: 12) {
                ProgressView()
                Text(L10n.string(.tokenUsageLoading))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage = scopeState.errorMessage, displayedUsage == nil {
            ContentUnavailableView {
                Label(L10n.string(.tokenUsageTitle), systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button(L10n.string(.commonRetry)) {
                    reloadToken += 1
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let usage = displayedUsage {
            dashboardContent(usage)
        } else {
            emptyState(
                icon: "chart.bar.xaxis",
                title: L10n.string(.tokenUsageEmptyTitle),
                description: L10n.string(.tokenUsageEmptyDescription)
            )
        }
    }

    #if os(macOS)
    private var chromeDivider: some View {
        Rectangle()
            .fill(chromeDividerColor)
            .frame(height: hairlineWidth)
    }

    private var macHeaderBar: some View {
        HStack(spacing: 12) {
            Text(L10n.string(.tokenUsageTitle))
                .font(.headline)
                .foregroundStyle(primaryInk)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private var macFooterBar: some View {
        HStack(spacing: 10) {
            hostControl
            Button {
                reloadToken += 1
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(isLoading)
            .help(L10n.string(.commonRefresh))
            .accessibilityLabel(L10n.string(.commonRefresh))

            Spacer()

            Button(L10n.string(.commonDone)) {
                close()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
    #endif

    private func close() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func hostIconName(for connection: HostConnection?) -> String {
        connection?.isLocal == true ? "laptopcomputer" : "desktopcomputer"
    }

    @ViewBuilder
    private var hostControl: some View {
        if model.connections.count > 1 {
            hostPickerMenu
                #if os(macOS)
                .fixedSize()
                #endif
        } else if let selectedConnection {
            Label(selectedConnection.localizedDisplayLabel, systemImage: hostIconName(for: selectedConnection))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func hostMenuButton(_ conn: HostConnection) -> some View {
        Button {
            selectedHostID = conn.id
        } label: {
            HStack {
                Label(conn.localizedDisplayLabel, systemImage: hostIconName(for: conn))
                if conn.id == effectiveHostID {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private var hostPickerMenu: some View {
        let partitions = SidebarDevicePartitions(connections: model.connections)
        return Menu {
            if !partitions.local.isEmpty && !partitions.remote.isEmpty {
                Section(L10n.string(.sidebarLocalDevices)) {
                    ForEach(partitions.local) { conn in
                        hostMenuButton(conn)
                    }
                }
                Section(L10n.string(.sidebarRemoteDevices)) {
                    ForEach(partitions.remote) { conn in
                        hostMenuButton(conn)
                    }
                }
            } else {
                ForEach(model.connections) { conn in
                    hostMenuButton(conn)
                }
            }
        } label: {
            Label(
                selectedConnection?.localizedDisplayLabel ?? L10n.string(.tokenUsageHostLabel),
                systemImage: hostIconName(for: selectedConnection)
            )
            .font(.subheadline)
        }
    }

    private func dashboardContent(_ data: RemoteHostTokenUsage) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerControls

                if let errorMessage = scopeState.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(warningColor)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(10)
                    .background(cardBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
                }

                summaryGrid(data)

                if !liveAgentSessions.isEmpty {
                    liveSessionsCard
                }

                if data.totals.totalTokens == 0 && data.today.totalTokens == 0 {
                    VStack(spacing: 8) {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text(L10n.string(.tokenUsageEmptyTitle))
                            .font(.headline)
                        Text(L10n.string(.tokenUsageEmptyDescription))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                    .padding(.horizontal, 16)
                    .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
                } else {
                    dailyChartCard(data)
                    agentBreakdownCard(data)
                    if let models = data.byModel, !models.isEmpty {
                        modelBreakdownCard(data, models: models)
                    }
                    dailyHistoryCard(data)
                    costDisclaimerFooter(data)
                }
            }
            .padding(16)
        }
    }

    private var headerControls: some View {
        HStack(spacing: 12) {
            #if os(iOS)
            if model.connections.count > 1 {
                hostPickerMenu
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else if let selectedConnection {
                Label(selectedConnection.localizedDisplayLabel, systemImage: hostIconName(for: selectedConnection))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            #endif

            Picker(L10n.string(.tokenUsageDailyTrend), selection: $selectedRange) {
                ForEach(TokenUsageRange.allCases) { range in
                    Text(L10n.string(range.labelKey)).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private func summaryGrid(_ data: RemoteHostTokenUsage) -> some View {
        let todayCost = TokenUsageCostEstimator.resolvedTodayCost(for: data)
        let totalCost = TokenUsageCostEstimator.resolvedTotalCost(for: data)
        let activeDayCount = max(1, data.daily.filter { $0.totalTokens > 0 }.count)
        let dailyAvgCost = totalCost / Double(activeDayCount)
        let columns = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
        ]
        return LazyVGrid(columns: columns, spacing: 10) {
            kpiCard(
                title: L10n.string(.tokenUsageToday),
                value: TokenUsageFormatter.compactCount(data.today.totalTokens),
                detail: String(format: L10n.string(.tokenUsageSessionCountFormat), data.today.sessionCount),
                accent: activeTheme.accent.swiftUIColor
            )
            kpiCard(
                title: "\(L10n.string(.tokenUsageTotal)) (\(L10n.string(selectedRange.labelKey)))",
                value: TokenUsageFormatter.compactCount(data.totals.totalTokens),
                detail: String(format: L10n.string(.tokenUsageSessionCountFormat), data.totals.sessionCount),
                accent: primaryInk
            )
            kpiCard(
                title: L10n.string(.tokenUsageTodayCost),
                value: TokenUsageFormatter.costUSD(todayCost),
                detail: L10n.string(.tokenUsageCountFormat, TokenUsageFormatter.compactCount(data.today.totalTokens)),
                accent: costColor
            )
            kpiCard(
                title: "\(L10n.string(.tokenUsageTotalCost)) (\(L10n.string(selectedRange.labelKey)))",
                value: TokenUsageFormatter.costUSD(totalCost),
                detail: data.totals.totalTokens > 0
                    ? String(format: L10n.string(.tokenUsageDailyAverageFormat), TokenUsageFormatter.costUSD(dailyAvgCost))
                    : "USD",
                accent: costColor
            )
            kpiCard(
                title: "\(L10n.string(.tokenUsageInput)) / \(L10n.string(.tokenUsageOutput))",
                value: "\(TokenUsageFormatter.compactCount(data.totals.inputTokens)) / \(TokenUsageFormatter.compactCount(data.totals.outputTokens))",
                detail: L10n.string(.tokenUsageInput) + " · " + L10n.string(.tokenUsageOutput),
                accent: primaryInk
            )
            kpiCard(
                title: L10n.string(.tokenUsageCacheRead),
                value: TokenUsageFormatter.compactCount(data.totals.cacheReadTokens),
                detail: data.totals.cacheWriteTokens > 0
                    ? "\(L10n.string(.tokenUsageCacheWrite)): \(TokenUsageFormatter.compactCount(data.totals.cacheWriteTokens))"
                    : L10n.string(.tokenUsageCacheRead),
                accent: primaryInk
            )
        }
    }

    private func kpiCard(title: String, value: String, detail: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(.title3, design: .monospaced, weight: .semibold))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private var liveSessionsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.string(.tokenUsageLiveSessions))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(String(format: L10n.string(.tokenUsageActiveCountFormat), liveAgentSessions.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(liveAgentSessions) { session in
                if let usage = session.tokenUsage {
                    let identity = TerminalAgentIdentity(rawIdentifier: session.agent)
                    let title = TerminalTabTitle.resolve(session: session, workspaces: effectiveWorkspaces)
                    HStack(spacing: 10) {
                        if let identity {
                            TerminalAgentIconView(identity: identity, selected: true, size: 16)
                        } else {
                            Image(systemName: "terminal")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                if let modelName = usage.model, !modelName.isEmpty {
                                    Text(modelName)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            if let ctx = usage.contextTokens, ctx > 0 {
                                HStack(spacing: 6) {
                                    if let window = usage.contextWindow, window > 0,
                                       let pct = TokenUsageFormatter.contextPercent(usage) {
                                        ProgressView(value: Double(min(ctx, window)), total: Double(window))
                                            .tint(pct >= 80 ? warningColor : agentColor(for: session.agent ?? ""))
                                            .frame(width: 56)
                                        Text("\(TokenUsageFormatter.compactCount(ctx))/\(TokenUsageFormatter.compactCount(window)) (\(pct)%)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.85)
                                    } else {
                                        Text("\(L10n.string(.tokenUsageContext)) \(TokenUsageFormatter.compactCount(ctx))")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(TokenUsageFormatter.compactCount(usage.totalTokens))
                                .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                                .foregroundStyle(.primary)
                            if let sessionCost = TokenUsageCostEstimator.estimatedCost(for: usage, agent: session.agent),
                               sessionCost > 0 {
                                Text("~\(TokenUsageFormatter.costUSD(sessionCost))")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(costColor)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(14)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private struct ChartBarPoint: Identifiable {
        let id: String
        let date: Date
        let agent: String
        let agentName: String
        let tokens: Int64
        let costUSD: Double

        func value(for metric: TokenUsageChartMetric) -> Double {
            switch metric {
            case .tokens: Double(tokens)
            case .cost: costUSD
            }
        }
    }

    private func chartPoints(from daily: [RemoteDailyTokenUsage]) -> [ChartBarPoint] {
        var points: [ChartBarPoint] = []
        for day in daily {
            guard let date = Self.dayDateFormatter.date(from: day.date) else { continue }
            if day.byAgent.isEmpty {
                continue
            }
            for ag in day.byAgent where ag.totalTokens > 0 {
                let name = TerminalAgentIdentity(rawIdentifier: ag.agent)?.displayName ?? ag.agent
                points.append(ChartBarPoint(
                    id: "\(day.date)-\(ag.agent)",
                    date: date,
                    agent: ag.agent,
                    agentName: name,
                    tokens: ag.totalTokens,
                    costUSD: TokenUsageCostEstimator.resolvedDailyAgentCost(for: ag)
                ))
            }
        }
        return points
    }

    private func dailyChartCard(_ data: RemoteHostTokenUsage) -> some View {
        let points = chartPoints(from: data.daily)
        let activeAgents = data.byAgent.map(\.agent)
        let activeMetric = chartMetric

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(L10n.string(.tokenUsageDailyTrend))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Picker(L10n.string(.tokenUsageDailyTrend), selection: $chartMetric) {
                    ForEach(TokenUsageChartMetric.allCases) { metric in
                        Text(L10n.string(metric.labelKey)).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 140)
            }

            if !activeAgents.isEmpty {
                HStack(spacing: 10) {
                    ForEach(activeAgents, id: \.self) { agent in
                        let name = TerminalAgentIdentity(rawIdentifier: agent)?.displayName ?? agent
                        HStack(spacing: 4) {
                            Circle()
                                .fill(agentColor(for: agent))
                                .frame(width: 7, height: 7)
                            Text(name)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
            }

            if points.isEmpty {
                Text(L10n.string(.tokenUsageEmptyTitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                Chart(points) { point in
                    BarMark(
                        x: .value(L10n.string(.tokenUsageChartDateAxis), point.date, unit: .day),
                        y: .value(L10n.string(activeMetric == .cost ? .tokenUsageMetricCost : .tokenUsageMetricTokens), point.value(for: activeMetric))
                    )
                    .foregroundStyle(agentColor(for: point.agent))
                    .cornerRadius(3)
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                            .foregroundStyle(Color.secondary.opacity(0.25))
                        AxisValueLabel {
                            if let doubleValue = value.as(Double.self) {
                                Text(
                                    activeMetric == .cost
                                        ? TokenUsageFormatter.compactCostUSD(doubleValue)
                                        : TokenUsageFormatter.compactCount(Int64(doubleValue))
                                )
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: selectedRange == .sevenDays ? 7 : 6)) { value in
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                            .font(.system(size: 10))
                    }
                }
                .frame(height: 180)
            }
        }
        .padding(14)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private func agentBreakdownCard(_ data: RemoteHostTokenUsage) -> some View {
        let total = max(1, data.totals.totalTokens)
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string(.tokenUsageByAgent))
                .font(.subheadline.weight(.semibold))

            ForEach(data.byAgent) { item in
                let identity = TerminalAgentIdentity(rawIdentifier: item.agent)
                let ratio = Double(item.totalTokens) / Double(total)
                let percent = Int((ratio * 100.0).rounded())
                let agentCost = TokenUsageCostEstimator.resolvedAgentCost(for: item)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if let identity {
                            TerminalAgentIconView(identity: identity, selected: true, size: 16)
                        }
                        Text(identity?.displayName ?? item.agent)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(String(format: L10n.string(.tokenUsageSessionCountFormat), item.sessionCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        HStack(spacing: 6) {
                            Text(TokenUsageFormatter.costUSD(agentCost))
                                .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                                .foregroundStyle(costColor)
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Text("\(TokenUsageFormatter.compactCount(item.totalTokens)) (\(percent)%)")
                                .font(.system(.caption, design: .monospaced, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(agentColor(for: item.agent))
                                .frame(width: max(4, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 6)

                    HStack(spacing: 12) {
                        metricChip(L10n.string(.tokenUsageInput), item.inputTokens)
                        if item.cacheReadTokens > 0 {
                            metricChip(L10n.string(.tokenUsageCacheRead), item.cacheReadTokens)
                        }
                        if item.cacheWriteTokens > 0 {
                            metricChip(L10n.string(.tokenUsageCacheWrite), item.cacheWriteTokens)
                        }
                        metricChip(L10n.string(.tokenUsageOutput), item.outputTokens)
                    }
                }
                .padding(.vertical, 4)

                if item.id != data.byAgent.last?.id {
                    Divider()
                }
            }
        }
        .padding(14)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private func modelBreakdownCard(_ data: RemoteHostTokenUsage, models: [RemoteModelTokenUsage]) -> some View {
        let totalCost = TokenUsageCostEstimator.resolvedTotalCost(for: data)
        let totalTokens = max(1, data.totals.totalTokens)
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string(.tokenUsageByModel))
                .font(.subheadline.weight(.semibold))

            ForEach(models) { item in
                let ratio: Double = {
                    if totalCost > 0 && item.priced {
                        return min(1.0, max(0.0, item.estimatedCostUsd / totalCost))
                    }
                    return min(1.0, max(0.0, Double(item.totalTokens) / Double(totalTokens)))
                }()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(item.model)
                            .font(.system(.subheadline, design: .monospaced, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        HStack(spacing: 6) {
                            if item.priced {
                                Text(TokenUsageFormatter.costUSD(item.estimatedCostUsd))
                                    .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                                    .foregroundStyle(costColor)
                            } else {
                                Text(L10n.string(.tokenUsageUnpriced))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(warningColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(warningColor.opacity(0.12), in: Capsule())
                            }
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Text(TokenUsageFormatter.compactCount(item.totalTokens))
                                .font(.system(.caption, design: .monospaced, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(item.priced ? costColor.opacity(0.85) : warningColor.opacity(0.6))
                                .frame(width: max(4, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 5)

                    HStack(spacing: 12) {
                        metricChip(L10n.string(.tokenUsageInput), item.inputTokens)
                        if item.cacheReadTokens > 0 {
                            metricChip(L10n.string(.tokenUsageCacheRead), item.cacheReadTokens)
                        }
                        if item.cacheWriteTokens > 0 {
                            metricChip(L10n.string(.tokenUsageCacheWrite), item.cacheWriteTokens)
                        }
                        metricChip(L10n.string(.tokenUsageOutput), item.outputTokens)
                    }
                }
                .padding(.vertical, 4)

                if item.id != models.last?.id {
                    Divider()
                }
            }
        }
        .padding(14)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private func metricChip(_ label: String, _ value: Int64) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(TokenUsageFormatter.compactCount(value))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
        }
    }

    private func dailyHistoryCard(_ data: RemoteHostTokenUsage) -> some View {
        let activeDays = data.daily.filter { $0.totalTokens > 0 }.reversed()
        return VStack(alignment: .leading, spacing: 10) {
            Text(L10n.string(.tokenUsageDailyHistory))
                .font(.subheadline.weight(.semibold))

            ForEach(Array(activeDays)) { day in
                HStack(alignment: .center, spacing: 10) {
                    Text(day.date)
                        .font(.system(.caption, design: .monospaced, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 84, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(day.byAgent) { ag in
                                let name = TerminalAgentIdentity(rawIdentifier: ag.agent)?.displayName ?? ag.agent
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(agentColor(for: ag.agent))
                                        .frame(width: 6, height: 6)
                                    Text("\(name) \(TokenUsageFormatter.compactCount(ag.totalTokens))")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.05), in: Capsule())
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 8) {
                        Text(TokenUsageFormatter.compactCount(day.totalTokens))
                            .font(.system(.caption, design: .monospaced, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(TokenUsageFormatter.costUSD(TokenUsageCostEstimator.resolvedDailyCost(for: day)))
                            .font(.system(.caption, design: .monospaced, weight: .semibold))
                            .foregroundStyle(costColor)
                            .frame(minWidth: 54, alignment: .trailing)
                    }
                }
                .padding(.vertical, 2)

                if day.id != activeDays.last?.id {
                    Divider()
                }
            }
        }
        .padding(14)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private func costDisclaimerFooter(_ data: RemoteHostTokenUsage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.string(.tokenUsageCostDisclaimer))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            if let unpriced = data.totals.unpricedTokens, unpriced > 0 {
                Text(String(format: L10n.string(.tokenUsageUnpricedNoticeFormat), TokenUsageFormatter.compactCount(unpriced)))
                    .font(.caption2)
                    .foregroundStyle(warningColor)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private func emptyState(icon: String, title: String, description: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(description)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func agentColor(for agent: String) -> Color {
        switch agent.lowercased() {
        case "claude":
            colorScheme == .dark
                ? Color(red: 0.91, green: 0.55, blue: 0.42)
                : Color(red: 0.85, green: 0.47, blue: 0.34)
        case "codex":
            colorScheme == .dark
                ? Color(red: 0.28, green: 0.78, blue: 0.65)
                : Color(red: 0.12, green: 0.60, blue: 0.49)
        case "agy":
            Color(red: 0.259, green: 0.522, blue: 0.957)
        case "grok":
            colorScheme == .dark
                ? Color(red: 0.78, green: 0.81, blue: 0.88)
                : Color(red: 0.22, green: 0.25, blue: 0.32)
        default:
            activeTheme.accent.swiftUIColor
        }
    }

    private func loadUsage() async {
        guard let hostID = effectiveHostID else {
            scopeState.prepareForLoad(hostID: nil)
            return
        }
        if model.supportsTokenUsage(for: hostID) == false {
            scopeState.markUnsupported(for: hostID)
            return
        }
        scopeState.prepareForLoad(hostID: hostID)
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await model.fetchHostTokenUsage(hostID: hostID, days: selectedRange.rawValue)
            guard !Task.isCancelled, effectiveHostID == hostID else { return }
            if !scopeState.applySuccess(result, for: hostID) {
                scopeState.applyFailure(
                    L10n.string(.errorHostIdentityMismatch),
                    isUnsupported: false,
                    for: hostID
                )
            }
        } catch {
            guard !Task.isCancelled, effectiveHostID == hostID else { return }
            let message = error.localizedDescription
            let unsupported = message.localizedCaseInsensitiveContains("Unknown route") || message.contains("404")
            scopeState.applyFailure(message, isUnsupported: unsupported, for: hostID)
        }
    }

    private static let dayDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}
