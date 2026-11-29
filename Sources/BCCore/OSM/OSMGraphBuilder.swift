import Foundation

/// Builds an `OSMGraph` from an OpenStreetMap PBF extract.
///
/// 1. All highway ways are read (tags packed to 32 bits, node references kept).
/// 2. Node references are sorted: nodes used by two ways (or ending a way) become junctions.
/// 3. The coordinates of the used nodes are read (the nodes in a PBF file are sorted, so this is a merge).
/// 4. Ways are cut at junctions into edges, the edges are put into a spatial grid.
public enum OSMGraphBuilder {
    public static func build(pbf url: URL, progress: @escaping (String) -> Void = { _ in }) throws -> OSMGraph {
        let t0 = Date()
        func log(_ s: String) { progress(String(format: "[%5.1f s] ", Date().timeIntervalSince(t0)) + s) }
        let file = try PBFFile(url: url)
        let nBlocks = file.blocks.count
        log("\(nBlocks) data blocks")

        // ---- pass 1: ways
        struct WayChunk {
            var attr: [UInt32] = [], flags: [UInt8] = [], id: [Int64] = [], refCount: [Int32] = [], refs: [Int64] = [], bikeWays: [Int64] = [], hikeWays: [Int64] = []
            var texts: [String] = [], textIndex: [String: Int32] = [:], wayName: [Int32] = [], wayRef: [Int32] = []      // names and numbers (indices into `texts`, -1 none)
            mutating func text(_ s: String) -> Int32 {
                if s.isEmpty { return -1 }
                if let i = textIndex[s] { return i }
                let i = Int32(texts.count); texts.append(s); textIndex[s] = i; return i
            }
        }
        var chunks = [WayChunk](repeating: WayChunk(), count: nBlocks)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: nBlocks) { k in
            let bytes = file.decode(k)
            var chunk = WayChunk()
            bytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress, buf.count > 0 else { return }
                let block = PrimBlock(base, buf.count)
                // key code per string-table entry
                var keyCode = [OSMKey](repeating: .none, count: block.strings.count)
                for i in 0..<block.strings.count {
                    let (q, c) = block.strings[i]
                    if c >= 3 && c <= 14 { keyCode[i] = OSMKey.table[String(decoding: UnsafeBufferPointer(start: q, count: c), as: UTF8.self)] ?? .none }
                }
                var valCache = [String?](repeating: nil, count: block.strings.count)
                for (gp, gn) in block.groups {
                    var gr = PBReader(gp, gn)
                    while let (f, w) = gr.tag() {
                        if f == 4, w == 2 {                       // relation: cycle and hiking routes
                            let (rp, rn) = gr.bytes()
                            var r = PBReader(rp, rn)
                            var keys: [Int] = [], vals: [Int] = [], mem: [Int64] = [], types: [Int] = []
                            while let (f2, w2) = r.tag() {
                                switch (f2, w2) {
                                case (2, 2): let (q, c) = r.bytes(); forEachPacked(q, c) { keys.append(Int(truncatingIfNeeded: $0)) }
                                case (3, 2): let (q, c) = r.bytes(); forEachPacked(q, c) { vals.append(Int(truncatingIfNeeded: $0)) }
                                case (9, 2): let (q, c) = r.bytes(); var a: Int64 = 0; forEachPacked(q, c) { a += zigzag($0); mem.append(a) }
                                case (10, 2): let (q, c) = r.bytes(); forEachPacked(q, c) { types.append(Int(truncatingIfNeeded: $0)) }
                                default: r.skip(w2)
                                }
                            }
                            var kind = 0
                            for i in 0..<min(keys.count, vals.count) where keys[i] < keyCode.count && keyCode[keys[i]] == .route {
                                switch block.string(vals[i]) {
                                case "bicycle", "mtb": kind = 1
                                case "hiking", "foot", "walking": kind = 2
                                default: break
                                }
                            }
                            if kind != 0 {
                                for i in 0..<min(mem.count, types.count) where types[i] == 1 { if kind == 1 { chunk.bikeWays.append(mem[i]) } else { chunk.hikeWays.append(mem[i]) } }
                            }
                            continue
                        }
                        guard f == 3, w == 2 else { gr.skip(w); continue }
                        let (wp, wn) = gr.bytes()
                        var r = PBReader(wp, wn)
                        var keys: [Int] = [], vals: [Int] = []
                        var wayId: Int64 = 0
                        var refsPtr: (UnsafePointer<UInt8>, Int)?
                        while let (f2, w2) = r.tag() {
                            switch (f2, w2) {
                            case (1, 0): wayId = Int64(bitPattern: r.varint())
                            case (2, 2): let (q, c) = r.bytes(); forEachPacked(q, c) { keys.append(Int(truncatingIfNeeded: $0)) }
                            case (3, 2): let (q, c) = r.bytes(); forEachPacked(q, c) { vals.append(Int(truncatingIfNeeded: $0)) }
                            case (8, 2): refsPtr = r.bytes()
                            default: r.skip(w2)
                            }
                        }
                        guard let refsPtr, keys.count == vals.count else { continue }
                        var isHighway = false
                        for k in keys where k < keyCode.count && (keyCode[k] == .highway || keyCode[k] == .route) { isHighway = true; break }
                        guard isHighway else { continue }
                        var tags = WayTags()
                        for i in 0..<keys.count where keys[i] < keyCode.count {
                            let kc = keyCode[keys[i]]
                            if kc == .none { continue }
                            let vi = vals[i]
                            guard vi >= 0 && vi < valCache.count else { continue }                // damaged data
                            let v: String
                            if let c = valCache[vi] { v = c } else { v = block.string(vi); valCache[vi] = v }
                            tags.set(kc, v)
                        }
                        guard let attr = tags.attr() else { continue }
                        var n: Int32 = 0
                        var id: Int64 = 0
                        forEachPacked(refsPtr.0, refsPtr.1) { id += zigzag($0); chunk.refs.append(id); n += 1 }
                        if n < 2 { chunk.refs.removeLast(Int(n)); continue }
                        chunk.attr.append(attr); chunk.flags.append(tags.flags()); chunk.id.append(wayId); chunk.refCount.append(n)
                        chunk.wayName.append(chunk.text(String(tags.name.prefix(120))))
                        chunk.wayRef.append(chunk.text(String(tags.ref.replacingOccurrences(of: ";", with: " · ").prefix(60))))
                    }
                }
            }
            lock.lock(); chunks[k] = chunk; lock.unlock()
        }
        var wayAttr: [UInt32] = [], wayFlags: [UInt8] = [], wayId: [Int64] = [], wayRefCount: [Int32] = [], refs: [Int64] = []
        var wayName: [UInt32] = [], wayRef: [UInt32] = []
        var bikeRoute = Set<Int64>(), hikeRoute = Set<Int64>()
        // the texts of all blocks in one table (index 1…; 0 = none)
        var texts: [String] = [], textIndex: [String: UInt32] = [:]
        func globalText(_ s: String) -> UInt32 {
            if let i = textIndex[s] { return i }
            texts.append(s); let i = UInt32(texts.count); textIndex[s] = i; return i
        }
        for c in chunks {
            wayAttr += c.attr; wayFlags += c.flags; wayId += c.id; wayRefCount += c.refCount; refs += c.refs
            bikeRoute.formUnion(c.bikeWays); hikeRoute.formUnion(c.hikeWays)
            let map = c.texts.map { globalText($0) }
            wayName += c.wayName.map { $0 < 0 ? 0 : map[Int($0)] }
            wayRef += c.wayRef.map { $0 < 0 ? 0 : map[Int($0)] }
        }
        chunks = []
        for w in 0..<wayAttr.count {                  // bit 23: part of a cycle route, bit 27: part of a hiking route
            if bikeRoute.contains(wayId[w]) { wayAttr[w] |= 1 << 23 }
            if hikeRoute.contains(wayId[w]) { wayAttr[w] |= 1 << 27 }
        }
        log("\(bikeRoute.count) ways on cycle routes, \(hikeRoute.count) on hiking routes")
        log("\(wayAttr.count) ways, \(refs.count) node references")

        // ---- junctions: sorted unique ids with occurrence counts
        var sorted = refs
        sorted.sort()
        var uid: [Int64] = [], cnt: [UInt8] = []
        uid.reserveCapacity(sorted.count / 2); cnt.reserveCapacity(sorted.count / 2)
        for v in sorted {
            if let l = uid.last, l == v { if cnt[cnt.count - 1] < 255 { cnt[cnt.count - 1] += 1 } }
            else { uid.append(v); cnt.append(1) }
        }
        sorted = []
        log("\(uid.count) distinct nodes")

        // ---- pass 2: coordinates
        let missing = Int32.min
        var lat = [Int32](repeating: missing, count: uid.count), lon = [Int32](repeating: missing, count: uid.count)
        lat.withUnsafeMutableBufferPointer { latBuf in
            lon.withUnsafeMutableBufferPointer { lonBuf in
                let latP = latBuf.baseAddress!, lonP = lonBuf.baseAddress!
                uid.withUnsafeBufferPointer { ub in
                    DispatchQueue.concurrentPerform(iterations: nBlocks) { k in
                        let bytes = file.decode(k)
                        bytes.withUnsafeBufferPointer { buf in
                            guard let base = buf.baseAddress, buf.count > 0 else { return }
                            let block = PrimBlock(base, buf.count)
                            for (gp, gn) in block.groups {
                                var gr = PBReader(gp, gn)
                                while let (f, w) = gr.tag() {
                                    guard f == 2, w == 2 else { gr.skip(w); continue }
                                    let (dp, dn) = gr.bytes()
                                    var ids: [Int64] = [], las: [Int64] = [], los: [Int64] = []
                                    var r = PBReader(dp, dn)
                                    while let (f2, w2) = r.tag() {
                                        switch (f2, w2) {
                                        case (1, 2): let (q, c) = r.bytes(); var a: Int64 = 0; forEachPacked(q, c) { a += zigzag($0); ids.append(a) }
                                        case (8, 2): let (q, c) = r.bytes(); var a: Int64 = 0; forEachPacked(q, c) { a += zigzag($0); las.append(a) }
                                        case (9, 2): let (q, c) = r.bytes(); var a: Int64 = 0; forEachPacked(q, c) { a += zigzag($0); los.append(a) }
                                        default: r.skip(w2)
                                        }
                                    }
                                    guard ids.count == las.count, ids.count == los.count, let first = ids.first else { continue }
                                    // first wanted node >= first id
                                    var lo = 0, hi = ub.count
                                    while lo < hi { let m = (lo + hi) / 2; if ub[m] < first { lo = m + 1 } else { hi = m } }
                                    var j = lo
                                    let gran = Int64(block.granularity)
                                    for i in 0..<ids.count {
                                        while j < ub.count && ub[j] < ids[i] { j += 1 }
                                        if j >= ub.count { break }
                                        if ub[j] == ids[i] {
                                            // nano degrees -> 1e-7 degrees
                                            latP[j] = Int32(truncatingIfNeeded: (Int64(block.latOffset) + gran * las[i]) / 100)
                                            lonP[j] = Int32(truncatingIfNeeded: (Int64(block.lonOffset) + gran * los[i]) / 100)
                                            j += 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        log("coordinates read")

        // ---- node index for every reference
        var refIdx = [Int32](repeating: -1, count: refs.count)
        refIdx.withUnsafeMutableBufferPointer { out in
            let outP = out.baseAddress!
            uid.withUnsafeBufferPointer { ub in
                refs.withUnsafeBufferPointer { rb in
                    let chunk = 1 << 20
                    let parts = (rb.count + chunk - 1) / chunk
                    DispatchQueue.concurrentPerform(iterations: parts) { pi in
                        let a = pi * chunk, b = min(rb.count, a + chunk)
                        for i in a..<b {
                            let v = rb[i]
                            var lo = 0, hi = ub.count
                            while lo < hi { let m = (lo + hi) / 2; if ub[m] < v { lo = m + 1 } else { hi = m } }
                            outP[i] = Int32(lo)
                        }
                    }
                }
            }
        }
        refs = []

        // ---- junction flags
        var isJunction = [Bool](repeating: false, count: uid.count)
        for i in 0..<uid.count where cnt[i] > 1 { isJunction[i] = true }
        do {
            var o = 0
            for w in 0..<wayAttr.count {
                let n = Int(wayRefCount[w])
                isJunction[Int(refIdx[o])] = true; isJunction[Int(refIdx[o + n - 1])] = true
                o += n
            }
        }
        // graph node ids
        var gid = [Int32](repeating: -1, count: uid.count)
        let g = OSMGraph()
        for i in 0..<uid.count where isJunction[i] && lat[i] != missing {
            gid[i] = Int32(g.nodeLat.count); g.nodeLat.append(lat[i]); g.nodeLon.append(lon[i])
        }
        log("\(g.nodeLat.count) junctions")

        // ---- edges
        var o = 0
        for w in 0..<wayAttr.count {
            let n = Int(wayRefCount[w])
            var startGraph: Int32 = -1
            var length = 0.0
            var shape: [(Int32, Int32)] = []
            var prevLat = 0.0, prevLon = 0.0, havePrev = false
            for k in 0..<n {
                let ui = Int(refIdx[o + k])
                let la = lat[ui], lo = lon[ui]
                if la == missing { startGraph = -1; havePrev = false; continue }          // node outside of the extract
                let dla = Double(la) * 1e-7, dlo = Double(lo) * 1e-7
                if havePrev { length += OSMGraph.metres((prevLat, prevLon), (dla, dlo)) }
                prevLat = dla; prevLon = dlo; havePrev = true
                if isJunction[ui] {
                    let here = gid[ui]
                    if startGraph >= 0 && length > 0 && here != startGraph && shape.count < 65535 {
                        let e = g.edgeFrom.count
                        g.edgeFrom.append(startGraph); g.edgeTo.append(here)
                        g.edgeLen.append(Float(length)); g.edgeAttr.append(wayAttr[w]); g.edgeFlags.append(wayFlags[w])
                        g.edgeName.append(wayName[w]); g.edgeRef.append(wayRef[w])
                        g.edgeShapeStart.append(UInt32(g.shapeLat.count)); g.edgeShapeCount.append(UInt16(shape.count))
                        for s in shape { g.shapeLat.append(s.0); g.shapeLon.append(s.1) }
                        _ = e
                    }
                    startGraph = here; length = 0; shape.removeAll(keepingCapacity: true)
                } else if startGraph >= 0 {
                    shape.append((la, lo))
                }
            }
            o += n
        }
        wayAttr = []; wayFlags = []; wayId = []; wayRefCount = []; refIdx = []; gid = []; lat = []; lon = []; uid = []; cnt = []; wayName = []; wayRef = []
        log("\(g.edgeCount) edges, \(g.shapeLat.count) shape points")
        g.computeCurvature()

        // ---- places: towns, villages, peaks … (nodes with a name)
        struct PlaceChunk { var lat: [Int32] = [], lon: [Int32] = [], cls: [UInt8] = [], name: [String] = [] }
        var placeChunks = [PlaceChunk](repeating: PlaceChunk(), count: nBlocks)
        DispatchQueue.concurrentPerform(iterations: nBlocks) { k in
            let bytes = file.decode(k)
            var pc = PlaceChunk()
            bytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress, buf.count > 0 else { return }
                let block = PrimBlock(base, buf.count)
                var placeKey = -1, nameKey = -1, naturalKey = -1
                for i in 0..<block.strings.count {
                    let (q, c) = block.strings[i]
                    guard c >= 4 && c <= 7 else { continue }
                    switch String(decoding: UnsafeBufferPointer(start: q, count: c), as: UTF8.self) {
                    case "place": placeKey = i
                    case "name": nameKey = i
                    case "natural": naturalKey = i
                    default: break
                    }
                }
                guard nameKey >= 0, placeKey >= 0 || naturalKey >= 0 else { return }
                for (gp, gn) in block.groups {
                    var gr = PBReader(gp, gn)
                    while let (f, w) = gr.tag() {
                        guard f == 2, w == 2 else { gr.skip(w); continue }
                        let (dp, dn) = gr.bytes()
                        var las: [Int64] = [], los: [Int64] = [], kv: [Int] = []
                        var r = PBReader(dp, dn)
                        while let (f2, w2) = r.tag() {
                            switch (f2, w2) {
                            case (8, 2): let (q, c) = r.bytes(); var a: Int64 = 0; forEachPacked(q, c) { a += zigzag($0); las.append(a) }
                            case (9, 2): let (q, c) = r.bytes(); var a: Int64 = 0; forEachPacked(q, c) { a += zigzag($0); los.append(a) }
                            case (10, 2): let (q, c) = r.bytes(); forEachPacked(q, c) { kv.append(Int(truncatingIfNeeded: $0)) }
                            default: r.skip(w2)
                            }
                        }
                        guard las.count == los.count, !kv.isEmpty else { continue }
                        let gran = Int64(block.granularity)
                        var node = 0, i = 0
                        while i < kv.count && node < las.count {
                            var place = "", name = "", natural = ""
                            while i < kv.count && kv[i] != 0 {
                                let key = kv[i]; let vi = i + 1 < kv.count ? kv[i + 1] : 0
                                if key == placeKey { place = block.string(vi) } else if key == nameKey { name = block.string(vi) } else if key == naturalKey { natural = block.string(vi) }
                                i += 2
                            }
                            i += 1                                                  // the 0 that ends the node's tags
                            if !name.isEmpty {
                                var cls: UInt32?
                                if !place.isEmpty { cls = OSMPlaceClass.of(place: place) }
                                else if natural == "peak" || natural == "volcano" { cls = OSMPlaceClass.peak }
                                if let cls {
                                    pc.lat.append(Int32(truncatingIfNeeded: (Int64(block.latOffset) + gran * las[node]) / 100))
                                    pc.lon.append(Int32(truncatingIfNeeded: (Int64(block.lonOffset) + gran * los[node]) / 100))
                                    pc.cls.append(UInt8(cls)); pc.name.append(String(name.prefix(120)))
                                }
                            }
                            node += 1
                        }
                    }
                }
            }
            lock.lock(); placeChunks[k] = pc; lock.unlock()
        }
        for pc in placeChunks {
            for i in 0..<pc.name.count {
                g.placeLat.append(pc.lat[i]); g.placeLon.append(pc.lon[i])
                g.placeInfo.append((globalText(pc.name[i]) << 4) | UInt32(pc.cls[i]))
            }
        }
        placeChunks = []
        g.setTexts(texts)
        log("\(g.placeLat.count) places and peaks, \(texts.count) names")

        // ---- adjacency (CSR)
        let nn = g.nodeCount
        g.adjStart = [Int32](repeating: 0, count: nn + 1)
        for e in 0..<g.edgeCount { g.adjStart[Int(g.edgeFrom[e]) + 1] += 1; g.adjStart[Int(g.edgeTo[e]) + 1] += 1 }
        for i in 0..<nn { g.adjStart[i + 1] += g.adjStart[i] }
        var fill = g.adjStart
        g.adj = [Int32](repeating: 0, count: g.edgeCount * 2)
        for e in 0..<g.edgeCount {
            let a = Int(g.edgeFrom[e]), b = Int(g.edgeTo[e])
            g.adj[Int(fill[a])] = Int32(e << 1); fill[a] += 1
            g.adj[Int(fill[b])] = Int32(e << 1 | 1); fill[b] += 1
        }

        // ---- spatial grid
        var pairs: [(UInt64, Int32)] = []
        pairs.reserveCapacity(g.edgeCount * 4)
        for e in 0..<g.edgeCount {
            let pts = g.points(of: e)
            var cells = Set<UInt64>()
            for i in 0..<pts.count {
                let c = OSMGraph.cellOf(lat: pts[i].lat, lon: pts[i].lon)
                cells.insert(OSMGraph.key(latCell: c.0, lonCell: c.1))
                if i > 0 {
                    let d = OSMGraph.metres(pts[i - 1], pts[i])
                    if d > 400 {
                        let steps = Int(d / 400)
                        for s in 1..<(steps + 1) {
                            let t = Double(s) / Double(steps + 1)
                            let c2 = OSMGraph.cellOf(lat: pts[i - 1].lat + (pts[i].lat - pts[i - 1].lat) * t, lon: pts[i - 1].lon + (pts[i].lon - pts[i - 1].lon) * t)
                            cells.insert(OSMGraph.key(latCell: c2.0, lonCell: c2.1))
                        }
                    }
                }
            }
            for c in cells { pairs.append((c, Int32(e))) }
        }
        pairs.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        g.gridEdges.reserveCapacity(pairs.count)
        for (i, p) in pairs.enumerated() {
            if i == 0 || pairs[i - 1].0 != p.0 { g.gridKeys.append(p.0); g.gridStart.append(Int32(i)) }
            g.gridEdges.append(p.1)
        }
        g.gridStart.append(Int32(pairs.count))
        log("grid: \(g.gridKeys.count) cells")
        if g.edgeCount == 0 { throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "The file contains no roads or paths."]) }
        return g
    }
}
