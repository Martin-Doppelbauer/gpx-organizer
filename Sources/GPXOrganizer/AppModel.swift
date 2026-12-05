import SwiftUI
import Combine
import AppKit
import BCCore

@MainActor
final class AppModel: ObservableObject {
    static var mapsRoot: URL { AppSettings.mapsRoot }

    @Published var rootURL: URL
    @Published var tree: FolderNode?
    @Published var maps: [GarminMap] = [] { didSet { analyzeRoutingInBackground() } }
    @Published var extraMapPaths: [String] = UserDefaults.standard.stringArray(forKey: "extraMaps") ?? []
    @Published var selectedMapID: String?
    @Published var selection: String?            // FolderNode id (path)
    @Published var displayedFolder: String? {    // folder whose GPX files (recursive) are shown
        didSet { if let d = displayedFolder, d != oldValue { UserDefaults.standard.set(d, forKey: "lastFolder") } }       // opened again at the next start
    }
    @Published var foregroundPath: String? {      // GPX file drawn on top
        didSet { profileHighlight = nil; if showProfile || trackColorMode != .off { updateProfile() } }
    }
    /// Off by default (and not remembered): only tracks directly inside the selected folder are read and shown.
    /// When switched on, the tracks of all sub-folders are read and shown as well.
    @Published var includeSubfolders = false {
        didSet { if oldValue != includeSubfolders { refreshTracks(fit: false) } }
    }
    @Published var plan: PlanSession?
    /// Files of the selected folder as shown in the lower list (sorted).
    @Published var fileRows: [FolderNode] = []
    @Published var fileRevision = 0
    @Published var fileSortReversed = UserDefaults.standard.bool(forKey: "fileSortReversed") {
        didSet { UserDefaults.standard.set(fileSortReversed, forKey: "fileSortReversed"); applySort() }
    }
    @Published var fileSort: FileSort = FileSort(rawValue: UserDefaults.standard.string(forKey: "fileSort") ?? "") ?? .name {
        didSet { UserDefaults.standard.set(fileSort.rawValue, forKey: "fileSort"); applySort() }
    }
    var fileNodes: [FolderNode] = []
    @Published var wptEdit: WaypointEditSession?
    /// Curves shown in the lower graph (those that the file does not have are left out).
    @Published var profileChannels: Set<ProfileChannel> = {
        let d = UserDefaults.standard
        if let s = d.string(forKey: "profileChannels") { return Set(s.split(separator: ",").compactMap { ProfileChannel(rawValue: String($0)) }) }
        switch d.string(forKey: "profileMode") ?? "" { case "speed": return [.speed]; case "both": return [.elevation, .speed]; default: return [.elevation] }
    }() {
        didSet { UserDefaults.standard.set(profileChannels.map(\.rawValue).sorted().joined(separator: ","), forKey: "profileChannels") }
    }
    /// The coloured heart rate zone bar over the graph.
    @Published var hrZones = UserDefaults.standard.bool(forKey: "hrZones") { didSet { UserDefaults.standard.set(hrZones, forKey: "hrZones") } }
    @Published var showPrefetch = false
    @Published var photosOn = UserDefaults.standard.bool(forKey: "photosOn") { didSet { UserDefaults.standard.set(photosOn, forKey: "photosOn"); if !photosOn { photoStrip = nil } } }
    @Published var photosAlongTrack = UserDefaults.standard.bool(forKey: "photosAlongTrack") { didSet { UserDefaults.standard.set(photosAlongTrack, forKey: "photosAlongTrack") } }
    @Published var photoStrip: [PhotoItem]?          // photos of the clicked stamp (strip at the bottom)
    @Published var photoViewIndex: Int?              // photo shown large
    @Published var photoRevision = 0
    let photos = PhotoStore.shared
    /// Each window (tab) has its own model. Menu commands act on the window that is in front.
    weak var window: NSWindow?
    static let all = NSHashTable<AppModel>.weakObjects()
    static let allModels = NSHashTable<AppModel>.weakObjects()        // all windows (tabs)
    static weak var lastActive: AppModel?        // the window (tab) that was in front last
    static func keyModel() -> AppModel? { all.allObjects.first { $0.window?.isKeyWindow == true } ?? all.allObjects.first }
    var isKeyWindow: Bool { window?.isKeyWindow ?? true }
    func menuEvents(_ n: Notification.Name) -> AnyPublisher<Notification, Never> {
        NotificationCenter.default.publisher(for: n).filter { [weak self] _ in self?.isKeyWindow ?? true }.eraseToAnyPublisher()
    }
    var photoObs: NSObjectProtocol?
    var photoChangeObs: NSObjectProtocol?
    let photoCache = PhotoMapCache()
    @Published var measure: MeasureSession?
    @Published var showKomootImport = false
    @Published var showKomootExport = false
    @Published var komootExportMode = false          // the Komoot dialog shows "Export" (otherwise "Import")
    @Published var garminSendMode = false            // the Garmin dialog shows "Send to device" (otherwise "Import")
    @Published var noticeText: String?              // short message at the top of the map
    var trashedNames: [String] = []
    var trashNoticeWork: DispatchWorkItem?
    @Published var showGarminImport = false
    @Published var showGarminSend = false
    var garminSendIDs: [String] = []
    @Published var iconPickerOpen = false
    var iconPickerIDs: [String] = []
    var iconPickerHome = false                      // the icon picker is for the home point, not for files
    @Published var markerDraft: MarkerDraft?          // marker sheet (new or edited marker)
    @Published var saveRouteDraft: SaveRouteDraft?    // "Save Route" sheet
    @Published var stagesDraft: StagesDraft?          // "Plan Stages" sheet
    @Published var elevationFix: ElevationFixDraft?   // "Replace Elevation Data" sheet
    var fileIcons: [String: String] = [:]        // icon name per file, read from the files (gpxorg:icon); never stored in the preferences
    var trackStart: [String: Date] = [:]                               // time of the recording (first time stamp), for sorting by date
    var trackDistance: [String: Double] = [:]                          // length in metres per loaded track file (for the list)
    var trackKinds: [String: TrackKind] = [:]                          // detected kind per loaded track file
    @Published var multiSelected: Set<String> = []   // files marked in the list (when more than one)
    @Published var dropTarget: String?          // folder row currently highlighted as drop target
    @Published var renamingID: String?          // row currently being renamed in place
    var renameWork: DispatchWorkItem?
    let folderWatcher = FolderWatcher()             // watches the shown folder while the app is in the background
    var focusObservers: [NSObjectProtocol] = []
    var externalWork: DispatchWorkItem?
    var externalDirty = false
    var renameRestore: String?
    var lastClickTime = Date.distantPast
    var lastClickID: String?
    var fileIconColors: [String: [Double]] = [:]   // icon color chosen in the file (gpxorg:iconcolor)
    var waypointIcons: [String: String] = [:]      // path -> SF Symbol name
    var pendingFit: String?                         // file whose full extent is shown once it has loaded
    var searchQuery = ""                           // text of the search field (empty = show the selected folder)
    var waypointRank: [String: Int] = [:]          // path -> color order, for waypoint-only files
    var waypointColors: [String: [Double]] = [:]   // path -> marker color, for files that only contain waypoints
    var dragSources: [String] = []              // all rows moved by the current drag (multi-selection)
    var dragSource: String?                     // path of a row being dragged inside the list
    var pendingSelect: String?
    /// Load sharper tiles (one zoom level deeper: ~4x the data).
    @Published var sharpTiles: Bool = UserDefaults.standard.bool(forKey: "sharpTiles") {
        didSet { UserDefaults.standard.set(sharpTiles, forKey: "sharpTiles"); viewRevision += 1 }
    }
    var pendingOpen: String?
    @Published var showPoints = false
    @Published var showProfile = false { didSet { if showProfile { updateProfile() } else { updateProfileWindow() } } }
    @Published var profile: Profile? { didSet { rebuildColorTrack(); updateProfileWindow(); if abs((profile?.totalDistance ?? 0) - (oldValue?.totalDistance ?? 0)) > 1 { profileZoom = nil } } }
    /// Stretch of the track (metres from the start) that the map shows right now; nil = the whole track is in view or none of it.
    @Published var profileWindow: (lo: Double, hi: Double)?      // from the first to the last visible place (decides what the graph shows)
    /// The parts of the track the map shows right now (can be several); empty when the whole track is visible: shaded blue in the graph.
    @Published var profileWindows: [(lo: Double, hi: Double)] = []
    /// Zoom chosen in the graph itself (metres from the start); while it is set the graph does not follow the map.
    @Published var profileZoom: (lo: Double, hi: Double)?
    @Published var trackColorMode = TrackColorMode(rawValue: UserDefaults.standard.string(forKey: "trackColorMode") ?? "") ?? .off {
        didSet { UserDefaults.standard.set(trackColorMode.rawValue, forKey: "trackColorMode"); if trackColorMode != .off, profile == nil { updateProfile() }; rebuildColorTrack() }
    }
    @Published var directionArrows = UserDefaults.standard.object(forKey: "directionArrows") as? Bool ?? true { didSet { UserDefaults.standard.set(directionArrows, forKey: "directionArrows") } }
    @Published var colorTrack: ColorTrack?
    @Published var profileCursor: Int?
    var profileAnchor: Double?
    @Published var profileLiveRange: (Double, Double)?     // while dragging in the profile
    @Published var profileHighlight: (Double, Double)?     // range selected in the profile (no edit session)
    @Published var edit: EditSession?
    @Published var styles: [String: TrackStyle] = [:]          // read from the files (gpxorg:color / width), never stored in the preferences
    let colorHelper = ColorPanelHelper()
    @Published var tracks: [GPXFile] = []        // currently displayed, in draw order (foreground last)
    @Published var loadingCount = 0
    /// Not @Published: the map updates it on every mouse event and must not re-render the whole UI.
    var view = ViewState(mx: Merc.x(lon: 9.0), my: Merc.y(lat: 49.1), worldSize: 4_194_304, width: 800, height: 600) {
        didSet { if plan != nil { refreshLocalRegion() }; updateProfileWindow(); scheduleViewSave() }      // the blue stretch in the graph always follows the map
    }
    /// The map section of the last run is shown again (and not replaced by the whole extent of the first folder).
    var startedWithSavedView = false
    private var viewSaveWork: DispatchWorkItem?
    private func scheduleViewSave() {
        viewSaveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveViewNow() }
        viewSaveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }
    func saveViewNow() {
        guard view.mx.isFinite, view.my.isFinite, view.worldSize.isFinite, view.worldSize > 0 else { return }
        UserDefaults.standard.set([view.mx, view.my, view.worldSize], forKey: "mapSection")
    }
    private func restoreSavedView() {
        guard let a = UserDefaults.standard.array(forKey: "mapSection") as? [Double], a.count == 3,
              a.allSatisfy({ $0.isFinite }), a[0] >= 0, a[0] <= 1, a[1] > 0, a[1] < 1, a[2] >= 1024, a[2] <= 134217728 else { return }
        view.mx = a[0]; view.my = a[1]; view.worldSize = a[2]
        startedWithSavedView = true
    }
    /// While planning a route: the downloaded region that covers the whole visible map (published only when it changes).
    @Published var localRegionInView: String?

    /// The installed Garmin maps in the order they are asked for names and road numbers (the selected map first, then those with roads).
    var mapsForNames: [GarminMap] {
        let sel = selectedMapID
        return maps.filter { $0.isSupported }.sorted {
            ($0.id == sel ? 0 : (routableMaps[$0.id] == true ? 1 : 2)) < ($1.id == sel ? 0 : (routableMaps[$1.id] == true ? 1 : 2))
        }
    }

    func refreshLocalRegion() {
        var name: String?
        if let plan, plan.online || plan.map == nil, RoutingPrefs.useLocal {
            let v = view
            let bx = v.worldBoxOfView, a = (bx.x0, bx.y0), b = (bx.x1, bx.y1)
            let pts = [(a.0, a.1), (b.0, a.1), (a.0, b.1), (b.0, b.1)].map { (lat: Merc.lat(y: $0.1), lon: Merc.lon(x: $0.0)) }
            name = LocalRouting.shared.regionName(covering: pts)
        }
        if name != localRegionInView { DispatchQueue.main.async { [weak self] in if self?.localRegionInView != name { self?.localRegionInView = name } } }
    }
    @Published var viewRevision = 0
    @Published var fitRequest = 0

    var cache: [String: GPXFile] = [:]
    private var lastTrackPublish = Date.distantPast
    var failed: Set<String> = []
    var loadGeneration = 0

    var selectedMap: GarminMap? { maps.first { $0.id == selectedMapID } }
    @Published var onlineSources: [TileSource] = OnlineMapStore.shared.sources
    var onlineMapsSink: AnyCancellable?
    var imagerySink: AnyCancellable?
    // 3D view of the map (terrain from the elevation model, the map draped over it)
    let scene3D = Scene3DController()
    @Published var threeDOn = false { didSet { if threeDOn != oldValue { threeDChanged() } } }
    private func threeDChanged() {
        if threeDOn { scene3D.prepare(from: view) }
        else { scene3D.stopAnimation(); var v = view; scene3D.syncBack(into: &v); view = v; viewRevision += 1 }       // the 2D map shows the place that was looked at
    }

    // aerial imagery (like BirdsEye): shown above the map, with a transparency
    @Published var imagerySources: [TileSource] = OnlineMapStore.imagery.sources
    @Published var aerialOn = UserDefaults.standard.bool(forKey: "aerialOn") { didSet { UserDefaults.standard.set(aerialOn, forKey: "aerialOn"); viewRevision += 1 } }
    @Published var aerialID: String? = UserDefaults.standard.string(forKey: "aerialID") { didSet { UserDefaults.standard.set(aerialID, forKey: "aerialID"); viewRevision += 1 } }
    @Published var aerialOpacity: Double = (UserDefaults.standard.object(forKey: "aerialOpacity") as? Double) ?? 1.0 {
        didSet { UserDefaults.standard.set(aerialOpacity, forKey: "aerialOpacity"); viewRevision += 1 }
    }
    var aerialSource: TileSource? { imagerySources.first { $0.id == aerialID } ?? imagerySources.first }
    var activeImagery: TileSource? { aerialOn ? aerialSource : nil }
    var selectedTileSource: TileSource? { onlineSources.first { $0.id == selectedMapID } }
    private var lastGarminID: String?
    /// Garmin map used for route planning (the selected one, or the last Garmin map when an online map is shown).
    var routingMap: GarminMap? {
        if let m = selectedMap, m.isSupported { return m }
        return maps.first { $0.id == lastGarminID && $0.isSupported } ?? maps.first { $0.isSupported }
    }
    /// Online maps route on OpenStreetMap data via BRouter; Garmin maps route offline with their own data.
    var routingOnline: Bool { selectedTileSource != nil }
    /// Garmin map id -> has routable roads/paths (filled by the analysis that runs at every start).
    @Published var routableMaps: [String: Bool] = [:]
    private var routingAnalysis: Task<Void, Never>?

    /// Derives the routing rules of every Garmin map from its own data (in the background).
    func analyzeRoutingInBackground() {
        routingAnalysis?.cancel()
        let list = maps.filter { $0.isSupported }
        routingAnalysis = Task.detached(priority: .utility) { [weak self] in
            for m in list {
                if Task.isCancelled { return }
                let ok = (m.routingRules ?? m.analyzeRouting()).isRoutable
                await MainActor.run { self?.routableMaps[m.id] = ok; self?.plan?.recompute() }
            }
        }
    }
    var foreground: GPXFile? { tracks.first { $0.id == foregroundPath } }

    init() {
        // older versions had "date ascending" and "date descending": now one criterion that can be reversed
        let ud = UserDefaults.standard
        if let old = ud.string(forKey: "fileSort"), old == "dateAsc" || old == "dateDesc" {
            let rev = (old == "dateDesc") != ud.bool(forKey: "fileSortReversed")
            ud.set("date", forKey: "fileSort"); ud.set(rev, forKey: "fileSortReversed")
            fileSort = .date; fileSortReversed = rev
        }
        UserDefaults.standard.removeObject(forKey: "fileIcons")      // icons, colors and widths live in the GPX files only
        UserDefaults.standard.removeObject(forKey: "trackStyles")
        _ = KindSettings.shared                 // applies the stored speed limits for the track icons
        let d = UserDefaults.standard
        // a fresh installation shows the home folder until the first-start questions are answered
        rootURL = d.string(forKey: "rootPath").map { URL(fileURLWithPath: $0) }
            ?? AppSettings.defaultRouteFolder
        selectedMapID = d.string(forKey: "mapID")
        maps = Self.loadMaps(extra: extraMapPaths)
        if selectedTileSource == nil, selectedMap == nil || !(selectedMap!.isSupported) { selectedMapID = maps.first { $0.isSupported }?.id }
        restoreSavedView()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveViewNow() }
        }
        // a fresh installation reads no folder before the first-start questions are answered (no needless macOS permission prompts)
        if !AppSettings.needsFirstStart { reloadTree() }
        installFocusWatch()
        observeOnlineMaps()
        Self.allModels.add(self)
        startSpaceMouse()
    }

    /// Fresh installation: asks about the maps folder, then switches to the Documents folder and the chosen maps folder.
    func firstStart() {
        guard AppSettings.needsFirstStart else { AppSettings.runFirstStartIfNeeded(); return }
        AppSettings.runFirstStartIfNeeded()
        let d = UserDefaults.standard
        if let p = d.string(forKey: "rootPath") { rootURL = URL(fileURLWithPath: p) }
        TileCache.shared.reconfigure()
        maps = Self.loadMaps(extra: extraMapPaths)
        selectedMapID = d.string(forKey: "mapID")
        displayedFolder = nil
        reloadTree()
    }

    func chooseRoot(_ url: URL) {
        guard url.path != rootURL.path || tree == nil else { return }
        guard confirmLeaveEdit() else { return }
        showPoints = false; showProfile = false
        rootURL = url
        UserDefaults.standard.set(url.path, forKey: "rootPath")
        selection = nil; foregroundPath = nil; displayedFolder = nil; tracks = []
        reloadTree()
    }

    /// Double-click on a folder: make it the list's root folder.
    func enterFolder(_ url: URL) { chooseRoot(url) }

    var canGoUp: Bool { rootURL.path != "/" && rootURL.deletingLastPathComponent().path != rootURL.path }

    /// Arrow at the bottom of the list: switch to the parent folder.
    func goUp() {
        guard canGoUp else { return }
        chooseRoot(rootURL.deletingLastPathComponent())
    }

    func reloadTree() {
        let url = rootURL
        Task.detached(priority: .userInitiated) {
            let t = FolderNode.build(url)
            _ = t.children          // read the first level in the background
            await MainActor.run {
                self.tree = t
                if self.searchActive { if let sel = self.pendingSelect ?? self.pendingOpen { self.cache.removeValue(forKey: sel) }; self.refreshTracks(fit: false) }
                if let s = self.selection, t.find(s) == nil { self.selection = nil }
                if let sel = self.pendingSelect, t.find(sel) != nil {
                    self.pendingSelect = nil
                    self.cache.removeValue(forKey: sel)
                    self.select(sel)
                    for delay in [0.25, 0.7] {          // the file may have moved in the list (renamed, merged, imported): show it there
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            guard let self, self.foregroundPath == sel else { return }
                            scrollFileListToTop(sel, rows: self.fileRows, offsetFraction: 0.3)
                        }
                    }
                    return
                }
                if let open = self.pendingOpen, t.find(open) != nil {
                    self.pendingOpen = nil
                    self.plan = nil
                    self.displayedFolder = URL(fileURLWithPath: open).deletingLastPathComponent().path
                    self.cache.removeValue(forKey: open)
                    self.refreshTracks(fit: false)
                    self.openTrack(open)
                    return
                }
                if self.displayedFolder == nil {
                    // the folder of the last run is selected again (when it still exists below the root folder)
                    let saved = UserDefaults.standard.string(forKey: "lastFolder")
                    if let saved, saved != t.id, let n = t.find(saved), n.isFolder { self.displayedFolder = saved } else { self.displayedFolder = t.id }
                    let keep = self.startedWithSavedView; self.startedWithSavedView = false
                    self.refreshTracks(fit: !keep)
                }
                else { self.cache.removeAll(); self.refreshTracks(fit: false) }
            }
        }
    }

    /// The maps folder was changed in Settings: rescan it and keep a usable map selected.
    func mapsFolderChanged() {
        maps = Self.loadMaps(extra: extraMapPaths)
        if selectedTileSource == nil, selectedMap == nil || !(selectedMap!.isSupported) { selectedMapID = maps.first { $0.isSupported }?.id }
        fileRevision += 1
    }

    static func loadMaps(extra: [String]) -> [GarminMap] {
        var list = GarminMap.discover(in: mapsRoot)
        for p in extra where FileManager.default.fileExists(atPath: p) {
            let m = GarminMap(imgURL: URL(fileURLWithPath: p))
            if !list.contains(where: { $0.id == m.id }) { list.append(m) }
        }
        return list
    }

    /// Lets the user pick Garmin .img files (or folders containing them) and adds them to the map list.
    func chooseMapFiles() {
        let panel = NSOpenPanel()
        panel.message = L("Choose a Garmin map (.img, e.g. gmapsupp.img) or a folder containing such files")
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = L("Add")
        guard panel.runRemembering() == .OK else { return }
        var found: [String] = []
        for u in panel.urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            if isDir.boolValue {
                let en = FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                while let f = en?.nextObject() as? URL { if f.pathExtension.lowercased() == "img" { found.append(f.path) } }
            } else { found.append(u.path) }
        }
        guard !found.isEmpty else { return }
        for f in found where !extraMapPaths.contains(f) { extraMapPaths.append(f) }
        UserDefaults.standard.set(extraMapPaths, forKey: "extraMaps")
        maps = Self.loadMaps(extra: extraMapPaths)
        if let first = found.compactMap({ p in maps.first { $0.id == "img:" + p && $0.isSupported } }).first { selectMap(first.id) }
    }

    func removeExtraMap(_ path: String) {
        extraMapPaths.removeAll { $0 == path }
        UserDefaults.standard.set(extraMapPaths, forKey: "extraMaps")
        maps = Self.loadMaps(extra: extraMapPaths)
        if selectedMap == nil, selectedTileSource == nil { selectedMapID = maps.first { $0.isSupported }?.id }
    }

    func selectMap(_ id: String) {
        selectedMapID = id
        if selectedMap != nil { lastGarminID = id }
        plan?.map = routingMap; plan?.online = routingOnline
        UserDefaults.standard.set(id, forKey: "mapID")
    }

    func select(_ id: String?, fit doFit: Bool = true) {
        renameWork?.cancel()               // a pending slow-click rename must not start after the selection moved on
        if wptEdit != nil, id != wptEdit?.url.path { guard confirmLeaveWaypointEdit() else { return } }
        if edit != nil, id != edit?.url.path {
            guard confirmLeaveEdit() else { return }
            // leaving the editor by picking another track: the editor closes, the profile follows the new track
            showPoints = false
        }
        selection = id
        guard let id, let tree, let node = tree.find(id) else { return }
        if node.isFolder {
            if searchActive { searchQuery = ""; NotificationCenter.default.post(name: .searchCleared, object: nil) }
            displayedFolder = id
            showProfile = false
            foregroundPath = nil
            refreshTracks(fit: true)
        } else {
            // keep the surrounding folder context; make sure the file belongs to what is displayed
            let parent = node.url.deletingLastPathComponent().path
            let inside = includeSubfolders && (displayedFolder.map { id.hasPrefix($0 + "/") } ?? false)
            if !searchActive, displayedFolder != parent && !inside { displayedFolder = parent }
            foregroundPath = id
            showProfile = !(cache[id]?.isWaypointFile == true || waypointColors[id] != nil)     // single click: show the elevation profile (not for waypoints)
            if searchActive { reorderTracks(); viewRevision += 1 } else { refreshTracks(fit: false) }
            if doFit { fitSelection(id) }
        }
    }

    /// Selecting a track on the map highlights its row in the folder tree as well.
    func selectFromMap(_ id: String, openProfile: Bool = true) {
        selection = id
        foregroundPath = id
        if openProfile, cache[id]?.isWaypointFile != true { showProfile = true }     // single click on the map: show the elevation profile (a marker click leaves the map as it is)
        reorderTracks()
        // the list follows: only this file is marked, and its row scrolls to the top
        NotificationCenter.default.post(name: .fileKeySelect, object: id, userInfo: ["extend": false])
        for delay in [0.15, 0.5] {         // again after the list has settled (it may scroll by itself when its selection changes)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.foregroundPath == id else { return }
                scrollFileListToTop(id, rows: self.fileRows)
            }
        }
    }

    /// A track picked in the file list (mouse or arrow keys) is shown completely right away; if it is not loaded yet, as soon as it is.
    /// Several files marked in the list: the whole group is brought into view.
    func setMultiSelected(_ ids: Set<String>) {
        let m: Set<String> = ids.count > 1 ? ids : []
        guard m != multiSelected else { return }
        multiSelected = m
        let files = m.compactMap { cache[$0] }
        if !files.isEmpty { fit(to: files) }
    }

    private func fitSelection(_ id: String) {
        guard let f = cache[id] else { pendingFit = id; return }
        pendingFit = nil
        func apply() {
            fit(to: [f])
            if f.isWaypointFile { view.worldSize = min(view.worldSize, 256.0 * 16384); viewRevision += 1 }      // single waypoints: not closer than zoom 14
        }
        apply()
        // the elevation profile may open with this selection and shrink the map: fit again once the new size is known
        let h0 = view.height
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.foregroundPath == id, self.multiSelected.isEmpty, self.view.height != h0 else { return }
            apply()
        }
    }

    // MARK: tracks

    func refreshTracks(fit doFit: Bool) {
        if searchActive { runSearch(fit: doFit); return }
        guard let tree, let folder = displayedFolder, let node = tree.find(folder) else { tracks = []; setFiles([]); return }
        if includeSubfolders {
            // reading a whole folder tree can take a moment: do it off the main thread
            loadGeneration += 1
            let gen = loadGeneration
            if loadingCount == 0 { loadingCount = 1 }
            Task.detached(priority: .userInitiated) {
                let nodes = node.fileNodesRecursive()
                await MainActor.run {
                    guard gen == self.loadGeneration else { return }
                    self.setFiles(nodes)
                    self.startLoading(urls: nodes.map { $0.url }, fit: doFit)
                }
            }
        } else {
            let nodes = (node.children ?? []).filter { !$0.isFolder }
            setFiles(nodes)
            startLoading(urls: nodes.map { $0.url }, fit: doFit)
        }
    }

    func setFiles(_ nodes: [FolderNode]) { fileNodes = nodes; applySort() }

    /// Notes which loaded files are waypoint-only files (they get their own icon and are sorted first); re-sorts when that changes.
    func refreshWaypointKinds() {
        if let p = pendingFit, p == foregroundPath, cache[p] != nil { fitSelection(p) }
        var changed = false
        var iconsFromFiles = false
        var newStyles = styles
        for f in tracks {
            let st = Self.style(of: f)
            if newStyles[f.id] != st { newStyles[f.id] = st }
            if fileIcons[f.id] != f.embeddedIcon { fileIcons[f.id] = f.embeddedIcon; iconsFromFiles = true }   // the file is the only source
            f.iconOverride = fileIcons[f.id]
            let ic = f.embeddedIconColor.flatMap { Waypoint.rgb(fromHex: $0) }
            if fileIconColors[f.id] != ic { fileIconColors[f.id] = ic; changed = true }
            if !f.isWaypointFile, trackKinds[f.id] == nil { trackKinds[f.id] = f.kind; changed = true }
            if !f.isWaypointFile, f.distance > 0, abs((trackDistance[f.id] ?? -1) - f.distance) > 1 { trackDistance[f.id] = f.distance; changed = true }
            if trackStart[f.id] == nil, let t = f.startTime { trackStart[f.id] = Date(timeIntervalSince1970: t); changed = true }
        }
        if iconsFromFiles { changed = true }
        if newStyles != styles { styles = newStyles }
        for f in tracks where f.isWaypointFile {
            // the icon of the (first) marker as the map shows it; a file with several markers and an icon of its own shows that one
            let first = f.waypoints[0]
            let m: (symbol: String, rgb: [Double]) = {
                if f.waypoints.count > 1, f.iconOverride != nil { return IconStyle.marker(file: f, sym: first.sym) }
                let l = markerLook(f, first); return (l.symbol, l.rgb)
            }()
            if waypointColors[f.id] != m.rgb || waypointIcons[f.id] != m.symbol {
                waypointColors[f.id] = m.rgb; waypointIcons[f.id] = m.symbol; waypointRank[f.id] = Waypoint.colorRank(rgb: m.rgb); changed = true
            }
        }
        if changed { applySort() }
    }

    func applySort() {
        // grouped by the symbol that is actually shown (a chosen icon and the automatic icon of the same look belong together)
        let rows = fileSort.sorted(fileNodes, waypointRank: { self.waypointRank[$0.id] }, iconKey: { self.rowIcon($0.id).name },
                                   dateOf: { self.trackStart[$0.id] })
        fileRows = fileSortReversed ? rows.reversed() : rows
        fileRevision += 1
    }

    func startLoading(urls: [URL], fit doFit: Bool) {
        loadGeneration += 1
        let gen = loadGeneration
        let missing = urls.filter { cache[$0.path] == nil && !failed.contains($0.path) }
        tracks = urls.compactMap { cache[$0.path] }
        reorderTracks()
        refreshWaypointKinds()
        if missing.isEmpty { if doFit { fit(to: tracks) }; return }
        loadingCount = missing.count
        let wanted = foregroundPath
        Task.detached(priority: .userInitiated) {
            // Parse in parallel batches; publish progressively.
            let batch = 24
            var i = 0
            while i < missing.count {
                let chunk = Array(missing[i..<min(i + batch, missing.count)])
                let results = await withTaskGroup(of: (String, GPXFile?).self) { g -> [(String, GPXFile?)] in
                    for u in chunk { g.addTask { (u.path, GPXFile.load(u)) } }
                    var r: [(String, GPXFile?)] = []
                    for await x in g { r.append(x) }
                    return r
                }
                i += batch
                let done = i
                let stop: Bool = await MainActor.run {
                    for (p, f) in results { if let f { self.cache[p] = f } else { self.failed.insert(p) } }
                    guard gen == self.loadGeneration else { return true }
                    self.loadingCount = max(0, missing.count - done)
                    // publish the growing track list at most twice a second (each publish re-renders the overlay)
                    if Date().timeIntervalSince(self.lastTrackPublish) > 0.5 {
                        self.lastTrackPublish = Date()
                        self.tracks = urls.compactMap { self.cache[$0.path] }
                        self.reorderTracks()
                        self.refreshWaypointKinds()
                    }
                    return false
                }
                if stop { return }
            }
            await MainActor.run {
                guard gen == self.loadGeneration else { return }
                self.loadingCount = 0
                self.tracks = urls.compactMap { self.cache[$0.path] }
                self.reorderTracks()
                self.refreshWaypointKinds()
                if doFit { self.fit(to: self.tracks) }
                else if let w = wanted, let f = self.cache[w] { self.fitIfOffscreenLoaded(f) }
            }
        }
    }

    private func fitIfOffscreenLoaded(_ f: GPXFile) {
        let bx = view.worldBoxOfView, (x0, y0, x1, y1) = (bx.x0, bx.y0, bx.x1, bx.y1)
        if f.maxX < x0 || f.minX > x1 || f.maxY < y0 || f.minY > y1 { fit(to: [f]) }
    }

    func reorderTracks() {
        guard let fg = foregroundPath else { return }
        var t = tracks.filter { $0.id != fg }
        if let f = tracks.first(where: { $0.id == fg }) { t.append(f) }
        tracks = t
    }

    func fit(to files: [GPXFile]) {
        let withData = files.filter { $0.minX.isFinite }
        guard !withData.isEmpty else { return }
        let x0 = withData.map(\.minX).min()!, x1 = withData.map(\.maxX).max()!
        let y0 = withData.map(\.minY).min()!, y1 = withData.map(\.maxY).max()!
        guard [x0, x1, y0, y1].allSatisfy(\.isFinite) else { return }           // never move the map to an impossible place
        let w = max(x1 - x0, 1e-7), h = max(y1 - y0, 1e-7)
        let pad = 0.88
        let ws = min(Double(view.width) * pad / w, Double(view.height) * pad / h)
        view.mx = (x0 + x1) / 2; view.my = (y0 + y1) / 2
        view.worldSize = max(1024.0, min(67108864.0, ws))
        viewRevision += 1
    }

    /// Zoom buttons and ⌘+ / ⌘−: changes the scale around the middle of the map.
    // MARK: SpaceMouse (3Dconnexion): moves and zooms the 2D map, steers the 3D view

    private func startSpaceMouse() {
        let sm = SpaceMouse.shared
        sm.onMotion = { [weak self] x, y, z, rx, ry, rz, dt in
            guard let self else { return }
            if self.threeDOn { self.scene3D.spaceMouse(x: x, y: y, z: z, rx: rx, ry: ry, rz: rz, dt: dt) }
            else { self.spaceMouse2D(x: x, y: y, z: z, rz: rz, dt: dt) }
        }
        sm.onButton = { [weak self] b in
            guard let self else { return }
            if self.threeDOn { if b == 1 { self.scene3D.resetView() } else if b == 2 { self.scene3D.resetNorth() } }
            else if b == 1 { self.fitAll() } else if b == 2 { self.resetRotation() }
        }
        sm.start()
    }

    // MARK: turning the 2D map

    private var rotTimer: Timer?

    func setRotation(_ r: Double) {
        rotTimer?.invalidate(); rotTimer = nil
        var a = r.truncatingRemainder(dividingBy: 2 * .pi)
        if a > .pi { a -= 2 * .pi } else if a < -.pi { a += 2 * .pi }
        var v = view; v.rotation = a; view = v
        viewRevision += 1
    }

    /// North up again: the map turns the short way round.
    func resetRotation() {
        rotTimer?.invalidate()
        let r0 = view.rotation
        guard abs(r0) > 1e-6 else { return }
        let start = Date()
        rotTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                let p = min(1, Date().timeIntervalSince(start) / 0.35)
                let e = p < 0.5 ? 2 * p * p : 1 - pow(-2 * p + 2, 2) / 2
                var v = self.view; v.rotation = r0 * (1 - e); self.view = v
                self.viewRevision += 1
                if p >= 1 { t.invalidate(); self.rotTimer = nil }
            }
        }
    }

    /// Push the cap = move the map (the full deflection is about a screen width per second), lift / press = zoom out / in.
    private func spaceMouse2D(x: Double, y: Double, z: Double, rz: Double, dt: Double) {
        guard x != 0 || y != 0 || z != 0 || rz != 0 else { return }
        rotTimer?.invalidate(); rotTimer = nil
        let px = 900.0 * dt                                      // map pixels per second at full deflection
        var v = view
        let wd = v.worldDelta(dx: x * px, dy: y * px)             // along the screen, also when the map is turned
        v.mx += wd.0
        v.my = min(max(v.my + wd.1, 0.0001), 0.9999)
        var r = v.rotation - rz * 1.4 * dt                       // twisting the cap turns the map
        if r > .pi { r -= 2 * .pi } else if r < -.pi { r += 2 * .pi }
        v.rotation = r
        v.worldSize = max(1024.0, min(134217728.0, v.worldSize * exp(z * 1.3 * dt)))
        view = v
        viewRevision += 1
    }

    func zoomStep(_ factor: Double) {
        if threeDOn { scene3D.zoom(1 / factor); return }
        view.worldSize = max(1024.0, min(134217728.0, view.worldSize * factor))
        viewRevision += 1
    }

    func fitAll() { fit(to: tracks); fitRequest += 1 }
    func fitForeground() { profileZoom = nil; if let f = foreground { fit(to: [f]) } }          // the whole track on the map and in the graph

    // MARK: open (double-click), profile

    /// Bring a GPX file into view: select it, zoom so the whole track is visible, show the elevation profile.
    func openTrack(_ id: String, fit doFit: Bool = true) {
        renameWork?.cancel()
        select(id, fit: doFit)
        guard foregroundPath == id else { return }
        if cache[id]?.isWaypointFile == true {
            if doFit { focusWaypoint(id) } else { showPoints = false; showProfile = false }      // opened from the map: the map stays where it is
            startWaypointEdit(id); return
        }
        photoStrip = nil                                   // the photos at the bottom give way to the graphs
        if openRouteInPlanner(id) { return }                // a planned route (route points): back in the route planning
        showProfile = true
        showPoints = true
        startEdit()                       // points panel + direct editing (move / add / delete points)
        updateProfile()
        if !doFit { return }
        if let f = cache[id] { fit(to: [f]) }
        else {
            let url = URL(fileURLWithPath: id)
            Task.detached {
                let f = GPXFile.load(url)
                await MainActor.run {
                    guard let f else { return }
                    self.cache[id] = f
                    if f.isWaypointFile { self.showPoints = false; self.showProfile = false; self.focusWaypoint(id) } else { self.fit(to: [f]) }
                }
            }
        }
    }

    /// Waypoint files have no track to edit or profile to show: just centre on the waypoint(s) at a readable zoom.
    func focusWaypoint(_ id: String) {
        guard let f = cache[id], f.isWaypointFile else { return }
        showPoints = false; showProfile = false
        fit(to: [f])
        view.worldSize = min(view.worldSize, 256.0 * 16384)     // not closer than zoom 14
        viewRevision += 1
    }

    /// First and last track point inside the map view: the graph below zooms to that stretch.
    func updateProfileWindow() {
        func set(_ w: (lo: Double, hi: Double)?, _ list: [(lo: Double, hi: Double)]) {
            let sameList = list.count == profileWindows.count && zip(list, profileWindows).allSatisfy { abs($0.lo - $1.lo) < 1 && abs($0.hi - $1.hi) < 1 }
            if !sameList { profileWindows = list }
            if let a = w, let b = profileWindow, abs(a.lo - b.lo) < 1, abs(a.hi - b.hi) < 1 { return }
            if w == nil, profileWindow == nil { return }
            profileWindow = w
        }
        guard let p = profile, showProfile, p.dist.count > 2, p.lat.count == p.dist.count, p.lon.count == p.dist.count else { set(nil, []); return }
        let bx = view.worldBoxOfView, (x0, y0, x1, y1) = (bx.x0, bx.y0, bx.x1, bx.y1)
        let (minX, maxX, minY, maxY) = (min(x0, x1), max(x0, x1), min(y0, y1), max(y0, y1))
        func inside(_ x: Double, _ y: Double) -> Bool { x >= minX && x <= maxX && y >= minY && y <= maxY }
        /// Does the segment cross the visible part of the map? (Liang–Barsky)
        func crosses(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> Bool {
            if max(ax, bx) < minX || min(ax, bx) > maxX || max(ay, by) < minY || min(ay, by) > maxY { return false }
            if inside(ax, ay) || inside(bx, by) { return true }
            var t0 = 0.0, t1 = 1.0
            let dx = bx - ax, dy = by - ay
            for (pp, qq) in [(-dx, ax - minX), (dx, maxX - ax), (-dy, ay - minY), (dy, maxY - ay)] {
                if pp == 0 { if qq < 0 { return false } }
                else {
                    let r = qq / pp
                    if pp < 0 { if r > t1 { return false }; t0 = max(t0, r) } else { if r < t0 { return false }; t1 = min(t1, r) }
                }
            }
            return t0 <= t1
        }
        var runs: [(lo: Double, hi: Double)] = []
        var open: Double?
        var allInside = true
        var px = Merc.x(lon: p.lon[0]), py = Merc.y(lat: p.lat[0])
        if !inside(px, py) { allInside = false }
        for i in 1..<p.dist.count {
            let x = Merc.x(lon: p.lon[i]), y = Merc.y(lat: p.lat[i])
            if !inside(x, y) { allInside = false }
            if crosses(px, py, x, y) {
                if open == nil { open = p.dist[i - 1] }
                if i == p.dist.count - 1 { runs.append((open!, p.dist[i])); open = nil }
            } else if let o = open { runs.append((o, p.dist[i - 1])); open = nil }
            px = x; py = y
        }
        // the whole track is in view (or none of it): no shading
        guard !allInside, let first = runs.first, let last = runs.last else { set(nil, []); return }
        let lo = first.lo, hi = last.hi
        if hi <= lo || (lo <= 1 && hi >= p.totalDistance - 1 && runs.count == 1) { set(nil, []) } else { set((lo, hi), runs) }
    }

    func updateProfileIfEditing() { if showProfile, edit != nil { updateProfile() } }

    var profileBeforePlan = false

    func updateProfile() {
        profileCursor = nil
        if let pl = plan { profileHighlight = nil; profile = pl.routeDocument()?.profile(); return }       // route planning: the planned route (a new route: the old range is of no use)
        if let e = edit { profile = e.document.profile(); return }
        guard let id = foregroundPath else { profile = nil; return }
        let url = URL(fileURLWithPath: id)
        Task.detached(priority: .userInitiated) {
            let p = GPXDocument.parse(url)?.profile()
            await MainActor.run { if self.foregroundPath == id, self.edit == nil { self.profile = p } }
        }
    }

    // MARK: editing

    func startEdit() {
        if let id = foregroundPath, cache[id]?.isWaypointFile == true { startWaypointEdit(id); return }
        guard edit == nil, let id = foregroundPath, let doc = GPXDocument.parse(URL(fileURLWithPath: id)) else { return }
        edit = EditSession(url: URL(fileURLWithPath: id), doc: doc)
        showPoints = true                // the waypoint list opens at the right
        if showProfile { updateProfile() }
    }

    /// Closes the waypoint editor (asks first if there are unsaved changes). The elevation profile stays.
    func exitEditor() {
        guard edit != nil else { return }
        if confirmLeaveEdit() { showPoints = false }
    }

    /// ESC peels off one layer at a time: editor, then elevation profile, then the route selection itself.
    func escape() {
        if photoViewIndex != nil { photoViewIndex = nil; return }
        if photoStrip != nil { photoStrip = nil; return }
        if measure != nil { measure = nil; return }
        if let pl = plan {                                 // route planning: closes at once when nothing is unsaved, else asks
            if pl.hasUnsavedWork {
                let a = NSAlert()
                a.messageText = L("Close the route planning?")
                a.informativeText = L("The planned route has not been saved yet.")
                a.addButton(withTitle: L("Close Without Saving")); a.addButton(withTitle: L("Cancel"))
                guard a.runModal() == .alertFirstButtonReturn else { return }
            }
            stopPlanning(); return
        }
        if wptEdit != nil { exitWaypointEdit(); return }
        if edit != nil { exitEditor(); return }
        if showProfile { showProfile = false; return }
        if !multiSelected.isEmpty {                       // several files marked in the list: ESC takes the marking away
            multiSelected = []
            foregroundPath = nil; selection = nil; profileHighlight = nil
            NotificationCenter.default.post(name: .fileDeselectAll, object: nil)
            return
        }
        if foregroundPath != nil || selection != nil {
            foregroundPath = nil          // route is drawn normally again
            selection = nil               // and no longer highlighted in the list
            profileHighlight = nil
        }
    }

    /// Quitting the program: false when the user wants to stay (to save first).
    static func confirmQuit() -> Bool {
        for m in allModels.allObjects {
            if m.edit?.dirty == true { if !m.confirmLeaveEdit() { return false } }
            if m.wptEdit?.dirty == true { if !m.confirmLeaveWaypointEdit() { return false } }
            if let pl = m.plan, pl.hasUnsavedWork {
                NSApp.activate(ignoringOtherApps: true)
                let a = NSAlert()
                let canSave = pl.result != nil
                a.messageText = L("Save the planned route?")
                a.informativeText = L("The planned route has not been saved yet.")
                if canSave { a.addButton(withTitle: L("Save …")) }
                a.addButton(withTitle: L("Quit Without Saving")); a.addButton(withTitle: L("Cancel"))
                let r = a.runModal()
                let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                let pick = r.rawValue - first                  // 0, 1, 2 in the order of the buttons
                if canSave && pick == 0 {
                    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
                    m.writePlannedRoute(SaveRouteDraft(profile: L(pl.profile.title), date: f.string(from: Date())))
                    if pl.hasUnsavedWork { return false }      // the save dialog was cancelled or failed: stay
                } else if pick == (canSave ? 1 : 0) {
                    continue                                    // quit without saving
                } else { return false }
            }
        }
        return true
    }

    /// Returns true if it is fine to leave the current edit session (saved, discarded, or nothing changed).
    func confirmLeaveEdit() -> Bool {
        guard let e = edit else { return true }
        if !e.dirty { edit = nil; if showProfile { updateProfile() }; return true }
        let a = NSAlert()
        a.messageText = L("Save changes to “%@”?", "\(e.url.lastPathComponent)")
        a.informativeText = L("The track has been edited and not saved yet.")
        a.addButton(withTitle: L("Save"))
        a.addButton(withTitle: L("Discard"))
        a.addButton(withTitle: L("Cancel"))
        switch a.runModal() {
        case .alertFirstButtonReturn: return saveEdit()
        case .alertSecondButtonReturn: discardEdit(); return true
        default: return false
        }
    }

    func discardEdit() {
        edit = nil
        if showProfile { updateProfile() }
    }

    /// Overwrites the original file (its original goes to the Trash first).
    @discardableResult
    func saveEdit() -> Bool {
        guard let e = edit else { return true }
        if e.url.pathExtension.lowercased() != "gpx" {
            // other formats are never overwritten: the edited track is saved as a new GPX file
            let n = NSAlert()
            n.messageText = L("“%@” is not a GPX file.", "\(e.url.lastPathComponent)")
            n.informativeText = L("The original stays unchanged; the edited track is saved as a new GPX file.")
            n.addButton(withTitle: L("Save as GPX …")); n.addButton(withTitle: L("Cancel"))
            guard n.runModal() == .alertFirstButtonReturn else { return false }
            saveEditAs()
            return edit == nil
        }
        let a = NSAlert()
        a.messageText = L("Overwrite “%@”?", "\(e.url.lastPathComponent)")
        a.informativeText = L("The file will be replaced with the edited track. The original goes to the Trash.")
        a.addButton(withTitle: L("Overwrite"))
        a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        guard trashCopyOfOriginal(e.url) else {
            let f = NSAlert(); f.messageText = L("The original could not be moved to the Trash – not saved."); f.runModal(); return false
        }
        return write(e, to: e.url)
    }

    func saveEditAs() {
        guard let e = edit else { return }
        let p = NSSavePanel()
        p.directoryURL = e.url.deletingLastPathComponent()
        p.nameFieldStringValue = e.url.deletingPathExtension().lastPathComponent + " (edited).gpx"
        p.allowedContentTypes = []
        p.prompt = L("Save")
        guard p.runModal() == .OK, let u = p.url else { return }
        _ = write(e, to: u)
    }

    /// Safety net: BEFORE a file is overwritten, a copy of the original (same name, same dates) is put into the macOS Trash,
    /// where it stays until you empty the Trash. The user is told. Returns false when that failed; the file must then not be changed.
    func trashCopyOfOriginal(_ url: URL) -> Bool {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("gpxorg-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            let copy = tmp.appendingPathComponent(url.lastPathComponent)
            try fm.copyItem(at: url, to: copy)                       // copyItem keeps the modification date
            try fm.trashItem(at: copy, resultingItemURL: nil)
        } catch { return false }
        noteOriginalTrashed(url.lastPathComponent)
        return true
    }

    /// Short message at the top of the map: "Original moved to the Trash …" (several files within a moment are summed up).
    private func noteOriginalTrashed(_ name: String) {
        trashedNames.append(name)
        trashNoticeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let n = self.trashedNames.count
            self.noticeText = n == 1 ? L("The original “%@” was moved to the Trash first.", "\(self.trashedNames[0])") : L("%@ originals were moved to the Trash first.", "\(n)")
            self.trashedNames = []
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.noticeText = nil }
        }
        trashNoticeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    private func write(_ e: EditSession, to url: URL) -> Bool {
        do {
            try e.document.xml().writeKeepingMetadata(to: url)
        } catch {
            let a = NSAlert(); a.messageText = L("Saving failed"); a.informativeText = error.localizedDescription; a.runModal()
            return false
        }
        cache.removeValue(forKey: url.path); failed.remove(url.path)
        edit = nil
        let keep = url.path
        reloadTree()
        foregroundPath = keep
        selection = keep
        if showProfile { updateProfile() }
        return true
    }
}

/// The five heart rate zones (share of the maximum heart rate, stored in the setting "maxHR").
enum HRZone {
    static var maxHR: Double { let v = UserDefaults.standard.integer(forKey: "maxHR"); return v > 0 ? Double(v) : 190 }
    /// 1 … 5; nil below 50 %.
    static func zone(_ hr: Double, max: Double) -> Int? {
        guard hr.isFinite, hr > 0 else { return nil }
        let r = hr / max
        return r >= 0.9 ? 5 : (r >= 0.8 ? 4 : (r >= 0.7 ? 3 : (r >= 0.6 ? 2 : (r >= 0.5 ? 1 : nil))))
    }
    static func cgColor(_ z: Int) -> CGColor { NSColor(color(z)).usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray: 0.5, alpha: 1) }
    static func color(_ z: Int) -> Color {
        switch z { case 0: return Color(white: 0.55); case 1: return Color(white: 0.78); case 2: return Color(red: 0.55, green: 0.78, blue: 0.98); case 3: return .green; case 4: return .orange; default: return .red }
    }
}

/// A curve of the lower graph.
enum ProfileChannel: String, CaseIterable, Identifiable {
    case elevation, speed, power, cadence, heartRate
    var id: String { rawValue }
    var title: String {
        switch self { case .elevation: return L("Elevation"); case .speed: return L("Speed"); case .heartRate: return L("Heart rate"); case .power: return L("Power"); case .cadence: return L("Cadence (rpm)") }
    }
    var unit: String { switch self { case .elevation: return "m"; case .speed: return "km/h"; case .heartRate: return "bpm"; case .power: return "W"; case .cadence: return "rpm" } }
    var color: Color {
        switch self {
        case .elevation: return .green
        case .speed: return .blue
        case .heartRate: return .red
        case .power: return .orange
        case .cadence: return .purple
        }
    }
    func available(_ p: Profile) -> Bool {
        switch self { case .elevation: return p.hasElevation; case .speed: return p.hasSpeed; case .heartRate: return p.hasHeartRate; case .power: return p.hasPower; case .cadence: return p.hasCadence }
    }
    func values(_ p: Profile) -> [Double] {
        switch self { case .elevation: return p.ele; case .speed: return p.speed; case .heartRate: return p.hr; case .power: return p.power; case .cadence: return p.cad }
    }
    /// Scale of the axis for this curve.
    /// With `window` (metres from the start) only that stretch counts, so a zoomed graph shows its details.
    func range(_ p: Profile, window: ClosedRange<Double>? = nil) -> (lo: Double, hi: Double) {
        var v = values(p)
        var minEle = p.minEle, maxEle = p.maxEle
        if let w = window, p.dist.count == v.count, v.count > 1 {
            let idx = p.dist.indices.filter { p.dist[$0] >= w.lowerBound && p.dist[$0] <= w.upperBound }
            if idx.count >= 2 {
                v = idx.map { v[$0] }
                if self == .elevation { minEle = v.min() ?? minEle; maxEle = v.max() ?? maxEle }
            }
        }
        let mx = v.max() ?? 1, mn = v.min() ?? 0
        switch self {
        case .elevation: return (floor(minEle / 10) * 10 - 10, ceil(maxEle / 10) * 10 + 10)
        case .speed:
            let step = mx > 60 ? 20.0 : (mx > 30 ? 10.0 : 5.0)
            return (0, max(step, ceil(max(mx, 5) / step) * step))
        case .heartRate: return (max(0, floor((mn - 5) / 10) * 10), max(floor((mn - 5) / 10) * 10 + 20, ceil((mx + 5) / 10) * 10))
        case .power: return (0, max(50, ceil(mx / 50) * 50))
        case .cadence: return (0, max(20, ceil(mx / 20) * 20))
        }
    }
    func stats(_ p: Profile) -> String {
        let v = values(p)
        guard !v.isEmpty else { return "" }
        switch self {
        case .elevation: return String(format: "↑ %.0f m   ↓ %.0f m   %.0f–%.0f m", p.ascent, p.descent, p.minEle, p.maxEle)
        case .speed: return String(format: L("Ø %.1f km/h   max %.0f km/h"), p.avgSpeed, p.maxSpeed)
        default:
            let active = v.filter { $0 > 0 }
            let avg = active.isEmpty ? 0 : active.reduce(0, +) / Double(active.count)
            return String(format: L("%@ Ø %.0f   max %.0f %@"), self == .heartRate ? "♥" : (self == .power ? "⚡" : "↻"), avg, v.max() ?? 0, unit)
        }
    }
}

