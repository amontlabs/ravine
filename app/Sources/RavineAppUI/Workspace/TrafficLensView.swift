import RavineAppCore
import RavineClient
import SwiftUI

/// The model calls and tool calls the record holds for the span shown, grouped by conversation
/// and request, newest first: the conversation with the newest call on top, and the newest
/// request on top of each. Every name, status and number shown is a field of the line itself.
/// When Ravine may have missed part of the span, every count is written `≥`.
struct TrafficLensView: View {
    let store: RavineStore
    let computerId: UInt64
    let scope: ComputerScope
    var externalFilter: String? = nil
    var showsInspector: Bool = true
    var selectedConversationRequest: String? = nil
    var stepEvent: LensStepEvent? = nil
    var onCountChange: (@MainActor (Int) -> Void)? = nil
    var onSelectionSpanChange: (@MainActor (SelectedRecordTimeSpan?) -> Void)? = nil
    var onOpenInspector: (@MainActor () -> Void)? = nil
    var onCloseInspector: (@MainActor () -> Void)? = nil
    var onJumpToLine: (@MainActor (UInt64) -> Void)? = nil
    var onClearFilter: (@MainActor () -> Void)? = nil

    @State private var selectionId: String?
    @Environment(\.palette) private var palette
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    private var usesExternalControls: Bool { externalFilter != nil }

    private var effectiveFilter: String {
        (externalFilter ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let whole = SpanWholeness(span)
        let calls = span.receiptLines
            .filter { $0.kind == .modelCall || $0.kind == .toolCall }
            .map(PresentedRecordLine.init)
        let allConversations = TrafficConversation.build(calls)
        let filteredConversations = TrafficConversation.filter(allConversations, query: effectiveFilter)
        let allRequestsCount = allConversations.reduce(0) { $0 + $1.requests.count }
        let selectedRequest = resolveSelected(in: filteredConversations)
        let pin = store.feed(computerId).verifyFailure
        let selectionSpan = computeSelectionSpan(selectedRequest)

        HStack(spacing: 0) {
            VStack(spacing: 0) {
                WorkspaceSpanNotices(span: span, failure: pin, computerId: computerId)
                // A panel folds the whole record as it is now: shown on the live computer only.
                if scope.isLive {
                    ExtensionPanelsStrip(store: store, computerId: computerId)
                }
                Group {
                    if WorkspaceRecordState.blocks(span) {
                        centered(WorkspaceRecordState(store: store, computerId: computerId, span: span))
                    } else if calls.isEmpty {
                        if !whole.mayLackLines {
                            centered(
                                Text("No calls recorded")
                                    .font(.ravine(.body, weight: .medium))
                                    .foregroundStyle(palette.ink2)
                            )
                        } else {
                            centered(
                                WorkspaceNotice(
                                    symbol: "bubble.left.and.bubble.right",
                                    text: "The record held in memory has no traffic for this span.")
                            )
                        }
                    } else if filteredConversations.isEmpty {
                        centered(
                            VStack(spacing: 8) {
                                Text("No calls recorded")
                                    .font(.ravine(.body, weight: .medium))
                                    .foregroundStyle(palette.ink2)
                                if !effectiveFilter.isEmpty {
                                    ActionButton(title: "Clear filter", role: .secondary, size: .compact) {
                                        onClearFilter?()
                                    }
                                }
                            }
                        )
                    } else {
                        TrafficConversationList(
                            store: store,
                            conversations: filteredConversations,
                            selectionId: selectedRequest?.id,
                            whole: whole,
                            onSelect: { selectionId = $0 },
                            onDoubleClick: { id in
                                selectionId = id
                                onOpenInspector?()
                            })
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, usesExternalControls ? Metrics.lensbarHeight : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            SlidingSidePanel(
                isOpen: showsInspector && !suppressesInspector,
                width: Metrics.inspectorWidth,
                background: palette.e1,
                animation: Motion.select
            ) {
                TrafficRequestInspector(
                    request: selectedRequest,
                    isTampered: { LensVerifyMark.isTampered($0.line, computer: computerId, pin: pin) },
                    onClose: {
                        if let onCloseInspector {
                            onCloseInspector()
                        } else {
                            selectionId = nil
                        }
                    },
                    onJumpToLine: onJumpToLine)
            }
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onChange(of: allRequestsCount, initial: true) { _, count in
            onCountChange?(count)
        }
        .onChange(of: selectedConversationRequest, initial: true) { _, requested in
            guard let requested, !requested.isEmpty else { return }
            if let matched = matchRequest(requested, in: allConversations) {
                selectionId = matched.id
            }
        }
        .onChange(of: stepEvent) { _, event in
            guard let event else { return }
            let flat = filteredConversations.flatMap(\.requests)
            guard !flat.isEmpty else { return }
            switch event.action {
            case .newest:
                selectionId = flat[0].id
            case .step(let delta):
                let cur = selectedRequest.flatMap { sel in flat.firstIndex { $0.id == sel.id } } ?? 0
                let next = min(max(cur + delta, 0), flat.count - 1)
                selectionId = flat[next].id
            }
        }
        .onChange(of: selectionSpan, initial: true) { _, nextSpan in
            onSelectionSpanChange?(nextSpan)
        }
    }

    private func resolveSelected(in conversations: [TrafficConversation]) -> TrafficRequestEntry? {
        if let selectionId {
            for conv in conversations {
                if let hit = conv.requests.first(where: { $0.id == selectionId }) {
                    return hit
                }
            }
        }
        return conversations.first?.requests.first
    }

    private func matchRequest(_ token: String, in conversations: [TrafficConversation]) -> TrafficRequestEntry? {
        let parts = token.split(separator: "|", maxSplits: 1).map(String.init)
        let colonParts = parts.count == 1 ? token.split(separator: ":", maxSplits: 1).map(String.init) : parts
        let targetConv = colonParts[0]
        let targetReq = colonParts.count > 1 ? colonParts[1] : nil
        for conv in conversations where conv.conversation == targetConv {
            if let targetReq, let matched = conv.requests.first(where: { $0.requestText == targetReq }) {
                return matched
            }
            if let first = conv.requests.first {
                return first
            }
        }
        return nil
    }

    private func computeSelectionSpan(_ request: TrafficRequestEntry?) -> SelectedRecordTimeSpan? {
        guard let line = (request?.reqLine ?? request?.lines.first)?.line else { return nil }
        let cid: UInt64 = if case .computer(let c) = line.computer { c } else { computerId }
        return SelectedRecordTimeSpan(computerId: cid, startNs: line.timeNs, endNs: line.timeNs)
    }

    private func centered(_ view: some View) -> some View {
        view.fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Grouping

/// The calls of one conversation, as the lines name it, or the calls that name none.
struct TrafficGroup: Identifiable {
    static let conversationKeys = ["conversation_id", "conversation", "thread_id", "session_id"]

    let id: String
    let conversation: String?
    /// Newest first.
    let rows: [PresentedRecordLine]

    /// `calls` come oldest first, as the span holds them. The groups come back with the one
    /// whose newest call is the newest first, and the calls of each newest first.
    static func build(_ calls: [PresentedRecordLine]) -> [TrafficGroup] {
        var byKey: [String: (conversation: String?, rows: [PresentedRecordLine], newest: Int)] = [:]
        for (index, row) in calls.enumerated() {
            let conversation = conversationKeys.lazy.compactMap { row.line.fields[$0].map(WorkspaceRecordText.scalar) }.first
            let key = conversation.map { "c:\($0)" } ?? "-"
            var entry = byKey[key] ?? (conversation, [], index)
            entry.rows.append(row)
            entry.newest = index
            byKey[key] = entry
        }
        return byKey
            .sorted { $0.value.newest > $1.value.newest }
            .map { TrafficGroup(id: $0.key, conversation: $0.value.conversation, rows: $0.value.rows.reversed()) }
    }

    static let inspectorRowLimit = 200

    /// The newest `limit` calls from `rows` (already newest first).
    static func recentRows(_ rows: [PresentedRecordLine], limit: Int = inspectorRowLimit) -> [PresentedRecordLine] {
        Array(rows.prefix(max(0, limit)))
    }

    /// The newest call of all: the first of the first group.
    static func newest(_ groups: [TrafficGroup]) -> PresentedRecordLine? {
        groups.first?.rows.first
    }
}

/// Parses one-fact-per-line strings emitted by the real boundary decoder
/// (`engine/src/helper/decoders/facts.zig`), such as `model_asked="claude-sonnet-4"`,
/// `tokens.input=120`, `conversation="conv_1"`, or `tool_call ... name="bash"`, so TrafficLens
/// renders real engine traffic alongside direct fixture fields (`B8`).
enum TrafficFactParser {
    static func stringValue(prefix: String, in fact: String) -> String? {
        guard fact.hasPrefix(prefix) else { return nil }
        let rest = fact.dropFirst(prefix.count)
        if rest.first == "\"", let close = rest.dropFirst().firstIndex(of: "\"") {
            return String(rest[rest.index(after: rest.startIndex)..<close])
        }
        return String(rest.prefix { !$0.isWhitespace })
    }

    static func uintValue(prefix: String, in fact: String) -> UInt64? {
        guard fact.hasPrefix(prefix) else { return nil }
        let digits = fact.dropFirst(prefix.count).prefix { $0.isNumber }
        return UInt64(digits)
    }

    static func toolName(in fact: String) -> String? {
        guard let range = fact.range(of: "name=\"") else { return nil }
        let tail = fact[range.upperBound...]
        guard let end = tail.firstIndex(of: "\"") else { return nil }
        return String(tail[..<end])
    }

    static func conversation(in fields: [String: JSONValue]) -> String? {
        if let direct = TrafficGroup.conversationKeys.lazy.compactMap({ fields[$0].map(WorkspaceRecordText.scalar) }).first {
            return direct
        }
        guard let fact = fields["fact"]?.stringValue else { return nil }
        return stringValue(prefix: "conversation=", in: fact)
            ?? stringValue(prefix: "reply_id=", in: fact)
    }

    static func model(in fields: [String: JSONValue]) -> String? {
        if let m = fields["model"]?.stringValue { return m }
        guard let fact = fields["fact"]?.stringValue else { return nil }
        return stringValue(prefix: "model_asked=", in: fact)
            ?? stringValue(prefix: "model_answered=", in: fact)
    }

    static func provider(in fields: [String: JSONValue]) -> String? {
        fields["provider"]?.stringValue ?? fields["host"]?.stringValue
    }

    static func tokensIn(in fields: [String: JSONValue]) -> UInt64? {
        if let direct = fields["tokens_in"]?.uint64Value { return direct }
        guard let fact = fields["fact"]?.stringValue else { return nil }
        return uintValue(prefix: "tokens.input=", in: fact)
            ?? uintValue(prefix: "tokens.in=", in: fact)
    }

    static func tokensOut(in fields: [String: JSONValue]) -> UInt64? {
        if let direct = fields["tokens_out"]?.uint64Value { return direct }
        guard let fact = fields["fact"]?.stringValue else { return nil }
        return uintValue(prefix: "tokens.output=", in: fact)
            ?? uintValue(prefix: "tokens.out=", in: fact)
    }

    static func tool(in fields: [String: JSONValue]) -> String? {
        if let direct = fields["tool"]?.stringValue { return direct }
        guard let fact = fields["fact"]?.stringValue else { return nil }
        return toolName(in: fact)
    }
}

/// One request within a conversation (`model_call` request/reply pair + its `tool_call` lines).
struct TrafficRequestEntry: Identifiable {
    let id: String
    let computerScope: RecordScope
    let conversation: String
    let requestText: String
    var reqLine: PresentedRecordLine?
    var repLine: PresentedRecordLine?
    var toolLines: [PresentedRecordLine]
    var toolRequestCount: Int
    var lines: [PresentedRecordLine]
    var newestOrder: Int
    var model: String? = nil
    var provider: String? = nil
    var tokensIn: UInt64? = nil
    var tokensOut: UInt64? = nil
}

/// One conversation segment in the Traffic lens, holding its requests newest-first.
struct TrafficConversation: Identifiable {
    let id: String
    let computerScope: RecordScope
    let conversation: String
    let provider: String?
    let model: String?
    let requests: [TrafficRequestEntry]

    static func build(_ calls: [PresentedRecordLine]) -> [TrafficConversation] {
        struct MutableConv {
            let id: String
            let scope: RecordScope
            let conversation: String
            var provider: String?
            var model: String?
            var reqOrder: [String] = []
            var reqs: [String: TrafficRequestEntry] = [:]
            var newestOrder: Int = 0
        }

        var convOrder: [String] = []
        var convs: [String: MutableConv] = [:]

        for (index, presented) in calls.enumerated() {
            let line = presented.line
            let f = line.fields
            let convName = TrafficFactParser.conversation(in: f) ?? "—"
            let convKey = "\(line.computer)|\(convName)"
            if convs[convKey] == nil {
                convOrder.append(convKey)
                convs[convKey] = MutableConv(id: convKey, scope: line.computer, conversation: convName)
            }
            var conv = convs[convKey]!
            conv.newestOrder = index

            let reqText: String
            let reqKey: String
            if let reqVal = f["request"] {
                reqText = WorkspaceRecordText.scalar(reqVal)
                reqKey = "r:\(reqText)"
            } else {
                reqText = "\(line.seq)"
                reqKey = "s:\(line.seq)"
            }
            let entryId = "\(convKey)|\(reqKey)"
            if conv.reqs[reqKey] == nil {
                conv.reqOrder.append(reqKey)
                conv.reqs[reqKey] = TrafficRequestEntry(
                    id: entryId, computerScope: line.computer, conversation: convName,
                    requestText: reqText, reqLine: nil, repLine: nil, toolLines: [],
                    toolRequestCount: 0, lines: [], newestOrder: index)
            }
            var entry = conv.reqs[reqKey]!
            entry.newestOrder = index
            entry.lines.append(presented)

            if line.kind == .modelCall {
                let side = f["side"]?.stringValue ?? ""
                if let m = TrafficFactParser.model(in: f) {
                    conv.model = m
                    entry.model = m
                }
                if let p = TrafficFactParser.provider(in: f) {
                    conv.provider = p
                    entry.provider = p
                }
                if let ti = TrafficFactParser.tokensIn(in: f) { entry.tokensIn = ti }
                if let to = TrafficFactParser.tokensOut(in: f) { entry.tokensOut = to }
                if side == "request" || (side.isEmpty && f["status"] == nil) {
                    entry.reqLine = presented
                } else {
                    entry.repLine = presented
                }
            } else if line.kind == .toolCall {
                entry.toolLines.append(presented)
                let side = f["side"]?.stringValue ?? ""
                if side == "request" || side.isEmpty {
                    entry.toolRequestCount += 1
                }
            }
            conv.reqs[reqKey] = entry
            convs[convKey] = conv
        }

        return convOrder
            .compactMap { convs[$0] }
            .sorted { $0.newestOrder > $1.newestOrder }
            .map { conv in
                let sortedReqs = conv.reqOrder
                    .compactMap { conv.reqs[$0] }
                    .sorted { $0.newestOrder > $1.newestOrder }
                return TrafficConversation(
                    id: conv.id, computerScope: conv.scope, conversation: conv.conversation,
                    provider: conv.provider, model: conv.model, requests: sortedReqs)
            }
    }

    static func filter(_ conversations: [TrafficConversation], query: String) -> [TrafficConversation] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return conversations }
        return conversations.compactMap { conv in
            let convMatches = conv.conversation.lowercased().contains(q)
                || (conv.model?.lowercased().contains(q) ?? false)
                || (conv.provider?.lowercased().contains(q) ?? false)
            if convMatches { return conv }
            let matchedReqs = conv.requests.filter { req in
                if "request \(req.requestText)".lowercased().contains(q) { return true }
                return req.toolLines.contains { tool in
                    let f = tool.line.fields
                    let name = f["tool"]?.stringValue ?? ""
                    let target = f["command"]?.stringValue ?? f["path"]?.stringValue ?? ""
                    return name.lowercased().contains(q) || target.lowercased().contains(q)
                }
            }
            guard !matchedReqs.isEmpty else { return nil }
            return TrafficConversation(
                id: conv.id, computerScope: conv.computerScope, conversation: conv.conversation,
                provider: conv.provider, model: conv.model, requests: matchedReqs)
        }
    }
}

// MARK: - List

private struct TrafficConversationList: View {
    let store: RavineStore
    let conversations: [TrafficConversation]
    let selectionId: String?
    let whole: SpanWholeness
    let onSelect: (String) -> Void
    let onDoubleClick: (String) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(conversations) { conv in
                    Section {
                        ForEach(conv.requests) { req in
                            TrafficRequestRowView(
                                request: req,
                                isSelected: req.id == selectionId,
                                onSelect: { onSelect(req.id) },
                                onDoubleClick: { onDoubleClick(req.id) })
                                .id(req.id)
                        }
                    } header: {
                        conversationHeader(conv)
                    }
                }
            }
        }
        .defaultScrollAnchor(.top)
        .workspaceHardScrollTop()
    }

    private func conversationHeader(_ conv: TrafficConversation) -> some View {
        let compName = computerName(for: conv.computerScope)
        let metaParts: [String] = {
            var parts = [compName]
            if let p = conv.provider, !p.isEmpty { parts.append(p) }
            if let m = conv.model, !m.isEmpty { parts.append(m) }
            parts.append(whole.count(conv.requests.count, one: "request", many: "requests"))
            return parts
        }()
        return HStack(spacing: 8) {
            Text("CONVERSATION")
                .font(RavineFonts.font(size: 10.5, weight: .medium))
                .tracking(0.84)
                .foregroundStyle(palette.ink3)
            Text(conv.conversation)
                .font(RavineFonts.monoFont(size: 11.5))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
            Text(verbatim: "· \(metaParts.joined(separator: " · "))")
                .font(RavineFonts.monoFont(size: 11.5))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
            if let badge = SpanWholenessBadge.of(whole) {
                if badge == .gap {
                    WorkbenchInlineTag(text: "gap", style: .miniGap)
                        .help(SpanWholenessBadge.help(for: whole) ?? "Totals miss lines in a gap")
                } else {
                    SpanWholenessChip(whole: whole)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: DesignTokens.Layout.rowHeight)
        .background(palette.e0)
        .accessibilityAddTraits(.isHeader)
    }

    private func computerName(for scope: RecordScope) -> String {
        switch scope {
        case .engine: return "engine"
        case .computer(let id):
            return store.observedComputerNames[id]
                ?? store.projection?.computer(id)?.name
                ?? "computer-\(id)"
        }
    }
}

private struct TrafficRequestRowView: View {
    let request: TrafficRequestEntry
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let rq = request.reqLine
        let rp = request.repLine
        let metric = rp.map { WorkbenchFormat.recordMetric(for: $0.line) } ?? ""
        HStack(spacing: 0) {
            Color.clear.frame(width: 12)
            HStack(spacing: 4) {
                Text("request")
                    .font(RavineFonts.font(size: 12.5))
                    .foregroundStyle(palette.ink2)
                Text(request.requestText)
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink2)
            }
            .frame(width: 96, alignment: .leading)
            .lineLimit(1)

            if let rq {
                Text(WorkbenchFormat.clock(ns: rq.line.timeNs))
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 94, alignment: .leading)
            } else {
                Text("—")
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink3)
                    .frame(width: 94, alignment: .leading)
            }

            HStack(spacing: 0) {
                if let rp {
                    let status = rp.line.fields["status"].map(WorkspaceRecordText.scalar) ?? ""
                    Text(verbatim: "reply \(status)")
                        .font(RavineFonts.font(size: 12.5))
                        .foregroundStyle(palette.ink)
                } else {
                    Text("no reply line")
                        .font(RavineFonts.font(size: 12.5))
                        .foregroundStyle(palette.ink3)
                }
                Text(verbatim: " · \(request.toolRequestCount) tool call\(request.toolRequestCount == 1 ? "" : "s")")
                    .font(RavineFonts.font(size: 12.5))
                    .foregroundStyle(palette.ink3)
            }
            .lineLimit(1)
            .truncationMode(.tail)

            Spacer(minLength: 8)

            if !metric.isEmpty {
                Text(metric)
                    .font(RavineFonts.monoFont(size: 12))
                    .foregroundStyle(palette.ink3)
                    .padding(.leading, 14)
                    .fixedSize()
            }
        }
        .padding(.trailing, 14)
        .frame(height: DesignTokens.Layout.rowHeight)
        .background(isSelected ? palette.e3 : (hovering ? palette.e2 : .clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onDoubleClick() }
        .onTapGesture(count: 1) { onSelect() }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Request \(request.requestText), \(request.toolRequestCount) tool calls")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Inspector

/// Typography for the traffic inspector's recorded JSON block: unverified reports stay slanted so
/// they never masquerade as observed facts.
enum TrafficInspectorStyle {
    static func recordedJSONUsesItalic(_ spec: EpistemicVisualSpec) -> Bool {
        spec.usesItalicText
    }

    static func recordedJSONFont(_ spec: EpistemicVisualSpec) -> Font {
        .ravineMono(.body, italic: recordedJSONUsesItalic(spec))
    }
}

/// Sliding 340pt workbench Traffic Inspector (`e1` surface).
private struct TrafficRequestInspector: View {
    let request: TrafficRequestEntry?
    let isTampered: (PresentedRecordLine) -> Bool
    let onClose: @MainActor () -> Void
    var onJumpToLine: (@MainActor (UInt64) -> Void)?

    @State private var rawOpen = false
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let request {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: "Request \(request.requestText)")
                            .font(.ravine(.body, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text(request.conversation)
                            .font(.ravineMono(.small))
                            .foregroundStyle(palette.ink3)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                } else {
                    Text("Inspector")
                        .font(.ravine(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                }
                Spacer(minLength: 8)
                IconButton(symbol: "xmark", title: "Close inspector (⌘I)", compact: true, action: onClose)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: Metrics.lensbarHeight)
            .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let request {
                        inspectorBody(request)
                    } else {
                        Text("Nothing selected")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink3)
                    }
                }
                .padding(.top, 12)
                .padding(.horizontal, 14)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .workspaceHardScrollTop()
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func inspectorBody(_ request: TrafficRequestEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Request side")
            if let rq = request.reqLine {
                let f = rq.line.fields
                VStack(alignment: .leading, spacing: 5) {
                    seqLinkRow("seq", seq: rq.line.seq)
                    kvRow("provider", request.provider ?? f["provider"]?.stringValue ?? "—")
                    kvRow("model", request.model ?? f["model"]?.stringValue ?? "—")
                    kvRow("↑ out", f["bytes_out"]?.uint64Value.map(WorkbenchFormat.bytes) ?? "—")
                    kvRow("time", RecorderModel.clock(ns: rq.line.timeNs), help: rq.line.timeString)
                }
            } else {
                Text("No request line in this span.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Reply side")
            if let rp = request.repLine {
                let f = rp.line.fields
                VStack(alignment: .leading, spacing: 5) {
                    seqLinkRow("seq", seq: rp.line.seq)
                    kvRow("status", f["status"].map(WorkspaceRecordText.scalar) ?? "—")
                    kvRow("tokens in", (request.tokensIn ?? f["tokens_in"]?.uint64Value).map(WorkbenchFormat.number) ?? "—")
                    kvRow("tokens out", (request.tokensOut ?? f["tokens_out"]?.uint64Value).map(WorkbenchFormat.number) ?? "—")
                    kvRow("took", (f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value).map(WorkbenchFormat.durationMs) ?? "—")
                }
            } else {
                Text("No reply line in this span.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            let totalCalls = request.toolLines.count
            let recentCalls = TrafficGroup.recentRows(Array(request.toolLines.reversed()))
            HStack(spacing: 8) {
                sectionTitle("Tool calls")
                Text(WorkbenchFormat.number(request.toolRequestCount))
                    .font(.ravineMono(.caption))
                    .foregroundStyle(palette.ink3)
            }
            if totalCalls > TrafficGroup.inspectorRowLimit {
                Text(verbatim: "Showing newest \(TrafficGroup.inspectorRowLimit) of \(totalCalls)")
                    .font(.ravine(.caption))
                    .foregroundStyle(palette.ink3)
            }
            if recentCalls.isEmpty {
                Text("None.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(recentCalls) { other in
                        let f = other.line.fields
                        let tool = TrafficFactParser.tool(in: f) ?? "tool"
                        let side = f["side"]?.stringValue ?? ""
                        let target = f["command"]?.stringValue ?? f["path"]?.stringValue ?? ""
                        let detail: String = if side == "reply" || f["exit"] != nil {
                            "\(tool) · reply · exit \(f["exit"].map(WorkspaceRecordText.scalar) ?? "0")"
                        } else {
                            "\(tool)\(side.isEmpty ? "" : " · \(side)")\(target.isEmpty ? "" : " · \(target)")"
                        }
                        let trailing: String = if side == "reply",
                            let ms = f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value {
                            WorkbenchFormat.durationMs(ms)
                        } else {
                            WorkbenchFormat.clock(ns: other.line.timeNs)
                        }
                        let alert = other.kind != .opinion && WorkspaceRecordText.isAlert(other.line)
                        TrafficToolCallLinkRow(
                            seq: other.line.seq,
                            text: detail,
                            trailing: trailing,
                            action: { onJumpToLine?(other.line.seq) }
                        ) {
                            EpistemicRail(kind: other.kind, alert: alert, tampered: isTampered(other))
                        }
                    }
                }
            }
        }

        if let row = request.reqLine ?? request.repLine ?? request.lines.last {
            let spec = row.visual
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    rawOpen.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.ink3)
                            .rotationEffect(.degrees(rawOpen ? 90 : 0))
                            .ravineAnimation(Motion.select, value: rawOpen)
                        Text("Raw line")
                            .font(.ravine(.small))
                            .foregroundStyle(palette.ink2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if rawOpen {
                    let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
                    ScrollView(.horizontal) {
                        WorkspaceRecordedJSON(line: row.line, font: TrafficInspectorStyle.recordedJSONFont(spec))
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                    .background(shape.fill(palette.e0))
                    .overlay(shape.strokeBorder(palette.line, lineWidth: 1))
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(RavineFonts.font(size: 10.5, weight: .medium))
            .textCase(.uppercase)
            .tracking(0.95)
            .foregroundStyle(palette.ink3)
    }

    private func seqLinkRow(_ key: String, seq: UInt64) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
                .frame(width: 86, alignment: .leading)
            SeqJumpButton(seq: seq) { onJumpToLine?(seq) }
            Spacer(minLength: 0)
        }
    }

    private func kvRow(_ key: String, _ value: String, help: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
                .frame(width: 86, alignment: .leading)
                .lineLimit(1)
            let v = Text(value)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let help { v.help(help) } else { v }
            Spacer(minLength: 0)
        }
    }
}

private struct TrafficToolCallLinkRow<Rail: View>: View {
    let seq: UInt64
    let text: String
    let trailing: String
    let action: @MainActor () -> Void
    @ViewBuilder let rail: () -> Rail

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                rail()
                    .frame(height: 18)
                Text(WorkbenchFormat.number(seq))
                    .font(.ravineMono(.small))
                    .foregroundStyle(palette.ink3)
                    .frame(width: 52, alignment: .trailing)
                Text(text)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(trailing)
                    .font(.ravineMono(.caption))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                    .fill(hovering ? palette.e3 : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
    }
}

private struct SeqJumpButton: View {
    let seq: UInt64
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            Text(verbatim: "\(WorkbenchFormat.number(seq)) ↗")
                .font(.ravineMono(.small))
                .foregroundStyle(hovering ? palette.clay : palette.ink)
                .underline(true, pattern: .dot, color: hovering ? palette.clay : palette.ink3)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
