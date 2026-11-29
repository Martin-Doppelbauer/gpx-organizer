import Foundation

/// Kinds of places in a network (smaller = more important).
public enum OSMPlaceClass {
    public static let city: UInt32 = 0, town: UInt32 = 1, village: UInt32 = 2, hamlet: UInt32 = 3, suburb: UInt32 = 4
    public static let neighbourhood: UInt32 = 5, locality: UInt32 = 6, peak: UInt32 = 7

    /// The class of an OpenStreetMap `place` value, nil for kinds that are not wanted.
    static func of(place: String) -> UInt32? {
        switch place {
        case "city": return city
        case "town": return town
        case "village": return village
        case "hamlet": return hamlet
        case "suburb", "borough", "quarter": return suburb
        case "neighbourhood": return neighbourhood
        case "locality", "isolated_dwelling", "farm", "allotments": return locality
        default: return nil
        }
    }
}

extension OSMGraph {
    /// The text with an index of the table.
    func text(_ i: UInt32) -> String {
        let n = Int(i)
        guard n > 0, n + 1 < nameStart.count else { return "" }
        let a = Int(nameStart[n]), b = Int(nameStart[n + 1])
        guard a < b, b <= nameBytes.count else { return "" }
        return String(decoding: nameBytes[a..<b], as: UTF8.self)
    }

    /// Takes the texts (index 1…) into the table.
    func setTexts(_ list: [String]) {
        nameBytes = []; nameStart = [0, 0]                       // index 0 is "no text": an empty entry
        for t in list {
            nameBytes.append(contentsOf: Array(t.utf8))
            nameStart.append(UInt32(nameBytes.count))
        }
    }

    var allTexts: [String] { (1..<max(1, nameCount)).map { text(UInt32($0)) } }

    /// The name of the road, the place or the peak at (lat, lon) for the map zoom `worldSize` (pixels of the whole world): the number
    /// and the name of a road ("B 14 · Hauptstraße") or the name of a place. Nil when there is nothing.
    public func nameAt(lat: Double, lon: Double, worldSize: Double) -> String? {
        guard lat.isFinite, lon.isFinite, worldSize > 0, nameCount > 0 else { return nil }
        let metresPerPixel = 40_075_016.686 * cos(lat * .pi / 180) / worldSize
        // what the zoom shows: far away only the big places and roads, close up everything
        let placeLimit: UInt32 = worldSize < 131_072 ? 0 : (worldSize < 524_288 ? 1 : (worldSize < 2_097_152 ? 2 : (worldSize < 4_194_304 ? 4 : 7)))
        let roadLimit: UInt32 = worldSize < 262_144 ? 2 : (worldSize < 1_048_576 ? 4 : (worldSize < 4_194_304 ? 6 : 15))   // minor roads only from about zoom 14
        var best: (rank: Double, text: String)?
        // places
        let reach = 20 * metresPerPixel
        let mx = 111_320.0 * cos(lat * .pi / 180), my = 111_320.0
        let dLat = reach / my, dLon = reach / max(mx, 1)
        let la0 = Int32((lat - dLat) * 1e7), la1 = Int32((lat + dLat) * 1e7), lo0 = Int32((lon - dLon) * 1e7), lo1 = Int32((lon + dLon) * 1e7)
        for i in 0..<placeLat.count {
            let la = placeLat[i], lo = placeLon[i]
            guard la >= la0, la <= la1, lo >= lo0, lo <= lo1 else { continue }
            let cls = placeInfo[i] & 15
            if cls > placeLimit { continue }
            let d = hypot((Double(lo) * 1e-7 - lon) * mx, (Double(la) * 1e-7 - lat) * my) / metresPerPixel
            let r = cls == OSMPlaceClass.peak ? 9.0 : 20.0
            if d > r { continue }
            let rank = cls == OSMPlaceClass.peak ? d + 1 : d - 6
            if rank < (best?.rank ?? .infinity) { best = (rank, text(placeInfo[i] >> 4)) }
        }
        // roads
        if !edgeName.isEmpty, !edgeFrom.isEmpty {
            let s = snap(lat: lat, lon: lon, maxMeters: 7 * metresPerPixel, usable: { e in
                (self.edgeName[e] != 0 || self.edgeRef[e] != 0) && (self.edgeAttr[e] & 31) <= roadLimit
            })
            if let s {
                let d = s.distance / metresPerPixel
                var parts: [String] = []
                for t in [edgeRef[s.edge], edgeName[s.edge]] where t != 0 { let x = text(t); if !x.isEmpty && !parts.contains(x) { parts.append(x) } }
                if !parts.isEmpty, d < (best?.rank ?? .infinity) { best = (d, parts.joined(separator: " · ")) }
            }
        }
        return best?.text
    }
}
