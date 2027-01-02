import Foundation
import Observation

@MainActor @Observable final class TerminalFind {
    private(set) var isShown = false
    private(set) var count = 0
    private(set) var position: Int?
    private(set) var focusRequests = 0
    var needle = "" {
        didSet { if needle != oldValue { search() } }
    }

    @ObservationIgnored var isFocused = false
    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored var closed: () -> Void = {}
    @ObservationIgnored private let engine: TerminalEngine
    @ObservationIgnored private var matcher: TerminalSearch?

    init(_ engine: TerminalEngine) { self.engine = engine }

    var summary: String {
        if needle.isEmpty { return "" }
        guard count > 0 else { return "No matches" }
        return position.map { "\($0) of \(count)" } ?? "\(count)"
    }

    func show() {
        isShown = true
        focusRequests += 1
        if matcher == nil { search() }
    }

    func hide() {
        isShown = false
        isFocused = false
        matcher = nil
        publish()
        changed()
        closed()
    }

    func look(for text: String) {
        needle = text
        show()
    }

    func selectOlder() { step { $0.selectOlder() } }

    func selectNewer() { step { $0.selectNewer() } }

    func refresh() -> [TerminalHighlight] {
        guard let matcher else { return [] }
        matcher.update()
        publish()
        return matcher.highlights()
    }

    private func search() {
        let matcher = matcher ?? TerminalSearch(engine)
        self.matcher = matcher
        matcher.look(for: needle)
        if !needle.isEmpty { matcher.selectOlder() }
        publish()
        changed()
    }

    private func step(_ move: (TerminalSearch) -> Void) {
        guard !needle.isEmpty else { return show() }
        if !isShown { show() }
        guard let matcher else { return }
        move(matcher)
        publish()
        changed()
    }

    private func publish() {
        let total = matcher?.count ?? 0
        let selected = matcher?.selectedIndex.map { $0 + 1 }
        if count != total { count = total }
        if position != selected { position = selected }
    }
}
