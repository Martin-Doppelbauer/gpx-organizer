import Foundation
import CoreGraphics
import BCCore

// The film: options, the route as a path in metres, and the camera plan (which pose the camera has in every frame).

// MARK: options

enum VideoFormat: String, CaseIterable, Identifiable {
    case landscape, portrait
    var id: String { rawValue }
    var title: String { self == .landscape ? "16:9" : "9:16" }
}

enum VideoResolution: Int, CaseIterable, Identifiable {
    case p720 = 720, p1080 = 1080, p2160 = 2160
    var id: Int { rawValue }
    var title: String { "\(rawValue)p" }
}

enum VideoDistance: String, CaseIterable, Identifiable {
    case near, normal, far, extraFar
    var id: String { rawValue }
    var meters: Double { self == .near ? 350 : (self == .normal ? 700 : (self == .far ? 1600 : 4000)) }
    var title: String { self == .near ? L("Near") : (self == .normal ? L("Normal") : (self == .far ? L("Far") : L("Overview"))) }
}

enum VideoAvatarSize: String, CaseIterable, Identifiable {
    case small, normal, large
    var id: String { rawValue }
    /// The largest dimension of the figure as a part of the short side of the picture (as seen from the normal distance of the camera).
    var fraction: Double { self == .small ? 0.023 : (self == .normal ? 0.04 : 0.08) }
    var title: String { self == .small ? L("Small") : (self == .normal ? L("Normal") : L("Large")) }
}

enum VideoAngle: String, CaseIterable, Identifiable {
    case flat, normal, high
    var id: String { rawValue }
    /// Degrees from straight down.
    var tilt: Double { self == .flat ? 80 : (self == .normal ? 72 : 58) }       // flat: the horizon is in the picture
    var title: String { self == .flat ? L("Flat") : (self == .normal ? L("Normal") : L("High")) }
}

enum VideoTurn: String, CaseIterable, Identifiable {
    case slow, normal, fast
    var id: String { rawValue }
    /// Time constant (seconds) in which the map follows a change of the direction.
    var tau: Double { self == .slow ? 3.0 : (self == .normal ? 1.4 : 0.6) }
    var title: String { self == .slow ? L("Slow") : (self == .normal ? L("Normal") : L("Fast")) }
}

enum VideoOrientation: String, CaseIterable, Identifiable {
    case heading, north
    var id: String { rawValue }
    var title: String { self == .heading ? L("Direction of travel") : L("North up") }
}

enum VideoGuidance: String, CaseIterable, Identifiable {
    case tight, drone
    var id: String { rawValue }
    var title: String { self == .tight ? L("Tight") : L("Drone") }
}

enum VideoTrack: String, CaseIterable, Identifiable {
    case always, builds, hidden
    var id: String { rawValue }
    var title: String { self == .always ? L("Always visible") : (self == .builds ? L("Builds up") : L("Not visible")) }
}

enum VideoQuality: String, CaseIterable, Identifiable {
    case preview, final, ultra
    var id: String { rawValue }
    var title: String { self == .preview ? L("Preview (480p, 24 fps)") : (self == .final ? L("High") : L("Very high")) }
    /// Everything but the preview: all tiles in full quality, sun and weather.
    var isHigh: Bool { self != .preview }
}

enum VideoOverview: String, CaseIterable, Identifiable {
    case none, north, heading
    var id: String { rawValue }
    var title: String { self == .none ? L("No") : (self == .north ? L("North") : L("Direction of travel")) }
}

struct VideoSettings {
    var format: VideoFormat = .landscape
    var resolution: VideoResolution = .p1080
    var fps = 30
    var duration = 30.0                   // seconds the figure drives (without holding and flights); see `minDuration` / `defaultDuration`
    var distance: VideoDistance = .normal
    var angle: VideoAngle = .normal
    var turn: VideoTurn = .normal
    var overviewStart: VideoOverview = .heading
    var overviewEnd: VideoOverview = .heading
    var avatar: VideoAvatar = .carSedan
    var avatarColor: VideoColor = .red
    var avatarSize: VideoAvatarSize = .normal
    var quality: VideoQuality = .final
    var orientation: VideoOrientation = .heading
    var guidance: VideoGuidance = .drone
    var track: VideoTrack = .always
    var sunStart: VideoSun = .diffuse, sunEnd: VideoSun = .diffuse
    var cloudStart: VideoCloud = .clear, cloudEnd: VideoCloud = .clear

    /// 720p, 1080p, 2160p: the short side of the picture.
    var size: CGSize {
        let short = quality == .preview ? 480.0 : Double(resolution.rawValue), long = (short * 16 / 9 / 2).rounded() * 2      // a preview is always drawn small (480p)
        return format == .landscape ? CGSize(width: long, height: short) : CGSize(width: short, height: long)
    }
    var aspect: Double { Double(size.width / size.height) }
    /// The size of the figure in metres: it keeps its size on the map, so it grows and shrinks with the zoom.
    func avatarMeters(base: Double) -> Double {
        avatarSize.fraction * Double(min(size.width, size.height)) / Double(size.height) * base * 2 * tan(fov * .pi / 360)
    }
    /// Vertical field of view of the camera.
    var fov: Double { format == .landscape ? 45 : 55 }
    var bitrate: Int {
        let base: Double = quality == .preview ? 4e6 : (resolution == .p720 ? 8e6 : (resolution == .p1080 ? 16e6 : 45e6))
        return Int(base * Double(fps) / 30)
    }
}

// MARK: the route as a path in metres

struct RoutePath {
    let origin: (mx: Double, my: Double)         // centre of the route (Mercator)
    let k: Double                                 // metres per Mercator unit there
    let xs: [Double], zs: [Double], cum: [Double] // east, south, distance along the route (metres, from the origin)
    let speedFactor: [Double]                     // per point: how fast the figure drives there (curves slow it down, straights speed it up; on average 1)
    var length: Double { cum.last ?? 0 }

    init?(file: GPXFile) {
        var pts: [(Double, Double)] = []
        for seg in file.segments { var i = 0; while i + 1 < seg.count { pts.append((seg[i], seg[i + 1])); i += 2 } }
        guard pts.count >= 2 else { return nil }
        let minX = pts.map { $0.0 }.min()!, maxX = pts.map { $0.0 }.max()!, minY = pts.map { $0.1 }.min()!, maxY = pts.map { $0.1 }.max()!
        origin = ((minX + maxX) / 2, (minY + maxY) / 2)
        k = Terrain3DGeo.metersPerUnit(my: origin.my)
        var raw: [(Double, Double)] = []
        for p in pts {
            let q = ((p.0 - origin.mx) * k, (p.1 - origin.my) * k)
            if let l = raw.last, hypot(q.0 - l.0, q.1 - l.1) < 0.5 { continue }
            raw.append(q)
        }
        guard raw.count >= 2 else { return nil }
        var c = [0.0]
        for i in 1..<raw.count { c.append(c[i - 1] + hypot(raw[i].0 - raw[i - 1].0, raw[i].1 - raw[i - 1].1)) }
        let total = c.last!
        guard total > 20 else { return nil }
        // evenly spaced points
        let step = min(100, max(1.5, total / 6000))
        let n = Int(total / step) + 1
        var rx: [Double] = [], rz: [Double] = [], rc: [Double] = []
        var j = 0
        for i in 0..<n {
            let s = min(total, Double(i) * step)
            while j < raw.count - 2, c[j + 1] < s { j += 1 }
            let span = c[j + 1] - c[j], t = span > 0 ? (s - c[j]) / span : 0
            rx.append(raw[j].0 + (raw[j + 1].0 - raw[j].0) * t); rz.append(raw[j].1 + (raw[j + 1].1 - raw[j].1) * t); rc.append(s)
        }
        if rc.last! < total { rx.append(raw.last!.0); rz.append(raw.last!.1); rc.append(total) }
        xs = rx; zs = rz; cum = rc
        speedFactor = Self.speedFactors(xs: rx, zs: rz, cum: rc)
    }

    /// Speed of the figure along the route: up to 25 % faster on long straight parts with few, flat curves, up to 25 % slower where there are
    /// many curves with large angles. Measured as the sum of the changes of direction (degrees per 100 m) in the surroundings of each point.
    private static func speedFactors(xs: [Double], zs: [Double], cum: [Double]) -> [Double] {
        let L = cum.last ?? 0
        let h = max(25, L / 3000)                                              // spacing of the samples (metres): small wiggles of the GPS are not curves
        let m = Int(L / h) + 2
        var sx = [Double](repeating: 0, count: m), sz = sx
        var j = 0
        for i in 0..<m {
            let s = min(L, Double(i) * h)
            while j < cum.count - 2, cum[j + 1] < s { j += 1 }
            let span = cum[j + 1] - cum[j], t = span > 0 ? (s - cum[j]) / span : 0
            sx[i] = xs[j] + (xs[j + 1] - xs[j]) * t; sz[i] = zs[j] + (zs[j + 1] - zs[j]) * t
        }
        var turn = [Double](repeating: 0, count: m)
        var prev: Double?
        for i in 0..<(m - 1) {
            let dx = sx[i + 1] - sx[i], dz = sz[i + 1] - sz[i]
            guard hypot(dx, dz) > 0.5 else { continue }
            let th = atan2(dx, -dz)
            if let p = prev {
                var d = th - p; while d > .pi { d -= 2 * .pi }; while d < -.pi { d += 2 * .pi }
                let deg = abs(d) * 180 / .pi
                turn[i] = deg < 2 ? 0 : min(deg, 120)
            }
            prev = th
        }
        var acc = [Double](repeating: 0, count: m + 1)
        for i in 0..<m { acc[i + 1] = acc[i] + turn[i] }
        let w = max(2, Int(min(4000, max(400, L / 15)) / h))
        var f = [Double](repeating: 1, count: m)
        for i in 0..<m {
            let a = max(0, i - w), b = min(m, i + w + 1)
            let degPer100 = (acc[b] - acc[a]) / (Double(b - a) * h) * 100
            let c = min(1, max(0, (degPer100 - 2) / 18))                         // 2°/100 m: straight on, 20°/100 m: very winding
            f[i] = 1.25 - 0.5 * c
        }
        var g = f                                                              // smoothing
        let sw = max(1, w / 2)
        for i in 0..<m {
            let a = max(0, i - sw), b = min(m - 1, i + sw)
            var sum = 0.0; for k in a...b { sum += f[k] }
            g[i] = sum / Double(b - a + 1)
        }
        // The factors only share the time out along the route: on average (over the time) they are 1, so a winding route does not
        // make the film longer and a straight one does not make it shorter. The length of the film is set by the route duration alone.
        let raw = cum.map { g[min(m - 1, Int($0 / h))] }
        var time = 0.0
        for i in 1..<cum.count { time += (cum[i] - cum[i - 1]) / raw[i - 1] }
        let norm = time > 0 && L > 0 ? time / L : 1
        return raw.map { $0 * norm }
    }

    func speedFactor(at s: Double) -> Double {
        let s = min(max(s, 0), length)
        var lo = 0, hi = cum.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if cum[m] <= s { lo = m } else { hi = m } }
        return speedFactor[lo]
    }

    func position(at s: Double) -> (x: Double, z: Double) {
        let s = min(max(s, 0), length)
        var lo = 0, hi = cum.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if cum[m] <= s { lo = m } else { hi = m } }
        let span = cum[hi] - cum[lo], t = span > 0 ? (s - cum[lo]) / span : 0
        return (xs[lo] + (xs[hi] - xs[lo]) * t, zs[lo] + (zs[hi] - zs[lo]) * t)
    }

    /// Direction of travel around `s` (radians, clockwise from north), taken over `window` metres before and after.
    func heading(at s: Double, window w: Double) -> Double {
        var a = position(at: s - w), b = position(at: s + w)
        var ww = w
        while hypot(b.x - a.x, b.z - a.z) < 1, ww < length { ww *= 2; a = position(at: s - ww); b = position(at: s + ww) }
        return atan2(b.x - a.x, -(b.z - a.z))
    }

    func mercator(x: Double, z: Double) -> (mx: Double, my: Double) { (origin.mx + x / k, origin.my + z / k) }

    /// Direction of the main axis of the route, from the start towards the end (compass angle in radians).
    var mainDirection: Double {
        let n = Double(xs.count)
        let mx = xs.reduce(0, +) / n, mz = zs.reduce(0, +) / n
        var sxx = 0.0, szz = 0.0, sxz = 0.0
        for i in xs.indices { let dx = xs[i] - mx, dz = zs[i] - mz; sxx += dx * dx; szz += dz * dz; sxz += dx * dz }
        let psi = 0.5 * atan2(2 * sxz, sxx - szz)
        var dx = cos(psi), dz = sin(psi)
        if dx * (xs.last! - xs[0]) + dz * (zs.last! - zs[0]) < 0 { dx = -dx; dz = -dz }
        return atan2(dx, -dz)
    }
}

// MARK: the camera plan

/// The camera looks at (tx, tz) (metres around the origin of the route) from `dist` metres, `tilt` radians from straight down, towards `az`.
struct VideoPose {
    var tx: Double, tz: Double
    var az: Double
    var tilt: Double
    var dist: Double
    var avatar: (x: Double, z: Double)
    var avatarAz = 0.0                    // the direction the figure looks to
    var progress = 0.0                    // 0 … 1: how far along the route (for sun and clouds)
    var drive = 1.0                       // 1 while the figure drives, 0 in the overview, between them during the flights
}

final class VideoPlan {
    static let holdSeconds = 1.0, flySeconds = 4.0
    let fps: Int
    private(set) var poses: [VideoPose] = []
    private(set) var baseDistance = 0.0
    var frameCount: Int { poses.count }
    var duration: Double { Double(poses.count) / Double(fps) }

    private static func smooth(_ x: Double) -> Double { let t = min(1, max(0, x)); return t * t * t * (t * (t * 6 - 15) + 10) }
    private static func wrap(_ a: Double) -> Double { var r = a.truncatingRemainder(dividingBy: 2 * .pi); if r > .pi { r -= 2 * .pi } else if r < -.pi { r += 2 * .pi }; return r }

    /// Length of the part of the film in which the point moves (seconds).
    static func driveSeconds(length: Double, _ s: VideoSettings) -> Double {
        max(1, s.duration)
    }

    /// The shortest accepted driving time (whole seconds): route length in km divided by 10 s, but never below 5 s.
    static func minDuration(length: Double) -> Double { max(5, (length / 1000 / 10).rounded(.up)) }

    /// The suggested driving time (seconds): half the route length in km, rounded down to whole tens (but not below the minimum).
    static func defaultDuration(length: Double) -> Double { max(minDuration(length: length), (length / 1000 / 2 / 10).rounded(.down) * 10) }

    /// The camera distance in metres: for very long (and therefore fast) routes it grows, so that the picture does not rush by.
    static func baseDistance(length: Double, _ s: VideoSettings) -> Double {
        max(s.distance.meters, length / driveSeconds(length: length, s) * 1.25 / 0.5)
    }

    /// Length of the film (seconds) for that route: the figure drives faster on straight parts and slower in curves.
    static func estimate(path: RoutePath, _ s: VideoSettings) -> Double {
        let base = path.length / driveSeconds(length: path.length, s)
        var t = 0.0
        for i in 1..<path.cum.count { t += (path.cum[i] - path.cum[i - 1]) / (base * path.speedFactor[i - 1]) }
        return 2 * holdSeconds + t
            + (s.overviewStart != .none ? flySeconds : 0) + (s.overviewEnd != .none ? flySeconds : 0)
    }

    /// A pose on the flight between the overview (u = 0) and the drive (u = 1): the camera aims at the point where the figure stands
    /// (start or end of the route) almost all the time, so that this point stays in the middle of the picture.
    private static func fly(_ ov: VideoPose, _ dr: VideoPose, u: Double, avatar: (x: Double, z: Double), avatarAz: Double) -> VideoPose {
        let e = smooth(u), w1 = smooth(min(1, u / 0.3))
        let bx = ov.tx + (avatar.x - ov.tx) * w1, bz = ov.tz + (avatar.z - ov.tz) * w1
        var p = VideoPose(tx: bx + (dr.tx - avatar.x) * e, tz: bz + (dr.tz - avatar.z) * e, az: ov.az + wrap(dr.az - ov.az) * e,
                          tilt: ov.tilt + (dr.tilt - ov.tilt) * e, dist: exp(log(ov.dist) + (log(dr.dist) - log(ov.dist)) * e), avatar: avatar, avatarAz: avatarAz)
        p.progress = dr.progress
        p.drive = e
        return p
    }

    /// The camera that shows the whole route from 45° above, turned towards `az`.
    private static func overview(_ path: RoutePath, az: Double, _ s: VideoSettings) -> VideoPose {
        let tl = 45.0 * .pi / 180
        let step = max(1, path.xs.count / 500)
        var uv: [(Double, Double)] = []
        for i in stride(from: 0, to: path.xs.count, by: step) {
            uv.append((path.xs[i] * cos(az) + path.zs[i] * sin(az), path.xs[i] * sin(az) - path.zs[i] * cos(az)))
        }
        uv.append((path.xs.last! * cos(az) + path.zs.last! * sin(az), path.xs.last! * sin(az) - path.zs.last! * cos(az)))
        let umin = uv.map { $0.0 }.min()!, umax = uv.map { $0.0 }.max()!
        let fmin = uv.map { $0.1 }.min()!, fmax = uv.map { $0.1 }.max()!
        let tanV = tan(s.fov * .pi / 360), tanH = tanV * s.aspect
        let uc = (umin + umax) / 2
        var fc = (fmin + fmax) / 2
        // the smallest distance at which all points are inside the picture (with some margin), the view centred on the route
        var d = 1000.0
        for _ in 0..<4 {
            func fits(_ dist: Double) -> (Bool, Double, Double) {
                var ok = true, lo = 9.0, hi = -9.0
                for p in uv {
                    let f = p.1 - fc, depth = dist + f * sin(tl)
                    if depth < 1 { return (false, lo, hi) }
                    let nx = (p.0 - uc) / (depth * tanH), ny = f * cos(tl) / (depth * tanV)
                    if abs(nx) > 0.82 || abs(ny) > 0.82 { ok = false }
                    lo = min(lo, ny); hi = max(hi, ny)
                }
                return (ok, lo, hi)
            }
            var a = 30.0, b = 8_000_000.0
            for _ in 0..<60 { let m = (a + b) / 2; if fits(m).0 { b = m } else { a = m } }
            d = b
            let r = fits(d)
            fc += (r.1 + r.2) / 2 * d / cos(tl) * 0.7
        }
        return VideoPose(tx: uc * cos(az) + fc * sin(az), tz: uc * sin(az) - fc * cos(az), az: az, tilt: tl, dist: d, avatar: (0, 0))
    }

    private static func overviewAzimuth(_ mode: VideoOverview, _ path: RoutePath, _ s: VideoSettings) -> Double {
        switch mode {
        case .none, .north: return 0
        case .heading where s.orientation == .north: return 0                         // north up all the time
        case .heading: return s.format == .landscape ? path.mainDirection - .pi / 2 : path.mainDirection      // the route lies across / upright in the picture
        }
    }

    init(path: RoutePath, settings s: VideoSettings) {
        fps = s.fps
        let fpsD = Double(s.fps), dt = 1 / fpsD
        let L = path.length
        let d = Self.baseDistance(length: L, s), tl = s.angle.tilt * .pi / 180
        baseDistance = d
        let driveT = Self.driveSeconds(length: L, s)
        let speed = L / driveT
        // the figure drives with the mean speed of the setting, faster on straight parts and slower in curves; slowly at first and at the end
        let rampT = max(1, min(1.5, driveT / 4))
        var sList: [Double] = [0]
        do {
            var pos = 0.0, tt = 0.0
            while pos < L, sList.count < Int(1800 * fpsD) {
                let rem = L - pos
                let r = min(0.04 + 0.96 * Self.smooth(tt / rampT), 0.3 + 0.7 * Self.smooth(rem / (speed * rampT)))      // the end is not crept up on
                pos += speed * path.speedFactor(at: pos) * r * dt; tt += dt
                if L - pos < speed * dt * 0.3 { pos = L }
                sList.append(min(pos, L))
            }
        }
        let n = max(2, sList.count)
        let ahead = 0.35 * d * sin(tl)                                       // the camera looks a little ahead of the point
        let window = 0.8 * d
        let omega = max(1.6, 2 * speed * 1.25 / (0.4 * d))                          // the rubber band: the camera lags behind by about 0.4 distances
        let az0 = path.heading(at: 0, window: window)
        var az = az0
        var tx = path.position(at: 0).x + sin(az) * ahead, tz = path.position(at: 0).z - cos(az) * ahead
        var vx = 0.0, vz = 0.0
        var drive: [VideoPose] = []
        var avatarAz = path.heading(at: 0, window: max(10, 0.04 * d))
        var prevS = 0.0
        var prevTarget = az0
        var calm = 0.0                                                       // 1 while the route goes straight on for a longer time
        for i in 0..<n {
            let sPos = sList[min(i, sList.count - 1)]
            let a = path.position(at: sPos)
            let target = path.heading(at: sPos, window: window)
            az += Self.wrap(target - az) * (1 - exp(-dt / s.turn.tau))             // the map turns after the direction of travel
            let ix = a.x + sin(az) * ahead, iz = a.z - cos(az) * ahead
            // critically damped spring
            let e = exp(-omega * dt)
            let dx = tx - ix, ax = vx + omega * dx
            tx = ix + (dx + ax * dt) * e; vx = (vx - omega * ax * dt) * e
            let dz = tz - iz, az2 = vz + omega * dz
            tz = iz + (dz + az2 * dt) * e; vz = (vz - omega * az2 * dt) * e
            // the figure looks along the route, with a little delay
            // (the smoothing is spatial: at high speed the time constant shrinks, otherwise the figure would lag behind and drive sideways)
            let v = (sPos - prevS) / dt; prevS = sPos
            let tauA = max(1.5 * dt, min(0.35, 0.02 * d / max(v, 1)))
            avatarAz += Self.wrap(path.heading(at: sPos, window: max(10, 0.04 * d)) - avatarAz) * (1 - exp(-dt / tauA))
            // on a long straight the camera swings gently from side to side and changes its distance a little (nothing hectic)
            let rate = abs(Self.wrap(target - prevTarget)) / dt
            prevTarget = target
            calm += (max(0, min(1, 1 - rate / 0.12)) - calm) * (1 - exp(-dt / 2.5))
            let t = Double(i) * dt
            let azOff = 0.26 * calm * sin(2 * .pi * t / 17 + 0.6)
            let distMul = 1 + 0.16 * calm * sin(2 * .pi * t / 11.5 + 1.9)
            let tiltOff = 0.05 * calm * sin(2 * .pi * t / 14 + 3.1)
            var pose = VideoPose(tx: tx, tz: tz, az: s.orientation == .north ? 0 : az + azOff, tilt: tl + tiltOff, dist: d * distMul, avatar: a, avatarAz: avatarAz)
            pose.progress = sPos / max(1, L)
            drive.append(pose)
        }
        // the film
        let hold = Int(Self.holdSeconds * fpsD), fly = Int(Self.flySeconds * fpsD)
        let first = drive[0], last = drive[n - 1]
        var out: [VideoPose] = []
        if s.overviewStart != .none {
            var o = Self.overview(path, az: Self.overviewAzimuth(s.overviewStart, path, s), s); o.avatar = first.avatar; o.avatarAz = first.avatarAz; o.progress = first.progress; o.drive = 0
            for _ in 0..<hold { out.append(o) }
            for i in 0..<fly { out.append(Self.fly(o, first, u: Double(i + 1) / Double(fly), avatar: first.avatar, avatarAz: first.avatarAz)) }
        } else {
            for _ in 0..<hold { out.append(first) }
        }
        out += drive
        if s.overviewEnd != .none {
            var o = Self.overview(path, az: Self.overviewAzimuth(s.overviewEnd, path, s), s); o.avatar = last.avatar; o.avatarAz = last.avatarAz; o.progress = last.progress; o.drive = 0
            for i in 0..<fly { out.append(Self.fly(o, last, u: 1 - Double(i + 1) / Double(fly), avatar: last.avatar, avatarAz: last.avatarAz)) }
            for _ in 0..<hold { out.append(o) }
        } else {
            for _ in 0..<hold { out.append(last) }
        }
        poses = out

    }
}
