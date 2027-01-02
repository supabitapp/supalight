import AppKit

extension TerminalView {
    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityValue() -> Any? { engine.visibleText }

    override func accessibilitySelectedText() -> String? { engine.selectedText ?? "" }

    override func accessibilityNumberOfCharacters() -> Int { visible.length }

    override func accessibilityVisibleCharacterRange() -> NSRange { NSRange(location: 0, length: visible.length) }

    override func accessibilitySelectedTextRange() -> NSRange {
        guard let text = engine.selectedText else { return NSRange(location: 0, length: 0) }
        let range = visible.range(of: text)
        return range.location == NSNotFound ? NSRange(location: 0, length: 0) : range
    }

    override func accessibilityInsertionPointLineNumber() -> Int { engine.frame.cursor?.row ?? 0 }

    override func accessibilityString(for range: NSRange) -> String? {
        let text = visible
        let range = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        return text.substring(with: range)
    }

    override func accessibilityLine(for index: Int) -> Int {
        let text = visible
        return text.substring(to: min(max(0, index), text.length)).count { $0.isNewline }
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        let text = visible
        var range = NSRange(location: 0, length: 0)
        for _ in 0...max(0, min(line, engine.grid.rows)) {
            guard NSMaxRange(range) < text.length else { return NSRange(location: text.length, length: 0) }
            range = text.lineRange(for: NSRange(location: NSMaxRange(range), length: 0))
        }
        return range
    }

    private var visible: NSString { engine.visibleText as NSString }
}
