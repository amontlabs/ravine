import CoreGraphics
import RavineAppCore
import RavineClient
import SwiftUI
import Testing

@testable import RavineAppUI

// States the workspace and the shell must never hold: a rail of one kind drawn as another, a
// Live diff from a later checkpoint to an earlier one or from a checkpoint to itself, and the
// list of computers' cursor landing on another computer when the list changes under it.

// ---------------------------------------------------------------------------------------------
// Rails
// ---------------------------------------------------------------------------------------------

struct EpistemicRailGeometryTests {
    /// Row heights the rails are drawn at: a record row, a notice band, a tall inspector line.
    static let heights: [CGFloat] = [12, 18, 20, 24, 28, 48]

    @Test(arguments: heights)
    func everyKindHasItsOwnShape(height: CGFloat) {
        let kinds: [EpistemicKind] = [.fact, .report, .opinion, .gap]
        let shapes = kinds.map { EpistemicRailGeometry.shapes($0, height: height) }
        for i in shapes.indices {
            for j in shapes.indices where i < j {
                #expect(shapes[i] != shapes[j], "\(kinds[i]) and \(kinds[j]) share a rail at \(height)pt")
            }
        }
    }

    @Test(arguments: heights)
    func aFactIsOneSolidLine(height: CGFloat) {
        let fact = EpistemicRailGeometry.shapes(.fact, height: height)
        #expect(fact.fills.count == 1)
        #expect(fact.fills.first?.minY == 0)
        #expect(fact.fills.first?.maxY == height)
        #expect(fact.stems.isEmpty)
        #expect(fact.diamond == nil)
    }

    /// A gap is broken in its middle, whatever the height, so it never reads as a fact's line
    /// even where its amber cannot be told from the fact's color.
    @Test(arguments: heights)
    func aGapIsBrokenNeverSolid(height: CGFloat) {
        let gap = EpistemicRailGeometry.shapes(.gap, height: height)
        #expect(gap.fills.count == 2)
        let sorted = gap.fills.sorted { $0.minY < $1.minY }
        #expect(sorted.first?.minY == 0)
        #expect(sorted.last?.maxY == height)
        let covered = gap.fills.reduce(0) { $0 + $1.height }
        #expect(covered < height)
        #expect(sorted[0].maxY < sorted[1].minY)
        #expect(gap.fills != EpistemicRailGeometry.shapes(.fact, height: height).fills)
    }

    @Test func aReportIsDotsAndAnOpinionADiamondOnItsStem() {
        let report = EpistemicRailGeometry.shapes(.report, height: 24)
        #expect(report.fills.count == 4)
        #expect(report.fills.allSatisfy { $0.height == EpistemicRailGeometry.dotSize })
        let opinion = EpistemicRailGeometry.shapes(.opinion, height: 24)
        #expect(opinion.fills.isEmpty)
        #expect(opinion.diamond != nil)
        #expect(opinion.stems.count == 2)
    }

    /// On a short rail each piece of a gap stays longer than a report's dot, so the two never
    /// look alike.
    @Test(arguments: [10, 12, 16, 24, 48] as [CGFloat])
    func aGapsPiecesOutgrowAReportsDots(height: CGFloat) {
        let gap = EpistemicRailGeometry.shapes(.gap, height: height)
        #expect(gap.fills.count == 2)
        #expect(gap.fills.allSatisfy { $0.height > EpistemicRailGeometry.dotSize })
        #expect(gap != EpistemicRailGeometry.shapes(.fact, height: height))
        #expect(gap != EpistemicRailGeometry.shapes(.report, height: height))
    }

    /// Under Increase Contrast an opinion's diamond is solid indigo and its stem stronger.
    @Test func anOpinionReadsUnderIncreaseContrast() {
        for scheme in [ColorScheme.light, .dark] {
            let strong = Palette(scheme: scheme, highContrast: true)
            #expect(strong.railSwatch(.opinion).alpha == 1)
            #expect(strong.railSwatch(.opinion).hex == Palette(scheme: scheme).swatch(.opinion).hex)
        }
        #expect(EpistemicRailGeometry.stemOpacity(highContrast: true) > EpistemicRailGeometry.stemOpacity(highContrast: false))
    }

    @Test func everyRailStaysInItsColumn() {
        for kind in [EpistemicKind.fact, .report, .opinion, .gap] {
            for height in Self.heights {
                let shapes = EpistemicRailGeometry.shapes(kind, height: height)
                for rect in shapes.fills + shapes.stems {
                    #expect(rect.minX >= 0 && rect.maxX <= EpistemicRailGeometry.width)
                    #expect(rect.minY >= 0 && rect.maxY <= height)
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// The Live diff pair
// ---------------------------------------------------------------------------------------------

struct LiveDiffPairTests {
    static let order = LiveDiffPair.Order(base: nil, checkpoints: [3, 5, 8, 13])

    @Test func fromComesStrictlyBeforeTo() {
        #expect(LiveDiffPair(from: 3, to: 8, in: Self.order) != nil)
        #expect(LiveDiffPair(from: 8, to: 3, in: Self.order) == nil)
        #expect(LiveDiffPair(from: 5, to: 5, in: Self.order) == nil)
        #expect(LiveDiffPair(from: 4, to: 8, in: Self.order) == nil)
        #expect(LiveDiffPair(from: 3, to: 99, in: Self.order) == nil)
    }

    @Test func liveComparesTheLatestTwo() {
        #expect(LiveDiffPair.latest(in: Self.order) == LiveDiffPair(from: 8, to: 13, in: Self.order))
        #expect(LiveDiffPair.latest(in: .init(base: nil, checkpoints: [3])) == nil)
        #expect(LiveDiffPair.latest(in: .init(base: nil, checkpoints: [])) == nil)
    }

    /// A fork's first checkpoint is compared with the one it was forked from, which can only be
    /// `from`.
    @Test func theCheckpointForkedFromComesFirst() {
        let fork = LiveDiffPair.Order(base: 2, checkpoints: [7])
        #expect(LiveDiffPair.latest(in: fork) == LiveDiffPair(from: 2, to: 7, in: fork))
        #expect(LiveDiffPair(from: 7, to: 2, in: fork) == nil)
    }

    @Test func theEngineSaysWhyWhenItCannotDiff() {
        #expect(DiffUnavailableCard.text("Diffs need engine 0.4.") == "Diffs need engine 0.4.")
        #expect(DiffUnavailableCard.text(nil) == "File diffs between checkpoints are not supported by this engine build yet.")
        #expect(DiffUnavailableCard.text("  ") == "File diffs between checkpoints are not supported by this engine build yet.")
    }
}

// ---------------------------------------------------------------------------------------------
// The list of computers
// ---------------------------------------------------------------------------------------------

struct SwitcherCursorTests {
    static let ids: [UInt64] = [10, 20, 30]

    @Test func upAndDownStepThroughTheComputersThenNewComputer() {
        var cursor: SwitcherCursor? = nil
        var seen: [SwitcherCursor] = []
        for _ in 0..<5 {
            cursor = SwitcherCursor.move(cursor, delta: 1, in: Self.ids)
            seen.append(cursor!)
        }
        #expect(seen == [.computer(10), .computer(20), .computer(30), .newComputer, .newComputer])
        #expect(SwitcherCursor.move(.computer(10), delta: -1, in: Self.ids) == .computer(10))
        #expect(SwitcherCursor.move(.newComputer, delta: -1, in: Self.ids) == .computer(30))
        #expect(SwitcherCursor.move(nil, delta: -1, in: Self.ids) == .newComputer)
    }

    @Test func withNoComputerOnlyNewComputerIsThere() {
        #expect(SwitcherCursor.move(nil, delta: 1, in: []) == .newComputer)
        #expect(SwitcherCursor.move(.newComputer, delta: -1, in: []) == .newComputer)
    }

    /// A computer added or dropped above the one picked leaves the cursor on the one picked,
    /// where an index would have slid onto its neighbor.
    @Test func aChangeAboveKeepsTheComputerPicked() {
        let cursor = SwitcherCursor.computer(20)
        #expect(cursor.reconciled(with: [5, 10, 20, 30]) == .computer(20))
        #expect(cursor.reconciled(with: [20, 30]) == .computer(20))
        #expect(cursor.reconciled(with: [30, 20, 10]) == .computer(20))
        #expect(SwitcherCursor.newComputer.reconciled(with: [5]) == .newComputer)
    }

    /// When the computer picked is dropped no row is picked, so Return opens nothing, and the
    /// arrows start again from the ends.
    @Test func droppingThePickedComputerClearsTheCursor() {
        let cursor = SwitcherCursor.computer(20).reconciled(with: [10, 30])
        #expect(cursor == nil)
        #expect(SwitcherCursor.move(cursor, delta: 1, in: [10, 30]) == .computer(10))
        #expect(SwitcherCursor.move(cursor, delta: -1, in: [10, 30]) == .newComputer)
        #expect(SwitcherCursor.computer(20).reconciled(with: []) == nil)
    }

    @Test func aStaleCursorMovesFromTheEnds() {
        #expect(SwitcherCursor.move(.computer(99), delta: 1, in: Self.ids) == .computer(10))
        #expect(SwitcherCursor.move(.computer(99), delta: -1, in: Self.ids) == .newComputer)
    }
}

// ---------------------------------------------------------------------------------------------
// Exporting a receipt to a file, and which copy shows "Copied"
// ---------------------------------------------------------------------------------------------

struct ReceiptExportTests {
    let first = ReceiptKey.receipt(1)
    let second = ReceiptKey.receipt(2)

    /// One file at a time: from the save panel to the end of the write, a second export is
    /// refused.
    @Test func aSecondExportWaitsForTheFirst() throws {
        var export = ReceiptExport()
        let chosen = export.choose(first)
        let round = try #require(chosen)
        #expect(export.isBusy)
        let whileChoosing = export.choose(first)
        #expect(whileChoosing == nil)
        let began = export.begin(first, round: round)
        #expect(began)
        #expect(export.phase == .exporting(first, round: round))
        let whileWriting = export.choose(second)
        #expect(whileWriting == nil)
        let finished = export.finish(first, round: round)
        #expect(finished)
        #expect(export.phase == .idle)
        let again = export.choose(first)
        #expect(again != nil)
    }

    @Test func aSavePanelClosedWithoutAFileFreesTheExport() throws {
        var export = ReceiptExport()
        let chosen = export.choose(first)
        let round = try #require(chosen)
        export.dismiss(round: round)
        #expect(export.phase == .idle)
        let began = export.begin(first, round: round)
        #expect(!began)
    }

    /// The strip moved to another receipt, or the history changed, while a file was chosen or
    /// written: the old round neither starts nor ends anything.
    @Test func aStaleRoundTouchesNothing() throws {
        var export = ReceiptExport()
        let oldChosen = export.choose(first)
        let old = try #require(oldChosen)
        export.reset()
        let staleBegin = export.begin(first, round: old)
        #expect(!staleBegin)
        let newChosen = export.choose(second)
        let new = try #require(newChosen)
        let staleBeginAgain = export.begin(first, round: old)
        let staleFinish = export.finish(first, round: old)
        #expect(!staleBeginAgain && !staleFinish)
        export.dismiss(round: old)
        #expect(export.phase == .choosing(second, round: new))
        let began = export.begin(second, round: new)
        #expect(began)
        export.reset()
        let lateFinish = export.finish(second, round: new)
        #expect(!lateFinish)
        #expect(export.phase == .idle)
    }

    /// Copy JSONL says it copied JSONL; the Markdown Copy button says "Copied" only for Markdown.
    @Test func aJSONLCopyNeverMarksTheMarkdownCopy() throws {
        var copy = ReceiptCopy()
        let begun = copy.begin(first, format: .jsonl)
        let round = try #require(begun)
        #expect(copy.isCopying(.jsonl))
        #expect(!copy.isCopying(.markdown))
        let second = copy.begin(first, format: .markdown)
        #expect(second == nil)
        copy.deliver("{}", key: first, round: round, cancelled: false) { _ in }
        #expect(copy.showsCopied(.jsonl))
        #expect(!copy.showsCopied(.markdown))
        copy.settle(round: round)
        let markdownBegun = copy.begin(first, format: .markdown)
        let markdown = try #require(markdownBegun)
        copy.deliver("# Receipt", key: first, round: markdown, cancelled: false) { _ in }
        #expect(copy.showsCopied(.markdown))
        #expect(!copy.showsCopied(.jsonl))
    }
}

// ---------------------------------------------------------------------------------------------
// The Secrets panel's inline form and confirmation
// ---------------------------------------------------------------------------------------------

struct SecretsInlineModeTests {
    @Test func openingTheFormClosesADeleteConfirmation() {
        var mode = SecretsInlineMode.confirmingDelete(7)
        mode.toggleAdd()
        #expect(mode == .adding)
        #expect(mode.confirmingDelete == nil)
        mode.toggleAdd()
        #expect(mode == .none)
    }

    @Test func confirmingADeleteClosesTheForm() {
        var mode = SecretsInlineMode.adding
        mode.toggleDelete(7)
        #expect(mode == .confirmingDelete(7))
        #expect(!mode.isAdding)
        mode.toggleDelete(8)
        #expect(mode == .confirmingDelete(8))
        mode.toggleDelete(8)
        #expect(mode == .none)
    }

    /// Escape closes what is open, then the panel.
    @Test func escapeStepsBackOneThingAtATime() {
        var mode = SecretsInlineMode.confirmingDelete(7)
        var steps: [SecretsInlineMode.EscapeStep] = []
        steps.append(mode.escape())
        #expect(mode == .none)
        mode = .adding
        steps.append(mode.escape())
        #expect(mode == .none)
        steps.append(mode.escape())
        #expect(mode == .none)
        #expect(steps == [.cancelDelete, .cancelAdd, .close])
    }

    /// A confirmation goes with its secret, and with the history it was asked in; the form stays.
    @Test func aConfirmationGoesWithItsSecretOrHistory() {
        var mode = SecretsInlineMode.confirmingDelete(7)
        mode.cancelDelete(of: 8)
        #expect(mode == .confirmingDelete(7))
        mode.keepOnly(secrets: [7, 9])
        #expect(mode == .confirmingDelete(7))
        mode.keepOnly(secrets: [9])
        #expect(mode == .none)
        mode = .confirmingDelete(9)
        mode.historyChanged()
        #expect(mode == .none)
        mode = .adding
        mode.keepOnly(secrets: [])
        mode.historyChanged()
        mode.cancelDelete(of: 9)
        #expect(mode == .adding)
    }
}

// ---------------------------------------------------------------------------------------------
// What a view says when it holds nothing, or not yet
// ---------------------------------------------------------------------------------------------

@MainActor
struct EmptyStateTests {

    @Test func historyNeverSaysEmptyWhileItMayLackEntries() {
        #expect(HistoryEmptyState(reading: true, filtered: true, partial: true) == .reading)
        #expect(HistoryEmptyState(reading: false, filtered: true, partial: true) == .filteredPartial)
        #expect(HistoryEmptyState(reading: false, filtered: true, partial: false) == .noMatch)
        #expect(HistoryEmptyState(reading: false, filtered: false, partial: true) == .partial)
        #expect(HistoryEmptyState(reading: false, filtered: false, partial: false) == .none)
        #expect(HistoryEmptyState.partial.text != HistoryEmptyState.none.text)
        #expect(HistoryEmptyState.filteredPartial.text != HistoryEmptyState.noMatch.text)
    }

    @Test func jumpToSaysWhichCheckpointsItCouldNotSearch() {
        #expect(JumpToPalette.nothingMatches(reading: 0, failed: 0) == "Nothing matches.")
        #expect(JumpToPalette.nothingMatches(reading: 2, failed: 0).hasPrefix("No match yet."))
        #expect(JumpToPalette.nothingMatches(reading: 2, failed: 0).contains("2 computers"))
        #expect(JumpToPalette.nothingMatches(reading: 1, failed: 0).contains("1 computer "))
        #expect(JumpToPalette.nothingMatches(reading: 0, failed: 1).hasPrefix("Nothing matches."))
        #expect(JumpToPalette.nothingMatches(reading: 0, failed: 1).contains("could not be read"))
        let both = JumpToPalette.nothingMatches(reading: 1, failed: 3)
        #expect(both.hasPrefix("No match yet.") && both.contains("still being read") && both.contains("could not be read"))
    }

    @Test func aDisconnectedEngineStopsEveryBusyMark() {
        #expect(!ConnectionState.disconnected(lastError: nil).isConnected)
        #expect(ConnectionState.live.isConnected)
        #expect(ConnectionState.syncing.isConnected)
        #expect(ConnectionState.resyncing(reason: .reconnected).isConnected)
    }
}
