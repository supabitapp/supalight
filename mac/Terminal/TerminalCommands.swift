import AppKit

extension TerminalView: NSUserInterfaceValidations {
    @objc func copy(_ sender: Any?) { session.copySelection() }

    @objc func paste(_ sender: Any?) {
        guard let text = session.pasteboard.string(forType: .string) else { return }
        session.paste(text)
    }

    override func selectAll(_ sender: Any?) { session.select { engine.selectAll() } }

    @objc func clearTerminal(_ sender: Any?) { session.clear() }

    @objc func performFindPanelAction(_ sender: Any?) { performTextFinderAction(sender) }

    override func performTextFinderAction(_ sender: Any?) {
        switch Self.findAction(sender) {
        case .showFindInterface: session.find.show()
        case .nextMatch: session.find.selectOlder()
        case .previousMatch: session.find.selectNewer()
        case .hideFindInterface: session.find.hide()
        case .setSearchString: engine.selectedText.map(session.find.look)
        default: break
        }
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): engine.selection != nil
        case #selector(paste(_:)): !session.ended && session.pasteboard.string(forType: .string) != nil
        case #selector(clearTerminal(_:)): !engine.isAlternate
        case #selector(performFindPanelAction(_:)), #selector(performTextFinderAction(_:)): canFind(Self.findAction(item))
        default: true
        }
    }

    func confirmPaste(_ text: String, _ insert: @escaping () -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Paste this text?"
        alert.informativeText = "A shell can run each line as soon as it is pasted.\n\n\(Self.preview(text))"
        alert.addButton(withTitle: "Paste")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { insert() } }
    }

    private func canFind(_ action: NSTextFinder.Action?) -> Bool {
        switch action {
        case .showFindInterface: true
        case .nextMatch, .previousMatch: !session.find.needle.isEmpty
        case .hideFindInterface: session.find.isShown
        case .setSearchString: engine.selection != nil
        default: false
        }
    }

    private static func findAction(_ sender: Any?) -> NSTextFinder.Action? {
        let tag = (sender as? NSValidatedUserInterfaceItem)?.tag ?? (sender as? NSControl)?.tag
        return tag.flatMap(NSTextFinder.Action.init)
    }

    private static func preview(_ text: String) -> String {
        let lines = text.prefix(400).split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(6).map { line in
            String(String.UnicodeScalarView(line.unicodeScalars.map { $0.properties.generalCategory == .control ? "\u{FFFD}" : $0 }))
        }
        let isCut = text.count > 400 || lines.count > shown.count
        return shown.joined(separator: "\n") + (isCut ? "\n…" : "")
    }
}
