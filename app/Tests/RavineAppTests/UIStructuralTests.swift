import CoreGraphics
import RavineAppCore
import RavineClient
import Testing

@testable import RavineAppUI

// States the workspace and the shell must never hold: a rail of one kind drawn as another, a
// Live diff from a later checkpoint to an earlier one or from a checkpoint to itself, and the
// list of computers' cursor landing on another computer when the list changes under it.

// ---------------------------------------------------------------------------------------------
// Rails
// ---------------------------------------------------------------------------------------------

struct RailShapeTests {
    /// Row heights the rails are drawn at: a record row, a notice band, a tall inspector line.
    static let heights: [CGFloat] = [12, 18, 20, 24, 28, 48]

    @Test func everyKindOfLineHasItsOwnShape() {
        #expect(Rail.Style(.fact) == .solid && Rail.Style(.report) == .dotted && Rail.Style(.gap) == .dashed && Rail.Style(.unreadable) == .double)
        #expect(Rail.Style(.opinion) == nil, "an opinion is no line of a record")
    }

    @Test(arguments: heights)
    func aFactIsOneSolidLine(height: CGFloat) {
        let fact = Rail.bars(.solid, height: height)
        #expect(fact == [CGRect(x: 0, y: 0, width: Rail.lineWidth, height: height)])
    }

    /// A gap is broken, whatever the height, so it never reads as a fact's line even where its amber cannot
    /// be told from the fact's color.
    @Test(arguments: heights)
    func aGapIsBrokenNeverSolid(height: CGFloat) {
        let gap = Rail.bars(.dashed, height: height)
        #expect(gap.count >= 2 && gap.first?.minY == 0)
        #expect(gap.reduce(0) { $0 + $1.height } < height)
        for (above, below) in zip(gap, gap.dropFirst()) { #expect(below.minY - above.maxY == Rail.dashGap) }
    }

    /// On a short rail too the pieces of a gap are longer than a report's dots, so the two never look alike.
    @Test(arguments: [10, 12, 16, 24, 48] as [CGFloat])
    func aGapsPiecesOutgrowAReportsDots(height: CGFloat) throws {
        let gap = Rail.bars(.dashed, height: height), report = Rail.bars(.dotted, height: height)
        #expect(report.allSatisfy { $0.height <= Rail.dotSize })
        #expect(try #require(gap.map(\.height).max()) == Rail.dashLength && Rail.dashLength > Rail.dotSize)
        #expect(gap != report)
    }

    /// Under Increase Contrast the ink of an opinion is as strong as the palette has it.
    @Test func anOpinionReadsUnderIncreaseContrast() {
        for isDark in [true, false] {
            let strong = Palette(isDark: isDark, highContrast: true)
            #expect(strong.swatch(.opinionRail).alpha == 1)
            #expect(strong.swatch(.opinionRail).hex == Palette(isDark: isDark).swatch(.opinion).hex)
        }
    }
}

// ---------------------------------------------------------------------------------------------
// A diff the engine cannot make
// ---------------------------------------------------------------------------------------------

struct DiffUnavailableTests {
    @Test func theEngineSaysWhyWhenItCannotDiff() {
        #expect(DiffLens.unavailable("Diffs need engine 0.4.") == "Diffs need engine 0.4.")
        #expect(DiffLens.unavailable(nil) == "File diffs between checkpoints are not supported by this engine build yet.")
        #expect(DiffLens.unavailable("  ") == "File diffs between checkpoints are not supported by this engine build yet.")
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
    @Test func closingTheFormLeavesADeleteConfirmation() {
        var mode = SecretsInlineMode.confirmingDelete(7)
        mode.closeAdd()
        #expect(mode == .confirmingDelete(7) && !mode.isAdding)
        mode = .adding
        #expect(mode.isAdding && mode.confirmingDelete == nil)
        mode.closeAdd()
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
