import Foundation

/// The home point: set with the right-click menu of the map, shown there as a marker (a small house by default) and used as the start
/// of a route when only "Finish Route Here" is chosen. It is kept in the program settings only, not in any file.
enum HomePoint {
    struct Info { var lat: Double; var lon: Double; var name: String; var icon: String }
    static let defaultIcon = "home"

    nonisolated(unsafe) static var info: Info? = load()

    private static func load() -> Info? {
        let d = UserDefaults.standard
        guard let lat = d.object(forKey: "homeLat") as? Double, let lon = d.object(forKey: "homeLon") as? Double,
              lat.isFinite, lon.isFinite else { return nil }
        return Info(lat: lat, lon: lon, name: d.string(forKey: "homeName") ?? "", icon: d.string(forKey: "homeIcon") ?? defaultIcon)
    }

    static func set(lat: Double, lon: Double, name: String) {
        let d = UserDefaults.standard
        d.set(lat, forKey: "homeLat"); d.set(lon, forKey: "homeLon"); d.set(name, forKey: "homeName")
        info = Info(lat: lat, lon: lon, name: name, icon: info?.icon ?? defaultIcon)       // a new place keeps the chosen icon
    }

    static func setIcon(_ id: String) {
        UserDefaults.standard.set(id, forKey: "homeIcon")
        info?.icon = id
    }

    static func clear() {
        let d = UserDefaults.standard
        for k in ["homeLat", "homeLon", "homeName"] { d.removeObject(forKey: k) }
        info = nil
    }
}
