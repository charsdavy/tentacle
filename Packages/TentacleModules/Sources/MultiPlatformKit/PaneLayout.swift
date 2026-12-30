import Foundation
import ConnectAPI
import CoreGraphics
import Observation

public enum PaneSplitAxis: String, Codable, Sendable { case horizontal, vertical }

/// Client presentation state, independent of the lifetime of terminal sessions.
public indirect enum PaneLayout: Codable, Equatable, Sendable {
    case pane(String)
    case split(id: String, axis: PaneSplitAxis, ratio: Double, first: PaneLayout, second: PaneLayout)

    public var sessions: [String] {
        switch self { case .pane(let id): [id]; case .split(_, _, _, let a, let b): a.sessions + b.sessions }
    }
    public func visibleSplit(focused: String?, live: Set<String>) -> PaneLayout? {
        guard let focused, let tree = retaining(live), tree.sessions.count > 1,
              tree.sessions.contains(focused) else { return nil }
        return tree
    }
    public func inserting(_ session: String, nextTo target: String, axis: PaneSplitAxis) -> PaneLayout {
        guard !sessions.contains(session) else { return self }
        switch self {
        case .pane(let id):
            return id == target ? .split(id: UUID().uuidString, axis: axis, ratio: 0.5, first: self, second: .pane(session)) : self
        case .split(let id, let direction, let ratio, let a, let b):
            return .split(id: id, axis: direction, ratio: ratio, first: a.inserting(session, nextTo: target, axis: axis), second: b.inserting(session, nextTo: target, axis: axis))
        }
    }
    public func swapping(_ first: String, _ second: String) -> PaneLayout {
        switch self {
        case .pane(let id): return .pane(id == first ? second : id == second ? first : id)
        case .split(let id, let axis, let ratio, let a, let b):
            return .split(id: id, axis: axis, ratio: ratio, first: a.swapping(first, second), second: b.swapping(first, second))
        }
    }
    public func retaining(_ live: Set<String>) -> PaneLayout? {
        switch self {
        case .pane(let id): return live.contains(id) ? self : nil
        case .split(let id, let axis, let ratio, let a, let b):
            let first = a.retaining(live), second = b.retaining(live)
            if let first, let second { return .split(id: id, axis: axis, ratio: ratio, first: first, second: second) }
            return first ?? second
        }
    }
    public func resizing(_ target: String, ratio: Double) -> PaneLayout {
        switch self {
        case .pane: return self
        case .split(let id, let axis, let old, let a, let b):
            return .split(id: id, axis: axis, ratio: id == target && ratio.isFinite ? min(0.85, max(0.15, ratio)) : old,
                          first: a.resizing(target, ratio: ratio), second: b.resizing(target, ratio: ratio))
        }
    }
    public static func reconcile(_ layout: PaneLayout?, sessions: [String]) -> PaneLayout? {
        var tree = layout?.retaining(Set(sessions))
        for id in sessions where !(tree?.sessions.contains(id) ?? false) {
            if let current = tree, let last = current.sessions.last { tree = current.inserting(id, nextTo: last, axis: .horizontal) }
            else { tree = .pane(id) }
        }
        return tree
    }
    public struct Placement: Identifiable {
        public let id: String
        public let rect: CGRect
    }
    public struct Divider: Identifiable {
        public let id: String
        public let axis: PaneSplitAxis
        public let ratio: Double
        public let area: CGRect
        public let rect: CGRect
    }
    public func geometry(in area: CGRect, gap: Double = 5) -> (panes: [Placement], dividers: [Divider]) {
        switch self {
        case .pane(let id): return ([Placement(id: id, rect: area)], [])
        case .split(let id, let axis, let ratio, let a, let b):
            let horizontal = axis == .horizontal
            let length = horizontal ? area.width : area.height
            let spacing = min(gap, length)
            let firstLength = max(0, length - spacing) * min(0.85, max(0.15, ratio))
            var first = area, second = area, divider = area
            if horizontal {
                first.size.width = firstLength; second.origin.x += firstLength + spacing; second.size.width = max(0, length - firstLength - spacing)
                divider.origin.x += firstLength; divider.size.width = spacing
            } else {
                first.size.height = firstLength; second.origin.y += firstLength + spacing; second.size.height = max(0, length - firstLength - spacing)
                divider.origin.y += firstLength; divider.size.height = spacing
            }
            let left = a.geometry(in: first, gap: gap), right = b.geometry(in: second, gap: gap)
            return (left.panes + right.panes, [Divider(id: id, axis: axis, ratio: ratio, area: area, rect: divider)] + left.dividers + right.dividers)
        }
    }
}

@MainActor @Observable public final class WorkspacePaneLayoutStore {
    private var trees: [String: PaneLayout] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func reconcileSnapshot(_ sessions: [String], key: String, hasLoadedSessions: Bool, isLoading: Bool) {
        guard hasLoadedSessions, !isLoading else { return }
        save(tree(key, sessions: sessions), key: key)
    }
    public static func key(_ model: WorkspaceModel) -> String {
        let parts = [model.selectedHostID ?? "", model.selectedWorkspaceID ?? "", model.selectedTabID ?? ""]
        return "pane-tree." + Data((try? JSONEncoder().encode(parts)) ?? Data()).base64EncodedString()
    }
    public func tree(_ key: String, sessions: [String]) -> PaneLayout? {
        let saved = trees[key] ?? defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PaneLayout.self, from: $0) }
        return PaneLayout.reconcile(saved, sessions: sessions)
    }
    public func save(_ tree: PaneLayout?, key: String) {
        trees[key] = tree
        if let tree, let data = try? JSONEncoder().encode(tree) { defaults.set(data, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
    public func insert(_ session: String, key: String, target: String?, axis: PaneSplitAxis) {
        let saved = trees[key] ?? defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PaneLayout.self, from: $0) }
        let old = saved?.retaining(Set(saved?.sessions.filter { $0 != session } ?? []))
        if let old, let target = target ?? old.sessions.last, old.sessions.contains(target) { save(old.inserting(session, nextTo: target, axis: axis), key: key) }
        else { save(PaneLayout.reconcile(old, sessions: (old?.sessions ?? []) + [session]), key: key) }
    }

    public static func splitKey(hostID: String?, workspaceID: String?) -> String {
        let parts = [hostID ?? "", workspaceID ?? ""]
        return "workspace-split-tree." + Data((try? JSONEncoder().encode(parts)) ?? Data()).base64EncodedString()
    }

    /// Restores a previously saved user split tree pruned to currently live sessions.
    /// Unlike `tree(_:sessions:)`, this never forces unsplit tabs into a multi-pane split.
    public func restoredSplitTree(key: String, liveSessions: [String]) -> PaneLayout? {
        let saved = trees[key] ?? defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PaneLayout.self, from: $0) }
        guard let retained = saved?.retaining(Set(liveSessions)), retained.sessions.count > 1 else {
            return nil
        }
        return retained
    }

    public func saveSplitTree(_ tree: PaneLayout?, key: String) {
        let normalized = (tree?.sessions.count ?? 0) > 1 ? tree : nil
        save(normalized, key: key)
    }
}


/// Pixel equivalent of herdr's pane chrome, separate from the BSP split tree.
public enum PaneBorderMode: String, Sendable {
    case auto, always, off
    public func showsBorders(multiple: Bool) -> Bool { self == .always || (self == .auto && multiple) }
}
public struct PaneChrome {
    public struct Edges: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let top = Self(rawValue: 1)
        public static let bottom = Self(rawValue: 2)
        public static let left = Self(rawValue: 4)
        public static let right = Self(rawValue: 8)
        public static let all: Self = [.top, .bottom, .left, .right]
    }
    public let frame: CGRect
    public let content: CGRect
    public let edges: Edges
    public init(rect: CGRect, area: CGRect, mode: PaneBorderMode, multiple: Bool, gaps: Bool, outer: Bool, cell: CGSize) {
        var edges: Edges = mode.showsBorders(multiple: multiple) ? .all : []
        if !outer {
            if abs(rect.minX - area.minX) < 0.1 { edges.remove(.left) }
            if abs(rect.maxX - area.maxX) < 0.1 { edges.remove(.right) }
            if abs(rect.minY - area.minY) < 0.1 { edges.remove(.top) }
            if abs(rect.maxY - area.maxY) < 0.1 { edges.remove(.bottom) }
        }
        var frame = rect
        if gaps && !edges.isEmpty {
            let left = edges.contains(.left) ? cell.width / 2 : 0
            let right = edges.contains(.right) ? cell.width / 2 : 0
            let top = edges.contains(.top) ? cell.height / 2 : 0
            let bottom = edges.contains(.bottom) ? cell.height / 2 : 0
            frame = CGRect(x: rect.minX + left, y: rect.minY + top, width: max(0, rect.width - left - right), height: max(0, rect.height - top - bottom))
        } else if !edges.isEmpty && outer {
            // Keep outside strokes and inline labels inside the canvas. Internal
            // edges stay exactly on the BSP boundary, so adjacent panes share a line.
            let left = abs(rect.minX - area.minX) < 0.1 ? cell.width / 2 : 0
            let right = abs(rect.maxX - area.maxX) < 0.1 ? cell.width / 2 : 0
            let top = abs(rect.minY - area.minY) < 0.1 ? cell.height / 2 : 0
            let bottom = abs(rect.maxY - area.maxY) < 0.1 ? cell.height / 2 : 0
            frame = CGRect(x: rect.minX + left, y: rect.minY + top, width: max(0, rect.width - left - right), height: max(0, rect.height - top - bottom))
        } else if gaps && mode == .off && multiple {
            if rect.maxX < area.maxX - 0.1 { frame.size.width = max(0, frame.width - cell.width) }
            if rect.maxY < area.maxY - 0.1 { frame.size.height = max(0, frame.height - cell.height) }
        }
        self.edges = edges
        self.frame = frame
        let left = edges.contains(.left) ? cell.width / 2 : 0
        let right = edges.contains(.right) ? cell.width / 2 : 0
        let top = edges.contains(.top) ? cell.height / 2 : 0
        let bottom = edges.contains(.bottom) ? cell.height / 2 : 0
        self.content = CGRect(x: frame.minX + left, y: frame.minY + top, width: max(0, frame.width - left - right), height: max(0, frame.height - top - bottom))
    }
}

extension PaneLayout {
    public var wireNodes: [RemotePaneNode] {
        switch self {
        case .pane(let id): [.init(id: id)]
        case .split(let id, let axis, let ratio, let a, let b):
            [.init(id: id, axis: axis.rawValue, ratio: ratio)] + a.wireNodes + b.wireNodes
        }
    }

    public static func decodeNodes(_ nodes: [RemotePaneNode]) -> PaneLayout? {
        guard nodes.count <= 511 else { return nil }
        var seen = Set<String>()
        var index = 0
        func read(_ depth: Int) -> PaneLayout? {
            guard depth <= 32, index < nodes.count else { return nil }
            let node = nodes[index]
            index += 1
            guard !node.id.isEmpty, seen.insert(node.id).inserted else { return nil }
            guard let raw = node.axis else { return node.ratio == nil ? .pane(node.id) : nil }
            guard let axis = PaneSplitAxis(rawValue: raw), let ratio = node.ratio, (0.15...0.85).contains(ratio),
                  let a = read(depth + 1), let b = read(depth + 1) else { return nil }
            return .split(id: node.id, axis: axis, ratio: ratio, first: a, second: b)
        }
        guard let tree = read(0), index == nodes.count else { return nil }
        return tree
    }

    /// Derive a temporary presentation without rewriting the shared desktop layout.
    public func tabletPresentation(in area: CGRect, focused: String, zoomed: Bool) -> PaneLayout {
        let ids = sessions
        guard ids.contains(focused), ids.count > 1 else { return self }
        let single = PaneLayout.pane(focused)
        guard !zoomed, area.width >= 440, area.height >= 210 else { return single }
        let columns = area.width >= 650 ? 2 : 1
        let rows = area.height >= 440 ? 2 : 1
        let capacity = columns * rows
        guard capacity > 1 else { return single }
        var visible = Array(ids.prefix(capacity))
        if !visible.contains(focused) { visible[visible.count - 1] = focused }
        guard let subset = retaining(Set(visible)) else { return single }
        if subset.geometry(in: area).panes.allSatisfy({ $0.rect.width >= 310 && $0.rect.height >= 200 }) {
            return subset
        }
        // A portrait window or a deep chain of horizontal splits may require reflow.
        func pair(_ left: PaneLayout, _ right: PaneLayout, _ axis: PaneSplitAxis) -> PaneLayout {
            .split(id: "adaptive/" + axis.rawValue + "/" + left.sessions[0], axis: axis, ratio: 0.5, first: left, second: right)
        }
        let items = visible.map(PaneLayout.pane)
        if items.count == 3, case .split(_, let axis, _, let first, let second) = subset {
            // Give three parallel panes equal space when a 50:25:25 split is too tight.
            let nested = first.sessions.count == 2 ? first : second
            if case .split(_, let inner, _, _, _) = nested, inner == axis {
                let enoughRoom = axis == .horizontal ? area.width >= 950 : area.height >= 620
                if enoughRoom {
                    return .split(id: "adaptive/thirds", axis: axis, ratio: 1.0 / 3.0, first: items[0],
                                  second: pair(items[1], items[2], axis))
                }
                // Keep the most recently chosen split axis in the smaller pair.
                let outer: PaneSplitAxis = axis == .horizontal ? .vertical : .horizontal
                if first.sessions.count == 2 {
                    return pair(pair(items[0], items[1], axis), items[2], outer)
                }
                return pair(items[0], pair(items[1], items[2], axis), outer)
            }
        }
        if items.count == 2 { return pair(items[0], items[1], columns == 2 ? .horizontal : .vertical) }
        let right = pair(items[items.count - 2], items[items.count - 1], .vertical)
        let left = items.count == 4 ? pair(items[0], items[1], .vertical) : items[0]
        return pair(left, right, .horizontal)
    }

    public func neighbor(of id: String, offset: Int) -> String? {
        let ids = sessions
        guard ids.count > 1, let index = ids.firstIndex(of: id) else { return nil }
        return ids[(index + offset % ids.count + ids.count) % ids.count]
    }

    public func rotatingParent(of target: String) -> PaneLayout {
        guard case let .split(id, axis, ratio, a, b) = self else { return self }
        if a == .pane(target) || b == .pane(target) {
            return .split(id: id, axis: axis == .horizontal ? .vertical : .horizontal, ratio: ratio, first: a, second: b)
        }
        return .split(id: id, axis: axis, ratio: ratio, first: a.rotatingParent(of: target), second: b.rotatingParent(of: target))
    }

    public var balanced: PaneLayout {
        guard case let .split(id, axis, _, a, b) = self else { return self }
        return .split(id: id, axis: axis, ratio: 0.5, first: a.balanced, second: b.balanced)
    }
}
