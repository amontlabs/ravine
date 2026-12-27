import AppKit

/// Scrolls what is in it up and down, with no ground of its own.
class OpticalScroll: NSScrollView {
    private static let tall: CGFloat = 100_000
    private lazy var limit = heightAnchor.constraint(lessThanOrEqualToConstant: Self.tall)
    /// The most height it takes for a document it is as high as.
    var cap: CGFloat {
        get { limit.constant }
        set { limit.constant = newValue }
    }

    /// Over a list that sets its own frame.
    init(over list: NSView) {
        super.init(frame: .zero)
        documentView = list
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        automaticallyAdjustsContentInsets = false
        super.scrollerStyle = .overlay
    }

    /// Over `document`, as wide as the view. It is as high as the document, up to `cap` and never under
    /// `least`, or with `fills` as high as the place it is given.
    convenience init(_ document: NSView, fills: Bool = false, least: CGFloat = 0, cap: CGFloat? = nil) {
        let holder = Pane()
        holder.pin(document)
        holder.translatesAutoresizingMaskIntoConstraints = false
        self.init(over: holder)
        NSLayoutConstraint.activate([
            holder.topAnchor.constraint(equalTo: contentView.topAnchor), holder.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            holder.widthAnchor.constraint(equalTo: contentView.widthAnchor),
        ])
        if fills {
            setContentHuggingPriority(.init(1), for: .vertical)
            setContentCompressionResistancePriority(.init(1), for: .vertical)
        } else {
            let whole = heightAnchor.constraint(equalTo: holder.heightAnchor), some = heightAnchor.constraint(greaterThanOrEqualToConstant: least)
            // Less than the window keeps its size by, and than the words of the document keep theirs: a long
            // document scrolls, and neither makes the window larger nor is squeezed.
            for height in [whole, some] { height.priority = .windowSizeStayPut - 10 }
            NSLayoutConstraint.activate([whole, some, limit])
        }
        if let cap { self.cap = cap }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// The scroller lies over the content also for a person whose Mac always shows scroll bars: one beside
    /// it would leave the rows less than their width. macOS sets the style of every scroll view again when
    /// that setting or the mouse changes.
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}
