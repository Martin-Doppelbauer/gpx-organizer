import SwiftUI
import Charts
import UniformTypeIdentifiers
import BCCore

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            SidebarView(tree: model.tree, displayedFolder: model.displayedFolder, foreground: model.foregroundPath,
                        dropTarget: model.dropTarget, renamingID: model.renamingID, fileRevision: model.fileRevision,
                        sort: model.fileSort, files: model.fileRows, model: model)
                .equatable()
                .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())         // the map must not shine through the sidebar
                .navigationSplitViewColumnWidth(min: 240, ideal: 320, max: 560)
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Divider()                                  // a fine line between the sidebar and the map, like the one above the profile
                    ZStack(alignment: .bottomLeading) {
                        MapContainer()
                        if model.threeDOn { Scene3DContainer() }
                        InfoOverlay().padding(10)
                    }
                    .overlay(alignment: .topTrailing) { if model.threeDOn { Scene3DNavTool(c: model.scene3D).padding(.horizontal, 10).padding(.bottom, 10).padding(.top, 44) } }
                    .overlay(alignment: .topTrailing) { if !model.threeDOn { MapCompass2D().padding(.trailing, 10).padding(.top, 44) } }
                    .overlay(alignment: .top) { ToolHintOverlay() }
                    .overlay(alignment: .bottom) { NoticeOverlay() }
                    .overlay(alignment: .topTrailing) { PhotoStatusOverlay() }
                    .overlay(alignment: .bottomTrailing) {
                        VStack(alignment: .trailing, spacing: 6) {
                            VStack(spacing: 0) {
                                Button { model.zoomStep(2) } label: { Image(systemName: "plus").font(.system(size: 15, weight: .semibold)).frame(width: 30, height: 28).contentShape(Rectangle()) }
                                    .help("Zoom in (⌘+)")
                                Divider().frame(width: 30)
                                Button { model.zoomStep(0.5) } label: { Image(systemName: "minus").font(.system(size: 15, weight: .semibold)).frame(width: 30, height: 28).contentShape(Rectangle()) }
                                    .help("Zoom out (⌘−)")
                            }
                            .buttonStyle(.plain)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35), lineWidth: 0.5))
                            if let s = model.selectedTileSource, !(model.aerialOn && model.aerialOpacity >= 0.99) {
                                Text(s.attribution).font(.caption2).padding(4)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                            }
                            if model.threeDOn { Scene3DStatus(c: model.scene3D) }
                            if let im = model.activeImagery {
                                Text(L("Imagery: ") + im.attribution).font(.caption2).padding(4)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                            }
                        }
                        .padding(8)
                    }
                    if let pl = model.plan {
                        Divider()
                        PlanPanel(plan: pl).frame(width: 300)
                            .simultaneousGesture(TapGesture().onEnded { model.resumePlanning() })      // back to the planning after another file was picked
                            .onAppear { model.refreshLocalRegion() }
                            .onReceive(NotificationCenter.default.publisher(for: .routingChanged)) { _ in model.refreshLocalRegion() }
                    } else if let w = model.wptEdit {
                        Divider()
                        WaypointPanel(session: w).frame(width: 300)
                    } else if model.showPoints, let e = model.edit {
                        Divider()
                        PointsPanel(edit: e).frame(width: 300)
                    }
                }
                if let strip = model.photoStrip { Divider(); PhotoStripView(items: strip).frame(height: 190) }
                else if model.showProfile { Divider(); ProfileHost().frame(height: 280) }
            }
        }
        .modifier(MainToolbarModifier(model: model))
        .modifier(SolidToolbar())
        .onExitCommand { model.escape() }
        .modifier(KomootHook())
        .modifier(PhotoHook())
        .modifier(GarminHook())
        .modifier(ToolbarTweak())
        .background(WindowGrabber(model: model))
        .sheet(isPresented: $model.showPrefetch) { PrefetchSheet().environmentObject(model) }
        .sheet(isPresented: $model.iconPickerOpen) { IconPickerSheet().environmentObject(model) }
        .sheet(item: $model.markerDraft) { MarkerSheet(d: $0).environmentObject(model) }
        .sheet(item: $model.saveRouteDraft) { SaveRouteSheet(d: $0).environmentObject(model) }
        .sheet(item: $model.stagesDraft) { StagesSheet(d: $0).environmentObject(model) }
        .sheet(item: $model.elevationFix) { ElevationFixSheet(d: $0).environmentObject(model) }
        .onReceive(model.menuEvents(.fitAll)) { _ in model.fitAll() }
        .onReceive(model.menuEvents(.fitSelected)) { _ in model.fitForeground() }
        .onReceive(model.menuEvents(.reloadTree)) { _ in model.reloadTree() }
        .onReceive(NotificationCenter.default.publisher(for: .kindThresholdsChanged)) { _ in model.reclassify() }
        .onReceive(NotificationCenter.default.publisher(for: .kindColorsChanged)) { _ in model.viewRevision += 1 }
        .onReceive(model.menuEvents(.printMap)) { _ in model.printMap() }
        .onReceive(model.menuEvents(.zoomIn)) { _ in model.zoomStep(2) }
        .modifier(AerialHook(model: model))
        .modifier(VideoHook(model: model))
        .onReceive(model.menuEvents(.zoomOut)) { _ in model.zoomStep(0.5) }
        .onReceive(NotificationCenter.default.publisher(for: .markerSizeChanged)) { _ in model.viewRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .mapsFolderChanged)) { _ in model.mapsFolderChanged() }
        .onReceive(model.menuEvents(.editUndo)) { _ in model.edit?.undo(); model.updateProfileIfEditing() }
        .onReceive(model.menuEvents(.editRedo)) { _ in model.edit?.redo(); model.updateProfileIfEditing() }
    }
}

/// The Map menu item "Aerial Imagery On/Off" (kept apart so the big view body stays quick to compile).
struct AerialHook: ViewModifier {
    let model: AppModel
    func body(content: Content) -> some View {
        content.onReceive(model.menuEvents(.toggleAerial)) { _ in model.aerialOn.toggle() }
    }
}

final class FlagState: ObservableObject { @Published var on = false }

struct AerialPanel: View {
    @EnvironmentObject var model: AppModel
    private var percentText: String { let p = Int((model.aerialOpacity * 100).rounded()); return "\(p) %" }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Show aerial imagery", isOn: $model.aerialOn).toggleStyle(.switch).controlSize(.small)
            Picker("Source", selection: Binding(get: { model.aerialSource?.id ?? "" }, set: { model.aerialID = $0 })) {
                ForEach(model.imagerySources) { Text($0.name).tag($0.id) }
            }
            .disabled(model.imagerySources.isEmpty)
            HStack {
                Text("Opacity")
                Slider(value: $model.aerialOpacity, in: 0.1...1)
                Text(percentText).monospacedDigit().frame(width: 44, alignment: .trailing)
            }
            Text("At 100 % the images replace the map. Lower values show the map through the images, so roads and names stay visible.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let s = model.aerialSource { Text(s.attribution).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Text("The list of sources is in Settings → Aerial.").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 320)
    }
}

// MARK: toolbar: four groups like the Finder (map view, track, editing, route)

/// True for the toolbar items of macOS 26, which are drawn by the system: it puts the text under the bubble, like the Finder.
private struct ToolNativeKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues { var toolNative: Bool { get { self[ToolNativeKey.self] } set { self[ToolNativeKey.self] = newValue } } }

/// True for the icons inside a toolbar group of macOS 26: the group is ONE toolbar item (one bubble), so the program draws the icons and,
/// following the toolbar's display mode (icons, icons and text, text), the texts itself.
private struct ToolGroupedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues { var toolGrouped: Bool { get { self[ToolGroupedKey.self] } set { self[ToolGroupedKey.self] = newValue } } }

/// The look of a menu in the toolbar: our own flat style, or the system's on macOS 26.
struct ToolMenuLook: ViewModifier {
    @Environment(\.toolNative) private var native
    func body(content: Content) -> some View {
        if native { content.menuIndicator(.hidden) }
        else { content.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize() }
    }
}

/// One toolbar icon: flat, with a soft highlight while it is switched on.
/// Icon of a toolbar button, with a small text below it when "Show Toolbar Labels" is on.
struct ToolIcon: View {
    @Environment(\.toolNative) private var native
    @Environment(\.toolGrouped) private var grouped
    @AppStorage("toolbarDisplayMode") private var displayMode = 1          // as the system toolbar: 1 icons and text, 2 icons, 3 text
    let systemImage: String
    var label: String? = nil
    @AppStorage("toolbarLabels") private var labels = false
    private static let names: [String: String] = [
        "arrow.up.left.and.arrow.down.right": L("All"), "scope": L("Track"), "ruler": L("Measure"), "chart.xyaxis.line": L("Profile"),
        "arrow.triangle.turn.up.right.diamond": L("Route"), "magnifyingglass": L("Search"), "photo": L("Aerial"), "photo.fill": L("Aerial"), "view.3d": L("3D"), "pencil.and.scribble": L("Edit"),
        "arrow.uturn.backward": L("tb Undo"), "arrow.uturn.forward": L("tb Redo"), "plus.circle": L("tb Add"), "minus.circle": L("tb Delete"),
        "arrow.left.arrow.right": L("tb Reverse"), "square.and.arrow.down": L("tb Save"), "square.and.arrow.down.on.square": L("tb Save As"),
        "checkmark.circle": L("tb Done"), "photo.stack": L("Photos"), "photo.stack.fill": L("Photos"), "square.and.arrow.up": L("Export"),
        "plus.rectangle.on.folder": L("Maps"), "cable.connector": L("Garmin"), "mountain.2": L("Komoot"), "scissors": L("tb Tools"), "paintpalette": L("Color")]
    var body: some View {
        let text = label ?? Self.names[systemImage] ?? ""
        if grouped {
            // the icon sits in the bubble of its group; its text stands below the bubble (like the Finder)
            Group {
                if displayMode == 3, !text.isEmpty { Text(text).font(.system(size: 11)).lineLimit(1).fixedSize() }
                else { Image(systemName: systemImage).imageScale(.large) }
            }
            .frame(minWidth: displayMode == 3 ? 52 : (displayMode == 1 ? 48 : 40), minHeight: 36)
            .overlay(alignment: .bottom) {
                if displayMode == 1, !text.isEmpty {
                    Text(text).font(.system(size: 10)).lineLimit(1).fixedSize().foregroundStyle(.primary).offset(y: 16.5)
                }
            }
        } else if native {
            // a plain label: the system shows the icon, and the text under the bubble when the toolbar is set to show text
            Label(text.isEmpty ? systemImage : text, systemImage: systemImage)
        } else {
        VStack(spacing: 1) {
            Image(systemName: systemImage).imageScale(.large).frame(height: 24)
            if labels, !text.isEmpty { Text(text).font(.system(size: 9)).lineLimit(1).fixedSize() }
        }
        .frame(minWidth: 30, minHeight: labels ? 36 : 26)
        .padding(.horizontal, labels ? 10 : 0)
        }
    }
}

struct ToolButton: View {
    let systemImage: String
    let help: String
    var on = false
    var action: () -> Void
    init(_ systemImage: String, _ help: String, on: Bool = false, action: @escaping () -> Void) {
        self.systemImage = systemImage; self.help = help; self.on = on; self.action = action
    }
    @Environment(\.toolNative) private var native
    var body: some View {
        Group {
            if native {
                Button(action: action) { ToolIcon(systemImage: systemImage) }
                    .foregroundStyle(on ? Color.accentColor : Color.primary)
            } else {
                Button(action: action) {
                    ToolIcon(systemImage: systemImage)
                        .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color.accentColor.opacity(0.28) : Color.clear).padding(.horizontal, 4).padding(.vertical, 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .onHover { inside in
            if inside { ToolHint.shared.text = help }
            else if ToolHint.shared.text == help { ToolHint.shared.text = nil }
        }
        .onDisappear { if ToolHint.shared.text == help { ToolHint.shared.text = nil } }
    }
}

/// Instant tooltip for the toolbar: the system tooltips are slow and sometimes show stale text there.
final class ToolHint: ObservableObject {
    static let shared = ToolHint()
    @Published var text: String?
}

struct ToolHintOverlay: View {
    @ObservedObject var hint = ToolHint.shared
    var body: some View {
        if let t = hint.text {
            Text(t).font(.callout).padding(.horizontal, 10).padding(.vertical, 5)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
                .padding(.top, 8).allowsHitTesting(false)
        }
    }
}

/// A rounded group of tools on a soft glass background (macOS 26) or a material background (older macOS).
struct ToolGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        let inner = HStack(spacing: 2) { content }.padding(.horizontal, 8).padding(.vertical, 3)
        if #available(macOS 26.0, *) {
            inner.glassEffect(.regular, in: Capsule())
        } else {
            inner.background(.regularMaterial, in: Capsule()).overlay(Capsule().stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
        }
    }
}

/// The toolbar icons for macOS before 26: one centred item with bubbles (the system toolbar of macOS 26 gets separate items, see MainToolbar).
struct ToolbarGroups: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 16) {
            ToolGroup { GarminKomootButtons() }
            ToolGroup { MapGroupButtons() }
            ToolGroup { TrackGroupButtons() }
            ToolGroup { EditControls() }
            ToolGroup { SearchButton() }
            ToolGroup { RouteButton() }
        }
        .fixedSize()
    }
}

struct GarminButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ToolButton("cable.connector", L("Garmin device: import activities from it, send tracks and routes to it")) {
            model.garminSendMode = false; model.showGarminImport = true
        }
    }
}

struct KomootButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ToolButton("mountain.2", L("Komoot: download your tours, upload the selected track")) {
            model.komootExportMode = false; model.showKomootImport = true
        }
    }
}

struct FitAllButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View { ToolButton("arrow.up.left.and.arrow.down.right", L("Zoom to all displayed tracks (⌘0)")) { model.fitAll() } }
}

struct FitSelectedButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View { ToolButton("scope", L("Zoom to the selected track (⌘9)")) { model.fitForeground() }.disabled(model.foreground == nil) }
}

struct MeasureButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ToolButton("ruler", L("Measure distances: click points on the map (Esc ends, right-click removes the last point)"), on: model.measure != nil) { model.toggleMeasure() }
    }
}

struct ProfileButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ToolButton("chart.xyaxis.line", L("Elevation profile of the selected track (double-click a track)"), on: model.showProfile) { model.showProfile.toggle() }
    }
}

struct ExportMenuButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Menu {
            ForEach(ExportFormat.allCases, id: \.self) { f in Button(f.title + " …") { model.exportTrack(f) } }
        } label: { ToolIcon(systemImage: "square.and.arrow.up") }
            .modifier(ToolMenuLook())
            .disabled(model.foreground == nil && model.edit == nil)
            .onHover { ToolHint.shared.text = $0 ? L("Export the selected track (GPX, KML, CSV)") : nil }
    }
}

struct GarminKomootButtons: View {
    var body: some View { GarminButton(); KomootButton() }
}

struct MapGroupButtons: View {
    var body: some View {
        MapChoicePicker()
        AerialButton()
        ThreeDButton()
        PhotoButton()
        MapsMenuButton()
    }
}

struct TrackGroupButtons: View {
    var body: some View {
        FitAllButton(); FitSelectedButton(); MeasureButton(); TrackColorMenu(); ProfileButton(); ExportMenuButton()
    }
}

struct RouteButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ToolButton("arrow.triangle.turn.up.right.diamond", L("Plan a route: hiking, jogging, mountain bike, touring bike, road bike, motorcycle, car (or right-click the map: Start Route Here)"),
                   on: model.plan != nil) { model.plan != nil ? model.stopPlanning() : model.startPlanning() }
    }
}

/// The toolbar: separate items on macOS 26 (the system fits as many as the window is wide, lists the rest behind the »-button and
/// draws a bubble per group, as in the Finder); one centred item with bubbles before.
struct MainToolbarModifier: ViewModifier {
    let model: AppModel
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) { content.toolbar { MainToolbar26(model: model) } }
        else { content.toolbar { MainToolbar(model: model) } }
    }
}

struct MainToolbar: ToolbarContent {
    let model: AppModel
    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) { ToolbarGroups().environmentObject(model) }
    }
}

/// An invisible item without background between two groups: the system draws one bubble per run of neighbouring items,
/// so this makes the groups separate bubbles (ToolbarSpacer is not honoured for that here).
@available(macOS 26.0, *)
struct ToolbarGap: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem { Color.clear.frame(width: 1, height: 20).accessibilityHidden(true) }.sharedBackgroundVisibility(.hidden)
    }
}

/// A toolbar group: one glass bubble around its buttons, the texts of the buttons below it (as the display mode of the toolbar says).
/// It is a ControlGroup, so that in the »-menu of a narrow window all its buttons are listed, not only the first.
@available(macOS 26.0, *)
struct ToolGroupBar<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ControlGroup { content }
            .controlGroupStyle(ToolGroupStyle())
    }
}

@available(macOS 26.0, *)
struct ToolGroupStyle: ControlGroupStyle {
    @AppStorage("toolbarDisplayMode") private var displayMode = 1
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 0) { configuration.content }
            .padding(.horizontal, 4)
            .glassEffect(.regular, in: Capsule())
            .padding(.bottom, displayMode == 1 ? 20 : 0)          // room for the texts under the bubble
            .padding(.top, displayMode == 1 ? 20 : 0)             // a little room to the top of the window, in line with the map bubble
            .environment(\.toolGrouped, true)
    }
}

@available(macOS 26.0, *)
struct MainToolbar26: ToolbarContent {
    let model: AppModel
    var body: some ToolbarContent {
        ToolbarItem {
            ToolGroupBar {
                GarminButton()
                KomootButton()
            }
            .environmentObject(model)
        }.sharedBackgroundVisibility(.hidden)
        ToolbarGap()
        ToolbarItem { MapChoicePicker().environmentObject(model).environment(\.toolNative, true) }
        ToolbarGap()
        ToolbarItem {
            ToolGroupBar {
                AerialButton()
                ThreeDButton()
                PhotoButton()
                MapsMenuButton()
            }
            .environmentObject(model)
        }.sharedBackgroundVisibility(.hidden)
        ToolbarGap()
        ToolbarItem {
            ToolGroupBar {
                FitAllButton()
                FitSelectedButton()
                TrackColorMenu()
                ProfileButton()
                EditControls()
                ExportMenuButton()
            }
            .environmentObject(model)
        }.sharedBackgroundVisibility(.hidden)
        ToolbarGap()
        ToolbarItem {
            ToolGroupBar {
                MeasureButton()
            }
            .environmentObject(model)
        }.sharedBackgroundVisibility(.hidden)
        ToolbarGap()
        ToolbarItem {
            ToolGroupBar {
                SearchButton()
                RouteButton()
            }
            .environmentObject(model)
        }.sharedBackgroundVisibility(.hidden)
        ToolbarGap()                                 // some room to the edge of the window
    }
}

/// Toolbar button for the aerial imagery panel.
struct AerialButton: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var open = FlagState()
    var body: some View {
        ToolButton(model.aerialOn ? "photo.fill" : "photo", L("Aerial imagery (click: on/off, right-click or ⌥-click: options; ⇧⌘I)"), on: model.aerialOn) {
            if NSEvent.modifierFlags.contains(.option) { open.on.toggle() } else { model.aerialOn.toggle() }
        }
        .overlay(RightClickCatcher { open.on = true })
        .popover(isPresented: $open.on) { AerialPanel().environmentObject(model) }
        .onReceive(model.menuEvents(.aerialOptions)) { _ in open.on = true }          // Map menu
    }
}

struct MapChoicePicker: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Picker("Map", selection: Binding(get: { model.selectedMapID ?? "" }, set: { model.selectMap($0) })) {
            Section("Online") {
                ForEach(model.onlineSources) { s in Text(L("%@ (online)  ·  routing", "\(s.name)")).tag(s.id) }
            }
            Section("Garmin Maps (offline)") {
                ForEach(model.maps) { m in
                    Text(m.isSupported ? m.name + (model.routableMaps[m.id] == true ? L("  ·  routing") : "") : L("%@ – not supported", "\(m.name)")).tag(m.id).disabled(!m.isSupported)
                }
            }
        }
        .pickerStyle(.menu)
        .frame(minWidth: 260)
        .onHover { ToolHint.shared.text = $0 ? L("Switch map") : nil }
    }
}

extension AppModel {
    /// Asks, then deletes the stored online tiles (menu of the maps button, also in the »-menu of the toolbar).
    func confirmDeleteOnlineTiles() {
        let a = NSAlert()
        a.messageText = L("Delete stored online tiles?")
        a.informativeText = L("Only the cached map images in “Online Maps” are deleted. They are downloaded again when needed.")
        a.addButton(withTitle: L("Delete")); a.addButton(withTitle: L("Cancel"))
        if a.runModal() == .alertFirstButtonReturn { TileCache.shared.clearAll() }
    }
}

struct MapsMenuButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Menu {
            Button("Add Map …") { model.chooseMapFiles() }
            Button("Download Area for Offline Use …") { model.showPrefetch = true }
            Button("Routing Rules of This Map …") { model.showRoutingRules() }
            Toggle("Sharper online tiles (more data)", isOn: $model.sharpTiles)
            Button("Show Online Tile Folder in Finder") { NSWorkspace.shared.activateFileViewerSelecting([TileCache.shared.root]) }
            Button("Delete Online Tiles …") { model.confirmDeleteOnlineTiles() }
            if !model.extraMapPaths.isEmpty {
                Divider()
                ForEach(model.extraMapPaths, id: \.self) { p in
                    Button(L("Remove: %@", "\(URL(fileURLWithPath: p).lastPathComponent)")) { model.removeExtraMap(p) }
                }
            }
        } label: { ToolIcon(systemImage: "plus.rectangle.on.folder") }
        .modifier(ToolMenuLook())
        .onHover { ToolHint.shared.text = $0 ? L("Maps: add Garmin maps, download an area for offline use, tile cache") : nil }
    }
}

struct InfoOverlay: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let pl = model.plan {
                Text(L("Route planning: %@", "\(L(pl.profile.title))")).font(.headline)
                Text("Click to set points · drag a point or the route to reshape").font(.caption)
            } else if let e = model.edit {
                Text(L("Editing: %@", "\(e.url.deletingPathExtension().lastPathComponent)")).font(.headline).lineLimit(2)
                Text(L("Drag a point · click the line or map to insert points · ⌫ deletes · %@ points", "\(e.pointCount)")).font(.caption)
            } else if let f = model.foreground {
                Text(f.url.deletingPathExtension().lastPathComponent).font(.headline).lineLimit(2)
                Text(String(format: "%.1f km  ·  ↑ %.0f m", f.distance / 1000, f.ascent)).font(.caption).monospacedDigit()
            } else {
                Text(L("%@ tracks visible", "\(model.tracks.count)")).font(.caption)
            }
            if let m = model.selectedMap, m.isSupported == false { Text(m.unsupportedReason ?? "").font(.caption2).foregroundStyle(.red) }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}


/// The "Edit" button, and while a track is edited its tools.
struct EditControls: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let e = model.edit { EditActiveControls(edit: e) }
        else {
            ToolButton("pencil.and.scribble", L("Edit the selected track: move, insert, delete points")) { model.startEdit() }
                .disabled(model.foreground == nil)
        }
    }
}

struct EditActiveControls: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var edit: EditSession
    var body: some View {
        Group {
            ToolButton("arrow.uturn.backward", L("Undo (⌘Z)")) { edit.undo(); model.updateProfileIfEditing() }.disabled(!edit.canUndo)
            ToolButton("arrow.uturn.forward", L("Redo (⇧⌘Z)")) { edit.redo(); model.updateProfileIfEditing() }.disabled(!edit.canRedo)
            Divider().frame(height: 18)
            ToolButton("plus.circle", L("Clicking the map inserts a point after the selected one (or at the end)"), on: edit.addMode) { edit.addMode.toggle() }
            ToolButton("minus.circle", L("Delete selected points (⌫)")) { edit.deleteSelected(); model.updateProfileIfEditing() }.disabled(edit.selection.isEmpty)
            ToolButton("arrow.left.arrow.right", L("Reverse direction")) { edit.reverse(); model.updateProfileIfEditing() }
            TrackToolsMenu(edit: edit)
            Divider().frame(height: 18)
            ToolButton("square.and.arrow.down", L("Save: overwrite the original (the original goes to the Trash first)")) { model.saveEdit() }.disabled(!edit.dirty)
            ToolButton("square.and.arrow.down.on.square", L("Save as a new file")) { model.saveEditAs() }
            ToolButton("checkmark.circle", L("Finish editing")) { _ = model.confirmLeaveEdit() }
        }
    }
}

final class ProfileDragState: ObservableObject {
    @Published var range: (Double, Double)?
    var dragging = false
    var shiftAtStart = false
    private var monitor: Any?
    func installMonitor(_ handler: @escaping (NSEvent) -> NSEvent?) {
        removeMonitor()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { handler($0) }
    }
    func removeMonitor() { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    var plotRect = CGRect.zero                                 // plot area in window coordinates (top left origin)
    // moving the yellow range: it keeps its length and slides along the track; the map follows when it would leave the visible part
    var moving = false
    var moveStart = 0.0                                        // where in the graph (metres) the range was grabbed
    /// The mouse pointer over the yellow range: an open hand, a closed one while it is moved (0 = normal, 1 = open, 2 = closed).
    private var hand = 0
    func setHand(_ h: Int) {
        guard h != hand else { return }
        if hand != 0 { NSCursor.pop() }
        hand = h
        if h == 1 { NSCursor.openHand.push() } else if h == 2 { NSCursor.closedHand.push() }
    }
    var moveBase: (lo: Double, hi: Double) = (0, 0)             // the range when it was grabbed
    var lastTick = 0.0
    var edgeTimer: Timer?                                      // scrolls the zoomed graph while the range is held at its edge
    func stopEdge() { edgeTimer?.invalidate(); edgeTimer = nil }
}

struct ProfileHost: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let e = model.edit { EditProfileView(edit: e) } else { ProfileView(selected: []) }
    }
}

struct EditProfileView: View {
    @ObservedObject var edit: EditSession
    var body: some View { ProfileView(selected: edit.selectedRows) }
}

final class ZoneRunCache: ObservableObject { var key = ""; var runs: [(Int, Double, Double, Int)] = [] }

struct ProfileView: View {
    @EnvironmentObject var model: AppModel
    let selected: [EditSession.Row]
    @StateObject private var drag = ProfileDragState()
    @AppStorage("maxHR") private var maxHR = 190          // (read by HRZone; here so that the graph is redrawn when it changes)

    /// The curves that are selected and exist in this file; if none of the selected ones exist, the first one that does.
    private func shown(_ p: Profile) -> [ProfileChannel] {
        let s = ProfileChannel.allCases.filter { model.profileChannels.contains($0) && $0.available(p) }
        if !s.isEmpty { return s }
        return ProfileChannel.allCases.first(where: { $0.available(p) }).map { [$0] } ?? []
    }

    private func hasAnyData(_ p: Profile) -> Bool { ProfileChannel.allCases.contains { $0.available(p) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(model.foreground?.url.deletingPathExtension().lastPathComponent ?? L("Elevation Profile")).font(.headline).lineLimit(1)
                Spacer()
                if let p = model.profile, p.totalDistance > 0 {
                    Text(String(format: "%.1f km", p.totalDistance / 1000))
                    if p.movingSeconds >= 60 {                           // the whole riding time of the track (pauses are not counted)
                        Text(String(format: "%d:%02d h", Int(p.movingSeconds) / 3600, Int(p.movingSeconds) % 3600 / 60)).help(L("Riding time (without pauses)"))
                    }
                    shown(p).enumerated().reduce(Text("")) { acc, e in
                        acc + Text((e.offset > 0 ? "   " : "") + e.element.stats(p)).foregroundColor(e.element == .elevation ? Color.primary : e.element.color)
                    }
                    .minimumScaleFactor(0.55)
                }
                Button { model.showProfile = false } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 20)).frame(width: 28, height: 26).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help(L("Close the elevation profile"))
            }
            .font(.system(size: 13)).monospacedDigit().lineLimit(1)             // the figures as big as the title of the track
            if let p = model.profile, hasAnyData(p) { chart(p).padding(.top, 10) }       // the curves a little lower, away from the title
            else if model.profile != nil {
                Text("No elevation, speed, heart rate, power or cadence data in this file.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(model.plan != nil ? L("The elevation profile appears when a route is calculated.") : L("Select a track (double-click) to see its elevation profile.")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text("Click: select point · Drag: mark a range, drag the yellow range to move it · Scroll or pinch: zoom the graph, sideways: move it")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if let p = model.profile, hasAnyData(p) {
                    HStack(spacing: 8) {
                        Button { zoomGraph(p, factor: 1 / 1.6, at: 0.5) } label: { Image(systemName: "minus.magnifyingglass").font(.system(size: 18)).frame(width: 30, height: 24) }.help("Zoom out the graph")
                        Button { zoomGraph(p, factor: 1.6, at: 0.5) } label: { Image(systemName: "plus.magnifyingglass").font(.system(size: 18)).frame(width: 30, height: 24) }.help("Zoom in the graph (or scroll / pinch over it)")
                        if !showsWholeTrack(p) {
                            Button("Reset Zoom") { model.profileZoom = (0, p.totalDistance) }.help("Show the whole track in the graph")
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.regular)
                    ProfileContentButton(profile: p)
                }
            }
        }
        .padding(8)
        .background(.background)
        .onAppear { drag.installMonitor { handleGraphEvent($0) } }
        .onDisappear { drag.removeMonitor() }
    }

    private func norm(_ c: ProfileChannel, _ v: Double, _ r: (lo: Double, hi: Double)) -> Double { (v - r.lo) / max(1e-9, r.hi - r.lo) }

    /// Readout of all shown curves at one sample.
    private func readout(_ p: Profile, _ chans: [ProfileChannel], _ i: Int) -> String {
        var s = String(format: "%.2f km", p.dist[i] / 1000)
        for c in chans {
            let v = c.values(p)[i]
            s += c == .elevation ? String(format: " · %.0f m", v) : (c == .speed ? String(format: " · %.1f km/h", v) : String(format: " · %.0f %@", v, c.unit))
        }
        return s
    }

    @StateObject private var runCache = ZoneRunCache()

    /// Stretches of equal heart rate zone: (index, from m, to m, zone); below zone 1 nothing is drawn. The heart rate is smoothed a little
    /// (fewer stretches) and the result is kept, because the graph is redrawn at every move of the pointer.
    private func zoneRuns(_ p: Profile) -> [(Int, Double, Double, Int)] {
        let key = "\(model.foregroundPath ?? "")|\(p.dist.count)|\(p.hr.count)|\(p.hr.last ?? 0)|\(p.hr.first ?? 0)|\(maxHR)"
        if runCache.key == key { return runCache.runs }
        let n = p.dist.count, mx = Double(maxHR)
        var zs = [Int?](repeating: nil, count: n)
        for i in 0..<n {
            let lo = max(0, i - 3), hi = min(n - 1, i + 3)
            var sum = 0.0, c = 0.0
            for j in lo...hi where p.hr[j] > 0 { sum += p.hr[j]; c += 1 }
            zs[i] = c > 0 ? HRZone.zone(sum / c, max: mx) : nil
        }
        var out: [(Int, Double, Double, Int)] = []
        var i = 0
        while i < n - 1 {
            let z = zs[i]
            var j = i + 1
            while j < n - 1, zs[j] == z { j += 1 }
            if let z { out.append((out.count, p.dist[i], p.dist[j], z)) }
            i = j
        }
        runCache.key = key; runCache.runs = out
        return out
    }

    private static func kmLabel(_ x: Double) -> String {
        let r = (x * 10).rounded() / 10
        return (r == r.rounded() ? String(format: "%.0f", r) : String(format: "%.1f", r)) + " km"
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    /// The tooltip at a position of the graph: the distance, then one line for every curve that is shown (name and value in its color).
    @ViewBuilder
    private func readoutView(_ p: Profile, _ chans: [ProfileChannel], _ i: Int, heading: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if let h = heading { Text(h).fontWeight(.semibold) }
            Text(String(format: "%.2f km", p.dist[i] / 1000)).fontWeight(.semibold)
            if i < p.time.count, p.time[i].isFinite {              // the clock time of the point (local time), when the track has time stamps
                Text(Self.clock.string(from: Date(timeIntervalSince1970: p.time[i])))
            }
            ForEach(chans) { c in
                let v = c.values(p)[i]
                let name = c.title.replacingOccurrences(of: " (rpm)", with: "")
                let value = c == .elevation ? String(format: "%.0f m", v) : (c == .speed ? String(format: "%.1f km/h", v) : String(format: "%.0f %@", v, c.unit))
                Text("\(name): \(value)").foregroundStyle(c.color)
            }
            if model.hrZones, p.hasHeartRate, i < p.hr.count, let z = HRZone.zone(p.hr[i], max: Double(maxHR)) {
                Text(L("Heart rate zone %d", z) + " – " + L("hr.zone.\(z)")).foregroundStyle(HRZone.color(z) == .green ? Color.green : HRZone.color(z))
            }
        }
        .font(.callout).padding(5).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
        .fixedSize()                    // its natural size (the line it is attached to has no width)
    }

    private func nearest(_ p: Profile, _ d: Double) -> Int {
        guard let i = p.dist.firstIndex(where: { $0 >= d }) else { return max(0, p.dist.count - 1) }
        if i == 0 { return 0 }
        return abs(p.dist[i] - d) < abs(p.dist[i - 1] - d) ? i : i - 1
    }

    @ViewBuilder
    private func chart(_ p: Profile) -> some View {
        let chans = shown(p)
        let zoomWin: ClosedRange<Double>? = model.profileZoom.map { $0.lo...$0.hi }
        let ranges = Dictionary(uniqueKeysWithValues: chans.map { ($0, $0.range(p, window: zoomWin)) })
        let showEle = chans.contains(.elevation)
        let primary = chans.first
        let leftCh = chans.first(where: { $0 != .elevation })
        let pts = Array(p.dist.enumerated())
        let ticks: [Double] = [0, 0.25, 0.5, 0.75, 1]
        // optional coloring of one line by speed, gradient, heart rate … (same colors as on the map)
        let ct: ColorTrack? = model.colorTrack.flatMap { $0.path == model.foregroundPath && $0.bin.count == p.dist.count - 1 ? $0 : nil }
        let colorTarget: ProfileChannel? = ct == nil ? nil : (showEle ? .elevation : (ct!.mode.channel.flatMap { chans.contains($0) ? $0 : nil } ?? primary))
        let cstep = max(1, p.dist.count / 700)
        let zonesOn = model.hrZones && p.hasHeartRate
        let barTop = 1.0, yTop = zonesOn ? 1.09 : 1.0         // the curves end at 1; the heart rate zone bar lies above them
        Chart {
            if let pr = primary, let r = ranges[pr] {
                let v = pr.values(p)
                ForEach(pts, id: \.offset) { i, d in
                    AreaMark(x: .value("km", d / 1000), yStart: .value("min", 0.0), yEnd: .value(pr.unit, norm(pr, v[i], r)))
                        .foregroundStyle(.linearGradient(colors: [pr.color.opacity(0.4), pr.color.opacity(0.04)], startPoint: .top, endPoint: .bottom))
                }
            }
            ForEach(chans) { c in
                let v = c.values(p), r = ranges[c]!
                if let ct, colorTarget == c {
                    ForEach(Array(stride(from: 0, to: p.dist.count - 1, by: cstep)), id: \.self) { i in
                        let j = min(i + cstep, p.dist.count - 1)
                        LineMark(x: .value("km", p.dist[i] / 1000), y: .value(c.unit, norm(c, v[i], r)), series: .value("s", "\(c.rawValue)c\(i)"))
                            .foregroundStyle(ct.color(Int(ct.bin[i]))).lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round))
                        LineMark(x: .value("km", p.dist[j] / 1000), y: .value(c.unit, norm(c, v[j], r)), series: .value("s", "\(c.rawValue)c\(i)"))
                            .foregroundStyle(ct.color(Int(ct.bin[i]))).lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round))
                    }
                } else {
                    ForEach(pts, id: \.offset) { i, d in
                        LineMark(x: .value("km", d / 1000), y: .value(c.unit, norm(c, v[i], r)), series: .value("s", c.rawValue)).foregroundStyle(c.color)
                    }
                }
            }
            // heart rate zones: one continuous bar over the graph, in the colour of the zone of the heart rate at each place
            if model.hrZones, p.hasHeartRate, p.hr.count == p.dist.count, p.dist.count > 1 {
                ForEach(zoneRuns(p), id: \.0) { _, a, b, z in
                    RectangleMark(xStart: .value("a", a / 1000), xEnd: .value("b", b / 1000), yStart: .value("lo", 1.0), yEnd: .value("hi", yTop))
                        .foregroundStyle(HRZone.color(z))
                }
            }
            // the chosen range: the same stretch is yellow on the map. While a new one is dragged it is shown, otherwise the last chosen one
            // stays until a click in the graph (or another track) removes it, whatever is zoomed or moved in the graph or on the map.
            if let r = drag.range ?? model.profileHighlight {
                RectangleMark(xStart: .value("a", min(r.0, r.1) / 1000), xEnd: .value("b", max(r.0, r.1) / 1000),
                              yStart: .value("lo", 0.0), yEnd: .value("hi", barTop))
                    .foregroundStyle(.yellow.opacity(0.35))
            }
            // the parts of the track the map shows (can be several); only the map decides, not the graph's own zoom or position.
            ForEach(Array(model.profileWindows.enumerated()), id: \.offset) { _, w in
                RectangleMark(xStart: .value("a", w.lo / 1000), xEnd: .value("b", w.hi / 1000),
                              yStart: .value("lo", 0.0), yEnd: .value("hi", barTop))
                    .foregroundStyle(Color.accentColor.opacity(0.10))
            }
            if selected.count >= 2, let f = selected.first, let l = selected.last {
                RectangleMark(xStart: .value("a", f.dist / 1000), xEnd: .value("b", l.dist / 1000),
                              yStart: .value("lo", 0.0), yEnd: .value("hi", barTop))
                    .foregroundStyle(.yellow.opacity(0.35))             // like the stretch on the map
            }
            // (the selected points are marked red on the map only; in the graph the stretch is yellow and one point has its line)
            if selected.count == 1, let r = selected.first {
                RuleMark(x: .value("km", r.dist / 1000), yStart: .value("lo", 0.0), yEnd: .value("hi", barTop)).foregroundStyle(.red.opacity(0.6))
                    .annotation(position: .overlay, alignment: r.dist / 1000 > (domain(p).lowerBound + domain(p).upperBound) / 2 ? .topTrailing : .topLeading,
                                overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        readoutView(p, chans, nearest(p, r.dist), heading: L("Point %@", "\(r.n)"))
                    }
            }
            if let c = model.profileCursor, c < p.dist.count {
                RuleMark(x: .value("km", p.dist[c] / 1000), yStart: .value("lo", 0.0), yEnd: .value("hi", barTop)).foregroundStyle(.orange.opacity(0.7))
                    // inside the plot (the strip above it is too low for one line per curve); to the right of the line, in the right half to its left
                    .annotation(position: .overlay, alignment: p.dist[c] / 1000 > (domain(p).lowerBound + domain(p).upperBound) / 2 ? .topTrailing : .topLeading,
                                overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        // a fixed tooltip (clicked point) is the only one: the pointer's one is not shown beside it
                        if selected.count != 1 { readoutView(p, chans, c) }
                    }
            }
        }
        .chartYScale(domain: 0...yTop)
        .chartXScale(domain: domain(p))
        .chartPlotStyle { $0.clipped() }
        .chartYAxis {
            // elevation: scale and unit on the right; the first other curve: scale and unit on the left (the further curves are drawn to fit)
            if showEle, let r = ranges[.elevation] {
                AxisMarks(position: .trailing, values: ticks) { v in
                    AxisGridLine()
                    AxisValueLabel { if let y = v.as(Double.self) { Text(String(format: "%.0f", r.lo + y * (r.hi - r.lo))).foregroundStyle(ProfileChannel.elevation.color) } }
                }
            }
            if let l = leftCh, let r = ranges[l] {
                AxisMarks(position: .leading, values: ticks) { v in
                    AxisGridLine().foregroundStyle(showEle ? l.color.opacity(0.15) : Color.gray.opacity(0.25))
                    AxisValueLabel { if let y = v.as(Double.self) { Text(String(format: "%.0f", r.lo + y * (r.hi - r.lo))).foregroundStyle(l.color) } }
                }
            }
        }
        .chartYAxisLabel(position: .leading) { if let l = leftCh { Text(l.unit).foregroundStyle(l.color) } }
        .chartYAxisLabel(position: .trailing) { if showEle { Text("m").foregroundStyle(ProfileChannel.elevation.color) } }
        .chartXAxis {                                    // the unit stands next to the numbers (no extra line below the graph)
            AxisMarks { v in
                AxisGridLine()
                AxisTick()
                AxisValueLabel { if let x = v.as(Double.self) { Text(Self.kmLabel(x)) } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onAppear { updatePlotRect(proxy, geo) }
                    .onDisappear { drag.setHand(0); drag.stopEdge() }
                    .onChange(of: geo.size) { _ in updatePlotRect(proxy, geo) }
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            if let d = dist(proxy, geo, loc.x, p) { model.profileCursor = nearest(p, d) }
                            if drag.moving { drag.setHand(2) }
                            else if model.edit == nil, let h = model.profileHighlight, let d = rawDist(proxy, geo, loc.x), d >= h.0, d <= h.1 { drag.setHand(1) }
                            else { drag.setHand(0) }
                        case .ended: model.profileCursor = nil; if !drag.moving { drag.setHand(0) }
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            if !drag.dragging {
                                drag.dragging = true; drag.shiftAtStart = NSEvent.modifierFlags.contains(.shift)
                                // a drag that starts inside the yellow range grabs it and slides it along the track
                                if model.edit == nil, let h = model.profileHighlight, let a = rawDist(proxy, geo, v.startLocation.x), a >= h.0, a <= h.1 {
                                    drag.moving = true; drag.moveStart = a; drag.moveBase = (h.0, h.1); drag.setHand(2)
                                }
                            }
                            if drag.moving {
                                if abs(v.translation.width) > 3 { updateEdgeScroll() }          // also with the pointer outside the plot (no distance there)
                                guard abs(v.translation.width) > 3, let now = rawDist(proxy, geo, v.location.x) else { return }
                                let b = drag.moveBase
                                let d = max(-b.lo, min(p.totalDistance - b.hi, now - drag.moveStart))
                                model.profileHighlight = (b.lo + d, b.hi + d)
                                model.keepRangeVisible(p)
                                return
                            }
                            if abs(v.translation.width) > 3,
                               let a = dist(proxy, geo, v.startLocation.x, p), let b = dist(proxy, geo, v.location.x, p) {
                                drag.range = (a, b); model.profileLiveRange = (a, b)
                            }
                        }
                        .onEnded { v in
                            if drag.moving {
                                let moved = abs(v.translation.width) > 3
                                drag.stopEdge()
                                drag.moving = false; drag.dragging = false; drag.shiftAtStart = false
                                if !moved, let b = dist(proxy, geo, v.location.x, p) { model.profileClick(distance: b, extend: false) }   // a click without moving: no range any more
                                drag.setHand(moved ? 1 : 0)
                                return
                            }
                            let shift = drag.shiftAtStart
                            drag.dragging = false; drag.shiftAtStart = false; drag.range = nil; model.profileLiveRange = nil
                            guard let a = dist(proxy, geo, v.startLocation.x, p), let b = dist(proxy, geo, v.location.x, p) else { return }
                            if abs(v.translation.width) > 3 {
                                model.profileAnchor = a; model.profileRange(a, b)
                            } else {
                                model.profileClick(distance: b, extend: shift)
                            }
                        })
            }
        }
    }

    /// The mouse position in the window (top left origin, like `plotRect`).
    private func mouseInWindow() -> CGPoint? {
        guard let w = NSApp.keyWindow ?? NSApp.mainWindow, let h = w.contentView?.bounds.height else { return nil }
        let q = w.convertPoint(fromScreen: NSEvent.mouseLocation)
        return CGPoint(x: q.x, y: h - q.y)
    }

    /// While the yellow range is held at the left or right end of a zoomed graph, the graph scrolls on (also when the mouse rests there),
    /// the faster the further the pointer is outside. The range follows the pointer. Without zoom the whole track is shown: nothing to scroll.
    private func updateEdgeScroll() {
        guard drag.moving, model.profileZoom != nil, let pt = mouseInWindow() else { drag.stopEdge(); return }
        let r = drag.plotRect
        guard r.width > 10 else { drag.stopEdge(); return }
        let t = (pt.x - r.minX) / r.width
        guard t < 0.04 || t > 0.96 else { drag.stopEdge(); return }
        guard drag.edgeTimer == nil else { return }
        let timer = Timer(timeInterval: 0.03, repeats: true) { _ in
            DispatchQueue.main.async { edgeScrollTick() }
        }
        drag.lastTick = Date().timeIntervalSinceReferenceDate
        RunLoop.main.add(timer, forMode: .common)                 // also runs while the mouse button is held (event tracking mode)
        drag.edgeTimer = timer
    }

    private func edgeScrollTick() {
        guard drag.moving, let p = model.profile, model.profileZoom != nil, let pt = mouseInWindow() else { drag.stopEdge(); return }
        let r = drag.plotRect
        let t = (pt.x - r.minX) / r.width
        let beyond = t < 0.04 ? t - 0.04 : (t > 0.96 ? t - 0.96 : 0)
        guard beyond != 0 else { drag.stopEdge(); return }
        // speed in graph widths per second: 0.5 at the edge, up to 1.5 when the pointer is well outside; by the clock, not by the number of steps
        let now0 = Date().timeIntervalSinceReferenceDate
        let dt = min(0.1, max(0.0, now0 - drag.lastTick)); drag.lastTick = now0
        let speed = 0.5 + min(1, abs(beyond) * 8)
        let pan = (beyond < 0 ? -1.0 : 1.0) * speed * dt
        zoomGraph(p, factor: 1, at: 0.5, pan: pan)
        // the range follows the pointer: the point under it, in the graph as it is now
        guard let z2 = model.profileZoom else { return }
        let tt = max(0, min(1, t))
        let now = z2.lo + tt * (z2.hi - z2.lo)
        let b = drag.moveBase
        let d = max(-b.lo, min(p.totalDistance - b.hi, now - drag.moveStart))
        model.profileHighlight = (b.lo + d, b.hi + d)
        model.keepRangeVisible(p)
    }

    private func updatePlotRect(_ proxy: ChartProxy, _ geo: GeometryProxy) {
        let g = geo.frame(in: .global), pf = geo[proxy.plotAreaFrame]
        drag.plotRect = CGRect(x: g.minX + pf.minX, y: g.minY + pf.minY, width: pf.width, height: pf.height)
    }

    /// Zoom the graph by `factor` around the place `t` (0…1 of the width); `pan` moves it sideways by a share of its width.
    private func zoomGraph(_ p: Profile, factor: Double, at t: Double, pan: Double = 0) {
        let dom = domain(p), total = p.totalDistance
        let a = dom.lowerBound * 1000, b = dom.upperBound * 1000
        let pivot = a + t * (b - a)
        var w = min(total, max(40, (b - a) / factor))
        var lo = pivot - t * w + pan * w
        lo = max(0, min(total - w, lo))
        w = min(w, total)
        // zoomed out as far as it goes: the whole track (not "as the map shows it", which would be a small stretch of a long track)
        if w >= total - 1 { model.profileZoom = (0, total); return }
        model.profileZoom = (lo, lo + w)
    }

    /// Mouse wheel / two fingers: zoom (up = in) or move (sideways); pinch: zoom. Only over the plot area.
    func handleGraphEvent(_ e: NSEvent) -> NSEvent? {
        guard let p = model.profile, p.totalDistance > 0, let h = e.window?.contentView?.bounds.height else { return e }
        let pt = CGPoint(x: e.locationInWindow.x, y: h - e.locationInWindow.y)
        let r = drag.plotRect
        guard r.width > 10, r.insetBy(dx: -4, dy: -4).contains(pt) else { return e }
        let t = max(0, min(1, (pt.x - r.minX) / r.width))
        if e.type == .magnify {
            zoomGraph(p, factor: 1 + e.magnification, at: t); return nil
        }
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.deltaY * 8
        let dx = e.hasPreciseScrollingDeltas ? e.scrollingDeltaX : e.deltaX * 8
        if abs(dx) > abs(dy) {
            guard model.profileZoom != nil else { return nil }
            zoomGraph(p, factor: 1, at: t, pan: -dx / r.width)
        } else if dy != 0 {
            zoomGraph(p, factor: exp(dy * 0.008), at: t)
        }
        return nil
    }

    /// True when the graph shows the whole track.
    private func showsWholeTrack(_ p: Profile) -> Bool {
        let d = domain(p)
        return d.lowerBound <= 0.0005 && d.upperBound >= p.totalDistance / 1000 - 0.0005
    }

    /// The stretch shown by the map (or, while it is moved, the stretch at the start of the move).
    private func window() -> (lo: Double, hi: Double)? { model.profileWindow }

    /// x range of the graph in km: the map's stretch takes the middle 60 % (20 % to 80 % of the width), the rest of the track is around it.
    private func domain(_ p: Profile) -> ClosedRange<Double> {
        let total = max(p.totalDistance, 1)
        if let z = model.profileZoom { return (max(0, z.lo) / 1000)...(min(total, z.hi) / 1000) }
        guard let w = window() else { return 0...(total / 1000) }
        let width = (w.hi - w.lo) / 0.6
        if width >= total { return 0...(total / 1000) }
        var start = w.lo - 0.2 * width
        if start < 0 { start = 0 }
        if start + width > total { start = total - width }
        return (start / 1000)...((start + width) / 1000)
    }

    private func rawDist(_ proxy: ChartProxy, _ geo: GeometryProxy, _ x: CGFloat) -> Double? {
        proxy.value(atX: x - geo[proxy.plotAreaFrame].origin.x).map { (v: Double) in v * 1000 }
    }

    private func dist(_ proxy: ChartProxy, _ geo: GeometryProxy, _ x: CGFloat, _ p: Profile) -> Double? {
        guard let km: Double = proxy.value(atX: x - geo[proxy.plotAreaFrame].origin.x) else { return nil }
        return max(0, min(p.totalDistance, km * 1000))
    }
}

/// "Curves" button below the graph: which curves are drawn and how the track is colored.
struct ProfileContentButton: View {
    @EnvironmentObject var model: AppModel
    let profile: Profile
    @StateObject private var open = FlagState()
    var body: some View {
        Button { open.on.toggle() } label: { Label("Curves", systemImage: "slider.horizontal.3") }
            .controlSize(.small)
            .help("Choose the curves of the graph and the coloring of the track")
            .popover(isPresented: $open.on, arrowEdge: .top) { ProfileContentPanel(profile: profile).environmentObject(model) }
    }
}

struct ProfileContentPanel: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("maxHR") private var maxHR = 190
    let profile: Profile

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Curves in the graph").font(.headline)
            ForEach(ProfileChannel.allCases) { c in
                let ok = c.available(profile)
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { model.profileChannels.contains(c) && ok },
                                             set: { if $0 { model.profileChannels.insert(c) } else { model.profileChannels.remove(c) } }))
                        .labelsHidden().toggleStyle(.checkbox).disabled(!ok)
                    Circle().fill(c.color).frame(width: 10, height: 10).opacity(ok ? 1 : 0.3)
                    Text(c.title)
                    Spacer()
                    Text(ok ? rangeText(c) : L("not in this file")).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(get: { model.hrZones && profile.hasHeartRate }, set: { model.hrZones = $0 }))
                    .labelsHidden().toggleStyle(.checkbox).disabled(!profile.hasHeartRate)
                LinearGradient(colors: (1...5).map { HRZone.color($0) }, startPoint: .leading, endPoint: .trailing)
                    .frame(width: 10, height: 10).clipShape(Circle()).opacity(profile.hasHeartRate ? 1 : 0.3)
                Text("Heart rate zones")
                Spacer()
                if !profile.hasHeartRate { Text("not in this file").font(.caption).foregroundStyle(.secondary) }
            }
            HStack(spacing: 6) {
                Text("Max. heart rate:").padding(.leading, 24)
                TextField("", value: $maxHR, format: .number.grouping(.never)).frame(width: 56).multilineTextAlignment(.trailing)
                Text("bpm").foregroundStyle(.secondary)
            }.disabled(!profile.hasHeartRate)
            HStack {
                Button("All Available") { model.profileChannels = Set(ProfileChannel.allCases.filter { $0.available(profile) }); model.hrZones = profile.hasHeartRate }
                Button("Elevation Only") { model.profileChannels = [.elevation]; model.hrZones = false }
            }.controlSize(.small)
            Text("The first curve that is not the elevation gets the scale on the left; the others are drawn to fit the same height.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(width: 340)
    }

    private func rangeText(_ c: ProfileChannel) -> String {
        let v = c.values(profile)
        guard let lo = v.min(), let hi = v.max() else { return "" }
        return String(format: "%.0f–%.0f %@", lo, hi, c.unit)
    }
}

struct PointsPanel: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var edit: EditSession

    /// "→ 0.31 km · 1:12 · 15.5 km/h · 54° NE": distance, time, speed and direction of the leg from this point to the next (none for the last point).
    static func legText(_ r: EditSession.Row) -> String? {
        var parts: [String] = []
        if let d = r.legDist { parts.append(d < 1000 ? String(format: "%.0f m", d) : String(format: "%.2f km", d / 1000)) }
        if let t = r.legTime {
            let s = Int(t.rounded())
            parts.append(s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60))
        }
        if let v = r.legSpeed { parts.append(String(format: "%.1f km/h", v)) }
        if let b = r.legBearing {
            let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
            parts.append(String(format: "%.0f° ", b) + names[Int((b + 22.5) / 45) % 8])
        }
        return parts.isEmpty ? nil : "→ " + parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Waypoints").font(.headline)
                Text("\(edit.pointCount)").foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button { model.exitEditor() } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 20)).frame(width: 28, height: 26).contentShape(Rectangle()) }.buttonStyle(.plain)
                    .help("Close waypoint editor (Esc)")
            }
            HStack {
                Button { edit.selection = Set(edit.rows.map { $0.id }) } label: { Text("All") }
                Button { edit.selection = [] } label: { Text("None") }
                Spacer()
                Button(role: .destructive) { edit.deleteSelected(); model.updateProfileIfEditing() } label: {
                    Label(L("Delete (%@)", "\(edit.selection.count)"), systemImage: "trash")
                }.disabled(edit.selection.isEmpty)
            }
            .controlSize(.small)
            ScrollViewReader { proxy in
            List(edit.rows, selection: Binding(get: { edit.selection }, set: { edit.selection = $0 })) { r in
                HStack(spacing: 8) {
                    Text("\(r.n)").frame(width: 42, alignment: .trailing).monospacedDigit().foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(String(format: "%.5f, %.5f", r.lat, r.lon)).monospacedDigit()
                        Text(String(format: "%.2f km", r.dist / 1000) + (r.ele.map { String(format: " · %.0f m", $0) } ?? ""))
                            .font(.caption2).foregroundStyle(.secondary)
                        if let leg = Self.legText(r) { Text(leg).font(.caption2).foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
                .tag(r.id)
                .onTapGesture(count: 2) { model.center(on: r.lat, r.lon) }
            }
            .onDeleteCommand { edit.deleteSelected(); model.updateProfileIfEditing() }
            .onChange(of: edit.selection) { _, sel in
                if let first = edit.selectedRows.first, sel.count >= 1 { proxy.scrollTo(first.id) }
            }
            }
            Text("Double-click a point to center the map. ⇧-click selects several points on the map.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.background)
    }
}


/// Folder name, load progress and the "Ordner…" button. Observes the model itself so that progress updates
/// never force the (large) track list to be diffed.
struct SidebarFooter: View {
    @EnvironmentObject var model: AppModel
    let chooseFolder: () -> Void

    /// Current folder first, then its parents up to the volume root.
    private var ancestors: [URL] {
        var out = [model.rootURL]
        var u = model.rootURL
        while u.path != "/", out.count < 40 {
            let parent = u.deletingLastPathComponent()
            if parent.path == u.path { break }
            u = parent; out.append(u)
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
        HStack {
            Button { model.goUp() } label: { Image(systemName: "arrow.up") }
                .disabled(!model.canGoUp)
                .help(L("Go to parent folder: %@", "\(model.rootURL.deletingLastPathComponent().lastPathComponent)"))
            Spacer()
            if model.loadingCount > 0 { ProgressView().controlSize(.small); Text("\(model.loadingCount)").font(.system(size: 13)).monospacedDigit() }
            Button("Folder…") { chooseFolder() }.controlSize(.regular).font(.system(size: 13))
        }
        }
        .padding(8)
    }
}




/// Bottom bar of the sidebar: controls the route list / map overlay.
/// The switch for the tracks of the subfolders (under the search field of the file list).
struct SubfoldersToggle: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack {
            Toggle("Show tracks in subfolders", isOn: $model.includeSubfolders)
                .toggleStyle(.switch).controlSize(.small)
                .help("Also shows the routes of all subfolders in the list and on the map")
            Spacer()
        }
        .font(.system(size: 13))                                   // as big as the folder names
        .padding(.horizontal, 10).padding(.vertical, 4)
    }
}

/// Below the file list: number of tracks, distance, time and climb of the marked tracks added up (one marked track: its own values;
/// nothing marked: all tracks of the list).
struct RouteListFooter: View {
    @EnvironmentObject var model: AppModel

    private var summary: String? {
        let ids: [String]
        if model.multiSelected.count > 1 { ids = Array(model.multiSelected) }
        else if let f = model.foregroundPath { ids = [f] }
        else { ids = model.fileRows.map(\.id) }
        var n = 0, meters = 0.0, seconds = 0.0, climb = 0.0
        for id in ids {
            guard let f = model.cache[id], !f.isWaypointFile else { continue }
            n += 1; meters += f.distance; seconds += f.movingSeconds; climb += f.ascent
        }
        guard n > 0 else { return nil }
        var parts = [n == 1 ? L("1 track") : L("%@ tracks", "\(n)")]
        let nf = NumberFormatter(); nf.numberStyle = .decimal; nf.maximumFractionDigits = meters >= 100_000 ? 0 : 1; nf.minimumFractionDigits = nf.maximumFractionDigits
        parts.append(L("%@ km total", nf.string(from: NSNumber(value: meters / 1000)) ?? "\(Int(meters / 1000))"))
        if seconds >= 60 { parts.append(L("%@ total time", String(format: "%d:%02d h", Int(seconds) / 3600, Int(seconds) % 3600 / 60))) }
        if climb >= 1 { nf.maximumFractionDigits = 0; nf.minimumFractionDigits = 0
            parts.append(L("%@ m total climb", nf.string(from: NSNumber(value: climb.rounded())) ?? "\(Int(climb.rounded()))")) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack {
            Text(summary ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

/// One dialog for Komoot: Import / Export are switched inside it.
struct KomootDialog: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var session = KomootSession()          // one login for both tabs
    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.komootExportMode) { Text("Import").tag(false); Text("Export").tag(true) }
                .pickerStyle(.segmented).labelsHidden().frame(width: 220).padding(.top, 14)
            if model.komootExportMode { KomootExportSheet(session: session) } else { KomootImportSheet(session: session) }
        }
    }
}

/// Sheet and menu notifications for Komoot (the menu entry opens the dialog; the notification .komootExport opens it on "Export").
struct KomootHook: ViewModifier {
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $model.showKomootImport) { KomootDialog().environmentObject(model) }
            .onReceive(model.menuEvents(.komootImport)) { _ in model.komootExportMode = false; model.showKomootImport = true }
            .onReceive(model.menuEvents(.komootExport)) { _ in model.komootExportMode = true; model.showKomootImport = true }
    }
}


/// Toolbar display mode.
/// macOS 26: the system decides, like in the Finder (right-click on an empty part of the toolbar: icons, icons and text, text; the text
/// stands under the bubbles). The choice is remembered here, because the toolbar is rebuilt at every start.
/// Older macOS: icons only, or with the text inside the bubble when "Show Toolbar Labels" (View menu) is on.
final class ToolbarModeKeeper: ObservableObject {
    private var observed: [ObjectIdentifier: NSKeyValueObservation] = [:]
    func apply(labels: Bool) {
        for delay in [0.0, 0.1, 0.6, 1.5, 4.0, 10.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
                for w in NSApp.windows {
                    guard let tb = w.toolbar else { continue }
                    if #available(macOS 26.0, *) {
                        if let m = AppModel.all.allObjects.first(where: { $0.window === w }) { OverflowMenus.shared.install(in: tb, model: m) }
                        if observed[ObjectIdentifier(tb)] == nil {
                            let saved = UserDefaults.standard.object(forKey: "toolbarDisplayMode") as? Int
                            if let saved, let m = NSToolbar.DisplayMode(rawValue: UInt(saved)) { tb.displayMode = m }
                            observed[ObjectIdentifier(tb)] = tb.observe(\.displayMode, options: [.new]) { t, _ in
                                UserDefaults.standard.set(Int(t.displayMode.rawValue), forKey: "toolbarDisplayMode")
                            }
                        }
                    } else {
                        if #available(macOS 15.0, *) { tb.allowsDisplayModeCustomization = false }
                        tb.displayMode = .iconOnly
                    }
                }
            }
        }
    }
}

/// The tool bar is a solid bar: the map does not shine through it.
struct SolidToolbar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbarBackground(Color(nsColor: .windowBackgroundColor), for: .windowToolbar)
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        } else {
            content.toolbarBackground(Color(nsColor: .windowBackgroundColor), for: .windowToolbar).toolbarBackground(.visible, for: .windowToolbar)
        }
    }
}

struct ToolbarTweak: ViewModifier {
    @AppStorage("toolbarLabels") private var labels = false
    @StateObject private var keeper = ToolbarModeKeeper()
    func body(content: Content) -> some View {
        content
            .onAppear { keeper.apply(labels: labels) }
    }
}


/// Tells the model which window (tab) it belongs to.
struct WindowGrabber: NSViewRepresentable {
    let model: AppModel
    final class Coordinator { var observer: NSObjectProtocol? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async {
            model.window = v.window
            AppModel.all.add(model)
            if context.coordinator.observer == nil, let w = v.window {
                AppModel.lastActive = model
                context.coordinator.observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak model] _ in
                    AppModel.lastActive = model
                }
            }
        }
    }
}


/// Short notice at the bottom of the map (e.g. that an original went to the Trash).
struct NoticeOverlay: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let t = model.noticeText {
            HStack(spacing: 6) { Image(systemName: "trash"); Text(t) }
                .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
                .padding(.bottom, 40).allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}


/// Compass rose on the 2D map: drag to turn the map, click for north up.
private final class CompassDragState: ObservableObject { var start: (angle: Double, rotation: Double)? }

struct MapCompass2D: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var drag = CompassDragState()
    private let size: CGFloat = 62

    private func angle(_ p: CGPoint) -> Double { atan2(Double(p.y - size / 2), Double(p.x - size / 2)) }

    var body: some View {
        let rot = model.view.rotation
        ZStack {
            Circle().fill(.regularMaterial)
            Circle().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 0.8)
            ZStack {
                ForEach(Array(["N", "E", "S", "W"].enumerated()), id: \.offset) { i, t in
                    Text(t).font(.system(size: 9, weight: .bold)).foregroundStyle(i == 0 ? Color.red : Color.primary)
                        .offset(y: -23).rotationEffect(.degrees(Double(i) * 90))
                }
                Image(systemName: "location.north.fill").font(.system(size: 14)).foregroundStyle(Color.red.opacity(0.85))
            }
            .rotationEffect(.radians(rot))
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 3)
            .onChanged { v in
                if drag.start == nil { drag.start = (angle(v.startLocation), model.view.rotation) }
                if let s = drag.start { model.setRotation(s.rotation + angle(v.location) - s.angle) }
            }
            .onEnded { _ in drag.start = nil })
        .onTapGesture { model.resetRotation() }
        .help(L("Compass: drag to turn the map, click for north up"))
    }
}


/// The File menu item "Export Video …".
struct VideoHook: ViewModifier {
    let model: AppModel
    func body(content: Content) -> some View {
        content.onReceive(model.menuEvents(.exportVideo)) { _ in VideoExportWindow.show(model: model) }
    }
}
