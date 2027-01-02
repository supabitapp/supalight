import GhosttyVt

enum Vt {
    static func read<Value>(_ initial: Value, _ body: (UnsafeMutableRawPointer) -> GhosttyResult) -> Value? {
        var value = initial
        let result = withUnsafeMutablePointer(to: &value) { body(UnsafeMutableRawPointer($0)) }
        return result == GHOSTTY_SUCCESS ? value : nil
    }

    static func bytes(_ encode: (UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>) -> GhosttyResult) -> [UInt8] {
        var room = [UInt8](repeating: 0, count: 128)
        var count = 0
        var result = encode(&room, room.count, &count)
        if result == GHOSTTY_OUT_OF_SPACE, count > room.count {
            room = [UInt8](repeating: 0, count: count)
            result = encode(&room, room.count, &count)
        }
        return result == GHOSTTY_SUCCESS ? Array(room.prefix(count)) : []
    }

    static func withString<Value>(_ text: String, _ body: (GhosttyString) -> Value) -> Value {
        Array(text.utf8).withUnsafeBufferPointer { body(GhosttyString(ptr: $0.baseAddress, len: $0.count)) }
    }

    static func string(_ text: GhosttyString) -> String {
        guard let start = text.ptr, text.len > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: start, count: text.len), as: UTF8.self)
    }

    static func point(_ tag: GhosttyPointTag, column: Int, row: Int) -> GhosttyPoint {
        GhosttyPoint(
            tag: tag,
            value: GhosttyPointValue(coordinate: GhosttyPointCoordinate(x: UInt16(clamping: column), y: UInt32(clamping: row)))
        )
    }
}

enum VtMode: UInt16 {
    case alternateScroll = 1007
    case focusEvents = 1004
    case bracketedPaste = 2004
    case synchronizedOutput = 2026
    case graphemeClusters = 2027
    case reportColorScheme = 2031

    var packed: GhosttyMode { ghostty_mode_new(rawValue, false) }
}

struct TerminalStyle: OptionSet, Hashable {
    let rawValue: UInt16

    static let bold = Self(rawValue: 1 << 0)
    static let italic = Self(rawValue: 1 << 1)
    static let faint = Self(rawValue: 1 << 2)
    static let inverse = Self(rawValue: 1 << 4)
    static let invisible = Self(rawValue: 1 << 5)
    static let strikethrough = Self(rawValue: 1 << 6)
    static let overline = Self(rawValue: 1 << 7)
    static let face: Self = [.bold, .italic]

    enum Underline: UInt16 {
        case none, single, double, curly, dotted, dashed
    }

    var underline: Underline { Underline(rawValue: (rawValue >> 8) & 0x7) ?? .single }
}

struct RGB: Hashable {
    var r: UInt8
    var g: UInt8
    var b: UInt8

    init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    init(_ hex: Int) {
        self.init(UInt8(truncatingIfNeeded: hex >> 16), UInt8(truncatingIfNeeded: hex >> 8), UInt8(truncatingIfNeeded: hex))
    }

    init(_ color: GhosttyColorRgb) {
        self.init(color.r, color.g, color.b)
    }

    var vt: GhosttyColorRgb { GhosttyColorRgb(r: r, g: g, b: b) }

    func mixed(with other: RGB, by amount: Double) -> RGB {
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 {
            UInt8(clamping: Int((Double(a) * (1 - amount) + Double(b) * amount).rounded()))
        }
        return RGB(mix(r, other.r), mix(g, other.g), mix(b, other.b))
    }
}
