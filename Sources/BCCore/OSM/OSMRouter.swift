import Foundation

/// What the user wants from the route of one profile (set in Settings → Routing).
public struct RoutingOptions {
    public enum Mode: Int { case fast = 0, short = 1, curvy = 2 }
    public var mode: Mode = .fast
    public var avoidFerries = false
    public var avoidTolls = false
    /// Preference per kind of way, indexed by `OSMClass` (1 = as usual, > 1 preferred, < 1 avoided, 0 = never).
    public var classWeight = [Float](repeating: 1, count: 17)
    public var roughSurface: Float = 1         // gravel, dirt, soft ground
    public var cobblestone: Float = 1
    public var markedRoute: Float = 1          // cycle routes for bikes, hiking routes for walkers and runners
    public init() {}
    var maxWeight: Float { max(1, (classWeight + [roughSurface, cobblestone, markedRoute]).max() ?? 1) }
}

/// Finds routes in an `OSMGraph` (A* search). The cost of an edge is its length in metres times a factor that expresses
/// how much the profile likes or dislikes that kind of way; roads that are forbidden for the profile cost infinity.
public final class OSMRouter {
    public let graph: OSMGraph
    private var dist: [Float], stamp: [UInt32], parentArc: [Int32]
    private var epoch: UInt32 = 0
    /// Per profile: the connected piece of the network each node belongs to, and the size of each piece.
    private var components: [RouteProfile: (comp: [Int32], size: [Int32])] = [:]

    private func componentsFor(_ p: RouteProfile) -> (comp: [Int32], size: [Int32]) {
        if let c = components[p] { return c }
        let g = graph, n = g.nodeCount
        var comp = [Int32](repeating: -1, count: n)
        var size: [Int32] = []
        var stack: [Int32] = []
        for s in 0..<n where comp[s] < 0 {
            let id = Int32(size.count)
            var count: Int32 = 0
            comp[s] = id; stack.append(Int32(s))
            while let u = stack.popLast() {
                count += 1
                for q in Int(g.adjStart[Int(u)])..<Int(g.adjStart[Int(u) + 1]) {
                    let arc = g.adj[q]
                    let e = Int(arc >> 1), dir = Int(arc & 1)
                    // reachable in either direction counts as connected
                    let a = g.edgeAttr[e]
                    if OSMRouter.factor(p, a, dir: 0) == .infinity && OSMRouter.factor(p, a, dir: 1) == .infinity { continue }
                    let v = dir == 0 ? g.edgeTo[e] : g.edgeFrom[e]
                    if comp[Int(v)] < 0 { comp[Int(v)] = id; stack.append(v) }
                }
            }
            size.append(count)
        }
        components[p] = (comp, size)
        return (comp, size)
    }

    public let dem: DEMGrid?

    public init(graph: OSMGraph, dem: DEMGrid? = nil) {
        self.graph = graph
        self.dem = dem
        dist = [Float](repeating: .infinity, count: graph.nodeCount)
        stamp = [UInt32](repeating: 0, count: graph.nodeCount)
        parentArc = [Int32](repeating: -1, count: graph.nodeCount)
    }

    // MARK: cost model

    /// Cost factor of one edge for a profile; `.infinity` = not allowed. `dir` 1 = against the way's direction.
    @inline(__always) static func factor(_ p: RouteProfile, _ a: UInt32, dir: Int) -> Float {
        let cls = a & 31, surf = (a >> 5) & 7, ow = (a >> 8) & 3
        let foot = (a >> 10) & 3, bike = (a >> 12) & 3, motor = (a >> 14) & 3
        let sac = (a >> 16) & 7, mtb = (a >> 19) & 7
        let oppBike = (a >> 22) & 1, cyc = (a >> 24) & 3, sidewalk = (a >> 26) & 1, maxs = Float((a >> 28) & 15)
        let blocked = (ow == 1 && dir == 1) || (ow == 2 && dir == 0)
        let bikeRoute = (a >> 23) & 1 == 1, hikeRoute = (a >> 27) & 1 == 1
        if cls == OSMClass.ferry {         // a ferry is as fast as it is: quicker than walking, slower than a car on the road
            switch p {
            case .hiking, .jogging: return foot == 2 ? .infinity : 0.7
            case .roadBike, .touringBike, .mountainBike: return bike == 2 ? .infinity : 0.9
            case .car, .motorcycle: return motor == 2 ? .infinity : 2.0
            }
        }

        switch p {
        case .hiking, .jogging:
            if foot == 2 { return .infinity }
            let run = p == .jogging
            var f: Float
            switch cls {
            case OSMClass.motorway: return .infinity
            case OSMClass.trunk: f = foot == 1 ? 1.5 : 6
            case OSMClass.primary: f = sidewalk == 1 ? 2.0 : 3.0
            case OSMClass.secondary: f = sidewalk == 1 ? 1.5 : 2.0
            case OSMClass.tertiary: f = sidewalk == 1 ? 1.25 : 1.5
            case OSMClass.unclassified: f = 1.2
            case OSMClass.residential: f = 1.0
            case OSMClass.living: f = 1.0
            case OSMClass.service: f = 1.05
            case OSMClass.track: f = 0.9
            case OSMClass.path: f = 0.8
            case OSMClass.footway: f = 0.85
            case OSMClass.cycleway: f = foot == 1 ? 1.0 : 1.15
            case OSMClass.pedestrian: f = 1.0
            case OSMClass.steps: f = run ? 2.5 : 1.3
            case OSMClass.bridleway: f = 0.9
            default: f = 1.5
            }
            if run && surf == OSMSurface.soft { f *= 1.15 }
            if run && surf == OSMSurface.cobble { f *= 1.1 }
            switch sac {
            case 2: f *= run ? 2.0 : 1.15
            case 3: f *= run ? 5.0 : 1.6
            case 4: f *= run ? .infinity : 3.0
            case 5, 6: f *= run ? .infinity : 10.0
            case 7: return .infinity
            default: break
            }
            if hikeRoute { f *= run ? 0.95 : 0.85 }
            return f

        case .roadBike, .touringBike, .mountainBike:
            if bike == 2 { return .infinity }
            if blocked && oppBike == 0 { return .infinity }
            if cls == OSMClass.motorway { return .infinity }
            if cls == OSMClass.trunk && bike != 1 { return .infinity }
            if cls == OSMClass.steps { return .infinity }
            let mt = p == .mountainBike, road = p == .roadBike
            var f: Float
            switch cls {
            case OSMClass.trunk, OSMClass.primary: f = cyc > 0 ? (mt ? 1.5 : 1.0) : (mt ? 3.0 : road ? 1.15 : 2.2)
            case OSMClass.secondary: f = cyc > 0 ? 0.95 : (mt ? 1.8 : road ? 1.15 : 1.7)
            case OSMClass.tertiary: f = mt ? 1.3 : road ? 0.9 : 1.35
            case OSMClass.unclassified: f = mt ? 1.15 : road ? 1.05 : 1.0
            case OSMClass.residential: f = mt ? 1.2 : road ? 1.15 : 1.05
            case OSMClass.living: f = 1.2
            case OSMClass.service: f = mt ? 1.1 : road ? 1.5 : 1.05
            case OSMClass.cycleway: f = mt ? 1.0 : road ? 0.85 : 0.8
            case OSMClass.track:
                if mt { f = surf == OSMSurface.paved ? 0.9 : 0.7 }
                else if road { f = surf == OSMSurface.paved ? 1.2 : surf == OSMSurface.compacted ? 2.0 : surf == OSMSurface.gravel ? 5.0 : surf == OSMSurface.unknown ? 4.0 : 9.0 }
                else { f = surf == OSMSurface.paved ? 1.0 : surf == OSMSurface.compacted ? 1.1 : surf == OSMSurface.gravel ? 1.6 : surf == OSMSurface.unknown ? 1.8 : 3.5 }
            case OSMClass.path:
                if mt { f = surf == OSMSurface.soft ? 0.9 : 0.75 }
                else { f = bike == 1 ? 1.1 : (surf == OSMSurface.paved ? (road ? 1.3 : 1.3) : surf == OSMSurface.compacted && !road ? 1.6 : road ? 6.0 : 3.0) }
            case OSMClass.footway, OSMClass.pedestrian:
                if mt { f = bike == 1 ? 1.2 : 2.0 } else { if bike != 1 { return .infinity }; f = 1.5 }
            case OSMClass.bridleway: f = mt ? 1.0 : (bike == 1 ? 1.5 : 3.0)
            default: f = 1.5
            }
            if bike == 3 { f *= 5 }
            // surface on roads and paths
            if cls != OSMClass.track {
                switch surf {
                case OSMSurface.cobble: f *= mt ? 1.0 : road ? 1.4 : 1.15
                case OSMSurface.compacted: f *= mt ? 1.0 : road ? 1.8 : 1.15
                case OSMSurface.gravel: f *= mt ? 1.05 : road ? 4.0 : 1.5
                case OSMSurface.dirt, OSMSurface.soft: f *= mt ? 1.1 : road ? 6.0 : 2.5
                default: break
                }
            }
            if mt {
                switch mtb {      // mtb:scale + 1
                case 3: f *= 1.3
                case 4: f *= 2.0
                case 5: f *= 4.0
                case 6, 7: f *= 12.0
                default: break
                }
            } else if mtb >= 3 || sac >= 3 { f *= 3 }
            if bikeRoute { f *= mt ? 0.9 : road ? 1.0 : 0.55 }
            return f

        case .car, .motorcycle:
            if motor == 2 || blocked { return .infinity }
            var speed: Float
            switch cls {
            case OSMClass.motorway: speed = 110
            case OSMClass.trunk: speed = 90
            case OSMClass.primary: speed = 70
            case OSMClass.secondary: speed = 60
            case OSMClass.tertiary: speed = 50
            case OSMClass.unclassified: speed = 45
            case OSMClass.residential: speed = 30
            case OSMClass.living: speed = 10
            case OSMClass.service: speed = 20
            case OSMClass.track: speed = motor == 1 ? 20 : 12
            default: return .infinity
            }
            if maxs > 0 { speed = min(speed, maxs * 10 * 0.95) }
            speed = max(speed, 8)
            var f = 50 / speed
            // fast routes use the motorways like a car does (to avoid them: the weight in Settings; for the fun of riding: "winding")
            if cls == OSMClass.residential || cls == OSMClass.living { f *= 1.3 }       // towns avoided
            if cls == OSMClass.track && surf >= OSMSurface.gravel { f *= 2 }
            return f
        }
    }

    /// Cost in metres of one metre of ascent and the credit for one metre of descent. Calibrated against brouter.de on routes
    /// in Baden-Württemberg: BRouter avoids climbs less than the time surcharge of the duration estimate would suggest
    /// (hiking: 7.5 m of walking per metre of climb), so about half of it works best for choosing the way.
    static func climbCost(_ p: RouteProfile) -> (up: Float, down: Float) {
        switch p {
        case .hiking: return (3.0, 0)
        case .jogging: return (5.4, 0)
        case .mountainBike: return (6, 0)
        case .touringBike: return (6, 2)
        case .roadBike: return (5.2, 3)
        case .car, .motorcycle: return (0, 0)
        }
    }

    /// The lowest factor of a profile (for the A* estimate).
    static func minFactor(_ p: RouteProfile, _ o: RoutingOptions) -> Float {
        var m = minFactor(p)
        if o.mode == .curvy { m = min(m, 0.4) }
        return m / o.maxWeight
    }

    /// Applies the user's wishes to the factor of an edge; `.infinity` = never.
    @inline(__always) static func adjust(_ f0: Float, profile p: RouteProfile, attr a: UInt32, flags: UInt8, curv: UInt8, _ o: RoutingOptions) -> Float {
        var f = f0
        let cls = Int(a & 31)
        if o.mode == .short { f = 1 + (f - 1) * 0.3 }
        else if o.mode == .curvy && (p == .motorcycle || p == .car) && cls != Int(OSMClass.ferry) {
            // winding country roads: preferred; federal roads avoided; motorways last
            var c: Float
            switch UInt32(cls) {
            case OSMClass.motorway: c = 4.0
            case OSMClass.trunk: c = 2.2
            case OSMClass.primary: c = 1.7
            case OSMClass.secondary: c = 0.85
            case OSMClass.tertiary: c = 0.8
            case OSMClass.unclassified: c = 0.9
            case OSMClass.residential: c = 2.0
            case OSMClass.living, OSMClass.service: c = 3.0
            default: c = 3.0
            }
            if cls >= Int(OSMClass.primary) && cls <= Int(OSMClass.unclassified) { c *= 1 - 0.45 * min(1, Float(curv) / 60) }
            f = c
        }
        var w = cls < o.classWeight.count ? o.classWeight[cls] : 1
        let surf = (a >> 5) & 7
        if surf >= OSMSurface.gravel && surf != OSMSurface.cobble { w *= o.roughSurface }
        else if surf == OSMSurface.cobble { w *= o.cobblestone }
        let bikeProfile = p == .roadBike || p == .touringBike || p == .mountainBike
        let footProfile = p == .hiking || p == .jogging
        if (bikeProfile && (a >> 23) & 1 == 1) || (footProfile && (a >> 27) & 1 == 1) { w *= o.markedRoute }
        if w <= 0 { return .infinity }
        f /= w
        if cls == Int(OSMClass.ferry) { if o.avoidFerries { f *= 10 } }
        if flags & 1 == 1, o.avoidTolls { f *= 6 }
        return f
    }

    private static func minFactor(_ p: RouteProfile) -> Float {
        switch p {
        case .hiking, .jogging: return 0.8
        case .roadBike: return 0.85 * 0.7          // the credit for descents can take off up to 30 %
        case .touringBike: return 0.8 * 0.7
        case .mountainBike: return 0.7
        case .car: return 0.35
        case .motorcycle: return 0.3
        }
    }

    // MARK: search

    private struct Heap {
        var a: [(Float, Int32)] = []
        var isEmpty: Bool { a.isEmpty }
        mutating func push(_ f: Float, _ n: Int32) {
            a.append((f, n)); var i = a.count - 1
            while i > 0 { let p = (i - 1) / 2; if a[p].0 <= a[i].0 { break }; a.swapAt(p, i); i = p }
        }
        mutating func pop() -> (Float, Int32) {
            let top = a[0]; let last = a.removeLast()
            if !a.isEmpty {
                a[0] = last; var i = 0
                while true {
                    let l = 2 * i + 1, r = l + 1; var m = i
                    if l < a.count && a[l].0 < a[m].0 { m = l }
                    if r < a.count && a[r].0 < a[m].0 { m = r }
                    if m == i { break }; a.swapAt(i, m); i = m
                }
            }
            return top
        }
    }

    public func plan(vias: [(lat: Double, lon: Double)], profile: RouteProfile, options: RoutingOptions = RoutingOptions(),
                     cancelled: () -> Bool = { false }) throws -> RouteResult {
        var result = RouteResult()
        guard vias.count >= 2 else { return result }
        result.viaIndex = [0]
        for leg in 0..<(vias.count - 1) {
            if cancelled() { throw RouteError.cancelled }
            let (pts, len) = try planLeg(vias[leg], vias[leg + 1], profile: profile, options: options, leg: leg, cancelled: cancelled)
            for (i, p) in pts.enumerated() where !(i == 0 && !result.points.isEmpty) { result.points.append(p) }
            result.distance += len
            result.duration += len / (profile.averageSpeed / 3.6)
            result.viaIndex.append(result.points.count - 1)
        }
        if let dem { result.elevations = result.points.map { dem.elevation(lat: $0.lat, lon: $0.lon) } }
        return result
    }

    private func planLeg(_ a: (lat: Double, lon: Double), _ b: (lat: Double, lon: Double), profile: RouteProfile, options o: RoutingOptions, leg: Int,
                         cancelled: () -> Bool) throws -> ([(lat: Double, lon: Double)], Double) {
        let g = graph
        let cc = componentsFor(profile)
        // only edges that the profile may use and that belong to a network of some size (not an isolated scrap)
        let usable: (Int) -> Bool = { e in
            let attr = g.edgeAttr[e]
            guard OSMRouter.factor(profile, attr, dir: 0) < .infinity || OSMRouter.factor(profile, attr, dir: 1) < .infinity else { return false }
            if Int(attr & 31) < o.classWeight.count, o.classWeight[Int(attr & 31)] <= 0 { return false }
            return cc.size[Int(cc.comp[Int(g.edgeFrom[e])])] >= 200
        }
        guard let s = g.snap(lat: a.lat, lon: a.lon, maxMeters: 500, usable: usable) else { throw RouteError.noSnap(leg) }
        guard let t = g.snap(lat: b.lat, lon: b.lon, maxMeters: 500, usable: usable) else { throw RouteError.noSnap(leg + 1) }

        epoch &+= 1
        if epoch == 0 { epoch = 1; for i in 0..<stamp.count { stamp[i] = 0 } }
        let ep = epoch
        let minF = OSMRouter.minFactor(profile, o)
        let tLat = t.lat, tLon = t.lon
        let mx = 111_320.0 * cos(tLat * .pi / 180), my = 111_320.0
        @inline(__always) func h(_ n: Int) -> Float {
            let dy = (Double(g.nodeLat[n]) * 1e-7 - tLat) * my, dx = (Double(g.nodeLon[n]) * 1e-7 - tLon) * mx
            return Float((dx * dx + dy * dy).squareRoot()) * minF
        }
        @inline(__always) func get(_ n: Int) -> Float { stamp[n] == ep ? dist[n] : .infinity }

        let useEle = g.hasElevation
        var climb = OSMRouter.climbCost(profile)
        if o.mode == .short { climb = (climb.up * 0.3, climb.down * 0.3) }
        var heap = Heap()
        func relaxStart(_ n: Int, _ c: Float, _ arc: Int32) {
            if c < get(n) { dist[n] = c; stamp[n] = ep; parentArc[n] = arc; heap.push(c + h(n), Int32(n)) }
        }
        // from the snapped start point to the two ends of its edge
        let se = s.edge
        let flagsAt: (Int) -> UInt8 = { g.edgeFlags.isEmpty ? 0 : g.edgeFlags[$0] }
        let curvAt: (Int) -> UInt8 = { g.edgeCurv.isEmpty ? 0 : g.edgeCurv[$0] }
        func fac(_ e: Int, _ dir: Int) -> Float {
            let f = OSMRouter.factor(profile, g.edgeAttr[e], dir: dir)
            return f == .infinity ? f : OSMRouter.adjust(f, profile: profile, attr: g.edgeAttr[e], flags: flagsAt(e), curv: curvAt(e), o)
        }
        let fwdS = fac(se, 0), bwdS = fac(se, 1)
        if bwdS < .infinity { relaxStart(Int(g.edgeFrom[se]), Float(s.alongFrom) * bwdS, Int32(-2 - 2 * 0)) }          // towards the start node: against the way
        if fwdS < .infinity { relaxStart(Int(g.edgeTo[se]), Float(s.alongTo) * fwdS, Int32(-3)) }                     // towards the end node
        // to the snapped end point
        let te = t.edge
        let fwdT = fac(te, 0), bwdT = fac(te, 1)
        var finish: [Int: (cost: Float, fromSide: Bool)] = [:]      // node -> cost of the last piece, and whether it comes from the edge's start node
        if fwdT < .infinity { finish[Int(g.edgeFrom[te])] = (Float(t.alongFrom) * fwdT, true) }
        if bwdT < .infinity { finish[Int(g.edgeTo[te])] = (Float(t.alongTo) * bwdT, false) }

        // start and end on the same edge: direct
        var best = Float.infinity
        var bestNode = -1
        var direct = false
        if se == te {
            if t.alongFrom >= s.alongFrom, fwdS < .infinity { best = Float(t.alongFrom - s.alongFrom) * fwdS; direct = true }
            else if t.alongFrom < s.alongFrom, bwdS < .infinity { best = Float(s.alongFrom - t.alongFrom) * bwdS; direct = true }
        }

        var expanded = 0
        while !heap.isEmpty {
            let (f, un) = heap.pop()
            let u = Int(un)
            if f >= best { break }
            if f - h(u) > get(u) + max(0.5, f * 2e-6) { continue }          // an outdated entry (a shorter way to u was found later)
            expanded += 1
            if expanded & 0x3fff == 0, cancelled() { throw RouteError.cancelled }
            let du = get(u)
            if let fin = finish[u], du + fin.cost < best { best = du + fin.cost; bestNode = u; direct = false }
            for q in Int(g.adjStart[u])..<Int(g.adjStart[u + 1]) {
                let arc = g.adj[q]
                let e = Int(arc >> 1), dir = Int(arc & 1)
                let fct = fac(e, dir)
                if fct == .infinity { continue }
                let v = dir == 0 ? Int(g.edgeTo[e]) : Int(g.edgeFrom[e])
                var c = g.edgeLen[e] * fct
                if useEle {
                    let upM = Float(dir == 0 ? g.edgeUp[e] : g.edgeDown[e]) * 0.1, downM = Float(dir == 0 ? g.edgeDown[e] : g.edgeUp[e]) * 0.1
                    c += upM * climb.up - min(downM * climb.down, c * 0.3)
                }
                let nd = du + c
                if nd < get(v) { dist[v] = nd; stamp[v] = ep; parentArc[v] = arc; heap.push(nd + h(v), Int32(v)) }
            }
        }
        guard best < .infinity else { throw RouteError.noPath(leg) }

        // ---- rebuild the geometry
        var pts: [(lat: Double, lon: Double)] = []
        var total = 0.0
        if direct {
            if t.alongFrom >= s.alongFrom { pts = sliceEdge(s, t, forward: true) } else { pts = sliceEdge(s, t, forward: false) }
            return (pts, abs(t.alongFrom - s.alongFrom))
        }
        // walk back from the end node
        var arcs: [Int32] = []
        var n = bestNode
        while true {
            let pa = parentArc[n]
            if pa <= -2 { break }
            arcs.append(pa)
            let e = Int(pa >> 1), dir = Int(pa & 1)
            n = dir == 0 ? Int(g.edgeFrom[e]) : Int(g.edgeTo[e])
        }
        let startMarker = parentArc[n]
        arcs.reverse()
        // first piece: from the snapped start point to the first node
        if startMarker == -3 { pts.append(contentsOf: s.after); total += s.alongTo }
        else { pts.append(contentsOf: s.before.reversed()); total += s.alongFrom }
        for arc in arcs {
            let e = Int(arc >> 1), dir = Int(arc & 1)
            var p = g.points(of: e)
            if dir == 1 { p.reverse() }
            pts.append(contentsOf: p.dropFirst()); total += Double(g.edgeLen[e])
        }
        // last piece: from the end node to the snapped end point
        if finish[bestNode]?.fromSide == true {
            pts.append(contentsOf: t.before.dropFirst()); total += t.alongFrom
        } else {
            pts.append(contentsOf: t.after.reversed().dropFirst()); total += t.alongTo
        }
        return (pts, total)
    }

    private func sliceEdge(_ s: OSMGraph.Snap, _ t: OSMGraph.Snap, forward: Bool) -> [(lat: Double, lon: Double)] {
        // both points are on the same edge: the part of the polyline between them
        let p = graph.points(of: s.edge)
        func cum() -> [Double] { var c = [0.0]; for i in 1..<p.count { c.append(c[i - 1] + OSMGraph.metres(p[i - 1], p[i])) }; return c }
        let c = cum()
        let lo = min(s.alongFrom, t.alongFrom), hi = max(s.alongFrom, t.alongFrom)
        var mid: [(lat: Double, lon: Double)] = []
        for i in 0..<p.count where c[i] > lo && c[i] < hi { mid.append(p[i]) }
        var out = [(lat: Double, lon: Double)]()
        if forward { out.append((s.lat, s.lon)); out.append(contentsOf: mid); out.append((t.lat, t.lon)) }
        else { out.append((s.lat, s.lon)); out.append(contentsOf: mid.reversed()); out.append((t.lat, t.lon)) }
        return out
    }
}
