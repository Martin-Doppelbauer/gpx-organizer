import Foundation
import CoreGraphics
import ImageIO

/// An online raster map (Web-Mercator XYZ tiles).
struct TileSource: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var template: String          // {s} subdomain, {z} zoom, {x}, {y}, {-y} (flipped rows)
    var subdomains: [String]
    var maxZoom: Int
    var attribution: String

    func url(z: Int, x: Int, y: Int) -> URL? {
        var u = template.replacingOccurrences(of: "{z}", with: "\(z)").replacingOccurrences(of: "{x}", with: "\(x)")
            .replacingOccurrences(of: "{-y}", with: "\((1 << z) - 1 - y)").replacingOccurrences(of: "{y}", with: "\(y)")
        if !subdomains.isEmpty { u = u.replacingOccurrences(of: "{s}", with: subdomains[(x + y) % subdomains.count]) }
        return URL(string: u)
    }

    /// The maps in the menu (see Settings → Maps).
    static var all: [TileSource] { OnlineMapStore.shared.sources }
}

private final class TileImage {
    let image: CGImage
    init(_ i: CGImage) { image = i }
}

/// Memory + disk cache for online tiles. The disk cache lives next to the other maps (Garmin Maps folder).
final class TileCache {
    static let shared = TileCache()
    private let mem = NSCache<NSString, TileImage>()
    private let lock = NSLock()
    private var inflight = Set<String>()
    private var failedUntil: [String: Date] = [:]       // tile -> retry not before
    private var pending: [(key: String, job: () -> Void)] = []
    private var recentFailures: [Date] = []
    private var lastSuccess = Date.distantPast
    private let maxPending = 400
    // disk cache size limit (oldest tiles are removed first)
    private(set) var limitBytes: Int64 = Int64(UserDefaults.standard.object(forKey: "tileCacheLimitMB") as? Int ?? 2000) * 1_000_000
    private var estimatedBytes: Int64 = -1                 // -1 = not measured yet
    private var trimming = false
    private var active = 0
    private let maxConcurrent = 6
    private let io = DispatchQueue(label: "tiles.io", qos: .userInitiated, attributes: .concurrent)
    private let session: URLSession
    private(set) var root: URL

    init() {
        mem.totalCostLimit = 1_000_000_000
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60              // a server that only drips data must not hold a download slot for long
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.httpAdditionalHeaders = ["User-Agent": "GPXOrganizer/0.1 (macOS GPX and map viewer)"]
        session = URLSession(configuration: cfg)
        root = TileCache.chooseRoot()
        io.asyncAfter(deadline: .now() + 15) { [weak self] in self?.trimIfNeeded() }       // tidy up shortly after start
    }

    /// Sets the disk cache limit (in MB) and trims right away if the cache is bigger.
    func setLimit(megabytes: Int) {
        lock.lock(); limitBytes = Int64(megabytes) * 1_000_000; lock.unlock()
        trimIfNeeded()
    }

    private func noteWrite(_ n: Int) {
        lock.lock()
        if estimatedBytes >= 0 { estimatedBytes += Int64(n) }
        let check = estimatedBytes < 0 || estimatedBytes > limitBytes
        lock.unlock()
        if check { trimIfNeeded() }
    }

    /// Tile files look like <map>/<zoom>/<x>/<y>.png below the cache folder (numbers only). Nothing else in that folder is ever touched:
    /// the folder can be chosen freely, and may hold other files.
    nonisolated static func isTileFile(_ u: URL, under root: URL) -> Bool {
        let a = u.standardizedFileURL.pathComponents, b = root.standardizedFileURL.pathComponents
        guard a.count == b.count + 4, Array(a.prefix(b.count)) == b, u.pathExtension == "png" else { return false }
        return Int(a[a.count - 3]) != nil && Int(a[a.count - 2]) != nil && Int(a[a.count - 1].dropLast(4)) != nil
    }

    /// Hidden file in every map folder the cache writes into: only such folders (and those named like the built-in maps) are ever
    /// emptied or trimmed. A freely chosen cache folder may hold folders of the user that merely look alike (e.g. "Taxes/2023").
    nonisolated static let markerName = ".gpxorganizer-tiles"

    nonisolated static func isOwnMapFolder(_ dir: URL) -> Bool {
        builtInFolders.contains(dir.lastPathComponent)
            || FileManager.default.fileExists(atPath: dir.appendingPathComponent(markerName).path)
    }
    /// The cache folders of the built-in maps and aerial images (caches made before the marker existed are known by these names).
    nonisolated static var builtInFolders: Set<String> {
        Set(AppSettings.onlineSourceFolders + ["img-esri", "img-eox"])
    }

    /// Puts the marker into a map folder of the cache (once per folder and run).
    private var marked = Set<String>()
    private func markMapFolder(of tileFile: URL) {
        let dir = tileFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        lock.lock(); let isNew = marked.insert(dir.path).inserted; lock.unlock()
        guard isNew else { return }
        let m = dir.appendingPathComponent(Self.markerName)
        if !FileManager.default.fileExists(atPath: m.path) { FileManager.default.createFile(atPath: m.path, contents: Data()) }
    }

    /// The map folders of the cache below `root`.
    nonisolated static func mapFolders(in root: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).filter { isTileFolder($0) }
    }

    /// A map folder of the cache: it is ours (see `isOwnMapFolder`) and holds only the numbered zoom folders.
    nonisolated static func isTileFolder(_ dir: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue, isOwnMapFolder(dir) else { return false }
        let items = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }
        return !items.isEmpty && items.allSatisfy { name in
            var d: ObjCBool = false
            return Int(name) != nil && fm.fileExists(atPath: dir.appendingPathComponent(name).path, isDirectory: &d) && d.boolValue
        }
    }

    /// Removes the oldest tiles until the cache is at 90 % of the limit.
    func trimIfNeeded() {
        lock.lock()
        if trimming { lock.unlock(); return }
        trimming = true
        let limit = limitBytes, dir = root
        lock.unlock()
        io.async { [self] in
            var files: [(url: URL, size: Int64, date: Date)] = []
            var total: Int64 = 0
            for map in Self.mapFolders(in: dir) {
                guard let en = FileManager.default.enumerator(at: map, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                for case let u as URL in en where Self.isTileFile(u, under: dir) {
                    let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let sz = Int64(v?.fileSize ?? 0)
                    files.append((u, sz, v?.contentModificationDate ?? .distantPast)); total += sz
                }
            }
            if total > limit {
                files.sort { $0.date < $1.date }
                let target = Int64(Double(limit) * 0.9)
                for f in files where total > target {
                    if (try? FileManager.default.removeItem(at: f.url)) != nil { total -= f.size }
                }
            }
            lock.lock(); estimatedBytes = total; trimming = false; lock.unlock()
        }
    }

    /// Cache folder: inside the maps folder when writable, else in the user's caches.
    private static func chooseRoot() -> URL {
        let fm = FileManager.default
        let preferred = AppSettings.onlineTilesRoot
        if (try? fm.createDirectory(at: preferred, withIntermediateDirectories: true)) != nil, fm.isWritableFile(atPath: preferred.path) {
            return preferred
        }
        let alt = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("GPXOrganizer/tiles")
        try? fm.createDirectory(at: alt, withIntermediateDirectories: true)
        return alt
    }

    /// Called after the maps folder changed (first start).
    func reconfigure() { lock.lock(); root = TileCache.chooseRoot(); lock.unlock() }

    private func key(_ s: TileSource, _ z: Int, _ x: Int, _ y: Int) -> String { "\(s.id)/\(z)/\(x)/\(y)" }
    /// Elevation tiles of the 3D view live in this cache as one more map folder (so the size limit and "empty cache" apply to them too).
    func terrainFile(_ z: Int, _ x: Int, _ y: Int) -> URL {
        root.appendingPathComponent("terrain-terrarium").appendingPathComponent("\(z)/\(x)/\(y).png")
    }

    /// Called after an elevation tile was written.
    func terrainStored(_ bytes: Int, file: URL) {
        markMapFolder(of: file)
        noteWrite(bytes)
    }

    private func file(_ s: TileSource, _ z: Int, _ x: Int, _ y: Int) -> URL {
        root.appendingPathComponent(s.id.replacingOccurrences(of: "online:", with: ""))
            .appendingPathComponent("\(z)/\(x)/\(y).png")
    }

    func cached(_ s: TileSource, _ z: Int, _ x: Int, _ y: Int) -> CGImage? {
        let k = key(s, z, x, y)
        lock.lock()
        if let t = strong[k] { lock.unlock(); return t.image }
        lock.unlock()
        return mem.object(forKey: k as NSString)?.image
    }

    /// The most recently loaded tiles are also held strongly: NSCache may drop tiles at any moment under memory
    /// pressure, and a tile that disappears right after loading makes the view reload it again and again (flicker).
    private var strong: [String: TileImage] = [:]
    private var strongOrder: [String] = []
    private let strongLimit = 3500
    private func hold(_ k: String, _ t: TileImage) {
        lock.lock()
        if strong[k] == nil { strongOrder.append(k) }
        strong[k] = t
        while strongOrder.count > strongLimit { strong[strongOrder.removeFirst()] = nil }
        lock.unlock()
    }

    /// Loads a tile in the background (disk first, then network). `done` is called on the main queue when it became available.
    func fetch(_ s: TileSource, _ z: Int, _ x: Int, _ y: Int, done: @escaping () -> Void) {
        let k = key(s, z, x, y)
        lock.lock()
        if inflight.contains(k) || (failedUntil[k].map { Date() < $0 } ?? false) || strong[k] != nil || mem.object(forKey: k as NSString) != nil {
            lock.unlock(); return
        }
        inflight.insert(k)
        lock.unlock()
        io.async { [self] in
            let f = file(s, z, x, y)
            var data: Data?
            var stale = false
            if let attrs = try? FileManager.default.attributesOfItem(atPath: f.path), let d = try? Data(contentsOf: f) {
                data = d
                stale = (attrs[.modificationDate] as? Date).map { Date().timeIntervalSince($0) > 60 * 24 * 3600 } ?? false
            }
            if let d = data, !stale, finish(k, d, done) { return }
            download(s, z, x, y, fallback: data, k: k, file: f, done: done)
        }
    }

    /// The tile as an 8-bit picture in the format of the screen: pictures with a palette or another colour layout (many map tiles) would
    /// otherwise be converted again at every drawing of the map, which makes panning slow.
    nonisolated static func screenFormat(_ img: CGImage) -> CGImage {
        let w = img.width, h = img.height
        guard w > 0, h > 0, w <= 4096, h <= 4096,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return img }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? img
    }

    @discardableResult
    private func finish(_ k: String, _ d: Data, _ done: @escaping () -> Void) -> Bool {
        // decoded right here (on the loading thread), not at every drawing of the map: an undecoded image is decoded again and again while panning
        guard let src = CGImageSourceCreateWithData(d as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return false }
        let ti = TileImage(Self.screenFormat(img))
        mem.setObject(ti, forKey: k as NSString, cost: img.width * img.height * 4)
        hold(k, ti)
        lock.lock(); inflight.remove(k); lock.unlock()
        DispatchQueue.main.async(execute: done)
        return true
    }

    private func download(_ s: TileSource, _ z: Int, _ x: Int, _ y: Int, fallback: Data?, k: String, file f: URL, done: @escaping () -> Void) {
        guard let url = s.url(z: z, x: x, y: y) else { fail(k); return }
        lock.lock(); enqueue(k) { [self] in
            session.dataTask(with: url) { [self] data, resp, _ in
                defer { slotDone() }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if let data, code == 200, finish(k, data, done) {
                    noteSuccess()
                    try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: f, options: .atomic)
                    markMapFolder(of: f)
                    noteWrite(data.count)
                } else if let fb = fallback, finish(k, fb, done) {
                } else { fail(k, status: code) }
            }.resume()
        }
        lock.unlock()
        pump()
    }

    /// Queue a download. Newest requests run first (the view just moved there); the oldest are dropped when the queue is long.
    /// Must be called with the lock held.
    private func enqueue(_ key: String, _ job: @escaping () -> Void) {
        pending.append((key, job))
        while pending.count > maxPending {
            let old = pending.removeFirst()
            if !old.key.isEmpty { inflight.remove(old.key) }       // may be requested again when it is visible again
        }
    }

    /// A failed tile is tried again after a short pause (longer when the server says "too many requests" or is erroring).
    private func fail(_ k: String, status: Int = 0) {
        let wait: TimeInterval = (status == 429 || status == 403 || status >= 500) ? 60 : 5
        lock.lock()
        inflight.remove(k); failedUntil[k] = Date().addingTimeInterval(wait)
        recentFailures.append(Date()); recentFailures.removeAll { Date().timeIntervalSince($0) > 20 }
        lock.unlock()
    }

    private func noteSuccess() { lock.lock(); lastSuccess = Date(); recentFailures.removeAll(); lock.unlock() }

    /// True while tiles keep failing and nothing has loaded for a while (no connection, blocked, server trouble).
    var networkTrouble: Bool {
        lock.lock(); defer { lock.unlock() }
        let n = recentFailures.filter { Date().timeIntervalSince($0) < 20 }.count
        return n >= 3 && Date().timeIntervalSince(lastSuccess) > 8
    }

    private func pump() {
        lock.lock()
        while active < maxConcurrent, !pending.isEmpty { active += 1; let job = pending.removeLast().job; lock.unlock(); job(); lock.lock() }
        lock.unlock()
    }

    private func slotDone() { lock.lock(); active -= 1; lock.unlock(); pump() }

    /// True if a recent copy of the tile is already on disk.
    func isOnDisk(_ s: TileSource, _ z: Int, _ x: Int, _ y: Int) -> Bool {
        let f = file(s, z, x, y)
        guard let a = try? FileManager.default.attributesOfItem(atPath: f.path) else { return false }
        return (a[.modificationDate] as? Date).map { Date().timeIntervalSince($0) < 60 * 24 * 3600 } ?? false
    }

    /// Downloads a tile to disk only (no decoding). `done(success, httpStatus)` is called on a background queue.
    func prefetch(_ s: TileSource, _ z: Int, _ x: Int, _ y: Int, done: @escaping (Bool, Int) -> Void) {
        if isOnDisk(s, z, x, y) { done(true, 0); return }
        guard let url = s.url(z: z, x: x, y: y) else { done(false, 0); return }
        let f = file(s, z, x, y)
        lock.lock(); enqueue("") { [self] in
            session.dataTask(with: url) { data, resp, _ in
                defer { slotDone() }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if let data, code == 200 {
                    try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: f, options: .atomic)
                    self.markMapFolder(of: f)
                    noteWrite(data.count)
                    done(true, code)
                } else { done(false, code) }
            }.resume()
        }
        lock.unlock()
        pump()
    }

    /// Number of tiles and size of the disk cache.
    func diskUsage() -> (files: Int, bytes: Int64) {
        var n = 0; var b: Int64 = 0
        for map in Self.mapFolders(in: root) {
            guard let en = FileManager.default.enumerator(at: map, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for case let u as URL in en where Self.isTileFile(u, under: root) {
                n += 1; b += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return (n, b)
    }

    func clearAll() {
        mem.removeAllObjects(); lock.lock(); strong.removeAll(); strongOrder.removeAll(); lock.unlock()
        lock.lock(); estimatedBytes = 0; failedUntil.removeAll(); marked.removeAll(); lock.unlock()      // the markers go with the folders
        let fm = FileManager.default
        // only the map folders of the cache; the photo cache is cleared separately, and anything else in a freely chosen folder stays
        for item in Self.mapFolders(in: root) { try? fm.removeItem(at: item) }
    }
}
