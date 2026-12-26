import AppKit
import RavineAppCore

/// One part of what the inspector says of a row.
enum InspectorBlock: Equatable, Sendable {
    /// The name of the row, shown in the inspector's own header: "Model" and "1,204".
    case head(String, detail: String = "")
    /// A heading over the blocks that follow it.
    case section(String, detail: String = "")
    /// What Ravine knows of the row, beside the rail that shows it: a report nobody checked, a
    /// line the record no longer vouches for, the receipt the row is part of.
    case standing(EpistemicKind, damaged: Bool = false, String)
    case fields([Field])
    /// Recorded text as it is, colored when it is JSON.
    case code(String, language: Language = .json)
    /// The rows this one goes with, under a heading that folds them away. They are given oldest
    /// first and listed newest first, like every stream of the app.
    case rows(String, oldestFirst: [Link])

    enum Language: Sendable { case json, plain }

    struct Field: Equatable, Sendable {
        var name: String
        var value: String
        var tone = Paint.ink
        var mono = true
        /// The row the value names: a click on the value goes to it.
        var link: RowID?
    }

    struct Link: Equatable, Sendable {
        var id: RowID
        var lead: String
        var text: String
        var trail: String = ""
        /// Carmine for a line of something that failed or was refused.
        var tone = Paint.ink
        /// The row the inspector is showing.
        var isCurrent = false
    }
}

/// The pane at the right of a lens that says everything known of the selected row.
final class Inspector: Pane {
    static let width = DesignTokens.Layout.inspectorWidth
    static let headerHeight: CGFloat = 36
    /// The most rows a list shows: the newest ones.
    static let listed = 60
    private static let margin: CGFloat = 14

    var onClose: (() -> Void)?
    /// A click on a link or on a row of a list.
    var onOpen: ((RowID) -> Void)?
    var pasteboard = NSPasteboard.general

    private(set) var blocks: [InspectorBlock] = []
    /// The lists folded away, by their heading. A list stays folded while other rows are shown.
    private var folded: Set<String> = []
    private let title = OpticalLabel("Inspector", weight: .semibold).holding(.defaultHigh), detail = OpticalLabel("", .ink3, face: .mono, size: 12)
    private let empty = OpticalLabel("", .ink3, size: Plex.Size.small)
    private let column = Stack.column(spacing: 16)
    private lazy var scroll = OpticalScroll(column, fills: true)

    init(identifier: String? = nil) {
        super.init(background: .e1)
        setGroup(identifier, label: "Inspector")
        empty.alignment = .center
        column.edgeInsets = NSEdgeInsets(top: 12, left: Self.margin, bottom: 20, right: Self.margin)
        let close = OpticalButton(symbol: "xmark", style: .subtle, compact: true, label: "Close inspector", tip: "Close") { [weak self] in
            self?.onClose?()
        }
        let head = Pane(), bar = Stack.bar([title, detail], [close])
        bar.edgeInsets = NSEdgeInsets(top: 0, left: Self.margin, bottom: 0, right: 8)
        head.pin(bar)
        head.edgeLine(.bottom)
        head.fix(height: Self.headerHeight)
        let whole = Stack.column([head, scroll], spacing: 0)
        whole.distribution = .fill
        pin(whole)
        center(empty)
        empty.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48).isActive = true
        edgeLine(.leading)
    }

    /// Shows what `blocks` say, or `empty` when they say nothing: no row is selected.
    func show(_ blocks: [InspectorBlock], empty: String = "") {
        self.empty.text = empty
        guard blocks != self.blocks else { return }
        self.blocks = blocks
        rebuild()
    }

    private func rebuild() {
        column.arrangedSubviews.forEach { $0.leaveShell() }
        (title.text, detail.text) = ("Inspector", "")
        for block in blocks {
            switch block {
            case .head(let name, let more): (title.text, detail.text) = (name, more)
            case .section(let name, let more):
                add(Stack.bar([OpticalLabel.heading(name), OpticalLabel(more, .ink3, face: .mono, size: Plex.Size.micro)]), spaceAfter: 8)
            case .standing(let kind, let damaged, let text): add(standing(kind, damaged, text))
            case .fields(let fields): add(grid(fields))
            case .code(let text, let language): add(code(text, language))
            case .rows(let name, let links): addRows(name, links)
            }
        }
        scroll.setShown(!column.arrangedSubviews.isEmpty)
        empty.isHidden = !scroll.isHidden
    }

    private func add(_ view: NSView, spaceAfter: CGFloat? = nil) {
        column.addArrangedSubview(view)
        if let spaceAfter { column.setCustomSpacing(spaceAfter, after: view) }
    }

    // MARK: Blocks

    private func standing(_ kind: EpistemicKind, _ damaged: Bool, _ text: String) -> NSView {
        let spec = EpistemicVisualSpec.of(kind)
        let label = OpticalLabel(text, .ink2, size: 12, italic: spec.usesItalicText, lines: 0).spreading().selectable()
        label.setAccessibilityLabel(
            damaged ? "\(DesignCopy.EpistemicBadge.verifyFailed), \(spec.accessibilityPrefix)" : spec.accessibilityPrefix)
        let rail = Rail.Style(kind).map { RailView($0, damaged: damaged) }
        let row = Stack.filled([rail, label].compactMap { $0 }, spacing: 8)
        rail?.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
        return Pane(row, on: .edged(.e0, .line), x: 10, y: 8)
    }

    /// Names at the left and values at the right. A click on a name copies its value, a value
    /// is selected like any text, and a value that names a row is a link to it.
    private func grid(_ fields: [InspectorBlock.Field]) -> NSView {
        let grid = NSGridView(views: fields.map { [name(of: $0), value(of: $0)] })
        grid.column(at: 0).width = 86
        grid.column(at: 1).xPlacement = .fill
        grid.columnSpacing = 10
        grid.rowSpacing = 5
        // Plex Sans and Plex Mono share their ascent, so a name and a value set at the top of a
        // row stand on one baseline.
        grid.rowAlignment = .none
        grid.yPlacement = .top
        return grid
    }

    private func name(of field: InspectorBlock.Field) -> NSView {
        let press = InspectorLink(field.name, .ink3, over: .ink, label: "Copy \(field.name)", tip: "Copy value"), moment = Moment()
        press.onPress = { [weak self, weak press] in
            guard let self else { return }
            pasteboard.clearContents()
            pasteboard.setString(field.value, forType: .string)
            // The name answers a click for a moment, in the place it stands.
            moment.show { press?.words.text = "Copied" } then: { press?.words.text = field.name }
        }
        return press
    }

    private func value(of field: InspectorBlock.Field) -> NSView {
        if let link = field.link {
            let press = InspectorLink(field.value, field.tone, over: .clay, face: field.mono ? .mono : .sans, label: "\(field.name): \(field.value)")
            press.onPress = { [weak self] in self?.onOpen?(link) }
            press.setAccessibilityRole(.link)
            return press
        }
        let label = OpticalLabel(field.value, field.tone, face: field.mono ? .mono : .sans, size: 12, lines: 0).selectable()
        // Paths break cleanly after `/`; unbroken hashes or tokens wrap by character.
        if field.mono {
            label.lineBreakMode = (field.value.contains("/") || field.value.contains(" ")) ? .byWordWrapping : .byCharWrapping
        }
        label.setAccessibilityLabel(field.name)
        return label
    }

    private func code(_ text: String, _ language: InspectorBlock.Language) -> NSView {
        let width = Self.width - 2 * Self.margin - 20, view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isVerticallyResizable = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        view.textStorage?.setAttributedString(InspectorCode.attributed(text, language))
        var height: CGFloat = 17
        if let container = view.textContainer, let layout = view.layoutManager {
            layout.ensureLayout(for: container)
            height = ceil(layout.usedRect(for: container).height)
        }
        view.fix(height: height)
        return Pane(view, on: .edged(.e0, .line), x: 10, y: 8)
    }

    private func addRows(_ name: String, _ links: [InspectorBlock.Link]) {
        let isOpen = !folded.contains(name)
        let count = links.count > Self.listed ? "newest \(Self.listed) of \(links.count)" : "\(links.count)"
        let header = RowButton([
            Glyph(isOpen ? "chevron.down" : "chevron.right", size: 8, weight: .semibold, .ink3), OpticalLabel.heading(name), Stack.gap(),
            OpticalLabel(count, .ink3, face: .mono, size: Plex.Size.micro).holding(),
        ], label: name, lit: .e3, height: 16, x: 0, spacing: 5) { [weak self] in
            guard let self else { return }
            folded.formSymmetricDifference([name])
            rebuild()
        }
        header.setAccessibilityValue(isOpen ? "open, \(links.count)" : "folded, \(links.count)")
        add(header, spaceAfter: isOpen ? 8 : nil)
        guard isOpen else { return }
        let shown = Array(links.suffix(Self.listed).reversed())
        let hasLead = shown.contains { !$0.lead.isEmpty }
        let rows = Stack.column(shown.map { link in
            var views: [NSView] = []
            if hasLead {
                let lead = OpticalLabel(link.lead, .ink3, face: .mono, size: 12)
                lead.alignment = .right
                lead.fix(width: 52)
                views.append(lead)
            }
            views.append(OpticalLabel(link.text, link.tone, size: 12).spreading())
            if !link.trail.isEmpty {
                views.append(OpticalLabel(link.trail, .ink3, face: .mono, size: 11.5).holding())
            }
            let row = RowButton(
                views, label: [link.lead, link.text, link.trail].filter { !$0.isEmpty }.joined(separator: " "),
                lit: .e3, height: 26, x: 6, spacing: 8
            ) { [weak self] in self?.onOpen?(link.id) }
            row.isOn = link.isCurrent
            return row
        }, spacing: 0)
        // The fill of a row under the pointer reaches past the text on both sides.
        let place = NSView()
        place.pin(rows, x: -6)
        add(place)
    }
}

/// Words of the inspector that take a click, in another ink while the pointer is on them.
private final class InspectorLink: Pressable {
    let words: OpticalLabel
    private let ink: Paint, over: Paint

    init(_ text: String, _ ink: Paint, over: Paint, face: OpticalLabel.Face = .sans, label: String, tip: String? = nil) {
        (self.ink, self.over) = (ink, over)
        words = OpticalLabel(text, ink, face: face, size: 12)
        super.init(label: label, id: nil, tip: tip, radius: DesignTokens.Radius.badge)
        pin(words)
        fix(height: 16)
    }

    override func updateLayer() {
        super.updateLayer()
        words.paint = phase == .rest ? ink : over
    }
}

/// Colors recorded JSON: names, strings, numbers and `true`, `false` and `null`. Text longer
/// than `maximumColoredLength`, and text that is not JSON, keeps one color.
@MainActor
enum InspectorCode {
    static let maximumColoredLength = 16 * 1024

    static func attributed(_ code: String, _ language: InspectorBlock.Language) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        style.minimumLineHeight = 17
        style.maximumLineHeight = 17
        let out = NSMutableAttributedString(
            string: code,
            attributes: [.font: Plex.mono(11.5), .foregroundColor: Paint.ink2.color, .paragraphStyle: style])
        let units = Array(code.utf16)
        guard language == .json, units.count <= maximumColoredLength else { return out }

        func isLetter(_ unit: UInt16) -> Bool { (65...90).contains(unit) || (97...122).contains(unit) || unit == 95 }
        func isDigit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
        func color(_ range: Range<Int>, _ paint: Paint) {
            out.addAttribute(.foregroundColor, value: paint.color, range: NSRange(location: range.lowerBound, length: range.count))
        }
        var index = 0
        while index < units.count {
            let unit = units[index]
            var end = index + 1
            if unit == 34 {
                // A string runs to its closing quote. Followed by a colon it is a name.
                while end < units.count, units[end] != 34 { end += units[end] == 92 ? 2 : 1 }
                end = min(end + 1, units.count)
                var after = end
                while after < units.count, units[after] == 32 || units[after] == 9 { after += 1 }
                color(index..<end, after < units.count && units[after] == 58 ? .jsonName : .jsonString)
            } else if isLetter(unit) {
                while end < units.count, isLetter(units[end]) || isDigit(units[end]) { end += 1 }
                let word = String(decoding: units[index..<end], as: UTF16.self)
                if ["true", "false", "null"].contains(word) { color(index..<end, .jsonWord) }
            } else if isDigit(unit) || unit == 45 && end < units.count && isDigit(units[end]) {
                while end < units.count, isDigit(units[end]) || isLetter(units[end]) || [43, 45, 46].contains(units[end]) {
                    end += 1
                }
                color(index..<end, .jsonNumber)
            }
            index = end
        }
        return out
    }
}
