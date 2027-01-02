import GhosttyVt

struct TerminalGrid: Equatable {
    var rows = 24
    var columns = 80
    var cellWidth = 8
    var cellHeight = 16
}

struct TerminalEffects {
    var replies: [UInt8] = []
    var bell = false
    var clipboard: String?
}

struct TerminalScrollPosition: Equatable {
    var total = 0
    var offset = 0
    var visible = 0

    var end: Int { max(0, total - visible) }
}

final class TerminalEngine {
    static let scrollbackLines = 10_000
    static let scrollbackBytes = 128 << 20
    static let clipboardBytes = 4 << 20
    static let longestHold = Duration.seconds(1)

    let terminal: GhosttyTerminal?
    let frame: TerminalFrame
    private(set) var grid = TerminalGrid()
    private(set) var theme: TerminalTheme?
    private var effects = TerminalEffects()
    private var heldSince: ContinuousClock.Instant?
    private var clearing = false

    init() {
        var handle: GhosttyTerminal?
        _ = ghostty_terminal_new(nil, &handle, UInt16(grid.columns), UInt16(grid.rows))
        terminal = handle
        frame = TerminalFrame()
        configure()
    }

    deinit { ghostty_terminal_free(terminal) }

    func feed(_ bytes: UnsafeBufferPointer<UInt8>) -> TerminalEffects {
        ghostty_terminal_vt_write(terminal, bytes.baseAddress, bytes.count)
        if clearing { clear() }
        return takeEffects()
    }

    func write(_ text: String) {
        Vt.withString(text) { ghostty_terminal_vt_write(terminal, $0.ptr, $0.len) }
    }

    func resize(_ next: TerminalGrid) -> TerminalEffects {
        grid = next
        _ = ghostty_terminal_resize(
            terminal, UInt16(clamping: next.columns), UInt16(clamping: next.rows),
            UInt32(clamping: next.cellWidth), UInt32(clamping: next.cellHeight)
        )
        return takeEffects()
    }

    func apply(_ next: TerminalTheme) {
        theme = next
        var foreground = next.foreground.vt
        var background = next.background.vt
        var palette = next.palette
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette)
    }

    var isHeld: Bool {
        guard let heldSince else { return false }
        if ContinuousClock.now - heldSince < Self.longestHold { return true }
        set(.synchronizedOutput, false)
        self.heldSince = nil
        return false
    }

    func refresh() -> TerminalDamage {
        if !isHeld { frame.capture(terminal) }
        return theme.map(frame.take) ?? .none
    }

    func isOn(_ mode: VtMode) -> Bool {
        var config = GhosttyTerminalModeConfig(mode: mode.packed, value: false)
        return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &config) == GHOSTTY_SUCCESS && config.value
    }

    var isAlternate: Bool {
        read(GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, GHOSTTY_TERMINAL_SCREEN_PRIMARY) == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    var tracksMouse: Bool { read(GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, false) ?? false }

    var capturesShift: Bool { read(GHOSTTY_TERMINAL_DATA_MOUSE_SHIFT_CAPTURE, false) ?? false }

    var pointerShape: GhosttyMouseShape { read(GHOSTTY_TERMINAL_DATA_MOUSE_SHAPE, GHOSTTY_MOUSE_SHAPE_TEXT) ?? GHOSTTY_MOUSE_SHAPE_TEXT }

    var isFollowing: Bool { read(GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE, true) ?? true }

    var scroll: TerminalScrollPosition {
        guard let bar = read(GHOSTTY_TERMINAL_DATA_SCROLLBAR, GhosttyTerminalScrollbar()) else { return TerminalScrollPosition() }
        return TerminalScrollPosition(total: Int(clamping: bar.total), offset: Int(clamping: bar.offset), visible: Int(clamping: bar.len))
    }

    func scroll(by rows: Int) {
        scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, GhosttyTerminalScrollViewportValue(delta: rows))
    }

    func scroll(toRow row: Int) {
        scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW, GhosttyTerminalScrollViewportValue(row: max(0, row)))
    }

    func scrollToEnd() {
        scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM, GhosttyTerminalScrollViewportValue())
    }

    func clear() {
        guard !isAlternate else {
            clearing = false
            return
        }
        clearing = !(read(GHOSTTY_TERMINAL_DATA_VT_GROUND, true) ?? true)
        if clearing { return }
        let row = Int(read(GHOSTTY_TERMINAL_DATA_CURSOR_Y, UInt16(0)) ?? 0)
        let column = Int(read(GHOSTTY_TERMINAL_DATA_CURSOR_X, UInt16(0)) ?? 0)
        selection = nil
        scrollToEnd()
        if row > 0 { write("\u{1b}[H\u{1b}[\(row)M\u{1b}[1;\(column + 1)H") }
        write("\u{1b}[3J")
    }

    func release() {
        write("\u{18}")
        if isAlternate { write("\u{1b}[?1049l") }
        write("\u{1b}[?9;1000;1002;1003;1004;2004;2026;2031;2048l\u{1b}[=0u\u{1b}[>4m\u{1b}[!p")
    }

    var selection: GhosttySelection? {
        get { read(GHOSTTY_TERMINAL_DATA_SELECTION, GhosttySelection()) }
        set {
            guard var next = newValue else {
                _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nil)
                return
            }
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &next)
        }
    }

    func selectAll() {
        selection = Vt.read(GhosttySelection()) { ghostty_terminal_select_all(terminal, $0.assumingMemoryBound(to: GhosttySelection.self)) }
    }

    func text(in selection: GhosttySelection, unwrapped: Bool) -> String {
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS else { return "" }
        defer { ghostty_formatter_free(formatter) }
        var range = selection
        var unwrap = unwrapped
        _ = ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap)
        guard ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &range) == GHOSTTY_SUCCESS else { return "" }
        var start: UnsafeMutablePointer<UInt8>?
        var count = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &start, &count) == GHOSTTY_SUCCESS else { return "" }
        defer { ghostty_free(nil, start, count) }
        return Vt.string(GhosttyString(ptr: start, len: count))
    }

    var selectedText: String? {
        guard let selection else { return nil }
        let text = text(in: selection, unwrapped: true)
        return text.isEmpty ? nil : text
    }

    var visibleText: String {
        guard
            let start = reference(GHOSTTY_POINT_TAG_VIEWPORT, column: 0, row: 0),
            let end = reference(GHOSTTY_POINT_TAG_VIEWPORT, column: grid.columns - 1, row: grid.rows - 1)
        else { return "" }
        return text(in: GhosttySelection(start: start, end: end, rectangle: false), unwrapped: false)
    }

    func reference(_ tag: GhosttyPointTag, column: Int, row: Int) -> GhosttyGridRef? {
        guard column >= 0, row >= 0 else { return nil }
        var reference = GhosttyGridRef()
        let result = ghostty_terminal_grid_ref(terminal, Vt.point(tag, column: column, row: row), &reference)
        return result == GHOSTTY_SUCCESS ? reference : nil
    }

    func position(of reference: GhosttyGridRef, in tag: GhosttyPointTag) -> (column: Int, row: Int)? {
        var reference = reference
        var point = GhosttyPointCoordinate()
        guard ghostty_terminal_point_from_grid_ref(terminal, &reference, tag, &point) == GHOSTTY_SUCCESS else { return nil }
        return (Int(point.x), Int(clamping: point.y))
    }

    private func takeEffects() -> TerminalEffects {
        defer { effects = TerminalEffects() }
        return effects
    }

    private func read<Value>(_ data: GhosttyTerminalData, _ initial: Value) -> Value? {
        Vt.read(initial) { ghostty_terminal_get(terminal, data, $0) }
    }

    private func scroll(_ tag: GhosttyTerminalScrollViewportTag, _ value: GhosttyTerminalScrollViewportValue) {
        _ = ghostty_terminal_scroll_viewport(terminal, GhosttyTerminalScrollViewport(tag: tag, value: value))
    }

    private func set(_ mode: VtMode, _ value: Bool) {
        var config = GhosttyTerminalModeConfig(mode: mode.packed, value: value)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE, &config)
    }

    private func configure() {
        var lines = Self.scrollbackLines
        var bytes = Self.scrollbackBytes
        var clipboard = Self.clipboardBytes
        var images = UInt64(0)
        var blink = true
        var clusters = GhosttyTerminalModeConfig(mode: VtMode.graphemeClusters.packed, value: true)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE_MAX_BYTES, &clipboard)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &images)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clusters)
        listen()
    }

    private func listen() {
        let reply: GhosttyTerminalWritePtyFn = { _, context, data, count in
            TerminalEngine.from(context)?.effects.replies.append(contentsOf: UnsafeBufferPointer(start: data, count: count))
        }
        let bell: GhosttyTerminalBellFn = { _, context in TerminalEngine.from(context)?.effects.bell = true }
        let hold: GhosttyTerminalRenderHoldFn = { _, context, held in TerminalEngine.from(context)?.hold(held) }
        let size: GhosttyTerminalSizeFn = { _, context, out in
            guard let grid = TerminalEngine.from(context)?.grid, let out else { return false }
            out.pointee = GhosttySizeReportSize(
                rows: UInt16(clamping: grid.rows), columns: UInt16(clamping: grid.columns),
                cell_width: UInt32(clamping: grid.cellWidth), cell_height: UInt32(clamping: grid.cellHeight)
            )
            return true
        }
        let scheme: GhosttyTerminalColorSchemeFn = { _, context, out in
            guard let theme = TerminalEngine.from(context)?.theme, let out else { return false }
            out.pointee = theme.scheme
            return true
        }
        let clipboard: GhosttyTerminalClipboardWriteFn = { _, context, write in
            guard let engine = TerminalEngine.from(context), let write else { return }
            var reply = GhosttyClipboardWriteReply()
            reply.size = MemoryLayout<GhosttyClipboardWriteReply>.size
            reply.result = engine.copy(write.pointee) ? GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS : GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED
            write.pointee.reply?(write, &reply)
        }
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, Unmanaged.passUnretained(self).toOpaque())
        install(GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(reply, to: UnsafeRawPointer.self))
        install(GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(bell, to: UnsafeRawPointer.self))
        install(GHOSTTY_TERMINAL_OPT_RENDER_HOLD, unsafeBitCast(hold, to: UnsafeRawPointer.self))
        install(GHOSTTY_TERMINAL_OPT_SIZE, unsafeBitCast(size, to: UnsafeRawPointer.self))
        install(GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, unsafeBitCast(scheme, to: UnsafeRawPointer.self))
        install(GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, unsafeBitCast(clipboard, to: UnsafeRawPointer.self))
    }

    private func install(_ option: GhosttyTerminalOption, _ callback: UnsafeRawPointer) {
        _ = ghostty_terminal_set(terminal, option, callback)
    }

    private static func from(_ context: UnsafeMutableRawPointer?) -> TerminalEngine? {
        context.map { Unmanaged<TerminalEngine>.fromOpaque($0).takeUnretainedValue() }
    }

    private func hold(_ held: Bool) {
        if held { frame.capture(terminal) }
        heldSince = held ? .now : nil
    }

    private func copy(_ write: GhosttyClipboardWrite) -> Bool {
        guard write.location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD else { return false }
        let contents = UnsafeBufferPointer(start: write.contents, count: write.contents == nil ? 0 : write.contents_len)
        guard let text = contents.first(where: { Vt.string($0.mime).hasPrefix("text/plain") }) else { return false }
        effects.clipboard = Vt.string(text.data)
        return true
    }
}
