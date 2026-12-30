import Foundation
import ConnectAPI
import CoreGraphics
import Testing
@testable import MultiPlatformKit

struct PaneLayoutTests {
    @Test func tabletReflowsWithoutLosingFocusOrChangingRemoteTree() throws {
        let tree = try #require(PaneLayout.reconcile(nil, sessions: ["a", "b", "c", "d", "e"]))
        func visible(_ width: CGFloat, _ height: CGFloat, zoomed: Bool = false) -> [String] {
            let area = CGRect(x: 10, y: 20, width: width, height: height)
            let result = tree.tabletPresentation(in: area, focused: "e", zoomed: zoomed)
            let frames = result.geometry(in: area).panes.map(\.rect)
            for (index, frame) in frames.enumerated() {
                #expect(area.contains(frame))
                #expect(!frames.dropFirst(index + 1).contains { frame.intersects($0) })
            }
            return result.sessions
        }
        #expect(visible(320, 780) == ["e"])
        #expect(visible(540, 780) == ["a", "e"])
        #expect(visible(1050, 340) == ["a", "e"])
        #expect(visible(1050, 780) == ["a", "b", "c", "e"])
        #expect(visible(1050, 780, zoomed: true) == ["e"])
        #expect(tree.sessions == ["a", "b", "c", "d", "e"])
    }

    @Test func tabletRotationKeepsTheChosenAxisAndRemoteRatios() throws {
        let tree = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .horizontal)
            .inserting("c", nextTo: "b", axis: .horizontal)
        for width in [720.0, 1046.0] {
            let area = CGRect(x: 0, y: 0, width: width, height: 900)
            let view = tree.tabletPresentation(in: area, focused: "b", zoomed: false)
            let frames = view.geometry(in: area).panes.map(\.rect)
            #expect(frames.allSatisfy { $0.width > 310 })
            #expect(frames[1].minY == frames[2].minY)
            #expect(frames[1].maxX < frames[2].minX)
        }
        #expect(tree.wireNodes.first?.ratio == 0.5)
    }

    @Test func wireRoundTripAndNavigation() throws {
        let tree = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .horizontal)
            .inserting("c", nextTo: "b", axis: .vertical)
        var doc = RemoteWorkspaceDocument()
        doc.paneLayouts = ["tab/dev": tree.wireNodes]
        let decoded = try JSONDecoder().decode(RemoteWorkspaceDocument.self, from: JSONEncoder().encode(doc))
        #expect(PaneLayout.decodeNodes(decoded.paneLayouts?["tab/dev"] ?? []) == tree)
        #expect(tree.neighbor(of: "a", offset: -1) == "c")
        #expect(tree.neighbor(of: "c", offset: 1) == "a")
        #expect(tree.rotatingParent(of: "b").rotatingParent(of: "b") == tree)
        #expect(tree.rotatingParent(of: "b") != tree)
        #expect(tree.swapping("b", "c").sessions == ["a", "c", "b"])
        #expect(PaneLayout.decodeNodes(Array(tree.wireNodes.dropLast())) == nil)
        #expect(PaneLayout.decodeNodes(tree.wireNodes + [.init(id: "d")]) == nil)
        #expect(PaneLayout.decodeNodes([.init(id: "d", axis: "vertical", ratio: 4), .init(id: "a"), .init(id: "b")]) == nil)
    }

    @Test func selectingOutsideSplitShowsThatTerminal() {
        let pair = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .horizontal)
        #expect(pair.visibleSplit(focused: "c", live: ["a","b","c"]) == nil)
        #expect(pair.visibleSplit(focused: "a", live: ["a","b","c"]) == pair)
        #expect(pair.visibleSplit(focused: "a", live: ["a"]) == nil)
    }
    @Test func mixedSplitsPreserveOtherPaneAndRestore() throws {
        let tree = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .horizontal).inserting("c", nextTo: "b", axis: .vertical)
        let restored = try JSONDecoder().decode(PaneLayout.self, from: JSONEncoder().encode(tree))
        #expect(restored == tree)
        let exchanged = tree.swapping("a", "c")
        #expect(exchanged.sessions == ["c", "b", "a"])
        #expect(exchanged.geometry(in: CGRect(x: 0, y: 0, width: 1005, height: 605)).panes.map(\.rect) == tree.geometry(in: CGRect(x: 0, y: 0, width: 1005, height: 605)).panes.map(\.rect))
        let geometry = tree.geometry(in: CGRect(x: 0, y: 0, width: 1005, height: 605))
        #expect(geometry.panes[0].rect == CGRect(x: 0, y: 0, width: 500, height: 605))
        #expect(geometry.panes[1].rect == CGRect(x: 505, y: 0, width: 500, height: 300))
        #expect(geometry.panes[2].rect == CGRect(x: 505, y: 305, width: 500, height: 300))
        let resized = tree.resizing(geometry.dividers[1].id, ratio: 0.7).geometry(in: CGRect(x: 0, y: 0, width: 1005, height: 605))
        #expect(resized.panes[0].rect == geometry.panes[0].rect)
        #expect(resized.panes[1].rect.height == 420)
        #expect(tree.retaining(["a", "c"])?.sessions == ["a", "c"])
        #expect(tree.retaining([]) == nil)
    }
    @Test func reconcileClosedAndNewSessions() {
        let tree = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .vertical)
        #expect(PaneLayout.reconcile(tree, sessions: ["b", "c", "c"])?.sessions == ["b", "c"])
        #expect(tree.inserting("b", nextTo: "a", axis: .horizontal) == tree)
        #expect(tree.inserting("c", nextTo: "missing", axis: .horizontal) == tree)
    }
}


@MainActor struct PaneLayoutRestoreTests {
    @Test func loadingEmptySnapshotCannotEraseSavedNestedLayout() throws {
        let suite = "layout-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "saved-tab"
        let tree = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .horizontal).inserting("c", nextTo: "b", axis: .vertical)
        WorkspacePaneLayoutStore(defaults: defaults).save(tree, key: key)
        let reopened = WorkspacePaneLayoutStore(defaults: defaults)
        reopened.reconcileSnapshot([], key: key, hasLoadedSessions: false, isLoading: false)
        reopened.reconcileSnapshot([], key: key, hasLoadedSessions: false, isLoading: true)
        #expect(reopened.tree(key, sessions: ["a", "b", "c"]) == tree)
        reopened.reconcileSnapshot(["a", "b", "c"], key: key, hasLoadedSessions: true, isLoading: false)
        #expect(WorkspacePaneLayoutStore(defaults: defaults).tree(key, sessions: ["a", "b", "c"]) == tree)
        reopened.reconcileSnapshot([], key: key, hasLoadedSessions: true, isLoading: false)
        #expect(defaults.data(forKey: key) == nil)
    }

    @Test func restoredSplitTreePrunesWithoutForcingUnsplitTabs() throws {
        let suite = "split-tree-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let key = WorkspacePaneLayoutStore.splitKey(hostID: "host-1", workspaceID: "ws-1")
        let tree = PaneLayout.pane("a").inserting("b", nextTo: "a", axis: .horizontal)
        let store = WorkspacePaneLayoutStore(defaults: defaults)
        store.saveSplitTree(tree, key: key)

        // Unsplit tabs ("c", "d") must NOT be injected into the restored split tree.
        let reopened = WorkspacePaneLayoutStore(defaults: defaults)
        let restored = reopened.restoredSplitTree(key: key, liveSessions: ["a", "b", "c", "d"])
        #expect(restored == tree)

        // If only 1 pane from the split survives, collapse back to single-pane (nil).
        let collapsed = reopened.restoredSplitTree(key: key, liveSessions: ["a", "c", "d"])
        #expect(collapsed == nil)

        // Saving a single pane clears persisted split storage.
        reopened.saveSplitTree(.pane("a"), key: key)
        #expect(defaults.data(forKey: key) == nil)
    }
}

struct PaneChromeTests {
    private let area = CGRect(x: 0, y: 0, width: 1000, height: 600)
    private let cell = CGSize(width: 8, height: 18)
    private var tree: PaneLayout { .pane("a").inserting("b", nextTo: "a", axis: .horizontal).inserting("c", nextTo: "b", axis: .vertical) }

    @Test func defaultSinglePaneUsesEntireCanvasAndZoomKeepsMultiPaneBorder() {
        let single = PaneChrome(rect: area, area: area, mode: .auto, multiple: false, gaps: true, outer: true, cell: cell)
        #expect(single.content == area)
        #expect(single.edges.isEmpty)
        let zoomed = PaneChrome(rect: area, area: area, mode: .auto, multiple: true, gaps: true, outer: true, cell: cell)
        #expect(zoomed.edges == .all)
        let zoomWithoutOuter = PaneChrome(rect: area, area: area, mode: .auto, multiple: true, gaps: true, outer: false, cell: cell)
        #expect(zoomWithoutOuter.content == area)
        #expect(zoomWithoutOuter.edges.isEmpty)
        #expect(PaneChrome(rect: area, area: area, mode: .always, multiple: false, gaps: true, outer: true, cell: cell).edges == .all)
    }

    @Test func threePaneIndependentAndSharedBoundaries() {
        let rects = tree.geometry(in: area, gap: 0).panes.map(\.rect)
        #expect(rects == [CGRect(x: 0, y: 0, width: 500, height: 600), CGRect(x: 500, y: 0, width: 500, height: 300), CGRect(x: 500, y: 300, width: 500, height: 300)])
        let separate = rects.map { PaneChrome(rect: $0, area: area, mode: .auto, multiple: true, gaps: true, outer: true, cell: cell) }
        #expect(separate[1].frame.minX - separate[0].frame.maxX == 8)
        #expect(separate[2].frame.minY - separate[1].frame.maxY == 18)
        let shared = rects.map { PaneChrome(rect: $0, area: area, mode: .auto, multiple: true, gaps: false, outer: true, cell: cell) }
        #expect(shared[0].frame.maxX == shared[1].frame.minX)
        #expect(shared[0].frame.maxX == shared[2].frame.minX)
        #expect(shared[1].frame.maxY == shared[2].frame.minY)
        #expect(shared[0].frame.minY > 0) // Inline title cannot be clipped at the window edge.
        for chrome in separate + shared { #expect(area.contains(chrome.content)) }
        let interior = rects.map { PaneChrome(rect: $0, area: area, mode: .auto, multiple: true, gaps: false, outer: false, cell: cell) }
        #expect(interior[0].edges == [.right])
        #expect(interior[1].edges == [.left, .bottom])
        #expect(interior[2].edges == [.left, .top])
    }

    @Test func borderlessCanvasKeepsOnlyRequestedGaps() {
        let rects = tree.geometry(in: area, gap: 0).panes.map(\.rect)
        for rect in rects {
            let seamless = PaneChrome(rect: rect, area: area, mode: .off, multiple: true, gaps: false, outer: true, cell: cell)
            #expect(seamless.content == rect)
            #expect(seamless.edges.isEmpty)
        }
        let spaced = rects.map { PaneChrome(rect: $0, area: area, mode: .off, multiple: true, gaps: true, outer: true, cell: cell) }
        #expect(spaced[1].content.minX - spaced[0].content.maxX == 8)
        #expect(spaced[2].content.minY - spaced[1].content.maxY == 18)
    }
}
