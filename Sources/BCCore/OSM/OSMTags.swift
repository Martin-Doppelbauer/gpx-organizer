import Foundation

/// What the router needs to know about a way, packed into 32 bits.
///
///  bits  0–4  class (OSMClass)
///        5–7  surface (OSMSurface)
///        8–9  oneway: 0 no, 1 along the way, 2 against it
///       10–11 foot: 0 default, 1 yes/designated, 2 no
///       12–13 bicycle: 0 default, 1 yes/designated, 2 no, 3 dismount
///       14–15 motor vehicles: 0 default, 1 yes, 2 no
///       16–18 sac_scale (0 none, 1 hiking … 7 difficult alpine)
///       19–21 mtb:scale + 1 (0 none)
///       22    bicycles may go against the oneway
///       23    part of a cycle route (relation)
///       24–25 cycle infrastructure beside the road: 0 none, 1 lane, 2 track
///       26    sidewalk
///       27    part of a hiking route (relation)
///       28–31 maxspeed / 10 (0 unknown)
public enum OSMClass {
    public static let motorway: UInt32 = 0, trunk: UInt32 = 1, primary: UInt32 = 2, secondary: UInt32 = 3, tertiary: UInt32 = 4
    public static let unclassified: UInt32 = 5, residential: UInt32 = 6, living: UInt32 = 7, service: UInt32 = 8, track: UInt32 = 9
    public static let path: UInt32 = 10, footway: UInt32 = 11, cycleway: UInt32 = 12, pedestrian: UInt32 = 13, steps: UInt32 = 14
    public static let bridleway: UInt32 = 15, ferry: UInt32 = 16
}

public enum OSMSurface {
    public static let unknown: UInt32 = 0, paved: UInt32 = 1, compacted: UInt32 = 2, gravel: UInt32 = 3, dirt: UInt32 = 4, soft: UInt32 = 5, cobble: UInt32 = 6
}

/// The tag keys that are looked at.
enum OSMKey: UInt8 {
    case none = 0, highway, surface, tracktype, oneway, access, foot, bicycle, motorVehicle, vehicle, sac, mtb, cycleway, junction
    case maxspeed, sidewalk, motorroad, onewayBicycle, area, route, toll, name, ref

    static let table: [String: OSMKey] = [
        "highway": .highway, "surface": .surface, "tracktype": .tracktype, "oneway": .oneway, "access": .access, "foot": .foot,
        "bicycle": .bicycle, "motor_vehicle": .motorVehicle, "vehicle": .vehicle, "sac_scale": .sac, "mtb:scale": .mtb,
        "cycleway": .cycleway, "cycleway:both": .cycleway, "cycleway:left": .cycleway, "cycleway:right": .cycleway,
        "junction": .junction, "maxspeed": .maxspeed, "sidewalk": .sidewalk, "sidewalk:both": .sidewalk, "sidewalk:left": .sidewalk,
        "sidewalk:right": .sidewalk, "motorroad": .motorroad, "oneway:bicycle": .onewayBicycle, "area": .area, "route": .route, "toll": .toll, "toll:motorcar": .toll, "name": .name, "ref": .ref,
    ]
}

struct WayTags {
    var highway = "", surface = "", tracktype = "", oneway = "", access = "", foot = "", bicycle = "", motorVehicle = "", vehicle = ""
    var name = "", ref = "", toll = "", route = "", sac = "", mtb = "", cycleway = "", junction = "", maxspeed = "", sidewalk = "", motorroad = "", onewayBicycle = "", area = ""

    mutating func set(_ k: OSMKey, _ v: String) {
        switch k {
        case .highway: highway = v
        case .surface: surface = v
        case .tracktype: tracktype = v
        case .oneway: oneway = v
        case .access: access = v
        case .foot: foot = v
        case .bicycle: bicycle = v
        case .motorVehicle: motorVehicle = v
        case .vehicle: vehicle = v
        case .sac: sac = v
        case .mtb: mtb = v
        case .cycleway: if cycleway.isEmpty || v == "track" { cycleway = v }
        case .junction: junction = v
        case .maxspeed: maxspeed = v
        case .sidewalk: if sidewalk.isEmpty || sidewalk == "no" || sidewalk == "none" { sidewalk = v }
        case .motorroad: motorroad = v
        case .onewayBicycle: onewayBicycle = v
        case .area: area = v
        case .route: route = v
        case .toll: if v == "yes" { toll = v }
        case .name: name = v
        case .ref: ref = v
        case .none: break
        }
    }

    /// Further flags: bit 0 = toll road.
    func flags() -> UInt8 { toll == "yes" ? 1 : 0 }

    /// Packs the tags; nil for ways that are no roads or paths for anybody.
    func attr() -> UInt32? {
        if area == "yes" { return nil }
        var cls: UInt32
        switch highway {
        case "motorway", "motorway_link": cls = OSMClass.motorway
        case "trunk", "trunk_link": cls = OSMClass.trunk
        case "primary", "primary_link": cls = OSMClass.primary
        case "secondary", "secondary_link": cls = OSMClass.secondary
        case "tertiary", "tertiary_link": cls = OSMClass.tertiary
        case "unclassified", "road": cls = OSMClass.unclassified
        case "residential": cls = OSMClass.residential
        case "living_street": cls = OSMClass.living
        case "service": cls = OSMClass.service
        case "track": cls = OSMClass.track
        case "path": cls = OSMClass.path
        case "footway": cls = OSMClass.footway
        case "cycleway": cls = OSMClass.cycleway
        case "pedestrian": cls = OSMClass.pedestrian
        case "steps": cls = OSMClass.steps
        case "bridleway": cls = OSMClass.bridleway
        default:
            if highway.isEmpty && route == "ferry" { cls = OSMClass.ferry } else { return nil }
        }
        var a = cls

        // surface (explicit, otherwise guessed from the track type)
        var s: UInt32 = OSMSurface.unknown
        switch surface {
        case "asphalt", "concrete", "paved", "concrete:plates", "concrete:lanes", "metal", "paving_stones", "bricks": s = OSMSurface.paved
        case "sett", "cobblestone", "unhewn_cobblestone", "cobblestone:flattened": s = OSMSurface.cobble
        case "compacted", "fine_gravel": s = OSMSurface.compacted
        case "gravel", "pebblestone", "rock", "stone": s = OSMSurface.gravel
        case "unpaved", "dirt", "ground", "earth", "wood": s = OSMSurface.dirt
        case "grass", "sand", "mud", "snow", "ice", "grass_paver", "woodchips", "clay": s = OSMSurface.soft
        default:
            switch tracktype {
            case "grade1": s = OSMSurface.paved
            case "grade2": s = OSMSurface.compacted
            case "grade3": s = OSMSurface.gravel
            case "grade4": s = OSMSurface.dirt
            case "grade5": s = OSMSurface.soft
            default: break
            }
        }
        a |= s << 5

        // oneway
        var ow: UInt32 = 0
        switch oneway {
        case "yes", "true", "1": ow = 1
        case "-1", "reverse": ow = 2
        default: if junction == "roundabout" || junction == "circular" { ow = 1 }
        }
        if cls == OSMClass.motorway && ow == 0 && oneway != "no" { ow = 1 }
        a |= ow << 8

        func state(_ v: String) -> UInt32 {
            switch v {
            case "yes", "designated", "permissive", "official": return 1
            case "no", "private": return 2
            case "dismount": return 3
            default: return 0
            }
        }
        // access rules: the most specific tag wins
        var footS: UInt32 = 0, bikeS: UInt32 = 0, motorS: UInt32 = 0
        if access == "no" || access == "private" { footS = 2; bikeS = 2; motorS = 2 }
        if vehicle == "no" || vehicle == "private" { bikeS = 2; motorS = 2 }
        if motorVehicle == "no" || motorVehicle == "private" { motorS = 2 }
        if motorVehicle == "yes" || motorVehicle == "designated" { motorS = 1 }
        let f = state(foot), b = state(bicycle)
        if f != 0 { footS = f == 3 ? 1 : f }
        if b != 0 { bikeS = b }
        if motorroad == "yes" { footS = 2; bikeS = 2 }
        a |= footS << 10 | bikeS << 12 | motorS << 14

        // difficulty scales
        var sacV: UInt32 = 0
        switch sac {
        case "hiking": sacV = 1
        case "mountain_hiking": sacV = 2
        case "demanding_mountain_hiking": sacV = 3
        case "alpine_hiking": sacV = 4
        case "demanding_alpine_hiking": sacV = 5
        case "difficult_alpine_hiking": sacV = 6
        default: break
        }
        a |= sacV << 16
        if let m = Int(mtb.prefix { $0.isNumber }), m >= 0 { a |= UInt32(min(7, m + 1)) << 19 }

        // bicycles against the oneway
        if ow != 0 && (onewayBicycle == "no" || cycleway.hasPrefix("opposite")) { a |= 1 << 22 }
        // cycle infrastructure beside the road
        switch cycleway {
        case "lane", "shared_lane", "opposite_lane", "share_busway", "shoulder": a |= 1 << 24
        case "track", "opposite_track", "separate": a |= 2 << 24
        default: break
        }
        if !sidewalk.isEmpty && sidewalk != "no" && sidewalk != "none" && sidewalk != "separate" || sidewalk == "separate" { a |= 1 << 26 }

        // maxspeed in 10 km/h steps
        if let v = Int(maxspeed.prefix { $0.isNumber }), v > 0 {
            let mph = maxspeed.contains("mph")
            let kmh = mph ? Int(Double(v) * 1.609) : v
            a |= UInt32(min(15, max(1, (kmh + 5) / 10))) << 28
        } else if maxspeed == "walk" { a |= 1 << 28 }
        return a
    }

}
