@testable import Limitlesser
import XCTest

final class TreeLayoutEngineTests: XCTestCase {
    private func node(
        _ id: String,
        kind: TreeNodeDTO.NodeKind = .chapter,
        spans: [[Double]] = [[0, 10]]
    ) -> TreeNodeDTO {
        TreeNodeDTO(
            id: id,
            kind: kind,
            refChapterIDs: [],
            title: id,
            oneLiner: "",
            spans: spans,
            blockIDs: []
        )
    }

    private func branch(_ src: String, _ dst: String) -> TreeEdgeDTO {
        TreeEdgeDTO(src: src, dst: dst, kind: .branch, label: "")
    }

    private var sample: TreeDTO {
        TreeDTO(
            kind: "final",
            degraded: false,
            nodes: [
                node("tn-root", kind: .root, spans: []),
                node("tn-1", spans: [[0, 10]]),
                node("tn-2", spans: [[10, 20]]),
                node("tn-3", spans: [[20, 30]]),
            ],
            edges: [
                branch("tn-root", "tn-1"),
                branch("tn-1", "tn-2"),
                branch("tn-root", "tn-3"),
            ]
        )
    }

    func testSpineVerticalOrdersByTime() throws {
        let layout = TreeLayoutEngine.layout(sample, mode: .spine, vertical: true)
        XCTAssertEqual(layout.positions.count, 4)
        let root = try XCTUnwrap(layout.positions["tn-root"])
        let n1 = try XCTUnwrap(layout.positions["tn-1"])
        let n3 = try XCTUnwrap(layout.positions["tn-3"])
        XCTAssertLessThan(root.y, n1.y)
        XCTAssertLessThan(n1.y, n3.y) // main axis follows first-span start
        // the trunk (heaviest path root→tn-1→tn-2) runs straight down one column
        let n2 = try XCTUnwrap(layout.positions["tn-2"])
        XCTAssertEqual(root.x, n1.x, accuracy: 0.5)
        XCTAssertEqual(n1.x, n2.x, accuracy: 0.5)
        // the lighter branch steps off the trunk
        XCTAssertNotEqual(n3.x, root.x)
    }

    func testSpineChainRunsStraight() {
        // A pure chain (every chapter grew out of the previous one) is all
        // trunk — it must render as one straight line, never a staircase.
        let chain = TreeDTO(
            kind: "final",
            degraded: false,
            nodes: [
                node("tn-root", kind: .root, spans: []),
                node("tn-1", spans: [[0, 10]]),
                node("tn-2", spans: [[10, 20]]),
                node("tn-3", spans: [[20, 30]]),
                node("tn-4", spans: [[30, 40]]),
            ],
            edges: [
                branch("tn-root", "tn-1"),
                branch("tn-1", "tn-2"),
                branch("tn-2", "tn-3"),
                branch("tn-3", "tn-4"),
            ]
        )
        let layout = TreeLayoutEngine.layout(chain, mode: .spine, vertical: true)
        let xs = Set(layout.positions.values.map { ($0.x * 10).rounded() })
        XCTAssertEqual(xs.count, 1, "chain must share a single spine column")
    }

    func testSpineHorizontalSwapsAxes() throws {
        let v = TreeLayoutEngine.layout(sample, mode: .spine, vertical: true)
        let h = TreeLayoutEngine.layout(sample, mode: .spine, vertical: false)
        let vRoot = try XCTUnwrap(v.positions["tn-root"])
        let hRoot = try XCTUnwrap(h.positions["tn-root"])
        XCTAssertEqual(vRoot.y, hRoot.x, accuracy: 0.5)
    }

    func testNoOverlappingNodes() {
        let layout = TreeLayoutEngine.layout(sample, mode: .spine, vertical: true)
        let points = Array(layout.positions.values)
        for i in points.indices {
            for j in points.indices where j > i {
                let d = hypot(points[i].x - points[j].x, points[i].y - points[j].y)
                XCTAssertGreaterThan(d, 30, "nodes too close")
            }
        }
    }

    func testRadialFitsContentBounds() throws {
        let layout = TreeLayoutEngine.layout(sample, mode: .radial, vertical: true)
        let root = try XCTUnwrap(layout.positions["tn-root"])
        // children all sit at a real radius from the root
        for id in ["tn-1", "tn-3"] {
            let p = try XCTUnwrap(layout.positions[id])
            XCTAssertGreaterThan(hypot(p.x - root.x, p.y - root.y), 50)
        }
        // the canvas hugs the content instead of a giant theoretical circle
        XCTAssertLessThan(layout.size.width, 800)
        XCTAssertLessThan(layout.size.height, 800)
        for p in layout.positions.values {
            XCTAssertTrue((0 ... layout.size.width).contains(p.x))
            XCTAssertTrue((0 ... layout.size.height).contains(p.y))
        }
    }

    func testRadialLargeGraphKeepsReadableCapsulesApart() {
        var nodes = [node("tn-root", kind: .root, spans: [])]
        var edges: [TreeEdgeDTO] = []
        let branchCount = 29
        let chapterCount = 250
        var tails: [Int: String] = [:]

        for index in 1 ... chapterCount {
            let branchIndex = (index - 1) % branchCount
            let id = "tn-\(index)"
            nodes.append(node(id, spans: [[Double(index), Double(index + 1)]]))
            edges.append(branch(tails[branchIndex] ?? "tn-root", id))
            tails[branchIndex] = id
        }

        let tree = TreeDTO(kind: "final", degraded: false, nodes: nodes, edges: edges)
        let layout = TreeLayoutEngine.layout(tree, mode: .radial, vertical: true)
        let chapterRects = nodes.dropFirst().compactMap { item -> CGRect? in
            guard let position = layout.positions[item.id] else { return nil }
            return CGRect(x: position.x - 75, y: position.y - 29, width: 150, height: 58)
        }

        XCTAssertEqual(chapterRects.count, chapterCount)
        for i in chapterRects.indices {
            for j in chapterRects.indices where j > i {
                XCTAssertFalse(
                    chapterRects[i].intersects(chapterRects[j]),
                    "large radial graph overlaps nodes \(i + 1) and \(j + 1)"
                )
            }
        }
    }

    func testRadialOverviewCollapsesOverlappingHalos() {
        var nodes = [node("tn-root", kind: .root, spans: [])]
        var edges: [TreeEdgeDTO] = []
        let branchCount = 29
        let chapterCount = 247
        var tails: [Int: String] = [:]

        for index in 1 ... chapterCount {
            let branchIndex = (index - 1) % branchCount
            let id = "tn-\(index)"
            nodes.append(node(id, spans: [[Double(index), Double(index + 1)]]))
            edges.append(branch(tails[branchIndex] ?? "tn-root", id))
            tails[branchIndex] = id
        }

        let tree = TreeDTO(kind: "final", degraded: false, nodes: nodes, edges: edges)
        let viewport = CGSize(width: 393, height: 780)
        let layout = TreeLayoutEngine.layout(tree, mode: .radial, vertical: true)
        let initial = TreeViewportPolicy.initialViewport(
            layout: layout,
            mode: .radial,
            vertical: true,
            viewport: viewport,
            rootPosition: layout.positions["tn-root"] ?? .zero
        )
        let scale = TreeViewportPolicy.fitScale(layout: layout, viewport: viewport) * initial.zoom
        let markers = TreeViewportPolicy.overviewMarkers(
            orderedNodeIDs: nodes.map(\.id),
            positions: layout.positions,
            projection: TreeViewportProjection(
                viewport: viewport,
                effectiveScale: scale,
                offset: initial.offset,
                overscan: 0
            )
        )
        let screenRects = markers.map { marker in
            let point = CGPoint(
                x: marker.position.x * scale + initial.offset.width,
                y: marker.position.y * scale + initial.offset.height
            )
            let footprint = TreeViewportPolicy.overviewMarkerScreenFootprint(
                representedNodeCount: marker.representedNodeCount
            )
            return CGRect(
                x: point.x - footprint.width / 2,
                y: point.y - footprint.height / 2,
                width: footprint.width,
                height: footprint.height
            )
        }

        XCTAssertLessThan(markers.count, chapterCount)
        XCTAssertTrue(markers.contains { $0.representedNodeCount > 1 })
        for i in screenRects.indices {
            for j in screenRects.indices where j > i {
                XCTAssertFalse(
                    screenRects[i].intersects(screenRects[j]),
                    "overview halos overlap at marker indexes \(i) and \(j)"
                )
            }
        }
    }

    func testDeepAsymmetricRadialInitialViewportCentersRootAndFramesFirstRing() throws {
        var nodes = [node("tn-root", kind: .root, spans: [])]
        var edges: [TreeEdgeDTO] = []
        let branchLengths = [180] + Array(repeating: 3, count: 11) + Array(repeating: 2, count: 17)
        var nextNodeIndex = 1
        var firstChildID = ""

        for length in branchLengths {
            var parentID = "tn-root"
            for _ in 0 ..< length {
                let id = "tn-\(nextNodeIndex)"
                if firstChildID.isEmpty {
                    firstChildID = id
                }
                nodes.append(node(id, spans: [[Double(nextNodeIndex), Double(nextNodeIndex + 1)]]))
                edges.append(branch(parentID, id))
                parentID = id
                nextNodeIndex += 1
            }
        }

        let tree = TreeDTO(kind: "final", degraded: false, nodes: nodes, edges: edges)
        let viewport = CGSize(width: 393, height: 780)
        let layout = TreeLayoutEngine.layout(tree, mode: .radial, vertical: true)
        let root = try XCTUnwrap(layout.positions["tn-root"])
        let firstChild = try XCTUnwrap(layout.positions[firstChildID])
        let initial = TreeViewportPolicy.initialViewport(
            layout: layout,
            mode: .radial,
            vertical: true,
            viewport: viewport,
            rootPosition: root
        )
        let effectiveScale = TreeViewportPolicy.fitScale(
            layout: layout,
            viewport: viewport
        ) * initial.zoom
        let rootOnScreen = CGPoint(
            x: root.x * effectiveScale + initial.offset.width,
            y: root.y * effectiveScale + initial.offset.height
        )
        let firstChildOnScreen = CGPoint(
            x: firstChild.x * effectiveScale + initial.offset.width,
            y: firstChild.y * effectiveScale + initial.offset.height
        )

        XCTAssertEqual(nodes.count, 248)
        XCTAssertEqual(rootOnScreen.x, viewport.width / 2, accuracy: 0.001)
        XCTAssertEqual(rootOnScreen.y, viewport.height / 2, accuracy: 0.001)
        XCTAssertEqual(
            hypot(firstChildOnScreen.x - rootOnScreen.x, firstChildOnScreen.y - rootOnScreen.y),
            min(viewport.width, viewport.height) * 0.36,
            accuracy: 0.5
        )
    }

    func testOverviewClustersSplitAsZoomRevealsSpace() {
        let positions = [
            "tn-root": CGPoint(x: 0, y: 0),
            "tn-1": CGPoint(x: 20, y: 50),
            "tn-2": CGPoint(x: 40, y: 50),
        ]
        let viewport = CGSize(width: 200, height: 200)
        let ids = ["tn-root", "tn-1", "tn-2"]
        let low = TreeViewportPolicy.overviewMarkers(
            orderedNodeIDs: ids,
            positions: positions,
            projection: TreeViewportProjection(
                viewport: viewport,
                effectiveScale: 1,
                offset: .zero,
                overscan: 0
            )
        )
        let high = TreeViewportPolicy.overviewMarkers(
            orderedNodeIDs: ids,
            positions: positions,
            projection: TreeViewportProjection(
                viewport: viewport,
                effectiveScale: 2,
                offset: .zero,
                overscan: 0
            )
        )

        XCTAssertEqual(low.count, 1)
        XCTAssertEqual(low.first?.representedNodeCount, 2)
        XCTAssertEqual(high.count, 2)
    }

    func testLargeSpineInitialViewportStartsReadableAtRoot() throws {
        var nodes = [node("tn-root", kind: .root, spans: [])]
        var edges: [TreeEdgeDTO] = []
        for index in 1 ... 247 {
            let id = "tn-\(index)"
            nodes.append(node(id, spans: [[Double(index), Double(index + 1)]]))
            edges.append(branch(index == 1 ? "tn-root" : "tn-\(index - 1)", id))
        }

        let tree = TreeDTO(kind: "final", degraded: false, nodes: nodes, edges: edges)
        let viewport = CGSize(width: 393, height: 780)
        let layout = TreeLayoutEngine.layout(tree, mode: .spine, vertical: true)
        let root = try XCTUnwrap(layout.positions["tn-root"])
        let initial = TreeViewportPolicy.initialViewport(
            layout: layout,
            mode: .spine,
            vertical: true,
            viewport: viewport,
            rootPosition: root
        )
        let effectiveScale = TreeViewportPolicy.fitScale(
            layout: layout,
            viewport: viewport
        ) * initial.zoom
        let rootOnScreen = CGPoint(
            x: root.x * effectiveScale + initial.offset.width,
            y: root.y * effectiveScale + initial.offset.height
        )

        XCTAssertGreaterThanOrEqual(effectiveScale, 0.85)
        XCTAssertEqual(rootOnScreen.x, viewport.width / 2, accuracy: 0.001)
        XCTAssertEqual(rootOnScreen.y, 48, accuracy: 0.001)
    }

    func testSemanticZoomUsesNestedOutlinesUntilLabelsAreReadable() {
        let low = TreeViewportPolicy.presentation(effectiveScale: 0.35, hasChildren: true)
        XCTAssertEqual(low.detailOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(low.outlineCount, 3)

        let middle = TreeViewportPolicy.presentation(effectiveScale: 0.65, hasChildren: true)
        XCTAssertEqual(middle.detailOpacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(middle.outlineCount, 3)

        let readable = TreeViewportPolicy.presentation(effectiveScale: 0.85, hasChildren: true)
        XCTAssertEqual(readable.detailOpacity, 1, accuracy: 0.001)
        XCTAssertEqual(readable.outlineCount, 1)

        let hiddenLeaf = TreeViewportPolicy.presentation(effectiveScale: 0.35, hasChildren: false)
        XCTAssertEqual(hiddenLeaf.outlineCount, 2)
    }

    func testViewportCullingTracksContinuousPanTransform() {
        let positions = [
            "left": CGPoint(x: 50, y: 50),
            "right": CGPoint(x: 150, y: 50),
        ]
        let viewport = CGSize(width: 100, height: 100)

        XCTAssertEqual(
            TreeViewportPolicy.visibleNodeIDs(
                positions: positions,
                viewport: viewport,
                effectiveScale: 1,
                offset: .zero,
                overscan: 0
            ),
            ["left"]
        )
        XCTAssertEqual(
            TreeViewportPolicy.visibleNodeIDs(
                positions: positions,
                viewport: viewport,
                effectiveScale: 1,
                offset: CGSize(width: -100, height: 0),
                overscan: 0
            ),
            ["right"]
        )
    }

    func testRootCompensationKeepsOverviewNodeAtScreenScale() {
        let overviewScale: CGFloat = 0.2
        let compensation = TreeViewportPolicy.rootCompensationScale(
            effectiveScale: overviewScale
        )

        XCTAssertEqual(overviewScale * compensation, 1, accuracy: 0.001)
        XCTAssertEqual(
            TreeViewportPolicy.rootCompensationScale(effectiveScale: 2),
            1,
            accuracy: 0.001
        )
    }

    func testLayoutRefreshPreservesViewportScaleAndContentFocus() {
        let oldLayout = TreeLayout(
            positions: ["tn-root": CGPoint(x: 100, y: 100)],
            size: CGSize(width: 200, height: 200),
            contentCenter: CGPoint(x: 100, y: 100)
        )
        let newLayout = TreeLayout(
            positions: ["tn-root": CGPoint(x: 200, y: 150)],
            size: CGSize(width: 400, height: 300),
            contentCenter: CGPoint(x: 200, y: 150)
        )
        let viewport = CGSize(width: 100, height: 100)
        let oldZoom: CGFloat = 2
        let oldOffset = CGSize(width: 10, height: 20)

        let updated = TreeViewportPolicy.viewportAfterLayoutUpdate(
            oldLayout: oldLayout,
            newLayout: newLayout,
            viewport: viewport,
            zoom: oldZoom,
            offset: oldOffset
        )
        let oldEffectiveScale = TreeViewportPolicy.fitScale(
            layout: oldLayout,
            viewport: viewport
        ) * oldZoom
        let newEffectiveScale = TreeViewportPolicy.fitScale(
            layout: newLayout,
            viewport: viewport
        ) * updated.zoom
        let oldCenterOnScreen = CGPoint(
            x: oldLayout.contentCenter.x * oldEffectiveScale + oldOffset.width,
            y: oldLayout.contentCenter.y * oldEffectiveScale + oldOffset.height
        )
        let newCenterOnScreen = CGPoint(
            x: newLayout.contentCenter.x * newEffectiveScale + updated.offset.width,
            y: newLayout.contentCenter.y * newEffectiveScale + updated.offset.height
        )

        XCTAssertEqual(newEffectiveScale, oldEffectiveScale, accuracy: 0.001)
        XCTAssertEqual(newCenterOnScreen.x, oldCenterOnScreen.x, accuracy: 0.001)
        XCTAssertEqual(newCenterOnScreen.y, oldCenterOnScreen.y, accuracy: 0.001)
    }

    func testAppendingToReadableSpineDoesNotMoveVisibleRoot() throws {
        func chain(chapterCount: Int) -> TreeDTO {
            var nodes = [node("tn-root", kind: .root, spans: [])]
            var edges: [TreeEdgeDTO] = []
            for index in 1 ... chapterCount {
                let id = "tn-\(index)"
                nodes.append(node(id, spans: [[Double(index), Double(index + 1)]]))
                edges.append(branch(index == 1 ? "tn-root" : "tn-\(index - 1)", id))
            }
            return TreeDTO(kind: "final", degraded: false, nodes: nodes, edges: edges)
        }

        let viewport = CGSize(width: 393, height: 780)
        let oldLayout = TreeLayoutEngine.layout(
            chain(chapterCount: 247), mode: .spine, vertical: true
        )
        let newLayout = TreeLayoutEngine.layout(
            chain(chapterCount: 248), mode: .spine, vertical: true
        )
        let oldRoot = try XCTUnwrap(oldLayout.positions["tn-root"])
        let newRoot = try XCTUnwrap(newLayout.positions["tn-root"])
        let initial = TreeViewportPolicy.initialViewport(
            layout: oldLayout,
            mode: .spine,
            vertical: true,
            viewport: viewport,
            rootPosition: oldRoot
        )
        let updated = TreeViewportPolicy.viewportAfterLayoutUpdate(
            oldLayout: oldLayout,
            newLayout: newLayout,
            viewport: viewport,
            zoom: initial.zoom,
            offset: initial.offset
        )
        let newScale = TreeViewportPolicy.fitScale(
            layout: newLayout,
            viewport: viewport
        ) * updated.zoom
        let rootOnScreen = CGPoint(
            x: newRoot.x * newScale + updated.offset.width,
            y: newRoot.y * newScale + updated.offset.height
        )

        XCTAssertEqual(newScale, 0.85, accuracy: 0.001)
        XCTAssertEqual(rootOnScreen.x, viewport.width / 2, accuracy: 0.001)
        XCTAssertEqual(rootOnScreen.y, 48, accuracy: 0.001)
    }

    func testGestureTransformComposesPinchAnchorAndPanTranslation() {
        let transform = TreeViewportPolicy.gestureTransform(
            steadyZoom: 2,
            steadyOffset: CGSize(width: 10, height: 20),
            magnification: 1.5,
            translation: CGSize(width: 30, height: -10),
            pinchAnchor: CGPoint(x: 100, y: 100)
        )

        XCTAssertEqual(transform.zoom, 3, accuracy: 0.001)
        XCTAssertEqual(transform.offset.width, -5, accuracy: 0.001)
        XCTAssertEqual(transform.offset.height, -30, accuracy: 0.001)
    }

    func testGestureTransformClampsRunawayZoomAtThePinchAnchor() {
        let transform = TreeViewportPolicy.gestureTransform(
            steadyZoom: 20,
            steadyOffset: CGSize(width: 10, height: 20),
            magnification: 100,
            translation: .zero,
            pinchAnchor: CGPoint(x: 100, y: 100)
        )

        XCTAssertEqual(transform.zoom, 32, accuracy: 0.001)
        XCTAssertEqual(transform.offset.width, -44, accuracy: 0.001)
        XCTAssertEqual(transform.offset.height, -28, accuracy: 0.001)
    }

    func testSpineReservesRoomForOverlayEdges() {
        var edges = [
            branch("tn-root", "tn-1"),
            branch("tn-1", "tn-2"),
            branch("tn-2", "tn-3"),
        ]
        let plain = TreeLayoutEngine.layout(
            TreeDTO(
                kind: "final",
                degraded: false,
                nodes: [
                    node("tn-root", kind: .root, spans: []),
                    node("tn-1", spans: [[0, 10]]),
                    node("tn-2", spans: [[10, 20]]),
                    node("tn-3", spans: [[20, 30]]),
                ],
                edges: edges
            ),
            mode: .spine, vertical: true
        )
        edges.append(TreeEdgeDTO(src: "tn-3", dst: "tn-1", kind: .loopback, label: "back"))
        let withOverlay = TreeLayoutEngine.layout(
            TreeDTO(
                kind: "final",
                degraded: false,
                nodes: [
                    node("tn-root", kind: .root, spans: []),
                    node("tn-1", spans: [[0, 10]]),
                    node("tn-2", spans: [[10, 20]]),
                    node("tn-3", spans: [[20, 30]]),
                ],
                edges: edges
            ),
            mode: .spine, vertical: true
        )
        // arcs + labels bulge right of the nodes — the canvas must be wider
        XCTAssertGreaterThan(withOverlay.size.width, plain.size.width + 200)
        // node positions themselves stay put
        XCTAssertEqual(plain.positions["tn-1"], withOverlay.positions["tn-1"])
    }

    func testDeterministic() {
        let a = TreeLayoutEngine.layout(sample, mode: .spine, vertical: true)
        let b = TreeLayoutEngine.layout(sample, mode: .spine, vertical: true)
        XCTAssertEqual(a, b)
    }
}
