import SwiftUI
import AppKit
import SceneKit
import BCCore
import Vision
import Metal
import simd

// 3D view of the map: the elevation model (Terrarium tiles, as used for the routing regions) becomes a mesh, the map or the aerial
// imagery is draped over it as a texture, the tracks lie on the ground as ribbons. The camera orbits a target point on the ground.

enum Terrain3DGeo {
    static let circumference = 40_075_016.686
    /// Metres per Web-Mercator unit at the latitude of `my` (the same in both directions).
    static func metersPerUnit(my: Double) -> Double { circumference * cos(Merc.lat(y: my) * .pi / 180) }
}

// MARK: elevation grid

/// The detailed patch around the camera target and the coarse grid around it.
struct TerrainModel {
    var outer: TerrainGrid?
    var inner: TerrainGrid?
    func height(mx: Double, my: Double) -> Double {
        if let g = inner, abs(mx - g.cmx) <= g.half, abs(my - g.cmy) <= g.half { return g.height(mx: mx, my: my) }
        return outer?.height(mx: mx, my: my) ?? 0
    }
}

struct TerrainGrid {
    let cmx: Double, cmy: Double, half: Double        // centre and half width (Mercator units)
    let n: Int
    let k: Double                                      // metres per Mercator unit
    let h: [Float]                                     // n × n heights in metres, row 0 is the northern edge

    /// Heights of a fine patch that sits inside `coarse`: at its edge they follow the coarse grid exactly (no cracks), inside the elevation model.
    func blended(into coarse: TerrainGrid, width cells: Int) -> TerrainGrid {
        var out = h
        let b = Float(max(1, cells))
        for j in 0..<n {
            for i in 0..<n {
                let e = Float(min(min(i, j), min(n - 1 - i, n - 1 - j)))
                if e >= b { continue }
                var t = e / b; t = t * t * (3 - 2 * t)
                let mx = cmx - half + 2 * half * Double(i) / Double(n - 1), my = cmy - half + 2 * half * Double(j) / Double(n - 1)
                let c = Float(coarse.height(mx: mx, my: my))
                out[j * n + i] = c + (h[j * n + i] - c) * t
            }
        }
        return TerrainGrid(cmx: cmx, cmy: cmy, half: half, n: n, k: k, h: out)
    }

    /// The water surface: heights below sea level become 0 (the sea floor would show terraces and stripes of shadow in the sun).
    func flooredAtSeaLevel() -> TerrainGrid {
        TerrainGrid(cmx: cmx, cmy: cmy, half: half, n: n, k: k, h: h.map { max(0, $0) })
    }

    func height(mx: Double, my: Double) -> Double {
        let f = Double(n - 1)
        let fx = min(max((mx - cmx + half) / (2 * half) * f, 0), f), fy = min(max((my - cmy + half) / (2 * half) * f, 0), f)
        let i = min(Int(fx), n - 2), j = min(Int(fy), n - 2)
        let tx = fx - Double(i), ty = fy - Double(j)
        let a = Double(h[j * n + i]), b = Double(h[j * n + i + 1]), c = Double(h[(j + 1) * n + i]), d = Double(h[(j + 1) * n + i + 1])
        return (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
    }
}

/// Elevation tiles (Terrarium PNG: height = R·256 + G + B/256 − 32768 metres), cached on disk and in memory.
final class TerrainTiles: @unchecked Sendable {
    static let shared = TerrainTiles()
    private final class Box { let v: [Float]; init(_ v: [Float]) { self.v = v } }
    private let mem = NSCache<NSString, Box>()
    private let session: URLSession

    init() {
        mem.totalCostLimit = 200_000_000
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15; cfg.timeoutIntervalForResource = 40; cfg.httpMaximumConnectionsPerHost = 6
        cfg.httpAdditionalHeaders = ["User-Agent": "GPXOrganizer (macOS GPX and map viewer)"]
        session = URLSession(configuration: cfg)
        // the elevation tiles used to live in ~/Library/Caches; they are part of the map cache now
        let old = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("GPX Organizer/Terrain", isDirectory: true)
        try? FileManager.default.removeItem(at: old)
    }

    static func decode(_ d: Data) -> [Float]? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              img.width == 256, img.height == 256 else { return nil }
        var px = [UInt8](repeating: 0, count: 256 * 256 * 4)
        let ok = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: 256, height: 256))
            return true
        }
        guard ok else { return nil }
        var out = [Float](repeating: 0, count: 256 * 256)
        for i in 0..<(256 * 256) { out[i] = Float(px[i * 4]) * 256 + Float(px[i * 4 + 1]) + Float(px[i * 4 + 2]) / 256 - 32768 }
        return out
    }

    func tile(_ z: Int, _ x: Int, _ y: Int) async -> [Float]? {
        let key = "\(z)/\(x)/\(y)" as NSString
        if let b = mem.object(forKey: key) { return b.v }
        let file = TileCache.shared.terrainFile(z, x, y)
        var vals: [Float]? = (try? Data(contentsOf: file)).flatMap { Self.decode($0) }
        if vals == nil {
            guard let url = URL(string: "https://s3.amazonaws.com/elevation-tiles-prod/terrarium/\(z)/\(x)/\(y).png") else { return nil }
            for attempt in 0..<3 where vals == nil {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 600_000_000) }
                if let (d, resp) = try? await session.data(from: url), (resp as? HTTPURLResponse)?.statusCode == 200, let v = Self.decode(d) {
                    vals = v
                    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if (try? d.write(to: file)) != nil { TileCache.shared.terrainStored(d.count, file: file) }
                }
            }
        }
        if let v = vals { mem.setObject(Box(v), forKey: key, cost: v.count * 4) }
        return vals
    }

    /// Heights on an n × n grid around a centre. The tile zoom is the finest that is useful for the grid spacing and needs few tiles.
    func grid(cmx: Double, cmy: Double, half: Double, n: Int, k kGiven: Double? = nil, maxWide: Int = 8) async -> TerrainGrid? {
        let k = kGiven ?? Terrain3DGeo.metersPerUnit(my: cmy)
        let cell = 2 * half * k / Double(n - 1)
        let mpp0 = 156_543.03392 * cos(Merc.lat(y: cmy) * .pi / 180)
        var z = min(14, max(4, Int(ceil(log2(mpp0 / cell)))))
        func range(_ z: Int) -> (x0: Int, x1: Int, y0: Int, y1: Int) {
            let t = Double(1 << z), lim = (1 << z) - 1
            return (max(0, Int(floor((cmx - half) * t))), min(lim, Int(floor((cmx + half) * t))),
                    max(0, Int(floor((cmy - half) * t))), min(lim, Int(floor((cmy + half) * t))))
        }
        while z > 4 { let r = range(z); if r.x1 - r.x0 < maxWide && r.y1 - r.y0 < maxWide { break }; z -= 1 }
        let r = range(z)
        let tw = r.x1 - r.x0 + 1, th = r.y1 - r.y0 + 1
        guard tw > 0, th > 0 else { return nil }
        var tiles: [Int: [Float]] = [:]
        await withTaskGroup(of: (Int, [Float]?).self) { group in
            for ty in r.y0...r.y1 {
                for tx in r.x0...r.x1 {
                    let idx = (ty - r.y0) * tw + (tx - r.x0)
                    group.addTask { (idx, await self.tile(z, tx, ty)) }
                }
            }
            for await (i, v) in group { if let v { tiles[i] = v } }
        }
        guard tiles.count * 2 > tw * th else { return nil }
        let W = tw * 256, H = th * 256
        var mos = [Float](repeating: 0, count: W * H)
        for (i, v) in tiles {
            let ox = (i % tw) * 256, oy = (i / tw) * 256
            for yy in 0..<256 { for xx in 0..<256 { mos[(oy + yy) * W + ox + xx] = v[yy * 256 + xx] } }
        }
        let t = Double(1 << z) * 256
        var h = [Float](repeating: 0, count: n * n)
        for j in 0..<n {
            let my = cmy - half + 2 * half * Double(j) / Double(n - 1)
            let fy = my * t - Double(r.y0 * 256) - 0.5
            let y0 = min(max(Int(floor(fy)), 0), H - 1), y1 = min(y0 + 1, H - 1)
            let ty = Float(min(max(fy - Double(y0), 0), 1))
            for i in 0..<n {
                let mx = cmx - half + 2 * half * Double(i) / Double(n - 1)
                let fx = mx * t - Double(r.x0 * 256) - 0.5
                let x0 = min(max(Int(floor(fx)), 0), W - 1), x1 = min(x0 + 1, W - 1)
                let tx = Float(min(max(fx - Double(x0), 0), 1))
                let a = mos[y0 * W + x0], b = mos[y0 * W + x1], c = mos[y1 * W + x0], d = mos[y1 * W + x1]
                h[j * n + i] = (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
            }
        }
        return TerrainGrid(cmx: cmx, cmy: cmy, half: half, n: n, k: k, h: h)
    }
}

// MARK: mesh

enum TerrainMesh {
    struct Data3 { var pos: Data; var nor: Data; var uv: Data; var idx: Data; var tris: Int; var count: Int }

    /// `origin` is the point of the scene that lies at (0, 0): the centre of the coarse grid (the fine patch is placed relative to it).
    static func build(_ g: TerrainGrid, origin: (mx: Double, my: Double), hole: (i0: Int, i1: Int, j0: Int, j1: Int)? = nil, flatSea: Bool = false) -> Data3 {
        let n = g.n
        var pos = [Float](repeating: 0, count: n * n * 3), nor = [Float](repeating: 0, count: n * n * 3), uv = [Float](repeating: 0, count: n * n * 2)
        let side = 2 * g.half * g.k, cell = Float(side / Double(n - 1))
        for j in 0..<n {
            for i in 0..<n {
                let o = j * n + i
                let mx = g.cmx - g.half + 2 * g.half * Double(i) / Double(n - 1), my = g.cmy - g.half + 2 * g.half * Double(j) / Double(n - 1)
                pos[o * 3] = Float((mx - origin.mx) * g.k)
                pos[o * 3 + 1] = g.h[o]
                pos[o * 3 + 2] = Float((my - origin.my) * g.k)
                let il = max(i - 1, 0), ir = min(i + 1, n - 1), ju = max(j - 1, 0), jd = min(j + 1, n - 1)
                let dx = -(g.h[j * n + ir] - g.h[j * n + il]) / (cell * Float(ir - il))
                let dz = -(g.h[jd * n + i] - g.h[ju * n + i]) / (cell * Float(jd - ju))
                let len = (dx * dx + 1 + dz * dz).squareRoot()
                if flatSea && g.h[o] <= 0.5 { nor[o * 3] = 0; nor[o * 3 + 1] = 1; nor[o * 3 + 2] = 0 }      // water: smooth (the sea floor would show terraces in the sun)
                else { nor[o * 3] = dx / len; nor[o * 3 + 1] = 1 / len; nor[o * 3 + 2] = dz / len }
                uv[o * 2] = Float(i) / Float(n - 1); uv[o * 2 + 1] = Float(j) / Float(n - 1)
            }
        }
        func data<T>(_ a: [T]) -> Data { a.withUnsafeBytes { Data($0) } }
        let (idx, tris) = indices(n: n, hole: hole)
        return Data3(pos: data(pos), nor: data(nor), uv: data(uv), idx: idx, tris: tris, count: n * n)
    }

    /// Triangles of an n × n grid; quads inside `hole` (vertex indices) are left out: the fine patch lies there.
    static func indices(n: Int, hole: (i0: Int, i1: Int, j0: Int, j1: Int)?) -> (Data, Int) {
        var idx = [UInt32](); idx.reserveCapacity((n - 1) * (n - 1) * 6)
        for j in 0..<(n - 1) {
            for i in 0..<(n - 1) {
                if let h = hole, i >= h.i0, i < h.i1, j >= h.j0, j < h.j1 { continue }
                let a = UInt32(j * n + i), b = a + 1, c = a + UInt32(n), d = c + 1
                idx.append(contentsOf: [a, c, b, b, c, d])
            }
        }
        return (idx.withUnsafeBytes { Data($0) }, idx.count / 3)
    }

    static func geometry(_ m: Data3) -> SCNGeometry {
        let v = SCNGeometrySource(data: m.pos, semantic: .vertex, vectorCount: m.count, usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let n = SCNGeometrySource(data: m.nor, semantic: .normal, vectorCount: m.count, usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let t = SCNGeometrySource(data: m.uv, semantic: .texcoord, vectorCount: m.count, usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8)
        let e = SCNGeometryElement(data: m.idx, primitiveType: .triangles, primitiveCount: m.tris, bytesPerIndex: 4)
        return SCNGeometry(sources: [v, n, t], elements: [e])
    }
}

// MARK: texture (map or aerial imagery for the area)

struct TerrainTextureSpec {
    var tile: TileSource?
    var imagery: TileSource?
    var alpha: Double
    var map: GarminMap?
    var enhance = false                     // quality "Very high" of the film: enlarge and improve every aerial tile
    var key: String { "\(tile?.id ?? "-")|\(map?.id ?? "-")|\(imagery?.id ?? "-")|\(Int(alpha * 100))|\(enhance ? "e" : "-")" }
}

/// A picture that is already there (the texture shown so far): it stays below the new picture, so that parts whose tiles are not
/// at hand any more keep their good picture, instead of jumping to a coarse one.
struct TextureBase { let image: CGImage; let cmx: Double, cmy: Double, half: Double }

enum TerrainTexture {
    static let size = 4096

    /// The picture gets soft (transparent) edges: a patch laid over the terrain then blends into what is below.
    static func fadeEdges(_ img: CGImage, fraction: Double) -> CGImage? {
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue), let raw = ctx.data else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = raw.assumingMemoryBound(to: UInt8.self), bpr = ctx.bytesPerRow
        let fw = Double(max(1, Int(Double(min(w, h)) * fraction)))
        func ramp(_ i: Int, _ n: Int) -> Double { let t = min(1, Double(min(i, n - 1 - i)) / fw); return t * t * (3 - 2 * t) }
        let cols = (0..<w).map { ramp($0, w) }
        for y in 0..<h {
            let ry = ramp(y, h), row = p + y * bpr
            for x in 0..<w {
                let f = ry * cols[x]
                if f < 0.999 { let o = row + x * 4; o[0] = UInt8(Double(o[0]) * f); o[1] = UInt8(Double(o[1]) * f); o[2] = UInt8(Double(o[2]) * f); o[3] = UInt8(Double(o[3]) * f) }
            }
        }
        return ctx.makeImage()
    }

    /// Draws the area into a bitmap (north at the top). `missing` counts the tiles that were not yet loaded (they are requested;
    /// `onTile` is called when one arrives, then the picture can be drawn again).
    /// The tile zoom and the tile range that cover the area (the same for drawing and for loading ahead).
    static func zoomAndRange(_ ts: TileSource, size: Int, cmx: Double, cmy: Double, half: Double, maxTiles: Int? = nil, boost: Int = 0) -> (z: Int, xa: Int, xb: Int, ya: Int, yb: Int)? {
        var z = max(0, min(ts.maxZoom, Int((log2(Double(size << boost) / (2 * half * 256))).rounded())))
        func count(_ z: Int) -> Int { let n = Double(1 << z); return (Int(2 * half * n) + 2) * (Int(2 * half * n) + 2) }
        let cap = maxTiles ?? (size > 3000 ? 480 : 170)
        while z > 0, count(z) > cap { z -= 1 }
        let n = 1 << z, nd = Double(n)
        let xa = max(0, Int(floor((cmx - half) * nd))), xb = min(n - 1, Int(floor((cmx + half) * nd)))
        let ya = max(0, Int(floor((cmy - half) * nd))), yb = min(n - 1, Int(floor((cmy + half) * nd)))
        guard xb >= xa, yb >= ya else { return nil }
        return (z, xa, xb, ya, yb)
    }

    static func compose(cmx: Double, cmy: Double, half: Double, size: Int, spec: TerrainTextureSpec, base: [TextureBase] = [], maxTiles: Int? = nil, onTile: @escaping () -> Void,
                        cancelled: @escaping () -> Bool) -> (image: CGImage?, missing: Int) {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return (nil, 0) }
        ctx.setFillColor(CGColor(red: 0.84, green: 0.86, blue: 0.82, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let ppu = Double(size) / (2 * half)                 // pixels per Mercator unit
        let x0m = cmx - half, y0m = cmy - half
        let cache = TileCache.shared
        var missing = 0
        for b in base {                                       // the picture shown so far (coarse first), below everything else
            let w = 2 * b.half * ppu
            let px = (b.cmx - b.half - x0m) * ppu, py = (b.cmy - b.half - y0m) * ppu
            if px > Double(size) || py > Double(size) || px + w < 0 || py + w < 0 { continue }
            ctx.interpolationQuality = .high
            ctx.draw(b.image, in: CGRect(x: px, y: Double(size) - py - w, width: w, height: w))
        }
        /// Resolution (pixels per Mercator unit) of the best picture below at that place.
        func baseResolution(_ mx: Double, _ my: Double) -> Double {
            var best = 0.0
            for b in base where abs(mx - b.cmx) <= b.half && abs(my - b.cmy) <= b.half { best = max(best, Double(b.image.width) / (2 * b.half)) }
            return best
        }

        func drawTiles(_ ts: TileSource, enhance: Bool = false) {
            guard let (z, xa, xb, ya, yb) = zoomAndRange(ts, size: size, cmx: cmx, cmy: cmy, half: half, maxTiles: maxTiles, boost: enhance ? 1 : 0) else { return }
            let n = 1 << z, nd = Double(n)
            let w = ppu / nd
            for ty in ya...yb {
                for tx in xa...xb {
                    if cancelled() { return }
                    let px = (Double(tx) / nd - x0m) * ppu, py = (Double(ty) / nd - y0m) * ppu
                    let rect = CGRect(x: px - 0.3, y: Double(size) - py - w - 0.3, width: w + 0.6, height: w + 0.6)
                    if let img = cache.cached(ts, z, tx, ty) { ctx.draw(enhance ? TileEnhancer.enhance(img, key: "\(ts.id)/\(z)/\(tx)/\(ty)") : img, in: rect); continue }
                    missing += 1
                    cache.fetch(ts, z, tx, ty) { DispatchQueue.main.async { onTile() } }
                    let below = base.isEmpty ? 0 : baseResolution((Double(tx) + 0.5) / nd, (Double(ty) + 0.5) / nd)
                    for dz in 1...4 where z - dz >= 0 {          // a coarser tile that is already loaded, scaled up
                        let qx = tx >> dz, qy = ty >> dz
                        if let img = cache.cached(ts, z - dz, qx, qy) {
                            if below >= 256 * Double(1 << (z - dz)) * 0.95 { break }      // the picture below is at least as good: keep it
                            let f = Double(1 << dz)
                            let pr = CGRect(x: rect.minX - Double(tx - (qx << dz)) * w, y: rect.minY - Double((qy << dz) + (1 << dz) - 1 - ty) * w, width: w * f, height: w * f)
                            ctx.saveGState(); ctx.clip(to: rect); ctx.draw(img, in: pr); ctx.restoreGState()
                            break
                        }
                    }
                }
            }
            if enhance, !cancelled(), let d = ctx.data {
                TileEnhancer.harmonize(d.assumingMemoryBound(to: UInt8.self), bytesPerRow: ctx.bytesPerRow, size: size,
                                       x0: (Double(xa) / nd - x0m) * ppu, y0: (Double(ya) / nd - y0m) * ppu, tile: w, cols: xb - xa + 1, rows: yb - ya + 1)
            }
        }

        let covered = spec.imagery != nil && spec.alpha >= 0.99
        if !covered {
            if let ts = spec.tile { drawTiles(ts) }
            else if let map = spec.map {
                let v = ViewState(mx: cmx, my: cmy, worldSize: ppu, width: size, height: size)
                if let img = MapRenderer.render(map: map, view: v, scale: 1, cancelled: cancelled) { ctx.draw(img, in: CGRect(x: 0, y: 0, width: size, height: size)) }
            }
        }
        if let im = spec.imagery {
            if spec.enhance && spec.alpha >= 0.99 { drawTiles(im, enhance: true) }
            else {
                ctx.saveGState(); ctx.setAlpha(CGFloat(spec.alpha)); ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                drawTiles(im)
                ctx.endTransparencyLayer(); ctx.restoreGState()
            }
        }
        return (ctx.makeImage(), missing)
    }
}

// MARK: tracks on the ground

/// Where the tracks are drawn: the area (centre = origin of the scene), the heights, and the width of a ribbon in metres.
struct TrackFrame {
    let cmx: Double, cmy: Double, half: Double, k: Double
    let model: TerrainModel
    let width: Double
    let exaggeration: Double
    func height(mx: Double, my: Double) -> Double { model.height(mx: mx, my: my) }
}

struct TrackInput { var file: GPXFile; var color: CGColor; var selected: Bool; var width: Double = 1; var boost: Double = 1.7 }  // width: the set track width relative to the default

enum TrackRibbons {
    private struct Mesh {
        var pos: [Float] = [], col: [Float] = [], idx: [UInt32] = []
        var full: Bool { pos.count > 3 * 900_000 }
    }

    static func nodes(_ list: [TrackInput], grid g: TrackFrame) -> [SCNNode] {
        let w0 = g.width                                       // ribbon width in metres
        var casing = Mesh(), normal = Mesh(), selCasing = Mesh(), selNormal = Mesh()
        let step = g.width * 0.8 / g.k
        let x0 = g.cmx - g.half, x1 = g.cmx + g.half, y0 = g.cmy - g.half, y1 = g.cmy + g.half

        func add(_ seg: [Double], rgba: [Float], width: Double, lift: Double, into m: inout Mesh) {
            var run: [(x: Double, z: Double, y: Double)] = []
            func flush() {
                defer { run.removeAll(keepingCapacity: true) }
                guard run.count >= 2 else { return }
                let base = UInt32(m.pos.count / 3)
                for i in 0..<run.count {
                    let a = run[max(i - 1, 0)], b = run[min(i + 1, run.count - 1)]
                    var dx = b.x - a.x, dz = b.z - a.z
                    let len = hypot(dx, dz)
                    if len < 1e-9 { dx = 1; dz = 0 } else { dx /= len; dz /= len }
                    let px = -dz * width / 2, pz = dx * width / 2
                    let p = run[i]
                    m.pos += [Float(p.x + px), Float(p.y), Float(p.z + pz), Float(p.x - px), Float(p.y), Float(p.z - pz)]
                    m.col += rgba; m.col += rgba
                }
                for i in 0..<(run.count - 1) {
                    let a = base + UInt32(i * 2), c = a + 2
                    m.idx += [a, a + 1, c, a + 1, c + 1, c]
                }
            }
            var i = 0
            while i + 1 < seg.count {
                let mx = seg[i], my = seg[i + 1]
                i += 2
                if mx < x0 || mx > x1 || my < y0 || my > y1 { flush(); continue }
                run.append(((mx - g.cmx) * g.k, (my - g.cmy) * g.k, g.height(mx: mx, my: my) + lift / g.exaggeration))
            }
            flush()
        }

        for t in list where !t.file.isWaypointFile {
            let f = t.file
            guard f.maxX >= x0, f.minX <= x1, f.maxY >= y0, f.minY <= y1 else { continue }
            let w = w0 * t.width * (t.selected ? t.boost : 1.0)
            let c = t.color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [1, 0, 0, 1]
            let rgba: [Float] = [Float(c[0]), Float(c.count > 2 ? c[1] : c[0]), Float(c.count > 2 ? c[2] : c[0]), 1]
            for seg in f.lodSegments(step: step) {
                if t.selected {
                    if selNormal.full { break }
                    add(seg, rgba: [0.05, 0.05, 0.05, 1], width: w * 1.6, lift: w * 0.5, into: &selCasing)
                    add(seg, rgba: rgba, width: w, lift: w * 0.65, into: &selNormal)
                } else {
                    if normal.full { break }
                    add(seg, rgba: [0.05, 0.05, 0.05, 1], width: w * 1.5, lift: w * 0.5, into: &casing)
                    add(seg, rgba: rgba, width: w, lift: w * 0.65, into: &normal)
                }
            }
        }
        func node(_ m: Mesh) -> SCNNode? {
            guard m.idx.count >= 3 else { return nil }
            func data<T>(_ a: [T]) -> Data { a.withUnsafeBytes { Data($0) } }
            let n = m.pos.count / 3
            let v = SCNGeometrySource(data: data(m.pos), semantic: .vertex, vectorCount: n, usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            let c = SCNGeometrySource(data: data(m.col), semantic: .color, vectorCount: n, usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
            let e = SCNGeometryElement(data: data(m.idx), primitiveType: .triangles, primitiveCount: m.idx.count / 3, bytesPerIndex: 4)
            let geo = SCNGeometry(sources: [v, c], elements: [e])
            let mat = SCNMaterial()
            mat.lightingModel = .constant; mat.diffuse.contents = NSColor.white; mat.isDoubleSided = true
            geo.materials = [mat]
            return SCNNode(geometry: geo)
        }
        let sc = node(selCasing), sn = node(selNormal)
        sc?.name = "filmTrack"; sn?.name = "filmTrack"
        return [node(casing), node(normal), sc, sn].compactMap { $0 }
    }
}

// MARK: camera state (shared with the navigation tool)

@MainActor
final class Scene3DController: ObservableObject {
    @Published var azimuth = 0.0                    // degrees, the direction the camera looks to (0 = north)
    @Published var tilt = 50.0                      // degrees from straight down (0) to nearly horizontal (80)
    @Published var distance = 6000.0                // metres from the target point
    @Published var exaggeration: Double = {
        let v = UserDefaults.standard.double(forKey: "terrain3DExaggeration"); return v >= 1 ? v : 1.5
    }() { didSet { UserDefaults.standard.set(exaggeration, forKey: "terrain3DExaggeration"); onCamera?() } }
    @Published var loading = false
    @Published var failed = false
    var mx = Merc.x(lon: 9), my = Merc.y(lat: 49)   // target point (Mercator)
    var onCamera: (() -> Void)?
    var introPending = false
    private var home: (mx: Double, my: Double, distance: Double) = (0, 0, 6000)
    private var animTimer: Timer?

    static let minDistance = 350.0, maxDistance = 250_000.0

    /// Called when the 3D view is switched on: looks at the middle of the 2D map, from a height that shows about the same area.
    func prepare(from v: ViewState) {
        mx = v.mx; my = v.my
        let k = Terrain3DGeo.metersPerUnit(my: v.my)
        let w = Double(v.width) / v.worldSize * k, h = Double(v.height) / v.worldSize * k
        distance = min(Self.maxDistance, max(Self.minDistance * 3, max(w, h * 1.3) * 0.85))
        azimuth = 0; tilt = 0; introPending = true
        home = (mx, my, distance)
    }

    /// The 2D view was moved programmatically (track opened, fit to all, search): the 3D view flies to the same place.
    func flyTo(_ v: ViewState) {
        let k = Terrain3DGeo.metersPerUnit(my: v.my)
        let w = Double(v.width) / v.worldSize * k, h = Double(v.height) / v.worldSize * k
        let d = min(Self.maxDistance, max(Self.minDistance * 3, max(w, h * 1.3) * 0.85))
        home = (v.mx, v.my, d)
        let intro = introPending; introPending = false
        animate(az: nil, tilt: intro ? 50 : nil, distance: d, mx: v.mx, my: v.my, duration: 1.0)
    }

    /// The 2D map takes over the place that was looked at.
    func syncBack(into v: inout ViewState) {
        guard mx.isFinite, my.isFinite else { return }
        let k = Terrain3DGeo.metersPerUnit(my: my)
        v.mx = mx; v.my = my
        v.worldSize = max(1024, min(256.0 * 16384, Double(v.width) * k / max(1, distance * 1.2)))
    }

    func apply() { onCamera?() }
    func zoom(_ factor: Double) { stopAnimation(); distance = min(Self.maxDistance, max(Self.minDistance, distance * factor)); apply() }
    func setTilt(_ t: Double) { stopAnimation(); tilt = min(80, max(0, t)); apply() }
    func setAzimuth(_ a: Double) { stopAnimation(); azimuth = a.truncatingRemainder(dividingBy: 360); if azimuth < 0 { azimuth += 360 }; apply() }
    /// Moves the target; `forward` and `right` in metres relative to the viewing direction.
    func pan(forward: Double, right: Double) {
        stopAnimation()
        let k = Terrain3DGeo.metersPerUnit(my: my), a = azimuth * .pi / 180
        mx += (sin(a) * forward + cos(a) * right) / k
        my += (-cos(a) * forward + sin(a) * right) / k
        my = min(max(my, 0.001), 0.999)
        apply()
    }
    /// Motion of a SpaceMouse (see `SpaceMouse.onMotion`): push = move, lift/press = zoom, twist = turn, tilt = tilt.
    func spaceMouse(x: Double, y: Double, z: Double, rx: Double, ry: Double, rz: Double, dt: Double) {
        guard x != 0 || y != 0 || z != 0 || rx != 0 || rz != 0 else { return }
        stopAnimation()
        let k = Terrain3DGeo.metersPerUnit(my: my), a = azimuth * .pi / 180
        let fwd = -y * distance * 0.9 * dt, right = x * distance * 0.9 * dt        // y: cap pushed forward (-) / pulled back (+)
        mx += (sin(a) * fwd + cos(a) * right) / k
        my = min(max(my - (cos(a) * fwd - sin(a) * right) / k, 0.001), 0.999)
        distance = min(Self.maxDistance, max(Self.minDistance, distance * exp(-z * 1.3 * dt)))   // z: cap lifted (-) / pressed down (+)
        azimuth = (azimuth + rz * 80 * dt + 360).truncatingRemainder(dividingBy: 360)            // rz: twist
        tilt = min(80, max(0, tilt + rx * 45 * dt))                                              // rx: tilt forward / back
        apply()
    }

    func resetNorth() { animate(az: 0, tilt: nil, distance: nil, mx: nil, my: nil) }
    func resetView() { animate(az: 0, tilt: 50, distance: home.distance, mx: home.mx, my: home.my, duration: 0.9) }
    func stopAnimation() { animTimer?.invalidate(); animTimer = nil }

    func animate(az: Double?, tilt t: Double?, distance d: Double?, mx x: Double?, my y: Double?, duration: Double = 0.6) {
        stopAnimation()
        let a0 = azimuth, t0 = tilt, d0 = distance, x0 = mx, y0 = my
        var da = 0.0
        if let az { da = (az - a0).truncatingRemainder(dividingBy: 360); if da > 180 { da -= 360 }; if da < -180 { da += 360 } }
        let start = Date()
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let p = min(1, Date().timeIntervalSince(start) / duration)
                let e = p < 0.5 ? 2 * p * p : 1 - pow(-2 * p + 2, 2) / 2
                if az != nil { self.azimuth = (a0 + da * e + 360).truncatingRemainder(dividingBy: 360) }
                if let t { self.tilt = t0 + (t - t0) * e }
                if let d { self.distance = exp(log(d0) + (log(d) - log(d0)) * e) }
                if let x { self.mx = x0 + (x - x0) * e }
                if let y { self.my = y0 + (y - y0) * e }
                self.apply()
                if p >= 1 { timer.invalidate(); if self.animTimer === timer { self.animTimer = nil } }
            }
        }
    }
}

// MARK: the SceneKit view

final class Scene3DView: SCNView {
    /// One resolution level of the terrain: the coarse grid around the camera and a fine patch around the target.
    private final class Level {
        var grid: TerrainGrid?
        var node: SCNNode?
        var gen = 0                 // changes with every new build, and when the level is dropped
        var texGen = 0
        var texKey = ""
        var tex: CGImage?
        var busy = false
        var hole: (i0: Int, i1: Int, j0: Int, j1: Int)?      // fine patch: vertex range in the coarse grid
        var timer: Timer?
    }

    var ctl: Scene3DController!
    private let world = SCNNode()                   // scaled in height (exaggeration)
    private let camNode = SCNNode()
    private var trackNodes: [SCNNode] = []
    private let outer = Level(), inner = Level()
    private var spec = TerrainTextureSpec(tile: nil, imagery: nil, alpha: 1, map: nil)
    private var tracksIn: [TrackInput] = []
    private var tracksKey = ""
    private var tracksDistance = 0.0
    private var tracksExag = 1.5
    private var tracksTimer: Timer?
    private var arrived = 0
    // markers, waypoints and photo stamps
    private let overlayRoot = SCNNode()
    private let renderInfo = RenderInfo()
    private var markersIn: [MarkerInput] = []
    private var markersKey = ""
    private var photosIn: [PhotoItem] = []
    private var photosKey = ""
    private var stampItems: [String: [PhotoItem]] = [:]
    private var overlayTimer: Timer?
    private var exportBillboards: [SCNNode] = []
    private var exportMarkerScale = 1.0
    private var overlayDistance = 0.0
    var onPhotos: (([PhotoItem], Bool) -> Void)?
    var onPick: ((String) -> Void)?
    var onOpenProfile: ((String) -> Void)?
    var onEscape: (() -> Void)?
    var nameMaps: [GarminMap] = []
    private var markerByName: [String: MarkerInput] = [:]
    private let tip = TipView(frame: .zero)
    private var hoverToken = 0
    private var hoverTimer: Timer?
    private var nameTimer: Timer?
    private var lastMove = CGPoint(x: -1, y: -1)
    private var panning = false
    private let cursorNode = SCNNode()
    private var cursorTarget: (Double, Double)?
    private var downPoint = CGPoint.zero
    private var dragged = false
    private static let fov = 45.0
    private var outerGridN = 385, outerTexSize = 2048
    private var exportStatic: (cmx: Double, cmy: Double, half: Double)?     // final film: one big terrain for the whole film, never rebuilt
    private var exportRect: (cmx: Double, cmy: Double, halfM: Double)?       // the fine terrain of the whole film (a level of its own, never rebuilt)
    private var decals: [Decal] = []
    private final class Decal {
        var node: SCNNode?
        var cmx = 0.0, cmy = 0.0
        var busy = false
        var gen = 0
        let halfM: Double, texSize: Int, order: Int
        init(halfM: Double, texSize: Int, order: Int) { self.halfM = halfM; self.texSize = texSize; self.order = order }
    }
    private var tileCap: Int? { exportMode && exportFinal ? 2500 : nil }
    private static let maxInnerN = 513
    private var innerTex = 4096                         // in the film: according to the size of the picture
    private static let sky = NSColor(calibratedRed: 0.70, green: 0.82, blue: 0.94, alpha: 1)

    private var ambNode: SCNNode?, sunNode: SCNNode?
    private var skyRenderer: VideoSkyRenderer?
    private var skyKey = ""
    private var lastCamDist = 1000.0
    private var smoothGround: Double?
    private var smoothTime = CACurrentMediaTime()
    private var smoothTimer: Timer?

    private var model: TerrainModel { TerrainModel(outer: outer.grid, inner: inner.grid) }

    func setUp(_ c: Scene3DController) {
        ctl = c
        let scene = SCNScene()
        scene.rootNode.addChildNode(world)
        world.addChildNode(overlayRoot)
        addSubview(tip)
        let cam = SCNCamera(); cam.fieldOfView = Self.fov
        camNode.camera = cam
        scene.rootNode.addChildNode(camNode)
        let amb = SCNNode(); amb.light = SCNLight(); amb.light!.type = .ambient; amb.light!.intensity = 520
        scene.rootNode.addChildNode(amb)
        let sun = SCNNode(); sun.light = SCNLight(); sun.light!.type = .directional; sun.light!.intensity = 680
        sun.eulerAngles = SCNVector3(-0.85, 0.7, 0)      // from the north-west, above
        scene.rootNode.addChildNode(sun)
        ambNode = amb; sunNode = sun
        scene.background.contents = Self.sky
        scene.fogColor = Self.sky
        self.scene = scene
        self.pointOfView = camNode
        allowsCameraControl = false
        antialiasingMode = .multisampling4X
        preferredFramesPerSecond = 60
        c.onCamera = { [weak self] in self?.cameraChanged() }
    }

    func shutDown() {}

    override func layout() { super.layout(); renderInfo.viewHeight = Double(bounds.height) }

    /// Pictures that face the camera and keep their size on the screen (1 unit of the node = 1 point).
    private lazy var facing: SCNTransformConstraint = {
        let info = renderInfo, cam = camNode, tanHalf = tan(Self.fov * .pi / 360)
        return SCNTransformConstraint(inWorldSpace: true) { _, t in
            let ct = cam.presentation.worldTransform
            let dx = Double(t.m41 - ct.m41), dy = Double(t.m42 - ct.m42), dz = Double(t.m43 - ct.m43)
            let u = CGFloat((dx * dx + dy * dy + dz * dz).squareRoot() * 2 * tanHalf / max(1, info.viewHeight))
            var m = ct
            m.m41 = t.m41; m.m42 = t.m42; m.m43 = t.m43
            m.m11 *= u; m.m12 *= u; m.m13 *= u; m.m21 *= u; m.m22 *= u; m.m23 *= u; m.m31 *= u; m.m32 *= u; m.m33 *= u
            return m
        }
    }()

    private func billboard(_ img: CGImage, width: Double, height: Double, at p: SCNVector3, name: String?, alwaysVisible: Bool = false) -> SCNNode {
        let parent = SCNNode(); parent.position = p
        let plane = SCNPlane(width: CGFloat(width), height: CGFloat(height))
        let mat = SCNMaterial()
        mat.lightingModel = .constant; mat.diffuse.contents = img; mat.isDoubleSided = true
        mat.writesToDepthBuffer = false; mat.diffuse.mipFilter = .linear
        if alwaysVisible { mat.readsFromDepthBuffer = false }                 // markers are not hidden by the track ribbons
        plane.materials = [mat]
        let child = SCNNode(geometry: plane)
        child.position = SCNVector3(0, CGFloat(height * 0.6), 0)               // the lower edge sits on the ground
        child.renderingOrder = 20
        child.castsShadow = false
        child.name = name
        parent.addChildNode(child)
        if exportMode { exportBillboards.append(parent) } else { parent.constraints = [facing] }       // a film: placed by hand for every picture
        return parent
    }

    func markersChanged(_ list: [MarkerInput], key: String) {
        markersIn = list
        if key != markersKey { markersKey = key; scheduleOverlay(0.05) }
    }

    func photosChanged(_ list: [PhotoItem], key: String) {
        photosIn = list
        if key != photosKey { photosKey = key; scheduleOverlay(0.05) }
    }

    private func scheduleOverlay(_ delay: Double) {
        overlayTimer?.invalidate()
        overlayTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in self?.updateOverlay() }
    }

    private func updateOverlay() {
        overlayTimer?.invalidate(); overlayTimer = nil
        for n in overlayRoot.childNodes { n.removeFromParentNode() }
        stampItems = [:]; markerByName = [:]; exportBillboards = []
        guard let g = outer.grid else { return }
        overlayDistance = ctl.distance
        let m = model, k = g.k
        let x0 = g.cmx - g.half, x1 = g.cmx + g.half, y0 = g.cmy - g.half, y1 = g.cmy + g.half
        func pos(_ mx: Double, _ my: Double) -> SCNVector3 {
            SCNVector3(CGFloat((mx - g.cmx) * k), CGFloat(m.height(mx: mx, my: my)), CGFloat((my - g.cmy) * k))
        }
        // markers (the selected files first)
        var n = 0
        for mk in markersIn.sorted(by: { $0.selected && !$1.selected }) where mk.mx >= x0 && mk.mx <= x1 && mk.my >= y0 && mk.my <= y1 {
            guard n < 900, let img = OverlayImages.marker(symbol: mk.symbol, rgb: mk.rgb, highlighted: mk.selected) else { continue }
            n += 1
            let px = 24 * Double(MarkerSize.factor) * mk.size * exportMarkerScale
            let mname = "marker:\(n)"
            markerByName[mname] = mk
            let node = billboard(img, width: px, height: px, at: pos(mk.mx, mk.my), name: mname, alwaysVisible: true)
            if !mk.name.isEmpty, mk.selected || mk.size > 1.3, let (limg, lsz) = OverlayImages.label(mk.name) {
                let lp = SCNPlane(width: CGFloat(lsz.width * exportMarkerScale), height: CGFloat(lsz.height * exportMarkerScale))
                let mat = SCNMaterial(); mat.lightingModel = .constant; mat.diffuse.contents = limg; mat.isDoubleSided = true; mat.writesToDepthBuffer = false; mat.readsFromDepthBuffer = false
                lp.materials = [mat]
                let ln = SCNNode(geometry: lp)
                ln.position = SCNVector3(CGFloat(px / 2 + lsz.width * exportMarkerScale / 2 + 3), CGFloat(px * 0.6), 0); ln.renderingOrder = 21
                node.addChildNode(ln)
            }
            overlayRoot.addChildNode(node)
        }
        // photo stamps: the photos of one grid cell (as wide as a stamp) share a stamp
        placeCursor()
        guard !photosIn.isEmpty else { return }
        let cell = max(25, ctl.distance * 0.06)
        struct Acc { var items: [PhotoItem] = []; var sx = 0.0, sy = 0.0; var newest = 0 }
        var cells: [Int64: Acc] = [:]
        for it in photosIn where it.x >= x0 && it.x <= x1 && it.y >= y0 && it.y <= y1 {
            let key = Int64(floor((it.x - g.cmx) * k / cell)) &* 1_000_003 &+ Int64(floor((it.y - g.cmy) * k / cell))
            var a = cells[key] ?? Acc()
            if a.items.isEmpty || it.date > a.items[a.newest].date { a.newest = a.items.count }
            a.items.append(it); a.sx += it.x; a.sy += it.y
            cells[key] = a
        }
        let near = cells.sorted { l, r in
            let dl = hypot(l.value.sx / Double(l.value.items.count) - ctl.mx, l.value.sy / Double(l.value.items.count) - ctl.my)
            let dr = hypot(r.value.sx / Double(r.value.items.count) - ctl.mx, r.value.sy / Double(r.value.items.count) - ctl.my)
            return dl < dr
        }.prefix(250)
        for (key, a) in near {
            let it = a.items[a.newest]
            if PhotoThumbs.shared.cached(it) == nil { PhotoThumbs.shared.load(it) { [weak self] _ in self?.scheduleOverlay(0.7) } }
            guard let img = OverlayImages.stamp(it, count: a.items.count) else { continue }
            let name = "stamp:\(key)"
            stampItems[name] = a.items
            overlayRoot.addChildNode(billboard(img, width: 72, height: 70, at: pos(a.sx / Double(a.items.count), a.sy / Double(a.items.count)), name: name))
        }
    }

    // MARK: position cursor of the elevation profile

    func cursorChanged(_ c: (Double, Double)?) {
        cursorTarget = c
        placeCursor()
    }

    private func placeCursor() {
        guard let g = outer.grid, let c = cursorTarget else { cursorNode.removeFromParentNode(); return }
        if cursorNode.geometry == nil {
            let size = 40
            if let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) {
                ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: 2, y: 2, width: 36, height: 36))
                ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: 8, y: 8, width: 24, height: 24))
                if let img = ctx.makeImage() {
                    let plane = SCNPlane(width: 16, height: 16)
                    let mat = SCNMaterial(); mat.lightingModel = .constant; mat.diffuse.contents = img; mat.isDoubleSided = true
                    mat.writesToDepthBuffer = false; mat.readsFromDepthBuffer = false
                    plane.materials = [mat]
                    cursorNode.geometry = plane
                    cursorNode.renderingOrder = 30
                    cursorNode.constraints = [facing]
                }
            }
        }
        cursorNode.position = SCNVector3(CGFloat((c.0 - g.cmx) * g.k), CGFloat(model.height(mx: c.0, my: c.1) + 4), CGFloat((c.1 - g.cmy) * g.k))
        if cursorNode.parent == nil { world.addChildNode(cursorNode) }
    }

    // MARK: pointer: hand, tooltips, picking

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: panning ? .closedHand : .openHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas where a.owner === self { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func setPanning(_ on: Bool) {
        guard panning != on else { return }
        panning = on
        window?.invalidateCursorRects(for: self)
        (on ? NSCursor.closedHand : NSCursor.openHand).set()
    }

    private func hideHover() {
        hoverToken += 1
        nameTimer?.invalidate(); nameTimer = nil
        hoverTimer?.invalidate(); hoverTimer = nil
        tip.hide()
    }

    /// The place on the terrain under a point of the view: Mercator position and metres per screen point there.
    private func ground(at p: CGPoint) -> (mx: Double, my: Double, mpp: Double)? {
        guard let g = outer.grid else { return nil }
        let hits = hitTest(p, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue])
        guard let hit = hits.first(where: { $0.node.name == "terrain" }) else { return nil }
        let w = hit.worldCoordinates
        let c = camNode.presentation.worldPosition
        let dist = (pow(Double(w.x - c.x), 2) + pow(Double(w.y - c.y), 2) + pow(Double(w.z - c.z), 2)).squareRoot()
        return (g.cmx + Double(w.x) / g.k, g.cmy + Double(w.z) / g.k, dist * 2 * tan(Self.fov * .pi / 360) / max(1, Double(bounds.height)))
    }

    private func markerName(at p: CGPoint) -> MarkerInput? {
        let hits = hitTest(p, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .rootNode: overlayRoot])
        for h in hits { if let n = h.node.name, n.hasPrefix("marker:"), let m = markerByName[n] { return m } }
        return nil
    }

    private func segDistance(_ px: Double, _ py: Double, _ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> Double {
        let dx = bx - ax, dy = by - ay, l2 = dx * dx + dy * dy
        let t = l2 > 0 ? min(1, max(0, ((px - ax) * dx + (py - ay) * dy) / l2)) : 0
        return hypot(px - (ax + t * dx), py - (ay + t * dy))
    }

    /// Tracks within `tolPoints` screen points of a place on the ground (nearest first is not needed: sorted by name like the 2D map).
    private func tracksNear(_ gp: (mx: Double, my: Double, mpp: Double), tolPoints: Double) -> [GPXFile] {
        guard let g = outer.grid else { return [] }
        let tol = tolPoints * gp.mpp / g.k                                  // Mercator units
        let step = tol * 0.5
        var hits: [GPXFile] = []
        for t in tracksIn {
            let f = t.file
            guard f.maxX >= gp.mx - tol, f.minX <= gp.mx + tol, f.maxY >= gp.my - tol, f.minY <= gp.my + tol else { continue }
            var best = Double.infinity
            if f.isWaypointFile {
                for w in f.waypoints { best = min(best, hypot(w.x - gp.mx, w.y - gp.my)) }
                if best <= tol * 1.5 { hits.append(f) }
                continue
            }
            for seg in f.lodSegments(step: step) {
                var i = 0
                var prev: (Double, Double)?
                while i + 1 < seg.count {
                    let q = (seg[i], seg[i + 1]); i += 2
                    if let a = prev, max(a.0, q.0) >= gp.mx - tol, min(a.0, q.0) <= gp.mx + tol, max(a.1, q.1) >= gp.my - tol, min(a.1, q.1) <= gp.my + tol {
                        best = min(best, segDistance(gp.mx, gp.my, a.0, a.1, q.0, q.1))
                    }
                    prev = q
                }
            }
            if best <= tol { hits.append(f) }
        }
        hits.sort { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        return hits
    }

    private func trackLines(_ hits: [GPXFile]) -> [String] {
        var lines = hits.prefix(12).map { f -> String in
            let name = f.url.deletingPathExtension().lastPathComponent
            if f.isWaypointFile { return L("%@ — waypoint", "\(name)") + (f.waypoints.first.map { $0.sym.isEmpty ? "" : " (\($0.sym))" } ?? "") }
            return L("%@ — ", "\(name)") + String(format: "%.1f km", f.distance / 1000) + (f.ascent > 0 ? String(format: ", ↑ %.0f m", f.ascent) : "")
        }
        if hits.count > 12 { lines.append(L("… and %@ more", "\(hits.count - 12)")) }
        if hits.count > 1 { lines.insert(L("%@ Tracks", "\(hits.count)"), at: 0) }
        return lines
    }

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if hypot(p.x - lastMove.x, p.y - lastMove.y) < 1.5 { return }
        lastMove = p
        hideHover()
        guard outer.grid != nil else { return }
        let token = hoverToken
        // names and road numbers from the installed Garmin maps: almost at once
        if UserDefaults.standard.object(forKey: "hoverPlaceNames") as? Bool ?? true, !nameMaps.isEmpty || !LocalRouting.shared.isEmpty {
            nameTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
                guard let self, token == self.hoverToken, self.markerName(at: p) == nil, let gp = self.ground(at: p),
                      self.tracksNear(gp, tolPoints: 6).isEmpty else { return }
                let lat = Merc.lat(y: gp.my), lon = Merc.lon(x: gp.mx)
                let ws = Terrain3DGeo.circumference * cos(lat * .pi / 180) / max(0.01, gp.mpp)
                let maps = self.nameMaps
                DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                    let text = MapNames.lookup(maps: maps, lat: lat, lon: lon, worldSize: ws)?.title ?? LocalRouting.shared.nameAt(lat: lat, lon: lon, worldSize: ws)
                    guard let text else { return }
                    DispatchQueue.main.async {
                        guard let self, token == self.hoverToken else { return }
                        self.tip.show([String(text.prefix(240))], boldFirst: true, at: p, in: self.bounds)
                    }
                }
            }
        }
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self, token == self.hoverToken else { return }
            if let mk = self.markerName(at: p) {                                     // marker: heading and description
                var lines = [mk.name.isEmpty ? L("(no heading)") : mk.name]
                for para in mk.desc.components(separatedBy: "\n") {
                    var rest = Substring(para)
                    while rest.count > 60 {
                        let cut = rest.prefix(60).lastIndex(of: " ") ?? rest.index(rest.startIndex, offsetBy: 60)
                        lines.append(String(rest[..<cut])); rest = rest[cut...].drop { $0 == " " }
                    }
                    if !rest.isEmpty { lines.append(String(rest)) }
                }
                if !mk.file.isEmpty { lines.append(L("File: %@", mk.file)) }
                self.tip.show(lines, boldFirst: true, at: p, in: self.bounds)
                return
            }
            guard let gp = self.ground(at: p) else { return }
            let hits = self.tracksNear(gp, tolPoints: 6)
            if !hits.isEmpty { self.tip.show(self.trackLines(hits), boldFirst: hits.count > 1, at: p, in: self.bounds); return }
            if self.tip.isHidden { self.showPlaceName(gp, at: p) }                  // nothing in the Garmin maps: read the name from the picture
        }
    }

    override func mouseExited(with event: NSEvent) { hideHover() }

    /// The name written on the map at the pointer, read from the picture of the map with the system's text recognition (on this computer,
    /// nothing is sent anywhere).
    private func showPlaceName(_ gp: (mx: Double, my: Double, mpp: Double), at p: CGPoint) {
        guard UserDefaults.standard.object(forKey: "hoverPlaceNames") as? Bool ?? true else { return }
        let token = hoverToken
        var lvl = outer
        if let g = inner.grid, abs(gp.mx - g.cmx) <= g.half, abs(gp.my - g.cmy) <= g.half { lvl = inner }
        guard let g = lvl.grid, let tex = lvl.tex else { return }
        let size = Double(tex.width)
        let px = (gp.mx - (g.cmx - g.half)) / (2 * g.half) * size, py = (gp.my - (g.cmy - g.half)) / (2 * g.half) * size
        let perTexel = 2 * g.half * g.k / size
        let reach = max(6, 9 * gp.mpp / perTexel)                              // how far from the writing the pointer may be (picture pixels)
        let rect = CGRect(x: px - 240, y: py - 100, width: 480, height: 200).intersection(CGRect(x: 0, y: 0, width: size, height: size))
        guard rect.width > 30, rect.height > 20, let img = tex.cropping(to: rect) else { return }
        let target = CGPoint(x: px - Double(rect.minX), y: py - Double(rect.minY))
        Task.detached(priority: .userInitiated) { [weak self] in
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: img).perform([req])
            var best: (String, CGFloat)?
            for o in req.results ?? [] {
                guard let c = o.topCandidates(1).first, c.confidence >= 0.4 else { continue }
                let text = c.string.trimmingCharacters(in: .whitespaces)
                guard text.filter({ $0.isLetter }).count >= 2 else { continue }
                let bb = o.boundingBox
                let r = CGRect(x: bb.minX * CGFloat(img.width), y: (1 - bb.maxY) * CGFloat(img.height), width: bb.width * CGFloat(img.width), height: bb.height * CGFloat(img.height))
                let dx = max(r.minX - target.x, 0, target.x - r.maxX), dy = max(r.minY - target.y, 0, target.y - r.maxY)
                let d = hypot(dx, dy)
                if d <= reach, best == nil || d < best!.1 { best = (text, d) }
            }
            guard let name = best?.0 else { return }
            await MainActor.run {
                guard let self, token == self.hoverToken else { return }
                self.tip.show([name], boldFirst: true, at: p, in: self.bounds)
            }
        }
    }

    private func stampName(at p: CGPoint) -> String? {
        guard !stampItems.isEmpty else { return nil }
        let hits = hitTest(p, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .rootNode: overlayRoot])
        return hits.compactMap { $0.node.name }.first { $0.hasPrefix("stamp:") }
    }

    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }

    private func updateLoading() { ctl.loading = outer.busy || inner.busy }

    // MARK: data

    func sourcesChanged(_ s: TerrainTextureSpec) {
        spec = s
        for lvl in [outer, inner] where lvl.grid != nil && lvl.texKey != s.key { updateTexture(lvl) }
    }

    func tracksChanged(_ list: [TrackInput]) {
        let key = list.map { "\($0.file.id)\($0.selected ? "*" : "")\($0.width)" }.joined(separator: "|") + "#\(list.count)"
        tracksIn = list
        if key != tracksKey { tracksKey = key; updateTracks() }
    }

    private func cameraChanged() {
        applyCamera()
        scheduleRebuildIfNeeded()
        if abs(ctl.exaggeration - tracksExag) > 0.01, tracksTimer == nil { updateTracks() }
        // the ribbons keep about the same width on the screen: new ones when the distance changed much
        if tracksDistance > 0, ctl.distance / tracksDistance > 1.35 || ctl.distance / tracksDistance < 0.7, tracksTimer == nil {
            tracksTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in self?.tracksTimer = nil; self?.updateTracks(); self?.updateOverlay() }
        }
    }

    // sizes in metres that suit the camera distance
    private var wantOuterMeters: Double { min(800_000, max(1_500, ctl.distance * 3.2)) }
    private var wantInnerMeters: Double { max(300, ctl.distance * 1.15) }

    private func scheduleRebuildIfNeeded() {
        if exportStatic != nil {                            // the big terrain is built once; only the fine patch follows the camera
            if outer.grid == nil { if outer.timer == nil && !outer.busy { schedule(outer, delay: 0) { [weak self] in self?.rebuildOuter() } } }
            else { scheduleInnerIfNeeded(); updateDecals() }
            return
        }
        let k = Terrain3DGeo.metersPerUnit(my: ctl.my)
        if let g = outer.grid {
            let want = wantOuterMeters / k
            let outside = abs(ctl.mx - g.cmx) > 0.3 * g.half || abs(ctl.my - g.cmy) > 0.3 * g.half
            if outside || want * 1.05 > g.half || want < g.half * 0.4 { schedule(outer, delay: exportMode ? 0 : 0.35) { [weak self] in self?.rebuildOuter() }; return }
        } else {
            if outer.timer == nil { schedule(outer, delay: 0) { [weak self] in self?.rebuildOuter() } }
            return
        }
        scheduleInnerIfNeeded()
    }

    private func schedule(_ lvl: Level, delay: Double, _ block: @escaping () -> Void) {
        lvl.timer?.invalidate()
        lvl.timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in block() }
    }

    private func scheduleInnerIfNeeded() {
        guard let og = outer.grid else { return }
        if exportStatic != nil {                            // the fine terrain of the film: built once
            if inner.grid == nil, !inner.busy, inner.timer == nil { schedule(inner, delay: 0) { [weak self] in self?.rebuildInner() } }
            return
        }
        let want = wantInnerMeters
        if og.half * og.k / want < 2.2 {                         // the coarse grid is enough (far away)
            if inner.grid != nil || inner.node != nil { dropInner() }
            return
        }
        if let g = inner.grid {
            let halfM = g.half * g.k
            let outside = abs(ctl.mx - g.cmx) > 0.3 * g.half || abs(ctl.my - g.cmy) > 0.3 * g.half
            if !(outside || want * 1.05 > halfM || want < halfM * 0.4) { return }
        } else if inner.busy { return }
        schedule(inner, delay: exportMode ? 0 : 0.3) { [weak self] in self?.rebuildInner() }
    }

    /// Coarse grid: heights, mesh and picture for a large area around the target.
    private func rebuildOuter() {
        outer.timer = nil
        outer.gen += 1
        let gen = outer.gen
        let k = Terrain3DGeo.metersPerUnit(my: ctl.my)
        let half = exportStatic?.half ?? wantOuterMeters / k * 1.25
        let cmx = exportStatic?.cmx ?? ctl.mx, cmy = exportStatic?.cmy ?? ctl.my
        let outerN = outerGridN, outerTex = outerTexSize, cap = tileCap
        let wide = exportStatic != nil ? 20 : 8
        let flat = exportStatic != nil
        let sp = spec
        let hadGrid = outer.grid != nil
        let bases = textureBases(includeInner: true)
        let em = exportMode && !exportFinal                  // preview film: map tiles that do not arrive are not waited for long
        outer.busy = true; updateLoading()
        Task.detached { [weak self] in
            guard let g = await TerrainTiles.shared.grid(cmx: cmx, cmy: cmy, half: half, n: outerN, maxWide: wide).map({ flat ? $0.flooredAtSeaLevel() : $0 }) else {
                await MainActor.run {
                    guard let self, self.outer.gen == gen else { return }
                    self.outer.busy = false; self.updateLoading(); self.ctl.failed = true
                    self.schedule(self.outer, delay: 4) { [weak self] in self?.rebuildOuter() }
                }
                return
            }
            let mesh = TerrainMesh.build(g, origin: (g.cmx, g.cmy), flatSea: flat)
            var tex = TerrainTexture.compose(cmx: cmx, cmy: cmy, half: half, size: outerTex, spec: sp, base: bases, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 },
                                             cancelled: { [weak self] in (self?.outer.gen ?? gen) != gen })
            // a new grid replaces a working one: wait a little for the map tiles, so that no blurry picture is shown meanwhile
            var waited = 0
            while hadGrid, tex.missing > 0, waited < (em ? 4 : 14) {
                try? await Task.sleep(nanoseconds: 450_000_000); waited += 1
                if await MainActor.run(body: { self?.outer.gen != gen }) { return }
                tex = TerrainTexture.compose(cmx: cmx, cmy: cmy, half: half, size: outerTex, spec: sp, base: bases, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 },
                                             cancelled: { [weak self] in (self?.outer.gen ?? gen) != gen })
            }
            await MainActor.run {
                guard let self, self.outer.gen == gen else { return }
                self.installOuter(g, mesh, tex.image, spec: sp)
                if tex.missing > 0 { self.refineTexture(self.outer, gen, tries: 0) } else { self.outer.busy = false; self.updateLoading() }
            }
        }
    }

    private func material(_ tex: CGImage?) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .lambert
        mat.diffuse.contents = tex
        mat.diffuse.wrapS = .clamp; mat.diffuse.wrapT = .clamp
        mat.diffuse.mipFilter = .linear; mat.diffuse.minificationFilter = .linear; mat.diffuse.magnificationFilter = .linear
        mat.diffuse.maxAnisotropy = 8
        mat.isDoubleSided = true
        return mat
    }

    private func installOuter(_ g: TerrainGrid, _ mesh: TerrainMesh.Data3, _ tex: CGImage?, spec sp: TerrainTextureSpec) {
        let node = SCNNode(geometry: TerrainMesh.geometry(mesh))
        node.geometry?.materials = [material(tex)]
        node.name = "terrain"
        outer.tex = tex
        outer.node?.removeFromParentNode()
        world.addChildNode(node)
        outer.node = node; outer.grid = g; outer.texKey = sp.key
        dropInner()                                    // the fine patch was cut out of the old grid
        ctl.failed = false
        updateTracks()
        updateOverlay()
        applyCamera()
        scheduleInnerIfNeeded()
        if ctl.introPending { ctl.introPending = false; ctl.animate(az: nil, tilt: 50, distance: nil, mx: nil, my: nil, duration: 1.1) }
    }

    /// Fine patch: a square of whole cells of the coarse grid around the target, with finer heights and a sharper picture.
    private func rebuildInner() {
        inner.timer = nil
        guard let og = outer.grid else { return }
        inner.gen += 1
        let gen = inner.gen, outerGen = outer.gen
        let stat = exportStatic != nil ? exportRect : nil
        let want = stat?.halfM ?? wantInnerMeters * 1.25
        let cx = stat?.cmx ?? ctl.mx, cy = stat?.cmy ?? ctl.my
        let cellO = 2 * og.half * og.k / Double(og.n - 1)                       // metres per cell of the coarse grid
        let cells = min(og.n - 1, max(8, Int((2 * want / cellO).rounded())))
        let ci = (cx - (og.cmx - og.half)) / (2 * og.half) * Double(og.n - 1)
        let cj = (cy - (og.cmy - og.half)) / (2 * og.half) * Double(og.n - 1)
        let i0 = min(max(Int((ci - Double(cells) / 2).rounded()), 0), og.n - 1 - cells), j0 = min(max(Int((cj - Double(cells) / 2).rounded()), 0), og.n - 1 - cells)
        let hole = (i0: i0, i1: i0 + cells, j0: j0, j1: j0 + cells)
        let step = (2 * og.half) / Double(og.n - 1)
        let mx0 = og.cmx - og.half + step * Double(i0), my0 = og.cmy - og.half + step * Double(j0)
        let half = step * Double(cells) / 2
        let cmx = mx0 + half, cmy = my0 + half
        let wantSpacing = stat != nil ? max(12, 2 * want / 2200) : max(1.5, 2 * want / 420)      // metres between fine vertices
        let sub = min(exportStatic != nil ? 24 : 6, max(1, Int((cellO / wantSpacing).rounded())))
        let n = min(stat != nil ? 3073 : Self.maxInnerN, cells * sub + 1)
        let wide = stat != nil ? 20 : 8
        let flat = stat != nil
        let sub2 = max(1, (n - 1) / cells)
        let nFinal = cells * sub2 + 1
        let sp = spec
        let em = exportMode && !exportFinal
        let fin = exportMode && exportFinal
        let innerTex = self.innerTex, cap = tileCap
        let bases = textureBases(includeInner: true)
        inner.busy = true; updateLoading()
        Task.detached { [weak self] in
            guard let g0 = await TerrainTiles.shared.grid(cmx: cmx, cmy: cmy, half: half, n: nFinal, k: og.k, maxWide: wide) else {
                await MainActor.run { guard let self, self.inner.gen == gen else { return }; self.inner.busy = false; self.updateLoading() }
                return
            }
            let g = (flat ? g0.flooredAtSeaLevel() : g0).blended(into: og, width: max(2 * sub2, 6))
            let mesh = TerrainMesh.build(g, origin: (og.cmx, og.cmy), flatSea: flat)
            var tex = TerrainTexture.compose(cmx: cmx, cmy: cmy, half: half, size: innerTex, spec: sp, base: bases, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 },
                                             cancelled: { [weak self] in (self?.inner.gen ?? gen) != gen })
            var waited = 0                                   // the coarse grid stays visible until the fine picture is ready
            var idle = 0, lastSeen = -1                      // final film: as long as tiles keep arriving, wait
            while tex.missing > 0, waited < (em ? 6 : (fin ? 6000 : 24)), idle < (fin ? 40 : 100_000) {
                try? await Task.sleep(nanoseconds: 450_000_000); waited += 1
                if await MainActor.run(body: { self?.inner.gen != gen }) { return }
                let seen = await MainActor.run(body: { self?.arrived ?? 0 })
                if seen != lastSeen { lastSeen = seen; idle = 0 } else { idle += 1 }
                tex = TerrainTexture.compose(cmx: cmx, cmy: cmy, half: half, size: innerTex, spec: sp, base: bases, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 },
                                             cancelled: { [weak self] in (self?.inner.gen ?? gen) != gen })
            }
            await MainActor.run {
                guard let self, self.inner.gen == gen, self.outer.gen == outerGen else { return }
                self.installInner(g, mesh, tex.image, hole: hole, spec: sp)
                if tex.missing > 0 { self.refineTexture(self.inner, gen, tries: 0) } else { self.inner.busy = false; self.updateLoading() }
            }
        }
    }

    /// Patches of a sharper picture that follow the camera and lie over the fine terrain of the film (same triangles, soft edges): the shape of the
    /// terrain never changes, only the picture gets finer, and where a patch is replaced nothing jumps.
    private func updateDecals() {
        guard inner.grid != nil else { return }
        for d in decals where !d.busy {
            let k = Terrain3DGeo.metersPerUnit(my: ctl.my)
            if d.node == nil || hypot(ctl.mx - d.cmx, ctl.my - d.cmy) * k > 0.2 * d.halfM { rebuildDecal(d) }
        }
    }

    private func rebuildDecal(_ d: Decal) {
        guard let g = inner.grid, let og = outer.grid else { return }
        d.gen += 1
        let gen = d.gen
        let step = 2 * g.half / Double(g.n - 1)
        let cells = max(8, min(g.n - 1, Int((2 * d.halfM / g.k / step).rounded())))
        let ci = (ctl.mx - (g.cmx - g.half)) / step, cj = (ctl.my - (g.cmy - g.half)) / step
        let i0 = min(max(Int((ci - Double(cells) / 2).rounded()), 0), g.n - 1 - cells), j0 = min(max(Int((cj - Double(cells) / 2).rounded()), 0), g.n - 1 - cells)
        let nn = cells + 1
        var h = [Float](repeating: 0, count: nn * nn)
        for j in 0..<nn { for i in 0..<nn { h[j * nn + i] = g.h[(j0 + j) * g.n + i0 + i] } }
        let half = step * Double(cells) / 2
        let sub = TerrainGrid(cmx: g.cmx - g.half + step * (Double(i0) + Double(cells) / 2), cmy: g.cmy - g.half + step * (Double(j0) + Double(cells) / 2),
                              half: half, n: nn, k: g.k, h: h)
        let mesh = TerrainMesh.build(sub, origin: (og.cmx, og.cmy), flatSea: true)
        d.busy = true; updateLoading()
        let sp = spec, cap = tileCap, size = d.texSize
        let fin = exportMode && exportFinal
        Task.detached { [weak self] in
            var tex = TerrainTexture.compose(cmx: sub.cmx, cmy: sub.cmy, half: sub.half, size: size, spec: sp, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 }, cancelled: { false })
            var waited = 0, idle = 0, lastSeen = -1
            while tex.missing > 0, waited < (fin ? 6000 : 6), idle < (fin ? 40 : 100_000) {
                try? await Task.sleep(nanoseconds: 450_000_000); waited += 1
                let seen = await MainActor.run(body: { self?.arrived ?? 0 })
                if seen != lastSeen { lastSeen = seen; idle = 0 } else { idle += 1 }
                tex = TerrainTexture.compose(cmx: sub.cmx, cmy: sub.cmy, half: sub.half, size: size, spec: sp, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 }, cancelled: { false })
            }
            let img = tex.image.flatMap { TerrainTexture.fadeEdges($0, fraction: 0.12) }
            await MainActor.run {
                guard let self, d.gen == gen else { return }
                let node = SCNNode(geometry: TerrainMesh.geometry(mesh))
                let mat = SCNMaterial()
                mat.lightingModel = .lambert; mat.diffuse.contents = img
                mat.diffuse.wrapS = .clamp; mat.diffuse.wrapT = .clamp
                mat.diffuse.mipFilter = .linear; mat.diffuse.minificationFilter = .linear; mat.diffuse.magnificationFilter = .linear
                mat.diffuse.maxAnisotropy = 8
                mat.isDoubleSided = true; mat.writesToDepthBuffer = false
                node.geometry?.materials = [mat]
                node.position = SCNVector3(0, CGFloat(max(0.15, d.halfM * 0.00015)), 0)      // a little above the terrain (same triangles), but below the track ribbons
                node.renderingOrder = 5 + d.order
                node.name = "terrain"
                node.castsShadow = false
                d.node?.removeFromParentNode()
                self.world.addChildNode(node)
                d.node = node; d.cmx = sub.cmx; d.cmy = sub.cmy
                d.busy = false; self.updateLoading()
            }
        }
    }

    private func installInner(_ g: TerrainGrid, _ mesh: TerrainMesh.Data3, _ tex: CGImage?, hole: (i0: Int, i1: Int, j0: Int, j1: Int), spec sp: TerrainTextureSpec) {
        let node = SCNNode(geometry: TerrainMesh.geometry(mesh))
        node.geometry?.materials = [material(tex)]
        node.name = "terrain"
        inner.tex = tex
        inner.node?.removeFromParentNode()
        world.addChildNode(node)
        inner.node = node; inner.grid = g; inner.texKey = sp.key; inner.hole = hole
        setOuterHole(hole)
        updateTracks()
        updateOverlay()
        applyCamera()
    }

    /// The coarse mesh gets a hole where the fine patch lies (or none).
    private func setOuterHole(_ hole: (i0: Int, i1: Int, j0: Int, j1: Int)?) {
        guard let g = outer.grid, let node = outer.node, let geo = node.geometry else { return }
        let (idx, tris) = TerrainMesh.indices(n: g.n, hole: hole)
        let e = SCNGeometryElement(data: idx, primitiveType: .triangles, primitiveCount: tris, bytesPerIndex: 4)
        let newGeo = SCNGeometry(sources: geo.sources, elements: [e])
        newGeo.materials = geo.materials
        node.geometry = newGeo
    }

    /// The pictures shown so far (coarse first) that are still valid for the current map: the base of a new picture.
    private func textureBases(includeInner: Bool) -> [TextureBase] {
        let key = spec.key
        var out: [TextureBase] = []
        if let g = outer.grid, let t = outer.tex, outer.texKey == key { out.append(TextureBase(image: t, cmx: g.cmx, cmy: g.cmy, half: g.half)) }
        if includeInner {
            if let g = inner.grid, let t = inner.tex, inner.texKey == key { out.append(TextureBase(image: t, cmx: g.cmx, cmy: g.cmy, half: g.half)) }
            else if let b = prevInner, b.key == key { out.append(b.base) }
        }
        return out
    }
    private var prevInner: (base: TextureBase, key: String)?

    private func dropInner() {
        if let g = inner.grid, let t = inner.tex { prevInner = (TextureBase(image: t, cmx: g.cmx, cmy: g.cmy, half: g.half), inner.texKey) }
        inner.gen += 1
        inner.timer?.invalidate(); inner.timer = nil
        inner.node?.removeFromParentNode()
        inner.node = nil; inner.grid = nil; inner.hole = nil; inner.busy = false
        if outer.node != nil { setOuterHole(nil) }
        updateLoading()
    }

    /// Draws the picture again while map tiles are still arriving.
    private func refineTexture(_ lvl: Level, _ gen: Int, tries: Int, idle: Int = 0) {
        guard lvl.gen == gen, lvl.grid != nil, tries < (exportMode && !exportFinal ? 3 : (exportMode ? 600 : 40)) else { if lvl.gen == gen { lvl.busy = false; updateLoading() }; return }
        lvl.busy = true; updateLoading()
        let seen = arrived
        Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
            guard let self, lvl.gen == gen, let g = lvl.grid else { return }
            if self.arrived == seen && tries > 0 {
                // no tile arrives any more (they do not exist or the net is gone): in the film give up after about 20 s instead of waiting for minutes
                if self.exportMode && idle >= 28 { lvl.busy = false; self.updateLoading(); return }
                self.refineTexture(lvl, gen, tries: tries + 1, idle: idle + 1); return
            }
            let sp = self.spec, size = lvl === self.outer ? self.outerTexSize : self.innerTex
            let bases = lvl.tex.map { [TextureBase(image: $0, cmx: g.cmx, cmy: g.cmy, half: g.half)] } ?? []     // what is shown now stays below
            let cap = self.tileCap
            Task.detached { [weak self] in
                let tex = TerrainTexture.compose(cmx: g.cmx, cmy: g.cmy, half: g.half, size: size, spec: sp, base: bases, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 },
                                                 cancelled: { [weak self] in lvl.gen != gen || self == nil })
                await MainActor.run {
                    guard let self, lvl.gen == gen else { return }
                    if let img = tex.image { lvl.node?.geometry?.firstMaterial?.diffuse.contents = img; lvl.tex = img }
                    if tex.missing > 0 { self.refineTexture(lvl, gen, tries: tries + 1) } else { lvl.busy = false; self.updateLoading() }
                }
            }
        }
    }

    /// The map or the aerial imagery changed: only the picture is drawn again.
    private func updateTexture(_ lvl: Level) {
        guard let g = lvl.grid else { return }
        lvl.texGen += 1
        let gen = lvl.gen, tg = lvl.texGen
        let sp = spec, size = lvl === outer ? outerTexSize : innerTex, cap = tileCap
        lvl.texKey = sp.key
        lvl.busy = true; updateLoading()
        Task.detached { [weak self] in
            let tex = TerrainTexture.compose(cmx: g.cmx, cmy: g.cmy, half: g.half, size: size, spec: sp, maxTiles: cap, onTile: { [weak self] in self?.arrived += 1 },
                                             cancelled: { lvl.texGen != tg || self == nil })
            await MainActor.run {
                guard let self, tg == lvl.texGen, gen == lvl.gen else { return }
                if let img = tex.image { lvl.node?.geometry?.firstMaterial?.diffuse.contents = img; lvl.tex = img }
                if tex.missing > 0 { self.refineTexture(lvl, gen, tries: 0) } else { lvl.busy = false; self.updateLoading() }
            }
        }
    }

    private func updateTracks() {
        for n in trackNodes { n.removeFromParentNode() }
        trackNodes = []
        trackFull.removeAll()
        guard let g = outer.grid else { return }
        tracksDistance = ctl.distance; tracksExag = ctl.exaggeration
        let frame = TrackFrame(cmx: g.cmx, cmy: g.cmy, half: g.half, k: g.k, model: model, width: max(1.5, ctl.distance / 190), exaggeration: ctl.exaggeration)
        trackNodes = TrackRibbons.nodes(tracksIn, grid: frame)
        for n in trackNodes { n.castsShadow = false }
        for n in trackNodes { world.addChildNode(n) }
    }

    // MARK: camera

    private func applyCamera() {
        guard let g = outer.grid, !exportMode else { return }
        let m = model
        world.scale = SCNVector3(1, CGFloat(ctl.exaggeration), 1)
        let ex = ctl.exaggeration
        let tx = (ctl.mx - g.cmx) * g.k, tz = (ctl.my - g.cmy) * g.k
        // the height of the target is followed with a delay: moving over rough terrain does not make the view jump up and down
        let groundNow = m.height(mx: ctl.mx, my: ctl.my)
        let now = CACurrentMediaTime()
        if let sg = smoothGround {
            let a = 1 - exp(-min(0.25, now - smoothTime) / 0.45)
            smoothGround = sg + (groundNow - sg) * a
        } else { smoothGround = groundNow }
        smoothTime = now
        if abs((smoothGround ?? groundNow) - groundNow) > 0.4, smoothTimer == nil {
            smoothTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                self.applyCamera()
                if abs((self.smoothGround ?? 0) - self.model.height(mx: self.ctl.mx, my: self.ctl.my)) <= 0.4 { t.invalidate(); self.smoothTimer = nil }
            }
        }
        let ty = (smoothGround ?? groundNow) * ex
        let az = ctl.azimuth * .pi / 180, tl = ctl.tilt * .pi / 180, d = ctl.distance
        let hx = sin(az), hz = -cos(az)
        let px = tx - hx * d * sin(tl), pz = tz - hz * d * sin(tl)
        var py = ty + d * cos(tl)
        let ground = m.height(mx: g.cmx + px / g.k, my: g.cmy + pz / g.k) * ex      // never below the terrain behind
        py = max(py, ground + max(10, d * 0.02))
        camNode.position = SCNVector3(CGFloat(px), CGFloat(py), CGFloat(pz))
        // up vector perpendicular to the viewing direction, in the vertical plane of the heading: no flip when looking straight down
        let up = SCNVector3(CGFloat(hx * cos(tl)), CGFloat(sin(tl)), CGFloat(hz * cos(tl)))
        camNode.look(at: SCNVector3(CGFloat(tx), CGFloat(ty), CGFloat(tz)), up: up, localFront: SCNVector3(0, 0, -1))
        camNode.camera?.zNear = max(2, d * 0.015)
        camNode.camera?.zFar = max(g.half * g.k * 4, d * 12)
        let halfM = g.half * g.k
        scene?.fogStartDistance = CGFloat(halfM * 0.7)
        scene?.fogEndDistance = CGFloat(halfM * 1.25 + d)
        scene?.fogDensityExponent = 1.5
    }

    // MARK: video export (the view is used offscreen: the exporter drives the camera and takes the pictures)

    var exportMode = false
    var exportFinal = true                           // final film: wait for all map tiles, full picture size
    private var exportFov = 45.0
    private var avatarNode: SCNNode?
    private lazy var offscreen: SCNRenderer = {
        let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        r.scene = scene; r.pointOfView = camNode
        return r
    }()

    func exportSetUp(size: CGSize, fov: Double, final: Bool) {
        exportMode = true
        exportFinal = final
        let shortSide = min(size.width, size.height)
        innerTex = final || shortSide >= 2000 ? 4096 : (shortSide >= 1000 ? 3072 : 2048)
        exportMarkerScale = Double(min(size.width, size.height)) / 800
        frame = CGRect(origin: .zero, size: size)
        renderInfo.viewHeight = Double(size.height)
        exportFov = fov
        camNode.camera?.fieldOfView = CGFloat(fov)
    }

    /// Looks at the controller (target, distance): starts the loading of terrain and map for that place without delay.
    func exportKick() {
        scheduleRebuildIfNeeded()
        if tracksDistance > 0, ctl.distance / tracksDistance > 1.35 || ctl.distance / tracksDistance < 0.7 { updateTracks() }
    }

    /// Final film: one big terrain (heights and picture) for the whole film that is never rebuilt, and a constant fine patch that follows the camera.
    func exportUseStaticTerrain(cmx: Double, cmy: Double, half: Double, rectCmx: Double, rectCmy: Double, rectHalfM: Double, nearHalfM: Double, midHalfM: Double, ultra: Bool = false) {
        exportStatic = (cmx, cmy, half)
        exportRect = (rectCmx, rectCmy, rectHalfM)
        outerGridN = 1537; outerTexSize = 8192; innerTex = 8192
        decals = [Decal(halfM: midHalfM, texSize: 4096, order: 0), Decal(halfM: nearHalfM, texSize: ultra ? 8192 : 4096, order: 1)]
    }

    /// Loads all map tiles that the sharp patches will need along the route (the film then does not have to wait for the net).
    func exportPrefetch(centers: [(mx: Double, my: Double)], progress: @escaping (Double) -> Void, stop: () -> Bool) async {
        let sp = spec
        var sources: [TileSource] = []
        if !(sp.imagery != nil && sp.alpha >= 0.99), let t = sp.tile { sources.append(t) }
        if let im = sp.imagery { sources.append(im) }
        guard !sources.isEmpty else { return }
        let cache = TileCache.shared
        var seen = Set<String>()
        var list: [(ts: TileSource, z: Int, x: Int, y: Int)] = []
        for d in decals {
            var lastC: (mx: Double, my: Double)?
            for c in centers {
                let k = Terrain3DGeo.metersPerUnit(my: c.my)
                if let l = lastC, hypot(c.mx - l.mx, c.my - l.my) * k < 0.15 * d.halfM { continue }
                lastC = c
                let half = d.halfM * 1.3 / k
                for ts in sources {
                    guard let r = TerrainTexture.zoomAndRange(ts, size: d.texSize, cmx: c.mx, cmy: c.my, half: half, maxTiles: tileCap, boost: sp.enhance && ts.id == sp.imagery?.id ? 1 : 0) else { continue }
                    for ty in r.ya...r.yb { for tx in r.xa...r.xb {
                        if seen.insert("\(ts.id)/\(r.z)/\(tx)/\(ty)").inserted, cache.cached(ts, r.z, tx, ty) == nil { list.append((ts, r.z, tx, ty)) }
                    } }
                }
            }
        }
        var done = 0, idx = 0
        while idx < list.count, !stop() {
            let batch = Array(list[idx..<min(idx + 300, list.count)]); idx += batch.count
            for t in batch { cache.fetch(t.ts, t.z, t.x, t.y) {} }
            var idle = 0, last = -1
            while !stop() {
                let got = batch.filter { cache.cached($0.ts, $0.z, $0.x, $0.y) != nil }.count
                if got == batch.count { break }
                if got != last { last = got; idle = 0 } else { idle += 1 }
                if idle > 60 { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            done += batch.count
            progress(Double(done) / Double(max(1, list.count)))
        }
    }

    /// Waits until terrain and map pictures for the place of the controller are there. The levels are built one after the other
    /// (coarse terrain, fine terrain, sharp patches): after each wait the camera place is looked at again, until nothing new is started,
    /// so that not even the first picture shows a level that is still missing.
    func exportEnsureLoaded(stop: () -> Bool = { false }) async {
        func pending() -> Bool {
            outer.grid == nil || outer.busy || inner.busy || decals.contains(where: { $0.busy }) || outer.timer != nil || inner.timer != nil || overlayTimer != nil
        }
        var waited = 0.0
        let limit = exportFinal ? 900.0 : 90.0
        while !stop(), waited < limit {
            exportKick()
            guard pending() else { return }
            while pending(), waited < limit, !stop() {
                try? await Task.sleep(nanoseconds: 40_000_000); waited += 0.04
            }
        }
    }

    func groundHeight(mx: Double, my: Double) -> Double { model.height(mx: mx, my: my) }

    /// Camera at `eye` looking at `target` (Mercator position and height in metres, not exaggerated).
    func exportPlaceCamera(eye: (mx: Double, my: Double, y: Double), target: (mx: Double, my: Double, y: Double)) {
        guard let g = outer.grid else { return }
        let ex = ctl.exaggeration
        world.scale = SCNVector3(1, CGFloat(ex), 1)
        func v(_ p: (mx: Double, my: Double, y: Double)) -> SCNVector3 {
            SCNVector3(CGFloat((p.mx - g.cmx) * g.k), CGFloat(p.y * ex), CGFloat((p.my - g.cmy) * g.k))
        }
        let e = v(eye), t = v(target)
        camNode.position = e
        camNode.look(at: t, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
        let d = (pow(Double(e.x - t.x), 2) + pow(Double(e.y - t.y), 2) + pow(Double(e.z - t.z), 2)).squareRoot()
        lastCamDist = d
        camNode.camera?.zNear = max(1, d * 0.01)
        camNode.camera?.zFar = max(g.half * g.k * 4, d * 12)
        let halfM = g.half * g.k
        scene?.fogStartDistance = CGFloat(halfM * 0.7)
        scene?.fogEndDistance = CGFloat(halfM * 1.25 + d)
        scene?.fogDensityExponent = 1.5
    }

    private var trackFull: [ObjectIdentifier: (data: Data, tris: Int, frac: [Double])] = [:]

    /// For every quad of a ribbon: how far along the route (0 … 1, by length) its far end lies. The ribbon has more quads in curves,
    /// so counting quads would not keep pace with the figure, which moves by distance.
    private static func quadFractions(_ geo: SCNGeometry, indices: Data) -> [Double] {
        guard let src = geo.sources(for: .vertex).first else { return [] }
        let stride = src.dataStride, off = src.dataOffset
        func mid(_ a: UInt32) -> (Float, Float) {
            let o1 = Int(a) * stride + off, o2 = Int(a + 1) * stride + off
            return src.data.withUnsafeBytes { raw -> (Float, Float) in
                let x1 = raw.loadUnaligned(fromByteOffset: o1, as: Float.self), z1 = raw.loadUnaligned(fromByteOffset: o1 + 8, as: Float.self)
                let x2 = raw.loadUnaligned(fromByteOffset: o2, as: Float.self), z2 = raw.loadUnaligned(fromByteOffset: o2 + 8, as: Float.self)
                return ((x1 + x2) / 2, (z1 + z2) / 2)
            }
        }
        let quads = indices.count / 24                                              // 6 indices of 4 bytes per quad
        var cum = [Double](repeating: 0, count: quads)
        var total = 0.0
        indices.withUnsafeBytes { raw in
            for q in 0..<quads {
                let a = raw.loadUnaligned(fromByteOffset: q * 24, as: UInt32.self), c = raw.loadUnaligned(fromByteOffset: q * 24 + 8, as: UInt32.self)
                let m1 = mid(a), m2 = mid(c)
                total += Double(hypot(m2.0 - m1.0, m2.1 - m1.1))
                cum[q] = total
            }
        }
        guard total > 0 else { return [] }
        return cum.map { $0 / total }
    }

    /// The emphasised route (the film's route) is shown only up to `p` (0 … 1 of its length): it is drawn along with the moving figure.
    func exportSetTrackProgress(_ p: Double) {
        for n in trackNodes where n.name == "filmTrack" {
            guard let geo = n.geometry, let el = geo.elements.first else { continue }
            let id = ObjectIdentifier(n)
            if trackFull[id] == nil { trackFull[id] = (el.data, el.primitiveCount, Self.quadFractions(geo, indices: el.data)) }
            guard let full = trackFull[id] else { continue }
            let pp = min(1, max(0, p))
            var q = 0                                                              // number of quads that are completely behind the figure
            if full.frac.isEmpty { q = Int(Double(full.tris / 2) * pp) }
            else { var lo = 0, hi = full.frac.count; while lo < hi { let m = (lo + hi) / 2; if full.frac[m] <= pp { lo = m + 1 } else { hi = m } }; q = lo }
            let k = min(full.tris, q * 2)
            if k <= 0 { n.isHidden = true; continue }
            n.isHidden = false
            if k == el.primitiveCount { continue }
            let e = SCNGeometryElement(data: full.data.prefix(k * 12), primitiveType: .triangles, primitiveCount: k, bytesPerIndex: 4)
            let ng = SCNGeometry(sources: geo.sources, elements: [e])
            ng.materials = geo.materials
            n.geometry = ng
        }
    }

    /// Sun, sky, clouds and fog for the next picture (call after the camera was placed).
    func exportSetLighting(_ s: SkyLight) {
        guard let amb = ambNode?.light, let sunN = sunNode, let sun = sunN.light, let scene else { return }
        amb.intensity = CGFloat(s.ambient); amb.color = s.ambientColor
        sun.intensity = CGFloat(s.sunIntensity); sun.color = s.sunColor
        if s.sunActive {
            sunN.position = SCNVector3(CGFloat(s.sunDir.x * 20000), CGFloat(s.sunDir.y * 20000), CGFloat(s.sunDir.z * 20000))
            sunN.look(at: SCNVector3Zero, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
            // shadows are drawn up to a camera distance of about 4 km and fade out above 9 km (farther the shadow map is too coarse: stripes)
            let u = min(1, max(0, (lastCamDist - 4000) / 5000)), fade = 1 - u * u * (3 - 2 * u)
            let strength = s.shadowStrength * fade
            sun.castsShadow = strength > 0.03
            sun.shadowMode = .deferred
            sun.shadowColor = NSColor(white: 0, alpha: CGFloat(strength))
            sun.shadowMapSize = CGSize(width: 4096, height: 4096)
            sun.shadowSampleCount = 8
            sun.shadowRadius = 2
            let range = max(300, lastCamDist * 4)                    // shadows are only drawn within this distance of the camera
            sun.shadowBias = CGFloat(max(1, range / 4096 * 2.5))      // against fine stripes on flat ground
            sun.automaticallyAdjustsShadowProjection = true
            sun.maximumShadowDistance = CGFloat(range)
            sun.shadowCascadeCount = 3
        } else {
            sunN.position = SCNVector3Zero
            sunN.eulerAngles = SCNVector3(-0.85, 0.7, 0)
            sun.castsShadow = false
        }
        // sky: plain as before, or a picture with sun and clouds
        let horizon = VideoSkyRenderer.colors(s).horizon
        let fogColor = NSColor(srgbRed: CGFloat(horizon.x), green: CGFloat(horizon.y), blue: CGFloat(horizon.z), alpha: 1)
        scene.fogColor = fogColor
        if s.needsSkyImage {
            let key = String(format: "%.0f|%.0f|%.0f|%.0f|%.0f|%.0f|%.0f", s.azimuth * 2, s.elevation * 2, s.direct * 40, s.cover * 40, s.dark * 40, s.fog * 40, s.sunKelvin / 100)
            if key != skyKey {
                skyKey = key
                if skyRenderer == nil { skyRenderer = VideoSkyRenderer() }
                scene.background.contents = skyRenderer?.image(s) ?? Self.sky
            }
        } else if skyKey != "plain" {
            skyKey = "plain"
            scene.background.contents = Self.sky
        }
        if s.fog > 0.01 {                                          // a veil over the picture: the far parts fade
            let f = s.fog, d = lastCamDist
            scene.fogStartDistance = CGFloat(Double(scene.fogStartDistance) + (0.5 * d - Double(scene.fogStartDistance)) * f)
            scene.fogEndDistance = CGFloat(Double(scene.fogEndDistance) + (6 * d - Double(scene.fogEndDistance)) * f)
        }
    }

    /// The model of the moving point (directly in the scene, not below the height-scaled `world`: it must not be stretched).
    func exportSetAvatar(_ node: SCNNode) {
        avatarNode?.removeFromParentNode()
        scene?.rootNode.addChildNode(node)
        avatarNode = node
    }

    /// Puts the model on the ground at a place: `size` metres (its largest dimension), `az` the direction it looks to, `pitch` the slope.
    func exportPlaceAvatar(mx: Double, my: Double, az: Double, pitch: Double, size: Double) {
        guard let g = outer.grid, let node = avatarNode else { return }
        let y = model.height(mx: mx, my: my) * ctl.exaggeration
        node.simdPosition = SIMD3<Float>(Float((mx - g.cmx) * g.k), Float(y), Float((my - g.cmy) * g.k))
        node.simdScale = SIMD3<Float>(repeating: Float(size))
        node.simdOrientation = simd_quatf(angle: Float(-az), axis: SIMD3<Float>(0, 1, 0)) * simd_quatf(angle: Float(pitch), axis: SIMD3<Float>(1, 0, 0))
    }

    /// Turns the markers to the camera, in the size they have on the screen (call after the camera was placed).
    func exportFaceMarkers() {
        let ct = camNode.worldTransform
        let inv = SCNMatrix4Invert(world.worldTransform)
        let k = 2 * tan(exportFov * .pi / 360) / max(1, renderInfo.viewHeight)
        for n in exportBillboards {
            let wp = n.convertPosition(SCNVector3Zero, to: nil)
            let dx = Double(wp.x - ct.m41), dy = Double(wp.y - ct.m42), dz = Double(wp.z - ct.m43)
            let u = CGFloat((dx * dx + dy * dy + dz * dz).squareRoot() * k)
            var m = ct
            m.m41 = wp.x; m.m42 = wp.y; m.m43 = wp.z
            m.m11 *= u; m.m12 *= u; m.m13 *= u; m.m21 *= u; m.m22 *= u; m.m23 *= u; m.m31 *= u; m.m32 *= u; m.m33 *= u
            n.transform = SCNMatrix4Mult(m, inv)
        }
    }

    func exportSnapshot(size: CGSize, time: TimeInterval) -> CGImage? {
        let img = offscreen.snapshot(atTime: time, with: size, antialiasingMode: .multisampling4X)
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private var metersPerPixel: Double { 2 * ctl.distance * tan(Self.fov * .pi / 360) / max(1, Double(bounds.height)) }

    // MARK: mouse and keyboard

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        ctl.stopAnimation()
        downPoint = convert(event.locationInWindow, from: nil); dragged = false
        hideHover(); setPanning(true)
        if stampName(at: downPoint) != nil { return }                               // a photo stamp: handled when the button is released
        if event.clickCount == 2, let gp = ground(at: downPoint), !tracksNear(gp, tolPoints: 6).isEmpty { return }      // a track: handled on release
        if event.clickCount == 2, let p = groundPoint(event) {
            ctl.animate(az: nil, tilt: nil, distance: max(Scene3DController.minDistance, ctl.distance * 0.5), mx: p.0, my: p.1, duration: 0.7)
        }
    }

    private func groundPoint(_ e: NSEvent) -> (Double, Double)? {
        guard let g = outer.grid else { return nil }
        let p = convert(e.locationInWindow, from: nil)
        let hits = hitTest(p, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue])
        guard let hit = hits.first(where: { $0.node.name == "terrain" }) else { return nil }
        return (g.cmx + Double(hit.worldCoordinates.x) / g.k, g.cmy + Double(hit.worldCoordinates.z) / g.k)
    }

    override func mouseUp(with event: NSEvent) {
        setPanning(false)
        let p = convert(event.locationInWindow, from: nil)
        guard !dragged, hypot(p.x - downPoint.x, p.y - downPoint.y) < 4 else { return }
        if let name = stampName(at: p), let items = stampItems[name] { onPhotos?(items, event.clickCount >= 2); return }
        // a click on a track selects it (and shows its elevation profile), a double-click opens it
        if markerName(at: p) == nil, let gp = ground(at: p), let f = tracksNear(gp, tolPoints: 6).last(where: { !$0.isWaypointFile }) ?? tracksNear(gp, tolPoints: 6).last {
            if event.clickCount >= 2 { onOpenProfile?(f.id) } else { onPick?(f.id) }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if hypot(convert(event.locationInWindow, from: nil).x - downPoint.x, convert(event.locationInWindow, from: nil).y - downPoint.y) > 3 { dragged = true }
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.control) { orbit(event); return }
        // the ground follows the mouse
        let mpp = metersPerPixel, tl = ctl.tilt * .pi / 180
        ctl.pan(forward: Double(event.deltaY) * mpp / max(0.25, cos(tl)), right: -Double(event.deltaX) * mpp)
    }
    override func rightMouseDown(with event: NSEvent) { hideHover(); setPanning(true) }
    override func rightMouseUp(with event: NSEvent) { setPanning(false) }
    override func rightMouseDragged(with event: NSEvent) { orbit(event) }
    override func otherMouseDragged(with event: NSEvent) { orbit(event) }

    private func orbit(_ e: NSEvent) {
        ctl.stopAnimation()
        ctl.azimuth = (ctl.azimuth - Double(e.deltaX) * 0.4 + 360).truncatingRemainder(dividingBy: 360)
        ctl.tilt = min(80, max(0, ctl.tilt - Double(e.deltaY) * 0.3))
        ctl.apply()
    }

    override func scrollWheel(with event: NSEvent) {
        hideHover()
        let dy = Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.012 : 0.08)
        if dy != 0 { ctl.zoom(exp(-dy)) }
    }
    override func magnify(with event: NSEvent) { ctl.zoom(1 / max(0.2, 1 + Double(event.magnification))) }
    override func rotate(with event: NSEvent) { ctl.setAzimuth(ctl.azimuth + Double(event.rotation)) }

    override func keyDown(with event: NSEvent) {
        let step = ctl.distance * 0.12
        let opt = event.modifierFlags.contains(.option)
        switch event.keyCode {
        case 53: onEscape?()                                                                              // esc: closes the photo strip etc.
        case 123: opt ? ctl.setAzimuth(ctl.azimuth + 8) : ctl.pan(forward: 0, right: -step)           // left
        case 124: opt ? ctl.setAzimuth(ctl.azimuth - 8) : ctl.pan(forward: 0, right: step)
        case 126: opt ? ctl.setTilt(ctl.tilt + 5) : ctl.pan(forward: step, right: 0)                    // up
        case 125: opt ? ctl.setTilt(ctl.tilt - 5) : ctl.pan(forward: -step, right: 0)
        case 116: ctl.zoom(0.8)                                                                          // page up
        case 121: ctl.zoom(1.25)
        default:
            switch event.charactersIgnoringModifiers {
            case "+", "=": ctl.zoom(0.8)
            case "-": ctl.zoom(1.25)
            case "n", "N": ctl.resetNorth()
            default: super.keyDown(with: event)
            }
        }
    }
}

struct Scene3DContainer: NSViewRepresentable {
    @EnvironmentObject var model: AppModel

    final class Coordinator { var revision = -1; var lastView: (Double, Double, Double)? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Scene3DView {
        context.coordinator.revision = model.viewRevision
        context.coordinator.lastView = (model.view.mx, model.view.my, model.view.worldSize)
        let v = Scene3DView(frame: .zero, options: nil)
        v.setUp(model.scene3D)
        v.onPhotos = { [weak model] list, first in model?.openPhotoStrip(list, viewFirst: first) }
        v.onPick = { [weak model] id in model?.selectFromMap(id) }
        v.onOpenProfile = { [weak model] id in model?.openTrack(id, fit: false) }
        v.onEscape = { [weak model] in model?.escape() }
        v.sourcesChanged(spec)
        v.tracksChanged(inputs)
        pushOverlay(v)
        model.scene3D.apply()
        return v
    }

    private var spec: TerrainTextureSpec {
        TerrainTextureSpec(tile: model.selectedTileSource, imagery: model.activeImagery, alpha: model.aerialOpacity, map: model.selectedTileSource == nil ? model.selectedMap : nil)
    }
    private var inputs: [TrackInput] {
        model.tracks.map { f in
            let sel = f.id == model.foregroundPath || model.multiSelected.contains(f.id)
            return TrackInput(file: f, color: model.styles[f.id]?.cgColor ?? f.color, selected: sel, width: (model.styles[f.id]?.width ?? 3.2) / 3.2)
        }
    }
    static func dismantleNSView(_ v: Scene3DView, coordinator: Coordinator) { v.shutDown() }

    func updateNSView(_ v: Scene3DView, context: Context) {
        if context.coordinator.revision != model.viewRevision {
            context.coordinator.revision = model.viewRevision
            // other settings (aerial images on/off, ...) also count the revision up: the 3D view only follows a real move of the 2D view
            let now = (model.view.mx, model.view.my, model.view.worldSize), last = context.coordinator.lastView
            if last == nil || abs(now.0 - last!.0) > 1e-9 || abs(now.1 - last!.1) > 1e-9 || abs(now.2 - last!.2) > 1e-6 {
                context.coordinator.lastView = now
                let target = model.view, c = model.scene3D
                DispatchQueue.main.async { c.flyTo(target) }
            }
        }
        v.sourcesChanged(spec)
        v.tracksChanged(inputs)
        pushOverlay(v)
        v.nameMaps = model.mapsForNames
        var cur: (Double, Double)?
        if let pr = model.profile, let c = model.profileCursor, c < pr.lat.count { cur = (Merc.x(lon: pr.lon[c]), Merc.y(lat: pr.lat[c])) }
        v.cursorChanged(cur)
    }

    /// The markers of the displayed files (and the home point), with a key that changes when they change.
    static func markerInputs(_ model: AppModel) -> (list: [MarkerInput], key: String) {
        let fg = model.foregroundPath
        var list: [MarkerInput] = []
        var hasher = Hasher()
        for f in model.tracks {
            let sel = f.id == fg || model.multiSelected.contains(f.id)
            for w in (f.id == fg ? f.waypoints : markerWaypoints(f)) {
                let m = markerLook(f, w)
                list.append(MarkerInput(id: "\(f.id)#\(w.index)", mx: w.x, my: w.y, symbol: m.symbol, rgb: m.rgb, size: Double(m.size), name: w.name, desc: w.desc, file: f.url.lastPathComponent, selected: sel))
                hasher.combine(w.index); hasher.combine(w.x); hasher.combine(sel); hasher.combine(m.symbol); hasher.combine(m.size)
            }
        }
        if let h = HomePoint.info {
            list.append(MarkerInput(id: "home", mx: Merc.x(lon: h.lon), my: Merc.y(lat: h.lat), symbol: IconCatalog.symbol(for: h.icon),
                                    rgb: IconStyle.rgb(ofIcon: h.icon) ?? [0.55, 0.33, 0.15], size: 1.4, name: L("Home"), selected: false))
            hasher.combine("home"); hasher.combine(h.lat); hasher.combine(h.icon)
        }
        hasher.combine(MarkerSize.index)
        return (list, "\(list.count)|\(hasher.finalize())")
    }

    /// Markers, waypoints and photos for the view.
    private func pushOverlay(_ v: Scene3DView) {
        let m = Self.markerInputs(model)
        v.markersChanged(m.list, key: m.key)
        if model.photosOn { let r = model.photoItemsForMap(); v.photosChanged(r.items, key: "\(r.token)|\(r.items.count)") }
        else { v.photosChanged([], key: "off") }
    }
}

// MARK: navigation tool (top right on the map)

/// A button that repeats its action while it is held down.
private final class HoldState: ObservableObject {
    @Published var down = false
    var timer: Timer?
}

private struct HoldButton: View {
    let systemImage: String
    let action: () -> Void
    @StateObject private var hold = HoldState()
    var body: some View {
        Image(systemName: systemImage).font(.system(size: 11, weight: .bold))
            .frame(width: 22, height: 22).contentShape(Rectangle())
            .foregroundStyle(hold.down ? Color.accentColor : Color.primary)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !hold.down else { return }
                    hold.down = true; action()
                    hold.timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak hold] _ in
                        hold?.timer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in action() }
                    }
                }
                .onEnded { _ in hold.down = false; hold.timer?.invalidate(); hold.timer = nil })
    }
}

private final class DialState: ObservableObject { var start: (angle: Double, azimuth: Double)? }

struct Scene3DNavTool: View {
    @ObservedObject var c: Scene3DController
    @StateObject private var dial = DialState()

    private func dialAngle(_ p: CGPoint, _ size: CGFloat) -> Double { atan2(Double(p.y - size / 2), Double(p.x - size / 2)) * 180 / .pi }

    var body: some View {
        VStack(spacing: 8) {
            // compass ring: drag to turn; the middle button points north again; the arrows move the view
            ZStack {
                Circle().strokeBorder(Color.secondary.opacity(0.35), lineWidth: 18)
                ZStack {
                    ForEach(Array(["N", "E", "S", "W"].enumerated()), id: \.offset) { i, s in
                        Text(s).font(.system(size: 10, weight: .bold)).foregroundStyle(i == 0 ? Color.red : Color.primary)
                            .offset(y: -41).rotationEffect(.degrees(Double(i) * 90))
                    }
                }
                .rotationEffect(.degrees(-c.azimuth))
                .allowsHitTesting(false)
                Circle().fill(.regularMaterial).frame(width: 60, height: 60)
                VStack(spacing: 0) {
                    HoldButton(systemImage: "chevron.up") { c.pan(forward: c.distance * 0.015, right: 0) }
                    HStack(spacing: 0) {
                        HoldButton(systemImage: "chevron.left") { c.pan(forward: 0, right: -c.distance * 0.015) }
                        Button { c.resetNorth() } label: {
                            Image(systemName: "location.north.fill").font(.system(size: 11)).rotationEffect(.degrees(-c.azimuth)).frame(width: 18, height: 18)
                        }.buttonStyle(.plain).help(L("North up"))
                        HoldButton(systemImage: "chevron.right") { c.pan(forward: 0, right: c.distance * 0.015) }
                    }
                    HoldButton(systemImage: "chevron.down") { c.pan(forward: -c.distance * 0.015, right: 0) }
                }
            }
            .frame(width: 100, height: 100)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .local)
                .onChanged { v in
                    let a = dialAngle(v.location, 100)
                    if dial.start == nil { dial.start = (dialAngle(v.startLocation, 100), c.azimuth) }
                    if let s = dial.start, hypot(v.startLocation.x - 50, v.startLocation.y - 50) > 31 { c.setAzimuth(s.azimuth - (a - s.angle)) }
                }
                .onEnded { _ in dial.start = nil })
            .help(L("Drag the ring to turn the view"))

            VStack(alignment: .leading, spacing: 2) {
                Label(L("Tilt"), systemImage: "angle").font(.caption2).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                Slider(value: Binding(get: { c.tilt }, set: { c.setTilt($0) }), in: 0...80).controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 2) {
                Label(L("Zoom"), systemImage: "plus.magnifyingglass").font(.caption2).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    HoldButton(systemImage: "minus") { c.zoom(1.03) }
                    Slider(value: Binding(get: { -log(c.distance) }, set: { c.stopAnimation(); c.distance = exp(-$0); c.apply() }),
                           in: -log(Scene3DController.maxDistance)...(-log(Scene3DController.minDistance))).controlSize(.small)
                    HoldButton(systemImage: "plus") { c.zoom(0.97) }
                }
            }
            HStack {
                Menu {
                    ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { v in
                        Button { c.exaggeration = v } label: { Text(v == c.exaggeration ? "✓ \(String(format: "%g", v))×" : "\(String(format: "%g", v))×") }
                    }
                } label: { Label(String(format: "%g", c.exaggeration) + "×", systemImage: "mountain.2").font(.caption2) }
                    .help(L("Vertical exaggeration"))
                    .menuStyle(.borderlessButton).fixedSize()
                Spacer(minLength: 0)
                Button { c.resetView() } label: { Image(systemName: "arrow.counterclockwise") }.buttonStyle(.plain).help(L("Reset view"))
            }
        }
        .padding(10)
        .frame(width: 140)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.35), lineWidth: 0.5))
    }
}

/// Status line while the terrain loads, and the source of the elevation data.
struct Scene3DStatus: View {
    @ObservedObject var c: Scene3DController
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if c.failed { Text(L("Terrain data could not be loaded – check the internet connection. Trying again …")).font(.caption).padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)) }
            else if c.loading { HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("Loading terrain …")).font(.caption) }.padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)) }
            Text(L("Elevation: Terrain Tiles (Mapzen, SRTM, EU-DEM and others)")).font(.caption2).padding(4)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
        }
    }
}

/// Toolbar button "3D".
struct ThreeDButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ToolButton("view.3d", L("3D map view (click: on/off)"), on: model.threeDOn) { model.threeDOn.toggle() }
    }
}
