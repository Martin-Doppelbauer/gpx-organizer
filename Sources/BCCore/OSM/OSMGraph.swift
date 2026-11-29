import Foundation

/// A road and path network of one region, prepared from OpenStreetMap data.
///
/// Nodes are junctions and ends of ways. An edge runs between two nodes along one way; its shape points (in between) are
/// kept separately. Coordinates are Int32 in 1e-7 degrees. Costs are computed when a route is searched (per profile),
/// so one graph serves all profiles.
public final class OSMGraph {
    public static let magic: UInt64 = 0x4750_5847_5231_0004      // "GPXGR1" + version (4: names, road numbers and places)

    // nodes
    var nodeLat: [Int32] = [], nodeLon: [Int32] = []
    var adjStart: [Int32] = [], adj: [Int32] = []              // CSR: arcs of a node = (edge << 1) | direction (1 = from the edge's end to its start)
    // edges
    var edgeFrom: [Int32] = [], edgeTo: [Int32] = []
    var edgeLen: [Float] = []                                    // metres
    var edgeAttr: [UInt32] = []
    var edgeShapeStart: [UInt32] = [], edgeShapeCount: [UInt16] = []
    var edgeFlags: [UInt8] = []                                  // bit 0: toll road
    var edgeCurv: [UInt8] = []                                   // curvature: total change of direction per km / 12 degrees (0…255)
    var edgeUp: [UInt16] = [], edgeDown: [UInt16] = []           // ascent and descent along the edge in decimetres (empty without an elevation model)
    public var hasElevation: Bool { edgeUp.count == edgeFrom.count && !edgeUp.isEmpty }
    var shapeLat: [Int32] = [], shapeLon: [Int32] = []
    // names: a table of texts (index 0 = none), the name and the number of every road, and the places (towns, villages, peaks …)
    var nameBytes: [UInt8] = [], nameStart: [UInt32] = [0]
    var edgeName: [UInt32] = [], edgeRef: [UInt32] = []
    var placeLat: [Int32] = [], placeLon: [Int32] = []
    var placeInfo: [UInt32] = []                                 // (text index << 4) | place class (see OSMPlaceClass)
    var nameCount: Int { max(0, nameStart.count - 1) }
    // spatial grid of edges
    var gridKeys: [UInt64] = [], gridStart: [Int32] = [], gridEdges: [Int32] = []
    static let cell = 0.01                                        // degrees
    /// The spatial grids of the graphs a merged network was made of (empty: the graph's own grid is the only one).
    struct GridPart { let keys: [UInt64]; let start: [Int32]; let edges: [Int32]; let offset: Int32 }
    var gridParts: [GridPart] = []
    var parts: [GridPart] { gridParts.isEmpty ? [GridPart(keys: gridKeys, start: gridStart, edges: gridEdges, offset: 0)] : gridParts }

    public var nodeCount: Int { nodeLat.count }
    public var edgeCount: Int { edgeFrom.count }

    init() {}

    // MARK: geometry helpers

    @inline(__always) static func key(latCell: Int, lonCell: Int) -> UInt64 {
        (UInt64(UInt32(bitPattern: Int32(latCell))) << 32) | UInt64(UInt32(bitPattern: Int32(lonCell)))
    }
    @inline(__always) static func cellOf(lat: Double, lon: Double) -> (Int, Int) { (Int(floor(lat / cell)), Int(floor(lon / cell))) }

    /// The points of an edge from its start node to its end node (degrees).
    func points(of e: Int) -> [(lat: Double, lon: Double)] {
        var out: [(Double, Double)] = []
        let n = Int(edgeShapeCount[e]), s = Int(edgeShapeStart[e])
        out.reserveCapacity(n + 2)
        let a = Int(edgeFrom[e]), b = Int(edgeTo[e])
        out.append((Double(nodeLat[a]) * 1e-7, Double(nodeLon[a]) * 1e-7))
        for k in 0..<n { out.append((Double(shapeLat[s + k]) * 1e-7, Double(shapeLon[s + k]) * 1e-7)) }
        out.append((Double(nodeLat[b]) * 1e-7, Double(nodeLon[b]) * 1e-7))
        return out
    }

    // MARK: snapping

    public struct Snap {
        public var edge: Int
        public var lat: Double, lon: Double
        public var distance: Double          // metres from the wanted point
        public var alongFrom: Double         // metres along the edge from its start node
        public var alongTo: Double           // metres along the edge to its end node
        public var before: [(lat: Double, lon: Double)]    // edge start … snapped point
        public var after: [(lat: Double, lon: Double)]     // snapped point … edge end
    }

    /// The nearest edge for which `usable` is true, within `maxMeters`.
    func snap(lat: Double, lon: Double, maxMeters: Double, usable: (Int) -> Bool) -> Snap? {
        let (cy, cx) = Self.cellOf(lat: lat, lon: lon)
        let mx = 111_320.0 * cos(lat * .pi / 180), my = 111_320.0
        var best: (e: Int, d: Double)?
        var seen = Set<Int32>()
        let gridSets = parts
        let rings = min(12, max(1, Int((maxMeters / (Self.cell * max(mx, 1000))).rounded(.up))))      // near the poles the cells get narrow: do not search endlessly
        var r = 0
        while r <= rings {
            for dy in -r...r {
                for dx in -r...r where max(abs(dx), abs(dy)) == r {
                    let k = Self.key(latCell: cy + dy, lonCell: cx + dx)
                    for part in gridSets {
                    guard let ci = lowerBound(part.keys, k), part.keys[ci] == k else { continue }
                    for q in Int(part.start[ci])..<Int(part.start[ci + 1]) {
                        let e = part.edges[q] + part.offset
                        if !seen.insert(e).inserted { continue }
                        guard usable(Int(e)) else { continue }
                        let pts = points(of: Int(e))
                        var d = Double.infinity
                        for i in 1..<pts.count {
                            let v = Self.distToSegment(lat, lon, pts[i - 1], pts[i], mx, my)
                            if v.d < d { d = v.d }
                        }
                        if d < (best?.d ?? .infinity) { best = (Int(e), d) }
                    }
                    }
                }
            }
            // everything within the already searched rings is found; a closer one can only be in the next ring
            if let b = best, b.d <= Double(r) * Self.cell * mx { break }
            r += 1
        }
        guard let b = best, b.d <= maxMeters else { return nil }
        // exact position on the best edge
        let pts = points(of: b.e)
        var bestSeg = 1, bestT = 0.0, bestD = Double.infinity
        for i in 1..<pts.count {
            let v = Self.distToSegment(lat, lon, pts[i - 1], pts[i], mx, my)
            if v.d < bestD { bestD = v.d; bestSeg = i; bestT = v.t }
        }
        let a = pts[bestSeg - 1], c = pts[bestSeg]
        let sl = a.lat + (c.lat - a.lat) * bestT, so = a.lon + (c.lon - a.lon) * bestT
        var before = Array(pts[0..<bestSeg]); before.append((lat: sl, lon: so))
        var after = [(lat: sl, lon: so)]; after.append(contentsOf: pts[bestSeg...])
        func len(_ p: [(lat: Double, lon: Double)]) -> Double {
            var d = 0.0
            for i in 1..<p.count { d += Self.metres(p[i - 1], p[i]) }
            return d
        }
        return Snap(edge: b.e, lat: sl, lon: so, distance: bestD, alongFrom: len(before), alongTo: len(after), before: before, after: after)
    }

    private func lowerBound(_ a: [UInt64], _ k: UInt64) -> Int? {
        var lo = 0, hi = a.count
        while lo < hi { let m = (lo + hi) / 2; if a[m] < k { lo = m + 1 } else { hi = m } }
        return lo < a.count ? lo : nil
    }

    static func metres(_ a: (lat: Double, lon: Double), _ b: (lat: Double, lon: Double)) -> Double {
        let dy = (b.lat - a.lat) * 111_320.0
        let dx = (b.lon - a.lon) * 111_320.0 * cos((a.lat + b.lat) * 0.5 * .pi / 180)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Distance (metres) from a point to a segment and the position t (0…1) on it.
    static func distToSegment(_ lat: Double, _ lon: Double, _ a: (lat: Double, lon: Double), _ b: (lat: Double, lon: Double),
                              _ mx: Double, _ my: Double) -> (d: Double, t: Double) {
        let ax = (a.lon - lon) * mx, ay = (a.lat - lat) * my
        let bx = (b.lon - lon) * mx, by = (b.lat - lat) * my
        let dx = bx - ax, dy = by - ay
        let l2 = dx * dx + dy * dy
        var t = l2 > 0 ? -(ax * dx + ay * dy) / l2 : 0
        t = max(0, min(1, t))
        let px = ax + t * dx, py = ay + t * dy
        return ((px * px + py * py).squareRoot(), t)
    }

    // MARK: merging

    /// Puts several regions into one network. Nodes at the same place (in the overlap of two extracts) become one node, so routes can
    /// cross the border of the regions.
    public static func merge(_ gs: [OSMGraph]) -> OSMGraph {
        let m = OSMGraph()
        var nodeOff: [Int] = [], edgeOff: [Int] = [], shapeOff: [Int] = []
        var nn = 0, ne = 0, ns = 0
        for g in gs { nodeOff.append(nn); edgeOff.append(ne); shapeOff.append(ns); nn += g.nodeCount; ne += g.edgeCount; ns += g.shapeLat.count }
        m.nodeLat.reserveCapacity(nn); m.nodeLon.reserveCapacity(nn)
        m.edgeFrom.reserveCapacity(ne); m.edgeTo.reserveCapacity(ne); m.edgeLen.reserveCapacity(ne); m.edgeAttr.reserveCapacity(ne)
        m.edgeShapeStart.reserveCapacity(ne); m.edgeShapeCount.reserveCapacity(ne); m.edgeFlags.reserveCapacity(ne); m.edgeCurv.reserveCapacity(ne)
        let allEle = gs.allSatisfy { $0.hasElevation }
        var canon = [Int32](repeating: 0, count: nn)
        for i in 0..<nn { canon[i] = Int32(i) }
        // the boxes where two extracts overlap
        let bs = gs.map { $0.bounds }
        var seen: [UInt64: Int32] = [:]
        for (gi, g) in gs.enumerated() {
            var boxes: [(Int32, Int32, Int32, Int32)] = []
            for gj in 0..<gs.count where gj != gi {
                let a = bs[gi], b = bs[gj]
                let la = max(a.minLat, b.minLat), lb = min(a.maxLat, b.maxLat), oa = max(a.minLon, b.minLon), ob = min(a.maxLon, b.maxLon)
                if la <= lb && oa <= ob { boxes.append((Int32(la * 1e7) - 1000, Int32(lb * 1e7) + 1000, Int32(oa * 1e7) - 1000, Int32(ob * 1e7) + 1000)) }
            }
            m.nodeLat += g.nodeLat; m.nodeLon += g.nodeLon
            if boxes.isEmpty { continue }
            for n in 0..<g.nodeCount {
                let la = g.nodeLat[n], lo = g.nodeLon[n]
                guard boxes.contains(where: { la >= $0.0 && la <= $0.1 && lo >= $0.2 && lo <= $0.3 }) else { continue }
                let key = (UInt64(UInt32(bitPattern: la)) << 32) | UInt64(UInt32(bitPattern: lo))
                let id = Int32(nodeOff[gi] + n)
                if let c = seen[key] { canon[Int(id)] = c } else { seen[key] = id }
            }
        }
        // the texts of all networks in one table
        var textIndex: [String: UInt32] = [:]
        var texts: [String] = []
        func merged(_ t: String) -> UInt32 {
            if let i = textIndex[t] { return i }
            texts.append(t); let i = UInt32(texts.count); textIndex[t] = i; return i
        }
        for (gi, g) in gs.enumerated() {
            let no = Int32(nodeOff[gi]), so = UInt32(shapeOff[gi])
            var remap = [UInt32](repeating: 0, count: g.nameCount + 1)
            for i in 1..<max(1, g.nameCount) { remap[i] = merged(g.text(UInt32(i))) }
            if g.edgeName.count == g.edgeCount { m.edgeName += g.edgeName.map { remap[min(Int($0), remap.count - 1)] } } else { m.edgeName += [UInt32](repeating: 0, count: g.edgeCount) }
            if g.edgeRef.count == g.edgeCount { m.edgeRef += g.edgeRef.map { remap[min(Int($0), remap.count - 1)] } } else { m.edgeRef += [UInt32](repeating: 0, count: g.edgeCount) }
            m.placeLat += g.placeLat; m.placeLon += g.placeLon
            m.placeInfo += g.placeInfo.map { (remap[min(Int($0 >> 4), remap.count - 1)] << 4) | ($0 & 15) }
            for e in 0..<g.edgeCount {
                m.edgeFrom.append(canon[Int(g.edgeFrom[e] + no)]); m.edgeTo.append(canon[Int(g.edgeTo[e] + no)])
                m.edgeShapeStart.append(g.edgeShapeStart[e] + so)
            }
            m.edgeLen += g.edgeLen; m.edgeAttr += g.edgeAttr; m.edgeShapeCount += g.edgeShapeCount
            m.edgeFlags += g.edgeFlags.isEmpty ? [UInt8](repeating: 0, count: g.edgeCount) : g.edgeFlags
            m.edgeCurv += g.edgeCurv.isEmpty ? [UInt8](repeating: 0, count: g.edgeCount) : g.edgeCurv
            m.shapeLat += g.shapeLat; m.shapeLon += g.shapeLon
            if allEle { m.edgeUp += g.edgeUp; m.edgeDown += g.edgeDown }
            for p in g.parts { m.gridParts.append(GridPart(keys: p.keys, start: p.start, edges: p.edges, offset: p.offset + Int32(edgeOff[gi]))) }
        }
        m.setTexts(texts)
        // adjacency
        m.adjStart = [Int32](repeating: 0, count: nn + 1)
        for e in 0..<ne { m.adjStart[Int(m.edgeFrom[e]) + 1] += 1; m.adjStart[Int(m.edgeTo[e]) + 1] += 1 }
        for i in 0..<nn { m.adjStart[i + 1] += m.adjStart[i] }
        var fill = m.adjStart
        m.adj = [Int32](repeating: 0, count: ne * 2)
        for e in 0..<ne {
            let a = Int(m.edgeFrom[e]), b = Int(m.edgeTo[e])
            m.adj[Int(fill[a])] = Int32(e << 1); fill[a] += 1
            m.adj[Int(fill[b])] = Int32(e << 1 | 1); fill[b] += 1
        }
        return m
    }

    /// Approximate memory of the arrays in bytes.
    public var memoryBytes: Int {
        nodeLat.count * 8 + adj.count * 4 + adjStart.count * 4 + edgeFrom.count * (4 + 4 + 4 + 4 + 4 + 2 + 1 + 1 + 4) + shapeLat.count * 8
    }

    // MARK: curvature

    /// How winding every edge is: the sum of the changes of direction (at points at least 10 m apart) per kilometre.
    func computeCurvature() {
        let n = edgeCount
        var out = [UInt8](repeating: 0, count: n)
        out.withUnsafeMutableBufferPointer { ob in
            let op = ob.baseAddress!
            let chunk = 50_000
            DispatchQueue.concurrentPerform(iterations: (n + chunk - 1) / chunk) { ci in
                for e in (ci * chunk)..<min(n, (ci + 1) * chunk) {
                    let len = Double(edgeLen[e])
                    if len < 60 { continue }
                    let pts = points(of: e)
                    var anchor = pts[0]
                    var lastBearing: Double?
                    var turn = 0.0
                    for i in 1..<pts.count {
                        let p = pts[i]
                        if Self.metres(anchor, p) < 10 && i < pts.count - 1 { continue }
                        let dy = (p.lat - anchor.lat) * 111_320.0, dx = (p.lon - anchor.lon) * 111_320.0 * cos(anchor.lat * .pi / 180)
                        if dx == 0 && dy == 0 { continue }
                        let b = atan2(dx, dy) * 180 / .pi
                        if let lb = lastBearing { var d = abs(b - lb).truncatingRemainder(dividingBy: 360); if d > 180 { d = 360 - d }; turn += d }
                        lastBearing = b; anchor = p
                    }
                    op[e] = UInt8(min(255, (turn / (len / 1000)) / 12))
                }
            }
        }
        edgeCurv = out
    }

    // MARK: analysis

    /// Length (metres) of a polyline by kind of way it runs on, for comparing routes: keys "class:N", "surface:N", "bikeRoute", "hikeRoute", "unmatched".
    public func classify(points: [(lat: Double, lon: Double)]) -> [String: Double] {
        var out: [String: Double] = [:]
        if points.count < 2 { return out }
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            let len = Self.metres(a, b)
            if len < 0.5 { continue }
            let mid = (lat: (a.lat + b.lat) / 2, lon: (a.lon + b.lon) / 2)
            if let s = snap(lat: mid.lat, lon: mid.lon, maxMeters: 40, usable: { _ in true }) {
                let at = edgeAttr[s.edge]
                out["class:\(at & 31)", default: 0] += len
                out["surface:\((at >> 5) & 7)", default: 0] += len
                if (at >> 23) & 1 == 1 { out["bikeRoute", default: 0] += len }
                if (at >> 27) & 1 == 1 { out["hikeRoute", default: 0] += len }
            } else { out["unmatched", default: 0] += len }
        }
        return out
    }

    // MARK: file

    /// Writes all arrays as raw little-endian sections, each preceded by its element count.
    public func save(to url: URL) throws {
        var out = Data()
        func put(_ v: UInt64) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        func array<T>(_ a: [T]) {
            put(UInt64(a.count))
            a.withUnsafeBytes { out.append(contentsOf: $0) }
            let pad = (8 - out.count % 8) % 8
            if pad > 0 { out.append(contentsOf: [UInt8](repeating: 0, count: pad)) }
        }
        put(Self.magic)
        array(nodeLat); array(nodeLon); array(adjStart); array(adj)
        array(edgeFrom); array(edgeTo); array(edgeLen); array(edgeAttr); array(edgeShapeStart); array(edgeShapeCount)
        array(shapeLat); array(shapeLon); array(gridKeys); array(gridStart); array(gridEdges); array(edgeUp); array(edgeDown); array(edgeFlags); array(edgeCurv)
        array(nameBytes); array(nameStart); array(edgeName); array(edgeRef); array(placeLat); array(placeLon); array(placeInfo)
        try out.write(to: url, options: .atomic)
    }

    /// True when the file is a network of the current format (reads only the first bytes).
    public static func isCurrentFormat(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 8), d.count == 8 else { return false }
        return UInt64(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }) == magic
    }

    public static func load(from url: URL) throws -> OSMGraph {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let g = OSMGraph()
        var pos = 0
        func u64() -> UInt64 { let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: pos, as: UInt64.self) }; pos += 8; return UInt64(littleEndian: v) }
        var damaged = false
        func array<T>(_ t: T.Type) -> [T] {
            // a truncated or damaged file must not make us read beyond its end
            guard pos + 8 <= data.count else { damaged = true; return [] }
            let n64 = u64()
            let stride = MemoryLayout<T>.stride
            guard n64 <= UInt64((data.count - pos) / stride) else { damaged = true; return [] }
            let n = Int(n64)
            let bytes = n * stride
            let a = [T](unsafeUninitializedCapacity: n) { buf, count in
                data.withUnsafeBytes { raw in
                    if n > 0 { memcpy(buf.baseAddress!, raw.baseAddress! + pos, bytes) }
                }
                count = n
            }
            pos += bytes + (8 - bytes % 8) % 8
            return a
        }
        guard data.count >= 16, u64() == magic else { throw CocoaError(.fileReadCorruptFile) }
        g.nodeLat = array(Int32.self); g.nodeLon = array(Int32.self); g.adjStart = array(Int32.self); g.adj = array(Int32.self)
        g.edgeFrom = array(Int32.self); g.edgeTo = array(Int32.self); g.edgeLen = array(Float.self); g.edgeAttr = array(UInt32.self)
        g.edgeShapeStart = array(UInt32.self); g.edgeShapeCount = array(UInt16.self)
        g.shapeLat = array(Int32.self); g.shapeLon = array(Int32.self)
        g.gridKeys = array(UInt64.self); g.gridStart = array(Int32.self); g.gridEdges = array(Int32.self)
        g.edgeUp = array(UInt16.self); g.edgeDown = array(UInt16.self)
        g.edgeFlags = array(UInt8.self); g.edgeCurv = array(UInt8.self)
        g.nameBytes = array(UInt8.self); g.nameStart = array(UInt32.self); g.edgeName = array(UInt32.self); g.edgeRef = array(UInt32.self)
        g.placeLat = array(Int32.self); g.placeLon = array(Int32.self); g.placeInfo = array(UInt32.self)
        // the arrays belong together; if they do not, the file is damaged
        let n = g.nodeLat.count, e = g.edgeFrom.count
        guard !damaged, g.nodeLon.count == n, g.adjStart.count == n + 1, g.adj.count == 2 * e,
              g.edgeTo.count == e, g.edgeLen.count == e, g.edgeAttr.count == e, g.edgeShapeStart.count == e, g.edgeShapeCount.count == e,
              g.edgeFlags.count == e, g.edgeCurv.count == e, g.shapeLat.count == g.shapeLon.count,
              g.edgeName.count == e, g.edgeRef.count == e, g.placeLon.count == g.placeLat.count, g.placeInfo.count == g.placeLat.count,
              !g.nameStart.isEmpty, Int(g.nameStart.last ?? 0) == g.nameBytes.count,
              g.gridStart.count == g.gridKeys.count + 1, g.edgeUp.count == g.edgeDown.count, g.edgeUp.isEmpty || g.edgeUp.count == e,
              g.indicesValid()
        else { throw CocoaError(.fileReadCorruptFile) }
        return g
    }

    /// Every index stored in the file points inside its table. A damaged file (with the right sizes but wrong contents) must not
    /// make the routing or the name lookup read outside an array, which would end the program.
    func indicesValid() -> Bool {
        let n = Int32(nodeLat.count), e = edgeFrom.count, shapes = shapeLat.count
        func ascending(_ a: [Int32], first: Int32, last: Int) -> Bool {
            guard a.first == first, Int(a.last ?? -1) == last else { return false }
            for i in 1..<a.count where a[i] < a[i - 1] { return false }
            return true
        }
        guard ascending(adjStart, first: 0, last: adj.count), ascending(gridStart, first: 0, last: gridEdges.count) else { return false }
        for v in adj where v < 0 || Int(v >> 1) >= e { return false }
        for v in gridEdges where v < 0 || Int(v) >= e { return false }
        for i in 0..<e {
            if edgeFrom[i] < 0 || edgeFrom[i] >= n || edgeTo[i] < 0 || edgeTo[i] >= n { return false }
            if Int(edgeShapeStart[i]) + Int(edgeShapeCount[i]) > shapes { return false }
        }
        for i in 1..<nameStart.count where nameStart[i] < nameStart[i - 1] { return false }
        return true
    }
}
