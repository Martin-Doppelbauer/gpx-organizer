import Foundation
import AppKit
import simd

// Sun, clouds, rain and fog for the film (only in the quality "High").

// MARK: the choices

enum VideoSun: String, CaseIterable, Identifiable {
    case diffuse, sunrise, morning, noon, afternoon, sunset
    var id: String { rawValue }
    var title: String {
        switch self {
        case .diffuse: return L("Diffuse")
        case .sunrise: return L("Sunrise")
        case .morning: return L("Morning")
        case .noon: return L("Noon")
        case .afternoon: return L("Afternoon")
        case .sunset: return L("Sunset")
        }
    }
    /// Position in the course of the day (diffuse = 0: it comes before everything else).
    var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    var azimuth: Double { switch self { case .diffuse: return 0; case .sunrise: return 90; case .morning: return 135; case .noon: return 180; case .afternoon: return 225; case .sunset: return 270 } }
    var elevation: Double { switch self { case .diffuse: return 45; case .sunrise, .sunset: return 20; case .morning, .afternoon: return 45; case .noon: return 70 } }
    /// Part of the light that comes directly from the sun.
    var direct: Double { switch self { case .diffuse: return 0; case .sunrise, .sunset: return 0.9; case .morning, .afternoon: return 0.6; case .noon: return 0.3 } }
    var kelvin: Double { switch self { case .diffuse: return 6500; case .sunrise, .sunset: return 2500; case .morning, .afternoon: return 5000; case .noon: return 6000 } }
}

enum VideoCloud: String, CaseIterable, Identifiable {
    case clear, light, heavy, rain, fog
    var id: String { rawValue }
    var title: String {
        switch self {
        case .clear: return L("Cloudless")
        case .light: return L("Light clouds")
        case .heavy: return L("Heavy clouds")
        case .rain: return L("Rain")
        case .fog: return L("Fog")
        }
    }
    struct Params {
        var cover = 0.0, dark = 0.0, rain = 0.0, fog = 0.0
        var directScale = 1.0          // what is left of the direct sunlight
        var override = 0.0             // 1: the lighting is given by `overrideDirect` and `overrideKelvin`
        var overrideDirect = 0.0, overrideKelvin = 6500.0
        var dim = 1.0                  // overall brightness
    }
    var params: Params {
        switch self {
        case .clear: return Params()
        case .light: return Params(cover: 0.4, dark: 0.1, directScale: 0.75)
        case .heavy: return Params(cover: 0.85, dark: 0.5, directScale: 0.3, dim: 0.88)
        case .rain: return Params(cover: 1.0, dark: 0.9, rain: 1, directScale: 0, override: 1, overrideDirect: 0.10, overrideKelvin: 6500, dim: 0.75)
        case .fog: return Params(cover: 0.35, dark: 0.1, fog: 1, directScale: 0, override: 1, overrideDirect: 0, overrideKelvin: 8000, dim: 0.95)
        }
    }
}

// MARK: the light at one moment of the film

struct SkyLight {
    var sunActive = false                  // false: the two lights as before
    var ambient = 520.0, sunIntensity = 680.0                  // SceneKit intensities
    var ambientColor = NSColor.white, sunColor = NSColor.white
    var sunDir = SIMD3<Double>(0, 1, 0)    // towards the sun (x east, y up, z south)
    var azimuth = 0.0, elevation = 45.0    // degrees
    var shadowStrength = 0.0
    var direct = 0.0
    var cover = 0.0, dark = 0.0, rain = 0.0, fog = 0.0
    var sunKelvin = 6500.0
    var dim = 1.0
    /// A picture of the sky is needed (otherwise the plain colour as before).
    var needsSkyImage: Bool { sunActive || cover > 0.02 || dark > 0.02 || fog > 0.02 }
}

enum VideoLighting {
    /// Light of a flat piece of ground in the old lighting (ambient 0.52 + sun 0.68 · sin 48.7°).
    static let reference = 1030.0

    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }

    static func state(sunStart: VideoSun, sunEnd: VideoSun, cloudStart: VideoCloud, cloudEnd: VideoCloud, t: Double) -> SkyLight {
        let t = min(1, max(0, t))
        let ca = cloudStart.params, cb = cloudEnd.params
        let c = VideoCloud.Params(cover: lerp(ca.cover, cb.cover, t), dark: lerp(ca.dark, cb.dark, t), rain: lerp(ca.rain, cb.rain, t), fog: lerp(ca.fog, cb.fog, t),
                                  directScale: lerp(ca.directScale, cb.directScale, t), override: lerp(ca.override, cb.override, t),
                                  overrideDirect: lerp(ca.overrideDirect, cb.overrideDirect, t), overrideKelvin: lerp(ca.overrideKelvin, cb.overrideKelvin, t),
                                  dim: lerp(ca.dim, cb.dim, t))
        var s = SkyLight()
        s.cover = c.cover; s.dark = c.dark; s.rain = c.rain; s.fog = c.fog; s.dim = c.dim
        let tint = kelvinColor(c.overrideKelvin)
        if sunStart == .diffuse || sunEnd == .diffuse {
            // as before: ambient and one light from the north-west, only dimmed and tinted by the weather
            s.sunActive = false
            s.ambient = 520 * c.dim; s.sunIntensity = 680 * c.dim
            s.ambientColor = mix(.white, tint, c.override); s.sunColor = mix(.white, tint, c.override)
            return s
        }
        // the course of the day between the two states: sunrise → morning → noon → afternoon → sunset
        let days = VideoSun.allCases.filter { $0 != .diffuse }
        let a = Double(sunStart.order - 1), b = Double(sunEnd.order - 1)
        let u = lerp(a, b, t)
        let i0 = min(days.count - 1, max(0, Int(floor(u)))), i1 = min(days.count - 1, i0 + 1), f = u - Double(i0)
        let p0 = days[i0], p1 = days[i1]
        s.sunActive = true
        s.azimuth = lerp(p0.azimuth, p1.azimuth, f)
        s.elevation = lerp(p0.elevation, p1.elevation, f)
        let sunDirect = lerp(p0.direct, p1.direct, f), sunK = lerp(p0.kelvin, p1.kelvin, f)
        let d = lerp(sunDirect * c.directScale, c.overrideDirect, c.override)
        s.direct = d
        s.sunKelvin = lerp(sunK, c.overrideKelvin, c.override)
        let el = s.elevation * .pi / 180, az = s.azimuth * .pi / 180
        s.sunDir = SIMD3(sin(az) * cos(el), sin(el), -cos(az) * cos(el))
        s.ambient = (1 - d) * reference * c.dim
        s.sunIntensity = min(1500, d * reference * c.dim / max(0.2, sin(el)))
        s.ambientColor = mix(.white, kelvinColor(lerp(7500, c.overrideKelvin, c.override)), 0.6)
        s.sunColor = kelvinColor(s.sunKelvin)
        s.shadowStrength = d < 0.05 ? 0 : d * 0.95
        return s
    }

    static func mix(_ a: NSColor, _ b: NSColor, _ t: Double) -> NSColor {
        let x = a.usingColorSpace(.sRGB) ?? a, y = b.usingColorSpace(.sRGB) ?? b
        let f = CGFloat(min(1, max(0, t)))
        return NSColor(srgbRed: x.redComponent + (y.redComponent - x.redComponent) * f, green: x.greenComponent + (y.greenComponent - x.greenComponent) * f,
                       blue: x.blueComponent + (y.blueComponent - x.blueComponent) * f, alpha: 1)
    }

    /// Colour of a light of that temperature (approximation of a black body).
    static func kelvinColor(_ kelvin: Double) -> NSColor {
        let t = min(40000, max(1000, kelvin)) / 100
        func clamp(_ v: Double) -> Double { min(255, max(0, v)) }
        let r = t <= 66 ? 255 : 329.698727446 * pow(t - 60, -0.1332047592)
        let g = t <= 66 ? 99.4708025861 * log(t) - 161.1195681661 : 288.1221695283 * pow(t - 60, -0.0755148492)
        let b = t >= 66 ? 255 : (t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307)
        return NSColor(srgbRed: CGFloat(clamp(r) / 255), green: CGFloat(clamp(g) / 255), blue: CGFloat(clamp(b) / 255), alpha: 1)
    }
}

// MARK: the sky picture

/// The sky as an equirectangular picture (sun, glow at the horizon, clouds), made for the film.
final class VideoSkyRenderer {
    static let width = 2048, height = 1024
    private let n = width * height
    private var dirX: [Float] = [], dirY: [Float] = [], dirZ: [Float] = []
    private var noiseA: [Float] = [], noiseB: [Float] = []

    /// The horizon colour of the old, plain sky.
    static let plainHorizon = SIMD3<Float>(0.70, 0.82, 0.94)

    init() {
        dirX = [Float](repeating: 0, count: n); dirY = dirX; dirZ = dirX; noiseA = dirX; noiseB = dirX
        let W = Self.width, H = Self.height
        for j in 0..<H {
            let lat = (0.5 - (Double(j) + 0.5) / Double(H)) * .pi
            for i in 0..<W {
                let lon = ((Double(i) + 0.5) / Double(W) - 0.75) * 2 * .pi          // the middle of the picture (u = 0.75) is the direction -Z
                let o = j * W + i
                let x = cos(lat) * sin(lon), y = sin(lat), z = -cos(lat) * cos(lon)
                dirX[o] = Float(x); dirY[o] = Float(y); dirZ[o] = Float(z)
                if y > 0.005 {
                    let px = x / (y + 0.14) * 1.3, pz = z / (y + 0.14) * 1.3          // clouds on a flat layer: they get smaller towards the horizon
                    noiseA[o] = Float(Self.fbm(px, pz, octaves: 5))
                    noiseB[o] = Float(Self.fbm(px * 3.1 + 17, pz * 3.1 + 9, octaves: 4))
                }
            }
        }
    }

    private static func hash(_ x: Int, _ y: Int) -> Double {
        var h = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263)
        h = (h ^ (h >> 13)) &* 1274126177
        return Double(h ^ (h >> 16)) / Double(UInt32.max)
    }
    private static func vnoise(_ x: Double, _ y: Double) -> Double {
        let xi = Int(floor(x)), yi = Int(floor(y))
        var fx = x - Double(xi), fy = y - Double(yi)
        fx = fx * fx * (3 - 2 * fx); fy = fy * fy * (3 - 2 * fy)
        let a = hash(xi, yi), b = hash(xi + 1, yi), c = hash(xi, yi + 1), d = hash(xi + 1, yi + 1)
        return (a + (b - a) * fx) + ((c + (d - c) * fx) - (a + (b - a) * fx)) * fy
    }
    private static func fbm(_ x: Double, _ y: Double, octaves: Int) -> Double {
        var sum = 0.0, amp = 0.5, f = 1.0
        for _ in 0..<octaves { sum += amp * vnoise(x * f, y * f); f *= 2.03; amp *= 0.5 }
        return min(1, max(0, (sum - 0.25) / 0.5))
    }

    /// Colours of the sky for that light: horizon, zenith (as for the fog, too).
    static func colors(_ s: SkyLight) -> (horizon: SIMD3<Float>, zenith: SIMD3<Float>) {
        var h = plainHorizon
        var z = s.sunActive ? SIMD3<Float>(0.40, 0.60, 0.90) : plainHorizon
        func mixv(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Double) -> SIMD3<Float> { a + (b - a) * Float(min(1, max(0, t))) }
        if s.sunActive {
            let warm = min(1, max(0, 1 - s.elevation / 35))
            h = mixv(h, SIMD3(0.95, 0.66, 0.50), warm * 0.7)
            z = mixv(z, SIMD3(0.30, 0.42, 0.72), warm * 0.6)
        }
        h = mixv(h, SIMD3(0.52, 0.54, 0.57), s.dark * 0.9)
        z = mixv(z, SIMD3(0.30, 0.32, 0.35), s.dark * 0.9)
        h = mixv(h, SIMD3(0.82, 0.85, 0.91), s.fog)
        z = mixv(z, SIMD3(0.78, 0.82, 0.89), s.fog)
        return (h, z)
    }

    func image(_ s: SkyLight) -> CGImage? {
        let W = Self.width, H = Self.height
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue), let raw = ctx.data else { return nil }
        let px = raw.assumingMemoryBound(to: UInt8.self), bpr = ctx.bytesPerRow
        let (hor, zen) = Self.colors(s)
        let sd = SIMD3<Float>(Float(s.sunDir.x), Float(s.sunDir.y), Float(s.sunDir.z))
        let sc = s.sunColor.usingColorSpace(.sRGB) ?? .white
        let sunCol = SIMD3<Float>(Float(sc.redComponent), Float(sc.greenComponent), Float(sc.blueComponent))
        let direct = Float(s.direct), sunVisible = s.sunActive ? Float(max(0, 1 - s.cover * 0.95)) * (s.fog > 0.5 ? 0.3 : 1) : 0
        let warm = Float(s.sunActive ? min(1, max(0, 1 - s.elevation / 35)) : 0)
        let cover = Float(s.cover), dark = Float(s.dark), fog = Float(s.fog)
        let th = 1 - cover * 0.97
        let sHorLen = max(0.0001, (sd.x * sd.x + sd.z * sd.z).squareRoot())
        let shx = sd.x / sHorLen, shz = sd.z / sHorLen
        // cloud colours: bright (lit) and dark (shaded) side
        let lowSun = Float(s.sunActive ? 1 - min(1, s.elevation / 60) : 0)
        var lit = SIMD3<Float>(1, 1, 1) * (1 - dark * 0.55) + SIMD3<Float>(0.30, 0.31, 0.34) * (dark * 0.55)
        lit = lit * (1 - lowSun * 0.5 * direct) + lit * sunCol * (lowSun * 0.5 * direct)
        let shade = lit * 0.62 + SIMD3<Float>(0.10, 0.11, 0.14) * 0.3

        for j in 0..<H {
            let row = px + j * bpr
            for i in 0..<W {
                let o = j * W + i
                let x = dirX[o], y = dirY[o], z = dirZ[o]
                let t = pow(max(0, y), 0.55)
                var col = hor + (zen - hor) * t
                if s.sunActive && direct > 0.02 {
                    let cosT = x * sd.x + y * sd.y + z * sd.z
                    if cosT > 0.45 {
                        let ang = acos(min(1, cosT))
                        let disc: Float = ang < 0.0085 ? 1 : (ang < 0.0125 ? (0.0125 - ang) / 0.004 : 0)
                        let halo = exp(-(ang / 0.16) * (ang / 0.16)) * 0.55 + exp(-(ang / 0.5) * (ang / 0.5)) * 0.25
                        col += sunCol * ((disc * 1.6 + halo) * sunVisible * min(1, direct * 1.3))
                    }
                    if warm > 0 {                                          // glow at the horizon below the sun
                        let h = max(0.0001, (x * x + z * z).squareRoot())
                        let cosAz = (x * shx + z * shz) / h
                        let g = exp(-(1 - cosAz) * 5) * exp(-(y / 0.22) * (y / 0.22)) * warm * direct
                        col += SIMD3<Float>(1.0, 0.55, 0.28) * (g * 0.9)
                    }
                }
                if cover > 0.02 && y > 0.004 {
                    let n1 = noiseA[o]
                    var a = min(1, max(0, (n1 - (th - 0.05)) / 0.35))
                    a = a * a * (3 - 2 * a)
                    a *= min(1, y / 0.10) * (1 - fog * 0.4)
                    if a > 0.002 {
                        let shadeMix = noiseB[o] * 0.5 + (1 - n1) * 0.5
                        var cc = lit + (shade - lit) * shadeMix
                        if s.sunActive && direct > 0.02 {                   // silver lining near the sun
                            let cosT = x * sd.x + y * sd.y + z * sd.z
                            if cosT > 0.5 { cc += sunCol * (powf(max(0, cosT), 12) * 0.35 * direct) }
                        }
                        col = col + (cc - col) * a
                    }
                }
                let r = UInt8(max(0, min(255, col.x * 255))), g = UInt8(max(0, min(255, col.y * 255))), b = UInt8(max(0, min(255, col.z * 255)))
                let p = row + i * 4
                p[0] = 255; p[1] = r; p[2] = g; p[3] = b           // noneSkipFirst: first byte skipped, then R G B
            }
        }
        return ctx.makeImage()
    }
}

// MARK: rain

enum VideoRain {
    /// Draws rain streaks over the picture (different ones in every picture).
    static func draw(in ctx: CGContext, width: Int, height: Int, amount: Double, frame: Int) {
        guard amount > 0.02 else { return }
        var seed = UInt64(truncatingIfNeeded: frame &* 2654435761 &+ 88172645463325252) | 1
        func rnd() -> Double {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return Double(seed >> 11) / Double(1 << 53)
        }
        let h = Double(height), w = Double(width)
        let count = Int(amount * w * h / 900)
        let scale = h / 720
        ctx.saveGState()
        ctx.setLineCap(.round)
        for _ in 0..<count {
            let near = rnd()                                           // 0 far … 1 near
            let len = (0.018 + 0.05 * near) * h
            let x = rnd() * (w + len), y = rnd() * (h + len)
            let slant = len * 0.14
            ctx.setStrokeColor(CGColor(red: 0.86, green: 0.89, blue: 0.93, alpha: CGFloat((0.10 + 0.32 * near) * min(1, amount + 0.2))))
            ctx.setLineWidth(CGFloat((0.8 + 1.6 * near) * scale))
            ctx.move(to: CGPoint(x: x, y: y))
            ctx.addLine(to: CGPoint(x: x - slant, y: y - len))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}
