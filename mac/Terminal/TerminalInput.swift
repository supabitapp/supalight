import GhosttyVt

struct TerminalKeystroke {
    var action = GHOSTTY_KEY_ACTION_PRESS
    var key = GHOSTTY_KEY_UNIDENTIFIED
    var mods: GhosttyMods = 0
    var consumed: GhosttyMods = 0
    var text = ""
    var unshifted: UInt32 = 0
    var isComposing = false
    var isModifier = false

    var isTyping: Bool { action != GHOSTTY_KEY_ACTION_RELEASE && !isModifier }
}

struct TerminalMouseInput {
    var action: GhosttyMouseAction
    var button: GhosttyMouseButton?
    var mods: GhosttyMods
    var position: GhosttySurfacePosition
    var isPressed: Bool
}

final class TerminalInput {
    private let engine: TerminalEngine
    private var keys: GhosttyKeyEncoder?
    private var key: GhosttyKeyEvent?
    private var mice: GhosttyMouseEncoder?
    private var mouse: GhosttyMouseEvent?

    init(_ engine: TerminalEngine) {
        self.engine = engine
        _ = ghostty_key_encoder_new(nil, &keys)
        _ = ghostty_key_event_new(nil, &key)
        _ = ghostty_mouse_encoder_new(nil, &mice)
        _ = ghostty_mouse_event_new(nil, &mouse)
        var once = true
        _ = ghostty_mouse_encoder_set(mice, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &once)
    }

    deinit {
        ghostty_mouse_event_free(mouse)
        ghostty_mouse_encoder_free(mice)
        ghostty_key_event_free(key)
        ghostty_key_encoder_free(keys)
    }

    func encode(_ stroke: TerminalKeystroke) -> [UInt8] {
        _ = ghostty_key_encoder_set_from_terminal(keys, engine.terminal)
        _ = ghostty_key_event_set_action(key, stroke.action)
        _ = ghostty_key_event_set_key(key, stroke.key)
        _ = ghostty_key_event_set_mods(key, stroke.mods)
        _ = ghostty_key_event_set_consumed_mods(key, stroke.consumed)
        _ = ghostty_key_event_set_composing(key, stroke.isComposing)
        _ = ghostty_key_event_set_unshifted_codepoint(key, stroke.unshifted)
        return Vt.withString(stroke.text) { text in
            _ = ghostty_key_event_set_utf8(key, text)
            defer { _ = ghostty_key_event_set_utf8(key, GhosttyString()) }
            return Vt.bytes { ghostty_key_encoder_encode(keys, key, $0, $1, $2) }
        }
    }

    func encode(_ input: TerminalMouseInput, surface: GhosttyMouseEncoderSize) -> [UInt8] {
        var surface = surface
        var isPressed = input.isPressed
        _ = ghostty_mouse_encoder_set_from_terminal(mice, engine.terminal)
        _ = ghostty_mouse_encoder_set(mice, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &surface)
        _ = ghostty_mouse_encoder_set(mice, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &isPressed)
        _ = ghostty_mouse_event_set_action(mouse, input.action)
        _ = ghostty_mouse_event_set_mods(mouse, input.mods)
        _ = ghostty_mouse_event_set_position(mouse, GhosttyMousePosition(x: Float(input.position.x), y: Float(input.position.y)))
        if let button = input.button {
            _ = ghostty_mouse_event_set_button(mouse, button)
        } else {
            _ = ghostty_mouse_event_clear_button(mouse)
        }
        return Vt.bytes { ghostty_mouse_encoder_encode(mice, mouse, $0, $1, $2) }
    }

    func paste(_ text: String) -> [UInt8] {
        var data = Array(text.utf8).map(CChar.init(bitPattern:))
        let isBracketed = engine.isOn(.bracketedPaste)
        return data.withUnsafeMutableBufferPointer { data in
            Vt.bytes { ghostty_paste_encode(data.baseAddress, data.count, isBracketed, $0, $1, $2) }
        }
    }

    func isSafeToPaste(_ text: String) -> Bool {
        if engine.isOn(.bracketedPaste) { return !text.contains("\u{1b}[201~") }
        return Array(text.utf8).map(CChar.init(bitPattern:)).withUnsafeBufferPointer { ghostty_paste_is_safe($0.baseAddress, $0.count) }
    }

    func focus(_ isFocused: Bool) -> [UInt8] {
        guard engine.isOn(.focusEvents) else { return [] }
        return Vt.bytes { ghostty_focus_encode(isFocused ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST, $0, $1, $2) }
    }

    func colorScheme(_ scheme: GhosttyColorScheme) -> [UInt8] {
        guard engine.isOn(.reportColorScheme) else { return [] }
        return Vt.bytes { ghostty_color_scheme_report_encode(scheme, $0, $1, $2) }
    }
}
