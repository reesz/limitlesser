import CoreGraphics
import Foundation

struct TreeLayout: Equatable {
    var positions: [String: CGPoint]
    var size: CGSize
    /// Center of the NODE extent — excludes the overlay reserve kept free for
    /// arcs/labels, so views can center the tree itself, not the canvas.
    var contentCenter: CGPoint
}

enum TreeLayoutMode {
    case spine, radial
}

struct TreeNodePresentation: Equatable {
    let detailOpacity: CGFloat
    let outlineCount: Int
}

struct TreeViewportTransform: Equatable {
    let zoom: CGFloat
    let offset: CGSize
}

struct TreeOverviewMarker: Equatable {
    let id: String
    let position: CGPoint
    var representedNodeCount: Int
}

struct TreeViewportProjection: Equatable {
    let viewport: CGSize
    let effectiveScale: CGFloat
    let offset: CGSize
    let overscan: CGFloat

    func project(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: point.x * effectiveScale + offset.width,
            y: point.y * effectiveScale + offset.height
        )
    }
}

/// Pure semantic-zoom and viewport decisions. Keeping this independent of
/// SwiftUI lets a gesture update only the cheap transform/culling layer while
/// the graph layout remains unchanged.
enum TreeViewportPolicy {
    private static let detailStartScale: CGFloat = 0.45
    private static let detailEndScale: CGFloat = 0.85
    static let overviewMarkerInnerScreenSize = CGSize(width: 12, height: 7)
    static let overviewMarkerRingStep: CGFloat = 3
    static let overviewMarkerLineWidth: CGFloat = 1.25

    static func overviewMarkerOutlineCount(representedNodeCount: Int) -> Int {
        representedNodeCount > 1 ? 3 : 2
    }

    static func overviewMarkerScreenFootprint(representedNodeCount: Int) -> CGSize {
        let outlineCount = overviewMarkerOutlineCount(
            representedNodeCount: representedNodeCount
        )
        let expansion = 2 * CGFloat(outlineCount - 1) * overviewMarkerRingStep
        return CGSize(
            width: overviewMarkerInnerScreenSize.width + expansion + overviewMarkerLineWidth,
            height: overviewMarkerInnerScreenSize.height + expansion + overviewMarkerLineWidth
        )
    }

    static func presentation(effectiveScale: CGFloat, hasChildren: Bool) -> TreeNodePresentation {
        let progress = min(
            max((effectiveScale - detailStartScale) / (detailEndScale - detailStartScale), 0),
            1
        )
        let outlines = progress < 1 ? (hasChildren ? 3 : 2) : 1
        return TreeNodePresentation(detailOpacity: progress, outlineCount: outlines)
    }

    static func fitScale(layout: TreeLayout, viewport: CGSize) -> CGFloat {
        min(
            viewport.width / max(layout.size.width, 1),
            viewport.height / max(layout.size.height, 1),
            1
        )
    }

    /// Radial mode is a topology overview, while a very long spine is useful
    /// only when its first rows can be read. Both reset behaviors are derived
    /// from the same cached layout so opening and double-tap agree.
    static func initialViewport(
        layout: TreeLayout,
        mode: TreeLayoutMode,
        vertical: Bool,
        viewport: CGSize,
        rootPosition: CGPoint
    ) -> TreeViewportTransform {
        let fit = fitScale(layout: layout, viewport: viewport)
        switch mode {
        case .radial:
            let firstRingRadius = layout.positions.values
                .map { hypot($0.x - rootPosition.x, $0.y - rootPosition.y) }
                .filter { $0 > 0 }
                .min()
            let targetRadius = min(viewport.width, viewport.height) * 0.36
            let ringScale = min(firstRingRadius.map { targetRadius / $0 } ?? fit, 1)
            let effectiveScale = max(fit, ringScale)
            let zoom = fit > 0 ? effectiveScale / fit : 1
            return TreeViewportTransform(
                zoom: zoom,
                offset: CGSize(
                    width: viewport.width / 2 - rootPosition.x * effectiveScale,
                    height: viewport.height / 2 - rootPosition.y * effectiveScale
                )
            )
        case .spine:
            let effectiveScale = max(fit, detailEndScale)
            let zoom = fit > 0 ? effectiveScale / fit : 1
            if vertical {
                return TreeViewportTransform(
                    zoom: zoom,
                    offset: CGSize(
                        width: viewport.width / 2 - rootPosition.x * effectiveScale,
                        height: 48 - rootPosition.y * effectiveScale
                    )
                )
            }
            return TreeViewportTransform(
                zoom: zoom,
                offset: CGSize(
                    width: 48 - rootPosition.x * effectiveScale,
                    height: viewport.height / 2 - rootPosition.y * effectiveScale
                )
            )
        }
    }

    /// At overview scale, many content-space nodes can occupy the same few
    /// screen pixels. Collapse colliding nodes into a stable representative;
    /// its extra outline communicates that zooming will reveal more detail.
    static func overviewMarkers(
        orderedNodeIDs: [String],
        positions: [String: CGPoint],
        projection: TreeViewportProjection
    ) -> [TreeOverviewMarker] {
        let viewport = projection.viewport
        guard projection.effectiveScale > 0,
              viewport.width > 0,
              viewport.height > 0 else { return [] }
        let visible = CGRect(
            x: -projection.overscan,
            y: -projection.overscan,
            width: viewport.width + 2 * projection.overscan,
            height: viewport.height + 2 * projection.overscan
        )
        let clusteredFootprint = overviewMarkerScreenFootprint(representedNodeCount: 2)
        let minimumSeparation = CGSize(
            width: clusteredFootprint.width + 3,
            height: clusteredFootprint.height + 3
        )
        var markers: [TreeOverviewMarker] = []
        var screenPositions: [CGPoint] = []

        for id in orderedNodeIDs where id != "tn-root" {
            guard let position = positions[id] else { continue }
            let projected = projection.project(position)
            guard visible.contains(projected) else { continue }
            if let index = screenPositions.firstIndex(where: { existing in
                abs(existing.x - projected.x) < minimumSeparation.width
                    && abs(existing.y - projected.y) < minimumSeparation.height
            }) {
                markers[index].representedNodeCount += 1
            } else {
                markers.append(
                    TreeOverviewMarker(id: id, position: position, representedNodeCount: 1)
                )
                screenPositions.append(projected)
            }
        }
        return markers
    }

    /// The root is the overview anchor. Keep it at one screen-space scale
    /// while the rest of the graph is compressed, then let it grow normally
    /// once the graph itself reaches full size.
    static func rootCompensationScale(effectiveScale: CGFloat) -> CGFloat {
        1 / max(min(effectiveScale, 1), 0.01)
    }

    /// Compose pinch and pan from one steady baseline. Either gesture can
    /// deliver first without overwriting the other gesture's live component.
    static func gestureTransform(
        steadyZoom: CGFloat,
        steadyOffset: CGSize,
        magnification: CGFloat,
        translation: CGSize,
        pinchAnchor: CGPoint?
    ) -> TreeViewportTransform {
        let zoom = min(max(steadyZoom * magnification, 0.05), 32)
        let appliedMagnification = steadyZoom > 0 ? zoom / steadyZoom : 1
        let magnifiedOffset = if let pinchAnchor {
            CGSize(
                width: pinchAnchor.x
                    - (pinchAnchor.x - steadyOffset.width) * appliedMagnification,
                height: pinchAnchor.y
                    - (pinchAnchor.y - steadyOffset.height) * appliedMagnification
            )
        } else {
            steadyOffset
        }
        return TreeViewportTransform(
            zoom: zoom,
            offset: CGSize(
                width: magnifiedOffset.width + translation.width,
                height: magnifiedOffset.height + translation.height
            )
        )
    }

    /// A live tree refresh can change both the fitted scale and coordinate
    /// bounds. Preserve the user's absolute zoom and the screen position of
    /// the common node nearest their viewport focus instead of following a
    /// moving layout center.
    static func viewportAfterLayoutUpdate(
        oldLayout: TreeLayout,
        newLayout: TreeLayout,
        viewport: CGSize,
        zoom: CGFloat,
        offset: CGSize
    ) -> TreeViewportTransform {
        let oldFit = fitScale(layout: oldLayout, viewport: viewport)
        let newFit = fitScale(layout: newLayout, viewport: viewport)
        guard oldFit > 0, newFit > 0 else {
            return TreeViewportTransform(zoom: zoom, offset: offset)
        }
        let effectiveScale = oldFit * zoom
        let viewportCenter = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        let commonIDs = oldLayout.positions.keys.filter { newLayout.positions[$0] != nil }
        let focusID = commonIDs.min { lhs, rhs in
            guard let a = oldLayout.positions[lhs],
                  let b = oldLayout.positions[rhs] else { return false }
            let aScreen = CGPoint(
                x: a.x * effectiveScale + offset.width,
                y: a.y * effectiveScale + offset.height
            )
            let bScreen = CGPoint(
                x: b.x * effectiveScale + offset.width,
                y: b.y * effectiveScale + offset.height
            )
            return hypot(aScreen.x - viewportCenter.x, aScreen.y - viewportCenter.y)
                < hypot(bScreen.x - viewportCenter.x, bScreen.y - viewportCenter.y)
        }
        let oldFocus = focusID.flatMap { oldLayout.positions[$0] } ?? oldLayout.contentCenter
        let newFocus = focusID.flatMap { newLayout.positions[$0] } ?? newLayout.contentCenter
        let focusOnScreen = CGPoint(
            x: oldFocus.x * effectiveScale + offset.width,
            y: oldFocus.y * effectiveScale + offset.height
        )
        return TreeViewportTransform(
            zoom: effectiveScale / newFit,
            offset: CGSize(
                width: focusOnScreen.x - newFocus.x * effectiveScale,
                height: focusOnScreen.y - newFocus.y * effectiveScale
            )
        )
    }

    static func visibleNodeIDs(
        positions: [String: CGPoint],
        viewport: CGSize,
        effectiveScale: CGFloat,
        offset: CGSize,
        overscan: CGFloat
    ) -> Set<String> {
        guard effectiveScale > 0, viewport.width > 0, viewport.height > 0 else { return [] }
        let visible = CGRect(
            x: -overscan,
            y: -overscan,
            width: viewport.width + 2 * overscan,
            height: viewport.height + 2 * overscan
        )
        let projection = TreeViewportProjection(
            viewport: viewport,
            effectiveScale: effectiveScale,
            offset: offset,
            overscan: overscan
        )
        return Set(positions.compactMap { id, point in
            let projected = projection.project(point)
            return visible.contains(projected) ? id : nil
        })
    }
}

/// Deterministic layout for the conversation tree. No physics: spine mode
/// orders nodes chronologically along the main axis with branch depth on the
/// cross axis; radial mode uses depth rings with angular subtree spans.
enum TreeLayoutEngine {
    private static let rowGap: CGFloat = 72
    private static let colGap: CGFloat = 150
    private static let ringGap: CGFloat = 170
    private static let radialNodePitch: CGFloat = 170
    private static let margin: CGFloat = 60

    static func layout(_ tree: TreeDTO, mode: TreeLayoutMode, vertical: Bool) -> TreeLayout {
        switch mode {
        case .spine: spine(tree, vertical: vertical)
        case .radial: radial(tree)
        }
    }

    // MARK: - shared graph helpers

    private static func children(of tree: TreeDTO) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for edge in tree.edges where edge.kind == .branch {
            out[edge.src, default: []].append(edge.dst)
        }
        let start = starts(of: tree)
        for key in out.keys {
            out[key]?.sort { (start[$0] ?? 0, $0) < (start[$1] ?? 0, $1) }
        }
        return out
    }

    private static func starts(of tree: TreeDTO) -> [String: Double] {
        var out: [String: Double] = [:]
        for node in tree.nodes {
            out[node.id] = node.spans.first?.first ?? 0
        }
        return out
    }

    private static func depths(of tree: TreeDTO, children: [String: [String]]) -> [String: Int] {
        var depth = ["tn-root": 0]
        var stack = ["tn-root"]
        while let nid = stack.popLast() {
            for child in children[nid] ?? [] where depth[child] == nil {
                depth[child] = (depth[nid] ?? 0) + 1
                stack.append(child)
            }
        }
        // orphans (defensive: malformed edges) go to depth 1
        for node in tree.nodes where depth[node.id] == nil {
            depth[node.id] = 1
        }
        return depth
    }

    // MARK: - spine

    private static func spine(_ tree: TreeDTO, vertical: Bool) -> TreeLayout {
        let kids = children(of: tree)
        let start = starts(of: tree)
        // Chronological main-axis order: root first, then by first span start.
        let ordered = tree.nodes
            .filter { $0.id != "tn-root" }
            .sorted { (start[$0.id] ?? 0, $0.id) < (start[$1.id] ?? 0, $1.id) }

        // The trunk — at every node the child with the heaviest subtree —
        // runs straight down column 0 like a real spine. Every other child
        // opens a side column (alternating sides) and its subtree keeps
        // growing outward on that side.
        var weight: [String: Int] = [:]
        func computeWeight(_ nid: String) -> Int {
            if let cached = weight[nid] {
                return cached
            }
            let value = 1 + (kids[nid] ?? []).reduce(0) { $0 + computeWeight($1) }
            weight[nid] = value
            return value
        }
        _ = computeWeight("tn-root")

        var column: [String: Int] = [:]
        var nextSide = 1
        func place(_ nid: String, column col: Int, outward: Int) {
            column[nid] = col
            let branches = kids[nid] ?? []
            guard !branches.isEmpty else { return }
            let trunkChild = branches.min { a, b in
                let wa = weight[a] ?? 1
                let wb = weight[b] ?? 1
                if wa != wb {
                    return wa > wb
                } // heaviest continues the trunk
                let sa = start[a] ?? 0
                let sb = start[b] ?? 0
                if sa != sb {
                    return sa < sb
                } // then the earliest
                return a < b
            }
            for child in branches {
                if child == trunkChild {
                    place(child, column: col, outward: outward)
                } else {
                    var side = outward
                    if side == 0 {
                        side = nextSide
                        nextSide = -nextSide
                    }
                    place(child, column: col + side, outward: side)
                }
            }
        }
        place("tn-root", column: 0, outward: 0)

        var positions: [String: CGPoint] = [:]
        var main: CGFloat = margin
        positions["tn-root"] = CGPoint(x: 0, y: margin)
        var maxCross: CGFloat = 0
        for node in ordered {
            main += rowGap
            let cross = CGFloat(column[node.id] ?? 0) * colGap
            positions[node.id] = CGPoint(x: cross, y: main)
            maxCross = max(maxCross, abs(cross))
        }
        // shift cross axis into positive space
        let offset = maxCross + margin
        for (id, p) in positions {
            positions[id] = CGPoint(x: p.x + offset, y: p.y)
        }
        // Loopback/reference arcs and their labels bulge to the right of the
        // nodes — reserve that room or the canvas clips them and the label
        // clamp shoves text back onto the capsules.
        let overlayReserve: CGFloat = tree.edges.contains { $0.kind != .branch } ? 280 : 0
        var size = CGSize(width: 2 * offset + overlayReserve, height: main + margin)
        var contentCenter = CGPoint(x: offset, y: (main + margin) / 2)
        if !vertical {
            positions = positions.mapValues { CGPoint(x: $0.y, y: $0.x) }
            size = CGSize(width: size.height, height: size.width)
            contentCenter = CGPoint(x: contentCenter.y, y: contentCenter.x)
        }
        return TreeLayout(positions: positions, size: size, contentCenter: contentCenter)
    }

    // MARK: - radial

    private static func radial(_ tree: TreeDTO) -> TreeLayout {
        let kids = children(of: tree)
        let depth = depths(of: tree, children: kids)
        let maxDepth = CGFloat(depth.values.max() ?? 1)
        var leafWeights: [String: Int] = [:]
        func leafCount(_ nid: String) -> Int {
            if let cached = leafWeights[nid] {
                return cached
            }
            let c = kids[nid] ?? []
            let count = c.isEmpty ? 1 : c.reduce(0) { $0 + leafCount($1) }
            leafWeights[nid] = count
            return count
        }
        let totalLeaves = leafCount("tn-root")
        // A fixed inner ring cannot fit a wide root fan-out. Size it from the
        // number of angular leaf slots so even the smallest sibling sectors
        // retain one capsule-width of arc.
        let firstRingRadius = max(
            ringGap,
            CGFloat(totalLeaves) * radialNodePitch / (2 * .pi)
        )
        let radius = firstRingRadius + max(0, maxDepth - 1) * ringGap
        let center = CGPoint(x: radius, y: radius)
        var positions: [String: CGPoint] = ["tn-root": center]

        func place(_ nid: String, from a0: CGFloat, to a1: CGFloat) {
            let c = kids[nid] ?? []
            guard !c.isEmpty else { return }
            let total = CGFloat(c.reduce(0) { $0 + (leafWeights[$1] ?? 1) })
            var angle = a0
            for child in c {
                let span = (a1 - a0) * CGFloat(leafWeights[child] ?? 1) / total
                let mid = angle + span / 2
                let childDepth = CGFloat(depth[child] ?? 1)
                let r = firstRingRadius + max(0, childDepth - 1) * ringGap
                positions[child] = CGPoint(
                    x: center.x + r * cos(mid), y: center.y + r * sin(mid)
                )
                place(child, from: angle, to: angle + span)
                angle += span
            }
        }
        place("tn-root", from: -.pi / 2, to: 3 * .pi / 2)
        // orphans placed on the outermost ring
        var orphanAngle: CGFloat = 0
        for node in tree.nodes where positions[node.id] == nil {
            positions[node.id] = CGPoint(
                x: center.x + radius * cos(orphanAngle),
                y: center.y + radius * sin(orphanAngle)
            )
            orphanAngle += 0.7
        }
        // Size by the actual content bounds, not the theoretical circle — a
        // chain-shaped tree occupies a line, and sizing it as a huge disc
        // forces the initial fit to zoom all the way out.
        let xs = positions.values.map(\.x)
        let ys = positions.values.map(\.y)
        let minX = xs.min() ?? 0
        let maxX = xs.max() ?? 0
        let minY = ys.min() ?? 0
        let maxY = ys.max() ?? 0
        let pad: CGFloat = 90
        let overlayReserve: CGFloat = tree.edges.contains { $0.kind != .branch } ? 240 : 0
        for (id, p) in positions {
            positions[id] = CGPoint(x: p.x - minX + pad, y: p.y - minY + pad)
        }
        return TreeLayout(
            positions: positions,
            size: CGSize(
                width: maxX - minX + 2 * pad + overlayReserve,
                height: maxY - minY + 2 * pad
            ),
            contentCenter: CGPoint(
                x: (maxX - minX) / 2 + pad,
                y: (maxY - minY) / 2 + pad
            )
        )
    }
}
