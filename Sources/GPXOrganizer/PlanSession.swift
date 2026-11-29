import SwiftUI
import AppKit
import BCCore

/// Route planning state: via points, routing profile and the computed route.
@MainActor
final class PlanSession: ObservableObject {
    struct Via: Identifiable, Equatable { let id = UUID(); var lat: Double; var lon: Double; var name = "" }
    private final class Token { var cancelled = false }

    @Published var vias: [Via] = []
    @Published var profile: RouteProfile = RouteProfile(rawValue: UserDefaults.standard.string(forKey: "routeProfile") ?? "") ?? .hiking { didSet { recompute() } }      // the profile of the last choice
    @Published private(set) var result: RouteResult?
    @Published private(set) var status = L("Click the map to set start and destination.")
    @Published private(set) var busy = false
    /// Set when the route was calculated on the local computer from a downloaded region (its name).
    @Published private(set) var routedBy: String?
    var onChange: (() -> Void)?         // the result changed (elevation profile)
    /// What the points and the profile looked like when the planning was last saved or opened from a file (or at the start).
    private var cleanState = ""
    private var state: String { profile.rawValue + "|" + vias.map { "\($0.lat),\($0.lon),\($0.name)" }.joined(separator: ";") }
    /// Points were set, moved, renamed … since then: leaving would lose work.
    var hasUnsavedWork: Bool { !vias.isEmpty && state != cleanState }
    func markSaved() { cleanState = state }
    var map: GarminMap? { didSet { recompute() } }
    /// Online map selected: route on OpenStreetMap data through brouter.de instead of a Garmin map.
    var online = false { didSet { if online != oldValue { recompute() } } }
    private var token = Token()

    /// Removes the notification observer when the session ends (otherwise every planning session would leave one behind).
    private final class ObserverBox { var token: NSObjectProtocol?; deinit { if let t = token { NotificationCenter.default.removeObserver(t) } } }
    private let routingObserver = ObserverBox()
    init(map: GarminMap?, online: Bool = false) {
        self.map = map; self.online = online
        // regions or the wishes for the routes changed: calculate again
        routingObserver.token = NotificationCenter.default.addObserver(forName: .routingChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.vias.count ?? 0 >= 2 { self?.recompute() } }
        }
    }

    /// "Finish route" was chosen before any start: the point is the end, the next point added becomes the start.
    private var pendingFinish = false
    /// A finish point was set: points added later go in front of it.
    var finished = false

    @discardableResult
    func addVia(lat: Double, lon: Double, name: String = "") -> Int {
        let v = Via(lat: lat, lon: lon, name: name)
        if pendingFinish { pendingFinish = false; vias.insert(v, at: 0); finished = true; recompute(); return 0 }
        if finished, !vias.isEmpty { let i = vias.count - 1; vias.insert(v, at: i); recompute(); return i }
        vias.append(v); recompute(); return vias.count - 1
    }

    func startAt(lat: Double, lon: Double, name: String = "") {
        let v = Via(lat: lat, lon: lon, name: name)
        if pendingFinish { pendingFinish = false; vias.insert(v, at: 0); finished = true }
        else if vias.isEmpty { vias = [v] }
        else { vias.insert(v, at: 0) }
        recompute()
    }

    func finishAt(lat: Double, lon: Double, name: String = "") {
        let v = Via(lat: lat, lon: lon, name: name)
        if vias.isEmpty { vias = [v]; pendingFinish = true; finished = true }
        else { vias.append(v); finished = true }          // an earlier end point stays as a via point
        recompute()
    }

    func insertNamed(at index: Int, lat: Double, lon: Double, name: String) {
        vias.insert(Via(lat: lat, lon: lon, name: name), at: max(0, min(index, vias.count)))
    }

    func insertVia(at index: Int, lat: Double, lon: Double) -> Int {
        let i = max(0, min(index, vias.count))
        vias.insert(Via(lat: lat, lon: lon), at: i); return i
    }

    func rename(_ id: UUID, _ name: String) {
        if let i = vias.firstIndex(where: { $0.id == id }) { vias[i].name = name }
    }

    /// Standard name of a point, shown while it has no name of its own.
    func defaultLabel(_ i: Int) -> String {
        if vias.count == 1 { return pendingFinish ? L("End") : L("Start") }
        return i == 0 ? L("Start") : (i == vias.count - 1 ? L("End") : "Via \(i)")
    }
    func title(_ i: Int) -> String { vias[i].name.isEmpty ? defaultLabel(i) : vias[i].name }

    func moveVia(_ i: Int, lat: Double, lon: Double) {
        guard vias.indices.contains(i) else { return }
        vias[i].lat = lat; vias[i].lon = lon
    }

    /// Reorders the points (drag in the list); the first one becomes the start, the last one the destination.
    func moveVias(from: IndexSet, to: Int) {
        vias.move(fromOffsets: from, toOffset: to); recompute()
    }

    func removeVia(_ id: UUID) {
        if finished, vias.last?.id == id { finished = false }
        vias.removeAll { $0.id == id }
        if vias.count <= 1 { pendingFinish = false; if vias.isEmpty { finished = false } }
        recompute()
    }
    func clear() { vias = []; finished = false; pendingFinish = false; recompute() }
    func reverse() { vias.reverse(); recompute() }

    func recompute() {
        token.cancelled = true
        let t = Token(); token = t
        guard vias.count >= 2 else {
            result = nil; busy = false
            status = vias.isEmpty ? L("Click the map to set start and destination.") : L("Set another point (destination).")
            onChange?()
            return
        }
        let pts = vias.map { (lat: $0.lat, lon: $0.lon) }
        let prof = profile
        let map = online ? nil : self.map
        if !online {
            guard let map, map.isSupported else { result = nil; status = L("No routable map selected."); onChange?(); return }
            if let r = map.routingRules, !r.isRoutable { result = nil; status = L("This map has no routable roads or paths."); onChange?(); return }
        }
        busy = true; status = L("Calculating …")
        let options = RoutingPrefs.shared.options(for: prof)
        let tryLocal = map == nil && RoutingPrefs.useLocal
        Task.detached(priority: .userInitiated) {
            let outcome: Result<(RouteResult, String?), Error>
            do {
                if let map { outcome = .success((try Router.plan(map: map, vias: pts, profile: prof, cancelled: { t.cancelled }), nil)) }
                else if tryLocal, let local = try LocalRouting.shared.plan(vias: pts, profile: prof, options: options, cancelled: { t.cancelled }) {
                    outcome = .success((local.result, local.region))
                }
                else { outcome = .success((try await OnlineRouter.plan(vias: pts, profile: prof, cancelled: { t.cancelled }), nil)) }
            } catch { outcome = .failure(error) }
            await MainActor.run {
                guard !t.cancelled else { return }
                self.busy = false
                switch outcome {
                case .success(let (r, region)): self.result = r; self.routedBy = region; self.status = ""; self.onChange?(); self.fetchElevations(for: r, token: t)
                case .failure(let e): self.result = nil; self.routedBy = nil; self.status = e.localizedDescription; self.onChange?()
                }
            }
        }
    }

    /// Maps without heights (Garmin): ask an elevation service for the route's heights, then refresh the profile.
    private func fetchElevations(for r: RouteResult, token t: Token) {
        guard r.elevations.isEmpty, r.points.count >= 2 else { return }
        let pts = r.points
        Task.detached(priority: .utility) {
            let e = await ElevationService.elevations(for: pts, cancelled: { t.cancelled })
            await MainActor.run {
                guard !t.cancelled, let e, self.result?.points.count == pts.count else { return }
                self.result?.elevations = e
                self.onChange?()
            }
        }
    }

    /// The planned route as a document (with heights when known).
    func routeDocument() -> GPXDocument? {
        guard let r = result, !r.points.isEmpty else { return nil }
        var d = GPXDocument(name: "Route")
        d.tracks = [GPXTrackData(name: "Route", isRoute: false, segments: [pointsWithHeights(r)])]
        return d
    }

    private func pointsWithHeights(_ r: RouteResult) -> [GPXPoint] {
        r.points.enumerated().map { GPXPoint(lat: $0.element.lat, lon: $0.element.lon, ele: $0.offset < r.elevations.count ? r.elevations[$0.offset] : nil) }
    }

    /// Document for saving: the planned route as a track plus the via points as waypoints.
    func document(name: String, waypoints: Bool = true) -> GPXDocument? {
        guard let r = result, !r.points.isEmpty else { return nil }
        var d = GPXDocument(name: name)
        d.tracks = [GPXTrackData(name: name, isRoute: false, segments: [pointsWithHeights(r)])]
        if waypoints {
            for i in vias.indices {
                // written as real markers (icon, color, size): they look and behave like markers, in the program and in the file
                var w = GPXWaypoint(point: GPXPoint(lat: vias[i].lat, lon: vias[i].lon), name: title(i), desc: "", sym: "Waypoint")
                let first = i == 0, last = i == vias.count - 1 && vias.count > 1
                w.markerIcon = first || last ? "flag" : "waypoint"
                w.markerColor = first ? "1AA633" : (last ? "D91F1F" : "1F6BF2")        // as the route points on the map: green, red, blue
                w.markerSize = 1.0
                d.waypoints.append(w)
            }
        }
        return d
    }
}

struct PlanPanel: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var plan: PlanSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Route Planning").font(.headline)
                Spacer()
                Button { model.stopPlanning() } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 20)).frame(width: 28, height: 26).contentShape(Rectangle()) }.buttonStyle(.plain)
            }
            Picker("Profile", selection: Binding(get: { plan.profile }, set: { plan.profile = $0; UserDefaults.standard.set($0.rawValue, forKey: "routeProfile") })) {
                ForEach(RouteProfile.allCases) { p in Label(L(p.title), systemImage: p.symbol).tag(p) }
            }
            .pickerStyle(.menu)
            if plan.routedBy != nil || (plan.result == nil && model.localRegionInView != nil) {          // the kind of route counts for routing on this computer
                let prefs = RoutingPrefs.shared
                Picker("", selection: Binding(get: { prefs.mode(plan.profile) }, set: { m in prefs.set(plan.profile) { $0.mode = m } })) {
                    Text("Fast").tag(0)
                    Text("Short").tag(1)
                    if plan.profile == .motorcycle { Text("Winding").tag(2) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if let region = plan.routedBy ?? (plan.result == nil ? model.localRegionInView : nil) {
                Text(L("Routing on the local computer (%@)", region)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else if plan.online {
                Text(L("Online routing (OpenStreetMap data, %@)", "\(OnlineRouter.host)")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else if let m = plan.map {
                Text(L("Map: %@", "\(m.name)")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 6) {
                if plan.busy { ProgressView().controlSize(.small) }
                if let r = plan.result {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "%.1f km", r.distance / 1000)).font(.title3).bold()
                        Text(durationText(r.estimatedDuration(plan.profile)) + " (\(L(plan.profile.title)))").font(.caption).foregroundStyle(.secondary)
                        if let c = r.climb { Text(String(format: "↑ %.0f m   ↓ %.0f m", c.up, c.down)).font(.caption).foregroundStyle(.secondary) }
                    }
                } else {
                    Text(plan.status).font(.caption).foregroundStyle(plan.busy ? Color.secondary : Color.orange)
                }
            }
            Divider()
            List {
                ForEach(Array(plan.vias.enumerated()), id: \.element.id) { i, v in
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).help("Drag to change the order")
                        Text("\(i + 1)").font(.caption.bold()).foregroundStyle(.white).frame(width: 18, height: 18)
                            .background(Circle().fill(badge(i)))
                        TextField(plan.defaultLabel(i), text: Binding(get: { v.name }, set: { plan.rename(v.id, $0) }))
                            .textFieldStyle(.plain).font(.body.bold()).lineLimit(1)
                        Spacer(minLength: 0)
                        Button { plan.removeVia(v.id) } label: { Image(systemName: "trash") }.buttonStyle(.plain)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.center(on: v.lat, v.lon) }
                }
                .onMove { from, to in plan.moveVias(from: from, to: to) }          // the list's own drag to reorder
            }
            HStack {
                Button("Reset") { plan.clear() }
                Button("Reverse") { plan.reverse() }.disabled(plan.vias.count < 2)
            }
            .controlSize(.small)
            HStack {
                Button { model.startSaveRoute() } label: { Label("Save …", systemImage: "square.and.arrow.down") }
                    .disabled(plan.result == nil)
                Button { model.startStages() } label: { Label("Stages …", systemImage: "calendar") }
                    .disabled(plan.result == nil)
                    .help("Split the route into days by distance or ascent")
            }
            Text("Click the map to set points; right-click for Start / Finish, or click a marker to use it. Drag a point or the route to reshape it. Drag the rows to change the order; click a name to rename the point.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.background)
    }

    /// Same colors as the numbered markers in the map.
    private func badge(_ i: Int) -> Color {
        i == 0 ? .green : (i == plan.vias.count - 1 ? .red : .blue)
    }

    private func label(_ i: Int) -> String {
        i == 0 ? L("Start") : (i == plan.vias.count - 1 ? L("End") : "Via \(i)")
    }

    private func durationText(_ s: Double) -> String {
        let m = Int((s / 60).rounded())
        return m >= 60 ? L("%@ h %@ min", "\(m / 60)", "\(m % 60)") : "\(m) min"
    }
}

extension AppModel {
    func startPlanning() {
        guard plan == nil else { return }
        guard confirmLeaveEdit() else { return }
        showPoints = false
        profileBeforePlan = showProfile
        let p = PlanSession(map: routingMap, online: routingOnline)
        p.onChange = { [weak self] in self?.updateProfile() }
        plan = p
        refreshLocalRegion()
        showProfile = true                 // the elevation profile of the planned route appears under the map
    }

    /// A GPX file that is a planned route (`<rte>` with route points): the planning opens with its points, the route is calculated anew.
    /// Returns false for everything else (tracks, marker files): those go to the point editor as usual.
    func openRouteInPlanner(_ id: String) -> Bool {
        let url = URL(fileURLWithPath: id)
        guard url.pathExtension.lowercased() == "gpx", let doc = GPXDocument.parse(url),
              !doc.tracks.isEmpty, doc.tracks.allSatisfy({ $0.isRoute }), let pts = doc.tracks.first?.segments.first, pts.count >= 2 else { return false }
        guard plan == nil || confirmReplacePlan() else { return true }       // the answer "no" keeps the planning as it is
        if plan != nil { plan = nil }
        startPlanning()
        guard let plan else { return true }
        // names of the route points (the reader of the document does not keep them): in file order
        var names: [String] = []
        if let text = try? String(contentsOf: url, encoding: .utf8),
           let re = try? NSRegularExpression(pattern: "<rtept\\b[^>]*?(?:/>|>(.*?)</rtept>)", options: [.dotMatchesLineSeparators]) {
            let ns = text as NSString
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                var n = ""
                if m.range(at: 1).location != NSNotFound {
                    let inner = ns.substring(with: m.range(at: 1))
                    if let r = inner.range(of: "<name>"), let e = inner.range(of: "</name>", range: r.upperBound..<inner.endIndex) {
                        n = String(inner[r.upperBound..<e.lowerBound]).replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
                    }
                }
                names.append(n)
            }
        }
        // the profile is part of the proposed file name ("Route <profile> <date>")
        let base = url.deletingPathExtension().lastPathComponent
        if let pr = RouteProfile.allCases.first(where: { base.contains(L($0.title)) || base.contains($0.title) }) { plan.profile = pr }
        plan.vias = pts.enumerated().map { i, p in PlanSession.Via(lat: p.lat, lon: p.lon, name: i < names.count ? names[i] : "") }
        for i in plan.vias.indices where plan.vias[i].name == plan.defaultLabel(i) { plan.vias[i].name = "" }        // standard names stay standard
        plan.recompute()
        plan.markSaved()
        foregroundPath = nil
        fitPoints(pts.map { (lat: $0.lat, lon: $0.lon) })
        return true
    }

    private func confirmReplacePlan() -> Bool {
        let a = NSAlert()
        a.messageText = L("Replace the route being planned?")
        a.informativeText = L("The route points of the file replace the ones you are working on. Save your route first if you want to keep it.")
        a.addButton(withTitle: L("Replace")); a.addButton(withTitle: L("Cancel"))
        return a.runModal() == .alertFirstButtonReturn
    }

    /// A click into the planning panel after another file was picked in the list: the planning is in front again. The picked track
    /// steps back, the route is calculated anew and shown completely, and its elevation profile returns.
    func resumePlanning() {
        guard let plan, foregroundPath != nil || selection != nil else { return }
        foregroundPath = nil
        selection = nil
        viewRevision += 1
        showProfile = true
        plan.recompute()
        if let r = plan.result, r.points.count >= 2 { fitPoints(r.points.map { (lat: $0.lat, lon: $0.lon) }) }
        updateProfile()
    }

    func stopPlanning() { plan = nil; localRegionInView = nil; showProfile = profileBeforePlan; if showProfile { updateProfile() } }

    /// Shows how the routing rules of the selected map were derived (for checking).
    func showRoutingRules() {
        let a = NSAlert()
        if selectedTileSource != nil {
            a.messageText = L("Online map")
            a.informativeText = L("Routes are calculated on OpenStreetMap data by %@ (BRouter profiles: hiking-mountain, trekking, fastbike, mtb, car-fast). The coordinates of the route points are sent to that server.", "\(OnlineRouter.host)")
        } else if let m = selectedMap, let r = m.routingRules {
            a.messageText = L("%@: routing rules", "\(m.name)")
            a.informativeText = (r.isRoutable ? L("Routable. ") : L("Not routable. ")) + L("Rules are derived from the map's data at every start.\n\n") + r.summary
        } else {
            a.messageText = L("Routing rules")
            a.informativeText = L("The map is still being analysed or has no usable data.")
        }
        a.runModal()
    }
}
