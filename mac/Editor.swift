import SwiftUI

struct FileEditor: NSViewRepresentable {
    let text: String
    let revision: Int
    let name: String
    let editable: Bool
    let finds: Int
    let edited: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.show(self) }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let scroll = NSScrollView()
        private let view = CodeView(usingTextLayoutManager: false)
        private var shown: FileEditor
        private var loaded: Int?
        private let history = UndoManager()

        init(_ editor: FileEditor) {
            shown = editor
            super.init()
            view.delegate = self
            view.setUp()
            scroll.documentView = view
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.verticalRulerView = LineNumbers(view, in: scroll)
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
        }

        func show(_ next: FileEditor) {
            let asked = next.finds != shown.finds
            shown = next
            view.isEditable = next.editable
            view.setAccessibilityLabel("Contents of \(next.name)")
            if loaded != next.revision {
                loaded = next.revision
                view.breakUndoCoalescing()
                view.string = next.text
                history.removeAllActions()
                view.setSelectedRange(NSRange(location: 0, length: 0))
                view.scroll(.zero)
                scroll.verticalRulerView?.needsDisplay = true
                DispatchQueue.main.async { [view] in view.window?.makeFirstResponder(view) }
            }
            if asked { view.find() }
        }

        func undoManager(for view: NSTextView) -> UndoManager? { history }

        func textDidChange(_ notification: Notification) {
            scroll.verticalRulerView?.needsDisplay = true
            shown.edited(view.string)
        }
    }
}

private final class CodeView: NSTextView {
    private static let most = 1_048_576

    func setUp() {
        font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        textColor = .labelColor
        backgroundColor = .textBackgroundColor
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        smartInsertDeleteEnabled = false
        textContainerInset = NSSize(width: 6, height: 8)
        let endless = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        maxSize = endless
        isHorizontallyResizable = true
        isVerticallyResizable = true
        textContainer?.widthTracksTextView = false
        textContainer?.size = endless
        layoutManager?.allowsNonContiguousLayout = true
    }

    func find() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        performTextFinderAction(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard window?.firstResponder === self, event.charactersIgnoringModifiers?.lowercased() == "g", held == .command || held == [.command, .shift] else { return super.performKeyEquivalent(with: event) }
        let item = NSMenuItem()
        item.tag = (held == .command ? NSTextFinder.Action.nextMatch : .previousMatch).rawValue
        performTextFinderAction(item)
        return true
    }

    override func insertNewline(_ sender: Any?) {
        let text = string as NSString
        let line = text.lineRange(for: NSRange(location: selectedRange().location, length: 0))
        let before = text.substring(with: NSRange(location: line.location, length: selectedRange().location - line.location))
        insertText("\n" + before.prefix { $0 == " " || $0 == "\t" }, replacementRange: selectedRange())
    }

    override func insertTab(_ sender: Any?) {
        insertText(string.hasPrefix("\t") || string.contains("\n\t") ? "\t" : "  ", replacementRange: selectedRange())
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard let pasted = pasteboard.string(forType: .string) else { return super.readSelection(from: pasteboard, type: type) }
        let clean = pasted.replacing("\r\n", with: "\n").replacing("\r", with: "\n").replacing("\0", with: "")
        insertText(clean, replacementRange: selectedRange())
        return true
    }

    override func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
        if let added = replacementString, !added.isEmpty {
            let replaced = (string as NSString).substring(with: range).utf8.count
            if string.utf8.count - replaced + added.utf8.count > Self.most {
                NSSound.beep()
                return false
            }
        }
        return super.shouldChangeText(in: range, replacementString: replacementString)
    }
}

private final class LineNumbers: NSRulerView {
    private weak var text: NSTextView?
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    init(_ text: NSTextView, in scroll: NSScrollView) {
        self.text = text
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = text
        ruleThickness = 40
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    @objc private func moved() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) { drawHashMarksAndLabels(in: dirtyRect) }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let text, let layout = text.layoutManager, let container = text.textContainer else { return }
        let whole = text.string as NSString
        let origin = convert(NSPoint.zero, from: text).y + text.textContainerOrigin.y
        let glyphs = layout.glyphRange(forBoundingRect: text.visibleRect, in: container)
        let first = layout.characterIndexForGlyph(at: glyphs.location)
        var number = 1
        whole.enumerateSubstrings(in: NSRange(location: 0, length: first), options: [.byLines, .substringNotRequired]) { _, _, _, _ in number += 1 }
        if first > 0 && whole.lineRange(for: NSRange(location: first, length: 0)).location != first { number -= 1 }
        var at = whole.lineRange(for: NSRange(location: first, length: 0)).location
        while at < NSMaxRange(layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)) {
            let line = whole.lineRange(for: NSRange(location: at, length: 0))
            let box = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: at), effectiveRange: nil)
            label(number, box.offsetBy(dx: 0, dy: origin))
            number += 1
            at = NSMaxRange(line)
        }
        if layout.extraLineFragmentTextContainer != nil && at == whole.length { label(number, layout.extraLineFragmentRect.offsetBy(dx: 0, dy: origin)) }
        let wanted = max(40, CGFloat("\(number)".count) * 7 + 20)
        if abs(wanted - ruleThickness) > 1 { DispatchQueue.main.async { self.ruleThickness = wanted } }
    }

    private func label(_ number: Int, _ box: NSRect) {
        let text = NSAttributedString(string: "\(number)", attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor])
        let size = text.size()
        text.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: box.midY - size.height / 2))
    }
}
