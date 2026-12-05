import Foundation

/// One picture of the drone flight: where the camera is and where it looks (metres around the origin of the route, heights in metres).
struct DroneShot {
    var eye: (x: Double, z: Double, y: Double)
    var target: (x: Double, z: Double, y: Double)
    var dist: Double
}

/// The drone pilot of the film. Before the first picture it looks at the whole route and the landscape and plans the flight.
/// For every moment it rates all directions around the figure (and three distances): how high would the drone have to climb there
/// to see the figure over the mountains, how far is it from the view behind the figure. Then it links these moments into one calm
/// flight (dynamic programming over the whole film, the turning of the drone costs too). So it swings around a mountain on the side
/// where the view is free (also against the turn of the figure, over open water for example), comes closer when a ridge is in the way,
/// and rises and sinks smoothly over hills, in time before it gets there and at a limited speed. When the figure disappears only for
/// a moment (behind a ridge, in a tunnel) the drone does not shoot up into the sky. Small, never quite perfect movements make it human.
enum DronePilot {
    /// The heights of the landscape around the route, for the planning (water surfaces at 0).
    static func ground(path: RoutePath, margin: Double) async -> TerrainGrid? {
        let minX = path.xs.min()!, maxX = path.xs.max()!, minZ = path.zs.min()!, maxZ = path.zs.max()!
        let c = path.mercator(x: (minX + maxX) / 2, z: (minZ + maxZ) / 2)
        let halfM = max(maxX - minX, maxZ - minZ) / 2 + margin
        return await TerrainTiles.shared.grid(cmx: c.mx, cmy: c.my, half: halfM / path.k, n: 2049, k: path.k, maxWide: 16)?.flooredAtSeaLevel()
    }

    private static func wrap(_ a: Double) -> Double { var r = a.truncatingRemainder(dividingBy: 2 * .pi); if r > .pi { r -= 2 * .pi } else if r < -.pi { r += 2 * .pi }; return r }

    /// Smoothing without delay (Gaussian, `sigma` in samples).
    static func gauss(_ a: [Double], _ sigma: Double) -> [Double] {
        guard sigma > 0.3, a.count > 2 else { return a }
        let r = Int(ceil(3 * sigma)), n = a.count
        let w = (-r...r).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        var out = a
        for i in 0..<n {
            var s = 0.0, ws = 0.0
            for j in -r...r { let k = min(n - 1, max(0, i + j)); s += a[k] * w[j + r]; ws += w[j + r] }
            out[i] = s / ws
        }
        return out
    }

    /// The largest value in the window from `back` samples before to `ahead` samples after.
    static func maxFilter(_ a: [Double], back: Int, ahead: Int) -> [Double] {
        let n = a.count
        var out = a
        for i in 0..<n {
            var m = -Double.infinity
            for j in max(0, i - back)...min(n - 1, i + ahead) { m = max(m, a[j]) }
            out[i] = m
        }
        return out
    }

    /// The smallest value in the window from `back` samples before to `ahead` samples after.
    static func minFilter(_ a: [Double], back: Int, ahead: Int) -> [Double] { maxFilter(a.map { -$0 }, back: back, ahead: ahead).map { -$0 } }

    static func plan(poses: [VideoPose], path: RoutePath, fps: Int, lockNorth: Bool, avatarSize: Double, ground: TerrainGrid?) -> [DroneShot] {
        let n = poses.count
        let fpsD = Double(fps), dt = 1 / fpsD
        let cellM = ground.map { 2 * $0.half * $0.k / Double($0.n - 1) } ?? 30
        func H(_ x: Double, _ z: Double) -> Double {
            guard let g = ground else { return 0 }
            return g.height(mx: path.origin.mx + x / path.k, my: path.origin.my + z / path.k)
        }
        let avH = max(1.5, 0.35 * avatarSize)                              // the height on the figure that must be seen

        /// How high the camera at `e` must fly. hard: above the ground under it and free in front of it (it never flies into the landscape);
        /// soft: besides, the figure at `av` (height yAv) is seen over the landscape and the middle of the picture (target `t`, height yT)
        /// is not a mountainside.
        func need(_ e: (x: Double, z: Double), av: (x: Double, z: Double), yAv: Double, t: (x: Double, z: Double), yT: Double, clear: Double) -> (hard: Double, soft: Double) {
            var hard = H(e.x, e.z) + clear
            for fr in [0.06, 0.12, 0.18, 0.24] {
                let g = H(e.x + (t.x - e.x) * fr, e.z + (t.z - e.z) * fr) + 0.5 * clear * (1 - fr)
                hard = max(hard, (g - fr * yT) / (1 - fr))
            }
            var soft = hard
            let m = min(40, max(12, Int(hypot(av.x - e.x, av.z - e.z) / cellM)))
            for i in 1...m {                                               // the line of sight to the figure (the last bit is the road it stands on)
                let fr = 0.92 * Double(i) / Double(m)
                let g = H(e.x + (av.x - e.x) * fr, e.z + (av.z - e.z) * fr) + 0.5 * clear * (1 - fr) + 1
                soft = max(soft, (g - fr * yAv) / (1 - fr))
            }
            for fr in stride(from: 0.3, through: 0.67, by: 0.12) {
                let g = H(e.x + (t.x - e.x) * fr, e.z + (t.z - e.z) * fr) + 0.5 * clear * (1 - fr)
                soft = max(soft, (g - fr * yT) / (1 - fr))
            }
            return (hard, soft)
        }
        /// How much of the picture is blocked by landscape in the foreground (a mountain right beside or in front of the drone): 0 = a free view,
        /// 1 = everywhere across the picture, the part between the figure and the horizon is covered by near mountains. Measured in nine
        /// columns across the width of the picture (camera at `e`, height yE, looking towards `phi`): in every column the highest
        /// landscape between the camera and the depth of the figure, seen as an angle above or below the line of sight to the figure.
        func crowd(_ e: (x: Double, z: Double), yE: Double, phi: Double, av: (x: Double, z: Double), yAv: Double) -> Double {
            let L = hypot(av.x - e.x, av.z - e.z)
            guard L > 1 else { return 0 }
            let thA = atan2(yAv - yE, L)                                      // the figure (below the horizon)
            guard thA < -0.01 else { return 0 }
            var sum = 0.0, n = 0.0
            for a in [-0.6, -0.45, -0.3, -0.15, 0, 0.15, 0.3, 0.45, 0.6] {       // the width of the picture (±34°)
                let dir = phi + a, ca = cos(a)
                var near = -Double.pi / 2
                var dist = max(25, 0.01 * L)
                while dist < 0.85 * L / ca {                                  // the foreground only: mountains behind the figure are a fine backdrop
                    let g = H(e.x + sin(dir) * dist, e.z - cos(dir) * dist)
                    near = max(near, atan2(g - yE, dist))
                    dist *= 1.3
                }
                let w = 1.0 - 0.5 * abs(a)                                   // the middle of the picture counts more
                sum += w * min(1, max(0, (near - thA) / -thA)); n += w
            }
            return sum / n
        }
        /// How close the landscape around the drone comes to its height (it flies along a mountain flank instead of in the open):
        /// 0 = open space (water, a wide valley), 1 = mountains as high as the drone all around, close by.
        func nearness(_ e: (x: Double, z: Double), yE: Double, road: Double, b: Double) -> Double {
            let hc = max(10, yE - road)                                       // the height of the drone above the road
            var sum = 0.0, n = 0.0
            for i in 0..<12 {
                let a = Double(i) * .pi / 6
                for (rf, w) in [(0.12, 1.0), (0.25, 0.8), (0.45, 0.5)] {
                    let rr = rf * b
                    let g = H(e.x + sin(a) * rr, e.z - cos(a) * rr)
                    sum += w * min(1, max(0, (g - road - 0.15 * hc) / (0.85 * hc))); n += w      // road level, water: 0; as high as the drone: 1
                }
            }
            return sum / n
        }
        /// How much of the route just before and after the figure is hidden behind the landscape, seen from the camera at `e` (height yE):
        /// 0 = all of it is seen, 1 = none. `sAv`: the position of the figure along the route (metres), `b`: the horizontal camera distance.
        func routeHidden(_ e: (x: Double, z: Double), yE: Double, sAv: Double, b: Double) -> Double {
            var hid = 0.0, n = 0.0
            for (o, w) in [(-0.45, 0.7), (-0.3, 1.0), (-0.15, 1.0), (0.15, 1.0), (0.3, 1.0), (0.45, 0.7)] {
                let q = path.position(at: sAv + o * b)
                let gq = H(q.x, q.z) + 3
                let m = 14
                var blocked = 0.0
                for i in 1..<m {
                    let fr = Double(i) / Double(m) * 0.94
                    let g = H(e.x + (q.x - e.x) * fr, e.z + (q.z - e.z) * fr)
                    let line = yE + (gq - yE) * fr
                    blocked = max(blocked, min(1, max(0, (g - line) / 25)))
                }
                hid += w * blocked; n += w
            }
            return hid / n
        }
        /// To see the figure the drone climbs at most this far above its normal height (in camera distances). Where that is not enough
        /// (a tunnel, a deep gorge) it accepts that the figure is hidden for a moment instead of shooting up into the sky.
        let capRel = 0.5

        // the figure, smoothed without delay, and the ground under it
        let axs = gauss(poses.map { $0.avatar.x }, 0.3 * fpsD), azs = gauss(poses.map { $0.avatar.z }, 0.3 * fpsD)
        let gAv = poses.map { H($0.avatar.x, $0.avatar.z) }
        // the height of the road: short bumps (a tunnel, where the ground is the mountain above it) are left out
        let wT = Int(0.8 * fpsD)
        let gRef = gauss(maxFilter(minFilter(gAv, back: wT, ahead: wT), back: wT, ahead: wT), 0.6 * fpsD)
        let gTp = gauss(poses.map { H($0.tx, $0.tz) }, 0.5 * fpsD)        // ground under the target of the plain camera (overview, flights)
        func plainY(_ f: Int) -> Double { gTp[f] + poses[f].dist * cos(poses[f].tilt) }

        // the drone is never quite still: small movements of the pilot
        func wobAz(_ t: Double) -> Double { lockNorth ? 0 : 0.05 * sin(2 * .pi * t / 9.3 + 0.9) + 0.03 * sin(2 * .pi * t / 14.1 + 2.4) + 0.015 * sin(2 * .pi * t / 5.3 + 4.1) }
        func wobDist(_ t: Double) -> Double { 1 + 0.04 * sin(2 * .pi * t / 6.7 + 3.3) }
        func wobTilt(_ t: Double) -> Double { 0.025 * sin(2 * .pi * t / 9.1 + 1.1) }

        /// Where the camera looks: a little beyond the figure (seen from the camera) and a little ahead in the direction of travel.
        func aim(_ f: Int, phi: Double, d: Double, tl: Double) -> (x: Double, z: Double) {
            let b = d * sin(tl), lead = poses[f].az
            return (axs[f] + sin(phi) * 0.25 * b + sin(lead) * 0.12 * b, azs[f] - cos(phi) * 0.25 * b - cos(lead) * 0.12 * b)
        }

        // the drive: the figure moves (weight 1); before and after it the camera flies from and to the overview
        guard let f0 = poses.firstIndex(where: { $0.drive > 0.999 }), let f1 = poses.lastIndex(where: { $0.drive > 0.999 }), f1 > f0 else {
            return (0..<n).map { f in
                let p = poses[f], b = p.dist * sin(p.tilt)
                return DroneShot(eye: (p.tx - sin(p.az) * b, p.tz + cos(p.az) * b, plainY(f)), target: (p.tx, p.tz, gTp[f]), dist: p.dist)
            }
        }

        // --- the plan: states = direction of the camera (72 × 5°, all around) × distance (3), steps of 0.2 s
        let NA = lockNorth ? 1 : 72, scales = [0.78, 1.0, 1.28], NR = scales.count, S = NA * NR
        let stepA = 2 * Double.pi / Double(NA), step = 0.2
        let K = max(2, Int(Double(f1 - f0) * dt / step) + 1)
        func frame(_ k: Int) -> Int { min(f1, f0 + Int((Double(k) * step * fpsD).rounded())) }
        let wVis = 50.0        // climbing (in camera distances, squared) to see the figure: swinging round a mountain is better
        let wHidden = 25.0     // the figure stays hidden even after climbing
        let wDev = 3.0         // away from the view behind the figure (side: half, front: full)
        let wCrowd = 20.0      // mountains in the foreground that fill the picture: the drone looks for the free side (over water, a valley)
        let wNear = 22.0       // the drone flies close to a mountain flank: in the open it is better
        let wRoute = 20.0      // the road just before and after the figure disappears behind the landscape
        let wScale = 3.0       // nearer or farther than the set distance
        let wVel = 1.5, om0 = 0.5                                          // turning of the drone around the figure (rad/s)
        let wScaleChange = 0.4, wStart = 6.0
        let maxA = lockNorth ? 0 : 3                                       // at most 75°/s
        var cost = [Double](repeating: 0, count: K * S)
        for k in 0..<K {
            let f = frame(k), p = poses[f]
            let yAv = gAv[f] + avH
            for a in 0..<NA {
                let phi = lockNorth ? p.az : Double(a) * stepA
                let dev = (1 - cos(phi - p.az)) / 2
                for r in 0..<NR {
                    let d = p.dist * scales[r], b = d * sin(p.tilt)
                    let t = aim(f, phi: phi, d: d, tl: p.tilt)
                    let e = (x: t.x - sin(phi) * b, z: t.z + cos(phi) * b)
                    let nd = need(e, av: p.avatar, yAv: yAv, t: t, yT: H(t.x, t.z), clear: max(12, 0.07 * d))
                    let y0 = gRef[f] + d * cos(p.tilt)
                    let hardX = max(0, nd.hard - y0) / d, softX = max(0, nd.soft - y0) / d
                    let used = min(2, max(hardX, min(softX, capRel)))
                    let hidden = softX > capRel ? min(1, (softX - capRel) / 0.6) : 0
                    let cr = crowd(e, yE: y0 + used * d, phi: phi, av: p.avatar, yAv: yAv)
                    let nr = nearness(e, yE: y0, road: gRef[f], b: b)                // at its normal height: climbing over the mountains is no escape
                    let rh = routeHidden(e, yE: y0 + used * d, sAv: p.progress * path.length, b: b)
                    let ls = log(scales[r])
                    cost[k * S + a * NR + r] = step * (wVis * used * used + wHidden * hidden + wDev * dev + wCrowd * cr + wNear * nr + wRoute * rh + wScale * ls * ls)
                }
            }
        }
        let velCost = (-maxA...maxA).map { da -> Double in let w = Double(da) * stepA / step / om0; return wVel * step * w * w }
        var V = (0..<S).map { s in cost[s] + (lockNorth ? 0 : wStart * (1 - cos(Double(s / NR) * stepA - poses[f0].az)) / 2) }
        var back = [Int32](repeating: 0, count: K * S)
        for k in 1..<K {
            var nV = [Double](repeating: .infinity, count: S)
            for a in 0..<NA {
                for r in 0..<NR {
                    var best = Double.infinity, bi = 0
                    for da in -maxA...maxA {
                        let a2 = ((a - da) % NA + NA) % NA
                        for r2 in max(0, r - 1)...min(NR - 1, r + 1) {
                            let s2 = a2 * NR + r2
                            let c = V[s2] + velCost[da + maxA] + (r2 == r ? 0 : wScaleChange)
                            if c < best { best = c; bi = s2 }
                        }
                    }
                    let s = a * NR + r
                    nV[s] = best + cost[k * S + s]; back[k * S + s] = Int32(bi)
                }
            }
            V = nV
        }
        var states = [Int](repeating: 0, count: K)
        states[K - 1] = V.indices.min(by: { V[$0] < V[$1] })!
        for k in stride(from: K - 1, to: 0, by: -1) { states[k - 1] = Int(back[k * S + states[k]]) }

        // the chosen directions as one continuous turn (never more than 75°/s, so the way round is clear)
        var phiK = [Double](repeating: 0, count: K), lsK = phiK
        for k in 0..<K {
            let a = states[k] / NR
            lsK[k] = log(scales[states[k] % NR])
            if lockNorth { phiK[k] = poses[frame(k)].az; continue }
            if k == 0 { phiK[0] = poses[f0].az + wrap(Double(a) * stepA - poses[f0].az); continue }
            var da = a - states[k - 1] / NR
            if da > NA / 2 { da -= NA } else if da < -NA / 2 { da += NA }
            phiK[k] = phiK[k - 1] + Double(da) * stepA
        }
        let m = f1 - f0 + 1
        var phiF = [Double](repeating: 0, count: m), lsF = phiF
        for i in 0..<m {
            let u = Double(i) * dt / step, k = min(K - 2, Int(u)), fr = min(1, u - Double(k))
            phiF[i] = phiK[k] + (phiK[k + 1] - phiK[k]) * fr
            lsF[i] = lsK[k] + (lsK[k + 1] - lsK[k]) * fr
        }
        phiF = gauss(phiF, 0.6 * fpsD)                                     // soft turns, the drone has mass
        lsF = gauss(lsF, 1.0 * fpsD)

        // --- every picture of the drive: position, and the height that clears the landscape
        var eX = [Double](repeating: 0, count: m), eZ = eX, tX = eX, tZ = eX, dd = eX, tilts = eX, phis = eX, yTr = eX
        for i in 0..<m {
            let f = f0 + i, p = poses[f], tSec = Double(f) * dt
            let phi = phiF[i] + wobAz(tSec)
            let d = p.dist * exp(lsF[i]) * wobDist(tSec), tl = p.tilt + wobTilt(tSec), b = d * sin(tl)
            let t = aim(f, phi: phi, d: d, tl: tl)
            phis[i] = phi; dd[i] = d; tilts[i] = tl; tX[i] = t.x; tZ[i] = t.z
            eX[i] = t.x - sin(phi) * b; eZ[i] = t.z + cos(phi) * b
            yTr[i] = H(t.x, t.z)
        }
        let yT = gauss(yTr, 0.5 * fpsD)
        var yDes = [Double](repeating: 0, count: m), floorY = yDes, ySoft = yDes
        for i in 0..<m {
            let f = f0 + i, clear = max(12, 0.07 * dd[i])
            let nd = need((eX[i], eZ[i]), av: poses[f].avatar, yAv: gAv[f] + avH, t: (tX[i], tZ[i]), yT: yT[i], clear: clear)
            let y0 = gRef[f] + dd[i] * cos(tilts[i])
            yDes[i] = max(y0, nd.hard)
            ySoft[i] = min(nd.soft, y0 + capRel * dd[i])
            floorY[i] = nd.hard - 0.5 * clear
        }
        // The figure hidden for less than a second (behind a ridge it passes) is accepted: the pilot does not chase that.
        let wO = Int(0.5 * fpsD)
        let opened = maxFilter(minFilter(ySoft, back: wO, ahead: wO), back: wO, ahead: wO)
        var yUp = (0..<m).map { max(yDes[$0], opened[$0]) }
        // The drone climbs and sinks at a limited speed (in camera distances per second): it starts to climb in time before a hill
        // and sinks slowly after it. Then the corners are rounded.
        let rUp = 0.15, rDown = 0.08
        if m > 1 {
            for i in stride(from: m - 2, through: 0, by: -1) { yUp[i] = max(yUp[i], yUp[i + 1] - rUp * dd[i] * dt) }
            for i in 1..<m { yUp[i] = max(yUp[i], yUp[i - 1] - rDown * dd[i] * dt) }
        }
        yUp = gauss(yUp, 0.4 * fpsD)
        let yEye = (0..<m).map { max(yUp[$0], floorY[$0]) }

        var shots = [DroneShot](repeating: DroneShot(eye: (0, 0, 0), target: (0, 0, 0), dist: 1), count: n)
        for i in 0..<m { shots[f0 + i] = DroneShot(eye: (eX[i], eZ[i], yEye[i]), target: (tX[i], tZ[i], yT[i]), dist: dd[i]) }

        // --- the flights from and to the overview: the plain camera, changing gradually into the drone at the start / end of the drive
        for f in 0..<n where f < f0 || f > f1 {
            let p = poses[f], w = max(0, min(1, p.drive)), j = f < f0 ? 0 : m - 1, pn = poses[f0 + j]
            let dPhi = wrap(phis[j] - pn.az)
            let rs = dd[j] / pn.dist
            let extraY = yEye[j] - plainY(f0 + j), dyT = yT[j] - gTp[f0 + j]
            let phi = p.az + w * dPhi
            let d = p.dist * (1 + w * (rs - 1)), tl = p.tilt + w * (tilts[j] - pn.tilt), b = d * sin(tl)
            let tx = p.tx + w * (tX[j] - pn.tx), tz = p.tz + w * (tZ[j] - pn.tz)
            shots[f] = DroneShot(eye: (tx - sin(phi) * b, tz + cos(phi) * b, plainY(f) + w * extraY), target: (tx, tz, gTp[f] + w * dyT), dist: d)
        }
        return shots
    }
}
