import Foundation
import Observation
import RavineClient

/// Manages on-disk backward paging and full-record substring search for a computer's Record view
/// so users are never trapped inside the in-memory `RecordLog` window.
@MainActor
@Observable
public final class RecordDiskBrowser {
    /// Safety bounds on disk-loaded lines kept in memory alongside `RecordLog`.
    public static let maxExtraLines = 20_000
    public static let maxExtraBytes = 64 * 1024 * 1024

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

    /// Evicted sequence range `[afterSeq + 1, beforeSeq)` opened by live eviction after paging began.
    public struct SeqGap: Equatable, Sendable {
        public var afterSeq: UInt64?
        public var beforeSeq: UInt64
    }

    public private(set) var context: Context?
    /// Additional lines loaded from disk beyond the in-memory `RecordLog`, sorted ascending by `seq`.
    public private(set) var extraLines: [RecordLine] = []
    /// Additional unreadable lines loaded from disk beyond the in-memory `RecordLog`, sorted by `position`.
    public private(set) var extraUnreadable: [UnreadableRecordLine] = []
    public private(set) var extraByteCount: Int = 0
    /// Monotonic counter incremented whenever `extraLines` or `extraUnreadable` changes.
    public private(set) var extraVersion: UInt64 = 0
    /// Exclusive upper-bound `seq` cursor to fetch the next older page; `nil` when start of span reached.
    public private(set) var nextBeforeSeq: UInt64?
    /// Unloaded range opened between `coveredUpperSeq` and a later live eviction bound.
    public private(set) var pendingGap: SeqGap?
    public private(set) var isLoadingOlder = false
    public private(set) var isSearchingDisk = false
    public private(set) var searchedFullDisk = false
    /// True once a browse or search pass walked all the way to the beginning of the span (`nextBeforeSeq == nil`).
    public private(set) var reachedStart = false
    /// True once `maxExtraLines` or `maxExtraBytes` was reached while more lines remain on disk.
    public private(set) var atCap = false
    /// True when the connected engine predates `record.browse` (protocol < v10) and cannot page disk.
    public private(set) var diskUnavailable = false
    public private(set) var error: String?

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var taskGeneration: UInt64 = 0
    @ObservationIgnored private var seenSeqs: Set<UInt64> = []
    @ObservationIgnored private var seenUnreadablePositions: Set<RecordPosition> = []
    /// Exclusive upper-bound `seq` from which disk paging began covering this context.
    @ObservationIgnored private var coveredUpperSeq: UInt64?

    public init() {}

    public var canLoadMore: Bool { !diskUnavailable && !atCap && (pendingGap != nil || nextBeforeSeq != nil) }

    /// Clears stale disk data immediately whenever the active scope/filter context changes,
    /// even while offline or inactive, so lines from an earlier view can never bleed into a new one.
    public func clearIfContextChanged(_ next: Context) {
        guard self.context != next else { return }
        cancel()
        self.context = next
        resetData()
    }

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
            } else if (next.throughSeq != nil || next.untilNs != nil), nextBeforeSeq != nil {
                startLoadOlder(context: next, store: store, pageSize: 500)
            }
            return
        }

        guard hasMissing, !diskUnavailable, !atCap else { return }

        if let newUpper = initialBeforeSeq {
            if let covered = coveredUpperSeq {
                if newUpper > covered {
                    // Lines evicted in live mode after paging began: record/extend the gap so nothing is lost.
                    let gapAfter: UInt64? = covered > 0 ? covered - 1 : nil
                    if var existing = pendingGap {
                        existing.beforeSeq = max(existing.beforeSeq, newUpper)
                        pendingGap = existing
                    } else {
                        pendingGap = SeqGap(afterSeq: gapAfter, beforeSeq: newUpper)
                    }
                }
            } else if !isLoadingOlder, !isSearchingDisk, !reachedStart {
                // No page started yet: track the latest eviction upper bound instead of freezing at the first one.
                if nextBeforeSeq.map({ newUpper > $0 }) ?? true {
                    nextBeforeSeq = newUpper
                }
                if !next.search.isEmpty, !searchedFullDisk, extraLines.isEmpty {
                    startDiskSearch(context: next, store: store, debounceMs: debounceMs)
                }
            }
        }
    }

    /// Loads the next older page of matching lines from disk (called on user scroll or button click).
    public func loadOlder(using store: RavineStore, pageSize: UInt32 = 500) {
        guard let ctx = context, !isLoadingOlder, !isSearchingDisk, !diskUnavailable, !atCap,
              pendingGap != nil || nextBeforeSeq != nil
        else { return }
        startLoadOlder(context: ctx, store: store, pageSize: pageSize)
    }

    public func cancel() {
        taskGeneration &+= 1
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

    /// Merges disk-loaded unreadable lines for `computerId` into `base`, deduplicating by `(scope, position)`.
    public static func mergeUnreadable(
        base: [PresentedUnreadableLine], extra: [UnreadableRecordLine], computerId: UInt64
    ) -> [PresentedUnreadableLine] {
        guard !extra.isEmpty else { return base }
        let scope = RecordScope.computer(computerId)
        var seen = Set(base.filter { $0.scope == scope }.map(\.line.position))
        var added: [PresentedUnreadableLine] = []
        for item in extra where seen.insert(item.position).inserted {
            added.append(PresentedUnreadableLine(item, scope: scope))
        }
        guard !added.isEmpty else { return base }
        return (base + added).sorted { a, b in
            if a.scope == b.scope { return a.line.position < b.line.position }
            return false
        }
    }

    // MARK: Private

    private func resetData() {
        if !extraLines.isEmpty || !extraUnreadable.isEmpty {
            extraLines = []
            extraUnreadable = []
            extraVersion &+= 1
        }
        extraByteCount = 0
        seenSeqs.removeAll(keepingCapacity: true)
        seenUnreadablePositions.removeAll(keepingCapacity: true)
        coveredUpperSeq = nil
        nextBeforeSeq = nil
        pendingGap = nil
        searchedFullDisk = false
        reachedStart = false
        atCap = false
        diskUnavailable = false
        error = nil
    }

    private func startLoadOlder(context ctx: Context, store: RavineStore, pageSize: UInt32) {
        taskGeneration &+= 1
        let gen = taskGeneration
        activeTask?.cancel()
        isLoadingOlder = true
        error = nil
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.taskGeneration == gen { self.isLoadingOlder = false } }
            let search = ctx.search.isEmpty ? nil : ctx.search
            var collected = 0
            let target = Int(pageSize)

            // 1. Fill any newly evicted gap between `coveredUpperSeq` and current memory first.
            if let gap = self.pendingGap {
                let effectiveAfter: UInt64? = switch (ctx.afterSeq, gap.afterSeq) {
                case (let a?, let b?): max(a, b)
                case (let a?, nil): a
                case (nil, let b?): b
                case (nil, nil): nil
                }
                let res = await self.fetchRange(
                    gen: gen, context: ctx, store: store,
                    afterSeq: effectiveAfter, startCursor: gap.beforeSeq,
                    search: search, targetCount: target, maxHops: 24, isSearchPass: false)
                guard !Task.isCancelled, self.taskGeneration == gen else { return }
                collected += res.collected
                if res.failed { return }
                if let remaining = res.nextCursor {
                    self.pendingGap = SeqGap(afterSeq: gap.afterSeq, beforeSeq: remaining)
                    return
                } else {
                    self.coveredUpperSeq = max(self.coveredUpperSeq ?? 0, gap.beforeSeq)
                    self.pendingGap = nil
                }
            }

            // 2. Continue paging downward below `nextBeforeSeq`.
            guard !self.atCap, collected < target, let startCursor = self.nextBeforeSeq else { return }
            if self.coveredUpperSeq == nil { self.coveredUpperSeq = startCursor }
            let res = await self.fetchRange(
                gen: gen, context: ctx, store: store,
                afterSeq: ctx.afterSeq, startCursor: startCursor,
                search: search, targetCount: target - collected, maxHops: 24, isSearchPass: false)
            guard !Task.isCancelled, self.taskGeneration == gen else { return }
            if res.failed { return }
            self.nextBeforeSeq = res.nextCursor
            if res.nextCursor == nil && !self.atCap {
                self.reachedStart = true
            }
        }
    }

    private func startDiskSearch(context ctx: Context, store: RavineStore, debounceMs: UInt64) {
        taskGeneration &+= 1
        let gen = taskGeneration
        activeTask?.cancel()
        isSearchingDisk = true
        error = nil
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.taskGeneration == gen { self.isSearchingDisk = false } }
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(Int64(debounceMs)))
            }
            guard !Task.isCancelled, self.taskGeneration == gen else { return }
            let startCursor = ctx.throughSeq.flatMap { $0 == UInt64.max ? nil : $0 + 1 }
            let res = await self.fetchRange(
                gen: gen, context: ctx, store: store,
                afterSeq: ctx.afterSeq, startCursor: startCursor,
                search: ctx.search, targetCount: 500, maxHops: 512, isSearchPass: true)
            guard !Task.isCancelled, self.taskGeneration == gen else { return }
            if res.failed { return }
            if let cursor = startCursor {
                self.coveredUpperSeq = max(self.coveredUpperSeq ?? 0, cursor)
            }
            self.nextBeforeSeq = res.nextCursor
            if res.nextCursor == nil && !self.atCap {
                self.reachedStart = true
                self.searchedFullDisk = true
            }
        }
    }

    private struct FetchResult {
        var collected: Int = 0
        var nextCursor: UInt64?
        var failed = false
    }

    private func fetchRange(
        gen: UInt64,
        context ctx: Context,
        store: RavineStore,
        afterSeq: UInt64?,
        startCursor: UInt64?,
        search: String?,
        targetCount: Int,
        maxHops: Int,
        isSearchPass: Bool
    ) async -> FetchResult {
        var cursor = startCursor
        var collected = 0
        var hops = 0
        while hops < maxHops {
            guard !Task.isCancelled, self.taskGeneration == gen else {
                return FetchResult(collected: collected, nextCursor: cursor, failed: true)
            }
            hops += 1
            let remaining = max(1, targetCount - collected)
            let query = RecordBrowseQuery(
                computer: ctx.computerId,
                sinceNs: ctx.sinceNs,
                untilNs: ctx.untilNs,
                kinds: ctx.kinds,
                filter: ctx.filter,
                limit: UInt32(min(remaining, Int(UInt32.max))),
                afterSeq: afterSeq,
                beforeSeq: cursor,
                search: search
            )
            let result = await store.browseRecord(query)
            guard !Task.isCancelled, self.taskGeneration == gen else {
                return FetchResult(collected: collected, nextCursor: cursor, failed: true)
            }
            switch result {
            case .failure(let err):
                switch err.code {
                case .versionUnsupported, .notSupportedInMvp, .protocolViolation:
                    diskUnavailable = true
                    nextBeforeSeq = nil
                    pendingGap = nil
                default:
                    error = store.readText(err)
                }
                return FetchResult(collected: collected, nextCursor: cursor, failed: true)
            case .success(let page):
                var addedLines: [RecordLine] = []
                var addedUnreadable: [UnreadableRecordLine] = []
                var hitCap = false
                // Process newest-first so if we hit the cap we keep the newest lines contiguous.
                for entry in page.entries.reversed() {
                    switch entry {
                    case .line(let line):
                        guard !line.isMomentMark else { continue }
                        let bytes = line.raw.utf8.count
                        if extraLines.count + addedLines.count + extraUnreadable.count + addedUnreadable.count >= Self.maxExtraLines
                            || extraByteCount + bytes > Self.maxExtraBytes {
                            hitCap = true
                            break
                        }
                        if seenSeqs.insert(line.seq).inserted {
                            addedLines.append(line)
                            extraByteCount += bytes
                        }
                    case .unreadable(let u):
                        let bytes = u.byteCount
                        if extraLines.count + addedLines.count + extraUnreadable.count + addedUnreadable.count >= Self.maxExtraLines
                            || extraByteCount + bytes > Self.maxExtraBytes {
                            hitCap = true
                            break
                        }
                        if seenUnreadablePositions.insert(u.position).inserted {
                            addedUnreadable.append(u)
                            extraByteCount += bytes
                        }
                    }
                    if hitCap { break }
                }
                if !addedLines.isEmpty || !addedUnreadable.isEmpty {
                    if !addedLines.isEmpty {
                        extraLines.append(contentsOf: addedLines)
                        extraLines.sort { $0.seq < $1.seq }
                    }
                    if !addedUnreadable.isEmpty {
                        extraUnreadable.append(contentsOf: addedUnreadable)
                        extraUnreadable.sort { $0.position < $1.position }
                    }
                    extraVersion &+= 1
                    collected += addedLines.count + addedUnreadable.count
                }
                if hitCap {
                    atCap = true
                    return FetchResult(collected: collected, nextCursor: page.nextBeforeSeq, failed: false)
                }
                cursor = page.nextBeforeSeq
                if cursor == nil || collected >= targetCount {
                    return FetchResult(collected: collected, nextCursor: cursor, failed: false)
                }
            }
        }
        return FetchResult(collected: collected, nextCursor: cursor, failed: false)
    }
}
