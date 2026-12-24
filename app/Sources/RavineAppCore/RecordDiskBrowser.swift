import Foundation
import Observation
import RavineClient

/// Manages on-disk backward paging and full-record substring search for a computer's Record view
/// so users are never trapped inside the in-memory `RecordLog` window.
@MainActor
@Observable
public final class RecordDiskBrowser {
    public struct Context: Equatable, Sendable {
        public let computerId: UInt64
        public let history: String?
        public let afterSeq: UInt64?
        public let throughSeq: UInt64?
        public let sinceNs: Int64?
        public let untilNs: Int64?
        public let filter: RecordFilter
        public let kinds: Set<RecordQueryKind>?
        public let search: String

        public init(
            computerId: UInt64, history: String?, afterSeq: UInt64?, throughSeq: UInt64?,
            sinceNs: Int64?, untilNs: Int64?, filter: RecordFilter, kinds: Set<RecordQueryKind>?,
            search: String
        ) {
            self.computerId = computerId
            self.history = history
            self.afterSeq = afterSeq
            self.throughSeq = throughSeq
            self.sinceNs = sinceNs
            self.untilNs = untilNs
            self.filter = filter
            self.kinds = kinds
            self.search = search
        }
    }

    public private(set) var context: Context?
    /// Additional lines loaded from disk beyond the in-memory `RecordLog`, sorted ascending by `seq`.
    public private(set) var extraLines: [RecordLine] = []
    /// Monotonic counter incremented whenever `extraLines` changes.
    public private(set) var extraVersion: UInt64 = 0
    /// Exclusive upper-bound `seq` cursor to fetch the next older page; `nil` when start of span reached.
    public private(set) var nextBeforeSeq: UInt64?
    public private(set) var isLoadingOlder = false
    public private(set) var isSearchingDisk = false
    public private(set) var searchedFullDisk = false
    /// True once a browse or search pass walked all the way to the beginning of the span (`nextBeforeSeq == nil`).
    public private(set) var reachedStart = false
    /// True when the connected engine predates `record.browse` (protocol < v10) and cannot page disk.
    public private(set) var diskUnavailable = false
    public private(set) var error: String?

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var seenSeqs: Set<UInt64> = []

    public init() {}

    public var canLoadMore: Bool { !diskUnavailable && nextBeforeSeq != nil }

    /// Synchronizes the browser to the active workspace view and triggers a debounced full-record
    /// disk search when searching a truncated record (or loads the first page of a cut receipt span).
    public func sync(
        context next: Context,
        hasMissing: Bool,
        initialBeforeSeq: UInt64?,
        store: RavineStore,
        debounceMs: UInt64 = 180
    ) {
        if self.context != next {
            cancel()
            self.context = next
            resetData()
            nextBeforeSeq = hasMissing ? initialBeforeSeq : nil
            guard hasMissing else { return }
            if !next.search.isEmpty {
                startDiskSearch(context: next, store: store, debounceMs: debounceMs)
            } else if next.throughSeq != nil, nextBeforeSeq != nil {
                startLoadOlder(context: next, store: store, pageSize: 500)
            }
            return
        }

        // Same context: if lines were just evicted in live mode and we haven't paged yet, arm cursor.
        if hasMissing, nextBeforeSeq == nil, extraLines.isEmpty, !reachedStart, !searchedFullDisk, !diskUnavailable, !isLoadingOlder, !isSearchingDisk {
            nextBeforeSeq = initialBeforeSeq
            if !next.search.isEmpty {
                startDiskSearch(context: next, store: store, debounceMs: debounceMs)
            }
        }
    }

    /// Loads the next older page of matching lines from disk (called on scroll-near-bottom or button click).
    public func loadOlder(using store: RavineStore, pageSize: UInt32 = 500) {
        guard let ctx = context, !isLoadingOlder, !isSearchingDisk, !diskUnavailable, nextBeforeSeq != nil else { return }
        startLoadOlder(context: ctx, store: store, pageSize: pageSize)
    }

    public func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isLoadingOlder = false
        isSearchingDisk = false
    }

    /// Merges `extra` (loaded from disk for `computerId`) into `base` (in-memory span lines),
    /// deduplicating by `RecordLineID` and keeping lines ascending by `seq` within each computer.
    public static func merge(base: [RecordLine], extra: [RecordLine]) -> [RecordLine] {
        guard !extra.isEmpty else { return base }
        if base.isEmpty { return extra }
        var byScope: [RecordScope: [RecordLine]] = [:]
        var scopeOrder: [RecordScope] = []
        func bucket(_ scope: RecordScope) {
            if byScope[scope] == nil {
                byScope[scope] = []
                scopeOrder.append(scope)
            }
        }
        for line in base {
            bucket(line.computer)
            byScope[line.computer]!.append(line)
        }
        for line in extra {
            bucket(line.computer)
            byScope[line.computer]!.append(line)
        }
        var out: [RecordLine] = []
        out.reserveCapacity(base.count + extra.count)
        for scope in scopeOrder {
            var group = byScope[scope] ?? []
            group.sort { $0.seq < $1.seq }
            var lastSeq: UInt64?
            for line in group {
                if line.seq == lastSeq { continue }
                lastSeq = line.seq
                out.append(line)
            }
        }
        return out
    }

    // MARK: Private

    private func resetData() {
        if !extraLines.isEmpty {
            extraLines = []
            extraVersion &+= 1
        }
        seenSeqs.removeAll(keepingCapacity: true)
        nextBeforeSeq = nil
        searchedFullDisk = false
        reachedStart = false
        diskUnavailable = false
        error = nil
    }

    private func startLoadOlder(context ctx: Context, store: RavineStore, pageSize: UInt32) {
        guard let startCursor = nextBeforeSeq else { return }
        activeTask?.cancel()
        isLoadingOlder = true
        error = nil
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.context == ctx { self.isLoadingOlder = false } }
            await self.fetchPages(
                context: ctx, store: store, startCursor: startCursor,
                search: ctx.search.isEmpty ? nil : ctx.search,
                targetCount: Int(pageSize), maxHops: 24, isSearchPass: false)
        }
    }

    private func startDiskSearch(context ctx: Context, store: RavineStore, debounceMs: UInt64) {
        activeTask?.cancel()
        isSearchingDisk = true
        error = nil
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.context == ctx { self.isSearchingDisk = false } }
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(Int64(debounceMs)))
            }
            guard !Task.isCancelled, self.context == ctx else { return }
            let startCursor = ctx.throughSeq.flatMap { $0 == UInt64.max ? nil : $0 + 1 }
            await self.fetchPages(
                context: ctx, store: store, startCursor: startCursor,
                search: ctx.search, targetCount: 500, maxHops: 512, isSearchPass: true)
        }
    }

    private func fetchPages(
        context ctx: Context,
        store: RavineStore,
        startCursor: UInt64?,
        search: String?,
        targetCount: Int,
        maxHops: Int,
        isSearchPass: Bool
    ) async {
        defer {
            if self.context == ctx {
                isLoadingOlder = false
                isSearchingDisk = false
            }
        }
        var cursor = startCursor
        var collected = 0
        var hops = 0
        while hops < maxHops {
            guard !Task.isCancelled, self.context == ctx else { return }
            hops += 1
            let remaining = max(1, targetCount - collected)
            let query = RecordBrowseQuery(
                computer: ctx.computerId,
                sinceNs: ctx.sinceNs,
                untilNs: ctx.untilNs,
                kinds: ctx.kinds,
                filter: ctx.filter,
                limit: UInt32(min(remaining, Int(UInt32.max))),
                afterSeq: ctx.afterSeq,
                beforeSeq: cursor,
                search: search
            )
            let result = await store.browseRecord(query)
            guard !Task.isCancelled, self.context == ctx else { return }
            switch result {
            case .failure(let err):
                switch err.code {
                case .versionUnsupported, .notSupportedInMvp, .protocolViolation:
                    diskUnavailable = true
                    nextBeforeSeq = nil
                default:
                    error = store.readText(err)
                }
                return
            case .success(let page):
                var added: [RecordLine] = []
                for entry in page.entries {
                    guard case .line(let line) = entry, !line.isMomentMark else { continue }
                    if seenSeqs.insert(line.seq).inserted {
                        added.append(line)
                    }
                }
                if !added.isEmpty {
                    extraLines.append(contentsOf: added)
                    extraLines.sort { $0.seq < $1.seq }
                    extraVersion &+= 1
                    collected += added.count
                }
                cursor = page.nextBeforeSeq
                nextBeforeSeq = cursor
                if cursor == nil {
                    reachedStart = true
                    if isSearchPass { searchedFullDisk = true }
                    return
                }
                if collected >= targetCount {
                    return
                }
            }
        }
    }
}
