import Accessibility
import AppKit
import GhosttyVt

final class TerminalView: NSView {
    private static let blinkInterval: TimeInterval = 0.53

    let session: TerminalSession
    var engine: TerminalEngine { session.engine }
    var arrange: () -> Void = {}
    private(set) var metrics: TerminalMetrics
    private(set) var theme: TerminalTheme
    private(set) var isFocused = false
    private let glyphs = TerminalGlyphs()
    private var decoration = TerminalDecoration()
    private var displayLink: CADisplayLink?
    private var isStale = true
    private var isResponder = false
    private var blink: Timer?
    private var isCursorShown = true

    var keys = TerminalKeyState()
    var pointer = TerminalPointerState()
    var marked: TerminalMarkedText? {
        didSet { needsDisplay = true }
    }

    init(_ session: TerminalSession) {
        self.session = session
        metrics = TerminalMetrics(scale: 2)
        theme = TerminalTheme(NSAppearance.currentDrawing())
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Terminal")
        session.view = self
        observe(NSColor.systemColorsDidChangeNotification, #selector(colorsDidChange))
        observe(AccessibilitySettings.prefersNonBlinkingTextInsertionIndicatorDidChangeNotification, #selector(restartBlink))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewWillMove(toWindow next: NSWindow?) {
        super.viewWillMove(toWindow: next)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let next { observe(name, #selector(focusDidChange), from: next) }
        }
        guard next == nil else { return }
        isResponder = false
        focusDidChange()
        displayLink?.invalidate()
        displayLink = nil
        stopAutoscroll()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        session.view = self
        displayLink = displayLink(target: self, selector: #selector(displayDidRefresh))
        displayLink?.add(to: .main, forMode: .common)
        viewDidChangeBackingProperties()
        colorsDidChange()
        takeFocus()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window else { return }
        let next = TerminalMetrics(scale: window.backingScaleFactor)
        guard next != metrics else { return }
        metrics = next
        needsLayout = true
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        colorsDidChange()
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        guard window != nil, let grid = metrics.grid(fitting: bounds.size) else { return }
        session.resize(grid)
    }

    func takeFocus() { window?.makeFirstResponder(self) }

    override func becomeFirstResponder() -> Bool {
        isResponder = true
        focusDidChange()
        return true
    }

    override func resignFirstResponder() -> Bool {
        isResponder = false
        keys.pressed.removeAll()
        discardMarkedText()
        focusDidChange()
        return true
    }

    func sessionDidChange() {
        discardMarkedText()
        restartBlink()
        contentDidChange()
    }

    func contentDidChange() {
        isStale = true
        displayLink?.isPaused = false
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        if isStale { refresh() }
    }

    override func draw(_ dirty: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let frame = engine.frame
        context.setFillColor(frame.background.cgColor)
        context.fill(dirty.intersection(bounds))
        let painter = TerminalPainter(
            context: context, metrics: metrics, theme: theme, glyphs: glyphs, background: frame.background, isFocused: isFocused
        )
        for (index, row) in frame.rows.enumerated() where metrics.rect(row: index, columns: row.cells.indices).intersects(dirty) {
            painter.draw(row, at: index, decoration)
        }
        if let marked, let rect = markedRect {
            painter.draw(marked, in: rect)
        } else if let cursor = visibleCursor, isCursorShown, frame.rows.indices.contains(cursor.row) {
            painter.draw(cursor, over: frame.rows[cursor.row])
        }
    }

    var cursorRect: CGRect {
        guard let cursor = engine.frame.cursor else { return metrics.rect(row: 0, columns: 0..<1) }
        return metrics.rect(row: cursor.row, columns: cursor.column..<cursor.column + cursor.span)
    }

    var markedRect: CGRect? {
        guard let marked else { return nil }
        let width = (marked.width * metrics.scale).rounded(.up) / metrics.scale
        let start = min(cursorRect.minX, max(TerminalMetrics.padding.width, bounds.width - TerminalMetrics.padding.width - width))
        return CGRect(x: start, y: cursorRect.minY, width: width, height: metrics.cell.height)
    }

    var hoveredLink: TerminalLink? {
        didSet {
            guard hoveredLink != oldValue else { return }
            decoration.link = hoveredLink?.cells ?? []
            toolTip = hoveredLink?.url.absoluteString
            needsDisplay = true
        }
    }

    private var visibleCursor: TerminalCursor? { session.ended ? nil : engine.frame.cursor }

    private func refresh() {
        let previous = visibleCursor
        let damage = engine.refresh()
        isStale = engine.isHeld
        let highlights = session.find.refresh()
        if highlights != decoration.highlights {
            decoration.highlights = highlights
            needsDisplay = true
        }
        switch damage {
        case .none: break
        case .all: needsDisplay = true
        case .rows(let rows):
            for row in rows { setNeedsDisplay(CGRect(x: 0, y: metrics.rect(row: row, columns: 0..<1).minY, width: bounds.width, height: metrics.cell.height)) }
        }
        if visibleCursor != previous { restartBlink() }
        guard damage != .none else { return }
        arrange()
        updatePointer()
        if NSWorkspace.shared.isVoiceOverEnabled { NSAccessibility.post(element: self, notification: .valueChanged) }
    }

    @objc private func displayDidRefresh(_ link: CADisplayLink) {
        if isStale { refresh() }
        if !isStale { link.isPaused = true }
    }

    @objc private func colorsDidChange() {
        theme = TerminalTheme(effectiveAppearance)
        session.apply(theme)
        needsDisplay = true
    }

    @objc private func focusDidChange() {
        let next = isResponder && window?.isKeyWindow == true
        guard next != isFocused else { return }
        isFocused = next
        session.focus(next)
        if !next {
            pointer.wantsLink = false
            updatePointer()
        }
        restartBlink()
        needsDisplay = true
    }

    @objc private func restartBlink() {
        blink?.invalidate()
        blink = nil
        showCursor(true)
        let isSteady = AccessibilitySettings.prefersNonBlinkingTextInsertionIndicator
        guard isFocused, !isSteady, visibleCursor?.blinks == true else { return }
        let timer = Timer(timeInterval: Self.blinkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self.map { $0.showCursor(!$0.isCursorShown) } }
        }
        timer.tolerance = Self.blinkInterval / 10
        RunLoop.main.add(timer, forMode: .common)
        blink = timer
    }

    private func showCursor(_ isShown: Bool) {
        guard isShown != isCursorShown else { return }
        isCursorShown = isShown
        setNeedsDisplay(cursorRect)
    }

    private func observe(_ name: Notification.Name, _ action: Selector, from sender: Any? = nil) {
        NotificationCenter.default.addObserver(self, selector: action, name: name, object: sender)
    }
}
