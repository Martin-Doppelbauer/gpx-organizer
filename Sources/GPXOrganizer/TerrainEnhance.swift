import Foundation
import CoreGraphics
import CoreImage

// Quality "Very high" of the film: every aerial tile is enlarged (twice the pixels), freed from compression noise and sharpened, and the colours of
// neighbouring tiles are matched at their seams, so that the picture looks like one photograph.

enum TileEnhancer {
    private static let ci = CIContext(options: [.cacheIntermediates: false])
    private static let cache: NSCache<NSString, CGImage> = { let c = NSCache<NSString, CGImage>(); c.totalCostLimit = 600_000_000; return c }()

    /// The tile with twice the width and height: Lanczos enlargement, little noise, local contrast (unsharp mask) and a touch of fine detail.
    static func enhance(_ img: CGImage, key: String) -> CGImage {
        if let c = cache.object(forKey: key as NSString) { return c }
        let w = img.width, h = img.height
        var c = CIImage(cgImage: img).clampedToExtent()
        c = c.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 2.0, kCIInputAspectRatioKey: 1.0])
        c = c.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.012, "inputSharpness": 0.45])
        c = c.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 3.0, kCIInputIntensityKey: 0.55])
        c = c.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 1.0, kCIInputIntensityKey: 0.5])
        guard let out = ci.createCGImage(c, from: CGRect(x: 0, y: 0, width: 2 * w, height: 2 * h), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return img }
        cache.setObject(out, forKey: key as NSString, cost: 8 * w * h)
        return out
    }

    /// Matches the colours at the seams of neighbouring tiles. `x0`, `y0`: top left corner of tile (0, 0) in pixels (rows count from the top),
    /// `tile`: the side of a tile in pixels, `cols` × `rows` tiles. Every tile gets a colour shift (per channel) such that the differences at the
    /// seams become as small as possible; between the tile centres the shift changes smoothly, so no new edges appear.
    static func harmonize(_ data: UnsafeMutablePointer<UInt8>, bytesPerRow: Int, size: Int, x0: Double, y0: Double, tile: Double, cols: Int, rows: Int) {
        guard cols * rows > 1, tile > 8 else { return }
        let strip = 3
        func mean(_ xa: Int, _ xb: Int, _ ya: Int, _ yb: Int) -> [Double]? {
            let xa = max(0, xa), xb = min(size, xb), ya = max(0, ya), yb = min(size, yb)
            guard xb > xa, yb > ya else { return nil }
            var s = [0.0, 0.0, 0.0]; var n = 0.0
            var y = ya
            let stepY = max(1, (yb - ya) / 256)
            while y < yb {
                let row = data + y * bytesPerRow
                for x in xa..<xb { let o = row + x * 4; s[0] += Double(o[1]); s[1] += Double(o[2]); s[2] += Double(o[3]); n += 1 }
                y += stepY
            }
            return n > 0 ? s.map { $0 / n } : nil
        }
        let T = Int(tile.rounded())
        // seams: dx[i][j] between tile (i, j) and (i + 1, j); dy between (i, j) and (i, j + 1)
        var dx = [[Double]?](repeating: nil, count: cols * rows), dy = dx
        for j in 0..<rows { for i in 0..<cols {
            let tx = Int((x0 + Double(i) * tile).rounded()), ty = Int((y0 + Double(j) * tile).rounded())
            if i + 1 < cols, let a = mean(tx + T - strip, tx + T, ty, ty + T), let b = mean(tx + T, tx + T + strip, ty, ty + T) {
                dx[j * cols + i] = (0..<3).map { max(-30, min(30, b[$0] - a[$0])) }
            }
            if j + 1 < rows, let a = mean(tx, tx + T, ty + T - strip, ty + T), let b = mean(tx, tx + T, ty + T, ty + T + strip) {
                dy[j * cols + i] = (0..<3).map { max(-30, min(30, b[$0] - a[$0])) }
            }
        } }
        var off = [[Double]](repeating: [0, 0, 0], count: cols * rows)
        for _ in 0..<80 {
            var nxt = off
            for j in 0..<rows { for i in 0..<cols {
                var s = [0.0, 0.0, 0.0]; var deg = 0.0
                // tile (i, j) + offset ≈ neighbour + offset: off_a - off_b = d (d = mean(b) - mean(a) for a left of / above b)
                if let d = dx[j * cols + i] { for c in 0..<3 { s[c] += off[j * cols + i + 1][c] + d[c] }; deg += 1 }
                if i > 0, let d = dx[j * cols + i - 1] { for c in 0..<3 { s[c] += off[j * cols + i - 1][c] - d[c] }; deg += 1 }
                if let d = dy[j * cols + i] { for c in 0..<3 { s[c] += off[(j + 1) * cols + i][c] + d[c] }; deg += 1 }
                if j > 0, let d = dy[(j - 1) * cols + i] { for c in 0..<3 { s[c] += off[(j - 1) * cols + i][c] - d[c] }; deg += 1 }
                if deg > 0 { for c in 0..<3 { nxt[j * cols + i][c] = max(-18, min(18, s[c] / (deg + 0.05))) } }
            } }
            off = nxt
        }
        var avg = [0.0, 0.0, 0.0]
        for o in off { for c in 0..<3 { avg[c] += o[c] / Double(off.count) } }
        off = off.map { [$0[0] - avg[0], $0[1] - avg[1], $0[2] - avg[2]] }
        if off.allSatisfy({ abs($0[0]) < 0.4 && abs($0[1]) < 0.4 && abs($0[2]) < 0.4 }) { return }
        // apply: bilinear between the tile centres
        let offC = off
        DispatchQueue.concurrentPerform(iterations: 64) { chunk in
            let ya = size * chunk / 64, yb = size * (chunk + 1) / 64
            for y in ya..<yb {
                let v = (Double(y) - y0) / tile - 0.5
                let j0 = Int(floor(v)), fv = v - Double(j0)
                let ja = max(0, min(rows - 1, j0)), jb = max(0, min(rows - 1, j0 + 1))
                let row = data + y * bytesPerRow
                for x in 0..<size {
                    let u = (Double(x) - x0) / tile - 0.5
                    let i0 = Int(floor(u)), fu = u - Double(i0)
                    let ia = max(0, min(cols - 1, i0)), ib = max(0, min(cols - 1, i0 + 1))
                    let o = row + x * 4
                    for c in 0..<3 {
                        let top = offC[ja * cols + ia][c] * (1 - fu) + offC[ja * cols + ib][c] * fu
                        let bot = offC[jb * cols + ia][c] * (1 - fu) + offC[jb * cols + ib][c] * fu
                        let val = Double(o[c + 1]) + top * (1 - fv) + bot * fv
                        o[c + 1] = UInt8(max(0, min(255, val.rounded())))
                    }
                }
            }
        }
    }
}
