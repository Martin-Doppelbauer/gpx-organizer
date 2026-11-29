import SwiftUI
import AppKit
import BCCore
import ObjectiveC

/// The toolbar groups are drawn by the program (one item per bubble). When the window is too narrow, the system lists such an item in
/// its »-menu with the first button only. This gives every group a menu of its own: all buttons of the group as entries (menus of
/// buttons as submenus), built again each time the menu is opened, so that states and the editing buttons are current.
@MainActor
final class OverflowMenus: NSObject, NSMenuDelegate {
    static let shared = OverflowMenus()

    private final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }
    private var actions: [Action] = []                      // kept alive while the menu exists
    private var itemGroup: [ObjectIdentifier: Int] = [:]    // submenu -> group
    private var models: [ObjectIdentifier: AppModel] = [:]  // submenu -> model of its window

    /// The marker that tells that an item got its menu from here.
    private static let marker = "gpxorg-overflow"

    private static let titles: [() -> String] = [
        { L("Garmin") + " / " + L("Komoot") },
        { L("Aerial") + " / " + L("Photos") + " / " + L("Maps") },
        { L("Track") },
        { L("Measure") },
        { L("Search") + " / " + L("Route") }]

    /// Gives the group items of the toolbar their menus (also again later: the toolbar may replace the menu of an item).
    func install(in toolbar: NSToolbar, model: AppModel) {
        // the items of the groups: the ones with an own view and an empty label (the map choice has the label "Karte")
        let groupItems = toolbar.items.filter {
            $0.itemIdentifier.rawValue.count > 20 && $0.label.isEmpty && $0.view != nil && $0.menuFormRepresentation != nil
                && $0.menuFormRepresentation?.title.isEmpty == false
        }
        guard groupItems.count == Self.titles.count else { return }
        for (g, item) in groupItems.enumerated() {
            if objc_getAssociatedObject(item, &OverflowMenus.assocKey) != nil { continue }
            let mi = NSMenuItem(title: Self.titles[g](), action: nil, keyEquivalent: "")
            mi.representedObject = Self.marker
            if g == 3 {                                      // measuring: one button, no submenu
                let a = Action { [weak model] in model?.toggleMeasure() }
                actions.append(a)
                mi.target = a; mi.action = #selector(Action.fire)
                mi.title = L("Measure")
            } else {
                let sub = NSMenu(title: mi.title)
                sub.delegate = self
                sub.autoenablesItems = false
                itemGroup[ObjectIdentifier(sub)] = g
                models[ObjectIdentifier(sub)] = model
                mi.submenu = sub
            }
            Self.swizzleIfNeeded(type(of: item))
            objc_setAssociatedObject(item, &OverflowMenus.assocKey, mi, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            item.menuFormRepresentation = mi
        }
    }

    // SwiftUI hands out its own menu representation for its toolbar items and ignores a changed one. The getter of the items of the
    // groups is therefore taught to return ours (kept at the item); everything else is answered as before.
    nonisolated(unsafe) private static var assocKey: UInt8 = 0
    nonisolated(unsafe) private static var swizzled = Set<ObjectIdentifier>()
    private static func swizzleIfNeeded(_ cls: AnyClass) {
        guard swizzled.insert(ObjectIdentifier(cls)).inserted else { return }
        let sel = #selector(getter: NSToolbarItem.menuFormRepresentation)
        guard let m = class_getInstanceMethod(cls, sel) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Unmanaged<NSMenuItem>?
        let orig = unsafeBitCast(method_getImplementation(m), to: Getter.self)
        let block: @convention(block) (AnyObject) -> Unmanaged<NSMenuItem>? = { obj in
            if let mi = objc_getAssociatedObject(obj, &OverflowMenus.assocKey) as? NSMenuItem { return Unmanaged.passUnretained(mi) }
            return orig(obj, sel)
        }
        class_replaceMethod(cls, sel, imp_implementationWithBlock(block), method_getTypeEncoding(m))
    }

    // MARK: building the entries

    func menuNeedsUpdate(_ menu: NSMenu) {
        // the system may hand out a copy of the menu: the group is told by its title, the model is the one of the window in front
        guard let g = Self.titles.indices.first(where: { Self.titles[$0]() == menu.title }), let model = AppModel.lastActive else { return }
        menu.removeAllItems()
        for it in entries(group: g, model: model) { menu.addItem(it) }
    }

    private func item(_ title: String, symbol: String? = nil, enabled: Bool = true, checked: Bool = false, _ run: @escaping () -> Void) -> NSMenuItem {
        let a = Action(run)
        actions.append(a)
        if actions.count > 400 { actions.removeFirst(200) }       // the menus are built again and again
        let mi = NSMenuItem(title: title, action: #selector(Action.fire), keyEquivalent: "")
        mi.target = a
        mi.isEnabled = enabled
        mi.state = checked ? .on : .off
        if let s = symbol { mi.image = NSImage(systemSymbolName: s, accessibilityDescription: nil) }
        return mi
    }

    private func submenu(_ title: String, symbol: String?, _ items: [NSMenuItem]) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let s = symbol { mi.image = NSImage(systemSymbolName: s, accessibilityDescription: nil) }
        let m = NSMenu(title: title); m.autoenablesItems = false
        for i in items { m.addItem(i) }
        mi.submenu = m
        return mi
    }

    private func entries(group: Int, model: AppModel) -> [NSMenuItem] {
        switch group {
        case 0:
            return [item(L("Garmin"), symbol: "cable.connector") { model.garminSendMode = false; model.showGarminImport = true },
                    item(L("Komoot"), symbol: "mountain.2") { model.komootExportMode = false; model.showKomootImport = true }]
        case 1:
            return [item(L("Aerial"), symbol: "photo", checked: model.aerialOn) { model.aerialOn.toggle() },
                    item(L("Photos"), symbol: "photo.stack", checked: model.photosOn) { model.togglePhotos() },
                    submenu(L("Maps"), symbol: "plus.rectangle.on.folder", [
                        item(L("Add Map …")) { model.chooseMapFiles() },
                        item(L("Download Area for Offline Use …")) { model.showPrefetch = true },
                        item(L("Routing Rules of This Map …")) { model.showRoutingRules() },
                        item(L("Sharper online tiles (more data)"), checked: model.sharpTiles) { model.sharpTiles.toggle() },
                        item(L("Show Online Tile Folder in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([TileCache.shared.root]) },
                        item(L("Delete Online Tiles …")) { model.confirmDeleteOnlineTiles() }])]
        case 2:
            var out: [NSMenuItem] = [
                item(L("All"), symbol: "arrow.up.left.and.arrow.down.right") { model.fitAll() },
                item(L("Track"), symbol: "scope", enabled: model.foreground != nil) { model.fitForeground() },
                submenu(L("Color"), symbol: "paintpalette", TrackColorMode.allCases.map { mode in
                    item(mode.title, checked: model.trackColorMode == mode) { model.trackColorMode = mode }
                } + [NSMenuItem.separator(), item(L("Direction Arrows"), checked: model.directionArrows) { model.directionArrows.toggle() }]),
                item(L("Profile"), symbol: "chart.xyaxis.line", checked: model.showProfile) { model.showProfile.toggle() }]
            if let e = model.edit {
                out += [NSMenuItem.separator(),
                    item(L("tb Undo"), symbol: "arrow.uturn.backward", enabled: e.canUndo) { e.undo(); model.updateProfileIfEditing() },
                    item(L("tb Redo"), symbol: "arrow.uturn.forward", enabled: e.canRedo) { e.redo(); model.updateProfileIfEditing() },
                    item(L("tb Add"), symbol: "plus.circle", checked: e.addMode) { e.addMode.toggle() },
                    item(L("tb Delete"), symbol: "minus.circle", enabled: !e.selection.isEmpty) { e.deleteSelected(); model.updateProfileIfEditing() },
                    item(L("tb Reverse"), symbol: "arrow.left.arrow.right") { e.reverse(); model.updateProfileIfEditing() },
                    submenu(L("tb Tools"), symbol: "scissors", [
                        item(L("Crop to Selected Range"), enabled: e.canCrop) { e.cropToSelection(); model.updateProfileIfEditing() },
                        item(L("Split at Selected Point …"), enabled: !e.selection.isEmpty) { model.splitTrack() },
                        NSMenuItem.separator(),
                        item(L("Light")) { e.smooth(window: 3); model.updateProfileIfEditing() },
                        item(L("Medium")) { e.smooth(window: 7); model.updateProfileIfEditing() },
                        item(L("Strong")) { e.smooth(window: 15); model.updateProfileIfEditing() }]),
                    item(L("tb Save"), symbol: "square.and.arrow.down", enabled: e.dirty) { _ = model.saveEdit() },
                    item(L("tb Save As"), symbol: "square.and.arrow.down.on.square") { model.saveEditAs() },
                    item(L("tb Done"), symbol: "checkmark.circle") { _ = model.confirmLeaveEdit() }]
            } else {
                out += [NSMenuItem.separator(), item(L("Edit"), symbol: "pencil.and.scribble", enabled: model.foreground != nil) { model.startEdit() }]
            }
            out += [NSMenuItem.separator(),
                    submenu(L("Export"), symbol: "square.and.arrow.up", ExportFormat.allCases.map { f in
                        item(f.title + " …", enabled: model.foreground != nil || model.edit != nil) { model.exportTrack(f) }
                    })]
            return out
        default:
            return [item(L("Search"), symbol: "magnifyingglass") { NotificationCenter.default.post(name: .searchPlace, object: nil) },
                    item(L("Route"), symbol: "arrow.triangle.turn.up.right.diamond", checked: model.plan != nil) {
                        model.plan != nil ? model.stopPlanning() : model.startPlanning() }]
        }
    }
}
