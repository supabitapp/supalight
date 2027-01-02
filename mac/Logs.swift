import SwiftUI

struct Logs: View {
    let empty: String
    @Environment(Model.self) private var model
    @FocusState private var searching: Bool

    var body: some View {
        let log = model.screen.log
        let lines = model.logs
        VStack(spacing: 0) {
            tools(log)
            Divider()
            if log.load == .failed && !lines.lines.isEmpty {
                Strip(text: "Could not load new lines: \(log.reason)", symbol: "exclamationmark.triangle.fill", bad: true) {}
            }
            if !lines.lines.isEmpty {
                LogText(lines: lines, wrap: log.wrap, follows: !log.paused) { model.send(.log(action: $0 ? .resume : .pause)) }
                    .overlay(alignment: .bottom) {
                        if log.paused && log.held {
                            Button("Show New Lines", systemImage: "arrow.down") { model.send(.log(action: .resume)) }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .padding(.bottom, 14)
                        }
                    }
            } else if log.only && !log.query.isEmpty && log.matches == 0 {
                Empty(title: "No matching lines", note: "No line contains “\(log.query)”.")
            } else {
                switch log.load {
                case .waiting: Loading(title: "Loading logs…")
                case .ready: Empty(title: "No logs yet", note: empty)
                case .failed: Empty(title: "Could not load logs", note: log.reason)
                }
            }
        }
        .onChange(of: model.finds) { searching = true }
    }

    private func tools(_ log: LogPanel) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search logs", text: query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onKeyPress(keys: [.return]) { press in
                        model.send(.log(action: .step(older: !press.modifiers.contains(.shift))))
                        return .handled
                    }
                    .onExitCommand { if log.query.isEmpty { searching = false } else { model.send(.log(action: .search(query: ""))) } }
                if !log.query.isEmpty {
                    Text(log.matches == 0 ? "No matches" : "\(log.current + 1) of \(log.matches)").font(.callout).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    Group {
                        Button("Older match", systemImage: "chevron.up") { model.send(.log(action: .step(older: true))) }.keyboardShortcut("g").help("Older match")
                        Button("Newer match", systemImage: "chevron.down") { model.send(.log(action: .step(older: false))) }.keyboardShortcut("g", modifiers: [.command, .shift]).help("Newer match")
                    }
                    .disabled(log.matches == 0)
                    Button("Clear search", systemImage: "xmark.circle.fill") { model.send(.log(action: .search(query: ""))) }.help("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(.quinary, in: .rect(cornerRadius: 7))
            .frame(maxWidth: 380)
            Spacer()
            toggle("Show only matching lines", "line.3.horizontal.decrease", log.only, .only)
            toggle("Show timestamps", "clock", log.stamps, .stamps)
            toggle("Wrap long lines", "arrow.turn.down.left", log.wrap, .wrap)
            toggle("Follow new lines", "arrow.down.to.line", !log.paused, log.paused ? .resume : .pause)
            CopyButton(label: log.only && !log.query.isEmpty ? "Copy matching lines" : "Copy logs", text: model.logText())
                .disabled(model.logs.lines.isEmpty)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 42)
    }

    private func toggle(_ label: String, _ symbol: String, _ on: Bool, _ action: Command.Log) -> some View {
        Toggle(label, systemImage: symbol, isOn: Binding { on } set: { _ in model.send(.log(action: action)) }).toggleStyle(.button).help(label)
    }

    private var query: Binding<String> {
        Binding { model.screen.log.query } set: { if $0 != model.screen.log.query { model.send(.log(action: .search(query: $0))) } }
    }
}

struct LogText: NSViewRepresentable {
    let lines: LogLines
    let wrap: Bool
    let follows: Bool
    let atEnd: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.show(self) }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let scroll = NSScrollView()
        private let text = NSTextView(usingTextLayoutManager: false)
        private var shown: LogText?
        private var width = 0
        private let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

        override init() {
            super.init()
            text.delegate = self
            text.isEditable = false
            text.isRichText = false
            text.usesFontPanel = false
            text.textContainerInset = NSSize(width: 12, height: 8)
            text.backgroundColor = .textBackgroundColor
            text.layoutManager?.allowsNonContiguousLayout = true
            text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            text.isVerticallyResizable = true
            text.setAccessibilityLabel("Logs")
            scroll.documentView = text
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            for name in [NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: name, object: scroll)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
            scroll.contentView.postsFrameChangedNotifications = true
        }

        func show(_ next: LogText) {
            let last = shown
            let left = last?.follows == true && !isAtEnd
            shown = next
            if last?.follows == false && next.follows { text.setSelectedRange(NSRange(location: 0, length: 0)) }
            if last?.wrap != next.wrap { wrap(next.wrap) }
            if last?.lines != next.lines { replace(last?.lines, next.lines) }
            if let target = next.lines.target, last?.lines.target != target || last?.lines.lines[safe: target] != next.lines.lines[safe: target] {
                reveal(target)
            } else if left {
                report()
            } else if next.follows {
                toEnd()
            }
        }

        private func wrap(_ on: Bool) {
            scroll.hasHorizontalScroller = !on
            text.isHorizontallyResizable = !on
            text.autoresizingMask = on ? .width : []
            text.textContainer?.widthTracksTextView = on
            text.textContainer?.size = NSSize(width: on ? scroll.contentSize.width : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            if on { text.setFrameSize(NSSize(width: scroll.contentSize.width, height: text.frame.height)) }
        }

        private func replace(_ old: LogLines?, _ new: LogLines) {
            guard let storage = text.textStorage else { return }
            let widest = min(new.lines.map(\.source.count).max() ?? 0, 24)
            let kept = widest == width && old?.target == nil && new.target == nil ? old.flatMap { overlap($0.lines, new.lines) } : nil
            width = widest
            storage.beginEditing()
            if let old, let kept {
                let gone = old.lines[..<(old.lines.count - kept)].reduce(0) { $0 + styled($1, current: false).length }
                storage.deleteCharacters(in: NSRange(location: 0, length: gone))
                for line in new.lines[kept...] { storage.append(styled(line, current: false)) }
            } else {
                let whole = NSMutableAttributedString()
                for (index, line) in new.lines.enumerated() { whole.append(styled(line, current: index == new.target)) }
                storage.setAttributedString(whole)
            }
            storage.endEditing()
        }

        private func overlap(_ old: [LogLine], _ new: [LogLine]) -> Int? {
            for start in old.indices where old[start] == new.first && old.count - start <= new.count && old[start...].elementsEqual(new[..<(old.count - start)]) {
                return old.count - start
            }
            return nil
        }

        private func styled(_ line: LogLine, current: Bool) -> NSAttributedString {
            let out = NSMutableAttributedString()
            let faint: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
            if !line.at.isEmpty { out.append(NSAttributedString(string: "\(line.at)  ", attributes: faint)) }
            if width > 0 { out.append(NSAttributedString(string: line.source.padding(toLength: width, withPad: " ", startingAt: 0) + "  ", attributes: faint)) }
            out.append(NSAttributedString(string: "\(line.text)\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2
            out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
            if line.hit { out.addAttribute(.backgroundColor, value: NSColor.findHighlightColor.withAlphaComponent(current ? 0.7 : 0.22), range: NSRange(location: 0, length: out.length)) }
            return out
        }

        private func reveal(_ target: Int) {
            guard let shown else { return }
            let before = shown.lines.lines[..<target].reduce(0) { $0 + styled($1, current: false).length }
            let range = NSRange(location: before, length: styled(shown.lines.lines[target], current: true).length - 1)
            text.scrollRangeToVisible(range)
            report()
        }

        private func toEnd() { text.scrollRangeToVisible(NSRange(location: text.textStorage?.length ?? 0, length: 0)) }

        private var isAtEnd: Bool { scroll.contentView.bounds.maxY >= text.frame.maxY - 4 }

        private func report() {
            guard let shown, isAtEnd != shown.follows, !isAtEnd || text.selectedRange().length == 0 else { return }
            let end = isAtEnd
            DispatchQueue.main.async { if self.shown?.follows != end { shown.atEnd(end) } }
        }

        @objc private func scrolled() { report() }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let shown, shown.follows, text.selectedRange().length > 0 else { return }
            DispatchQueue.main.async { if self.text.selectedRange().length > 0 { shown.atEnd(false) } }
        }

        @objc private func resized() {
            if let shown, shown.wrap, shown.follows { toEnd() }
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
