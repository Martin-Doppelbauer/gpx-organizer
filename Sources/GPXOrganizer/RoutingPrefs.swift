import SwiftUI
import BCCore

/// The kinds of ways whose weight can be set per profile in Settings → Routing.
enum RouteWay: String, CaseIterable, Identifiable {
    case motorway, trunk, primary, secondary, tertiary, minor, track, path, footway, cycleway, steps, rough, cobble, marked
    var id: String { rawValue }

    var title: String {
        switch self {
        case .motorway: return L("Motorways")
        case .trunk: return L("Trunk roads")
        case .primary: return L("Primary roads (federal roads)")
        case .secondary: return L("Secondary roads (country roads)")
        case .tertiary: return L("Tertiary roads (district roads)")
        case .minor: return L("Minor roads and streets")
        case .track: return L("Farm and forest tracks")
        case .path: return L("Paths and trails")
        case .footway: return L("Footways and pedestrian zones")
        case .cycleway: return L("Cycleways")
        case .steps: return L("Steps")
        case .rough: return L("Rough surfaces (gravel, dirt, grass)")
        case .cobble: return L("Cobblestones")
        case .marked: return L("Marked routes (cycle or hiking routes)")
        }
    }

    /// The `OSMClass` values this setting covers.
    var classes: [UInt32] {
        switch self {
        case .motorway: return [OSMClass.motorway]
        case .trunk: return [OSMClass.trunk]
        case .primary: return [OSMClass.primary]
        case .secondary: return [OSMClass.secondary]
        case .tertiary: return [OSMClass.tertiary]
        case .minor: return [OSMClass.unclassified, OSMClass.residential, OSMClass.living, OSMClass.service]
        case .track: return [OSMClass.track]
        case .path: return [OSMClass.path, OSMClass.bridleway]
        case .footway: return [OSMClass.footway, OSMClass.pedestrian]
        case .cycleway: return [OSMClass.cycleway]
        case .steps: return [OSMClass.steps]
        case .rough, .cobble, .marked: return []
        }
    }

    /// The settings that make sense for a profile.
    static func available(for p: RouteProfile) -> [RouteWay] {
        switch p {
        case .hiking, .jogging: return [.primary, .secondary, .tertiary, .minor, .track, .path, .footway, .cycleway, .steps, .rough, .cobble, .marked]
        case .mountainBike: return [.primary, .secondary, .tertiary, .minor, .track, .path, .footway, .cycleway, .rough, .cobble, .marked]
        case .touringBike, .roadBike: return [.primary, .secondary, .tertiary, .minor, .track, .path, .cycleway, .rough, .cobble, .marked]
        case .car, .motorcycle: return [.motorway, .trunk, .primary, .secondary, .tertiary, .minor, .track]
        }
    }
}

enum RouteLevel {
    static let names: [String] = [L("Never"), L("Avoid"), L("Less"), L("Normal"), L("More"), L("Prefer")]
    static let weights: [Float] = [0, 0.4, 0.7, 1.0, 1.5, 2.5]
    static let normal = 3
}

struct ProfilePrefs: Codable {
    var mode = 0                        // 0 fast, 1 short, 2 curvy
    var avoidFerries = false
    var avoidTolls = false
    var levels: [String: Int] = [:]     // RouteWay.rawValue -> index into RouteLevel (fast routes)
    var shortLevels: [String: Int]? = nil     // the same for short routes
    var curvyLevels: [String: Int]? = nil     // the same for winding routes

    /// The weights that belong to a kind of route (every kind keeps its own).
    func levels(for mode: Int) -> [String: Int] { mode == 1 ? (shortLevels ?? [:]) : (mode == 2 ? (curvyLevels ?? [:]) : levels) }
    mutating func setLevel(_ way: RouteWay, _ level: Int, mode: Int) {
        switch mode {
        case 1: var l = shortLevels ?? [:]; l[way.rawValue] = level; shortLevels = l
        case 2: var l = curvyLevels ?? [:]; l[way.rawValue] = level; curvyLevels = l
        default: levels[way.rawValue] = level
        }
    }
}

/// The routing wishes of the user, per profile (kept in the preferences).
@MainActor
final class RoutingPrefs: ObservableObject {
    static let shared = RoutingPrefs()
    static let order: [RouteProfile] = [.hiking, .jogging, .mountainBike, .touringBike, .roadBike, .motorcycle, .car]
    @Published private(set) var all: [String: ProfilePrefs] = [:]

    init() {
        if let d = UserDefaults.standard.data(forKey: "routingPrefs"), let v = try? JSONDecoder().decode([String: ProfilePrefs].self, from: d) { all = v }
    }

    /// Route on the data of downloaded regions when one covers the route (otherwise online).
    static var useLocal: Bool { UserDefaults.standard.object(forKey: "localRouting") as? Bool ?? true }

    func prefs(_ p: RouteProfile) -> ProfilePrefs { all[p.rawValue] ?? ProfilePrefs() }
    /// The kind of route that is used for a profile (winding routes only for motorcycles).
    func mode(_ p: RouteProfile) -> Int { let m = prefs(p).mode; return m == 2 && p != .motorcycle ? 0 : min(max(m, 0), 2) }
    func level(_ p: RouteProfile, _ w: RouteWay) -> Int { prefs(p).levels(for: mode(p))[w.rawValue] ?? RouteLevel.normal }

    func set(_ p: RouteProfile, _ change: (inout ProfilePrefs) -> Void) {
        var v = prefs(p)
        change(&v)
        all[p.rawValue] = v
        if let d = try? JSONEncoder().encode(all) { UserDefaults.standard.set(d, forKey: "routingPrefs") }
        NotificationCenter.default.post(name: .routingChanged, object: nil)
    }

    func reset(_ p: RouteProfile) { set(p) { $0 = ProfilePrefs() } }

    func options(for p: RouteProfile) -> RoutingOptions {
        let v = prefs(p)
        var o = RoutingOptions()
        o.mode = RoutingOptions.Mode(rawValue: v.mode) ?? .fast
        if o.mode == .curvy && p != .motorcycle { o.mode = .fast }
        o.avoidFerries = v.avoidFerries; o.avoidTolls = v.avoidTolls
        let levels = v.levels(for: mode(p))                         // the weights of the chosen kind of route
        for w in RouteWay.allCases {
            let level = levels[w.rawValue] ?? RouteLevel.normal
            let weight = RouteLevel.weights[min(max(level, 0), RouteLevel.weights.count - 1)]
            for c in w.classes { o.classWeight[Int(c)] = weight }
            switch w {
            case .rough: o.roughSurface = weight
            case .cobble: o.cobblestone = weight
            case .marked: o.markedRoute = weight
            default: break
            }
        }
        return o
    }
}
