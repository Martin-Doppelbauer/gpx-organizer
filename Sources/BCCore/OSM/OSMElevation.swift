import Foundation
import ImageIO
import CoreGraphics

/// Elevation model for a region: terrain tiles (Terrarium PNG, from the free "elevation-tiles-prod" data set on AWS,
/// compiled from SRTM and other open sources) put together into one grid of Int16 metres.
public final class DEMGrid {
    public static let nodata = Int16.min
    static let magic: UInt64 = 0x4750_5844_4D31_0001
    public let zoom: Int
    let tileX0: Int, tileY0: Int, tilesWide: Int, tilesHigh: Int
    var data: [Int16]
    var pixelsWide: Int { tilesWide * 256 }
    var pixelsHigh: Int { tilesHigh * 256 }

    init(zoom: Int, tileX0: Int, tileY0: Int, tilesWide: Int, tilesHigh: Int, data: [Int16]) {
        self.zoom = zoom; self.tileX0 = tileX0; self.tileY0 = tileY0; self.tilesWide = tilesWide; self.tilesHigh = tilesHigh; self.data = data
    }

    // MARK: tiles

    /// The Web-Mercator map does not reach the poles; latitudes beyond its edge are cut (and they must never reach log/tan as ±90).
    static let maxMercatorLat = 85.05

    static func tileRange(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double, zoom: Int) -> (x0: Int, x1: Int, y0: Int, y1: Int) {
        let n = Double(1 << zoom)
        func x(_ lon: Double) -> Int { Int(floor((min(max(lon, -180), 180) + 180) / 360 * n)) }
        func y(_ lat: Double) -> Int {
            let r = min(max(lat, -maxMercatorLat), maxMercatorLat) * .pi / 180
            return Int(floor((1 - log(tan(r) + 1 / cos(r)) / .pi) / 2 * n))
        }
        return (max(0, min(Int(n) - 1, x(minLon))), max(0, min(Int(n) - 1, x(maxLon))), max(0, min(Int(n) - 1, y(maxLat))), max(0, min(Int(n) - 1, y(minLat))))
    }

    /// The finest zoom level (at most `zoom`) at which the area needs no more than `maxTiles` tiles; nil when even the coarsest is too much.
    public static func zoomFor(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double, zoom: Int = 11, maxTiles: Int = 4000) -> Int? {
        var z = zoom
        while z >= 7 {
            let r = tileRange(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon, zoom: z)
            if (r.x1 - r.x0 + 1) * (r.y1 - r.y0 + 1) <= maxTiles { return z }
            z -= 1
        }
        return nil
    }

    /// Downloads and decodes all tiles that cover the area.
    public static func download(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double, zoom: Int = 11,
                                progress: @escaping (String) -> Void = { _ in }) throws -> DEMGrid {
        let r = tileRange(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon, zoom: zoom)
        let w = r.x1 - r.x0 + 1, h = r.y1 - r.y0 + 1
        guard w > 0, h > 0, w * h <= 6000 else { throw CocoaError(.fileReadTooLarge) }      // 6000 tiles = 800 MB of heights
        progress("\(w * h) elevation tiles")
        var data = [Int16](repeating: nodata, count: w * 256 * h * 256)
        let lock = NSLock()
        var done = 0, failed = 0
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15; cfg.timeoutIntervalForResource = 30
        let session = URLSession(configuration: cfg)
        let giveUp = max(2, (w * h) / 20)
        data.withUnsafeMutableBufferPointer { buf in
            let out = buf.baseAddress!
            DispatchQueue.concurrentPerform(iterations: w * h) { i in
                let tx = r.x0 + i % w, ty = r.y0 + i / w
                // the service does not answer (or there is no connection): stop asking, the result is useless anyway
                lock.lock(); let stop = failed > giveUp; if stop { done += 1 }; lock.unlock()
                if stop { return }
                let url = URL(string: "https://s3.amazonaws.com/elevation-tiles-prod/terrarium/\(zoom)/\(tx)/\(ty).png")!
                var pixels: [UInt8]?
                for _ in 0..<2 {
                    let sem = DispatchSemaphore(value: 0)
                    var body: Data?
                    session.dataTask(with: url) { d, resp, _ in
                        if let http = resp as? HTTPURLResponse, http.statusCode == 200 { body = d }
                        sem.signal()
                    }.resume()
                    sem.wait()
                    if let body, let px = decodePNG(body) { pixels = px; break }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                lock.lock()
                if let pixels {
                    let ox = (tx - r.x0) * 256, oy = (ty - r.y0) * 256
                    let stride = w * 256
                    for yy in 0..<256 {
                        for xx in 0..<256 {
                            let p = (yy * 256 + xx) * 4
                            let v = Double(pixels[p]) * 256 + Double(pixels[p + 1]) + Double(pixels[p + 2]) / 256 - 32768
                            out[(oy + yy) * stride + ox + xx] = Int16(max(-1000, min(9000, v.rounded())))
                        }
                    }
                } else { failed += 1 }
                done += 1
                if done % 50 == 0 { progress("\(done) of \(w * h) tiles") }
                lock.unlock()
            }
        }
        if failed > 0 { progress("\(failed) tiles could not be loaded") }
        // a few missing tiles are tolerated (nodata), but not a download that mostly failed (no connection)
        if failed > giveUp { throw URLError(.notConnectedToInternet) }
        return DEMGrid(zoom: zoom, tileX0: r.x0, tileY0: r.y0, tilesWide: w, tilesHigh: h, data: data)
    }

    static func decodePNG(_ d: Data) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              img.width == 256, img.height == 256 else { return nil }
        var px = [UInt8](repeating: 0, count: 256 * 256 * 4)
        let ok = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: 256, height: 256))
            return true
        }
        return ok ? px : nil
    }

    // MARK: sampling

    /// Elevation in metres at a place (bilinear), nil outside the grid or without data.
    public func elevation(lat: Double, lon: Double) -> Double? {
        guard lat.isFinite, lon.isFinite, abs(lat) < Self.maxMercatorLat else { return nil }
        let n = Double(1 << zoom) * 256
        let r = lat * .pi / 180
        let fx = (lon + 180) / 360 * n - Double(tileX0 * 256) - 0.5
        let fy = (1 - log(tan(r) + 1 / cos(r)) / .pi) / 2 * n - Double(tileY0 * 256) - 0.5
        guard fx.isFinite, fy.isFinite, abs(fx) < 1e9, abs(fy) < 1e9 else { return nil }
        let x0 = Int(floor(fx)), y0 = Int(floor(fy))
        if x0 < 0 || y0 < 0 || x0 + 1 >= pixelsWide || y0 + 1 >= pixelsHigh { return nil }
        let tx = fx - Double(x0), ty = fy - Double(y0)
        let w = pixelsWide
        let a = data[y0 * w + x0], b = data[y0 * w + x0 + 1], c = data[(y0 + 1) * w + x0], d = data[(y0 + 1) * w + x0 + 1]
        if a == Self.nodata || b == Self.nodata || c == Self.nodata || d == Self.nodata {
            let v = [a, b, c, d].first { $0 != Self.nodata }
            return v.map { Double($0) }
        }
        return (Double(a) * (1 - tx) + Double(b) * tx) * (1 - ty) + (Double(c) * (1 - tx) + Double(d) * tx) * ty
    }

    // MARK: file

    public func save(to url: URL) throws {
        var out = Data()
        func put(_ v: Int) { var x = Int64(v).littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        var m = Self.magic.littleEndian
        withUnsafeBytes(of: &m) { out.append(contentsOf: $0) }
        put(zoom); put(tileX0); put(tileY0); put(tilesWide); put(tilesHigh)
        data.withUnsafeBytes { out.append(contentsOf: $0) }
        try out.write(to: url, options: .atomic)
    }

    public static func load(from url: URL) throws -> DEMGrid {
        let d = try Data(contentsOf: url, options: .alwaysMapped)
        func get(_ o: Int) -> Int { Int(Int64(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: Int64.self) })) }
        guard d.count > 48, UInt64(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }) == magic else { throw CocoaError(.fileReadCorruptFile) }
        let zoom = get(8), x0 = get(16), y0 = get(24), w = get(32), h = get(40)
        // a damaged header must not lead to a negative or overflowing size
        guard (0...20).contains(zoom), (1...8192).contains(w), (1...8192).contains(h),
              (0..<(1 << zoom)).contains(x0), (0..<(1 << zoom)).contains(y0) else { throw CocoaError(.fileReadCorruptFile) }
        let n = w * 256 * h * 256
        guard d.count >= 48 + n * 2 else { throw CocoaError(.fileReadCorruptFile) }
        let arr = [Int16](unsafeUninitializedCapacity: n) { buf, count in
            if n > 0 { _ = d.withUnsafeBytes { memcpy(buf.baseAddress!, $0.baseAddress! + 48, n * 2) } }
            count = n
        }
        return DEMGrid(zoom: zoom, tileX0: x0, tileY0: y0, tilesWide: w, tilesHigh: h, data: arr)
    }
}

extension OSMGraph {
    public var bounds: (minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) {
        var a = Int32.max, b = Int32.min, c = Int32.max, d = Int32.min
        for v in nodeLat { a = min(a, v); b = max(b, v) }
        for v in nodeLon { c = min(c, v); d = max(d, v) }
        return (Double(a) * 1e-7, Double(b) * 1e-7, Double(c) * 1e-7, Double(d) * 1e-7)
    }

    /// A coarse map of where the network has data: one bit per cell of `cell` degrees over the bounds (row-major from the
    /// south-west corner, rows of `width` cells). The bounds are taken from the network.
    public func coverage(cell: Double) -> (width: Int, height: Int, bits: Data) {
        let b = bounds
        let w = Int((b.maxLon - b.minLon) / cell) + 1, h = Int((b.maxLat - b.minLat) / cell) + 1
        var bits = [UInt8](repeating: 0, count: (w * h + 7) / 8)
        let la0 = Int32(b.minLat * 1e7), lo0 = Int32(b.minLon * 1e7), step = cell * 1e7
        for i in 0..<nodeLat.count {
            let y = Int(Double(nodeLat[i] - la0) / step), x = Int(Double(nodeLon[i] - lo0) / step)
            if x >= 0, y >= 0, x < w, y < h { let k = y * w + x; bits[k >> 3] |= 1 << UInt8(k & 7) }
        }
        return (w, h, Data(bits))
    }

    /// Computes the total ascent and descent of every edge from the elevation model (in decimetres).
    public func applyElevation(_ dem: DEMGrid) {
        let n = edgeCount
        var up = [UInt16](repeating: 0, count: n), down = [UInt16](repeating: 0, count: n)
        up.withUnsafeMutableBufferPointer { upB in
            down.withUnsafeMutableBufferPointer { dnB in
                let upP = upB.baseAddress!, dnP = dnB.baseAddress!
                let chunk = 50_000
                DispatchQueue.concurrentPerform(iterations: (n + chunk - 1) / chunk) { ci in
                    for e in (ci * chunk)..<min(n, (ci + 1) * chunk) {
                        let pts = points(of: e)
                        var base: Double?
                        var u = 0.0, d = 0.0
                        func feed(_ lat: Double, _ lon: Double) {
                            guard let v = dem.elevation(lat: lat, lon: lon) else { return }
                            guard let b = base else { base = v; return }
                            if v - b >= 2 { u += v - b; base = v } else if b - v >= 2 { d += b - v; base = v }
                        }
                        feed(pts[0].lat, pts[0].lon)
                        for i in 1..<pts.count {
                            let a = pts[i - 1], b = pts[i]
                            let len = Self.metres(a, b)
                            if len > 25 {       // the model is coarser than the points: look at places in between
                                let steps = Int(len / 25)
                                for s in 1...steps {
                                    let t = Double(s) / Double(steps + 1)
                                    feed(a.lat + (b.lat - a.lat) * t, a.lon + (b.lon - a.lon) * t)
                                }
                            }
                            feed(b.lat, b.lon)
                        }
                        upP[e] = UInt16(min(65535, u * 10)); dnP[e] = UInt16(min(65535, d * 10))
                    }
                }
            }
        }
        edgeUp = up; edgeDown = down
    }
}
