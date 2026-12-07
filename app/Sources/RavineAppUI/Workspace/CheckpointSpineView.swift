import AppKit
import RavineAppCore
import RavineClient
import SwiftUI
import UniformTypeIdentifiers

/// A computer's grain bench (`mac-app-design-v3`): 58pt across the workspace, its checkpoints on
/// a rail at the top, the five strata of its record below them across its whole time, those of
/// the computers it was forked from at the left, and the open receipt held between two Clay
/// calipers, edited in place:
///
/// - A click on a checkpoint `#B` opens the receipt that ends at `#B`; a Shift-click opens the
///   receipt from the last node clicked to `#B`.
/// - A drag from anywhere outside the calipers sweeps out a new receipt, node to node.
/// - A drag on either caliper (within 6.5pt) moves that end; past the other end, the two swap.
/// - A drag between the calipers slides the receipt whole, one checkpoint at a time.
/// - A drag let go of far above or below the bench changes nothing, and so does one cancelled
///   by Escape or by the checkpoints changing under it.
/// - Pointing at the bench shows the timing needle and the time under it in the left cap.
/// - A lens other than Record dims every stratum but the one it reads.
///
/// The left cap holds the computer's aperture, live or of the receipt, and what the bench
/// shows; the right cap the actions of what is shown.
struct CheckpointSpineView: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    /// The lens shown; the store's lens of the computer when nil.
    var activeLens: ComputerLens? = nil
    /// Opens a line of the record, from a particle of the aperture or a click in a stratum.
    var onJumpToLine: (@MainActor (UInt64) -> Void)? = nil
    /// Narrows the record to a kind, from the aperture's chamber.
    var onFilterKind: (@MainActor (ApertureParticleKind) -> Void)? = nil
    /// Opens the create-checkpoint popover from the keyboard (`T`).
    var takeCheckpointTrigger: UUID? = nil

    @State private var hovered: SpineTarget?
    /// The part of the open receipt under the pointer, when no drag is on.
    @State private var hoverGrip: SpineGrip?
    /// Where the pointer is across the plot, for the timing needle.
    @State private var pointerX: CGFloat?
    /// The node last clicked without Shift, and the scope that click opened: a Shift-click
    /// stretches from it only while that scope is still the one shown.
    @State private var anchor: SpineAnchor?
    @State private var drag: SpineDrag?
    /// True while SwiftUI holds the active drag gesture; resets to false if the gesture's view is
    /// torn down mid-drag without calling `onEnded`.
    @GestureState private var gestureActive = false
    /// Watches for Escape while a drag is on.
    @State private var escapeMonitor = SpineEscapeMonitor()
    /// The cursor this view last set, so it is put back to the arrow once and only once.
    @State private var cursor: SpineCursor?
    @State private var showsPicker = false
    @State private var createRequest: SpineCreateRequest?
    @State private var forkRequest: SpineForkRequest?
    @State private var restoreRequest: DestructiveConfirmation?
    @State private var exportRequest: SpineExportRequest?
    @State private var fileExport = ReceiptExport()
    /// The width of the whole bench, for its narrow caps.
    @State private var width: CGFloat = 0
    /// The last resolved checkpoint head for this computer in this history, held across the brief
    /// window where `computer.lastCheckpoint` updates ahead of the checkpoint list refresh.
    @State private var rememberedHead: RememberedSpineHead?
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale

    static func ancestry(computer: ComputerRow, checkpoints: [CheckpointRow], rememberedHead: UInt64? = nil) -> SpineAncestry {
        SpineAncestry(
            checkpoints: checkpoints, head: computer.lastCheckpoint, base: computer.parentCheckpoint,
            rememberedHead: rememberedHead)
    }

    static func accessibilityValue(scope: ComputerScope, ancestry: SpineAncestry) -> String {
        switch scope {
        case .live:
            return ancestry.activeHead.map { "Live, since #\($0)" } ?? "Live"
        case .receipt(let span):
            let base = "Receipt \(span.spanText)"
            guard ancestry.hasOffBranch else { return base }
            if ancestry.isHead(span.to) { return "\(base), current" }
            if ancestry.isOffBranch(span.to) { return "\(base), earlier branch" }
            return base
        }
    }

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id)
        let history = store.projection?.history
        let remembered = rememberedHead.flatMap { $0.computer == computer.id && $0.history == history ? $0.head : nil }
        let ancestry = Self.ancestry(computer: computer, checkpoints: checkpoints, rememberedHead: remembered)
        let knownHead: RememberedSpineHead? = if !ancestry.headPending, let head = ancestry.activeHead {
            RememberedSpineHead(history: history, computer: computer.id, head: head)
        } else {
            nil
        }
        let narrow = width > 0 && width < DesignTokens.Layout.narrowBreakpoint

        HStack(spacing: 0) {
            SpineLeftCap(
                store: store, computer: computer, scope: scope, readout: readout(checkpoints: checkpoints),
                onOpenPicker: { showsPicker = true },
                onJumpToLine: onJumpToLine, onFilterKind: onFilterKind)
                .frame(width: narrow ? DesignTokens.Layout.spineLeftCapNarrowWidth : DesignTokens.Layout.spineLeftCapWidth)
            Hairline(vertical: true)
            plot(checkpoints, ancestry: ancestry)
                .frame(minWidth: 80, maxWidth: .infinity)
                .layoutPriority(1)
            Hairline(vertical: true)
            rightCap(checkpoints, history: history)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(height: DesignTokens.Layout.spineHeight)
        .background(palette.e0, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Hairline() }
        .clipped()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { new in
            if abs(new - width) > 0.5 { width = new }
        }
        // On the container, so `+N` in the plot and the picker in the cap open the same list.
        .popover(isPresented: $showsPicker, arrowEdge: .bottom) {
            SpinePicker(store: store, computer: computer, checkpoints: checkpoints, ancestry: ancestry) { showsPicker = false }
        }
        .onChange(of: takeCheckpointTrigger) { _, trigger in
            guard trigger != nil else { return }
            createRequest = SpineCreateRequest(history: history)
        }
        .onChange(of: knownHead, initial: true) { _, next in
            if let next { rememberedHead = next }
        }
        .onChange(of: computer.id) { _, id in
            if rememberedHead?.computer != id { rememberedHead = knownHead }
        }
        .onChange(of: history) { _, next in
            if rememberedHead?.history != next { rememberedHead = knownHead }
            fileExport.reset()
        }
        .onChange(of: scope) {
            if anchor?.scope != scope { anchor = nil }
            forkRequest = nil
            restoreRequest = nil
            exportRequest = nil
            fileExport.reset()
        }
        .onDisappear {
            drag = nil
            escapeMonitor.stop()
            hoverGrip = nil
            pointerX = nil
            pointCursor(nil)
            fileExport.reset()
        }
    }

    // MARK: Plot

    private func plot(_ checkpoints: [CheckpointRow], ancestry: SpineAncestry) -> some View {
        GeometryReader { geometry in
            let layout = SpineLayout(width: geometry.size.width, count: checkpoints.count, origin: computer.parentCheckpoint)
            let line = SpineLine(layout: layout, checkpoints: checkpoints, base: computer.parentCheckpoint, ancestry: ancestry)
            let bench = SpineBench(store: store, computer: computer, line: line, width: geometry.size.width)
            ZStack(alignment: .topLeading) {
                GrainBenchLayerView(content: benchContent(bench, line: line))
                    .frame(width: geometry.size.width, height: DesignTokens.Layout.spineHeight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                SpineScale(bench: bench, line: line)
                    .frame(width: geometry.size.width, height: DesignTokens.Layout.spineHeight)
                    .allowsHitTesting(false)
                canvas(checkpoints: checkpoints, ancestry: ancestry, line: line, bench: bench)
                    .frame(width: geometry.size.width, height: DesignTokens.Layout.spineHeight)
                if layout.hiddenCount > 0 {
                    // Its own slot at the left of the rail, which no node uses.
                    let label = layout.hiddenCount == 1 ? "1 earlier checkpoint" : "\(layout.hiddenCount) earlier checkpoints"
                    Button {
                        showsPicker = true
                    } label: {
                        Text(verbatim: "+\(layout.hiddenCount)")
                            .font(.ravineMono(.small, weight: .medium))
                    }
                    .buttonStyle(ActionButtonStyle(role: .ghost, compact: true))
                    .focusEffectDisabled()
                    .frame(width: layout.overflowWidth - 4, height: SpineBench.railHeight)
                    .help(label)
                    .accessibilityLabel(label)
                }
            }
        }
        .frame(height: DesignTokens.Layout.spineHeight)
    }

    /// What the grain bench draws: the grain, the lens, the calipers of the receipt shown or
    /// being dragged, and the needle under the pointer.
    private func benchContent(_ bench: SpineBench, line: SpineLine) -> GrainBenchContent {
        let held = drag.flatMap { $0.isHeld ? $0 : nil }
        let shown = SpineDrag.shown(held, scope: scope)
        let caliper = line.region(of: shown).flatMap { region -> GrainCaliper? in
            guard line.isShown(region.end) else { return nil }
            return GrainCaliper(a: line.x(region.start), b: line.x(region.end), isHeld: held != nil)
        }
        let lens = activeLens ?? store.lens(of: computer.id)
        var content = GrainBenchContent(
            sources: bench.sources, grainVersion: bench.grainVersion, axis: bench.axis, style: .spine,
            isLive: bench.isLive, liveEndX: bench.liveEndX, caliper: caliper, needleX: pointerX,
            nowX: bench.isLive ? bench.liveEndX : nil)
        content.emphasizedStrata = GrainBenchStyle.emphasizedStrata(for: lens)
        content.verifyFailX = bench.verifyFailX
        return content
    }

    /// What the left cap says while the pointer is on the bench: the receipt a drag would open,
    /// the checkpoint pointed at, or the time under the needle.
    private func readout(checkpoints: [CheckpointRow]) -> SpineCapReadout? {
        if let preview = drag.flatMap({ $0.isHeld ? $0.preview : nil }) {
            return SpineCapReadout(title: "Receipt", value: preview.spanText)
        }
        if let hovered {
            let id = hovered.checkpointId
            let time = WorkspaceScoping.checkpoint(id, store: store).map { WorkspaceFormat.clock(WorkspaceFormat.date(ns: $0.createdAtNs)) }
            return SpineCapReadout(title: "Checkpoint", value: "#\(id)" + (time.map { " · \($0)" } ?? ""))
        }
        guard let x = pointerX, let ns = lastAxisMeta?.resolvedAxis().time(at: x) else { return nil }
        return SpineCapReadout(title: "Time", value: WorkspaceFormat.clock(WorkspaceFormat.date(ns: ns)))
    }

    /// The axis and live-end bounds last drawn, for the readout.
    @State private var lastAxisMeta: SpineBench.AxisMeta?

    private func canvas(checkpoints: [CheckpointRow], ancestry: SpineAncestry, line: SpineLine, bench: SpineBench) -> some View {
        let layout = line.layout
        // The open receipt's region, when its end is on the line: only then can it be grabbed.
        let open = line.region(of: scope).flatMap { line.isShown($0.end) ? $0 : nil }
        let held = drag.flatMap { $0.isHeld ? $0 : nil }
        let shown = SpineDrag.shown(held, scope: scope)
        let picture = SpinePicture(
            line: line, shown: shown, hovered: drag == nil ? hovered : nil,
            grip: held?.grip ?? (drag == nil ? hoverGrip : nil), isHeld: held != nil,
            isRunning: computer.state == .running, palette: palette, pixel: 1 / max(displayScale, 1))
        return ZStack(alignment: .topLeading) {
            Canvas { context, size in
                picture.draw(in: &context, size: size)
            }
            .frame(height: SpineBench.railHeight)
            .clipped()
            .allowsHitTesting(false)
            Color.clear
        }
        .contentShape(Rectangle())
        .onChange(of: bench.axisMeta, initial: true) { _, meta in lastAxisMeta = meta }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                hovered = point.y <= SpineBench.railHeight ? layout.target(at: point.x, checkpoints: checkpoints) : nil
                if pointerX != point.x { pointerX = point.x }
                // A drag sets its own cursor until it ends.
                guard drag == nil else { return }
                let grip = line.grip(at: point.x, in: open)
                if hoverGrip != grip { hoverGrip = grip }
                pointCursor(grip.map(SpineCursor.init(hovering:)))
            case .ended:
                hovered = nil
                hoverGrip = nil
                if drag == nil { pointerX = nil }
                if drag == nil { pointCursor(nil) }
            }
        }
        .onTapGesture { point in
            if point.y <= SpineBench.railHeight,
               let target = layout.target(at: point.x, checkpoints: checkpoints) {
                activate(target, extending: NSEvent.modifierFlags.contains(.shift), checkpoints: checkpoints)
            } else if point.y >= DesignGeometry.GrainBench.strataTop, point.y < DesignGeometry.GrainBench.scaleTop {
                jumpToLine(at: point, axis: bench.resolvedAxis())
            }
        }
        .gesture(
            DragGesture(minimumDistance: 4)
                .updating($gestureActive) { _, active, _ in active = true }
                .onChanged { value in
                    // A cancelled drag stays cancelled until the pointer is let go of.
                    if drag?.isCancelled == true { return }
                    guard var next = drag ?? SpineDrag.begin(at: value.startLocation.x, on: line, open: open, scope: scope)
                    else { return }
                    if drag == nil { escapeMonitor.start { cancelDrag() } }
                    // Far above or below the bench, the drag is let go of; back near it, it goes on.
                    next.isOutside = abs(value.translation.height) > SpineLayout.dragBand
                    if !next.isOutside, let position = line.nearest(value.location.x) {
                        next.move(to: position, on: line, scope: scope)
                    } else {
                        next.follow(line)
                    }
                    if next != drag { drag = next }
                    if pointerX != value.location.x { pointerX = value.location.x }
                    pointCursor(next.isHeld ? next.cursor : nil)
                }
                .onEnded { value in
                    let held = drag
                    drag = nil
                    escapeMonitor.stop()
                    var opened = scope
                    if let span = held?.opening(on: line, offBy: value.translation.height, scope: scope) {
                        store.openReceipt(computer: computer.id, span: span)
                        opened = .receipt(span)
                    }
                    // The pointer may have stopped over a caliper or between the new ones.
                    let inside = value.location.y >= 0 && value.location.y <= DesignTokens.Layout.spineHeight
                        && value.location.x >= 0 && value.location.x <= layout.width
                    let region = line.region(of: opened).flatMap { line.isShown($0.end) ? $0 : nil }
                    hoverGrip = inside ? line.grip(at: value.location.x, in: region) : nil
                    pointerX = inside ? value.location.x : nil
                    pointCursor(hoverGrip.map(SpineCursor.init(hovering:)))
                }
        )
        // Checkpoints taken, gone or shown differently mid-drag: its positions now name other
        // checkpoints, so it opens nothing.
        .onChange(of: line.signature) { _, signature in
            if let held = drag, held.takenOn != signature, !held.isCancelled { cancelDrag() }
        }
        .onChange(of: gestureActive) { _, active in
            // If the plot is torn down mid-drag, `onEnded` never runs: clear the stale drag and
            // stop the Escape monitor here.
            if !active, drag != nil {
                drag = nil
                escapeMonitor.stop()
                pointCursor(nil)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Checkpoints")
        .accessibilityValue(Self.accessibilityValue(scope: scope, ancestry: ancestry))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1, checkpoints: checkpoints)
            case .decrement: step(-1, checkpoints: checkpoints)
            @unknown default: break
            }
        }
    }

    /// Lets go of the drag under way: the bench shows the receipt open again, and letting go of
    /// the pointer opens nothing. False when no drag was left to cancel.
    @discardableResult
    private func cancelDrag() -> Bool {
        guard let held = drag, !held.isCancelled else { return false }
        drag?.cancel()
        pointCursor(nil)
        return true
    }

    /// Shows `next` over the bench, or the arrow for none. `set` replaces the cursor instead of
    /// stacking it, so no path can leave one behind; it is set again on each move because AppKit
    /// may put the arrow back as the pointer crosses other views.
    private func pointCursor(_ next: SpineCursor?) {
        if let next {
            next.nsCursor.set()
        } else if cursor != nil {
            NSCursor.arrow.set()
        }
        if cursor != next { cursor = next }
    }

    /// Opens the line of the stratum clicked nearest the time under the pointer.
    private func jumpToLine(at point: CGPoint, axis: GrainAxis) {
        guard let onJumpToLine, let ns = axis.time(at: point.x) else { return }
        let stratum = min(4, max(0, Int((point.y - DesignGeometry.GrainBench.strataTop) / DesignGeometry.GrainBench.stratumPitch)))
        let lines = store.feed(computer.id).log.lines.filter { SpineBench.stratum(of: $0) == stratum }
        let nearest = lines.min { abs(TimelineAxis.span($0.timeNs, ns)) < abs(TimelineAxis.span($1.timeNs, ns)) }
        if let nearest { onJumpToLine(nearest.seq) }
    }

    // MARK: Right cap

    @ViewBuilder private func rightCap(_ checkpoints: [CheckpointRow], history: String?) -> some View {
        HStack(spacing: 6) {
            switch scope {
            case .live:
                let behind = store.fleetSummary.recorderState == .behind
                Text(verbatim: "NOW")
                    .font(.ravineMono(.small, weight: .medium))
                    .foregroundStyle(behind ? palette.amberText : palette.ink3)
                    .padding(.horizontal, behind ? 5 : 0)
                    .frame(height: behind ? 18 : nil)
                    .background {
                        if behind {
                            RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                                .fill(palette.amberWash)
                        }
                    }
                    .help(behind ? "The recorder is behind" : "The bench ends at the live end")
                createButton(history: history)
            case .receipt(let span):
                SpineCapButton(title: "Live", symbol: "arrow.uturn.left", isOn: false) {
                    store.returnToLive(computer: computer.id)
                }
                .help("Return to Live")
                SpineCapButton(title: "Fork", symbol: "arrow.triangle.branch", isOn: forkRequest != nil) {
                    forkRequest = forkRequest == nil ? SpineForkRequest(checkpoint: span.to, history: history) : nil
                }
                .popover(item: $forkRequest, arrowEdge: .bottom) { request in
                    SpineForkPopover(store: store, computer: computer, checkpoint: request.checkpoint, history: request.history) {
                        forkRequest = nil
                    }
                }
                SpineCapButton(
                    title: "Restore", symbol: "arrow.counterclockwise", isOn: restoreRequest != nil,
                    isBusy: store.underWay(.computer(computer.id), kind: .restoreCheckpoint) != nil
                ) {
                    restoreRequest = restoreRequest == nil
                        ? DestructiveConfirmation(
                            kind: .restoreCheckpoint, computer: computer.id, history: history, checkpoint: span.to)
                        : nil
                }
                .popover(item: $restoreRequest, arrowEdge: .bottom) { confirmation in
                    SpineRestorePopover(store: store, name: computer.name, confirmation: confirmation) {
                        restoreRequest = nil
                    }
                }
                SpineCapButton(
                    title: "Export", symbol: "square.and.arrow.up", isOn: exportRequest != nil,
                    isBusy: fileExport.isBusy
                ) {
                    exportRequest = exportRequest == nil ? SpineExportRequest(span: span, history: history) : nil
                }
                .popover(item: $exportRequest, arrowEdge: .bottom) { request in
                    SpineExportPopover(
                        store: store, computer: computer, span: request.span, history: request.history,
                        isExportingFile: fileExport.isBusy,
                        onSave: { format in
                            exportRequest = nil
                            saveExport(format, span: request.span, history: request.history)
                        },
                        dismiss: { exportRequest = nil })
                }
            }
            SpineCapButton(
                title: checkpoints.isEmpty ? "0" : "\(checkpoints.count)", symbol: "arrow.left.and.right", isOn: showsPicker
            ) {
                showsPicker.toggle()
            }
            .help("Pick a receipt")
            .accessibilityLabel("Pick a receipt")
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .popover(item: $createRequest, arrowEdge: .bottom) { request in
            CreateCheckpointPopover(store: store, computer: computer, history: request.history) {
                createRequest = nil
            }
        }
    }

    private func createButton(history: String?) -> some View {
        let pending = store.underWay(.computer(computer.id), kind: .createCheckpoint) != nil
        return SpineCapButton(title: "Checkpoint", symbol: "plus", isOn: createRequest != nil, isBusy: pending) {
            createRequest = createRequest == nil ? SpineCreateRequest(history: history) : nil
        }
        .help(UserAction.Kind.createCheckpoint.title)
        .accessibilityLabel(UserAction.Kind.createCheckpoint.title)
        .accessibilityValue(pending ? "In progress" : "")
    }

    /// Asks where to save the receipt, then has the engine write it there, pinned to `history`.
    private func saveExport(_ format: ExportFormat, span: ReceiptSpan, history: String?) {
        let key = WorkspaceScoping.receiptKey(computer: computer.id, span: span)
        guard let round = fileExport.choose(key) else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = SpineExportPopover.fileName(span, format: format)
        switch format {
        case .markdown: panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        case .jsonl: panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        case .bundle: break
        }
        let computerId = computer.id
        let store = store
        let chosen: @MainActor (URL?) -> Void = { url in
            guard let url else {
                fileExport.dismiss(round: round)
                return
            }
            guard let history, store.projection?.history == history else {
                fileExport.dismiss(round: round)
                return
            }
            let tracks = fileExport.begin(key, round: round)
            Task {
                if let from = span.from {
                    _ = await store.exportReceiptBetween(
                        computer: computerId, from: from, to: span.to, format: format,
                        includeRecord: true, includeDiffs: true, destPath: url.path, history: history)
                } else {
                    _ = await store.exportReceipt(
                        span.to, format: format, includeRecord: true, includeDiffs: true,
                        destPath: url.path, history: history)
                }
                if tracks { fileExport.finish(key, round: round) }
            }
        }
        if let window = RavineMainWindow.current ?? NSApp.keyWindow {
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    chosen(response == .OK ? panel.url : nil)
                }
            }
        } else {
            chosen(panel.runModal() == .OK ? panel.url : nil)
        }
    }

    // MARK: Acting

    private func activate(_ target: SpineTarget, extending: Bool, checkpoints: [CheckpointRow]) {
        // A fork with no checkpoint of its own has nothing to open from its base checkpoint.
        if case .origin = target, checkpoints.isEmpty { return }
        if extending {
            let from = anchor.flatMap { $0.scope == scope ? $0.target : nil } ?? currentEnd
            if let from, from != target {
                openSpan(from, target, checkpoints: checkpoints)
                // The next Shift-click stretches from the same node.
                anchor = SpineAnchor(target: from, scope: store.scope(of: computer.id))
                return
            }
        }
        switch target {
        case .checkpoint(let id):
            store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: id))
        case .origin(let base):
            // The base checkpoint alone: the receipt of the whole fork so far.
            if let last = checkpoints.last {
                store.openReceipt(computer: computer.id, span: ReceiptSpan(from: base, to: last.id))
            }
        }
        anchor = SpineAnchor(target: target, scope: store.scope(of: computer.id))
    }

    private var currentEnd: SpineTarget? {
        if case .receipt(let span) = scope { return .checkpoint(span.to) }
        return nil
    }

    /// Opens the receipt between two nodes, the older first.
    private func openSpan(_ a: SpineTarget, _ b: SpineTarget, checkpoints: [CheckpointRow]) {
        func order(_ t: SpineTarget) -> Int {
            switch t {
            case .origin: -1
            case .checkpoint(let id): checkpoints.firstIndex { $0.id == id } ?? Int.max
            }
        }
        let (first, second) = order(a) <= order(b) ? (a, b) : (b, a)
        guard case .checkpoint(let to) = second else { return }
        store.openReceipt(computer: computer.id, span: ReceiptSpan(from: first.checkpointId, to: to))
    }

    /// For VoiceOver: each step opens the receipt that ends at the next checkpoint; past the last
    /// one is live.
    private func step(_ offset: Int, checkpoints: [CheckpointRow]) {
        guard !checkpoints.isEmpty else { return }
        var current = checkpoints.count
        if case .receipt(let span) = scope, let index = checkpoints.firstIndex(where: { $0.id == span.to }) { current = index }
        let next = min(max(current + offset, 0), checkpoints.count)
        if next == checkpoints.count {
            store.returnToLive(computer: computer.id)
        } else {
            store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: checkpoints[next].id))
        }
    }
}

// MARK: - Bench

/// What the spine's grain bench is drawn from: the computer's own grain and that of the
/// computers it was forked from, on an axis whose knots are the checkpoints where the rail
/// places them, so a mark and the checkpoint taken at its moment line up.
@MainActor
struct SpineBench {
    /// The checkpoint rail at the top of the bench, clear of the Model stratum at 17pt.
    static let railHeight: CGFloat = DesignGeometry.GrainBench.railBottom

    struct AxisMeta: Equatable, Sendable {
        let axis: GrainAxis
        let isLive: Bool
        let liveEndX: CGFloat

        func resolvedAxis(nowNs: Int64 = GrainBenchClock.nowNs()) -> GrainAxis {
            isLive ? axis.withLiveEnd(nowNs: nowNs, x: liveEndX) : axis
        }
    }

    let axis: GrainAxis
    let sources: [GrainBenchSource]
    let grainVersion: UInt64
    let isLive: Bool
    let liveEndX: CGFloat
    let verifyFailX: CGFloat?

    var axisMeta: AxisMeta {
        AxisMeta(axis: axis, isLive: isLive, liveEndX: liveEndX)
    }

    /// Resolves the bench axis at `nowNs`, including the live-end knot when live.
    func resolvedAxis(nowNs: Int64 = GrainBenchClock.nowNs()) -> GrainAxis {
        axisMeta.resolvedAxis(nowNs: nowNs)
    }

    init(store: RavineStore, computer: ComputerRow, line: SpineLine, width: CGFloat, nowNs: Int64 = GrainBenchClock.nowNs()) {
        let feed = store.feed(computer.id)
        let ancestors = ReceiptCut.ancestors(of: computer.id, store: store)
        let baseTime = computer.parentCheckpoint.flatMap { WorkspaceScoping.checkpoint($0, store: store)?.createdAtNs }
        var sources = [GrainBenchSource(series: feed.grain, fromNs: baseTime)]
        var version = feed.grainVersion
        var ancestorStart: Int64?
        for id in ancestors {
            let parentFeed = store.feed(id)
            sources.append(GrainBenchSource(series: parentFeed.grain, throughNs: baseTime, isAncestor: true))
            version = version &* 31 &+ parentFeed.grainVersion
            if let first = parentFeed.log.lines.first?.timeNs { ancestorStart = min(ancestorStart ?? first, first) }
        }
        self.sources = sources
        grainVersion = version
        liveEndX = max(SpineLayout.padding, width - DesignGeometry.GrainBench.padRight)
        isLive = computer.state == .running

        var knots: [GrainKnot] = []
        let ownStart = feed.log.lines.first?.timeNs
        let layout = line.layout
        let firstShownTime: Int64? = line.checkpoints.indices.contains(layout.firstShown)
            ? line.checkpoints[layout.firstShown].createdAtNs : nil
        // The left edge: where the computers it was forked from begin, or its own record.
        let leftTime = [ancestorStart, ownStart, baseTime, firstShownTime].compactMap { $0 }.min()
        if layout.hiddenCount > 0 {
            let hiddenLast = line.checkpoints[layout.firstShown - 1].createdAtNs
            knots.append(GrainKnot(timeNs: hiddenLast, x: line.leftEdgeX))
        } else if let leftTime {
            knots.append(GrainKnot(timeNs: leftTime, x: DesignGeometry.GrainBench.padLeft))
        }
        if let originX = layout.originX, let baseTime { knots.append(GrainKnot(timeNs: baseTime, x: originX)) }
        for position in line.shown where position >= 0 {
            knots.append(GrainKnot(timeNs: line.checkpoints[position].createdAtNs, x: line.x(position)))
        }
        if !isLive {
            // A computer that does not run ends where its record last moved.
            let lastTime = [feed.log.lines.last?.timeNs, line.checkpoints.last?.createdAtNs].compactMap { $0 }.max()
            if let lastTime { knots.append(GrainKnot(timeNs: lastTime, x: liveEndX)) }
        }
        let builtAxis = GrainAxis(knots: knots)
        axis = builtAxis
        if let failSeq = feed.verifyFailure?.seq {
            _ = feed.logVersion
            let resolved = isLive ? builtAxis.withLiveEnd(nowNs: nowNs, x: liveEndX) : builtAxis
            verifyFailX = Self.timeNs(forSeq: failSeq, in: feed.log).flatMap { resolved.x(for: $0) }
        } else {
            verifyFailX = nil
        }
    }

    /// Finds the timestamp of `seq` in `log` via binary search, anchoring to the nearest readable
    /// neighbor when `seq` itself is unreadable or evicted.
    nonisolated static func timeNs(forSeq seq: UInt64, in log: RecordLog) -> Int64? {
        let lines = log.lines
        guard !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].seq < seq { low = mid + 1 } else { high = mid }
        }
        if low < lines.count, lines[low].seq == seq { return lines[low].timeNs }
        if low > 0 { return lines[low - 1].timeNs }
        return lines.first?.timeNs
    }

    /// The stratum of a line, as the bench draws it: models, tools, files, hosts, reports.
    nonisolated static func stratum(of line: RecordLine) -> Int? {
        switch EpistemicClassifier.classify(recordLine: line) {
        case .report: return 4
        case .fact:
            switch line.kind {
            case .modelCall: return 0
            case .toolCall: return 1
            case .fileChange: return 2
            case .hostReached: return 3
            default: return nil
            }
        default: return nil
        }
    }
}

/// The scale under the strata: the time at each checkpoint that has room, clamped inside the bench
/// edges so the first and last digits never clip.
struct SpineScale: View {
    let bench: SpineBench
    let line: SpineLine

    @Environment(\.palette) private var palette

    /// Minimum horizontal center padding so a `HH:mm:ss.SSS` timestamp never clips at either edge.
    static let edgePad: CGFloat = 44
    /// Minimum spacing between successive drawn timestamps so adjacent marks never touch.
    static let minLabelSpacing: CGFloat = 88

    static func clampedLabelX(_ x: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return x }
        let pad = min(edgePad, width / 2)
        return min(max(x, pad), width - pad)
    }

    var body: some View {
        let top = DesignGeometry.GrainBench.scaleTop
        let ink = palette.ink3
        let rawMarks: [(x: CGFloat, text: String)] = line.shown.compactMap { position in
            guard position >= 0 else { return nil }
            let x = line.x(position)
            return (x, WorkspaceFormat.clock(WorkspaceFormat.date(ns: line.checkpoints[position].createdAtNs)))
        }
        return Canvas { context, size in
            guard size.width >= 2 * Self.edgePad else { return }
            var lastTextX = -CGFloat.infinity
            for mark in rawMarks where mark.x >= 0 && mark.x <= size.width {
                let textX = Self.clampedLabelX(mark.x, width: size.width)
                guard textX - lastTextX >= Self.minLabelSpacing else { continue }
                context.fill(Path(CGRect(x: mark.x.rounded(), y: top, width: 1, height: 2)), with: .color(ink))
                context.draw(
                    Text(verbatim: mark.text).font(.ravineMono(.micro)).foregroundStyle(ink),
                    at: CGPoint(x: textX, y: top + 6), anchor: .center)
                lastTextX = textX
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Left cap

/// What the left cap says while the pointer is on the bench.
struct SpineCapReadout: Equatable {
    let title: String
    let value: String
}

/// The computer's aperture, live or frozen over the receipt shown, and what the bench shows.
private struct SpineLeftCap: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    let readout: SpineCapReadout?
    let onOpenPicker: @MainActor () -> Void
    let onJumpToLine: (@MainActor (UInt64) -> Void)?
    let onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            SpineApertureCapView(
                store: store, computer: computer, scope: scope,
                onJumpToLine: onJumpToLine, onFilterKind: onFilterKind)
            SpineLeftCapText(
                feed: store.feed(computer.id), computer: computer, scope: scope, readout: readout,
                onOpenPicker: onOpenPicker)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
    }
}

/// The left cap's aperture, isolated from hover `readout` updates and memoizing its Receipt model
/// synchronously so switching to Receipt never flashes an empty frame and 120Hz hover never
/// recomputes `ReceiptCut.of` or `ReceiptApertureSlots`.
private struct SpineApertureCapView: View {
    let store: RavineStore
    let computer: ComputerRow
    let scope: ComputerScope
    let onJumpToLine: (@MainActor (UInt64) -> Void)?
    let onFilterKind: (@MainActor (ApertureParticleKind) -> Void)?

    @State private var receiptCache = ReceiptApertureCache()

    private struct ReceiptApertureKey: Equatable {
        let computerId: UInt64
        let computerName: String
        let state: ComputerState
        let networkMode: NetworkMode
        let span: ReceiptSpan
        let epoch: UInt64
        let versions: [UInt64]
        let checkpointCounts: [Int]
        let receiptLoaded: Bool
    }

    @MainActor
    private final class ReceiptApertureCache {
        private var key: ReceiptApertureKey?
        private var model: ApertureModel?

        func model(for key: ReceiptApertureKey, build: () -> ApertureModel) -> ApertureModel {
            if key == self.key, let model { return model }
            let built = build()
            self.key = key
            self.model = built
            return built
        }

        func clear() {
            key = nil
            model = nil
        }
    }

    private struct ClockKey: Equatable {
        let computer: UInt64
        let nextChangeNs: Int64?
    }

    var body: some View {
        let feed = store.feed(computer.id)
        let key = receiptKey()
        let model = currentModel(feed: feed, receiptKey: key)
        ContainmentApertureView(
            model: model, size: DesignGeometry.Aperture.spineCapSize,
            pulseToken: feed.pulseToken,
            pulseStratum: scope.isLive ? feed.pulseStratum : nil,
            denialToken: feed.denialToken,
            opensPreview: true, isInteractive: false,
            onJumpToLine: onJumpToLine, onFilterKind: onFilterKind)
            .frame(width: DesignGeometry.Aperture.spineCapSize, height: DesignGeometry.Aperture.spineCapSize)
            .task(id: ClockKey(computer: computer.id, nextChangeNs: scope.isLive ? feed.aperture.nextChangeNs : nil)) {
                guard scope.isLive, let next = feed.aperture.nextChangeNs else { return }
                let delay = max(0, TimelineAxis.span(GrainBenchClock.nowNs(), next)) / 1_000_000_000
                do { try await Task.sleep(for: .seconds(delay + 0.01)) } catch { return }
                store.refreshApertureClock(computer: computer.id, nowNs: GrainBenchClock.nowNs())
            }
    }

    private func receiptKey() -> ReceiptApertureKey? {
        guard case .receipt(let span) = scope else { return nil }
        let chain = ReceiptCut.ancestors(of: computer.id, store: store) + [computer.id]
        let versions = chain.map { store.feed($0).logVersion }
        let checkpointCounts = chain.map { store.checkpointsByComputer[$0]?.value?.count ?? -1 }
        let receiptLoaded = store.receiptDetailCache[WorkspaceScoping.receiptKey(computer: computer.id, span: span)]?.value != nil
        return ReceiptApertureKey(
            computerId: computer.id, computerName: computer.name, state: computer.state,
            networkMode: computer.networkMode, span: span, epoch: store.epoch,
            versions: versions, checkpointCounts: checkpointCounts, receiptLoaded: receiptLoaded)
    }

    private func currentModel(feed: ComputerFeed, receiptKey: ReceiptApertureKey?) -> ApertureModel {
        switch scope {
        case .live:
            receiptCache.clear()
            let waiting = store.fleetSummary.computers.first { $0.id == computer.id }?.waitingLinkCount
                ?? (store.projection?.links.filter { $0.computer == computer.id }.count ?? 0)
            return ApertureModel(
                computer: computer, profile: feed.aperture, waitingLinkCount: waiting,
                isObserved: computer.state != .notObserved)
        case .receipt:
            guard let receiptKey else {
                return SpineAperture.model(store: store, computer: computer, scope: scope)
            }
            return receiptCache.model(for: receiptKey) {
                SpineAperture.model(store: store, computer: computer, scope: scope)
            }
        }
    }
}

private struct SpineLeftCapText: View {
    let feed: ComputerFeed
    let computer: ComputerRow
    let scope: ComputerScope
    let readout: SpineCapReadout?
    let onOpenPicker: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let readout {
                Text(readout.title)
                    .font(.ravine(.micro))
                    .foregroundStyle(palette.ink3)
                Text(verbatim: readout.value)
                    .font(.ravineMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                switch scope {
                case .live:
                    Text("Live")
                        .font(.ravine(.small, weight: .medium))
                        .foregroundStyle(palette.ink)
                    if let alert = SpineAlert(feed: feed) {
                        AlertChip(tone: alert.tone, text: alert.text)
                    } else {
                        Text(computer.state.title)
                            .font(.ravine(.micro))
                            .foregroundStyle(computer.state == .running ? palette.emeraldText : palette.ink3)
                            .lineLimit(1)
                    }
                case .receipt(let span):
                    Text("RECEIPT")
                        .font(.ravine(.micro, weight: .semibold))
                        .tracking(Metrics.capsTracking)
                        .foregroundStyle(palette.clay)
                        .lineLimit(1)
                    Button(action: onOpenPicker) {
                        HStack(spacing: 4) {
                            Text(verbatim: span.spanText)
                                .font(.ravineMono(.small, weight: .medium))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.ink3)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("Pick a receipt")
                    .accessibilityLabel("Receipt \(span.spanText)")
                    .accessibilityHint("Pick another receipt")
                }
            }
        }
    }
}

/// The aperture the left cap shows: live from the computer's feed, or over the receipt's cut.
@MainActor
enum SpineAperture {
    static func model(store: RavineStore, computer: ComputerRow, scope: ComputerScope) -> ApertureModel {
        switch scope {
        case .live:
            let waiting = store.projection?.links.filter { $0.computer == computer.id }.count ?? 0
            return ApertureModel(computer: computer, profile: store.feed(computer.id).aperture, waitingLinkCount: waiting)
        case .receipt(let span):
            let segments: [ReceiptCut.Segment]
            if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer.id, store: store) {
                segments = cut.segments
            } else {
                segments = []
            }
            let slots = ReceiptApertureSlots.compute(
                segments: segments, computerId: computer.id, toCheckpoint: span.to,
                log: { store.recordsByComputer[$0]?.value })
            return ApertureModel(computer: computer, receipt: slots, spanText: span.spanText)
        }
    }
}

/// The one alert the left cap shows beside what the bench shows: a failed check first, then a
/// refused host, then a gap.
struct SpineAlert: Equatable {
    let tone: AlertChip.Tone
    let text: String

    @MainActor
    init?(feed: ComputerFeed) {
        self.init(verifyFailed: feed.verifyFailure != nil, refused: feed.aperture.refusedCount, gap: feed.aperture.hasRecentGap)
    }

    init?(verifyFailed: Bool, refused: Int, gap: Bool) {
        if verifyFailed {
            (tone, text) = (.carmine, "verify")
        } else if refused > 0 {
            (tone, text) = (.carmine, "\(refused) refused")
        } else if gap {
            (tone, text) = (.amber, "gap")
        } else {
            return nil
        }
    }
}

// MARK: - Cap controls

/// A machined button of the caps: a symbol and a short word, pressed while its popover is open.
private struct SpineCapButton: View {
    let title: String
    let symbol: String
    var isOn = false
    var isBusy = false
    let action: @MainActor () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                ZStack {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .opacity(isBusy ? 0 : 1)
                    if isBusy { BusySpinner(size: 9, color: palette.ink2) }
                }
                Text(verbatim: title)
                    .font(.ravine(.small, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Rectangle())
            .machined(isOn ? .pressed : .button, radius: Metrics.Radius.control)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

private struct SpineCreateRequest: Identifiable, Equatable {
    let id = UUID()
    let history: String?
}

private struct SpineForkRequest: Identifiable, Equatable {
    let id = UUID()
    let checkpoint: UInt64
    let history: String?
}

private struct SpineExportRequest: Identifiable, Equatable {
    let id = UUID()
    let span: ReceiptSpan
    let history: String?
}

/// Forks a new computer from the checkpoint a receipt ends at, pinned to `history`.
private struct SpineForkPopover: View {
    let store: RavineStore
    let computer: ComputerRow
    let checkpoint: UInt64
    let history: String?
    let dismiss: () -> Void

    @State private var name = ""
    @State private var mine: Submission?

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.newComputer(name: trimmed)] != nil
    }

    var body: some View {
        let sent = store.sent(mine)
        let sameHistory = store.projection?.history == history
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "Fork from #\(checkpoint)")
                .font(.ravine(.body, weight: .medium))
            RavineTextField(placeholder: "Name of the new computer", text: $name, compact: true, focusOnAppear: true, onSubmit: fork)
                .disabled(sent?.isBusy == true)
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !sameHistory {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            } else if sent == nil, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Fork", role: .primary, size: .compact, isBusy: busy, action: fork)
                    .disabled(trimmed.isEmpty || !sameHistory || !store.connectionState.isLive)
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(SpinePopoverSurface())
        .onChange(of: sent?.isDone == true) { _, done in if done { dismiss() } }
        .onChange(of: name) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private func fork() {
        guard !busy, !trimmed.isEmpty, store.projection?.history == history else { return }
        mine.record(store.submit(
            .fork(computer: computer.id, checkpoint: checkpoint, name: trimmed), history: history))
    }
}

/// Restores the computer to the checkpoint a receipt ends at, pinned via `DestructiveConfirmation`.
private struct SpineRestorePopover: View {
    let store: RavineStore
    let name: String
    let confirmation: DestructiveConfirmation
    let dismiss: () -> Void

    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let checkpoint = confirmation.checkpoint ?? 0
        let row = WorkspaceScoping.checkpoint(checkpoint, store: store)
        let kind = confirmation.kind
        let sent = store.sent(mine)
        let busy = sent?.isBusy == true || store.underWay(.computer(confirmation.computer), kind: kind) != nil
        let holds = confirmation.holds(in: store)
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "Restore \(name) to #\(checkpoint)?")
                .font(.ravine(.body, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            if let row {
                Text(WorkspaceFormat.checkpointLine(row))
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            if let consequence = kind.consequence {
                Text(consequence)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !busy, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            } else if !busy, store.projection?.history != confirmation.history {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Restore", role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: busy) {
                    guard !busy, confirmation.holds(in: store) else { return }
                    mine.record(confirmation.send(in: store))
                }
                .disabled(!busy && !holds)
            }
        }
        .padding(12)
        .frame(width: 300)
        .background(SpinePopoverSurface())
        .onChange(of: sent?.isDone == true) { _, done in if done { dismiss() } }
    }
}

/// Copies or saves the receipt shown, pinned to the history it was opened in.
private struct SpineExportPopover: View {
    let store: RavineStore
    let computer: ComputerRow
    let span: ReceiptSpan
    let history: String?
    let isExportingFile: Bool
    let onSave: @MainActor (ExportFormat) -> Void
    let dismiss: () -> Void

    @State private var task: Task<Void, Never>?
    @State private var working: ExportFormat?
    @State private var problem: String?
    @Environment(\.palette) private var palette

    static func fileName(_ span: ReceiptSpan, format: ExportFormat) -> String {
        let base = span.from.map { "receipt-\($0)-\(span.to)" } ?? "receipt-\(span.to)"
        switch format {
        case .markdown: return "\(base).md"
        case .jsonl: return "\(base).jsonl"
        case .bundle: return base
        }
    }

    var body: some View {
        let sameHistory = store.projection?.history == history
        let canAct = sameHistory && store.connectionState.isLive
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "Receipt \(span.spanText)")
                .font(.ravine(.small, weight: .medium))
                .foregroundStyle(palette.ink2)
                .padding(.horizontal, 8)
                .padding(.bottom, 2)
            copyRow("Copy Markdown", .markdown, enabled: canAct && working == nil)
            copyRow("Copy JSONL", .jsonl, enabled: canAct && working == nil)
            Hairline().padding(.vertical, 3).padding(.horizontal, 6)
            saveRow("Markdown file…", .markdown, enabled: canAct && !isExportingFile)
            saveRow("JSONL file…", .jsonl, enabled: canAct && !isExportingFile)
            saveRow("Receipt bundle folder…", .bundle, enabled: canAct && !isExportingFile)
            if let problem {
                Text(problem)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            } else if !sameHistory {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            }
        }
        .padding(6)
        .frame(width: 248, alignment: .leading)
        .background(SpinePopoverSurface())
        .onDisappear { task?.cancel() }
    }

    private func copyRow(_ title: String, _ format: ExportFormat, enabled: Bool) -> some View {
        Button {
            copy(format)
        } label: {
            HStack(spacing: 8) {
                Text(title).font(.ravine(.small)).foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                if working == format { BusySpinner(size: 10, color: palette.ink2) }
            }
            .padding(.horizontal, 8)
            .frame(height: DesignTokens.Layout.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewRowButtonStyle(radius: Metrics.Radius.badge))
        .focusEffectDisabled()
        .disabled(!enabled)
    }

    private func saveRow(_ title: String, _ format: ExportFormat, enabled: Bool) -> some View {
        Button {
            onSave(format)
        } label: {
            HStack(spacing: 8) {
                Text(title).font(.ravine(.small)).foregroundStyle(palette.ink)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 8)
            .frame(height: DesignTokens.Layout.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewRowButtonStyle(radius: Metrics.Radius.badge))
        .focusEffectDisabled()
        .disabled(!enabled)
    }

    private func copy(_ format: ExportFormat) {
        guard working == nil, store.projection?.history == history else { return }
        working = format
        problem = nil
        let pinnedHistory = history
        let span = span
        let id = computer.id
        task = Task {
            let result: Result<ExportOutput, ExportFailure>
            if let from = span.from {
                result = await store.exportReceiptBetween(
                    computer: id, from: from, to: span.to, format: format,
                    includeRecord: true, includeDiffs: true, destPath: nil, history: pinnedHistory)
            } else {
                result = await store.exportReceipt(
                    span.to, format: format, includeRecord: true, includeDiffs: true,
                    destPath: nil, history: pinnedHistory)
            }
            guard !Task.isCancelled else { return }
            working = nil
            switch result {
            case .success(.inlineText(let text)):
                WorkspacePasteboard.copy(text)
                dismiss()
            case .success:
                dismiss()
            case .failure(let failure):
                problem = failure.userMessage
            }
        }
    }
}

/// The opaque machined surface of the bench's popovers.
private struct SpinePopoverSurface: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Rectangle().fill(palette.e3).padding(-40)
    }
}

// MARK: - Model

private struct RememberedSpineHead: Equatable {
    let history: String?
    let computer: UInt64
    let head: UInt64
}

enum SpineTarget: Hashable, Sendable {
    case checkpoint(UInt64)
    /// The checkpoint a fork was made from.
    case origin(UInt64)

    var checkpointId: UInt64 {
        switch self {
        case .checkpoint(let id), .origin(let id): id
        }
    }
}

private struct SpineAnchor: Equatable {
    let target: SpineTarget
    let scope: ComputerScope
}

/// The part of a region a pointer can take hold of.
enum SpineGrip: Equatable {
    case start, end, body
}

enum SpineCursor: Equatable {
    case resize, openHand, closedHand

    init(hovering grip: SpineGrip) {
        self = grip == .body ? .openHand : .resize
    }

    @MainActor var nsCursor: NSCursor {
        switch self {
        case .resize: .columnResize
        case .openHand: .openHand
        case .closedHand: .closedHand
        }
    }
}

/// Calls its handler on Escape from `start` to `stop`: the line takes no focus, so it cannot
/// hear the key itself while a drag is on. The key goes no further only when the handler used
/// it, so a monitor left behind by a gesture that never ended does not take Escape from the
/// window.
@MainActor
final class SpineEscapeMonitor {
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func start(_ onEscape: @escaping @MainActor () -> Bool) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard SpineDrag.cancels(keyCode: event.keyCode) else { return event }
            // A local monitor runs on the main thread, where AppKit delivers events.
            let used = MainActor.assumeIsolated { onEscape() }
            return used ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// A stretch of the line between two positions of `SpineLine`, the older first. `start == end`
/// is one checkpoint: the receipt that ends at it.
struct SpineRegion: Equatable {
    var start: Int
    var end: Int
}

/// A drag on the line, and the receipt letting go of it would open.
///
/// Its positions name checkpoints only on the line it was taken on, which `takenOn` records: once
/// the checkpoints, the base or the nodes shown change, the same position names another
/// checkpoint, so the drag is cancelled and letting go opens nothing. Escape cancels it too.
struct SpineDrag: Equatable {
    enum Kind: Equatable {
        /// A new region from `fixed` to the pointer.
        case sweep(fixed: Int)
        /// An edge of the open region moved, the other end staying at `fixed`. `original` is the
        /// region as the drag took hold of it, and `held` the edge it took.
        case trim(fixed: Int, original: SpineRegion, held: SpineGrip)
        /// The open region moved whole, from where the pointer first held it.
        case slide(original: SpineRegion, from: Int)
    }

    let kind: Kind
    /// The line the drag was taken on.
    let takenOn: SpineLine.Signature
    var region: SpineRegion
    /// The edge the pointer moves, or the body for a slide.
    var grip: SpineGrip
    var preview: ReceiptSpan?
    var isOutside = false
    /// Escape was pressed or the line changed: the rest of the gesture shows and opens nothing.
    private(set) var isCancelled = false

    /// Whether the line shows what letting go would open: the drag is near the line and not
    /// cancelled.
    var isHeld: Bool { !isOutside && !isCancelled }

    /// Escape, by its key code.
    static func cancels(keyCode: UInt16) -> Bool { keyCode == 53 }

    mutating func cancel() {
        isCancelled = true
        preview = nil
    }

    /// Cancels the drag when `line` is not the line it was taken on.
    mutating func follow(_ line: SpineLine) {
        if line.signature != takenOn { cancel() }
    }

    /// The receipt letting go opens, `offBy` above or below the line, while `line` is drawn and
    /// `scope` shown: nil when the drag was cancelled, the line changed, it ends far from the
    /// line, or it would open the receipt already open.
    func opening(on line: SpineLine, offBy: CGFloat, scope: ComputerScope) -> ReceiptSpan? {
        guard !isCancelled, line.signature == takenOn, abs(offBy) <= SpineLayout.dragBand,
              let span = preview, scope != .receipt(span)
        else { return nil }
        return span
    }

    var cursor: SpineCursor? {
        switch kind {
        case .sweep: nil
        case .trim: .resize
        case .slide: .closedHand
        }
    }

    /// What the line shows while `held` is on it: what letting go would open. A drag taken off
    /// the line, or one that would open nothing yet, as on the base mark of a fork before it
    /// reaches a checkpoint, shows the receipt as it is, never the computer live.
    static func shown(_ held: SpineDrag?, scope: ComputerScope) -> ComputerScope {
        held.flatMap { $0.preview.map(ComputerScope.receipt) } ?? scope
    }

    /// What a drag starting at `x` does: an edge of the open region trims it, its body slides it,
    /// anywhere else sweeps out a new one.
    static func begin(at x: CGFloat, on line: SpineLine, open: SpineRegion?, scope: ComputerScope) -> SpineDrag? {
        if let open, let grip = line.grip(at: x, in: open) {
            switch grip {
            case .start:
                return SpineDrag(kind: .trim(fixed: open.end, original: open, held: .start), takenOn: line.signature, region: open, grip: .start, preview: line.span(of: open, scope: scope))
            case .end:
                // A start before the first checkpoint of a computer that is not a fork is where
                // the computer began, which no receipt between two checkpoints can start from: the
                // end moves from the first checkpoint instead.
                let fixed = open.start == SpineLine.elsewhere ? open.start : max(open.start, line.lowest)
                return SpineDrag(kind: .trim(fixed: fixed, original: open, held: .end), takenOn: line.signature, region: open, grip: .end, preview: line.span(of: open, scope: scope))
            case .body:
                guard let from = line.nearest(x) else { return nil }
                return SpineDrag(
                    kind: .slide(original: open, from: from), takenOn: line.signature, region: open, grip: .body,
                    preview: line.span(of: open, scope: scope))
            }
        }
        guard !line.checkpoints.isEmpty, let from = line.nearest(x) else { return nil }
        let region = SpineRegion(start: from, end: from)
        return SpineDrag(
            kind: .sweep(fixed: from), takenOn: line.signature, region: region, grip: .end, preview: line.span(of: region, scope: scope))
    }

    mutating func move(to position: Int, on line: SpineLine, scope: ComputerScope) {
        follow(line)
        guard !isCancelled else { return }
        switch kind {
        case .sweep(let fixed):
            region = SpineRegion(start: min(fixed, position), end: max(fixed, position))
            grip = position < fixed ? .start : .end
        case .trim(let fixed, let original, let held):
            // An edge brought onto the other end stays one node short of it: the region would
            // otherwise become the receipt ending there, whose start is not the fixed end.
            guard let moved = Self.trimmed(fixed: fixed, original: original, held: held, position: position, movingStart: grip == .start, on: line) else { return }
            region = moved.region
            grip = moved.grip
        case .slide(let original, let from):
            guard let a = line.slot(of: from), let b = line.slot(of: position) else { return }
            let width = original.end - original.start
            // It stops at either end of the line rather than shrink.
            let lowest = min(line.lowest, original.start)
            let start = max(lowest, min(original.start + b - a, line.last - width))
            region = SpineRegion(start: start, end: start + width)
        }
        preview = line.span(of: region, scope: scope)
    }

    /// Where a trimmed edge lands when it is let go at `position`, the other end staying at
    /// `fixed`. Past the other end the two swap; on it, the edge stops one node short, on the
    /// side it came from, or on the other side when that one has no node. Nil when neither side
    /// has one. The edge `held` of `original` can sit on `fixed` itself, when the end of the
    /// receipt ending at a computer's first checkpoint is held: brought back there, it keeps the
    /// region as it was, so that drag changes nothing.
    static func trimmed(
        fixed: Int, original: SpineRegion, held: SpineGrip, position: Int, movingStart: Bool, on line: SpineLine
    ) -> (region: SpineRegion, grip: SpineGrip)? {
        var position = position
        if position == fixed, (held == .start ? original.start : original.end) == fixed {
            return (original, held)
        }
        if position == fixed {
            let before = fixed - 1 >= line.lowest ? fixed - 1 : nil
            let after = fixed + 1 <= line.last ? fixed + 1 : nil
            guard let next = movingStart ? (before ?? after) : (after ?? before) else { return nil }
            position = next
        }
        return (SpineRegion(start: min(fixed, position), end: max(fixed, position)), position < fixed ? .start : .end)
    }
}

/// Where each node sits. Nodes keep at least `minSpacing` apart: when they do not all fit, the
/// oldest are left to the picker and a `+N` button takes a slot of its own at the left.
struct SpineLayout {
    static let padding: CGFloat = 8
    static let maxSpacing: CGFloat = 32
    static let minSpacing: CGFloat = 14
    static let originSpacing: CGFloat = 24
    /// Leading room before checkpoint `#1` on a non-fork timeline so its receipt caliper (`a < b`)
    /// has visible, draggable width.
    static let leadingRoom: CGFloat = 22
    /// The track that runs on past the last checkpoint toward the live end, with room for the
    /// region's right edge.
    static let tail: CGFloat = 18
    /// How far above or below the line a drag may end and still open a receipt.
    static let dragBand: CGFloat = 56
    /// How far the region reaches past the nodes at its ends, and half its height.
    static let bandInset: CGFloat = 6
    static let bandHalfHeight: CGFloat = 9
    /// How far from an edge of the region the pointer takes hold of it.
    static let edgeReach: CGFloat = 6

    let width: CGFloat
    let count: Int
    let firstShown: Int
    let spacing: CGFloat
    let startX: CGFloat
    let originX: CGFloat?
    let origin: UInt64?
    let overflowWidth: CGFloat

    var hiddenCount: Int { firstShown }

    /// The width that shows every checkpoint at the widest spacing.
    static func idealWidth(count: Int, origin: UInt64?) -> CGFloat {
        let leading = origin != nil ? originSpacing : (count > 0 ? leadingRoom : 0)
        return 2 * padding + tail + leading + CGFloat(max(count - 1, 0)) * maxSpacing
    }

    init(width: CGFloat, count: Int, origin: UInt64?) {
        self.width = width
        self.count = count
        // Room for `+` and as many digits as the count has, the most the button can need.
        overflowWidth = 22 + 7.5 * CGFloat(String(count).count)
        let usable = max(0, width - 2 * Self.padding - Self.tail)
        let minNeeded = CGFloat(max(count - 1, 0)) * Self.minSpacing
        let leading: CGFloat = if origin != nil {
            Self.originSpacing
        } else if count > 0 {
            min(Self.leadingRoom, max(0, usable - minNeeded))
        } else {
            0
        }
        let fullSpacing = count > 1 ? (usable - leading) / CGFloat(count - 1) : Self.maxSpacing
        if count <= 1 || fullSpacing >= Self.minSpacing {
            firstShown = 0
            spacing = min(Self.maxSpacing, max(fullSpacing, 0))
            self.origin = origin
            originX = origin == nil ? nil : Self.padding + 4
            startX = Self.padding + leading
        } else {
            // Too many to show: the newest that fit, after the `+N` button. The base checkpoint
            // of a fork is then in the picker too.
            let room = max(0, usable - overflowWidth)
            let fit = max(1, Int(room / Self.minSpacing) + 1)
            firstShown = max(0, count - fit)
            spacing = Self.minSpacing
            self.origin = nil
            originX = nil
            startX = overflowWidth + Self.padding
        }
    }

    func x(_ index: Int) -> CGFloat {
        startX + CGFloat(index - firstShown) * spacing
    }

    var lastX: CGFloat? { count > firstShown ? x(count - 1) : nil }

    func target(at pointX: CGFloat, checkpoints: [CheckpointRow]) -> SpineTarget? {
        let reach = min(10, max(spacing / 2, 6))
        if let originX, let origin, abs(pointX - originX) <= reach { return .origin(origin) }
        guard count > firstShown, pointX >= startX - reach else { return nil }
        let raw = ((pointX - startX) / max(spacing, 1)).rounded() + CGFloat(firstShown)
        let index = min(max(Int(raw), firstShown), count - 1)
        guard abs(pointX - x(index)) <= reach, checkpoints.indices.contains(index) else { return nil }
        return .checkpoint(checkpoints[index].id)
    }
}

/// Which checkpoints on the spine lead to where the computer is now, and which belong to earlier
/// branches left behind by a restore.
struct SpineAncestry: Equatable {
    /// Where Live is running from: `computer.lastCheckpoint` when known, or the newest checkpoint
    /// in `checkpoints` when `lastCheckpoint` is nil.
    let activeHead: UInt64?
    /// Position of `activeHead` on the spine when present: `-1` when a fork was restored to its
    /// base checkpoint, `0..<checkpoints.count` when `activeHead` is in `checkpoints`, or `nil`
    /// when there is no head or `activeHead` has not arrived in `checkpoints` yet.
    let headPosition: Int?
    /// Position where the active track ends and the dashed live tail begins: equals `headPosition`
    /// normally, or the remembered previous head while a newly created `activeHead` has not yet
    /// arrived in `checkpoints` (so abandoned branches do not briefly drop onto the active track).
    let trackHeadPosition: Int?
    /// Checkpoints on the active lineage, walked back from the track head through `parent` links.
    let onActiveLine: Set<UInt64>
    /// True when at least one checkpoint in `checkpoints` sits off the active lineage.
    let hasOffBranch: Bool
    /// True when `activeHead` is a non-nil checkpoint not yet present in `checkpoints` (and not
    /// `base`).
    let headPending: Bool

    init(checkpoints: [CheckpointRow], head: UInt64?, base: UInt64?, rememberedHead: UInt64? = nil) {
        var indexById: [UInt64: Int] = [:]
        var parents: [UInt64: UInt64] = [:]
        indexById.reserveCapacity(checkpoints.count)
        parents.reserveCapacity(checkpoints.count)
        for (index, row) in checkpoints.enumerated() where indexById[row.id] == nil {
            indexById[row.id] = index
            if let parent = row.parent { parents[row.id] = parent }
        }

        let resolvedHead: UInt64?
        let position: Int?
        let trackPosition: Int?
        let walkStart: UInt64?
        let pending: Bool

        if let head, let index = indexById[head] {
            resolvedHead = head
            position = index
            trackPosition = index
            walkStart = head
            pending = false
        } else if let head, let base, head == base {
            // A fork restored to the base checkpoint it was made from: none of the fork's own
            // checkpoints are on the active line.
            resolvedHead = head
            position = -1
            trackPosition = -1
            walkStart = nil
            pending = false
        } else if let head {
            // `lastCheckpoint` updated before the checkpoint list caught up: keep reporting the
            // real head in the readout, and hold the active lineage and live tail on the last
            // known head (matching `OverviewTimelineView`) so abandoned branches do not briefly
            // flatten onto the active track.
            resolvedHead = head
            position = nil
            pending = true
            if let rememberedHead, let rememberedIndex = indexById[rememberedHead] {
                trackPosition = rememberedIndex
                walkStart = rememberedHead
            } else if let rememberedHead, let base, rememberedHead == base {
                trackPosition = -1
                walkStart = nil
            } else if let newest = checkpoints.last {
                trackPosition = checkpoints.count - 1
                walkStart = newest.id
            } else {
                trackPosition = nil
                walkStart = nil
            }
        } else if let newest = checkpoints.last {
            resolvedHead = newest.id
            position = checkpoints.count - 1
            trackPosition = checkpoints.count - 1
            walkStart = newest.id
            pending = false
        } else {
            resolvedHead = nil
            position = nil
            trackPosition = nil
            walkStart = nil
            pending = false
        }

        var onLine = Set<UInt64>()
        var walk = walkStart
        while let id = walk, indexById[id] != nil, onLine.insert(id).inserted {
            walk = parents[id]
        }

        self.activeHead = resolvedHead
        self.headPosition = position
        self.trackHeadPosition = trackPosition
        self.onActiveLine = onLine
        self.hasOffBranch = checkpoints.contains { !onLine.contains($0.id) }
        self.headPending = pending
    }

    func isOnActiveLine(_ id: UInt64) -> Bool {
        onActiveLine.contains(id)
    }

    func isOffBranch(_ id: UInt64) -> Bool {
        !onActiveLine.contains(id)
    }

    func isHead(_ id: UInt64) -> Bool {
        activeHead == id
    }
}

/// A branch line drawn above the active track into a shown off-branch checkpoint.
struct SpineOffBranchConnector: Equatable {
    enum Source: Equatable {
        /// Another shown checkpoint on the spine (`index >= 0`).
        case checkpoint(Int, onActiveLine: Bool)
        /// The fork's origin entry onto the active track (`originX != nil`).
        case origin
        /// Left edge of the visible track (parent hidden behind `+N`).
        case leftEdge
    }

    let target: Int
    let source: Source
    /// Range of intervening shown off-branch checkpoint indices sitting horizontally between
    /// `source` and `target`, or `nil` when the path is clear.
    let blockedRange: ClosedRange<Int>?

    var hopsOverOffBranch: Bool { blockedRange != nil }
}

/// Exact drawing primitives for an off-branch connector, shared between `SpinePicture` and tests.
enum SpineConnectorSegment: Equatable {
    case line(from: CGPoint, to: CGPoint)
    case cubic(from: CGPoint, control1: CGPoint, control2: CGPoint, to: CGPoint)

    func add(to path: inout Path) {
        switch self {
        case .line(let from, let to):
            path.move(to: from)
            path.addLine(to: to)
        case .cubic(let from, let c1, let c2, let to):
            path.move(to: from)
            path.addCurve(to: to, control1: c1, control2: c2)
        }
    }
}

/// The line's nodes in time order, as positions: the base checkpoint of a fork at `-1`, then the
/// computer's checkpoints at `0, 1, …`. Without a base, `-1` is where the computer began, the
/// start of the receipt ending at its first checkpoint. A position the line does not show sits at
/// its left end.
struct SpineLine {
    let layout: SpineLayout
    let checkpoints: [CheckpointRow]
    let base: UInt64?
    let ancestry: SpineAncestry

    init(layout: SpineLayout, checkpoints: [CheckpointRow], base: UInt64?, ancestry: SpineAncestry? = nil) {
        self.layout = layout
        self.checkpoints = checkpoints
        self.base = base
        self.ancestry = ancestry ?? SpineAncestry(checkpoints: checkpoints, head: nil, base: base)
    }

    /// A receipt's start that is on neither this computer nor its base checkpoint.
    static let elsewhere = -2
    /// Extra headroom above the standard receipt band when the region includes a shown off-branch
    /// checkpoint raised above the active track.
    static let offBranchBandTop: CGFloat = 4
    /// How far above the track off-branch checkpoints sit after a restore.
    static let abandonedRise: CGFloat = 7
    /// How far above the off-branch row a hopping connector clears intervening off-branch nodes.
    static let hopClearance: CGFloat = 6
    /// Horizontal margin kept clear of an intervening off-branch checkpoint's center before a hop
    /// finishes rising or starts descending (equals the largest checkpoint dot radius).
    static let hopNodeMargin: CGFloat = 4

    /// What positions on the line stand for: the checkpoints in order, the base, and the nodes
    /// shown. Two lines with the same signature give each position the same checkpoint and
    /// the same place among those shown.
    struct Signature: Equatable {
        let checkpoints: [UInt64]
        let base: UInt64?
        let firstShown: Int
        let showsOrigin: Bool
    }

    var signature: Signature {
        Signature(checkpoints: checkpoints.map(\.id), base: base, firstShown: layout.firstShown, showsOrigin: layout.originX != nil)
    }

    /// The oldest position a receipt between two checkpoints can start from.
    var lowest: Int { base == nil ? 0 : -1 }
    var last: Int { checkpoints.count - 1 }

    /// The positions the line shows, left to right.
    var shown: [Int] {
        (layout.originX == nil ? [] : [-1]) + Array(min(layout.firstShown, checkpoints.count)..<checkpoints.count)
    }

    func isShown(_ position: Int) -> Bool {
        position == -1 ? layout.originX != nil : position >= layout.firstShown && position <= last
    }

    var leftEdgeX: CGFloat { layout.hiddenCount > 0 ? layout.startX - 2 : SpineLayout.padding }

    func x(_ position: Int) -> CGFloat {
        if position == -1, let originX = layout.originX { return originX }
        return isShown(position) ? layout.x(position) : leftEdgeX
    }

    func id(_ position: Int) -> UInt64? {
        if position == -1 { return base }
        return checkpoints.indices.contains(position) ? checkpoints[position].id : nil
    }

    func position(of id: UInt64) -> Int? {
        if let index = checkpoints.firstIndex(where: { $0.id == id }) { return index }
        return id == base ? -1 : nil
    }

    /// The shown position nearest `x`, however far: a drag snaps to a node.
    func nearest(_ x: CGFloat) -> Int? {
        shown.min { abs(self.x($0) - x) < abs(self.x($1) - x) }
    }

    /// The place of `position` among the shown ones: a slide counts nodes passed.
    func slot(of position: Int) -> Int? {
        shown.firstIndex(of: position)
    }

    /// Where `scope`'s receipt sits on the line. A receipt ending at `#B` is cut, by the app
    /// (`ReceiptCut`) and by the engine's export alike, from the checkpoint taken just before
    /// `#B` in the record, or from where the computer began (`-1`) for its first: not from
    /// `#B`'s parent, which after a restore is the checkpoint restored. A receipt between two
    /// checkpoints runs from the first to the second.
    func region(of scope: ComputerScope) -> SpineRegion? {
        guard case .receipt(let span) = scope, let end = position(of: span.to), end >= 0 else { return nil }
        guard let from = span.from else { return SpineRegion(start: max(end - 1, -1), end: end) }
        return SpineRegion(start: position(of: from) ?? Self.elsewhere, end: end)
    }

    /// The receipt `region` stands for. The open one when it has not moved, so a drag that ends
    /// where it began changes nothing.
    func span(of region: SpineRegion, scope: ComputerScope) -> ReceiptSpan? {
        if case .receipt(let open) = scope, self.region(of: scope) == region { return open }
        guard region.end >= 0, let to = id(region.end) else { return nil }
        if region.start >= region.end { return ReceiptSpan(endingAt: to) }
        if region.start == Self.elsewhere {
            // The start the line cannot place is the open receipt's `from`.
            guard case .receipt(let open) = scope, let from = open.from else { return nil }
            return ReceiptSpan(from: from, to: to)
        }
        guard let from = id(region.start) else { return nil }
        return ReceiptSpan(from: from, to: to)
    }

    func regionIncludesOffBranch(_ region: SpineRegion) -> Bool {
        guard ancestry.hasOffBranch else { return false }
        let low = max(region.start, layout.firstShown)
        let high = min(region.end, checkpoints.count - 1)
        guard low <= high else { return false }
        for index in low...high where ancestry.isOffBranch(checkpoints[index].id) {
            return true
        }
        return false
    }

    /// Branch connectors for every shown off-branch checkpoint, noting when intervening off-branch
    /// nodes require hopping over the off-branch row instead of running straight through them.
    func offBranchConnectors() -> [SpineOffBranchConnector] {
        guard ancestry.hasOffBranch else { return [] }
        func blocked(in range: Range<Int>) -> ClosedRange<Int>? {
            var first: Int?
            var last: Int?
            for i in range where ancestry.isOffBranch(checkpoints[i].id) {
                if first == nil { first = i }
                last = i
            }
            guard let first, let last else { return nil }
            return first...last
        }

        var result: [SpineOffBranchConnector] = []
        for index in shown where index >= 0 {
            let row = checkpoints[index]
            guard ancestry.isOffBranch(row.id) else { continue }

            if let parent = row.parent, let parentPos = position(of: parent), parentPos >= 0, parentPos < index {
                if isShown(parentPos) {
                    result.append(SpineOffBranchConnector(
                        target: index,
                        source: .checkpoint(parentPos, onActiveLine: ancestry.isOnActiveLine(checkpoints[parentPos].id)),
                        blockedRange: blocked(in: (parentPos + 1)..<index)))
                } else {
                    result.append(SpineOffBranchConnector(
                        target: index,
                        source: .leftEdge,
                        blockedRange: blocked(in: layout.firstShown..<index)))
                }
            } else if let parent = row.parent, parent == base {
                result.append(SpineOffBranchConnector(
                    target: index,
                    source: layout.originX != nil ? .origin : .leftEdge,
                    blockedRange: blocked(in: layout.firstShown..<index)))
            }
        }
        return result
    }

    /// Exact curve and line segments for `connector`, ensuring any hop finishes rising before the
    /// first intervening off-branch checkpoint's left edge and starts descending after the last
    /// intervening off-branch checkpoint's right edge.
    func connectorSegments(for connector: SpineOffBranchConnector, centerY: CGFloat) -> [SpineConnectorSegment] {
        let offBranchY = centerY - Self.abandonedRise
        let archY = offBranchY - Self.hopClearance
        let firstX = layout.originX.map { $0 + 10 } ?? (checkpoints.isEmpty ? layout.startX : layout.x(layout.firstShown))
        let to = CGPoint(x: layout.x(connector.target), y: offBranchY)

        switch connector.source {
        case .checkpoint(let parentPos, let onActiveLine):
            let fromX = layout.x(parentPos)
            let fromY = onActiveLine ? centerY : offBranchY
            if let blocked = connector.blockedRange {
                let riseRun = min(max(0, layout.x(blocked.lowerBound) - fromX - Self.hopNodeMargin), min(layout.spacing, 14))
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.hopSegments(
                    from: CGPoint(x: fromX, y: fromY), to: to, archY: archY,
                    riseRun: riseRun, dropRun: dropRun)
            } else if onActiveLine {
                let run = min(to.x - fromX, min(layout.spacing, 18))
                return Self.riseSegments(from: CGPoint(x: fromX, y: centerY), to: to, run: run)
            } else {
                return [.line(from: CGPoint(x: fromX, y: offBranchY), to: to)]
            }
        case .origin:
            let startX = min(firstX, to.x)
            if let blocked = connector.blockedRange {
                let riseRun = min(max(0, layout.x(blocked.lowerBound) - startX - Self.hopNodeMargin), min(layout.spacing, 14))
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.hopSegments(
                    from: CGPoint(x: startX, y: centerY), to: to, archY: archY,
                    riseRun: riseRun, dropRun: dropRun)
            } else {
                let run = min(to.x - startX, min(layout.spacing, 18))
                return Self.riseSegments(from: CGPoint(x: startX, y: centerY), to: to, run: run)
            }
        case .leftEdge:
            if let blocked = connector.blockedRange {
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.descendSegments(fromX: leftEdgeX, archY: archY, to: to, dropRun: dropRun)
            } else {
                return [.line(from: CGPoint(x: leftEdgeX, y: offBranchY), to: to)]
            }
        }
    }

    private static func riseSegments(from: CGPoint, to: CGPoint, run: CGFloat) -> [SpineConnectorSegment] {
        guard run > 0 else { return [.line(from: from, to: to)] }
        let bendEnd = CGPoint(x: from.x + run, y: to.y)
        var segments: [SpineConnectorSegment] = [
            .cubic(
                from: from,
                control1: CGPoint(x: from.x + run / 2, y: from.y),
                control2: CGPoint(x: from.x + run / 2, y: to.y),
                to: bendEnd),
        ]
        if bendEnd.x < to.x { segments.append(.line(from: bendEnd, to: to)) }
        return segments
    }

    private static func hopSegments(
        from: CGPoint, to: CGPoint, archY: CGFloat, riseRun: CGFloat, dropRun: CGFloat
    ) -> [SpineConnectorSegment] {
        let span = max(0, to.x - from.x)
        var rRun = min(max(0, riseRun), span)
        var dRun = min(max(0, dropRun), span)
        if rRun + dRun > span {
            let scale = span / (rRun + dRun)
            rRun *= scale
            dRun *= scale
        }
        var segments: [SpineConnectorSegment] = []
        let riseEnd = CGPoint(x: from.x + rRun, y: archY)
        if rRun > 0 {
            segments.append(.cubic(
                from: from,
                control1: CGPoint(x: from.x + rRun / 2, y: from.y),
                control2: CGPoint(x: from.x + rRun / 2, y: archY),
                to: riseEnd))
        } else {
            segments.append(.line(from: from, to: riseEnd))
        }
        let dropStart = CGPoint(x: to.x - dRun, y: archY)
        if riseEnd.x < dropStart.x {
            segments.append(.line(from: riseEnd, to: dropStart))
        }
        if dRun > 0 {
            segments.append(.cubic(
                from: dropStart,
                control1: CGPoint(x: dropStart.x + dRun / 2, y: archY),
                control2: CGPoint(x: dropStart.x + dRun / 2, y: to.y),
                to: to))
        } else {
            segments.append(.line(from: dropStart, to: to))
        }
        return segments
    }

    private static func descendSegments(fromX: CGFloat, archY: CGFloat, to: CGPoint, dropRun: CGFloat) -> [SpineConnectorSegment] {
        let dRun = min(max(0, dropRun), max(0, to.x - fromX))
        let start = CGPoint(x: fromX, y: archY)
        let dropStart = CGPoint(x: to.x - dRun, y: archY)
        var segments: [SpineConnectorSegment] = []
        if start.x < dropStart.x {
            segments.append(.line(from: start, to: dropStart))
        }
        if dRun > 0 {
            segments.append(.cubic(
                from: dropStart,
                control1: CGPoint(x: dropStart.x + dRun / 2, y: archY),
                control2: CGPoint(x: dropStart.x + dRun / 2, y: to.y),
                to: to))
        } else {
            segments.append(.line(from: dropStart, to: to))
        }
        return segments
    }

    func band(_ region: SpineRegion, centerY: CGFloat) -> CGRect {
        let left = x(region.start) - SpineLayout.bandInset
        let right = x(region.end) + SpineLayout.bandInset
        let extraTop: CGFloat = regionIncludesOffBranch(region) ? Self.offBranchBandTop : 0
        return CGRect(
            x: left,
            y: centerY - SpineLayout.bandHalfHeight - extraTop,
            width: max(0, right - left),
            height: 2 * SpineLayout.bandHalfHeight + extraTop)
    }

    /// The part of `region` at `x`: a caliper within `GrainCaliperHit.tolerance` of the
    /// checkpoints at its ends, so the nodes at its ends trim it, then the span between them. A
    /// start the line cannot place has no caliper to hold and does not slide.
    func grip(at x: CGFloat, in region: SpineRegion?) -> SpineGrip? {
        guard let region, isShown(region.end) else { return nil }
        let caliper = GrainCaliper(a: self.x(region.start), b: self.x(region.end))
        guard region.start != Self.elsewhere else {
            return abs(x - caliper.b) <= GrainCaliperHit.tolerance ? .end : nil
        }
        switch GrainCaliperHit.hit(x: x, caliper: caliper) {
        case .a: return caliper.a <= caliper.b ? .start : .end
        case .b: return caliper.a <= caliper.b ? .end : .start
        case .slide: return .body
        case .sweep: return nil
        }
    }
}

/// The colors of the receipt's region on the spine: washes laid one over the other, bottom
/// first, and the edge drawn round them. Under Increase Contrast the wash is deeper and the edge
/// is the amber made for text, so the edge stands out from the wash at 3.5:1 or more in both
/// schemes, also while the region is held; the plain amber reaches only 2.9:1 on the light wash.
struct SpineRegionColors {
    let fills: [Swatch]
    let edge: Swatch
    let edgeWidth: CGFloat

    /// `body`: the pointer is on the region or holds it; `isHeld`: it is being dragged.
    init(palette: Palette, body: Bool, isHeld: Bool) {
        let amber = palette.swatch(.amber)
        var fills = [palette.swatch(.amberWash)]
        if palette.highContrast { fills.append(amber.opacity(0.14)) }
        if body { fills.append(amber.opacity(isHeld ? 0.16 : 0.09)) }
        self.fills = fills
        edge = palette.highContrast ? palette.swatch(.amberText) : amber.opacity(0.5)
        edgeWidth = palette.highContrast ? 1.5 : 1
    }
}

/// Draws the spine's checkpoint rail: a calm active track up to the computer's current checkpoint
/// with a dashed live tail beyond it, off-branch checkpoints raised above the track after a
/// restore, one mark per checkpoint shaped by how it was taken, those inside the receipt drawn
/// in full ink, and for a fork the base computer's line below with its checkpoint.
private struct SpinePicture {
    let line: SpineLine
    /// The receipt to show: the open one, or what a drag would open.
    let shown: ComputerScope
    let hovered: SpineTarget?
    let grip: SpineGrip?
    let isHeld: Bool
    let isRunning: Bool
    let palette: Palette
    let pixel: CGFloat

    /// How far below the track the base computer's line runs, kept inside the 16pt rail.
    private static let originDrop: CGFloat = 4

    private var layout: SpineLayout { line.layout }
    private var ancestry: SpineAncestry { line.ancestry }

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let midY: CGFloat = if ancestry.hasOffBranch {
            min(size.height - 5, layout.originX != nil ? 10 : 11)
        } else if layout.originX != nil {
            min(size.height - 8, 8)
        } else {
            min(size.height - 6, 9)
        }
        let centerY = midY + pixel / 2
        let offBranchY = max(3, centerY - SpineLine.abandonedRise)
        let checkpoints = line.checkpoints
        let firstX: CGFloat = if let originX = layout.originX {
            originX + 10
        } else if checkpoints.isEmpty {
            layout.startX
        } else if layout.hiddenCount == 0 {
            line.leftEdgeX
        } else {
            layout.x(layout.firstShown)
        }
        let endX = size.width - SpineLayout.padding

        drawTrack(firstX: firstX, endX: endX, midY: midY, centerY: centerY, in: &context)
        if ancestry.hasOffBranch {
            drawOffBranchConnectors(centerY: centerY, in: &context)
        }

        // The receipt's calipers are the grain bench's; the rail lights the nodes inside them.
        let region = line.region(of: shown).flatMap { line.isShown($0.end) ? $0 : nil }

        if let originX = layout.originX {
            drawOrigin(
                in: &context, x: originX, centerY: centerY, railHeight: size.height, isStart: region?.start == -1,
                isHead: ancestry.hasOffBranch && ancestry.headPosition == -1)
        }
        for index in line.shown where index >= 0 {
            drawCheckpoint(
                checkpoints[index], at: index, x: layout.x(index), region: region,
                centerY: centerY, offBranchY: offBranchY, railHeight: size.height, in: &context)
        }
    }

    /// The active track up to the computer's current checkpoint, then dashed on to the live end.
    private func drawTrack(firstX: CGFloat, endX: CGFloat, midY: CGFloat, centerY: CGFloat, in context: inout GraphicsContext) {
        let tailColor = isRunning ? palette.ink3 : palette.line
        let solidEndX: CGFloat?
        let tailStartX: CGFloat
        let hasActiveHead: Bool

        if let trackHead = ancestry.trackHeadPosition {
            if trackHead == -1 {
                solidEndX = nil
                tailStartX = layout.originX != nil ? firstX : line.leftEdgeX
                hasActiveHead = true
            } else if line.isShown(trackHead) {
                let headX = layout.x(trackHead)
                solidEndX = headX
                tailStartX = headX
                hasActiveHead = true
            } else {
                // Active track head is earlier than the first shown checkpoint (hidden behind `+N`).
                solidEndX = nil
                tailStartX = line.leftEdgeX
                hasActiveHead = true
            }
        } else {
            solidEndX = nil
            tailStartX = firstX
            hasActiveHead = false
        }

        if let solidEndX, solidEndX > firstX {
            context.fill(
                Path(CGRect(x: firstX, y: midY, width: solidEndX - firstX, height: pixel)),
                with: .color(palette.lineStrong))
        }
        var tail = Path()
        tail.move(to: CGPoint(x: tailStartX, y: centerY))
        tail.addLine(to: CGPoint(x: endX, y: centerY))
        context.stroke(
            tail,
            with: .color(hasActiveHead ? tailColor : palette.line),
            style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
    }

    /// Quiet branch lines linking off-branch checkpoints back to their parent.
    private func drawOffBranchConnectors(centerY: CGFloat, in context: inout GraphicsContext) {
        var paths = Path()
        for connector in line.offBranchConnectors() {
            for segment in line.connectorSegments(for: connector, centerY: centerY) {
                segment.add(to: &paths)
            }
        }
        context.stroke(
            paths,
            with: .color(palette.lineStrong),
            style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
    }

    /// The base computer's line, passing under the track, its checkpoint as a dot on it, and the
    /// tick that climbs from that dot into the fork's own track.
    private func drawOrigin(
        in context: inout GraphicsContext, x: CGFloat, centerY: CGFloat, railHeight: CGFloat, isStart: Bool, isHead: Bool
    ) {
        let y = min(railHeight - 3.5, centerY + Self.originDrop)
        var base = Path()
        base.move(to: CGPoint(x: max(0, x - 8), y: y))
        base.addLine(to: CGPoint(x: x + 5, y: y))
        context.stroke(base, with: .color(palette.lineStrong), lineWidth: 1)
        var tick = Path()
        tick.move(to: CGPoint(x: x, y: y))
        tick.addQuadCurve(to: CGPoint(x: x + 10, y: centerY), control: CGPoint(x: x + 8, y: y))
        context.stroke(tick, with: .color(palette.ink3), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        // A fork with no checkpoint of its own opens nothing from here, so it shows no hover.
        if case .origin = hovered, !line.checkpoints.isEmpty {
            context.fill(Path(ellipseIn: CGRect(x: x - 6, y: y - 6, width: 12, height: 12)), with: .color(palette.hover))
        }
        let r: CGFloat = isStart ? 3.0 : 2.5
        if isHead {
            let ringRadius = min(r + 2, railHeight - y - 0.75)
            let ring = Path(ellipseIn: CGRect(x: x - ringRadius, y: y - ringRadius, width: 2 * ringRadius, height: 2 * ringRadius))
            context.stroke(ring, with: .color(isRunning ? palette.emerald : palette.ink2), lineWidth: 1.25)
        }
        let dot = Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        context.fill(dot, with: .color(isStart ? palette.ink : palette.ink2))
    }

    private func drawCheckpoint(
        _ row: CheckpointRow, at position: Int, x: CGFloat, region: SpineRegion?,
        centerY: CGFloat, offBranchY: CGFloat, railHeight: CGFloat, in context: inout GraphicsContext
    ) {
        let isOffBranch = ancestry.isOffBranch(row.id)
        let isHead = ancestry.hasOffBranch && ancestry.isHead(row.id)
        let y = isOffBranch ? offBranchY : centerY
        let isEnd = region?.end == position
        let isInside = region.map { $0.start <= position && position <= $0.end } ?? false
        let isHovered = hovered == .checkpoint(row.id)
        if isHovered {
            let halo: CGFloat = isOffBranch ? 6 : 7
            context.fill(Path(ellipseIn: CGRect(x: x - halo, y: y - halo, width: 2 * halo, height: 2 * halo)), with: .color(palette.hover))
        }
        let baseStroke = isOffBranch ? palette.ink3 : palette.ink2
        let stroke = isInside || isHovered ? palette.ink : baseStroke
        // The mark keeps its shape and fill wherever it is: an asked checkpoint is a hollow dot, a
        // scheduled one a small solid dot, one saved before a restore or a drop a hollow square.
        // Inside the region its hollow stays opaque, so the wash never shows through it, and the
        // end of the receipt is drawn heavier rather than ringed.
        let shape: Path
        let radius: CGFloat
        var solid = false
        switch row.trigger {
        case .asked:
            radius = 3.75
            shape = Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
        case .scheduled:
            radius = 2.75
            shape = Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
            solid = true
        case .beforeRestore, .beforeDrop:
            radius = 3.25
            shape = Path(CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
        }
        if isHead {
            let ringRadius = min(radius + 2.25, railHeight - y - 0.75)
            let ring = Path(ellipseIn: CGRect(x: x - ringRadius, y: y - ringRadius, width: 2 * ringRadius, height: 2 * ringRadius))
            context.stroke(ring, with: .color(isRunning ? palette.emerald : palette.ink2), lineWidth: 1.25)
        }
        context.fill(shape, with: .color(solid ? stroke : palette.plane))
        context.stroke(shape, with: .color(stroke), lineWidth: isEnd ? 1.75 : 1.25)
    }
}

// MARK: - Readout

/// A fixed slot beside the spine: the receipt a drag would open, what the pointer is over, or what
/// live is. In a receipt it stays empty until a node is hovered: the strip under the bar names the
/// receipt.
struct SpineReadout: View {
    let hovered: SpineTarget?
    let preview: ReceiptSpan?
    let scope: ComputerScope
    let ancestry: SpineAncestry
    let computer: ComputerRow
    let store: RavineStore

    @Environment(\.palette) private var palette

    /// The checkpoint ID shown in the idle `Since #…` readout when viewing Live.
    static func liveSince(scope: ComputerScope, ancestry: SpineAncestry) -> UInt64? {
        scope.isLive ? ancestry.activeHead : nil
    }

    var body: some View {
        // The full line when it fits, then without how the checkpoint was taken and when; the
        // last form truncates the name rather than drop the branch status or lose the line.
        ViewThatFits(in: .horizontal) {
            line(detail: true).fixedSize()
            line(detail: false).fixedSize()
            line(detail: false)
        }
        .font(.ravine(.small))
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func line(detail: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let preview {
                Text(verbatim: preview.spanText)
                    .font(.ravineMono(.small, weight: .medium))
                    .foregroundStyle(palette.amberText)
                    .fixedSize()
                if let row = WorkspaceScoping.checkpoint(preview.to, store: store), let name = row.label, !name.isEmpty {
                    Text(name).foregroundStyle(palette.ink).truncationMode(.tail)
                }
            } else {
                hoveredLine(detail: detail)
            }
        }
    }

    @ViewBuilder private func hoveredLine(detail: Bool) -> some View {
        switch hovered {
        case .origin(let id):
            Text("Fork from").foregroundStyle(palette.ink2).fixedSize()
            if let parent = parentName {
                Text(parent).foregroundStyle(palette.ink).truncationMode(.tail)
            }
            Text(verbatim: "#\(id)")
                .font(.ravineMono(.small, weight: .medium))
                .foregroundStyle(palette.ink)
                .fixedSize()
            if ancestry.hasOffBranch, ancestry.headPosition == -1 {
                Text("Current")
                    .foregroundStyle(computer.state == .running ? palette.emeraldText : palette.ink2)
                    .fixedSize()
            }
            if detail, let row = WorkspaceScoping.checkpoint(id, store: store) {
                Text(WorkspaceFormat.day(ns: row.createdAtNs))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
            }
        case .checkpoint(let id):
            Text(verbatim: "#\(id)")
                .font(.ravineMono(.small, weight: .medium))
                .foregroundStyle(palette.ink)
                .fixedSize()
            if let row = WorkspaceScoping.checkpoint(id, store: store) {
                if let name = row.label, !name.isEmpty {
                    Text(name).foregroundStyle(palette.ink).truncationMode(.tail)
                }
                if ancestry.hasOffBranch, ancestry.isHead(id) {
                    Text("Current")
                        .foregroundStyle(computer.state == .running ? palette.emeraldText : palette.ink2)
                        .fixedSize()
                } else if ancestry.isOffBranch(id), !detail || row.trigger != .beforeRestore {
                    Text(row.trigger == .beforeRestore ? row.trigger.workspaceTitle : "Earlier branch")
                        .foregroundStyle(palette.ink2)
                        .fixedSize()
                }
                if detail {
                    Text(row.trigger.workspaceTitle).foregroundStyle(palette.ink2)
                    Text(WorkspaceFormat.day(ns: row.createdAtNs))
                        .monospacedDigit()
                        .foregroundStyle(palette.ink2)
                }
            }
        case nil:
            if let activeHead = Self.liveSince(scope: scope, ancestry: ancestry) {
                Text("Since").foregroundStyle(palette.ink2)
                Text(verbatim: "#\(activeHead)")
                    .font(.ravineMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
        }
    }

    private var parentName: String? {
        computer.parentComputer.flatMap { store.observedComputerNames[$0] }
    }
}

// MARK: - Picker

/// Every checkpoint of the computer, to open the receipt ending at one, or between two.
private struct SpinePicker: View {
    let store: RavineStore
    let computer: ComputerRow
    let checkpoints: [CheckpointRow]
    let ancestry: SpineAncestry
    let dismiss: () -> Void

    private enum Mode: String, Hashable, Identifiable, CaseIterable {
        case ending, between
        var id: String { rawValue }
        var title: String { self == .ending ? "Ending at" : "Between two" }
    }

    @State private var mode: Mode = .ending
    @State private var from: UInt64?
    @Environment(\.palette) private var palette

    private var currentTone: StatusBadge.Tone {
        computer.state == .running ? .positive : .neutral
    }

    var body: some View {
        let state = store.checkpointsByComputer[computer.id]
        WorkspacePopover(width: 340) {
            HStack {
                SlidingControl(options: Mode.allCases, selection: $mode, title: { $0.title }, compact: true)
                Spacer()
            }
            .padding(.bottom, 4)
            if state?.value == nil {
                if let error = state?.error {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                } else if let reason = state?.unsupportedReason {
                    WorkspaceNotice(symbol: "info.circle", text: reason)
                } else {
                    WorkspaceLoadingLine(text: "Reading the checkpoints")
                }
            } else if checkpoints.isEmpty {
                WorkspaceNotice(symbol: "info.circle", text: "\(computer.name) has no checkpoint yet.")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(checkpoints.reversed(), id: \.id) { row in
                            let isFrom = from == row.id
                            let isHead = ancestry.isHead(row.id)
                            Button {
                                pick(row.id)
                            } label: {
                                WorkspaceCheckpointLine(
                                    row: row, selected: isFrom,
                                    mark: isFrom ? "From" : (isHead ? "Current" : nil),
                                    markTone: isFrom ? .attention : currentTone)
                            }
                            .workspaceMenuRow()
                        }
                        if let base = computer.parentCheckpoint {
                            Button {
                                pick(base)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.turn.right.up")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(palette.ink3)
                                        .accessibilityHidden(true)
                                    Text(verbatim: "#\(base)")
                                        .font(.ravineMono(.body, weight: .medium))
                                    Text(baseName)
                                        .foregroundStyle(palette.ink2)
                                    Spacer(minLength: 8)
                                    if from == base {
                                        StatusBadge(text: "From", tone: .attention, mono: false)
                                    } else if ancestry.headPosition == -1 {
                                        StatusBadge(text: "Current", tone: currentTone, mono: false)
                                    }
                                }
                            }
                            .workspaceMenuRow()
                            .disabled(mode == .ending)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .onChange(of: mode) { from = nil }
    }

    private var baseName: String {
        let parent = computer.parentComputer.flatMap { store.observedComputerNames[$0] }
        return parent.map { "Fork from \($0)" } ?? "Fork from the base computer"
    }

    private func pick(_ id: UInt64) {
        switch mode {
        case .ending:
            store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: id))
            dismiss()
        case .between:
            guard let start = from else {
                from = id
                return
            }
            guard start != id else {
                from = nil
                return
            }
            // The base checkpoint of a fork comes before every checkpoint of the fork.
            func order(_ c: UInt64) -> Int {
                if c == computer.parentCheckpoint { return -1 }
                return checkpoints.firstIndex { $0.id == c } ?? Int.max
            }
            let (a, b) = order(start) <= order(id) ? (start, id) : (id, start)
            guard b != computer.parentCheckpoint else { return }
            store.openReceipt(computer: computer.id, span: ReceiptSpan(from: a, to: b))
            dismiss()
        }
    }
}

// MARK: - New checkpoint

private struct CreateCheckpointPopover: View {
    let store: RavineStore
    let computer: ComputerRow
    let history: String?
    let dismiss: () -> Void

    @State private var name = ""
    /// The checkpoint this popover asked for, until the name is edited again.
    @State private var mine: Submission?

    /// Busy while a checkpoint of this computer is being taken, from this popover or one that
    /// has closed since.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.underWay(.computer(computer.id), kind: .createCheckpoint) != nil
    }

    var body: some View {
        let sent = store.sent(mine)
        let sameHistory = store.projection?.history == history
        WorkspacePopover(width: 260) {
            WorkspacePopoverHeader("New checkpoint of \(computer.name)")
            RavineTextField(placeholder: "Name (optional)", text: $name, compact: true, focusOnAppear: true, onSubmit: create)
                .disabled(sent?.isBusy == true)
                .padding(.horizontal, 6)
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !busy, !sameHistory {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            } else if !busy, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            }
            HStack(spacing: 6) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: UserAction.Kind.createCheckpoint.title, role: .primary, size: .compact, isBusy: busy, action: create)
                    .disabled(!sameHistory || !store.connectionState.isLive || (!busy && store.computerIsHeld(computer.id)))
            }
            .padding(6)
        }
        .onChange(of: sent?.isDone == true) { _, done in
            guard done else { return }
            name = ""
            dismiss()
        }
        .onChange(of: name) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private func create() {
        guard !busy, store.projection?.history == history, !store.computerIsHeld(computer.id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        mine.record(store.submit(
            .createCheckpoint(computer: computer.id, name: trimmed.isEmpty ? nil : trimmed), history: history))
    }
}
