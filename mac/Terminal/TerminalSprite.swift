import CoreGraphics

struct TerminalSprite {
    private enum Weight: Int { case none, light, heavy, double }

    private static let arms: [String] = [
        "1100", "2200", "0011", "0022", "", "", "", "", "", "", "", "", "0101", "0201", "0102", "0202",
        "1001", "2001", "1002", "2002", "0110", "0210", "0120", "0220", "1010", "2010", "1020", "2020", "0111", "0211", "0121", "0112",
        "0122", "0221", "0212", "0222", "1011", "2011", "1021", "1012", "1022", "2021", "2012", "2022", "1101", "2101", "1201", "2201",
        "1102", "2102", "1202", "2202", "1110", "2110", "1210", "2210", "1120", "2120", "1220", "2220", "1111", "2111", "1211", "2211",
        "1121", "1112", "1122", "2121", "1221", "2112", "1212", "2221", "2212", "2122", "1222", "2222", "", "", "", "",
        "3300", "0033", "0301", "0103", "0303", "3001", "1003", "3003", "0310", "0130", "0330", "3010", "1030", "3030", "0311", "0133",
        "0333", "3011", "1033", "3033", "3301", "1103", "3303", "3310", "1130", "3330", "3311", "1133", "3333", "", "", "",
        "", "", "", "", "1000", "0010", "0100", "0001", "2000", "0020", "0200", "0002", "1200", "0012", "2100", "0021",
    ]
    private static let boxes: [[Weight]] = arms.map { $0.compactMap { $0.wholeNumberValue.flatMap(Weight.init) } }
    private static let dashes: [UInt32: (count: Int, isHeavy: Bool, isVertical: Bool)] = [
        0x2504: (3, false, false), 0x2505: (3, true, false), 0x2506: (3, false, true), 0x2507: (3, true, true),
        0x2508: (4, false, false), 0x2509: (4, true, false), 0x250A: (4, false, true), 0x250B: (4, true, true),
        0x254C: (2, false, false), 0x254D: (2, true, false), 0x254E: (2, false, true), 0x254F: (2, true, true),
    ]
    private static let quadrants: [UInt8] = [0b0010, 0b0001, 0b1000, 0b1011, 0b1001, 0b1110, 0b1101, 0b0100, 0b0110, 0b0111]

    let context: CGContext
    let rect: CGRect
    let metrics: TerminalMetrics

    static func covers(_ scalar: UInt32) -> Bool {
        (0x2500...0x259F).contains(scalar) || (0x2800...0x28FF).contains(scalar)
    }

    func draw(_ scalar: UInt32, _ color: CGColor) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(color)
        context.setStrokeColor(color)
        switch scalar {
        case 0x2800...0x28FF: braille(scalar - 0x2800)
        case 0x2580...0x259F: block(scalar, color)
        case 0x256D...0x2570: arc(scalar)
        case 0x2571...0x2573: diagonal(scalar)
        default:
            if let dash = Self.dashes[scalar] {
                dashed(count: dash.count, isHeavy: dash.isHeavy, isVertical: dash.isVertical)
            } else {
                box(Self.boxes[Int(scalar - 0x2500)])
            }
        }
    }

    private var width: Int { metrics.pixels(rect.width) }
    private var height: Int { metrics.pixels(rect.height) }
    private var light: Int { metrics.pixels(metrics.stroke) }

    private func fill(_ left: Int, _ top: Int, _ right: Int, _ bottom: Int) {
        guard right > left, bottom > top else { return }
        let scale = metrics.scale
        context.fill(CGRect(
            x: rect.minX + CGFloat(left) / scale, y: rect.minY + CGFloat(top) / scale,
            width: CGFloat(right - left) / scale, height: CGFloat(bottom - top) / scale
        ))
    }

    private struct Track {
        var light: Range<Int>
        var heavy: Range<Int>
        var double: Range<Int>

        init(_ extent: Int, _ stroke: Int) {
            let start = (extent - stroke) / 2
            light = start..<start + stroke
            let wide = (extent - stroke * 2) / 2
            heavy = wide..<wide + stroke * 2
            double = start - stroke..<start + stroke * 2
        }

        func near(_ a: Weight, _ b: Weight, _ own: Weight, _ opposite: Weight) -> Int {
            if a == .heavy || b == .heavy { return heavy.lowerBound }
            if a != b || own == opposite { return a == .double || b == .double ? double.lowerBound : light.lowerBound }
            return a == .none ? light.lowerBound : light.upperBound
        }

        func far(_ a: Weight, _ b: Weight, _ own: Weight, _ opposite: Weight) -> Int {
            if a == .heavy || b == .heavy { return heavy.upperBound }
            if a != b || own == opposite { return a == .double || b == .double ? double.upperBound : light.upperBound }
            return a == .none ? light.upperBound : light.lowerBound
        }
    }

    private func box(_ weights: [Weight]) {
        guard weights.count == 4 else { return }
        let (left, right, up, down) = (weights[0], weights[1], weights[2], weights[3])
        let across = Track(height, light)
        let along = Track(width, light)
        let upEnd = across.far(left, right, up, down)
        let downStart = across.near(left, right, down, up)
        let leftEnd = along.far(up, down, left, right)
        let rightStart = along.near(up, down, right, left)

        switch up {
        case .none: break
        case .light: fill(along.light.lowerBound, 0, along.light.upperBound, upEnd)
        case .heavy: fill(along.heavy.lowerBound, 0, along.heavy.upperBound, upEnd)
        case .double:
            fill(along.double.lowerBound, 0, along.light.lowerBound, left == .double ? across.light.lowerBound : upEnd)
            fill(along.light.upperBound, 0, along.double.upperBound, right == .double ? across.light.lowerBound : upEnd)
        }
        switch down {
        case .none: break
        case .light: fill(along.light.lowerBound, downStart, along.light.upperBound, height)
        case .heavy: fill(along.heavy.lowerBound, downStart, along.heavy.upperBound, height)
        case .double:
            fill(along.double.lowerBound, left == .double ? across.light.upperBound : downStart, along.light.lowerBound, height)
            fill(along.light.upperBound, right == .double ? across.light.upperBound : downStart, along.double.upperBound, height)
        }
        switch left {
        case .none: break
        case .light: fill(0, across.light.lowerBound, leftEnd, across.light.upperBound)
        case .heavy: fill(0, across.heavy.lowerBound, leftEnd, across.heavy.upperBound)
        case .double:
            fill(0, across.double.lowerBound, up == .double ? along.light.lowerBound : leftEnd, across.light.lowerBound)
            fill(0, across.light.upperBound, down == .double ? along.light.lowerBound : leftEnd, across.double.upperBound)
        }
        switch right {
        case .none: break
        case .light: fill(rightStart, across.light.lowerBound, width, across.light.upperBound)
        case .heavy: fill(rightStart, across.heavy.lowerBound, width, across.heavy.upperBound)
        case .double:
            fill(up == .double ? along.light.upperBound : rightStart, across.double.lowerBound, width, across.light.lowerBound)
            fill(down == .double ? along.light.upperBound : rightStart, across.light.upperBound, width, across.double.upperBound)
        }
    }

    private func dashed(count: Int, isHeavy: Bool, isVertical: Bool) {
        let extent = isVertical ? height : width
        let track = Track(isVertical ? width : height, light)
        let band = isHeavy ? track.heavy : track.light
        let gap = max(1, extent / (count * 4))
        for index in 0..<count {
            let start = extent * index / count + gap / 2
            let end = extent * (index + 1) / count - (gap - gap / 2)
            if isVertical {
                fill(band.lowerBound, start, band.upperBound, end)
            } else {
                fill(start, band.lowerBound, end, band.upperBound)
            }
        }
    }

    private func arc(_ scalar: UInt32) {
        let scale = metrics.scale
        let center = CGPoint(
            x: rect.minX + (CGFloat((width - light) / 2) + CGFloat(light) / 2) / scale,
            y: rect.minY + (CGFloat((height - light) / 2) + CGFloat(light) / 2) / scale
        )
        let goesRight = scalar == 0x256D || scalar == 0x2570
        let goesDown = scalar == 0x256D || scalar == 0x256E
        let side = CGPoint(x: goesRight ? rect.maxX : rect.minX, y: center.y)
        let end = CGPoint(x: center.x, y: goesDown ? rect.maxY : rect.minY)
        let radius = min(abs(side.x - center.x), abs(end.y - center.y))
        context.setLineWidth(metrics.stroke)
        context.move(to: end)
        context.addArc(tangent1End: center, tangent2End: side, radius: radius)
        context.addLine(to: side)
        context.strokePath()
    }

    private func diagonal(_ scalar: UInt32) {
        context.clip(to: rect)
        context.setLineWidth(metrics.stroke)
        let slope = metrics.stroke / 2
        if scalar != 0x2572 {
            context.move(to: CGPoint(x: rect.maxX + slope, y: rect.minY - slope * 2))
            context.addLine(to: CGPoint(x: rect.minX - slope, y: rect.maxY + slope * 2))
        }
        if scalar != 0x2571 {
            context.move(to: CGPoint(x: rect.minX - slope, y: rect.minY - slope * 2))
            context.addLine(to: CGPoint(x: rect.maxX + slope, y: rect.maxY + slope * 2))
        }
        context.strokePath()
    }

    private func block(_ scalar: UInt32, _ color: CGColor) {
        func part(_ extent: Int, _ eighths: Int) -> Int { (extent * eighths + 4) / 8 }
        let step = Int(scalar) - 0x2580
        switch step {
        case 0: fill(0, 0, width, part(height, 4))
        case 1...8: fill(0, height - part(height, step), width, height)
        case 9...15: fill(0, 0, part(width, 16 - step), height)
        case 16: fill(part(width, 4), 0, width, height)
        case 17...19:
            if let shade = color.copy(alpha: color.alpha * CGFloat(step - 16) / 4) { context.setFillColor(shade) }
            fill(0, 0, width, height)
        case 20: fill(0, 0, width, part(height, 1))
        case 21: fill(width - part(width, 1), 0, width, height)
        default: quadrant(Self.quadrants[step - 22], middle: (part(width, 4), part(height, 4)))
        }
    }

    private func quadrant(_ mask: UInt8, middle: (x: Int, y: Int)) {
        if mask & 0b1000 != 0 { fill(0, 0, middle.x, middle.y) }
        if mask & 0b0100 != 0 { fill(middle.x, 0, width, middle.y) }
        if mask & 0b0010 != 0 { fill(0, middle.y, middle.x, height) }
        if mask & 0b0001 != 0 { fill(middle.x, middle.y, width, height) }
    }

    private func braille(_ dots: UInt32) {
        let places: [(column: Int, row: Int)] = [(0, 0), (0, 1), (0, 2), (1, 0), (1, 1), (1, 2), (0, 3), (1, 3)]
        let size = max(1, min(width / 4, height / 8))
        for (bit, place) in places.enumerated() where dots & (1 << bit) != 0 {
            let x = width * (place.column * 2 + 1) / 4 - size / 2
            let y = height * (place.row * 2 + 1) / 8 - size / 2
            fill(x, y, x + size, y + size)
        }
    }
}
