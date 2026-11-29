import Foundation

/// Heights for a route from a map without height data (Garmin maps): the open-meteo.com elevation service
/// is asked for a few hundred sample points along the route; the rest is interpolated.
enum ElevationService {
    typealias Pt = (lat: Double, lon: Double)

    /// Short time limits: when the service does not answer, the program goes on without heights instead of waiting minutes.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 20
        return URLSession(configuration: c)
    }()

    static func elevations(for pts: [Pt], spacing: Double = 100, maxSamples: Int = 400,
                           progress: ((Int, Int) -> Void)? = nil, cancelled: () -> Bool) async -> [Double?]? {
        guard pts.count >= 2 else { return nil }
        // a downloaded region with elevation data: no request to the internet needed
        if let local = LocalRouting.shared.elevations(for: pts) { progress?(1, 1); return local }
        var cum = [0.0]
        for i in 1..<pts.count {
            let dy = (pts[i].lat - pts[i - 1].lat) * 111_320
            let dx = (pts[i].lon - pts[i - 1].lon) * 111_320 * cos(pts[i].lat * .pi / 180)
            cum.append(cum[i - 1] + hypot(dx, dy))
        }
        let total = cum.last!
        guard total > 0 else { return nil }
        // sample points: about every `spacing` metres (the terrain model has about 90 m resolution)
        let n = min(maxSamples, max(2, Int(total / spacing) + 2))
        var idx: [Int] = [], j = 0
        for k in 0..<n {
            let target = total * Double(k) / Double(n - 1)
            while j < pts.count - 1, cum[j] < target { j += 1 }
            if idx.last != j { idx.append(j) }
        }
        var heights: [Double] = []
        var from = 0
        while from < idx.count {
            if cancelled() { return nil }
            let chunk = idx[from..<min(idx.count, from + 100)]
            let lat = chunk.map { String(format: "%.5f", pts[$0].lat) }.joined(separator: ",")
            let lon = chunk.map { String(format: "%.5f", pts[$0].lon) }.joined(separator: ",")
            guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(lat)&longitude=\(lon)") else { return nil }
            var got: [Double]?
            var pause: UInt64 = 1_500_000_000
            for attempt in 0..<5 where got == nil {              // a busy server is asked again after a pause
                if attempt > 0 {
                    var waited: UInt64 = 0                       // in small steps, so that cancelling works at once
                    while waited < pause { try? await Task.sleep(nanoseconds: 250_000_000); waited += 250_000_000; if cancelled() { return nil } }
                }
                if cancelled() { return nil }
                if let (data, resp) = try? await session.data(from: url) {
                    let code = (resp as? HTTPURLResponse)?.statusCode
                    if code == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let e = json["elevation"] as? [Double], e.count == chunk.count { got = e }
                    else if code == 429 { pause = 15_000_000_000 }   // the limit per minute is reached: wait for the next minute
                }
            }
            guard let e = got else { return nil }
            heights += e
            from += 100
            progress?(min(from, idx.count), idx.count)
        }
        // interpolate along the distance
        var out = [Double?](repeating: nil, count: pts.count)
        var s = 0
        for i in 0..<pts.count {
            while s < idx.count - 2, cum[idx[s + 1]] < cum[i] { s += 1 }
            let a = cum[idx[s]], b = cum[idx[min(s + 1, idx.count - 1)]]
            let t = b > a ? min(1, max(0, (cum[i] - a) / (b - a))) : 0
            out[i] = heights[s] + (heights[min(s + 1, heights.count - 1)] - heights[s]) * t
        }
        return out
    }
}
