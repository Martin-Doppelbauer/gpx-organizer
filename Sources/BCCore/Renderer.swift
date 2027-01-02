import Foundation
import CoreGraphics
import CoreText

public struct ViewState: Equatable {
    // an impossible value (infinite, not a number) is never taken over: the drawing would turn it into tile numbers and stop the program
    public var mx: Double { didSet { if !mx.isFinite { mx = oldValue } } }      // centre, Web-Mercator normalised 0..1
    public var my: Double { didSet { if !my.isFinite { my = oldValue } } }
    public var worldSize: Double { didSet { if !worldSize.isFinite || worldSize <= 0 { worldSize = oldValue } } }   // pixels covering the full world width
    public var width: Int
    public var height: Int
    /// The map is turned clockwise by this angle (radians) around the centre of the view; 0 = north up. The renderers always get an unrotated state.
    public var rotation: Double = 0
    public init(mx: Double, my: Double, worldSize: Double, width: Int, height: Int) {
        self.mx = mx; self.my = my; self.worldSize = worldSize; self.width = width; self.height = height
    }
    public func screen(mx x: Double, my y: Double) -> CGPoint {
        var dx = (x - mx) * worldSize, dy = (y - my) * worldSize
        if rotation != 0 { let c = cos(rotation), s = sin(rotation); (dx, dy) = (dx * c - dy * s, dx * s + dy * c) }
        return CGPoint(x: dx + Double(width) / 2, y: dy + Double(height) / 2)
    }
    public func world(_ p: CGPoint) -> (Double, Double) {
        var dx = Double(p.x) - Double(width) / 2, dy = Double(p.y) - Double(height) / 2
        if rotation != 0 { let c = cos(rotation), s = sin(rotation); (dx, dy) = (dx * c + dy * s, -dx * s + dy * c) }
        return (dx / worldSize + mx, dy / worldSize + my)
    }
    /// A step on the screen (pixels) as a step on the map (Mercator units): the inverse rotation, divided by the scale.
    public func worldDelta(dx: Double, dy: Double) -> (Double, Double) {
        if rotation == 0 { return (dx / worldSize, dy / worldSize) }
        let c = cos(rotation), s = sin(rotation)
        return ((dx * c + dy * s) / worldSize, (-dx * s + dy * c) / worldSize)
    }
    /// The smallest north-up rectangle of the map that holds a rectangle of the screen.
    public func worldBox(_ r: CGRect) -> (x0: Double, y0: Double, x1: Double, y1: Double) {
        let pts = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)].map { world($0) }
        return (pts.map { $0.0 }.min()!, pts.map { $0.1 }.min()!, pts.map { $0.0 }.max()!, pts.map { $0.1 }.max()!)
    }
    /// The visible area as a north-up rectangle of the map.
    public var worldBoxOfView: (x0: Double, y0: Double, x1: Double, y1: Double) { worldBox(CGRect(x: 0, y: 0, width: width, height: height)) }
    /// Width and height of the north-up bitmap that covers the (turned) view.
    public var coverSize: (width: Int, height: Int) {
        let c = abs(cos(rotation)), s = abs(sin(rotation))
        return (Int(ceil(Double(width) * c + Double(height) * s)), Int(ceil(Double(width) * s + Double(height) * c)))
    }
    public var unrotated: ViewState { var v = self; v.rotation = 0; return v }
    /// Visible area in Garmin map units.
    public var mapBounds: Bounds {
        let box = worldBoxOfView
        let (x0, y0, x1, y1) = (box.x0, box.y0, box.x1, box.y1)
        let toU = { (deg: Double) in Int(deg / degPerUnit) }
        return Bounds(north: toU(Merc.lat(y: y0)), east: toU(Merc.lon(x: x1)),
                      south: toU(Merc.lat(y: y1)), west: toU(Merc.lon(x: x0)))
    }
}

public enum MapRenderer {
    /// Renders `map` into a top-left-origin bitmap. Returns nil if cancelled.
    public static func render(map: GarminMap, view v: ViewState, scale: CGFloat = 1, showLabels: Bool = true,
                              cancelled: () -> Bool = { false }) -> CGImage? {
        let w = Int(CGFloat(v.width) * scale), h = Int(CGFloat(v.height) * scale)
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: scale, y: -scale)
        ctx.setFillColor(MapStyle.background)
        ctx.fill(CGRect(x: 0, y: 0, width: v.width, height: v.height))
        ctx.setLineCap(.round); ctx.setLineJoin(.round)

        let area = v.mapBounds
        let unitsPerPixel = unitsPerCircle / v.worldSize
        let tiles = map.tiles.filter { $0.bounds.intersects(area) }
        if tiles.count > 400 { return ctx.makeImage() }   // too far zoomed out

        struct Item { let order: Int; let f: Feature; let t: Tile }
        var polys: [Item] = [], lines: [Item] = [], points: [(Feature, Tile)] = []
        for t in tiles {
            if cancelled() { return nil }
            guard let li = t.levelIndex(unitsPerPixel: unitsPerPixel) else { continue }
            for si in t.subdivisions(level: li, in: area) {
                if cancelled() { return nil }
                for f in t.features(sub: si) {
                    switch f.kind {
                    case .polygon:
                        if let s = map.typ?.polygons[f.type] { polys.append(Item(order: 1000 + s.order, f: f, t: t)) }
                        else if let s = MapStyle.polygon(f.type) { polys.append(Item(order: s.1, f: f, t: t)) }
                    case .line:
                        if let s = map.typ?.lines[f.type] { lines.append(Item(order: -Int(max(s.width, s.borderWidth) * 10), f: f, t: t)) }
                        else if let s = MapStyle.line(f.type) { lines.append(Item(order: s.2 > 0 ? -Int(s.1 * 10) + 100 : 0, f: f, t: t)) }
                    case .point: points.append((f, t))
                    }
                }
            }
        }
        polys.sort { $0.order < $1.order }
        lines.sort { $0.order < $1.order }

        // Precompute pixel coordinates lazily per feature.
        func path(_ f: Feature, close: Bool, offset: CGFloat = 0) -> CGPath {
            let p = CGMutablePath()
            var points: [CGPoint] = []
            var i = 0
            while i + 1 < f.coords.count {
                let x = Merc.x(unit: Int(f.coords[i])), y = Merc.y(unit: Int(f.coords[i + 1]))
                points.append(v.screen(mx: x, my: y))
                i += 2
            }
            if offset != 0, points.count > 1 {
                for i in points.indices {
                    let a = points[i == 0 ? 0 : i - 1]
                    let b = points[i == points.count - 1 ? i : i + 1]
                    var dx = b.x - a.x, dy = b.y - a.y
                    var length = hypot(dx, dy)
                    if length == 0, i > 0 {
                        dx = points[i].x - points[i - 1].x
                        dy = points[i].y - points[i - 1].y
                        length = hypot(dx, dy)
                    }
                    if length > 0 {
                        points[i].x += -dy / length * offset
                        points[i].y += dx / length * offset
                    }
                }
            }
            for (index, pt) in points.enumerated() {
                if index == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            if close { p.closeSubpath() }
            return p
        }

        for it in polys {
            if cancelled() { return nil }
            guard let fill = map.typ?.polygons[it.f.type]?.fill ?? MapStyle.polygon(it.f.type)?.0 else { continue }
            ctx.setFillColor(fill)
            ctx.addPath(path(it.f, close: true)); ctx.fillPath()
        }
        let zoomBoost = max(0.6, min(2.2, CGFloat(log2(v.worldSize / 4096.0)) * 0.35 + 1))
        for it in lines {
            if cancelled() { return nil }
            if let t = map.typ?.lines[it.f.type] {
                if t.bitmap, let rows = t.bitmapRows, !rows.isEmpty {
                    // A Garmin line bitmap is 32 pixels long and one row per
                    // pixel of stroke width. Draw each scanline separately so
                    // the background is only painted where its bitmap bits are.
                    // When all scanlines are identical, one full-width stroke
                    // keeps their dash phase locked together around curves.
                    if rows.dropFirst().allSatisfy({ $0 == rows[0] }) {
                        let p = path(it.f, close: false)
                        let width = CGFloat(rows.count)
                        if let background = t.background {
                            TYPBitmapStroke.draw(p, color: background, width: width,
                                                 pattern: TYPBitmapStroke.pattern(from: rows[0], foreground: false), in: ctx)
                        }
                        TYPBitmapStroke.draw(p, color: t.color, width: width,
                                             pattern: TYPBitmapStroke.pattern(from: rows[0], foreground: true), in: ctx)
                        continue
                    }
                    for (row, bits) in rows.enumerated() {
                        let offset = CGFloat(row) - CGFloat(rows.count - 1) / 2
                        let p = path(it.f, close: false, offset: offset)
                        if let background = t.background {
                            TYPBitmapStroke.draw(p, color: background, width: 1,
                                                 pattern: TYPBitmapStroke.pattern(from: bits, foreground: false), in: ctx)
                        }
                        TYPBitmapStroke.draw(p, color: t.color, width: 1,
                                             pattern: TYPBitmapStroke.pattern(from: bits, foreground: true), in: ctx)
                    }
                    continue
                }
                let p = path(it.f, close: false)
                if let b = t.border, t.borderWidth > t.width {
                    ctx.setStrokeColor(b); ctx.setLineWidth(max(0.6, t.borderWidth * 0.5))
                    ctx.setLineDash(phase: 0, lengths: []); ctx.addPath(p); ctx.strokePath()
                }
                // Preserve pixel dimensions when a bitmap record has no usable rows.
                let width = t.bitmap ? max(1, t.width) : max(0.5, t.width * 0.5)
                if let background = t.background {
                    ctx.setStrokeColor(background); ctx.setLineWidth(width)
                    ctx.setLineDash(phase: 0, lengths: []); ctx.addPath(p); ctx.strokePath()
                }
                ctx.setStrokeColor(t.color); ctx.setLineWidth(width)
                ctx.setLineDash(phase: t.dashPhase, lengths: t.dash ?? (t.dashed ? [4, 3] : []))
                ctx.addPath(p); ctx.strokePath()
                continue
            }
            guard let s = MapStyle.line(it.f.type) else { continue }
            let p = path(it.f, close: false)
            // casing for roads
            if s.2 >= 44 {
                ctx.setStrokeColor(CGColor(gray: 0.55, alpha: 1)); ctx.setLineWidth(s.1 * zoomBoost + 1.2)
                ctx.setLineDash(phase: 0, lengths: []); ctx.addPath(p); ctx.strokePath()
            }
            ctx.setStrokeColor(s.0); ctx.setLineWidth(max(0.4, s.1 * zoomBoost))
            if s.3 { ctx.setLineDash(phase: 0, lengths: [4, 3]) } else { ctx.setLineDash(phase: 0, lengths: []) }
            ctx.addPath(p); ctx.strokePath()
        }
        ctx.setLineDash(phase: 0, lengths: [])
        for (f, _) in points {
            guard let s = MapStyle.point(f.type), f.coords.count >= 2 else { continue }
            let pt = v.screen(mx: Merc.x(unit: Int(f.coords[0])), my: Merc.y(unit: Int(f.coords[1])))
            ctx.setFillColor(s.0)
            ctx.fillEllipse(in: CGRect(x: pt.x - s.1, y: pt.y - s.1, width: s.1 * 2, height: s.1 * 2))
        }
        if showLabels { drawLabels(ctx, v, polys.map { ($0.f, $0.t) }, lines.map { ($0.f, $0.t) }, points, cancelled) }
        return ctx.makeImage()
    }
}
