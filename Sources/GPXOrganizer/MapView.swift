import SwiftUI
import AppKit
import Vision
import Combine
import BCCore

struct MapContainer: NSViewRepresentable {
    @EnvironmentObject var model: AppModel

    func makeNSView(context: Context) -> MapNSView {
        let v = MapNSView()
        v.onViewChange = { [weak model] s in model?.view = s }
        v.onPick = { [weak model] id in model?.selectFromMap(id) }
        v.onPickMarker = { [weak model] id in model?.selectFromMap(id, openProfile: false) }
        v.onOpenProfile = { [weak model] id in model?.openTrack(id, fit: false) }
        v.styleMenu = { [weak model] id in model?.makeStyleMenu(for: [id]) }
        v.onEditChanged = { [weak model] in model?.updateProfileIfEditing() }
        v.onPhotos = { [weak model] list, view in model?.openPhotoStrip(list, viewFirst: view) }
        v.onExitEdit = { [weak model] in model?.escape() }
        v.onHomeIcon = { [weak model] in model?.showHomeIconPicker() }
        v.onDeleteHome = { [weak model] in model?.deleteHome() }
        v.onSetHome = { [weak model] lat, lon, name in model?.setHome(lat: lat, lon: lon, name: name) }
        v.onNewMarker = { [weak model] lat, lon in model?.newMarker(lat: lat, lon: lon) }
        v.onStartRoute = { [weak model] lat, lon, name, finish in model?.startRoute(lat: lat, lon: lon, name: name, finish: finish) }
        v.onMoveMarker = { [weak model] f, i, lat, lon in model?.moveMarker(file: f, index: i, lat: lat, lon: lon) }
        v.onEditMarker = { [weak model] f, i in model?.editMarker(file: f, index: i) }
        v.onDeleteMarker = { [weak model] f, i in model?.deleteMarker(file: f, index: i) }
        return v
    }

    /// Part of the track to highlight: live profile drag, selected points (edit), or the last range chosen in the profile.
    static func highlightPoints(_ model: AppModel) -> [(Double, Double)]? {
        guard let p = model.profile, !p.dist.isEmpty else { return nil }
        var range = model.profileLiveRange
        if range == nil, let e = model.edit {
            let rows = e.selectedRows
            if rows.count >= 2, let f = rows.first, let l = rows.last { range = (f.dist, l.dist) }
        }
        if range == nil { range = model.profileHighlight }
        guard let r = range else { return nil }
        let lo = min(r.0, r.1), hi = max(r.0, r.1)
        var out: [(Double, Double)] = []
        for i in p.dist.indices where p.dist[i] >= lo && p.dist[i] <= hi {
            out.append((Merc.x(lon: p.lon[i]), Merc.y(lat: p.lat[i])))
        }
        return out.count >= 2 ? out : nil
    }

    func updateNSView(_ v: MapNSView, context: Context) {
        var cur: (Double, Double)?
        if let p = model.profile, let c = model.profileCursor, c < p.lat.count {
            cur = (Merc.x(lon: p.lon[c]), Merc.y(lat: p.lat[c]))
        }
        v.highlight = Self.highlightPoints(model)
        v.nameMaps = model.mapsForNames
        if model.photosOn { let r = model.photoItemsForMap(); v.setPhotos(r.items, token: r.token) } else { v.setPhotos([], token: 0) }
        v.colorTrack = model.edit == nil && model.plan == nil ? model.colorTrack : nil
        v.showArrows = model.directionArrows
        v.styles = model.styles
        v.multiSelected = model.multiSelected
        _ = model.viewRevision   // re-evaluate when the view is changed programmatically (fit)
        v.tileSource = model.selectedTileSource
        v.imagery = model.activeImagery; v.imageryAlpha = model.aerialOpacity
        v.update(map: model.selectedMap, tracks: model.tracks, foreground: model.foregroundPath, externalView: model.view,
                 edit: model.edit, cursor: cur, plan: model.plan, wptEdit: model.wptEdit, measure: model.measure)
    }
}

final class MapNSView: NSView {
    var onViewChange: ((ViewState) -> Void)?
    var onPick: ((String) -> Void)?
    var onPickMarker: ((String) -> Void)?       // a marker was clicked: the map must not change its size (the next click may be a double-click)
    var onOpenProfile: ((String) -> Void)?
    var onEditChanged: (() -> Void)?
    var onExitEdit: (() -> Void)?
    var onNewMarker: ((Double, Double) -> Void)?
    var onStartRoute: ((Double, Double, String, Bool) -> Void)?       // lat, lon, name, finish (false = start)
    private var pendingMarker: (file: GPXFile, w: Waypoint)?
    var onMoveMarker: ((String, Int, Double, Double) -> Void)?
    var onEditMarker: ((String, Int) -> Void)?
    var onDeleteMarker: ((String, Int) -> Void)?
    private var dragMarker: (file: GPXFile, w: Waypoint)?
    private var dragMarkerPos: (Double, Double)?
    private var suppressUp = false
    private var hoverIsMarker = false
    private var menuActions: [MenuAction] = []
    var styleMenu: ((String) -> NSMenu?)?
    var styles: [String: TrackStyle] = [:]
    var highlight: [(Double, Double)]?
    var multiSelected: Set<String> = []     // further files marked in the list (drawn like the foreground track)
    var tileSource: TileSource? {
        didSet { if tileSource != oldValue { mapLayer.clear(); needsDisplay = true } }
    }
    /// Aerial imagery shown above the map (nil = off) and how opaque it is.
    var imagery: TileSource? { didSet { if imagery != oldValue { needsDisplay = true } } }
    var imageryAlpha = 1.0 { didSet { if imageryAlpha != oldValue { needsDisplay = true } } }
    private var edit: EditSession?
    private var tilesMissing = 0
    private var retryTimer: Timer?
    private var wptEdit: WaypointEditSession?
    private var dragWpt: Int?
    private var wptPushed = false
    private var editSink: AnyCancellable?
    private var cursor: (Double, Double)?
    private var dragVertex: EditSession.Vertex?
    private var plan: PlanSession?
    var onHomeIcon: (() -> Void)?
    var onDeleteHome: (() -> Void)?
    var onSetHome: ((Double, Double, String) -> Void)?
    var onPhotos: (([PhotoItem], Bool) -> Void)?
    var colorTrack: ColorTrack?
    var showArrows = true
    private var photoItems: [PhotoItem] = []
    private var photoToken = 0
    private var photoStamps: [(rect: CGRect, key: PhotoCell)] = []
    private var photoDown: PhotoCell?
    private let photoCell: CGFloat = 120          // photos closer together than this (on the screen) share one stamp
    struct PhotoCell: Hashable { let x: Int; let y: Int }

    func setPhotos(_ items: [PhotoItem], token: Int) {
        guard token != photoToken || items.count != photoItems.count else { return }
        photoToken = token; photoItems = items; needsDisplay = true
    }

    /// The grid sits on the map (not on the screen): moving the map moves the stamps with it, no photo changes its stamp while panning.
    /// Only a change of the zoom regroups the photos.
    private var photoGridSize: Double { pow(2, floor(log2(max(1, state.worldSize / Double(photoCell))) * 2) / 2) }
    private func cellOf(_ it: PhotoItem, size: Double? = nil) -> PhotoCell {
        // cells per world width: in steps of √2 of the zoom, so that the groups change in a few steps and not with every bit of zooming
        let n = size ?? photoGridSize
        return PhotoCell(x: Int(floor(it.x * n)), y: Int(floor(it.y * n)))
    }

    /// One stamp per grid cell (the cell size is fixed on the screen, so zooming in resolves positions more finely).
    /// The home point as a marker (a small house).
    private func drawHome(_ ctx: CGContext) {
        guard let h = HomePoint.info else { return }
        let pt = state.screen(mx: Merc.x(lon: h.lon), my: Merc.y(lat: h.lat))
        guard pt.x > -20, pt.y > -20, pt.x < Double(state.width) + 20, pt.y < Double(state.height) + 20 else { return }
        drawMarker(ctx, at: pt, rgb: IconStyle.rgb(ofIcon: h.icon) ?? [0.55, 0.33, 0.15], icon: IconCatalog.symbol(for: h.icon), k: 1, sizeFactor: Self.homeSize)
        // the label below the marker, in the language of the program
        let str = NSAttributedString(string: L("Home"), attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor])
        let sz = str.size()
        let r = CGRect(x: pt.x - sz.width / 2 - 5, y: pt.y + 9 * MarkerSize.factor * Self.homeSize + 3, width: sz.width + 10, height: sz.height + 2)
        ctx.saveGState()
        ctx.setFillColor(NSColor.windowBackgroundColor.withAlphaComponent(0.88).cgColor)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 5, cornerHeight: 5, transform: nil)); ctx.fillPath()
        ctx.restoreGState()
        str.draw(at: CGPoint(x: r.minX + 5, y: r.minY + 1))
    }
    private static let homeSize: CGFloat = 1.4              // the largest marker size
    private func homeHit(_ p: CGPoint) -> Bool {
        guard let h = HomePoint.info else { return false }
        let q = state.screen(mx: Merc.x(lon: h.lon), my: Merc.y(lat: h.lat))
        return hypot(q.x - p.x, q.y - p.y) <= 9 * Double(MarkerSize.factor) * Double(Self.homeSize) + 4
    }

    private func drawPhotos(_ ctx: CGContext) {
        photoStamps = []
        guard !photoItems.isEmpty, edit == nil, plan == nil, measure == nil, wptEdit == nil else { return }
        struct Acc { var n = 0; var sx = 0.0; var sy = 0.0; var newest: Int = 0 }
        var cells: [PhotoCell: Acc] = [:]
        let gridSize = photoGridSize
        let b = bounds.insetBy(dx: -photoCell * 1.5, dy: -photoCell * 1.5)
        for (i, it) in photoItems.enumerated() {
            let p = state.screen(mx: it.x, my: it.y)
            guard b.contains(p) else { continue }
            let k = cellOf(it, size: gridSize)
            var a = cells[k] ?? Acc()
            if a.n == 0 || it.date > photoItems[a.newest].date { a.newest = i }
            a.n += 1; a.sx += Double(p.x); a.sy += Double(p.y)
            cells[k] = a
        }
        let w: CGFloat = 64, h: CGFloat = 62
        for (k, a) in cells.sorted(by: { ($0.key.y, $0.key.x) < ($1.key.y, $1.key.x) }) {
            let c = CGPoint(x: a.sx / Double(a.n), y: a.sy / Double(a.n))
            let r = CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
            let it = photoItems[a.newest]
            photoStamps.append((r, k))
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 4, color: CGColor(gray: 0, alpha: 0.45))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(r)
            ctx.restoreGState()
            let imgRect = CGRect(x: r.minX + 4, y: r.minY + 4, width: w - 8, height: 42)
            if let img = PhotoThumbs.shared.cached(it) {
                ctx.saveGState(); ctx.clip(to: imgRect)
                let iw = img.size.width, ih = img.size.height
                let sc = max(imgRect.width / iw, imgRect.height / ih)
                let dr = CGRect(x: imgRect.midX - iw * sc / 2, y: imgRect.midY - ih * sc / 2, width: iw * sc, height: ih * sc)
                img.draw(in: dr, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                ctx.restoreGState()
            } else {
                ctx.setFillColor(CGColor(gray: 0.82, alpha: 1)); ctx.fill(imgRect)
                PhotoThumbs.shared.load(it) { [weak self] _ in self?.needsDisplay = true }
            }
            let ta: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7.5, weight: .semibold), .foregroundColor: NSColor(white: 0.15, alpha: 1)]
            let str = NSAttributedString(string: it.shortDate, attributes: ta)
            str.draw(at: CGPoint(x: r.midX - str.size().width / 2, y: r.maxY - 14))
            // number of photos at this place
            let bd: CGFloat = 20
            let br = CGRect(x: r.maxX - bd / 2 - 3, y: r.minY - bd / 2 + 3, width: bd, height: bd)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillEllipse(in: br.insetBy(dx: -1.5, dy: -1.5))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.15, blue: 0.2, alpha: 1)); ctx.fillEllipse(in: br)
            let ca: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: a.n > 99 ? 8 : 10), .foregroundColor: NSColor.white]
            let cs = NSAttributedString(string: a.n > 999 ? "999+" : "\(a.n)", attributes: ca)
            cs.draw(at: CGPoint(x: br.midX - cs.size().width / 2, y: br.midY - cs.size().height / 2))
        }
    }

    private func photoStamp(at p: CGPoint) -> PhotoCell? {
        guard edit == nil, plan == nil, measure == nil, wptEdit == nil else { return nil }
        return photoStamps.last(where: { $0.rect.insetBy(dx: -4, dy: -4).contains(p) })?.key
    }

    private func photos(in cell: PhotoCell) -> [PhotoItem] {
        let n = photoGridSize
        return photoItems.filter { cellOf($0, size: n) == cell }
    }
    private var measure: MeasureSession?
    private var measureSink: AnyCancellable?
    private var planSink: AnyCancellable?
    private var dragVia: Int?
    private var hoverTimer: Timer?
    private var hoverLines: [String] = []
    private var hoverPoint: CGPoint = .zero
    private var dragPushed = false

    private(set) var state = ViewState(mx: 0.5, my: 0.5, worldSize: 4_194_304, width: 800, height: 600)
    private var map: GarminMap?
    private var tracks: [GPXFile] = []
    private var foreground: String?

    // background-rendered layers (map and the track overlay)
    private lazy var mapLayer = AsyncLayer(label: "map.render", onDone: { [weak self] in self?.needsDisplay = true }) { [weak self] st, scale, cancelled in
        guard let map = self?.mapForRender else { return nil }
        return MapRenderer.render(map: map, view: st, scale: scale, cancelled: cancelled)
    }
    private lazy var trackLayer = AsyncLayer(label: "track.render", onDone: { [weak self] in self?.needsDisplay = true }) { [weak self] st, scale, cancelled in
        guard let self, let job = self.trackJob else { return nil }
        return TrackOverlay.render(tracks: job.tracks, styles: job.styles, skip: job.skip, view: st, scale: scale, cancelled: cancelled)
    }
    private var mapForRender: GarminMap?
    private var trackJob: (tracks: [GPXFile], styles: [String: TrackStyle], skip: Set<String>)?
    private var downPoint: CGPoint = .zero
    private var dragged = false
    private var trackingArea: NSTrackingArea?
    private var cursorText = ""

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func update(map: GarminMap?, tracks: [GPXFile], foreground: String?, externalView: ViewState,
                edit: EditSession?, cursor: (Double, Double)?, plan: PlanSession?, wptEdit: WaypointEditSession? = nil, measure: MeasureSession? = nil) {
        if measure !== self.measure {
            self.measure = measure
            measureSink = measure?.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.needsDisplay = true } }
            needsDisplay = true
        }
        if wptEdit !== self.wptEdit { self.wptEdit = wptEdit; dragWpt = nil }
        if plan !== self.plan {
            self.plan = plan
            planSink = plan?.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.needsDisplay = true } }
            dragVia = nil
        }
        if edit !== self.edit {
            self.edit = edit
            editSink = edit?.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.needsDisplay = true } }
            dragVertex = nil
        }
        self.cursor = cursor
        refreshCursor()
        if map?.id != self.map?.id { self.map = map; mapLayer.clear() }
        self.tracks = tracks
        self.foreground = foreground
        var ext = externalView
        ext.width = state.width; ext.height = state.height
        if ext != state { state = ext }
        refreshLayers()
        needsDisplay = true
    }

    private var overlayKey: String {
        var x = 0
        for t in tracks { x ^= ObjectIdentifier(t).hashValue &+ (t.iconOverride?.hashValue ?? 0) &+ (t.embeddedIconColor?.hashValue ?? 0) }
        return "\(tracks.count)|\(x)|\(foreground ?? "")|\(multiSelected.sorted().joined(separator: ","))|\(edit?.url.path ?? "")|\(styles.hashValue)|\(GPXFile.kindColorsRevision)|\(MarkerSize.index)|\(TrackWidth.index)|\(MarkerDrag.key)"
    }

    /// Margin factor: layers are rendered larger than the view so small pans need no new render.
    private func expanded(_ s: ViewState) -> ViewState {
        var e = s.unrotated                                   // the bitmaps are made north-up and turned when they are drawn
        let c = s.coverSize
        e.width = Int(Double(c.width) * 1.35); e.height = Int(Double(c.height) * 1.35)
        return e
    }

    /// The north-up rectangle that a layer has to cover for the (possibly turned) view.
    private var coverView: ViewState {
        var v = state.unrotated
        let c = state.coverSize
        v.width = c.width; v.height = c.height
        return v
    }

    /// Request new bitmaps only when the current ones do not cover the view (or the content changed).
    private func refreshLayers() {
        guard state.width > 0 else { return }
        let scale = window?.backingScaleFactor ?? 2
        if tileSource == nil, let m = map {
            let k = m.id
            if !mapLayer.covers(coverView, key: k) { mapForRender = m; mapLayer.request(expanded(state), scale: scale, key: k) }
        }
        let k = overlayKey
        if !tracks.isEmpty, !trackLayer.covers(coverView, key: k) {
            let skip: Set<String> = edit.map { [$0.url.path] } ?? Set(foreground.map { [$0] } ?? []).union(multiSelected)
            trackJob = (tracks, styles, skip)
            trackLayer.request(expanded(state), scale: scale, key: k)
        }
    }

    override func layout() {
        super.layout()
        let w = Int(bounds.width), h = Int(bounds.height)
        if w != state.width || h != state.height, w > 0, h > 0 {
            let oldH = state.height, oldW = state.width
            state.width = w; state.height = h
            if hadLayout { keepMapInPlace(oldWidth: oldW, oldHeight: oldH) }
            hadLayout = true
            notify(); refreshLayers()
        }
    }

    private var hadLayout = false
    private var lastClick: (mx: Double, my: Double, x: CGFloat, y: CGFloat, time: Date)?

    /// A panel at the bottom (profile, photos …) or at the right appears or goes away and changes the size of the map: the map stays where it is
    /// (its top and left edge are kept). Only when the point that was just clicked would lie under the new panel, the map moves so that it stays in view.
    private func keepMapInPlace(oldWidth oldW: Int, oldHeight oldH: Int) {
        let newW = state.width, newH = state.height
        state.mx += Double(newW - oldW) / (2 * state.worldSize)
        state.my += Double(newH - oldH) / (2 * state.worldSize)
        guard newH < oldH || newW < oldW, let c = lastClick, Date().timeIntervalSince(c.time) < 1.5 else { return }
        // clicked in the upper two thirds / the left three quarters: nothing moves; farther down or right (or where the panel now is) the point is brought into view
        if newH < oldH, c.y > CGFloat(oldH) * 2 / 3 || c.y > CGFloat(newH) - 30 {
            state.my += Double(c.y - CGFloat(newH) / 2) / state.worldSize
            state.my = max(0.001, min(0.999, state.my))
        }
        if newW < oldW, c.x > CGFloat(oldW) * 3 / 4 || c.x > CGFloat(newW) - 30 {
            state.mx += Double(c.x - CGFloat(newW) / 2) / state.worldSize
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        trackingArea = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(trackingArea!)
    }

    private func notify() { onViewChange?(state) }

    // MARK: drawing

    private var lastDarkSrc: CGImage?
    private var lastDarkOut: CGImage?
    /// Dark appearance with dark maps switched on (Settings).
    private var darkMap: Bool {
        Appearance.darkMaps && effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    private var defaultsObs: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if defaultsObs == nil {
            defaultsObs = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.needsDisplay = true }
        }
    }

    private func drawLayer(_ ctx: CGContext, _ layer: AsyncLayer, dark: Bool = false) {
        guard var img = layer.image, let s = layer.imageState else { return }
        if dark {
            if lastDarkSrc !== img { lastDarkOut = DarkMap.convert(img); lastDarkSrc = img }
            if let o = lastDarkOut { img = o }
        }
        let k = state.worldSize / s.worldSize
        let c = state.screen(mx: s.mx, my: s.my)
        let w = Double(s.width) * k, h = Double(s.height) * k
        ctx.saveGState()
        // bitmap is top-left origin; view is flipped, so flip locally to draw upright; a turned map turns the bitmap around its centre
        ctx.translateBy(x: c.x, y: c.y)
        if state.rotation != 0 { ctx.rotate(by: CGFloat(state.rotation)) }
        ctx.translateBy(x: -w / 2, y: h / 2); ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = (abs(k - 1) < 0.001 && state.rotation == 0) ? .none : .low       // unscaled: a plain copy
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()
    }

    /// Selected routes get a little thicker the further the map is zoomed out (1.0 from zoom ~14, at most 1.5x).
    private var selectionBoost: CGFloat {
        let z = log2(max(1, state.worldSize / 256))
        return CGFloat(min(1.5, 1 + max(0, 14 - z) * 0.07))
    }

    /// Range chosen in the elevation profile: bright yellow band with a dark edge, drawn on top of the route.
    private func drawHighlight(_ ctx: CGContext, width: CGFloat) {
        guard let h = highlight, h.count >= 2 else { return }
        let hp = CGMutablePath()
        for (k, q) in h.enumerated() {
            let pt = state.screen(mx: q.0, my: q.1)
            if k == 0 { hp.move(to: pt) } else { hp.addLine(to: pt) }
        }
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.6)); ctx.setLineWidth(width + 3.5)
        ctx.addPath(hp); ctx.strokePath()
        ctx.setStrokeColor(CGColor(red: 1, green: 0.88, blue: 0.1, alpha: 1)); ctx.setLineWidth(width)
        ctx.addPath(hp); ctx.strokePath()
    }

    // MARK: online tiles

    private func drawTiles(_ ctx: CGContext, _ ts: TileSource, dark: Bool = false) {
        let scale = UserDefaults.standard.bool(forKey: "sharpTiles") ? Double(window?.backingScaleFactor ?? 2) : 1.0
        let z = max(0, min(ts.maxZoom, Int(ceil(log2(max(1, state.worldSize * scale / 256))))))
        let n = Double(1 << z)
        let wb = state.worldBoxOfView, (wx0, wy0, wx1, wy1) = (wb.x0, wb.y0, wb.x1, wb.y1)
        let x0 = max(0, Int(floor(wx0 * n))), x1 = min(Int(n) - 1, Int(floor(wx1 * n)))
        let y0 = max(0, Int(floor(wy0 * n))), y1 = min(Int(n) - 1, Int(floor(wy1 * n)))
        guard x1 >= x0, y1 >= y0, (x1 - x0 + 1) * (y1 - y0 + 1) <= 400 else { return }
        let size = state.worldSize / n
        let cache = TileCache.shared
        var missing = 0
        func put(_ original: CGImage, _ r: CGRect, _ key: String) {
            let img = dark ? DarkMap.tile(original, key: key) : original
            ctx.saveGState()
            ctx.translateBy(x: r.minX, y: r.maxY); ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .low                 // map tiles are drawn about 1:1; the better quality only costs time while panning
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
            ctx.restoreGState()
        }
        for ty in y0...y1 {
            for tx in x0...x1 {
                let tl = state.screen(mx: Double(tx) / n, my: Double(ty) / n)
                if state.rotation != 0 {                                   // a turned map: tiles that lie outside the view are not needed
                    let mid = state.screen(mx: (Double(tx) + 0.5) / n, my: (Double(ty) + 0.5) / n)
                    if !bounds.insetBy(dx: -size * 0.75, dy: -size * 0.75).contains(mid) { continue }
                }
                // the tile is drawn in its own (turned) frame: its top-left corner is the origin
                ctx.saveGState()
                defer { ctx.restoreGState() }
                ctx.translateBy(x: tl.x, y: tl.y)
                if state.rotation != 0 { ctx.rotate(by: CGFloat(state.rotation)) }
                let rect = CGRect(x: -0.3, y: -0.3, width: size + 0.6, height: size + 0.6)
                if let img = cache.cached(ts, z, tx, ty) { put(img, rect, "\(ts.id)/\(z)/\(tx)/\(ty)"); continue }
                missing += 1
                cache.fetch(ts, z, tx, ty) { [weak self] in self?.needsDisplay = true }
                // placeholder: a coarser tile that is already loaded, scaled up
                for dz in 1...4 where z - dz >= 0 {
                    let px = tx >> dz, py = ty >> dz
                    if let img = cache.cached(ts, z - dz, px, py) {
                        let f = Double(1 << dz)
                        let pr = CGRect(x: -Double(tx - (px << dz)) * size, y: -Double(ty - (py << dz)) * size, width: size * f, height: size * f)
                        ctx.saveGState(); ctx.clip(to: rect); put(img, pr, "\(ts.id)/\(z - dz)/\(px)/\(py)"); ctx.restoreGState()
                        break
                    }
                }
            }
        }
        tilesMissing += missing
        // warm the cache for one ring of tiles around the view so panning feels instant
        if (x1 - x0 + 1) * (y1 - y0 + 1) <= 120 {
            let lim = Int(n) - 1
            for ty in max(0, y0 - 1)...min(lim, y1 + 1) {
                for tx in max(0, x0 - 1)...min(lim, x1 + 1) where tx < x0 || tx > x1 || ty < y0 || ty > y1 {
                    if cache.cached(ts, z, tx, ty) == nil { cache.fetch(ts, z, tx, ty) {} }
                }
            }
        }
    }

    /// Explains an empty map: no connection for online tiles, or a local map that has nothing here / at this zoom level.
    private func drawMapNotice(_ ctx: CGContext) {
        var text: String?
        if tileSource != nil {
            if tilesMissing > 0 {
                if TileCache.shared.networkTrouble { text = L("Online map tiles are not loading – check the internet connection. Trying again …") }
                if retryTimer == nil {                               // look again soon: failed tiles are retried after a short pause
                    retryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in self?.retryTimer = nil; self?.needsDisplay = true }
                }
            }
        } else if map == nil {
            text = L("No map selected – choose one in the map menu at the top.")
        } else if mapLayer.image != nil, mapLayer.blank {
            text = L("This map has no data here or at this zoom level – zoom in, move to its area, or choose another map (for example an online map).")
        }
        guard let text else { return }
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor]
        let str = NSAttributedString(string: text, attributes: a)
        let w = min(bounds.width - 40, str.size().width + 24), h: CGFloat = str.size().width + 24 > w ? 40 : 28
        let r = CGRect(x: (bounds.width - w) / 2, y: 14, width: w, height: h)
        ctx.saveGState()
        ctx.setFillColor(NSColor.windowBackgroundColor.withAlphaComponent(0.92).cgColor)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 8, cornerHeight: 8, transform: nil)); ctx.fillPath()
        ctx.restoreGState()
        str.draw(with: r.insetBy(dx: 12, dy: 6), options: [.usesLineFragmentOrigin])
    }

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let dark = darkMap
        ctx.setFillColor(dark ? DarkMap.background : MapStyle.background)
        ctx.fill(bounds)
        tilesMissing = 0
        let covered = imagery != nil && imageryAlpha >= 0.99                 // opaque aerial images: the map below is not needed
        if !covered { if let ts = tileSource { drawTiles(ctx, ts, dark: dark) } else { drawLayer(ctx, mapLayer, dark: dark) } }
        if let im = imagery {
            ctx.saveGState(); ctx.setAlpha(CGFloat(imageryAlpha))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)                   // the tiles are blended as one picture
            drawTiles(ctx, im)
            ctx.endTransparencyLayer(); ctx.restoreGState()
            if tilesMissing > 0, retryTimer == nil {                          // look again soon: failed tiles are retried after a short pause
                retryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in self?.retryTimer = nil; self?.needsDisplay = true }
            }
        }
        drawMapNotice(ctx)
        if !tracks.isEmpty { drawLayer(ctx, trackLayer) }                    // without tracks the layer is only an empty picture
        drawTracks(ctx)
        drawPhotos(ctx)
        drawHome(ctx)
        if let ct = colorTrack, ct.path == foreground { drawColorLegend(ctx, ct) }
        drawHover(ctx)
    }

    /// A selected track: white casing, its color on top, start/end markers; only the primary one carries the profile highlight.
    private func drawSelectedTrack(_ ctx: CGContext, _ f: GPXFile, _ p: CGPath, primary: Bool) {
        let st = styles[f.id]
        let w = CGFloat(st?.width ?? 3.2) * TrackWidth.factor
        let line = (w + 2.6) * selectionBoost
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95)); ctx.setLineWidth(line + 4.5)
        ctx.addPath(p); ctx.strokePath()
        let ct = primary ? colorTrack.flatMap { $0.path == f.id ? $0 : nil } : nil
        if let ct {
            let pts = (0..<ct.x.count).map { state.screen(mx: ct.x[$0], my: ct.y[$0]) }
            ctx.setLineWidth(line); ctx.setLineCap(.round); ctx.setLineJoin(.round)
            for b in 0..<ColorRamp.bins {
                let cp = CGMutablePath()
                var down = false
                for i in 0..<ct.bin.count {
                    if ct.bin[i] == UInt8(b) {
                        if !down { cp.move(to: pts[i]); down = true }
                        cp.addLine(to: pts[i + 1])
                    } else { down = false }
                }
                if !cp.isEmpty { ctx.setStrokeColor(ct.cgColor(b)); ctx.addPath(cp); ctx.strokePath() }
            }
        } else {
            ctx.setStrokeColor(st?.cgColor ?? f.color); ctx.setLineWidth(line)
            ctx.addPath(p); ctx.strokePath()
        }
        if primary { drawHighlight(ctx, width: line + 3) }
        if showArrows {
            if let ct {
                let pts = (0..<ct.x.count).map { state.screen(mx: ct.x[$0], my: ct.y[$0]) }
                drawArrows(ctx, lines: [pts]) { _, i in ct.cgColor(Int(ct.bin[min(i, ct.bin.count - 1)])) }
            } else {
                let col = st?.cgColor ?? f.color
                let lines: [[CGPoint]] = f.lodSegments(step: 0.6 / state.worldSize).map { seg in
                    stride(from: 0, to: seg.count - 1, by: 2).map { state.screen(mx: seg[$0], my: seg[$0 + 1]) }
                }
                drawArrows(ctx, lines: lines) { _, _ in col }
            }
        }
        if let s = f.segments.first, s.count >= 2, let e = f.segments.last, e.count >= 2 {
            for (pt, col) in [(state.screen(mx: s[0], my: s[1]), CGColor(red: 0.1, green: 0.7, blue: 0.2, alpha: 1)),
                              (state.screen(mx: e[e.count - 2], my: e[e.count - 1]), CGColor(red: 0.85, green: 0.1, blue: 0.1, alpha: 1))] {
                let k = min(selectionBoost, 1.8)
                ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: pt.x - 7 * k, y: pt.y - 7 * k, width: 14 * k, height: 14 * k))
                ctx.setFillColor(col); ctx.fillEllipse(in: CGRect(x: pt.x - 5 * k, y: pt.y - 5 * k, width: 10 * k, height: 10 * k))
            }
        }
    }

    private func drawTracks(_ ctx: CGContext) {
        let vis = CGRect(x: -20, y: -20, width: Double(state.width) + 40, height: Double(state.height) + 40)
        let vb = state.worldBox(vis), (wx0, wy0, wx1, wy1) = (vb.x0, vb.y0, vb.x1, vb.y1)
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        func path(_ f: GPXFile) -> CGPath? {
            guard f.maxX >= wx0, f.minX <= wx1, f.maxY >= wy0, f.minY <= wy1 else { return nil }
            let p = CGMutablePath()
            for seg in f.lodSegments(step: 0.6 / state.worldSize) {
                var i = 0
                var last = CGPoint(x: -1e9, y: -1e9)
                var started = false
                var lastSkipped: CGPoint?
                while i + 1 < seg.count {
                    let pt = state.screen(mx: seg[i], my: seg[i + 1])
                    i += 2
                    if !started { p.move(to: pt); started = true; last = pt; continue }
                    if abs(pt.x - last.x) < 0.8 && abs(pt.y - last.y) < 0.8 { lastSkipped = pt; continue }
                    p.addLine(to: pt); last = pt; lastSkipped = nil
                }
                if let s = lastSkipped { p.addLine(to: s) }
            }
            return p
        }
        let fg = foreground
        let editedPath = edit?.url.path
        if let we = wptEdit {
            for (i, w) in we.waypoints.enumerated() {
                let pt = state.screen(mx: Merc.x(lon: w.point.lon), my: Merc.y(lat: w.point.lat))
                let m = IconStyle.marker(file: tracks.first(where: { $0.id == fg }), sym: w.sym)
                drawMarker(ctx, at: pt, rgb: m.rgb, icon: m.symbol, k: i == we.selected ? 1.3 : 1.0, highlighted: i == we.selected)
                if !w.name.isEmpty {
                    let a: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.labelColor,
                                                           .backgroundColor: NSColor.white.withAlphaComponent(0.8)]
                    NSAttributedString(string: " \(w.name) ", attributes: a).draw(at: CGPoint(x: pt.x + 14, y: pt.y - 8))
                }
            }
        } else if editedPath == nil, let f = tracks.first(where: { $0.id == fg }), f.isWaypointFile {
            drawWaypointMarkers(ctx, f, state, scale: 1.3, highlighted: true)
            for w in f.waypoints where !w.name.isEmpty {
                let pt = state.screen(mx: w.x, my: w.y)
                let a: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.labelColor,
                                                       .backgroundColor: NSColor.white.withAlphaComponent(0.8)]
                NSAttributedString(string: " \(w.name) ", attributes: a).draw(at: CGPoint(x: pt.x + 12, y: pt.y - 8))
            }
        } else if editedPath == nil, let f = tracks.first(where: { $0.id == fg }) {
            if let p = path(f) { drawSelectedTrack(ctx, f, p, primary: true) }
            drawWaypointMarkers(ctx, f, state, scale: 1)           // also when the route itself is out of view
        }
        if editedPath == nil && wptEdit == nil {
            for f in tracks where multiSelected.contains(f.id) && f.id != fg {
                if f.isWaypointFile { drawWaypointMarkers(ctx, f, state, scale: 1.3, highlighted: true) }
                else {
                    if let p = path(f) { drawSelectedTrack(ctx, f, p, primary: false) }
                    drawWaypointMarkers(ctx, f, state, scale: 1)
                }
            }
        }
        if let h = dragMarker, let pos = dragMarkerPos {
            let m = markerLook(h.file, h.w)
            drawMarker(ctx, at: state.screen(mx: pos.0, my: pos.1), rgb: m.rgb, icon: m.symbol, k: 1.15, highlighted: true, sizeFactor: m.size)
        }
        if let e = edit { drawEdit(ctx, e, color: styles[e.url.path]?.cgColor ?? tracks.first(where: { $0.id == e.url.path })?.color) }
        if let c = cursor {
            let pt = state.screen(mx: c.0, my: c.1)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
        }
        if let pl = plan { drawPlan(ctx, pl) }
        if let ms = measure { drawMeasure(ctx, ms) }
        // waypoints of the foreground track (or all when zoomed in)
        if state.worldSize > 32768 {
            let list = tracks.filter { !$0.isWaypointFile && ($0.id == fg || tracks.count <= 30) }
            for f in list {
                for w in f.waypoints where w.iconID == nil && w.x >= wx0 && w.x <= wx1 && w.y >= wy0 && w.y <= wy1 {
                    let pt = state.screen(mx: w.x, my: w.y)
                    ctx.setFillColor(CGColor(red: 0.95, green: 0.5, blue: 0.1, alpha: 1))
                    ctx.fillEllipse(in: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8))
                    if state.worldSize > 131072, !w.name.isEmpty {
                        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.labelColor]
                        NSAttributedString(string: w.name, attributes: a).draw(at: CGPoint(x: pt.x + 6, y: pt.y - 6))
                    }
                }
            }
        }
    }

    // MARK: route planning

    private func drawMeasure(_ ctx: CGContext, _ ms: MeasureSession) {
        let pts = ms.points.map { state.screen(mx: Merc.x(lon: $0.lon), my: Merc.y(lat: $0.lat)) }
        if pts.count >= 2 {
            let path = CGMutablePath(); path.addLines(between: pts)
            ctx.setLineCap(.round); ctx.setLineJoin(.round)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95)); ctx.setLineWidth(6); ctx.addPath(path); ctx.strokePath()
            ctx.setStrokeColor(CGColor(red: 0.95, green: 0.45, blue: 0.0, alpha: 1)); ctx.setLineWidth(3); ctx.addPath(path); ctx.strokePath()
        }
        for (i, pt) in pts.enumerated() {
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: pt.x - 5.5, y: pt.y - 5.5, width: 11, height: 11))
            ctx.setFillColor(CGColor(red: 0.95, green: 0.45, blue: 0.0, alpha: 1)); ctx.fillEllipse(in: CGRect(x: pt.x - 3.5, y: pt.y - 3.5, width: 7, height: 7))
            if i > 0 {
                let a: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.black,
                                                       .backgroundColor: NSColor.white.withAlphaComponent(0.9)]
                NSAttributedString(string: " \(MeasureSession.text(ms.distance(upTo: i))) ", attributes: a).draw(at: CGPoint(x: pt.x + 8, y: pt.y - 18))
            }
        }
    }

    private func drawPlan(_ ctx: CGContext, _ pl: PlanSession) {
        if let r = pl.result, r.points.count >= 2 {
            let path = CGMutablePath()
            var last = CGPoint(x: -1e9, y: -1e9)
            for (k, p) in r.points.enumerated() {
                let pt = state.screen(mx: Merc.x(lon: p.lon), my: Merc.y(lat: p.lat))
                if k == 0 { path.move(to: pt) } else if abs(pt.x - last.x) >= 0.8 || abs(pt.y - last.y) >= 0.8 || k == r.points.count - 1 { path.addLine(to: pt) } else { continue }
                last = pt
            }
            ctx.setLineCap(.round); ctx.setLineJoin(.round)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95)); ctx.setLineWidth(9); ctx.addPath(path); ctx.strokePath()
            ctx.setStrokeColor(CGColor(red: 0.12, green: 0.42, blue: 0.95, alpha: 1)); ctx.setLineWidth(5.5); ctx.addPath(path); ctx.strokePath()
        }
        drawHighlight(ctx, width: 7)           // the range chosen in the elevation profile
        for (i, v) in pl.vias.enumerated() {
            let pt = state.screen(mx: Merc.x(lon: v.lon), my: Merc.y(lat: v.lat))
            let col: CGColor = i == 0 ? CGColor(red: 0.1, green: 0.65, blue: 0.2, alpha: 1)
                : (i == pl.vias.count - 1 ? CGColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 1) : CGColor(red: 0.12, green: 0.42, blue: 0.95, alpha: 1))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillEllipse(in: CGRect(x: pt.x - 12, y: pt.y - 12, width: 24, height: 24))
            ctx.setFillColor(col); ctx.fillEllipse(in: CGRect(x: pt.x - 9.5, y: pt.y - 9.5, width: 19, height: 19))
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.white]
            let str = NSAttributedString(string: "\(i + 1)", attributes: a)
            let sz = str.size()
            str.draw(at: CGPoint(x: pt.x - sz.width / 2, y: pt.y - sz.height / 2))
            if !v.name.isEmpty {
                let la: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.labelColor,
                                                        .backgroundColor: NSColor.white.withAlphaComponent(0.85)]
                NSAttributedString(string: " \(v.name) ", attributes: la).draw(at: CGPoint(x: pt.x + 15, y: pt.y - 8))
            }
        }
    }

    private func viaNear(_ p: CGPoint) -> Int? {
        guard let pl = plan else { return nil }
        var best: (Int, Double)?
        for (i, v) in pl.vias.enumerated() {
            let q = state.screen(mx: Merc.x(lon: v.lon), my: Merc.y(lat: v.lat))
            let d = Double(hypot(q.x - p.x, q.y - p.y))
            if d <= 14, best == nil || d < best!.1 { best = (i, d) }
        }
        return best?.0
    }

    /// Nearest point on the planned route: returns the leg it belongs to and the position (Mercator).
    private func routeHit(_ p: CGPoint) -> (Int, Double, Double)? {
        guard let r = plan?.result, r.points.count >= 2, r.viaIndex.count >= 2 else { return nil }
        var best: (Int, Double, Double, Double)?
        var a = state.screen(mx: Merc.x(lon: r.points[0].lon), my: Merc.y(lat: r.points[0].lat))
        for k in 1..<r.points.count {
            let b = state.screen(mx: Merc.x(lon: r.points[k].lon), my: Merc.y(lat: r.points[k].lat))
            let dx = b.x - a.x, dy = b.y - a.y
            let l2 = dx * dx + dy * dy
            var t = l2 == 0 ? 0 : ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2
            t = max(0, min(1, t))
            let d = Double(hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy)))
            if d <= 8, best == nil || d < best!.3 {
                let mx = Merc.x(lon: r.points[k - 1].lon) + Double(t) * (Merc.x(lon: r.points[k].lon) - Merc.x(lon: r.points[k - 1].lon))
                let my = Merc.y(lat: r.points[k - 1].lat) + Double(t) * (Merc.y(lat: r.points[k].lat) - Merc.y(lat: r.points[k - 1].lat))
                var leg = 0
                for i in 0..<(r.viaIndex.count - 1) where k - 1 >= r.viaIndex[i] { leg = i }
                best = (leg, mx, my, d)
            }
            a = b
        }
        return best.map { ($0.0, $0.1, $0.2) }
    }

    // MARK: editing

    private func drawEdit(_ ctx: CGContext, _ e: EditSession, color: CGColor?) {
        let col = color ?? CGColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1)
        let area = CGRect(x: -30, y: -30, width: Double(state.width) + 60, height: Double(state.height) + 60)
        var handles: [(CGPoint, Bool)] = []
        for seg in e.segs {
            let path = CGMutablePath()
            var last = CGPoint(x: -1e9, y: -1e9)
            for k in 0..<seg.xs.count {
                let pt = state.screen(mx: seg.xs[k], my: seg.ys[k])
                if k == 0 { path.move(to: pt) } else if abs(pt.x - last.x) >= 0.8 || abs(pt.y - last.y) >= 0.8 || k == seg.xs.count - 1 { path.addLine(to: pt) } else { continue }
                last = pt
                if area.contains(pt) {
                    let sel = e.selection.contains(EditSession.Vertex(t: seg.t, s: seg.s, i: k))
                    handles.append((pt, sel))
                }
            }
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95)); ctx.setLineWidth(4.8 * TrackWidth.factor * selectionBoost + 4)
            ctx.addPath(path); ctx.strokePath()
            ctx.setStrokeColor(col); ctx.setLineWidth(4.8 * TrackWidth.factor * selectionBoost)
            ctx.addPath(path); ctx.strokePath()
        }
        drawHighlight(ctx, width: 4.8 * selectionBoost + 3)
        if handles.count <= 6000 {
            for (pt, sel) in handles {
                let r: CGFloat = sel ? 6 : 3.5
                ctx.setFillColor(sel ? CGColor(red: 0.95, green: 0.1, blue: 0.1, alpha: 1) : CGColor(gray: 1, alpha: 1))
                ctx.setStrokeColor(CGColor(gray: 0.15, alpha: 1)); ctx.setLineWidth(1)
                ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
                ctx.strokeEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
            }
        }
    }

    private func nearestVertex(_ p: CGPoint, tol: Double = 9) -> EditSession.Vertex? {
        guard let e = edit else { return nil }
        var best: (EditSession.Vertex, Double)?
        for seg in e.segs {
            for k in 0..<seg.xs.count {
                let q = state.screen(mx: seg.xs[k], my: seg.ys[k])
                let d = Double(hypot(q.x - p.x, q.y - p.y))
                if d <= tol, best == nil || d < best!.1 { best = (EditSession.Vertex(t: seg.t, s: seg.s, i: k), d) }
            }
        }
        return best?.0
    }

    /// Closest point on any segment: returns the vertex before it, the fraction along the segment and its Mercator position.
    private func nearestSegment(_ p: CGPoint, tol: Double = 7) -> (EditSession.Vertex, Double, Double, Double)? {
        guard let e = edit else { return nil }
        var best: (EditSession.Vertex, Double, Double, Double, Double)?
        for seg in e.segs where seg.xs.count >= 2 {
            var a = state.screen(mx: seg.xs[0], my: seg.ys[0])
            for k in 1..<seg.xs.count {
                let b = state.screen(mx: seg.xs[k], my: seg.ys[k])
                let dx = b.x - a.x, dy = b.y - a.y
                let l2 = dx * dx + dy * dy
                var t = l2 == 0 ? 0 : ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2
                t = max(0, min(1, t))
                let d = Double(hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy)))
                if d <= tol, best == nil || d < best!.4 {
                    let mx = seg.xs[k - 1] + Double(t) * (seg.xs[k] - seg.xs[k - 1])
                    let my = seg.ys[k - 1] + Double(t) * (seg.ys[k] - seg.ys[k - 1])
                    best = (EditSession.Vertex(t: seg.t, s: seg.s, i: k - 1), Double(t), mx, my, d)
                }
                a = b
            }
        }
        guard let b = best else { return nil }
        return (b.0, b.1, b.2, b.3)
    }

    // MARK: interaction

    private func zoom(by factor: Double, at p: CGPoint) {
        let (wx, wy) = state.world(p)
        let ws = max(1024.0, min(134217728.0, state.worldSize * factor))
        state.worldSize = ws
        // keep the point under the cursor fixed
        var probe = state; probe.mx = 0; probe.my = 0; probe.worldSize = ws
        let off = probe.worldDelta(dx: Double(p.x) - Double(state.width) / 2, dy: Double(p.y) - Double(state.height) / 2)
        state.mx = wx - off.0
        state.my = wy - off.1
        notify(); refreshLayers(); needsDisplay = true
    }

    private func pan(dx: Double, dy: Double) {
        let wd = state.worldDelta(dx: dx, dy: dy)
        state.mx -= wd.0; state.my -= wd.1
        state.my = max(0.001, min(0.999, state.my))
        notify(); refreshLayers(); needsDisplay = true
    }

    private var pendingAdd = false

    // MARK: mouse pointer: an open hand over the map (a closed one while it is moved); an arrow while a click does something else
    // (route planning, measuring, editing points)
    private var cursorFree: Bool { plan == nil && measure == nil && edit == nil && wptEdit == nil }
    private var lastCursorFree = true
    private var panningNow = false
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: panningNow ? .closedHand : (cursorFree ? .openHand : .arrow))   // the map is moved by dragging in every mode
    }
    private func refreshCursor() {
        if cursorFree != lastCursorFree { lastCursorFree = cursorFree; window?.invalidateCursorRects(for: self) }
    }

    override func mouseDown(with e: NSEvent) {
        hideHover()
        downPoint = convert(e.locationInWindow, from: nil); dragged = false
        let cw = state.world(downPoint); lastClick = (cw.0, cw.1, downPoint.x, downPoint.y, Date())
        window?.makeFirstResponder(self)
        pendingAdd = false
        if measure != nil { pendingAdd = true; return }
        if let pl = plan {
            dragVia = nil
            pendingMarker = nil
            if let i = viaNear(downPoint) { dragVia = i; return }
            if let hit = markerHit(downPoint) { pendingMarker = hit; pendingAdd = true; return }          // a marker becomes a route point
            if let (leg, mx, my) = routeHit(downPoint) {
                dragVia = pl.insertVia(at: leg + 1, lat: Merc.lat(y: my), lon: Merc.lon(x: mx))
                return
            }
            pendingAdd = true
            return
        }
        if let we = wptEdit {
            dragWpt = nil; wptPushed = false
            var best: (Int, Double)?
            for (i, w) in we.waypoints.enumerated() {
                let q = state.screen(mx: Merc.x(lon: w.point.lon), my: Merc.y(lat: w.point.lat))
                let d = hypot(q.x - downPoint.x, q.y - downPoint.y)
                if d <= 16, best == nil || d < best!.1 { best = (i, d) }
            }
            if let (i, _) = best { we.selected = i; dragWpt = i; needsDisplay = true; return }
            if we.addMode { pendingAdd = true; return }
            if e.clickCount == 2 { zoom(by: 2, at: downPoint) }
            return
        }
        if let ed = edit {
            dragVertex = nil; dragPushed = false
            if let v = nearestVertex(downPoint) {
                if e.modifierFlags.contains(.shift) {
                    if ed.selection.contains(v) { ed.selection.remove(v) } else { ed.selection.insert(v) }
                } else if !ed.selection.contains(v) { ed.selection = [v] }
                dragVertex = v; needsDisplay = true; return
            }
            if let (a, frac, mx, my) = nearestSegment(downPoint) {
                ed.pushUndo()
                dragVertex = ed.insert(after: a, fraction: frac, mx: mx, my: my)
                dragPushed = true
                onEditChanged?()
                return
            }
            if ed.addMode { pendingAdd = true; return }          // a click (without dragging) adds a point
            ed.selection = []
            if e.clickCount == 2 { zoom(by: 2, at: downPoint) }
            return
        }
        suppressUp = false; dragMarker = nil; dragMarkerPos = nil
        photoDown = photoStamp(at: downPoint)
        if photoDown != nil { return }
        if let hit = markerHit(downPoint) {
            if e.clickCount == 2, !hit.file.isWaypointFile { onEditMarker?(hit.file.id, hit.w.index); suppressUp = true; return }
            if !(e.clickCount == 2 && hit.file.isWaypointFile) { dragMarker = hit; return }       // drag to move; double-click on a waypoint file opens its editor
        } else if e.modifierFlags.contains(.command) {                                             // ⌘-click: new marker
            let (mx, my) = state.world(downPoint)
            onNewMarker?(Merc.lat(y: my), Merc.lon(x: mx)); suppressUp = true; return
        }
        if e.clickCount == 2 {
            if let id = pickTrack(downPoint) { onOpenProfile?(id) } else { zoom(by: 2, at: downPoint) }
        }
    }
    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if hypot(p.x - downPoint.x, p.y - downPoint.y) > 3 { dragged = true }
        if let pl = plan, let i = dragVia {
            let (mx, my) = state.world(p)
            pl.moveVia(i, lat: Merc.lat(y: my), lon: Merc.lon(x: mx))
            return
        }
        if let we = wptEdit, let i = dragWpt {
            if !wptPushed { we.pushUndo(); wptPushed = true }
            let (mx, my) = state.world(p)
            we.move(i, mx: mx, my: my)
            return
        }
        if let ed = edit, let v = dragVertex {
            if !dragPushed { ed.pushUndo(); dragPushed = true }
            let (mx, my) = state.world(p)
            ed.move(v, mx: mx, my: my)
            return
        }
        if let h = dragMarker {
            if dragged {
                if MarkerDrag.hidden == nil { MarkerDrag.hidden = (h.file.id, h.w.index); refreshLayers() }
                dragMarkerPos = state.world(p); needsDisplay = true
            }
            return
        }
        if dragged {
            if !panningNow { panningNow = true; window?.invalidateCursorRects(for: self); NSCursor.closedHand.set() }
            pan(dx: Double(e.deltaX), dy: Double(e.deltaY))
        }
    }
    override func mouseUp(with e: NSEvent) {
        defer { panningNow = false; window?.invalidateCursorRects(for: self); (cursorFree ? NSCursor.openHand : NSCursor.arrow).set() }
        if let ms = measure {
            if pendingAdd, !dragged { let (mx, my) = state.world(downPoint); ms.add(lat: Merc.lat(y: my), lon: Merc.lon(x: mx)) }
            pendingAdd = false
            return
        }
        if let pl = plan {
            if dragVia != nil { dragVia = nil; pl.recompute() }
            else if pendingAdd, !dragged {
                if let h = pendingMarker {
                    pl.addVia(lat: Merc.lat(y: h.w.y), lon: Merc.lon(x: h.w.x), name: h.w.name)
                } else {
                    let (mx, my) = state.world(downPoint)
                    pl.addVia(lat: Merc.lat(y: my), lon: Merc.lon(x: mx))
                }
            }
            pendingMarker = nil
            pendingAdd = false
            return
        }
        if let we = wptEdit {
            if dragWpt != nil { dragWpt = nil }
            else if pendingAdd, !dragged {
                let (mx, my) = state.world(downPoint)
                we.add(mx: mx, my: my)
            } else if dragged, !pendingAdd { /* panned */ }
            pendingAdd = false
            return
        }
        if let ed = edit {
            if dragVertex != nil { dragVertex = nil; ed.commitMove(); onEditChanged?() }
            else if pendingAdd, !dragged {
                let (mx, my) = state.world(downPoint)
                ed.addPoint(mx: mx, my: my)
                onEditChanged?()
            }
            pendingAdd = false
            return
        }
        if let c = photoDown {
            photoDown = nil
            if !dragged { let list = photos(in: c); if !list.isEmpty { onPhotos?(list, e.clickCount >= 2) } }
            return
        }
        if suppressUp { suppressUp = false; return }
        if let h = dragMarker {
            dragMarker = nil
            if dragged, let pos = dragMarkerPos {
                dragMarkerPos = nil
                onMoveMarker?(h.file.id, h.w.index, Merc.lat(y: pos.1), Merc.lon(x: pos.0))
            } else {
                if MarkerDrag.hidden != nil { MarkerDrag.hidden = nil; refreshLayers() }
                if e.clickCount == 1 { onPickMarker?(h.file.id) }
            }
            return
        }
        guard !dragged, e.clickCount == 1 else { return }
        if let id = pickTrack(downPoint) { onPick?(id) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        if let ms = measure {
            menuActions = []
            let m = NSMenu()
            for (t, run) in [(L("Remove Last Point"), { ms.removeLast() }), (L("Clear"), { ms.clear() }), (L("Finish Measuring"), { [weak self] in self?.onExitEdit?() })] as [(String, () -> Void)] {
                let a = MenuAction(run); menuActions.append(a)
                let i = NSMenuItem(title: t, action: #selector(MenuAction.fire), keyEquivalent: ""); i.target = a; m.addItem(i)
            }
            return m
        }
        guard edit == nil, wptEdit == nil else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        menuActions = []
        func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
            let a = MenuAction(run); menuActions.append(a)
            let i = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: ""); i.target = a; return i
        }
        if homeHit(p), let h = HomePoint.info {                       // the home point: change its icon, delete it, start or finish a route there
            let m = NSMenu()
            m.addItem(item(L("Change Icon …")) { [weak self] in self?.onHomeIcon?() })
            m.addItem(item(L("Delete Home Point")) { [weak self] in self?.onDeleteHome?() })
            m.addItem(.separator())
            let nm = h.name.isEmpty ? L("Home") : h.name
            m.addItem(item(L("Start Route Here")) { [weak self] in self?.onStartRoute?(h.lat, h.lon, nm, false) })
            m.addItem(item(L("Finish Route Here")) { [weak self] in self?.onStartRoute?(h.lat, h.lon, nm, true) })
            return m
        }
        let (mx, my) = state.world(p)
        var lat = Merc.lat(y: my), lon = Merc.lon(x: mx), name = ""
        let hit = markerHit(p)
        if let h = hit { lat = Merc.lat(y: h.w.y); lon = Merc.lon(x: h.w.x); name = h.w.name }        // a marker: its place and heading
        // route planning: set start / via / finish, remove or rename a point
        if let pl = plan {
            let m = NSMenu()
            if let i = viaNear(p), pl.vias.indices.contains(i) {
                let id = pl.vias[i].id
                m.addItem(item(L("Remove Route Point")) { pl.removeVia(id) })
                m.addItem(.separator())
            }
            m.addItem(item(L("Start Route Here")) { pl.startAt(lat: lat, lon: lon, name: name) })
            m.addItem(item(L("Add Route Point Here")) { pl.addVia(lat: lat, lon: lon, name: name) })
            m.addItem(item(L("Finish Route Here")) { pl.finishAt(lat: lat, lon: lon, name: name) })
            m.addItem(item(L("Set Home Point Here")) { [weak self] in self?.onSetHome?(lat, lon, name) })
            return m
        }
        let newItem = item(L("New Marker")) { [weak self] in self?.onNewMarker?(Merc.lat(y: my), Merc.lon(x: mx)) }
        let startItem = item(L("Start Route Here")) { [weak self] in self?.onStartRoute?(lat, lon, name, false) }
        let finishItem = item(L("Finish Route Here")) { [weak self] in self?.onStartRoute?(lat, lon, name, true) }
        let homeItem = item(L("Set Home Point Here")) { [weak self] in self?.onSetHome?(lat, lon, name) }
        if let h = hit {
            onPickMarker?(h.file.id)
            let m = NSMenu()
            let head = NSMenuItem(title: L("File: %@", h.file.url.lastPathComponent), action: nil, keyEquivalent: "")
            head.isEnabled = false; m.addItem(head); m.addItem(.separator())
            m.addItem(item(L("Edit Marker …")) { [weak self] in self?.onEditMarker?(h.file.id, h.w.index) })
            m.addItem(item(L("Delete Marker …")) { [weak self] in self?.onDeleteMarker?(h.file.id, h.w.index) })
            m.addItem(.separator()); m.addItem(startItem); m.addItem(finishItem); m.addItem(homeItem)
            m.addItem(.separator()); m.addItem(newItem)
            return m
        }
        if let id = pickTrack(p) {
            onPick?(id)
            if let m = styleMenu?(id) { m.addItem(.separator()); m.addItem(startItem); m.addItem(finishItem); m.addItem(homeItem); m.addItem(newItem); return m }
        }
        let m = NSMenu(); m.addItem(startItem); m.addItem(finishItem); m.addItem(homeItem); m.addItem(.separator()); m.addItem(newItem); return m
    }

    /// The marker under the pointer (top-most first).
    private func markerHit(_ p: CGPoint) -> (file: GPXFile, w: Waypoint)? {
        var best: (GPXFile, Waypoint, Double)?
        for f in tracks.reversed() {
            for w in markerWaypoints(f) {
                let q = state.screen(mx: w.x, my: w.y)
                let r = 9 * Double(MarkerSize.factor) * (w.size ?? 1) + 4
                let d = Double(hypot(q.x - p.x, q.y - p.y))
                if d <= r, best == nil || d < best!.2 { best = (f, w, d) }
            }
        }
        return best.map { ($0.0, $0.1) }
    }
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { onExitEdit?(); return }          // ESC: editor first, then the profile
        if let we = wptEdit, e.keyCode == 51 || e.keyCode == 117 { we.deleteSelected(); return }
        if let ed = edit {
            switch e.keyCode {
            case 51, 117: ed.deleteSelected(); onEditChanged?(); return
            default: break
            }
        }
        // Page Up / Page Down: one zoom level in / out around the centre of the map
        if e.keyCode == 116 || e.keyCode == 121, e.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            zoom(by: e.keyCode == 116 ? 2 : 0.5, at: CGPoint(x: Double(state.width) / 2, y: Double(state.height) / 2))
            hideHover()
            return
        }
        // Option + left / right turns the map by 15°, Option + up points it to the north again
        if [123, 124, 126].contains(e.keyCode), e.modifierFlags.contains(.option), e.modifierFlags.intersection([.command, .control]).isEmpty {
            var r = e.keyCode == 126 ? 0 : state.rotation + (e.keyCode == 123 ? -1 : 1) * .pi / 12
            if r > .pi { r -= 2 * .pi } else if r < -.pi { r += 2 * .pi }
            state.rotation = r
            notify(); refreshLayers(); needsDisplay = true
            hideHover()
            return
        }
        // arrow keys move the map (Shift: farther); the view moves in the direction of the arrow
        if (123...126).contains(e.keyCode), e.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            let step: Double = e.modifierFlags.contains(.shift) ? 360 : 90
            switch e.keyCode {
            case 123: pan(dx: step, dy: 0)
            case 124: pan(dx: -step, dy: 0)
            case 125: pan(dx: 0, dy: -step)
            default: pan(dx: 0, dy: step)
            }
            hideHover()
            return
        }
        super.keyDown(with: e)
    }
    override func scrollWheel(with e: NSEvent) {
        hideHover()
        let p = convert(e.locationInWindow, from: nil)
        if e.modifierFlags.contains(.option) {
            // Option + scroll pans (useful with a trackpad)
            pan(dx: Double(e.scrollingDeltaX), dy: Double(e.scrollingDeltaY))
        } else {
            // Mouse wheel / two-finger scroll zooms around the cursor
            let dy = Double(e.scrollingDeltaY)
            guard dy != 0 else { return }
            let d = dy * (e.hasPreciseScrollingDeltas ? 0.006 : 0.12)
            zoom(by: exp(max(-0.6, min(0.6, d))), at: p)
        }
    }
    override func magnify(with e: NSEvent) {
        hideHover()
        zoom(by: 1 + Double(e.magnification), at: convert(e.locationInWindow, from: nil)) }
    // MARK: hover tooltip (all tracks under the pointer)

    private var hoverToken = 0
    /// The installed Garmin maps in the order they are asked for names (the selected one first).
    var nameMaps: [GarminMap] = []
    private var nameTimer: Timer?

    private func hideHover() {
        hoverToken += 1
        nameTimer?.invalidate(); nameTimer = nil
        hoverTimer?.invalidate(); hoverTimer = nil
        if !hoverLines.isEmpty { hoverLines = []; hoverIsMarker = false; needsDisplay = true }
    }

    private var lastMovePoint = CGPoint(x: -1, y: -1)

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        // a "move" to the same place (the system sends one after the view was redrawn) must not cancel what is being looked up
        if hypot(p.x - lastMovePoint.x, p.y - lastMovePoint.y) < 1.5 { return }
        lastMovePoint = p
        hideHover()
        guard edit == nil, plan == nil, measure == nil else { return }
        // names and road numbers from the installed Garmin maps: almost at once (the slower hints for tracks and markers follow)
        if UserDefaults.standard.object(forKey: "hoverPlaceNames") as? Bool ?? true, !nameMaps.isEmpty || !LocalRouting.shared.isEmpty {
            let token = hoverToken
            nameTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
                guard let self, token == self.hoverToken else { return }
                if self.markerHit(p) != nil || !self.tracksDescription(at: p).isEmpty { return }       // those have their own hint
                let (mx, my) = self.state.world(p)
                let lat = Merc.lat(y: my), lon = Merc.lon(x: mx), ws = self.state.worldSize
                let maps = self.nameMaps
                DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                    // the Garmin-compatible maps first (their files are small and quick), then the downloaded routing regions
                    let text = MapNames.lookup(maps: maps, lat: lat, lon: lon, worldSize: ws)?.title ?? LocalRouting.shared.nameAt(lat: lat, lon: lon, worldSize: ws)
                    guard let text else { return }
                    DispatchQueue.main.async {
                        guard let self, token == self.hoverToken else { return }
                        self.hoverIsMarker = true
                        self.hoverLines = [String(text.prefix(240))]
                        self.hoverPoint = p
                        self.needsDisplay = true
                    }
                }
            }
        }
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self else { return }
            if let hit = self.markerHit(p) {                          // marker: heading and description as the tooltip
                var lines = [hit.w.name.isEmpty ? L("(no heading)") : hit.w.name]
                for para in hit.w.desc.components(separatedBy: "\n") {
                    var rest = Substring(para)
                    while rest.count > 60 {
                        let cut = rest.prefix(60).lastIndex(of: " ") ?? rest.index(rest.startIndex, offsetBy: 60)
                        lines.append(String(rest[..<cut])); rest = rest[cut...].drop { $0 == " " }
                    }
                    if !rest.isEmpty { lines.append(String(rest)) }
                }
                lines.append(L("File: %@", hit.file.url.lastPathComponent))
                self.hoverIsMarker = true; self.hoverLines = lines; self.hoverPoint = p; self.needsDisplay = true
                return
            }
            let lines = self.tracksDescription(at: p)
            if !lines.isEmpty { self.hoverIsMarker = false; self.hoverLines = lines; self.hoverPoint = p; self.needsDisplay = true }
            else if self.hoverLines.isEmpty { self.showPlaceName(at: p) }          // nothing in the Garmin maps: read the name from the picture
        }
    }

    /// The pointer rests on the map where no track or marker is: the name written on the map there (read from the picture of the map on
    /// this computer with the system's text recognition: no internet, nothing is sent anywhere).
    private func showPlaceName(at p: CGPoint) {
        guard UserDefaults.standard.object(forKey: "hoverPlaceNames") as? Bool ?? true else { return }
        let token = hoverToken
        let area = CGRect(x: p.x - 160, y: p.y - 60, width: 320, height: 120).intersection(bounds)
        guard area.width > 30, area.height > 20, let rep = bitmapImageRepForCachingDisplay(in: area) else {
            return }
        cacheDisplay(in: area, to: rep)
        guard let img = rep.cgImage else {
            return }
        let sx = CGFloat(img.width) / area.width, sy = CGFloat(img.height) / area.height
        let target = CGPoint(x: (p.x - area.minX) * sx, y: (p.y - area.minY) * sy)       // pointer in the picture (pixels, from the top)
        let reach = 9 * sx                                                                // how far from the writing the pointer may be
        Task.detached(priority: .userInitiated) { [weak self] in
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: img).perform([req])
            var best: (String, CGFloat)?
            for o in req.results ?? [] {
                guard let c = o.topCandidates(1).first, c.confidence >= 0.4 else { continue }
                let text = c.string.trimmingCharacters(in: .whitespaces)
                guard text.filter({ $0.isLetter }).count >= 2 else { continue }           // not only numbers (heights, distances)
                let bb = o.boundingBox
                let r = CGRect(x: bb.minX * CGFloat(img.width), y: (1 - bb.maxY) * CGFloat(img.height), width: bb.width * CGFloat(img.width), height: bb.height * CGFloat(img.height))
                let dx = max(r.minX - target.x, 0, target.x - r.maxX), dy = max(r.minY - target.y, 0, target.y - r.maxY)
                let d = hypot(dx, dy)
                if d <= reach, best == nil || d < best!.1 { best = (text, d) }
            }
            guard let name = best?.0 else { return }
            await MainActor.run {
                guard let self, token == self.hoverToken else { return }
                self.hoverIsMarker = true
                self.hoverLines = [name]
                self.hoverPoint = p
                self.needsDisplay = true
            }
        }
    }

    override func mouseExited(with e: NSEvent) { hideHover() }

    private func tracksDescription(at p: CGPoint) -> [String] {
        let tol = 6.0
        let hb = state.worldBox(CGRect(x: p.x - tol, y: p.y - tol, width: 2 * tol, height: 2 * tol)), (x0, y0, x1, y1) = (hb.x0, hb.y0, hb.x1, hb.y1)
        let step = 0.6 / state.worldSize
        var hits: [(GPXFile, Double)] = []
        for f in tracks {
            guard f.maxX >= x0, f.minX <= x1, f.maxY >= y0, f.minY <= y1 else { continue }
            var best = Double.infinity
            if f.isWaypointFile {
                for w in f.waypoints { best = min(best, hypot(state.screen(mx: w.x, my: w.y).x - p.x, state.screen(mx: w.x, my: w.y).y - p.y)) }
                if best <= 9 { hits.append((f, best)) }
                continue
            }
            for seg in f.lodSegments(step: step) {
                var i = 0
                var prev: CGPoint?
                while i + 1 < seg.count {
                    let q = state.screen(mx: seg[i], my: seg[i + 1]); i += 2
                    if let a = prev, max(a.x, q.x) >= p.x - tol, min(a.x, q.x) <= p.x + tol, max(a.y, q.y) >= p.y - tol, min(a.y, q.y) <= p.y + tol {
                        best = min(best, distToSegment(p, a, q))
                    }
                    prev = q
                }
            }
            if best <= tol { hits.append((f, best)) }
        }
        // sorted by file name (natural order: "Tour 2" before "Tour 10")
        hits.sort { $0.0.url.lastPathComponent.localizedStandardCompare($1.0.url.lastPathComponent) == .orderedAscending }
        var lines = hits.prefix(12).map { (f, _) -> String in
            let name = f.url.deletingPathExtension().lastPathComponent
            if f.isWaypointFile { return L("%@ — waypoint", "\(name)") + (f.waypoints.first.map { $0.sym.isEmpty ? "" : " (\($0.sym))" } ?? "") }
            return L("%@ — ", "\(name)") + String(format: "%.1f km", f.distance / 1000) + (f.ascent > 0 ? String(format: ", ↑ %.0f m", f.ascent) : "")
        }
        if hits.count > 12 { lines.append(L("… and %@ more", "\(hits.count - 12)")) }
        return lines
    }

    private func drawHover(_ ctx: CGContext) {
        guard !hoverLines.isEmpty else { return }
        let head = hoverLines.count > 1 && !hoverIsMarker ? L("%@ Tracks", "\(hoverLines.count)") : ""
        var rows = hoverLines
        if !head.isEmpty { rows.insert(head, at: 0) }
        let wrap = NSMutableParagraphStyle(); wrap.lineBreakMode = .byWordWrapping
        let normal: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor, .paragraphStyle: wrap]
        let bold: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 12), .foregroundColor: NSColor.labelColor, .paragraphStyle: wrap]
        let strings = rows.enumerated().map { NSAttributedString(string: $0.element, attributes: ((hoverLines.count > 1 || hoverIsMarker) && $0.offset == 0) ? bold : normal) }
        // long texts are broken into several lines
        let maxText = max(120, min(380, bounds.width - 40))
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let boxes = strings.map { $0.boundingRect(with: CGSize(width: maxText, height: 10_000), options: opts) }
        let w = (boxes.map { ceil($0.width) }.max() ?? 100) + 16
        let heights = boxes.map { ceil($0.height) }
        let h = heights.reduce(0, +) + CGFloat(max(0, strings.count - 1)) * 2 + 10
        var x = hoverPoint.x + 14, y = hoverPoint.y + 18
        if x + w > bounds.width - 4 { x = max(4, hoverPoint.x - w - 8) }
        if y + h > bounds.height - 4 { y = max(4, hoverPoint.y - h - 8) }
        let r = CGRect(x: x, y: y, width: w, height: h)
        let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill(); path.fill()
        NSColor.separatorColor.setStroke(); path.lineWidth = 0.8; path.stroke()
        var ty = r.minY + 5
        for (i, str) in strings.enumerated() {
            str.draw(with: CGRect(x: r.minX + 8, y: ty, width: w - 16, height: heights[i]), options: opts)
            ty += heights[i] + 2
        }
    }

    /// Nearest visible track within a few pixels of `p` (foreground track has priority).
    private func pickTrack(_ p: CGPoint) -> String? {
        let tol = 7.0
        var best: (String, Double)?
        let order = tracks.reversed()          // top-most first
        for f in order {
            let hb = state.worldBox(CGRect(x: p.x - tol, y: p.y - tol, width: 2 * tol, height: 2 * tol)), (x0, y0, x1, y1) = (hb.x0, hb.y0, hb.x1, hb.y1)
            guard f.maxX >= x0, f.minX <= x1, f.maxY >= y0, f.minY <= y1 else { continue }
            var d = Double.infinity
            if f.isWaypointFile {
                for w in f.waypoints { let q = state.screen(mx: w.x, my: w.y); d = min(d, hypot(q.x - p.x, q.y - p.y) - 3) }
            }
            for seg in f.segments {
                var i = 0
                var prev: CGPoint?
                while i + 1 < seg.count {
                    let q = state.screen(mx: seg[i], my: seg[i + 1]); i += 2
                    if let a = prev { d = min(d, distToSegment(p, a, q)) }
                    prev = q
                }
            }
            if d <= tol {
                if f.id == foreground { return f.id }       // keep the top one when clicking on it
                if best == nil || d < best!.1 - 0.5 { best = (f.id, d) }
            }
        }
        return best?.0
    }

    private func distToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let l2 = dx * dx + dy * dy
        var t = l2 == 0 ? 0 : ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2
        t = max(0, min(1, t))
        return Double(hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy)))
    }
}


/// Target for menu items made from closures.
final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}
