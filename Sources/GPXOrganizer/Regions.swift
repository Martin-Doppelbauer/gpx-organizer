import SwiftUI
import AppKit
import BCCore

/// A region that was downloaded and prepared for routing on the local computer.
struct RegionInfo: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var installed: Date
    var graphBytes: Int64
    var demBytes: Int64
    var minLat: Double, maxLat: Double, minLon: Double, maxLon: Double
    /// Where the region really has data: one bit per cell of `cell` degrees over the bounding rectangle (see `OSMGraph.coverage`).
    /// Regions without it (older entries) are judged by the rectangle alone.
    var cell: Double?
    var mask: Data?
    var bytes: Int64 { graphBytes + demBytes }
    var area: Double { (maxLat - minLat) * (maxLon - minLon) }

    /// The coarse coverage for a prepared network: cells of 0.1° (about 7 × 11 km), larger for huge areas so the map stays small.
    static func coverage(of g: OSMGraph) -> (cell: Double, mask: Data) {
        let b = g.bounds
        let cell = max(0.1, ((b.maxLat - b.minLat) * (b.maxLon - b.minLon) / 60_000).squareRoot())
        return (cell, g.coverage(cell: cell).bits)
    }

    func contains(_ p: (lat: Double, lon: Double), margin: Double = 0.01) -> Bool {
        guard p.lat >= minLat - margin && p.lat <= maxLat + margin && p.lon >= minLon - margin && p.lon <= maxLon + margin else { return false }
        guard let cell, let mask, cell > 0 else { return true }
        let w = Int((maxLon - minLon) / cell) + 1, h = Int((maxLat - minLat) / cell) + 1
        guard mask.count * 8 >= w * h else { return true }
        let cx = Int((p.lon - minLon) / cell), cy = Int((p.lat - minLat) / cell)
        // the cell of the place and its neighbours: the edge of the data is not sharp, and a place just outside still snaps to a road
        for y in max(0, cy - 1)...min(h - 1, max(0, cy + 1)) {
            for x in max(0, cx - 1)...min(w - 1, max(0, cx + 1)) {
                let k = y * w + x
                if mask[mask.startIndex + (k >> 3)] & (1 << UInt8(k & 7)) != 0 { return true }
            }
        }
        return false
    }
}

/// One entry of the list of regions that can be downloaded (continents, countries, parts of countries).
struct CatalogNode: Identifiable, Hashable {
    let id: String
    let name: String
    let pbf: URL?
    var children: [CatalogNode]?
}

// MARK: routing with the installed regions (usable from any thread)

final class LocalRouting: @unchecked Sendable {
    static let shared = LocalRouting()
    private let lock = NSLock()
    private let routeLock = NSLock()
    private var regions: [RegionInfo] = []
    private let folder = RegionManager.folder
    private var loaded: [(id: String, router: OSMRouter)] = []
    private var dems: [String: DEMGrid] = [:]
    private var merged: (key: String, router: OSMRouter)?

    func setRegions(_ r: [RegionInfo]) {
        lock.lock()
        regions = r
        loaded.removeAll { l in !r.contains { $0.id == l.id } }
        dems = dems.filter { d in r.contains { $0.id == d.key } }
        if let m = merged, !m.key.split(separator: ",").allSatisfy({ id in r.contains { $0.id == String(id) } }) { merged = nil }
        lock.unlock()
    }

    /// The router of a region. The files are read without holding the lock, so the window (which asks for the regions while the map
    /// is moved) never waits for a big file.
    /// Held while a region file is read: a big region must never be in memory twice because two lookups wanted it at the same time.
    private let loadLock = NSLock()

    /// `wait: false` (the names under the pointer) gives nil at once while another region is being read, instead of waiting for it.
    private func region(_ id: String, wait: Bool = true) -> OSMRouter? {
        lock.lock()
        let known = loaded.first(where: { $0.id == id })?.router
        lock.unlock()
        if let known { return known }
        if wait { loadLock.lock() } else if !loadLock.try() { return nil }
        defer { loadLock.unlock() }
        lock.lock()
        let meanwhile = loaded.first(where: { $0.id == id })?.router            // read by the one we waited for
        lock.unlock()
        if let meanwhile { return meanwhile }
        guard let g = try? OSMGraph.load(from: folder.appendingPathComponent("\(id).graph")) else { return nil }
        let r = OSMRouter(graph: g, dem: dem(id))
        lock.lock(); defer { lock.unlock() }
        if let again = loaded.first(where: { $0.id == id }) { return again.router }
        loaded.append((id, r))
        if loaded.count > 2 { loaded.removeFirst() }               // memory: keep the two latest
        return r
    }

    /// The elevation model of a region (read once, without holding the lock).
    private func dem(_ id: String) -> DEMGrid? {
        lock.lock(); let known = dems[id]; lock.unlock()
        if let known { return known }
        guard let d = try? DEMGrid.load(from: folder.appendingPathComponent("\(id).dem")) else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let again = dems[id] { return again }
        dems[id] = d
        return d
    }

    /// Regions whose area contains all the points, the smallest first.
    private func candidates(_ pts: [(lat: Double, lon: Double)]) -> [RegionInfo] {
        lock.lock(); defer { lock.unlock() }
        return regions.filter { r in pts.allSatisfy { r.contains($0) } }.sorted { $0.area < $1.area }
    }

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return regions.isEmpty }

    /// The name of the road (with its number), place or peak at a position, from the downloaded regions (nil: no region there or nothing found).
    /// The first call for a region reads its file, which can take a moment; call it off the main thread.
    func nameAt(lat: Double, lon: Double, worldSize: Double) -> String? {
        for info in candidates([(lat, lon)]) {
            guard let r = region(info.id, wait: false) else { continue }
            if let n = r.graph.nameAt(lat: lat, lon: lon, worldSize: worldSize) { return n }
        }
        return nil
    }

    /// The name of the region that covers all the points; when several regions together do, their names.
    func regionName(covering pts: [(lat: Double, lon: Double)]) -> String? {
        if let one = candidates(pts).first { return one.name }
        lock.lock(); defer { lock.unlock() }
        var names = Set<String>()
        for p in pts {
            guard let r = regions.first(where: { $0.contains(p) }) else { return nil }
            names.insert(r.name)
        }
        return names.sorted().joined(separator: ", ")
    }

    /// The regions that together may carry a route between the points (all that touch the area around them), nil when the
    /// points are not covered or one region would do.
    private func neighbours(_ pts: [(lat: Double, lon: Double)]) -> [RegionInfo]? {
        lock.lock(); defer { lock.unlock() }
        guard let first = pts.first else { return nil }
        var minLat = first.lat, maxLat = first.lat, minLon = first.lon, maxLon = first.lon
        for p in pts { minLat = min(minLat, p.lat); maxLat = max(maxLat, p.lat); minLon = min(minLon, p.lon); maxLon = max(maxLon, p.lon) }
        let pad = 0.25
        let set = regions.filter { $0.maxLat >= minLat - pad && $0.minLat <= maxLat + pad && $0.maxLon >= minLon - pad && $0.minLon <= maxLon + pad }
        guard set.count >= 2, pts.allSatisfy({ p in set.contains { $0.contains(p) } }) else { return nil }
        return set.sorted { $0.id < $1.id }
    }

    /// A route calculated on the data of installed regions; nil when no region (or no group of neighbouring regions) can route the points.
    func plan(vias: [(lat: Double, lon: Double)], profile: RouteProfile, options: RoutingOptions,
              cancelled: () -> Bool) throws -> (result: RouteResult, region: String)? {
        for info in candidates(vias) {
            guard let r = region(info.id) else { continue }
            routeLock.lock()
            defer { routeLock.unlock() }
            do {
                let res = try r.plan(vias: vias, profile: profile, options: options, cancelled: cancelled)
                return (res, info.name)
            } catch RouteError.cancelled { throw RouteError.cancelled }
            catch { continue }
        }
        // no single region does: put the neighbouring regions together into one network
        guard let set = neighbours(vias) else { return nil }
        routeLock.lock()
        defer { routeLock.unlock() }
        let key = set.map(\.id).joined(separator: ",")
        lock.lock(); var router = merged?.key == key ? merged?.router : nil; lock.unlock()
        if router == nil {
            let need = set.reduce(Int64(0)) { $0 + $1.graphBytes }
            // the merged network needs about as much memory as the files together
            // (while the network is put together the files exist twice in memory: stay below a fifth)
            if need > Int64(ProcessInfo.processInfo.physicalMemory / 5) { return nil }
            loadLock.lock()                      // no region is read at the same time (memory)
            defer { loadLock.unlock() }
            var graphs: [OSMGraph] = []
            for r in set {
                guard let g = try? OSMGraph.load(from: folder.appendingPathComponent("\(r.id).graph")) else { return nil }
                graphs.append(g)
                if cancelled() { throw RouteError.cancelled }
            }
            lock.lock(); loaded.removeAll(); lock.unlock()
            router = OSMRouter(graph: OSMGraph.merge(graphs))
            lock.lock(); merged = (key, router!); lock.unlock()
        }
        do {
            var res = try router!.plan(vias: vias, profile: profile, options: options, cancelled: cancelled)
            res.elevations = res.points.map { elevation(lat: $0.lat, lon: $0.lon) }
            // the regions the route runs through
            lock.lock()
            let step = max(1, res.points.count / 200)
            var names = Set<String>()
            for i in stride(from: 0, to: res.points.count, by: step) {
                if let r = regions.first(where: { $0.contains(res.points[i], margin: 0) }) { names.insert(r.name) }
            }
            lock.unlock()
            return (res, names.sorted().joined(separator: ", "))
        } catch RouteError.cancelled { throw RouteError.cancelled }
        catch { return nil }
    }

    /// The height at a place from the elevation model of any installed region that covers it.
    private func elevation(lat: Double, lon: Double) -> Double? {
        lock.lock(); let list = regions.filter { $0.contains((lat, lon), margin: 0) }; lock.unlock()
        for r in list {
            if let d = dem(r.id), let e = d.elevation(lat: lat, lon: lon) { return e }
        }
        return nil
    }

    /// Heights from the elevation models of the installed regions (nil: they cover too little of the points).
    func elevations(for pts: [(lat: Double, lon: Double)]) -> [Double?]? {
        guard !pts.isEmpty, !isEmpty else { return nil }
        let e = pts.map { elevation(lat: $0.lat, lon: $0.lon) }
        return e.filter({ $0 != nil }).count * 10 >= pts.count * 9 ? e : nil
    }
}

// MARK: region manager

@MainActor
final class RegionManager: ObservableObject {
    static let shared = RegionManager()
    nonisolated static var folder: URL {
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GPX Organizer/Regions", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }

    struct Job {
        var text = ""
        var fraction: Double?
        var failed = false
    }

    @Published private(set) var installed: [RegionInfo] = []
    @Published private(set) var catalog: [CatalogNode] = []
    @Published private(set) var catalogNote = ""
    @Published private(set) var jobs: [String: Job] = [:]
    @Published private(set) var sizes: [String: Int64] = [:]
    @Published private(set) var freeBytes: Int64 = 0
    /// Regions whose files were made by another version of the program (they cannot be used; delete and download again).
    @Published private(set) var outdated: Set<String> = []
    private var names: [String: String] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var downloads: [String: URLSessionDownloadTask] = [:]
    private var asked: Set<String> = []
    private var sizeQueue: [CatalogNode] = []
    private var sizeActive = 0

    /// For the small requests (list of regions, sizes): a server that does not answer is given up after 20 seconds.
    private static let web: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 40
        return URLSession(configuration: c)
    }()

    private var infoFile: URL { Self.folder.appendingPathComponent("regions.json") }
    private var catalogFile: URL { Self.folder.appendingPathComponent("catalog.json") }

    init() {
        if let d = try? Data(contentsOf: infoFile), let list = try? JSONDecoder().decode([RegionInfo].self, from: d) { installed = list }
        outdated = Set(installed.filter { !OSMGraph.isCurrentFormat(Self.folder.appendingPathComponent("\($0.id).graph")) }.map(\.id))
        LocalRouting.shared.setRegions(installed.filter { !outdated.contains($0.id) })
        refreshFree()
        // leftovers of an interrupted download or preparation (several GB) are of no use
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("source", isDirectory: true))
        Task { await adoptUnregistered() }
    }

    var installedBytes: Int64 { installed.reduce(0) { $0 + $1.bytes } }

    func refreshFree() {
        let v = try? Self.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        freeBytes = v?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func save() {
        if let d = try? JSONEncoder().encode(installed) { try? d.write(to: infoFile, options: .atomic) }
        LocalRouting.shared.setRegions(installed.filter { !outdated.contains($0.id) })
        refreshFree()
        NotificationCenter.default.post(name: .routingChanged, object: nil)
    }

    /// Prepared regions that have no entry yet (for example copied here by hand) are taken over; reading them happens in the background.
    private func adoptUnregistered() async {
        let known = Set(installed.map(\.id))
        let folder = Self.folder
        let found: [RegionInfo] = await Task.detached(priority: .utility) {
            var out: [RegionInfo] = []
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for f in files where f.pathExtension == "graph" {
                let id = f.deletingPathExtension().lastPathComponent
                if known.contains(id) || !OSMGraph.isCurrentFormat(f) { continue }
                guard let g = try? OSMGraph.load(from: f) else { continue }
                let b = g.bounds
                let cov = RegionInfo.coverage(of: g)
                let size = { (u: URL) in ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0) }
                out.append(RegionInfo(id: id, name: id.replacingOccurrences(of: "-", with: " ").capitalized, installed: Date(),
                                      graphBytes: size(f), demBytes: size(folder.appendingPathComponent("\(id).dem")),
                                      minLat: b.minLat, maxLat: b.maxLat, minLon: b.minLon, maxLon: b.maxLon, cell: cov.cell, mask: cov.mask))
            }
            return out
        }.value
        if !found.isEmpty { installed += found; save() }
        // regions saved before the coverage map existed get one (one region at a time, in the background)
        for r in installed where r.mask == nil && !outdated.contains(r.id) {
            let f = folder.appendingPathComponent("\(r.id).graph")
            let cov: (cell: Double, mask: Data)? = await Task.detached(priority: .utility) {
                guard let g = try? OSMGraph.load(from: f) else { return nil }
                return RegionInfo.coverage(of: g)
            }.value
            if let cov, let i = installed.firstIndex(where: { $0.id == r.id }) {
                installed[i].cell = cov.cell; installed[i].mask = cov.mask
                save()
            }
        }
    }

    // MARK: catalog

    func loadCatalog(force: Bool = false) {
        if !force, let d = try? Data(contentsOf: catalogFile), parse(d) {
            // the list changes now and then: look for a new one when the saved one is old (the saved one is used meanwhile)
            let age = (try? catalogFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).flatMap { $0 }.map { -$0.timeIntervalSinceNow } ?? 0
            if age < 14 * 86_400 { return }
            Task { await refreshCatalogFile() }
            return
        }
        catalogNote = L("Loading the list of regions …")
        Task {
            guard let url = URL(string: "https://download.geofabrik.de/index-v1-nogeom.json"),
                  let (d, _) = try? await Self.web.data(from: url), parse(d) else {
                catalogNote = L("The list of regions could not be loaded. Check the internet connection.")
                return
            }
            try? d.write(to: catalogFile, options: .atomic)
        }
    }

    private func refreshCatalogFile() async {
        guard let url = URL(string: "https://download.geofabrik.de/index-v1-nogeom.json"),
              let (d, _) = try? await Self.web.data(from: url), parse(d) else { return }
        try? d.write(to: catalogFile, options: .atomic)
    }

    @discardableResult
    private func parse(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let features = json["features"] as? [[String: Any]] else { return false }
        struct Raw { var id: String; var name: String; var parent: String?; var pbf: URL?; var iso: [String] }
        var raw: [Raw] = []
        for f in features {
            guard let p = f["properties"] as? [String: Any], let id = p["id"] as? String, let name = p["name"] as? String else { continue }
            // the id becomes a file name and the address a download: accept only plain names and the server of the extracts
            guard !id.isEmpty, id.count < 80, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { continue }
            var pbf = ((p["urls"] as? [String: Any])?["pbf"] as? String).flatMap { URL(string: $0) }
            if let u = pbf, u.scheme != "https" || u.host != "download.geofabrik.de" { pbf = nil }
            raw.append(Raw(id: id, name: name, parent: p["parent"] as? String, pbf: pbf, iso: p["iso3166-1:alpha2"] as? [String] ?? []))
        }
        guard !raw.isEmpty else { return false }
        var byParent: [String: [Raw]] = [:]
        for r in raw { byParent[r.parent ?? "", default: []].append(r) }
        var nameMap: [String: String] = [:]
        // names in the language of the program (countries from the system's list of countries), sorted by those names
        let loc = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        func display(_ r: Raw) -> String {
            if r.iso.count == 1, let n = loc.localizedString(forRegionCode: r.iso[0]) { return n }
            if r.iso.count >= 2 && r.iso.count <= 3 {
                let names = r.iso.compactMap { loc.localizedString(forRegionCode: $0) }
                if names.count == r.iso.count, let last = names.last { return names.dropLast().joined(separator: ", ") + " " + L("and") + " " + last }
            }
            return L(r.name.components(separatedBy: "<br").first?.trimmingCharacters(in: .whitespaces) ?? r.name)
        }
        func build(_ r: Raw) -> CatalogNode {
            let shown = display(r)
            nameMap[r.id] = shown
            let kids = (byParent[r.id] ?? []).map(build).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return CatalogNode(id: r.id, name: shown, pbf: r.pbf, children: kids.isEmpty ? nil : kids)
        }
        let roots = (byParent[""] ?? []).map(build).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        names = nameMap
        catalog = roots
        catalogNote = ""
        // proper names for regions that were taken over from the folder
        var changed = false
        for i in installed.indices { if let n = nameMap[installed[i].id], installed[i].name != n { installed[i].name = n; changed = true } }
        if changed { save() }
        return true
    }

    /// The size of the download (asked from the server once, when the row is shown).
    func requestSize(_ node: CatalogNode) {
        guard node.pbf != nil, sizes[node.id] == nil, !asked.contains(node.id) else { return }
        asked.insert(node.id)
        sizeQueue.append(node)
        pumpSizes()
    }

    /// At most three requests at a time (a search can show hundreds of rows).
    private func pumpSizes() {
        while sizeActive < 3, !sizeQueue.isEmpty {
            let node = sizeQueue.removeFirst()
            guard let url = node.pbf else { continue }
            sizeActive += 1
            Task {
                var req = URLRequest(url: url); req.httpMethod = "HEAD"; req.timeoutInterval = 20
                if let (_, resp) = try? await Self.web.data(for: req), let h = resp as? HTTPURLResponse, h.expectedContentLength > 0 {
                    sizes[node.id] = h.expectedContentLength
                }
                sizeActive -= 1
                pumpSizes()
            }
        }
    }

    // MARK: install and delete

    func isInstalled(_ id: String) -> Bool { installed.contains { $0.id == id } }

    private func update(_ id: String, _ text: String, _ fraction: Double? = nil, failed: Bool = false) {
        jobs[id] = Job(text: text, fraction: fraction, failed: failed)
    }

    /// Memory the preparation needs: about 4 times the size of the download.
    func memoryNeeded(_ pbfBytes: Int64) -> Int64 { pbfBytes * 4 + 500_000_000 }

    func install(_ node: CatalogNode) {
        guard let url = node.pbf, tasks[node.id] == nil else { return }
        // preparing a region takes a lot of memory: one at a time
        if !tasks.isEmpty {
            update(node.id, L("Another region is being prepared. Please wait until it is finished."), nil, failed: true)
            return
        }
        let id = node.id, name = node.name
        let size = sizes[id] ?? 0
        if size > 0 {
            let need = memoryNeeded(size)
            let have = Int64(Double(ProcessInfo.processInfo.physicalMemory) * 0.7)
            if need > have {
                update(id, L("Too large for the local computer (needs about %@ of memory to prepare). Choose smaller regions.", ByteCountFormatter.string(fromByteCount: need, countStyle: .memory)), nil, failed: true)
                return
            }
            if freeBytes > 0 && size * 2 + 400_000_000 > freeBytes {
                update(id, L("Not enough free disk space."), nil, failed: true)
                return
            }
        }
        update(id, L("Downloading …"), 0)
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            let folder = Self.folder
            let pbf = folder.appendingPathComponent("source", isDirectory: true)
            try? FileManager.default.createDirectory(at: pbf, withIntermediateDirectories: true)
            let pbfFile = pbf.appendingPathComponent("\(id).osm.pbf")
            do {
                // 1. download
                try await self.download(url, to: pbfFile, id: id)
                try Task.checkCancellation()
                // the size is known now for sure: is there memory for preparing it?
                let real = ((try? FileManager.default.attributesOfItem(atPath: pbfFile.path)[.size] as? Int64) ?? 0)
                let need = self.memoryNeeded(real), have = Int64(Double(ProcessInfo.processInfo.physicalMemory) * 0.7)
                if need > have {
                    try? FileManager.default.removeItem(at: pbfFile)
                    self.update(id, L("Too large for the local computer (needs about %@ of memory to prepare). Choose smaller regions.", ByteCountFormatter.string(fromByteCount: need, countStyle: .memory)), nil, failed: true)
                    self.tasks[id] = nil; self.downloads[id] = nil
                    return
                }
                // 2. road network
                self.update(id, L("Preparing the roads and paths …"), nil)
                let graph = try await Task.detached(priority: .userInitiated) { () -> OSMGraph in
                    try OSMGraphBuilder.build(pbf: pbfFile)
                }.value
                try Task.checkCancellation()
                // 3. elevation
                self.update(id, L("Downloading elevation data …"), nil)
                let b = graph.bounds
                let demFile = folder.appendingPathComponent("\(id).dem")
                let zoom = DEMGrid.zoomFor(minLat: b.minLat, maxLat: b.maxLat, minLon: b.minLon, maxLon: b.maxLon)
                try await Task.detached(priority: .userInitiated) {
                    // very large areas get a coarser elevation model (or none, when even that would be too much)
                    guard let zoom else { return }
                    let dem = try DEMGrid.download(minLat: b.minLat, maxLat: b.maxLat, minLon: b.minLon, maxLon: b.maxLon, zoom: zoom) { line in
                        // "250 of 378 tiles": the share for the progress bar
                        let n = line.split(separator: " ").compactMap { Int($0) }
                        if n.count == 2, n[1] > 0 { Task { @MainActor in self.update(id, L("Downloading elevation data …"), Double(n[0]) / Double(n[1])) } }
                    }
                    graph.applyElevation(dem)
                    try dem.save(to: demFile)
                }.value
                try Task.checkCancellation()
                // 4. save
                self.update(id, L("Saving …"), nil)
                let graphFile = folder.appendingPathComponent("\(id).graph")
                try await Task.detached { try graph.save(to: graphFile) }.value
                try? FileManager.default.removeItem(at: pbfFile)
                let sz = { (u: URL) in ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0) }
                self.outdated.remove(id)
                self.installed.removeAll { $0.id == id }
                let cov = RegionInfo.coverage(of: graph)
                self.installed.append(RegionInfo(id: id, name: name, installed: Date(), graphBytes: sz(graphFile), demBytes: sz(demFile),
                                                 minLat: b.minLat, maxLat: b.maxLat, minLon: b.minLon, maxLon: b.maxLon, cell: cov.cell, mask: cov.mask))
                self.installed.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                self.save()
                self.jobs[id] = nil
            } catch is CancellationError {
                self.jobs[id] = nil
                try? FileManager.default.removeItem(at: pbfFile)
            } catch let e as URLError where e.code == .cancelled {
                self.jobs[id] = nil
                try? FileManager.default.removeItem(at: pbfFile)
            } catch {
                self.update(id, L("Failed: %@", L(error.localizedDescription)), nil, failed: true)
                try? FileManager.default.removeItem(at: pbfFile)
            }
            self.tasks[id] = nil; self.downloads[id] = nil
        }
    }

    func cancel(_ id: String) {
        downloads[id]?.cancel()
        tasks[id]?.cancel()
        jobs[id] = nil
    }

    func delete(_ id: String) {
        let f = Self.folder
        for ext in ["graph", "dem"] { try? FileManager.default.removeItem(at: f.appendingPathComponent("\(id).\(ext)")) }
        installed.removeAll { $0.id == id }
        outdated.remove(id)
        save()
    }

    private func download(_ url: URL, to file: URL, id: String) async throws {
        final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            var progress: (Double) -> Void = { _ in }
            var finished: ((URL?, Error?) -> Void)?
            let target: URL
            init(target: URL) { self.target = target }
            func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData w: Int64, totalBytesWritten t: Int64, totalBytesExpectedToWrite e: Int64) {
                if e > 0 { progress(Double(t) / Double(e)) }
            }
            func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
                // an error page instead of the file (server trouble, moved file) is not a region
                if let h = downloadTask.response as? HTTPURLResponse, h.statusCode != 200 {
                    finished?(nil, URLError(.badServerResponse)); finished = nil; return
                }
                try? FileManager.default.removeItem(at: target)
                do { try FileManager.default.moveItem(at: location, to: target); finished?(target, nil) } catch { finished?(nil, error) }
                finished = nil
            }
            func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let error { finished?(nil, error); finished = nil }
            }
        }
        let delegate = Delegate(target: file)
        delegate.progress = { [weak self] f in Task { @MainActor in self?.update(id, L("Downloading …"), f) } }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30                // no data for 30 seconds: the download fails (it can be started again)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            delegate.finished = { _, err in if let err { c.resume(throwing: err) } else { c.resume() } }
            let t = session.downloadTask(with: url)
            downloads[id] = t
            t.resume()
        }
    }
}

extension Notification.Name {
    static let routingChanged = Notification.Name("routingChanged")
}
