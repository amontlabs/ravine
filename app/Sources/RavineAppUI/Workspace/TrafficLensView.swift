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
    var sharedSpan: WorkspaceSpan? = nil
    var externalFilter: String? = nil
    var showsInspector: Bool = true
    /// The line whose call to show, asked from the Record lens.
    var selectedLineRequest: RecordLineID? = nil
    var stepEvent: LensStepEvent? = nil
    var onCountChange: (@MainActor (Int) -> Void)? = nil
    var onSelectionSpanChange: (@MainActor (SelectedRecordTimeSpan?) -> Void)? = nil
    var onOpenInspector: (@MainActor () -> Void)? = nil
    var onCloseInspector: (@MainActor () -> Void)? = nil
    var onJumpToLine: (@MainActor (RecordLineID) -> Void)? = nil
    var onClearFilter: (@MainActor () -> Void)? = nil

    @State private var selectionId: String?
    @State private var reveal: RowReveal<String>?
    @State private var cache = LastValueCache<SpanLinesKey, TrafficCalls>()
    @Environment(\.palette) private var palette
    @Environment(\.workspaceSuppressesInspector) private var suppressesInspector

    private var effectiveFilter: String {
        (externalFilter ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let span = sharedSpan ?? WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let whole = SpanWholeness(span)
        let cached = cache.value(for: SpanLinesKey(store: store, computerId: computerId, span: span)) {
            TrafficCalls(span.receiptLines)
        }
        let allConversations = cached.conversations
        let filteredConversations = TrafficConversation.filter(allConversations, query: effectiveFilter)
        let allRequestsCount = cached.requestCount
        let selectedRequest = resolveSelected(in: filteredConversations)
        let pin = store.feed(computerId).verifyFailure
        let selectionSpan = computeSelectionSpan(selectedRequest)

        HStack(spacing: 0) {
            VStack(spacing: 0) {
                WorkspaceSpanNotices(store: store, span: span, failure: pin, computerId: computerId)
                // A panel folds the whole record as it is now: shown on the live computer only.
                if scope.isLive {
                    ExtensionPanelsStrip(store: store, computerId: computerId)
                }
                Group {
                    if WorkspaceRecordState.blocks(span) {
                        centered(WorkspaceRecordState(store: store, computerId: computerId, span: span))
                    } else if !cached.hasCalls {
                        if !whole.mayLackLines {
                            centered(
                                Text(LensEmptyText.traffic(filtered: false))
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
                                Text(LensEmptyText.traffic(filtered: true))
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
                            reveal: reveal,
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
            .padding(.top, Metrics.lensbarHeight)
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
        .onChange(of: selectedLineRequest, initial: true) { _, line in
            guard let line, let request = TrafficConversation.request(holding: line, in: allConversations) else { return }
            show(request.id, among: filteredConversations)
        }
        .onChange(of: stepEvent) { _, event in
            guard let event else { return }
            let flat = filteredConversations.flatMap(\.requests)
            guard !flat.isEmpty else { return }
            switch event.action {
            case .newest:
                show(flat[0].id, among: filteredConversations)
            case .step(let delta):
                let cur = selectedRequest.flatMap { sel in flat.firstIndex { $0.id == sel.id } } ?? 0
                let next = min(max(cur + delta, 0), flat.count - 1)
                show(flat[next].id, among: filteredConversations)
            }
        }
        .onChange(of: selectionSpan, initial: true) { _, nextSpan in
            onSelectionSpanChange?(nextSpan)
        }
    }

    /// Selects a request and brings its row into view.
    private func show(_ id: String, among conversations: [TrafficConversation]) {
        selectionId = id
        reveal = RowReveal(id, among: conversations.flatMap { [$0.id] + $0.requests.map(\.id) })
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

    private func computeSelectionSpan(_ request: TrafficRequestEntry?) -> SelectedRecordTimeSpan? {
        guard let line = (request?.reqLine ?? request?.lines.first)?.line else { return nil }
        let cid: UInt64 = if case .computer(let c) = line.computer { c } else { computerId }
        return SelectedRecordTimeSpan(computerId: cid, startNs: line.timeNs, endNs: line.timeNs)
    }

    private func centered(_ view: some View) -> some View {
        view.fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The calls of a span, as the lens lists them.
private struct TrafficCalls {
    let conversations: [TrafficConversation]
    let requestCount: Int
    let hasCalls: Bool

    init(_ lines: [RecordLine]) {
        conversations = TrafficConversation.build(lines)
        requestCount = conversations.reduce(0) { $0 + $1.requests.count }
        hasCalls = !conversations.isEmpty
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

/// Reads the one fact each line of a model call holds, as the boundary writes it
/// (`engine/src/helper/decoders/facts.zig`): `model_asked=claude-sonnet-5-6`, `tokens.input=120`, or
/// `tool_call index=0 runs=program kind=tool_use id=toolu_1 name=bash`. A text in quotes is read
/// without them.
enum TrafficFactParser {
    /// The value of the fact that begins with `prefix`: the whole rest, spaces too.
    static func stringValue(prefix: String, in fact: String) -> String? {
        guard fact.hasPrefix(prefix) else { return nil }
        return unquoted(fact.dropFirst(prefix.count))
    }

    private static func unquoted(_ text: Substring) -> String {
        guard text.count >= 2, text.first == "\"", text.last == "\"" else { return String(text) }
        return String(text.dropFirst().dropLast())
    }

    /// A field of a fact about a tool. Its place and who runs it come first, before any text of the
    /// program's or the provider's, and are read from there. The texts are written as they are, so
    /// one can hold what looks like a later field: a text ends at the next field's mark only when
    /// that mark comes once in the rest, and a field that could be read two ways is not read, as the
    /// engine's panels do.
    static func toolField(_ key: String, in fact: String) -> String? {
        let keys: [String]
        if fact.hasPrefix("tool_call ") {
            keys = ["kind", "id", "name"]
        } else if fact.hasPrefix("tool_declared ") {
            keys = ["kind", "name"]
        } else {
            return nil
        }
        var rest = fact.drop { $0 != " " }
        for name in ["index", "runs"] {
            guard rest.hasPrefix(" \(name)=") else { return nil }
            rest = rest.dropFirst(name.count + 2)
            let value = rest.prefix { $0 != " " }
            if name == key { return String(value) }
            rest = rest[value.endIndex...]
        }
        for (at, name) in keys.enumerated() where rest.hasPrefix(" \(name)=") {
            rest = rest.dropFirst(name.count + 2)
            let next = keys[(at + 1)...].lazy.map { " \($0)=" }.first { rest.contains($0) }
            var value = rest
            if let next, let mark = rest.range(of: next) {
                guard !rest[mark.upperBound...].contains(next) else { return nil }
                value = rest[..<mark.lowerBound]
                rest = rest[mark.lowerBound...]
            } else if value.hasSuffix(" cut=true") {
                value = value.dropLast(" cut=true".count)
            }
            if name == key { return unquoted(value) }
        }
        return nil
    }

    static func uintValue(prefix: String, in fact: String) -> UInt64? {
        guard fact.hasPrefix(prefix) else { return nil }
        let digits = fact.dropFirst(prefix.count).prefix { $0.isNumber }
        return UInt64(digits)
    }

    static func conversation(in fields: [String: JSONValue]) -> String? {
        if let direct = TrafficGroup.conversationKeys.lazy.compactMap({ fields[$0].map(WorkspaceRecordText.scalar) }).first {
            return direct
        }
        guard let fact = fields["fact"]?.stringValue else { return nil }
        return stringValue(prefix: "conversation=", in: fact)
    }

    static func requestIndex(in fields: [String: JSONValue]) -> String? {
        if let direct = fields["request"] {
            let s = WorkspaceRecordText.scalar(direct)
            if !s.isEmpty { return s }
        }
        guard let fact = fields["fact"]?.stringValue else { return nil }
        return stringValue(prefix: "request=", in: fact)
            ?? stringValue(prefix: "request_id=", in: fact)
    }

    /// The model a line says was asked for.
    static func modelAsked(in fields: [String: JSONValue]) -> String? {
        if let m = fields["model"]?.stringValue, fields["side"]?.stringValue != "reply" { return m }
        // A format whose requests name their model in the path has it as a field of the line.
        return fields["model_asked"]?.stringValue ?? fields["fact"]?.stringValue.flatMap { stringValue(prefix: "model_asked=", in: $0) }
    }

    /// The model a line says answered, which can have another name than the one asked for.
    static func modelAnswered(in fields: [String: JSONValue]) -> String? {
        if let m = fields["model"]?.stringValue, fields["side"]?.stringValue == "reply" { return m }
        return fields["fact"]?.stringValue.flatMap { stringValue(prefix: "model_answered=", in: $0) }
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
        return toolField("name", in: fact).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Which run of the helper of a computer wrote each line. A run numbers its connections from one, and
/// says a number of its own in the mark that opens each count of its lines: the recorder can open
/// several for one run.
struct HelperRuns: Sendable {
    private struct Scope: Sendable {
        /// The run of each count whose mark is held.
        var ofCount: [String: String] = [:]
        /// The run that was going when the lines held begin: that of the first mark, unless the
        /// computer started before it.
        var first: String?
        var started = false
    }

    private var scopes: [RecordScope: Scope] = [:]

    /// `lines` come oldest first.
    init(_ lines: [RecordLine]) {
        for line in lines where line.is == .fact {
            switch line.kind {
            case .mark:
                guard line.fields["mark"]?.stringValue == "count_open", let count = Self.count(of: line),
                      let run = line.fields["process"].map(WorkspaceRecordText.scalar)
                else { continue }
                var scope = scopes[line.computer, default: Scope()]
                scope.ofCount[count] = run
                if !scope.started, scope.first == nil { scope.first = run }
                scopes[line.computer] = scope
            case .event(.computerState):
                switch line.fields["state"]?.stringValue {
                case "setting_up", "starting", "restoring", "stopped": scopes[line.computer, default: Scope()].started = true
                default: break
                }
            default: break
            }
        }
    }

    private static func count(of line: RecordLine) -> String? {
        guard case .object(let count)? = line.fields["count"] else { return nil }
        return count["id"].map(WorkspaceRecordText.scalar)
    }

    /// The run that wrote `line`; nil for one of an older record, which holds no count.
    func run(of line: RecordLine) -> String? {
        guard let count = Self.count(of: line) else { return nil }
        let scope = scopes[line.computer]
        return scope?.ofCount[count] ?? scope?.first ?? "count \(count)"
    }
}

/// The call a line is about, on its computer: the request a connection numbers, since each
/// connection counts its own from one. Lines that name no connection name their conversation.
struct TrafficCallKey: Hashable {
    /// A connection of a computer. Its number begins again at one each time the computer starts, and
    /// with it a new run of the helper.
    struct Connection: Hashable {
        let scope: RecordScope
        let run: String?
        let number: String

        init?(_ line: RecordLine, in runs: HelperRuns) {
            guard let id = line.fields["id"] else { return nil }
            scope = line.computer
            number = WorkspaceRecordText.scalar(id)
            run = runs.run(of: line)
        }
    }

    let scope: RecordScope
    let connection: Connection?
    let conversation: String?
    let request: String

    init?(_ line: RecordLine, in runs: HelperRuns) {
        guard let request = TrafficFactParser.requestIndex(in: line.fields) else { return nil }
        scope = line.computer
        self.request = request
        connection = Connection(line, in: runs)
        conversation = connection == nil ? TrafficFactParser.conversation(in: line.fields) : nil
    }

    /// `2` in a conversation the lines name, `7·2` for the second request of connection 7.
    var text: String { connection.map { "\($0.number)·\(request)" } ?? request }
}

/// Tells apart the calls one request carries: a WebSocket is one request, and its program sends call after
/// call over it. What it asks once the reply before told its counts, its end or its failure begins the
/// next, as the engine's panels count them (`engine/src/panels/eval.zig`).
struct TrafficCallTurns {
    private var replied: Set<TrafficCallKey> = []

    /// Whether `line` of the call `key`, which comes after the others read, begins another.
    mutating func begins(_ line: RecordLine, _ key: TrafficCallKey) -> Bool {
        guard let fact = line.fields["fact"]?.stringValue else { return false }
        switch line.fields["side"]?.stringValue {
        case "request": return replied.remove(key) != nil
        case "reply":
            if ["tokens.", "stop=", "failure="].contains(where: fact.hasPrefix) { replied.insert(key) }
            return false
        default: return false
        }
    }
}

/// One request within a conversation (`model_call` request/reply pair + its `tool_call` lines).
struct TrafficRequestEntry: Identifiable {
    let id: String
    let computerScope: RecordScope
    let conversation: String
    /// `7·2`, and `7·2·3` for the third call of a request that carries several.
    let requestText: String
    var reqLine: PresentedRecordLine?
    var repLine: PresentedRecordLine?
    var toolLines: [PresentedRecordLine]
    var toolRequestCount: Int
    var lines: [PresentedRecordLine]
    var newestOrder: Int
    var modelAsked: String? = nil
    var modelAnswered: String? = nil
    var provider: String? = nil
    var tokensIn: UInt64? = nil
    var tokensOut: UInt64? = nil
    var status: String? = nil
    /// What stands out of how the request or the reply was read, in the words of the Record lens: that
    /// Ravine could not read all of it, before that two readers can read it differently.
    var unread: String? = nil

    /// `reply 200`, `reply` of one whose status is not known, or that no line of it is there.
    var replyText: String { repLine == nil ? "no reply line" : status.map { "reply \($0)" } ?? "reply" }

    var toolCallsText: String { "\(toolRequestCount) tool call\(toolRequestCount == 1 ? "" : "s")" }

    /// Its tokens and how long it took, as far as they are known.
    var metric: String {
        [
            tokensIn.map { "\(WorkbenchFormat.tokens($0)) in" }, tokensOut.map { "\(WorkbenchFormat.tokens($0)) out" },
            repLine.flatMap { $0.line.fields["ms"]?.uint64Value ?? $0.line.fields["duration_ms"]?.uint64Value }.map(WorkbenchFormat.durationMs),
        ].compactMap { $0 }.joined(separator: " · ")
    }

    /// Its row as VoiceOver reads it: all the row shows.
    var spokenText: String {
        [
            "Request \(requestText)", reqLine.map { WorkbenchFormat.clock(ns: $0.line.timeNs) }, replyText, unread, toolCallsText,
            metric.isEmpty ? nil : metric,
        ].compactMap { $0 }.joined(separator: ", ")
    }
}

/// One conversation segment in the Traffic lens, holding its requests newest-first.
struct TrafficConversation: Identifiable {
    let id: String
    let computerScope: RecordScope
    let conversation: String
    let provider: String?
    let modelAsked: String?
    let modelAnswered: String?
    let requests: [TrafficRequestEntry]

    /// Whether a line names the conversation, or the calls are those no line ties to one.
    var isNamed: Bool { conversation != "—" }

    /// What its header says: first what Ravine counted and saw, last the names the program and the
    /// provider chose, which can be long and say anything.
    func header(count: String, computer: String) -> RecordPhrase {
        var words: RecordPhrase = "\(count)"
        if let provider, !provider.isEmpty { words = words + " · \(name: provider)" }
        words = words + " · \(name: computer)"
        if isNamed { words = words + " · conversation \(name: conversation)" }
        if let modelAsked, !modelAsked.isEmpty { words = words + " · asks for \(name: modelAsked)" }
        if let modelAnswered, !modelAnswered.isEmpty { words = words + " · answered by \(name: modelAnswered)" }
        return words
    }

    /// The model calls among `lines`, which come oldest first, each joined from its lines: those the
    /// boundary wrote of what it read, and of the connection and the reply that carried them.
    static func build(_ lines: [RecordLine]) -> [TrafficConversation] {
        struct Group {
            let scope: RecordScope
            let conversation: String
            var requests: [TrafficRequestEntry] = []
        }

        let runs = HelperRuns(lines)
        // What a program inside reports of its own calls is not something Ravine saw: it is in the
        // Record lens, marked as a report.
        let lines = lines.filter { $0.is == .fact }
        var conversations: [TrafficCallKey: String] = [:]
        var statuses: [TrafficCallKey: String] = [:]
        var replies: [TrafficCallKey: RecordLine] = [:]
        var hosts: [TrafficCallKey.Connection: String] = [:]
        for line in lines {
            switch line.kind {
            case .modelCall, .toolCall:
                if let key = TrafficCallKey(line, in: runs), let name = TrafficFactParser.conversation(in: line.fields) {
                    conversations[key] = name
                }
            case .reply:
                if let key = TrafficCallKey(line, in: runs), let status = line.fields["status"] {
                    statuses[key] = WorkspaceRecordText.scalar(status)
                    // The reply to a request for a WebSocket opens it, and answers none of its calls.
                    if statuses[key] != "101" { replies[key] = line }
                }
                fallthrough
            case .hostReached, .request:
                if let connection = TrafficCallKey.Connection(line, in: runs), let host = line.fields["host"]?.stringValue, !host.isEmpty {
                    hosts[connection] = host
                }
            default: break
            }
        }

        var requests: [TrafficRequestEntry] = []
        var indexByCall: [TrafficCallKey: Int] = [:]
        var turns = TrafficCallTurns()
        var turnsOfCall: [TrafficCallKey: Int] = [:]
        for (order, line) in lines.enumerated() where line.kind == .modelCall || line.kind == .toolCall {
            let f = line.fields
            let key = TrafficCallKey(line, in: runs)
            if let key, turns.begins(line, key) {
                indexByCall[key] = nil
                turnsOfCall[key, default: 1] += 1
            }
            let turn = key.flatMap { turnsOfCall[$0] }
            let at: Int
            if let known = key.flatMap({ indexByCall[$0] }) {
                at = known
            } else {
                at = requests.count
                let name = key.flatMap { conversations[$0] } ?? TrafficFactParser.conversation(in: f)
                requests.append(TrafficRequestEntry(
                    // Its first line names it: no other call holds that one.
                    id: "\(line.computer)|\(line.seq)",
                    computerScope: line.computer, conversation: name ?? "—", requestText: (key?.text ?? "\(line.seq)") + (turn.map { "·\($0)" } ?? ""),
                    reqLine: nil, repLine: nil, toolLines: [], toolRequestCount: 0, lines: [], newestOrder: order,
                    provider: key?.connection.flatMap { hosts[$0] },
                    status: key.flatMap { statuses[$0] }))
                if let key { indexByCall[key] = at }
            }
            let presented = PresentedRecordLine(line)
            requests[at].newestOrder = order
            requests[at].lines.append(presented)
            let side = f["side"]?.stringValue ?? ""
            let fact = f["fact"]?.stringValue
            if line.kind == .toolCall {
                requests[at].toolLines.append(presented)
                // The boundary writes a tool the model asked for on the reply that asks for it.
                if fact.map({ $0.hasPrefix("tool_call ") }) ?? (side == "request" || side.isEmpty) {
                    requests[at].toolRequestCount += 1
                }
                continue
            }
            if let m = TrafficFactParser.modelAsked(in: f) { requests[at].modelAsked = m }
            if let m = TrafficFactParser.modelAnswered(in: f) { requests[at].modelAnswered = m }
            if let p = TrafficFactParser.provider(in: f) { requests[at].provider = p }
            if let ti = TrafficFactParser.tokensIn(in: f) { requests[at].tokensIn = ti }
            if let to = TrafficFactParser.tokensOut(in: f) { requests[at].tokensOut = to }
            if let unread = ModelFactWords.unread(line), requests[at].unread != ModelFactWords.notReadInFull {
                requests[at].unread = unread
            }
            if let st = f["status"] { requests[at].status = WorkspaceRecordText.scalar(st) }
            if side == "request" || (side.isEmpty && f["status"] == nil) {
                // The first line of a side is where it begins.
                requests[at].reqLine = requests[at].reqLine ?? presented
            } else if fact == nil || requests[at].repLine == nil {
                requests[at].repLine = presented
            }
        }
        // A reply with nothing in it to note has its own line and no other.
        for (key, at) in indexByCall where requests[at].repLine == nil {
            requests[at].repLine = replies[key].map(PresentedRecordLine.init)
        }

        var groups: [String: Group] = [:]
        for request in requests.sorted(by: { $0.newestOrder > $1.newestOrder }) {
            let key = "\(request.computerScope)|\(request.conversation)"
            groups[key, default: Group(scope: request.computerScope, conversation: request.conversation)].requests.append(request)
        }
        return groups.map { key, group in
            // Calls no line ties together may be of several models: what they share is said, no more.
            let named = group.conversation != "—"
            func isShared(_ value: KeyPath<TrafficRequestEntry, String?>) -> Bool {
                named || Set(group.requests.compactMap { $0[keyPath: value] }).count == 1
            }
            func shared(_ value: KeyPath<TrafficRequestEntry, String?>, of request: TrafficRequestEntry?) -> String? {
                isShared(value) ? request?[keyPath: value] : nil
            }
            // Both names are of one call, the newest that says one: a model asked for in one call never
            // stands beside the one that answered another.
            let model = group.requests.first { $0.modelAsked != nil || $0.modelAnswered != nil }
            return TrafficConversation(
                id: key, computerScope: group.scope, conversation: group.conversation,
                provider: shared(\.provider, of: group.requests.first { $0.provider != nil }),
                modelAsked: shared(\.modelAsked, of: model), modelAnswered: shared(\.modelAnswered, of: model),
                requests: group.requests)
        }
        .sorted { ($0.requests.first?.newestOrder ?? 0) > ($1.requests.first?.newestOrder ?? 0) }
    }

    /// How many calls `build` makes of `lines`.
    static func callCount(_ lines: [RecordLine]) -> Int {
        let runs = HelperRuns(lines)
        var calls: Set<TrafficCallKey> = []
        var turns = TrafficCallTurns()
        var count = 0
        for line in lines where line.is == .fact && (line.kind == .modelCall || line.kind == .toolCall) {
            guard let key = TrafficCallKey(line, in: runs) else { count += 1; continue }
            if calls.insert(key).inserted { count += 1 }
            if turns.begins(line, key) { count += 1 }
        }
        return count
    }

    /// The request that holds `line`.
    static func request(holding line: RecordLineID, in conversations: [TrafficConversation]) -> TrafficRequestEntry? {
        conversations.lazy.flatMap(\.requests).first { request in
            request.computerScope == line.scope && request.lines.contains { $0.line.seq == line.seq }
        }
    }

    static func filter(_ conversations: [TrafficConversation], query: String) -> [TrafficConversation] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return conversations }
        func found(_ names: [String?]) -> Bool { names.contains { $0.map { RecordPhrase.finds(q, inName: $0) } ?? false } }
        return conversations.compactMap { conv in
            if found([conv.conversation, conv.modelAsked, conv.modelAnswered, conv.provider]) { return conv }
            let matchedReqs = conv.requests.filter { req in
                if found(["request \(req.requestText)", req.modelAsked, req.modelAnswered, req.provider]) { return true }
                return req.toolLines.contains { tool in
                    let f = tool.line.fields
                    return found([TrafficFactParser.tool(in: f), f["command"]?.stringValue ?? f["path"]?.stringValue])
                }
            }
            guard !matchedReqs.isEmpty else { return nil }
            return TrafficConversation(
                id: conv.id, computerScope: conv.computerScope, conversation: conv.conversation,
                provider: conv.provider, modelAsked: conv.modelAsked, modelAnswered: conv.modelAnswered, requests: matchedReqs)
        }
    }
}

// MARK: - List

private struct TrafficConversationList: View {
    let store: RavineStore
    let conversations: [TrafficConversation]
    let selectionId: String?
    let reveal: RowReveal<String>?
    let whole: SpanWholeness
    let onSelect: (String) -> Void
    let onDoubleClick: (String) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        RevealingList(reveal: reveal) { ScrollView {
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
        .workspaceHardScrollTop() }
    }

    private func conversationHeader(_ conv: TrafficConversation) -> some View {
        let words = conv.header(
            count: whole.count(conv.requests.count, one: "request", many: "requests"), computer: store.recordName(conv.computerScope))
        return HStack(spacing: 8) {
            Text(verbatim: conv.isNamed ? "CONVERSATION" : "CONVERSATION —")
                .font(RavineFonts.font(size: 10.5, weight: .medium))
                .tracking(0.84)
                .foregroundStyle(palette.ink3)
                .fixedSize()
            Text(words.attributed(words: RavineFonts.font(size: 12), names: RavineFonts.monoFont(size: 11.5)))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
            SpanWholenessChip(whole: whole)
                .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: DesignTokens.Layout.rowHeight)
        .background(palette.e0)
        .accessibilityAddTraits(.isHeader)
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
        let metric = request.metric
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
                Text(verbatim: request.replyText)
                    .font(RavineFonts.font(size: 12.5))
                    .foregroundStyle(request.repLine == nil ? palette.ink3 : palette.ink)
                if let unread = request.unread {
                    Text(verbatim: " · \(unread)")
                        .font(RavineFonts.font(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.carmine)
                }
                Text(verbatim: " · \(request.toolCallsText)")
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
        .accessibilityLabel(request.spokenText)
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
    var onJumpToLine: (@MainActor (RecordLineID) -> Void)?

    @State private var rawOpen = false
    @Environment(\.palette) private var palette

    var body: some View {
        WorkbenchInspectorShell(
            hasSelection: request != nil,
            onClose: onClose
        ) {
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
        } content: {
            if let request {
                inspectorBody(request)
            }
        }
    }

    @ViewBuilder
    private func inspectorBody(_ request: TrafficRequestEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            WorkbenchSectionTitle(title: "Request side")
            if let rq = request.reqLine {
                let f = rq.line.fields
                VStack(alignment: .leading, spacing: 5) {
                    seqLinkRow("seq", line: rq.line)
                    WorkbenchKeyValueGrid(items: [
                        .init(key: "provider", value: request.provider ?? f["provider"]?.stringValue ?? "—"),
                        .init(key: "model", value: request.modelAsked.map(ShownText.escaped) ?? "—"),
                        .init(key: "↑ out", value: f["bytes_out"]?.uint64Value.map(WorkbenchFormat.bytes) ?? "—"),
                        .init(key: "time", value: RecorderModel.clock(ns: rq.line.timeNs), help: rq.line.timeString),
                    ])
                }
            } else {
                Text("No request line in this span.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            WorkbenchSectionTitle(title: "Reply side")
            if let rp = request.repLine {
                let f = rp.line.fields
                VStack(alignment: .leading, spacing: 5) {
                    seqLinkRow("seq", line: rp.line)
                    WorkbenchKeyValueGrid(items: [
                        .init(key: "status", value: request.status ?? "—"),
                        .init(key: "model", value: request.modelAnswered.map(ShownText.escaped) ?? "—"),
                        .init(key: "tokens in", value: (request.tokensIn ?? f["tokens_in"]?.uint64Value).map(WorkbenchFormat.number) ?? "—"),
                        .init(key: "tokens out", value: (request.tokensOut ?? f["tokens_out"]?.uint64Value).map(WorkbenchFormat.number) ?? "—"),
                        .init(key: "took", value: (f["ms"]?.uint64Value ?? f["duration_ms"]?.uint64Value).map(WorkbenchFormat.durationMs) ?? "—"),
                    ])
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
            WorkbenchSectionTitle(title: "Tool calls", detail: WorkbenchFormat.number(request.toolRequestCount))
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
                        let tool = ShownText.inRow(TrafficFactParser.tool(in: f) ?? "tool")
                        let side = f["side"]?.stringValue ?? ""
                        let target = ShownText.inRow(f["command"]?.stringValue ?? f["path"]?.stringValue ?? "")
                        let detail: String = if let fact = f["fact"]?.stringValue {
                            ModelFactWords.text(fact).text
                        } else if side == "reply" || f["exit"] != nil {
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
                        WorkbenchInspectorLinkRow(
                            seq: other.line.seq,
                            text: detail,
                            trailing: trailing,
                            action: { onJumpToLine?(other.line.lineID) }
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

    private func seqLinkRow(_ key: String, line: RecordLine) -> some View {
        WorkbenchKeyValueRow(key: key) {
            SeqJumpButton(seq: line.seq) { onJumpToLine?(line.lineID) }
        }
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
