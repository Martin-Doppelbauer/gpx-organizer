import Foundation
import BCCore

// Development tool for the local OpenStreetMap router.
//   osmprobe build <extract.osm.pbf> <out.graph>
//   osmprobe route <graph> <profile> <lat,lon> <lat,lon> [...]   (prints distance, time and a GeoJSON line on stderr-free stdout)

let a = CommandLine.arguments
func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }
guard a.count >= 3 else { fail("usage: osmprobe build <pbf> <graph> | route <graph> <profile> <lat,lon> <lat,lon> …") }

switch a[1] {
case "build":
    guard a.count == 4 else { fail("usage: osmprobe build <pbf> <graph>") }
    do {
        let g = try OSMGraphBuilder.build(pbf: URL(fileURLWithPath: a[2])) { print($0); fflush(stdout) }
        try g.save(to: URL(fileURLWithPath: a[3]))
        let size = (try? FileManager.default.attributesOfItem(atPath: a[3])[.size] as? Int) ?? 0
        print("saved \(a[3]): \(size / 1_000_000) MB, \(g.nodeCount) nodes, \(g.edgeCount) edges")
    } catch { fail("error: \(error)") }
case "route":
    guard a.count >= 6 else { fail("usage: osmprobe route <graph> <profile> <lat,lon> <lat,lon> …") }
    let t0 = Date()
    guard let g = try? OSMGraph.load(from: URL(fileURLWithPath: a[2])) else { fail("cannot load graph") }
    let tLoad = Date().timeIntervalSince(t0)
    guard let profile = RouteProfile(rawValue: a[3]) else { fail("profiles: \(RouteProfile.allCases.map(\.rawValue))") }
    var vias: [(lat: Double, lon: Double)] = []
    for s in a[4...] {
        let c = s.split(separator: ",").compactMap { Double($0) }
        guard c.count == 2 else { fail("bad point \(s)") }
        vias.append((c[0], c[1]))
    }
    let demURL = URL(fileURLWithPath: a[2]).deletingPathExtension().appendingPathExtension("dem")
    let router = OSMRouter(graph: g, dem: try? DEMGrid.load(from: demURL))
    let t1 = Date()
    do {
        var opt = RoutingOptions()
        let env = ProcessInfo.processInfo.environment
        if let m = env["OSM_MODE"] { opt.mode = m == "curvy" ? .curvy : m == "short" ? .short : .fast }
        opt.avoidFerries = env["OSM_NO_FERRY"] != nil
        opt.avoidTolls = env["OSM_NO_TOLL"] != nil
        let r = try router.plan(vias: vias, profile: profile, options: opt)
        let ms = Date().timeIntervalSince(t1) * 1000
        let c = r.climb
        FileHandle.standardError.write(Data(String(format: "load %.2f s, route %.0f ms, %.2f km, %d points, up %.0f m down %.0f m\n", tLoad, ms, r.distance / 1000, r.points.count, c?.up ?? 0, c?.down ?? 0).utf8))
        print(r.points.map { String(format: "%.6f,%.6f", $0.lat, $0.lon) }.joined(separator: " "))
    } catch { fail("route error: \(error.localizedDescription)") }
case "dem":
    // osmprobe dem <graph> <out.dem>: downloads the terrain tiles that cover the graph
    guard a.count == 4, let g = try? OSMGraph.load(from: URL(fileURLWithPath: a[2])) else { fail("usage: osmprobe dem <graph> <out.dem>") }
    let b = g.bounds
    do {
        let d = try DEMGrid.download(minLat: b.minLat, maxLat: b.maxLat, minLon: b.minLon, maxLon: b.maxLon) { print($0); fflush(stdout) }
        try d.save(to: URL(fileURLWithPath: a[3]))
        print("saved \(a[3])")
    } catch { fail("error: \(error)") }
case "addele":
    // osmprobe addele <graph> <dem>: computes ascent and descent of every edge and saves the graph again
    guard a.count == 4, let g = try? OSMGraph.load(from: URL(fileURLWithPath: a[2])), let d = try? DEMGrid.load(from: URL(fileURLWithPath: a[3])) else { fail("usage: osmprobe addele <graph> <dem>") }
    let t = Date(); g.applyElevation(d)
    do { try g.save(to: URL(fileURLWithPath: a[2])) } catch { fail("error: \(error)") }
    print(String(format: "ascent and descent of %d edges in %.1f s", g.edgeCount, Date().timeIntervalSince(t)))
case "routem":
    // osmprobe routem <profile> <graph,graph,…> <lat,lon> <lat,lon> …   (several regions merged into one network)
    guard a.count >= 6, let profile = RouteProfile(rawValue: a[2]) else { fail("usage: osmprobe routem <profile> <graphs> <points>") }
    let t0 = Date()
    let gs = a[3].split(separator: ",").compactMap { try? OSMGraph.load(from: URL(fileURLWithPath: String($0))) }
    let tLoad = Date().timeIntervalSince(t0)
    let merged = OSMGraph.merge(gs)
    let tMerge = Date().timeIntervalSince(t0) - tLoad
    var vias: [(lat: Double, lon: Double)] = []
    for s in a[4...] { let c = s.split(separator: ",").compactMap { Double($0) }; vias.append((c[0], c[1])) }
    let router = OSMRouter(graph: merged)
    let t1 = Date()
    do {
        let r = try router.plan(vias: vias, profile: profile)
        FileHandle.standardError.write(Data(String(format: "load %.1f s, merge %.1f s (%d nodes, %d edges, %d MB), route %.0f ms, %.2f km\n", tLoad, tMerge, merged.nodeCount, merged.edgeCount, merged.memoryBytes / 1_000_000, Date().timeIntervalSince(t1) * 1000, r.distance / 1000).utf8))
        print(r.points.map { String(format: "%.6f,%.6f", $0.lat, $0.lon) }.joined(separator: " "))
    } catch { fail("route error: \(error.localizedDescription)") }
case "classify":
    // osmprobe classify <graph> <points-file: "lat,lon lat,lon …">   prints "key meters" lines
    guard a.count == 4, let g = try? OSMGraph.load(from: URL(fileURLWithPath: a[2])), let text = try? String(contentsOfFile: a[3], encoding: .utf8) else { fail("usage: osmprobe classify <graph> <points>") }
    let pts = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { s -> (lat: Double, lon: Double)? in
        let c = s.split(separator: ",").compactMap { Double($0) }
        return c.count == 2 ? (c[0], c[1]) : nil
    }
    for (k, v) in g.classify(points: pts).sorted(by: { $0.key < $1.key }) { print("\(k) \(Int(v))") }
case "fit":
    // osmprobe fit <file.fit>: start time of a FIT activity
    guard a.count == 3 else { fail("usage: osmprobe fit <file>") }
    print(ForeignTracks.fitSummary(URL(fileURLWithPath: a[2])).map { "\(Date(timeIntervalSince1970: $0.start)) \(Int($0.length)) m" } ?? "none")
case "names":
    // osmprobe names <maps folder> <lat> <lon> <worldSize>: what the hover tooltip finds there
    guard a.count == 6, let lat = Double(a[3]), let lon = Double(a[4]), let ws = Double(a[5]) else { fail("usage: osmprobe names <folder> <lat> <lon> <worldSize>") }
    let maps = GarminMap.discover(in: URL(fileURLWithPath: a[2]))
    for m in maps where m.isSupported {
        let t0 = Date()
        let hit = MapNames.lookup(maps: [m], lat: lat, lon: lon, worldSize: ws)
        print(String(format: "%-40@ %@ (%.0f ms)", m.name as NSString, hit?.title ?? "-", Date().timeIntervalSince(t0) * 1000))
    }
case "dump":
    // osmprobe dump <map> <lat> <lon> <worldSize> [radius px]: features near a place
    guard a.count >= 6, let lat = Double(a[3]), let lon = Double(a[4]), let ws = Double(a[5]) else { fail("usage") }
    let rpx = a.count > 6 ? Double(a[6]) ?? 30 : 30
    let m = a[2].hasSuffix(".gmap") || a[2].hasSuffix(".img") ? GarminMap(url: URL(fileURLWithPath: a[2])) : GarminMap(url: URL(fileURLWithPath: a[2]))
    let ux = Int(lon / degPerUnit), uy = Int(lat / degPerUnit)
    let upp = unitsPerCircle / ws
    let reach = Int(rpx * upp) + 1
    let area = Bounds(north: uy + reach, east: ux + reach, south: uy - reach, west: ux - reach)
    print("supported:", m.isSupported, "tiles:", m.tiles.count, "bounds:", m.bounds.map { "\($0.south)..\($0.north)" } ?? "-")
    for t in m.tiles where t.bounds.intersects(area) {
        guard let li = t.levelIndex(unitsPerPixel: upp) else { continue }
        print("tile", t.number, "level", li, "bits", t.levels[li].bits)
        for si in t.subdivisions(level: li, in: area) {
            for f in t.features(sub: si) {
                var best = Double.infinity
                var i = 0
                while i + 1 < f.coords.count {
                    let d = hypot(Merc.x(unit: Int(f.coords[i])) - Merc.x(unit: ux), Merc.y(unit: Int(f.coords[i + 1])) - Merc.y(unit: uy)) * ws
                    best = min(best, d); i += 2
                }
                if best <= rpx { print(String(format: "  %@ type %x label=%d kind=%d  dPoint %.1f px  text=%@", f.kind == .point ? "pt" : (f.kind == .line ? "ln" : "pg"), f.type, f.label, f.labelKind, best, t.labelText(f) ?? "-")) }
            }
        }
    }
case "rnames":
    // osmprobe rnames <graph> <lat> <lon> <worldSize>: the name the tooltip finds in a region
    guard a.count == 6, let g = try? OSMGraph.load(from: URL(fileURLWithPath: a[2])), let lat = Double(a[3]), let lon = Double(a[4]), let ws = Double(a[5]) else { fail("usage: osmprobe rnames <graph> <lat> <lon> <worldSize>") }
    let t0 = Date()
    print(g.nameAt(lat: lat, lon: lon, worldSize: ws) ?? "-", String(format: "(%.1f ms)", Date().timeIntervalSince(t0) * 1000))
case "parse":
    // osmprobe parse <file> …: reads track files as the app does (for testing damaged files: it must never crash)
    for p in a.dropFirst(2) {
        let u = URL(fileURLWithPath: p)
        let f = GPXFile.load(u)
        print(u.lastPathComponent, f.map { "segments \($0.segments.count) waypoints \($0.waypoints.count) bounds \($0.minX)…\($0.maxX)" } ?? "none")
    }
case "loadgraph":
    // osmprobe loadgraph <graph> …: reads region networks (a damaged one must be refused, not crash)
    for p in a.dropFirst(2) {
        let t0 = Date()
        do { let g = try OSMGraph.load(from: URL(fileURLWithPath: p)); print(p, "ok", g.nodeCount, "nodes", String(format: "%.2f s", Date().timeIntervalSince(t0))) }
        catch { print(p, "refused:", error.localizedDescription) }
    }
case "loaddem":
    for p in a.dropFirst(2) {
        do { let d = try DEMGrid.load(from: URL(fileURLWithPath: p)); _ = d; print(p, "ok") }
        catch { print(p, "refused:", error.localizedDescription) }
    }
default: fail("unknown command")
}
