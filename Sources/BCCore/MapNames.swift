import Foundation

/// Names and road numbers of the map objects at a place, read from the vector data of the installed Garmin maps (works for
/// every map the program shows, also the online ones): the name of a town or village, a street, a river, a lake, the numbers of
/// motorways, federal, state and district roads. Instant: only the few map areas around the place are looked at.
public struct NameHit {
    public let title: String
    public let detail: String
}

extension Tile {
    /// All texts of a feature (a road can have a number and a name).
    func allLabels(_ f: Feature) -> [String] {
        ensureLoaded()
        guard f.labelKind == 2, let n = net, net1Off != 0 else { return labelText(f).map { [$0] } ?? [] }
        var out: [String] = []
        var p = net1Off + (f.label << net1Shift)
        for _ in 0..<4 {
            guard p + 3 <= n.size else { break }
            let v = n.u24(p); p += 3
            if v & 0x400000 == 0, let t = labelText(at: v & 0x3FFFFF) { out.append(t) }
            if v & 0x800000 != 0 { break }
        }
        return out
    }
}

public enum MapNames {
    /// From this map zoom (pixels of the whole world; 2^22 = zoom 14) on the very local names appear.
    static let localZoom = 4_194_304.0

    /// The most fitting name at (lat, lon) for the map zoom `worldSize` (pixels of the whole world), or nil.
    /// `maps` in the order of preference; the first map that knows something there decides.
    public static func lookup(maps: [GarminMap], lat: Double, lon: Double, worldSize: Double) -> NameHit? {
        guard lat.isFinite, lon.isFinite, worldSize > 0 else { return nil }
        let ux = Int(lon / degPerUnit), uy = Int(lat / degPerUnit)
        let unitsPerPixel = unitsPerCircle / worldSize
        let reach = Int(24 * unitsPerPixel) + 1
        let area = Bounds(north: uy + reach, east: ux + reach, south: uy - reach, west: ux - reach)
        let point = Bounds(north: uy, east: ux, south: uy, west: ux)
        let px = (Merc.x(unit: ux), Merc.y(unit: uy))
        for map in maps where map.isSupported {
            guard let b = map.bounds, b.intersects(point) else { continue }
            struct Cand { let d: Double; let rank: Double; let texts: [String]; let isLine: Bool }
            var cands: [Cand] = []
            for t in map.tiles where t.bounds.intersects(area) {
                guard let li = t.levelIndex(unitsPerPixel: unitsPerPixel) else { continue }
                for si in t.subdivisions(level: li, in: area) {
                    for f in t.features(sub: si) where f.labelKind != 0 && f.coords.count >= 2 {
                        var d = Double.infinity, rank = Double.infinity
                        switch f.kind {
                        case .point:
                            let isPlace = (0x01...0x0c).contains(f.type)
                            let isPeak = f.type == 0x66 && f.subtype == 0x16
                            let isPOI = (0x11...0x30).contains(f.type) || f.type >= 0x10000
                            guard isPlace || isPeak || isPOI else { continue }
                            d = dist(px, Merc.x(unit: Int(f.coords[0])), Merc.y(unit: Int(f.coords[1]))) * worldSize
                            if isPlace { if d <= 20 { rank = d - 6 } }            // a place name wins when the pointer is close to the place
                            else if d <= 9 { rank = d + 1 }
                        case .line:
                            // far away only the main roads (motorway … district road) and waters; streets of towns, paths and the
                            // names of hiking or cycling routes only when zoomed in closely (about zoom 14)
                            let main = (0x01...0x04).contains(f.type) || [0x18, 0x1f, 0x26, 0x1b].contains(f.type)
                            guard main || worldSize >= localZoom else { continue }
                            d = minDistance(px, f.coords) * worldSize
                            if d <= 7 { rank = d }
                        case .polygon:
                            // every area with a name (also types the drawing style does not know: nature reserves, protected areas, forests …);
                            // not the outline of the map itself, buildings and car parks
                            guard f.type != 0x4b, ![0x13, 0x04, 0x05].contains(f.type) || worldSize >= localZoom, contains(f.coords, ux, uy) else { continue }
                            d = 0; rank = 100 + log10(max(extent(f.coords), 1))      // areas (town, lake, park): only when nothing closer; the smaller the better
                        }
                        guard rank.isFinite else { continue }
                        // heights (contour lines) and other pure numbers say nothing
                        let parts = t.allLabels(f).filter { $0.contains(where: { $0.isLetter }) }
                        guard !parts.isEmpty else { continue }
                        // the outline of a map area carries the name of the map (or of its tile): that is no place
                        if f.kind == .polygon, parts.allSatisfy({ Self.simple($0) == Self.simple(map.name) || Self.simple(map.name).contains(Self.simple($0)) }) { continue }
                        cands.append(Cand(d: d, rank: rank, texts: parts, isLine: f.kind == .line))
                    }
                }
            }
            guard let best = cands.min(by: { $0.rank < $1.rank }) else { continue }
            if best.isLine {
                // a road: its name and its number(s) (they are often separate objects on the same road)
                var out: [String] = []
                for c in cands.filter({ $0.isLine && $0.d <= best.d + 2.5 }).sorted(by: { $0.d < $1.d }) {
                    for t in c.texts where !out.contains(t) { out.append(t) }
                }
                return NameHit(title: String(out.prefix(3).joined(separator: " · ").prefix(240)), detail: "")
            }
            return NameHit(title: String(best.texts.joined(separator: " · ").prefix(240)), detail: "")
        }
        return nil
    }

    private static func simple(_ s: String) -> String {
        String(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func dist(_ a: (Double, Double), _ x: Double, _ y: Double) -> Double { hypot(a.0 - x, a.1 - y) }

    /// Distance (Mercator units) from the point to a polyline of map units.
    private static func minDistance(_ p: (Double, Double), _ c: [Int32]) -> Double {
        var best = Double.infinity
        var i = 0
        var ax = Merc.x(unit: Int(c[0])), ay = Merc.y(unit: Int(c[1]))
        i = 2
        while i + 1 < c.count {
            let bx = Merc.x(unit: Int(c[i])), by = Merc.y(unit: Int(c[i + 1])); i += 2
            let dx = bx - ax, dy = by - ay
            let l2 = dx * dx + dy * dy
            var t = l2 == 0 ? 0 : ((p.0 - ax) * dx + (p.1 - ay) * dy) / l2
            t = max(0, min(1, t))
            best = min(best, hypot(p.0 - (ax + t * dx), p.1 - (ay + t * dy)))
            ax = bx; ay = by
        }
        return best
    }

    private static func contains(_ c: [Int32], _ x: Int, _ y: Int) -> Bool {
        var inside = false
        var j = c.count - 2
        var i = 0
        while i + 1 < c.count {
            let xi = Double(c[i]), yi = Double(c[i + 1]), xj = Double(c[j]), yj = Double(c[j + 1])
            if (yi > Double(y)) != (yj > Double(y)), Double(x) < (xj - xi) * (Double(y) - yi) / (yj - yi) + xi { inside.toggle() }
            j = i; i += 2
        }
        return inside
    }

    private static func extent(_ c: [Int32]) -> Double {
        var minX = Double.infinity, maxX = -Double.infinity, minY = Double.infinity, maxY = -Double.infinity
        var i = 0
        while i + 1 < c.count { minX = min(minX, Double(c[i])); maxX = max(maxX, Double(c[i])); minY = min(minY, Double(c[i + 1])); maxY = max(maxY, Double(c[i + 1])); i += 2 }
        return (maxX - minX) * (maxY - minY)
    }
}
