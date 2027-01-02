import AppKit

final class TerminalScrollView: NSScrollView {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    let terminal: TerminalView
    private let session: TerminalSession
    private var isArranging = false

    init(_ session: TerminalSession) {
        self.session = session
        terminal = TerminalView(session)
        super.init(frame: .zero)
        let document = Document()
        document.addSubview(terminal)
        documentView = document
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        borderType = .noBorder
        drawsBackground = false
        automaticallyAdjustsContentInsets = false
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(userDidScroll), name: NSView.boundsDidChangeNotification, object: contentView
        )
        terminal.arrange = { [weak self] in self?.arrange() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    override func tile() {
        isArranging = true
        super.tile()
        isArranging = false
        arrange()
    }

    private func arrange() {
        guard !isArranging, let documentView else { return }
        isArranging = true
        defer { isArranging = false }
        let size = contentView.bounds.size
        let row = terminal.metrics.cell.height
        let scroll = session.engine.scroll
        documentView.setFrameSize(CGSize(width: size.width, height: size.height + CGFloat(scroll.end) * row))
        let target = CGFloat(scroll.offset) * row
        if session.engine.isFollowing || abs(contentView.bounds.minY - target) >= row {
            contentView.scroll(to: CGPoint(x: 0, y: target))
            reflectScrolledClipView(contentView)
        }
        terminal.frame = CGRect(origin: contentView.bounds.origin, size: size)
    }

    @objc private func userDidScroll() {
        guard !isArranging else { return }
        let row = Int((contentView.bounds.minY / terminal.metrics.cell.height).rounded())
        terminal.setFrameOrigin(contentView.bounds.origin)
        guard row != session.engine.scroll.offset else { return }
        session.engine.scroll(toRow: row)
        terminal.contentDidChange()
    }
}
