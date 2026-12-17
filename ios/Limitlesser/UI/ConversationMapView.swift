import SwiftUI

private struct ConversationMapRenderState {
    let projection: TreeViewportProjection
    let detailOpacity: CGFloat
    let visibleNodeIDs: Set<String>
    let overviewMarkers: [TreeOverviewMarker]

    var effectiveScale: CGFloat {
        projection.effectiveScale
    }
}

private struct ConversationMapArrowCurve {
    let from: CGPoint
    let control: CGPoint
    let to: CGPoint
}

/// Full-screen pan/zoom mind-map of one recording's conversation tree.
/// Spine mode follows time (portrait ↓ / landscape →); radial mode drops
/// timing for structure-only exploration. Read-only: structure comes from
/// the tree stage; taps open a detail sheet with jump/play actions.
struct ConversationMapView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recordingID: String
    var playback: PlaybackController
    var onOpenChapter: (String) -> Void

    @State private var timeline: TimelineDTO?
    @State private var mode: TreeLayoutMode = .spine
    @State private var selected: TreeNodeDTO?
    @State private var zoom: CGFloat = 1
    @State private var steadyZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var steadyOffset: CGSize = .zero
    @State private var layout = TreeLayout(positions: [:], size: .zero, contentCenter: .zero)
    @State private var isMagnifying = false
    @State private var isDragging = false
    @State private var gestureMagnification: CGFloat = 1
    @State private var gestureTranslation: CGSize = .zero
    @State private var gesturePinchAnchor: CGPoint?
    @State private var deferredTree: TreeDTO?

    var body: some View {
        GeometryReader { geo in
            let vertical = geo.size.height >= geo.size.width
            Group {
                if let tree = timeline?.tree, tree.nodes.count > 1 {
                    map(tree: tree, vertical: vertical, viewport: geo.size)
                } else {
                    emptyState
                }
            }
        }
        .navigationTitle("Map")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            // principal, not primaryAction: a segmented picker inside the
            // trailing glass group renders doubled/clipped capsules.
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $mode) {
                    Text("Spine").tag(TreeLayoutMode.spine)
                    Text("Radial").tag(TreeLayoutMode.radial)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
            }
        }
        .task { await refreshLoop() }
        .sheet(item: $selected) { node in
            nodeSheet(node)
                .presentationDetents([.medium])
        }
    }

    private func refreshLoop() async {
        timeline = model.sync.cachedTimeline(id: recordingID)
        while !Task.isCancelled {
            await model.sync.refreshTimeline(id: recordingID)
            if let cached = model.sync.cachedTimeline(id: recordingID) {
                timeline = cached
            }
            let done = timeline.map { TimelineModel(timeline: $0).allDone } ?? false
            try? await Task.sleep(for: .seconds(done ? 15 : 3))
        }
    }

    // MARK: - canvas

    @ViewBuilder
    private func map(tree: TreeDTO, vertical: Bool, viewport: CGSize) -> some View {
        let fit = TreeViewportPolicy.fitScale(layout: layout, viewport: viewport)
        let effectiveScale = fit * zoom
        let projection = TreeViewportProjection(
            viewport: viewport,
            effectiveScale: effectiveScale,
            offset: offset,
            overscan: 180
        )
        let detailOpacity = TreeViewportPolicy.presentation(
            effectiveScale: effectiveScale, hasChildren: false
        ).detailOpacity
        let visibleNodeIDs = TreeViewportPolicy.visibleNodeIDs(
            positions: layout.positions,
            viewport: viewport,
            effectiveScale: effectiveScale,
            offset: offset,
            overscan: 180
        )
        let overviewMarkers = detailOpacity < 1
            ? TreeViewportPolicy.overviewMarkers(
                orderedNodeIDs: tree.nodes.map(\.id),
                positions: layout.positions,
                projection: projection
            )
            : []
        let renderState = ConversationMapRenderState(
            projection: projection,
            detailOpacity: detailOpacity,
            visibleNodeIDs: visibleNodeIDs,
            overviewMarkers: overviewMarkers
        )
        // The horizontal spine transposes the layout, so overlay arcs must
        // bulge downward (+Y) instead of rightward (+X) to land in the
        // reserved space rather than along the trunk.
        let bendsDown = mode == .spine && !vertical
        ZStack(alignment: .topLeading) {
            if !layout.positions.isEmpty {
                edgeCanvas(
                    tree: tree,
                    layout: layout,
                    bendsDown: bendsDown,
                    renderState: renderState
                )
                markerCanvas(
                    renderState: renderState
                )
                ForEach(tree.nodes.filter { node in
                    node.kind == .root || (detailOpacity > 0 && visibleNodeIDs.contains(node.id))
                }) { node in
                    nodeView(node)
                        .opacity(node.kind == .root ? 1 : detailOpacity)
                        // Keep the root readable at overview scale. Other
                        // nodes become normal-sized interactive capsules as
                        // detail fades in during the live pinch gesture.
                        .scaleEffect(
                            node.kind == .root
                                ? max(effectiveScale, 1)
                                : effectiveScale
                        )
                        .position(
                            projection.project(layout.positions[node.id] ?? .zero)
                        )
                }
                if detailOpacity > 0 {
                    labelCanvas(
                        tree: tree,
                        layout: layout,
                        bendsDown: bendsDown,
                        renderState: renderState,
                        visibleNodeIDs: visibleNodeIDs
                    )
                    .opacity(detailOpacity)
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .clipped()
        .onTapGesture(count: 2) {
            withAnimation(.snappy) {
                recenter(layout: layout, viewport: viewport, vertical: vertical)
            }
        }
        .gesture(panZoomGesture(viewport: viewport, vertical: vertical))
        .overlay(alignment: .bottomLeading) { legend(degraded: tree.degraded) }
        .onAppear { rebuildLayout(tree: tree, viewport: viewport, vertical: vertical) }
        .onChange(of: tree) { _, newTree in
            if isMagnifying || isDragging {
                deferredTree = newTree
            } else {
                refreshLayout(tree: newTree, viewport: viewport, vertical: vertical)
            }
        }
        .onChange(of: mode) { _, _ in
            rebuildLayout(tree: tree, viewport: viewport, vertical: vertical)
        }
        .onChange(of: vertical) { _, _ in
            rebuildLayout(tree: tree, viewport: viewport, vertical: vertical)
        }
        // GeometryReader often reports size zero on the very first appearance
        // — recenter again once the real viewport arrives (and on rotation).
        .onChange(of: viewport) { _, _ in
            recenter(layout: layout, viewport: viewport, vertical: vertical)
        }
    }

    /// Layout is intentionally rebuilt only for graph/mode/orientation
    /// changes. Pinch and pan updates reuse these positions and only change
    /// the inexpensive transform, marker LOD, and viewport culling.
    private func rebuildLayout(tree: TreeDTO, viewport: CGSize, vertical: Bool) {
        let next = TreeLayoutEngine.layout(tree, mode: mode, vertical: vertical)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            deferredTree = nil
            layout = next
            recenter(layout: next, viewport: viewport, vertical: vertical)
        }
    }

    /// Tree stages may publish new snapshots while the map is open. Cache
    /// their new geometry without disturbing the current absolute scale or
    /// focal position. If a snapshot lands mid-gesture, its rebuild is
    /// deferred so the live transform never stalls.
    private func refreshLayout(tree: TreeDTO, viewport: CGSize, vertical: Bool) {
        guard !layout.positions.isEmpty else {
            rebuildLayout(tree: tree, viewport: viewport, vertical: vertical)
            return
        }
        let next = TreeLayoutEngine.layout(tree, mode: mode, vertical: vertical)
        let transform = TreeViewportPolicy.viewportAfterLayoutUpdate(
            oldLayout: layout,
            newLayout: next,
            viewport: viewport,
            zoom: zoom,
            offset: offset
        )
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            layout = next
            zoom = transform.zoom
            steadyZoom = transform.zoom
            offset = transform.offset
            steadyOffset = transform.offset
        }
    }

    /// Fit-and-center the whole tree in the viewport (initial view, mode or
    /// orientation switches, and the double-tap reset).
    private func recenter(layout: TreeLayout, viewport: CGSize, vertical: Bool) {
        let initial = TreeViewportPolicy.initialViewport(
            layout: layout,
            mode: mode,
            vertical: vertical,
            viewport: viewport,
            rootPosition: layout.positions["tn-root"] ?? layout.contentCenter
        )
        zoom = initial.zoom
        steadyZoom = initial.zoom
        offset = initial.offset
        steadyOffset = initial.offset
    }

    private func edgeCanvas(
        tree: TreeDTO,
        layout: TreeLayout,
        bendsDown: Bool,
        renderState: ConversationMapRenderState
    ) -> some View {
        Canvas { ctx, _ in
            let safeScale = max(renderState.effectiveScale, 0.01)
            for edge in tree.edges where
                renderState.visibleNodeIDs.contains(edge.src)
                || renderState.visibleNodeIDs.contains(edge.dst) {
                guard let contentA = layout.positions[edge.src],
                      let contentB = layout.positions[edge.dst] else { continue }
                let a = renderState.projection.project(contentA)
                let b = renderState.projection.project(contentB)
                var path = Path()
                path.move(to: a)
                let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                // Loopbacks/references bulge sideways far enough to clear the
                // node capsules instead of cutting through them.
                let bend: CGFloat = edge.kind == .branch ? 0 : 150 * safeScale
                let control = bendsDown
                    ? CGPoint(x: mid.x, y: mid.y + bend)
                    : CGPoint(x: mid.x + bend, y: mid.y)
                path.addQuadCurve(to: b, control: control)
                let color: Color = switch edge.kind {
                case .branch: .secondary.opacity(0.6)
                case .loopback: .orange
                case .reference: .purple
                }
                switch edge.kind {
                case .branch:
                    ctx.stroke(
                        path,
                        with: .color(color),
                        lineWidth: max(1.5 * safeScale, 0.8)
                    )
                case .loopback:
                    ctx.stroke(
                        path, with: .color(color),
                        style: StrokeStyle(
                            lineWidth: max(2 * safeScale, 1),
                            dash: [6 * safeScale, 4 * safeScale]
                        )
                    )
                case .reference:
                    ctx.stroke(
                        path, with: .color(color),
                        style: StrokeStyle(
                            lineWidth: max(1.5 * safeScale, 0.8),
                            dash: [2 * safeScale, 3 * safeScale]
                        )
                    )
                }
                // Arrowhead pinned onto the curve where it enters the
                // destination capsule, pointing along the curve itself.
                if renderState.detailOpacity > 0.25 {
                    drawArrowhead(
                        ctx,
                        curve: ConversationMapArrowCurve(from: a, control: control, to: b),
                        color: color,
                        scale: safeScale
                    )
                }
            }
        }
    }

    /// At overview scale, all nodes stay visible as inexpensive Canvas
    /// silhouettes. Nearby nodes collapse into one marker rather than
    /// overlapping; its third outline communicates hidden clustered detail.
    private func markerCanvas(renderState: ConversationMapRenderState) -> some View {
        Canvas { ctx, _ in
            let markerOpacity = 1 - renderState.detailOpacity
            guard markerOpacity > 0 else { return }
            let innerSize = TreeViewportPolicy.overviewMarkerInnerScreenSize
            let ringStep = TreeViewportPolicy.overviewMarkerRingStep
            let lineWidth = TreeViewportPolicy.overviewMarkerLineWidth

            for marker in renderState.overviewMarkers {
                let position = renderState.projection.project(marker.position)
                let outlineCount = TreeViewportPolicy.overviewMarkerOutlineCount(
                    representedNodeCount: marker.representedNodeCount
                )
                for ring in 0 ..< outlineCount {
                    let expansion = CGFloat(ring) * ringStep
                    let rect = CGRect(
                        x: position.x - innerSize.width / 2 - expansion,
                        y: position.y - innerSize.height / 2 - expansion,
                        width: innerSize.width + 2 * expansion,
                        height: innerSize.height + 2 * expansion
                    )
                    let alpha = markerOpacity * (ring == outlineCount - 1 ? 0.9 : 0.6)
                    ctx.stroke(
                        Path(roundedRect: rect, cornerRadius: rect.height / 2),
                        with: .color(Color.secondary.opacity(alpha)),
                        lineWidth: lineWidth
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Walks the quad Bézier backwards from its destination and places the
    /// arrowhead ON the curve, at the point where it leaves the destination
    /// capsule (approximated as an ellipse), pointing along the curve — a
    /// straight-ray backoff lands beside the bent curve and floats in space.
    private func drawArrowhead(
        _ ctx: GraphicsContext,
        curve: ConversationMapArrowCurve,
        color: Color,
        scale: CGFloat
    ) {
        let a = curve.from
        let control = curve.control
        let b = curve.to
        let semiWidth = 76 * scale
        let semiHeight = 26 * scale

        func point(at t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(
                x: u * u * a.x + 2 * u * t * control.x + t * t * b.x,
                y: u * u * a.y + 2 * u * t * control.y + t * t * b.y
            )
        }
        func isOutsideCapsule(_ p: CGPoint) -> Bool {
            pow((p.x - b.x) / semiWidth, 2) + pow((p.y - b.y) / semiHeight, 2) > 1
        }

        var tExit: CGFloat = 0.7
        var t: CGFloat = 0.98
        while t > 0.5 {
            if isOutsideCapsule(point(at: t)) {
                tExit = t
                break
            }
            t -= 0.02
        }
        let tip = point(at: tExit)
        let derivative = CGPoint(
            x: 2 * (1 - tExit) * (control.x - a.x) + 2 * tExit * (b.x - control.x),
            y: 2 * (1 - tExit) * (control.y - a.y) + 2 * tExit * (b.y - control.y)
        )
        let length = hypot(derivative.x, derivative.y)
        guard length > 1 else { return }
        let angle = atan2(derivative.y / length, derivative.x / length)
        var path = Path()
        for wing in [angle + .pi * 0.8, angle - .pi * 0.8] {
            path.move(to: tip)
            path.addLine(
                to: CGPoint(
                    x: tip.x + cos(wing) * 8 * scale,
                    y: tip.y + sin(wing) * 8 * scale
                )
            )
        }
        ctx.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(lineWidth: 1.5 * scale, lineCap: .round)
        )
    }

    /// Edge labels live in their own layer ABOVE the nodes, on a backdrop
    /// pill, clamped into the canvas — no more clipped text hiding behind
    /// node capsules.
    private func labelCanvas(
        tree: TreeDTO,
        layout: TreeLayout,
        bendsDown: Bool,
        renderState: ConversationMapRenderState,
        visibleNodeIDs: Set<String>
    ) -> some View {
        Canvas { ctx, size in
            let safeScale = max(renderState.effectiveScale, 0.01)
            for edge in tree.edges where
                edge.kind != .branch && !edge.label.isEmpty
                && (visibleNodeIDs.contains(edge.src) || visibleNodeIDs.contains(edge.dst)) {
                guard let contentA = layout.positions[edge.src],
                      let contentB = layout.positions[edge.dst] else { continue }
                let a = renderState.projection.project(contentA)
                let b = renderState.projection.project(contentB)
                let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                // The curve's apex sits half the bend beside the chord — put
                // the label just outside it, leading-aligned, clear of nodes.
                let apex = bendsDown
                    ? CGPoint(x: mid.x, y: mid.y + 75 * safeScale)
                    : CGPoint(x: mid.x + 75 * safeScale, y: mid.y)
                let resolved = ctx.resolve(
                    Text(edge.label)
                        .font(.system(size: 11 * safeScale))
                        .foregroundStyle(edge.kind == .loopback ? Color.orange : .purple)
                )
                let measured = resolved.measure(
                    in: CGSize(width: 180 * safeScale, height: 60 * safeScale)
                )
                var origin = bendsDown
                    ? CGPoint(x: apex.x - measured.width / 2, y: apex.y + 8 * safeScale)
                    : CGPoint(x: apex.x + 8 * safeScale, y: apex.y - measured.height / 2)
                let margin = 6 * safeScale
                origin.x = min(max(margin, origin.x), size.width - measured.width - margin)
                origin.y = min(max(margin, origin.y), size.height - measured.height - margin)
                let rect = CGRect(origin: origin, size: measured).insetBy(
                    dx: -6 * safeScale,
                    dy: -3 * safeScale
                )
                ctx.fill(
                    Path(roundedRect: rect, cornerRadius: rect.height / 2),
                    with: .color(Color(.systemBackground).opacity(0.75))
                )
                ctx.draw(resolved, at: CGPoint(x: rect.midX, y: rect.midY))
            }
        }
    }

    private func nodeView(_ node: TreeNodeDTO) -> some View {
        Button {
            selected = node
        } label: {
            Text(displayTitle(node))
                .font(node.kind == .root ? .callout.bold() : .caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: 140)
                .background(
                    Capsule().fill(node.kind == .root ? Color.primary : Color(.systemBackground))
                )
                .overlay(Capsule().strokeBorder(.secondary.opacity(0.4)))
                .foregroundStyle(node.kind == .root ? Color(.systemBackground) : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func panZoomGesture(viewport: CGSize, vertical: Bool) -> some Gesture {
        SimultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    isMagnifying = true
                    gestureMagnification = value.magnification
                    gesturePinchAnchor = value.startLocation
                    updateActiveGestureTransform()
                }
                .onEnded { value in
                    gestureMagnification = value.magnification
                    gesturePinchAnchor = value.startLocation
                    updateActiveGestureTransform()
                    isMagnifying = false
                    finishGestureIfEnded(viewport: viewport, vertical: vertical)
                },
            DragGesture()
                .onChanged { value in
                    isDragging = true
                    gestureTranslation = value.translation
                    updateActiveGestureTransform()
                }
                .onEnded { value in
                    gestureTranslation = value.translation
                    updateActiveGestureTransform()
                    isDragging = false
                    finishGestureIfEnded(viewport: viewport, vertical: vertical)
                }
        )
    }

    private func updateActiveGestureTransform() {
        let transform = TreeViewportPolicy.gestureTransform(
            steadyZoom: steadyZoom,
            steadyOffset: steadyOffset,
            magnification: gestureMagnification,
            translation: gestureTranslation,
            pinchAnchor: gesturePinchAnchor
        )
        zoom = transform.zoom
        offset = transform.offset
    }

    private func finishGestureIfEnded(viewport: CGSize, vertical: Bool) {
        guard !isMagnifying, !isDragging else { return }
        steadyZoom = zoom
        steadyOffset = offset
        gestureMagnification = 1
        gestureTranslation = .zero
        gesturePinchAnchor = nil
        if let deferredTree {
            self.deferredTree = nil
            refreshLayout(tree: deferredTree, viewport: viewport, vertical: vertical)
        }
    }

    private func legend(degraded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if degraded {
                Text("Structure detection failed — chronological order")
                    .font(.caption2).foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                Label("branch", systemImage: "minus").font(.caption2)
                Label("loopback", systemImage: "arrow.uturn.backward").font(.caption2)
                    .foregroundStyle(.orange)
                Label("reference", systemImage: "link").font(.caption2)
                    .foregroundStyle(.purple)
            }
        }
        .padding(8)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding()
    }

    // MARK: - node resolution & sheet

    private func chapter(for node: TreeNodeDTO) -> ChapterDTO? {
        guard let timeline else { return nil }
        let chapters = timeline.topics.flatMap(\.chapters)
        return node.refChapterIDs.compactMap { id in chapters.first { $0.id == id } }.first
    }

    private func displayTitle(_ node: TreeNodeDTO) -> String {
        if node.kind == .root {
            return timeline?.recording.title ?? node.title
        }
        return chapter(for: node)?.title ?? node.title
    }

    @ViewBuilder
    private func nodeSheet(_ node: TreeNodeDTO) -> some View {
        let ch = chapter(for: node)
        let connections = (timeline?.tree?.edges ?? []).filter {
            $0.kind != .branch && ($0.src == node.id || $0.dst == node.id)
        }
        NavigationStack {
            List {
                Section {
                    let summary = ch?.summary ?? node.oneLiner
                    if !summary.isEmpty {
                        Text(summary).font(.subheadline)
                    }
                    let spans = mergedSpans(node.spans)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if spans.count > 1 {
                                Text("\(spans.count) visits")
                                    .font(.caption.bold())
                                    .fixedSize()
                            }
                            ForEach(spans.indices, id: \.self) { i in
                                HStack(spacing: 4) {
                                    Image(systemName: "clock")
                                    Text(timeRange(spans[i]))
                                }
                                .font(.caption.monospacedDigit())
                                .fixedSize()
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                    let names = speakerNames(in: node.spans)
                    if !names.isEmpty {
                        Label(names.joined(separator: ", "), systemImage: "person.2")
                            .font(.caption)
                    }
                }
                if !connections.isEmpty {
                    Section("Connections") {
                        ForEach(connections) { edge in
                            Label {
                                connectionText(edge, node: node)
                            } icon: {
                                Image(systemName: connectionIcon(edge, node: node))
                                    .foregroundStyle(
                                        edge.kind == .loopback ? Color.orange : .purple
                                    )
                            }
                            .font(.caption)
                        }
                    }
                }
                Section {
                    Button("Play from here", systemImage: "play.fill") {
                        if let t0 = node.spans.first?.first {
                            playback.playFrom(t0)
                        }
                        selected = nil
                    }
                    if let ch {
                        Button("Open in transcript", systemImage: "text.alignleft") {
                            selected = nil
                            dismiss()
                            onOpenChapter(ch.id)
                        }
                    }
                }
            }
            .navigationTitle(displayTitle(node))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func speakerNames(in spans: [[Double]]) -> [String] {
        guard let timeline else { return [] }
        let tm = TimelineModel(timeline: timeline)
        let labels = timeline.mergedSegments
            .filter { seg in
                spans.contains { $0.count == 2 && seg.t1 > $0[0] && seg.t0 < $0[1] }
            }
            .map(\.speaker)
        var seenLabels: Set<String> = []
        var seenNames: Set<String> = []
        return labels
            .filter { seenLabels.insert($0).inserted }
            .map { tm.speakerLabel($0) }
            .filter { seenNames.insert($0).inserted }
    }

    /// Adjacent visits ("–10:35" straight into "10:35–") are one continuous
    /// stretch of conversation — show them as one span.
    private func mergedSpans(_ spans: [[Double]]) -> [[Double]] {
        let sorted = spans.filter { $0.count == 2 }.sorted { $0[0] < $1[0] }
        var out: [[Double]] = []
        for span in sorted {
            if var last = out.last, span[0] - last[1] <= 1.0 {
                last[1] = max(last[1], span[1])
                out[out.count - 1] = last
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// Colored kind-and-direction verb on its own line, then the bold node
    /// title with the LLM prose after a dash.
    private func connectionText(_ edge: TreeEdgeDTO, node: TreeNodeDTO) -> Text {
        let outgoing = edge.src == node.id
        let otherID = outgoing ? edge.dst : edge.src
        let other = timeline?.tree?.nodes.first { $0.id == otherID }
        let name = other.map(displayTitle) ?? otherID
        let verb = switch (edge.kind, outgoing) {
        case (.loopback, true): String(localized: "Revisits")
        case (.loopback, false): String(localized: "Revisited by")
        case (_, true): String(localized: "References")
        case (_, false): String(localized: "Referenced by")
        }
        let color: Color = edge.kind == .loopback ? .orange : .purple
        let suffix = edge.label.isEmpty ? Text(verbatim: "") : Text(" — \(edge.label)")
        return Text("\(verb)\n").font(.caption2).foregroundStyle(color)
            + Text(name).bold() + suffix
    }

    private func connectionIcon(_ edge: TreeEdgeDTO, node: TreeNodeDTO) -> String {
        let outgoing = edge.src == node.id
        return switch (edge.kind, outgoing) {
        case (.loopback, true): "arrow.uturn.backward"
        case (.loopback, false): "arrow.uturn.forward"
        case (_, true): "link"
        case (_, false): "link.circle"
        }
    }

    private func timeRange(_ span: [Double]) -> String {
        guard span.count == 2 else { return "" }
        func fmt(_ s: Double) -> String {
            let m = Int(s) / 60
            let sec = Int(s) % 60
            return String(format: "%02d:%02d", m, sec)
        }
        return "\(fmt(span[0]))–\(fmt(span[1]))"
    }

    // MARK: - states

    @ViewBuilder
    private var emptyState: some View {
        let treeStage = timeline?.stages.first {
            $0.stage == "tree_final" || $0.stage == "tree_prelim"
        }
        if let treeStage, treeStage.state == "running" || treeStage.state == "pending" {
            ProgressView("Building map…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("No map yet", systemImage: "point.3.connected.trianglepath.dotted")
            } description: {
                Text("The conversation tree is generated from the chapters.")
            } actions: {
                Button("Generate map") {
                    Task {
                        try? await model.api.regenerate(id: recordingID, treeOnly: true)
                        await model.sync.refreshTimeline(id: recordingID)
                        timeline = model.sync.cachedTimeline(id: recordingID)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
