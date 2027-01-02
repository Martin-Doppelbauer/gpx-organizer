import CoreGraphics

enum TYPBitmapStrokePattern: Equatable {
    case none
    case solid
    case dashed([CGFloat], CGFloat)
}

enum TYPBitmapStroke {
    static func pattern(from bits: [Bool], foreground: Bool) -> TYPBitmapStrokePattern {
        let selected = bits.map { $0 == foreground }
        guard selected.contains(true) else { return .none }
        guard selected.contains(false),
              let start = selected.indices.first(where: { selected[$0] && !selected[($0 + selected.count - 1) % selected.count] }) else { return .solid }
        var lengths: [CGFloat] = []
        var value = true, run: CGFloat = 0
        for step in 0..<selected.count {
            let bit = selected[(start + step) % selected.count]
            if bit == value { run += 1 }
            else { lengths.append(run); run = 1; value = bit }
        }
        lengths.append(run)
        return .dashed(lengths, CGFloat((selected.count - start) % selected.count))
    }

    static func draw(_ path: CGPath, color: CGColor, width: CGFloat, pattern: TYPBitmapStrokePattern,
                     in context: CGContext) {
        guard pattern != .none else { return }
        context.saveGState()
        defer { context.restoreGState() }
        switch pattern {
        case .none: return
        case .solid: context.setLineDash(phase: 0, lengths: [])
        case .dashed(let lengths, let phase): context.setLineDash(phase: phase, lengths: lengths)
        }
        // Bitmap rows represent square pixels; round caps can consume short gaps.
        context.setLineCap(.butt)
        context.setStrokeColor(color)
        context.setLineWidth(width)
        context.addPath(path)
        context.strokePath()
    }
}
