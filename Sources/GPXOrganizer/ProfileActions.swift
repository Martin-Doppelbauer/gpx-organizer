import Foundation
import BCCore

extension AppModel {
    /// Zoom the map so that all given points are visible.
    func fitPoints(_ pts: [(lat: Double, lon: Double)]) {
        let pts = pts.filter { abs($0.lat) <= 90 && abs($0.lon) <= 180 }           // never move the map to an impossible place
        guard !pts.isEmpty else { return }
        let xs = pts.map { Merc.x(lon: $0.lon) }, ys = pts.map { Merc.y(lat: $0.lat) }
        let x0 = xs.min()!, x1 = xs.max()!, y0 = ys.min()!, y1 = ys.max()!
        let w = max(x1 - x0, 2e-7), h = max(y1 - y0, 2e-7)
        let ws = min(Double(view.width) * 0.8 / w, Double(view.height) * 0.8 / h)
        view.mx = (x0 + x1) / 2; view.my = (y0 + y1) / 2
        view.worldSize = max(1024.0, min(67108864.0, ws))
        viewRevision += 1
    }

    /// Click in the elevation profile: select that point (when editing) and move the map to it.
    func profileClick(distance d: Double, extend: Bool) {
        if extend, let a = profileAnchor { profileRange(a, d); return }
        profileAnchor = d
        profileHighlight = nil
        if let e = edit, let r = e.nearestRow(distance: d) {
            e.selection = [r.id]
            center(on: r.lat, r.lon)
        } else if let p = profile, let i = nearestIndex(p, d) {
            center(on: p.lat[i], p.lon[i])
        }
    }

    /// Range in the profile (metres): selects the points (when editing), shows the range on the map and in the list.
    func profileRange(_ a: Double, _ b: Double) {
        if let e = edit {
            let rows = e.rows(inDistance: a, b)
            guard !rows.isEmpty else { return }
            e.selection = Set(rows.map { $0.id })
            fitPoints(rows.map { ($0.lat, $0.lon) })
        } else if let p = profile {
            let lo = min(a, b), hi = max(a, b)
            let pts = zip(p.lat, zip(p.lon, p.dist)).filter { $0.1.1 >= lo && $0.1.1 <= hi }.map { (lat: $0.0, lon: $0.1.0) }
            profileHighlight = (lo, hi)
            fitPoints(pts)
        }
    }

    /// While the yellow range is moved: the map follows so that the whole range stays in view (the map moves just as far as needed;
    /// when the range is longer than the map is wide at this zoom, the map zooms out to show all of it).
    func keepRangeVisible(_ p: Profile) {
        guard let h = profileHighlight, view.width > 0, view.height > 0, p.dist.count == p.lat.count, p.dist.count == p.lon.count else { return }
        let lo = min(h.0, h.1), hi = max(h.0, h.1)
        var x0 = Double.infinity, x1 = -Double.infinity, y0 = Double.infinity, y1 = -Double.infinity
        for i in p.dist.indices where p.dist[i] >= lo && p.dist[i] <= hi {
            let x = Merc.x(lon: p.lon[i]), y = Merc.y(lat: p.lat[i])
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        }
        guard x0.isFinite else { return }
        let marginShare = 0.08
        let availW = Double(view.width) * (1 - 2 * marginShare), availH = Double(view.height) * (1 - 2 * marginShare)
        // too big for the map at this zoom: zoom out (never in)
        let needW = (x1 - x0) * view.worldSize, needH = (y1 - y0) * view.worldSize
        if needW > availW || needH > availH {
            let f = min(availW / max(needW, 1e-9), availH / max(needH, 1e-9))
            view.worldSize = max(1024.0, view.worldSize * f)
        }
        // then move the map just enough: the range must lie inside the visible part
        let halfW = Double(view.width) / 2 / view.worldSize, halfH = Double(view.height) / 2 / view.worldSize
        let mw = marginShare * Double(view.width) / view.worldSize, mh = marginShare * Double(view.height) / view.worldSize
        let left = view.mx - halfW + mw, right = view.mx + halfW - mw, top = view.my - halfH + mh, bottom = view.my + halfH - mh
        var dx = 0.0, dy = 0.0
        if x0 < left { dx = x0 - left } else if x1 > right { dx = x1 - right }
        if y0 < top { dy = y0 - top } else if y1 > bottom { dy = y1 - bottom }
        view.mx += dx; view.my += dy
        viewRevision += 1
    }

    private func nearestIndex(_ p: Profile, _ d: Double) -> Int? {
        guard !p.dist.isEmpty else { return nil }
        var best = 0, bd = Double.infinity
        for (i, v) in p.dist.enumerated() where abs(v - d) < bd { bd = abs(v - d); best = i }
        return best
    }
}
