import SwiftUI
import AppKit
import UniformTypeIdentifiers
import BCCore

enum FileSort: String, CaseIterable, Identifiable {
    case name, icon, type, date
    var id: String { rawValue }
    var title: String {
        switch self { case .name: return L("Name"); case .icon: return L("Kind"); case .type: return L("Sort: file type")
        case .date: return L("Date") }
    }
    /// Waypoint files first, then all routes; each group sorted by the chosen criterion. GPX and FIT files are treated alike:
    /// names are compared without the extension, the "type" ignores the difference between the two, and dates are the time
    /// of the recording (from the file's content when it is known, otherwise the file date).
    func sorted(_ n: [FolderNode], waypointRank: (FolderNode) -> Int?, iconKey: (FolderNode) -> String, dateOf: (FolderNode) -> Date? = { _ in nil }) -> [FolderNode] {
        if self == .name { return n.sorted(by: Self.byName) }
        if self == .icon {
            return n.sorted {
                let ra = waypointRank($0) ?? 99, rb = waypointRank($1) ?? 99
                if ra != rb { return ra < rb }
                let a = iconKey($0), b = iconKey($1)
                return a != b ? a < b : Self.byName($0, $1)
            }
        }
        let wp = n.filter { waypointRank($0) != nil }, rest = n.filter { waypointRank($0) == nil }
        // waypoints: grouped by color (red … grey), inside a color by the chosen criterion
        var byColor: [Int: [FolderNode]] = [:]
        for w in wp { byColor[waypointRank(w) ?? 99, default: []].append(w) }
        let ordered = byColor.keys.sorted().flatMap { sortedGroup(byColor[$0] ?? [], dateOf) }
        return ordered + sortedGroup(rest, dateOf)
    }

    /// Names without the extension (a.fit and a.gpx end up next to each other), the extension only breaks ties.
    private static func byName(_ a: FolderNode, _ b: FolderNode) -> Bool {
        let sa = a.url.deletingPathExtension().lastPathComponent, sb = b.url.deletingPathExtension().lastPathComponent
        let c = sa.localizedStandardCompare(sb)
        if c != .orderedSame { return c == .orderedAscending }
        return a.url.pathExtension.localizedStandardCompare(b.url.pathExtension) == .orderedAscending
    }

    /// GPX and FIT count as the same kind of file.
    private static func typeKey(_ n: FolderNode) -> String {
        let e = n.url.pathExtension.lowercased()
        return e == "fit" ? "gpx" : e
    }

    private func sortedGroup(_ n: [FolderNode], _ dateOf: (FolderNode) -> Date?) -> [FolderNode] {
        func date(_ x: FolderNode) -> Date { dateOf(x) ?? x.modified ?? .distantPast }
        switch self {
        case .name, .icon: return n.sorted(by: Self.byName)
        case .type:
            return n.sorted {
                let a = Self.typeKey($0), b = Self.typeKey($1)
                return a != b ? a < b : Self.byName($0, $1)
            }
        case .date:      // oldest first; "Reverse Order" gives newest first
            return n.sorted { let a = date($0), b = date($1); return a != b ? a < b : Self.byName($0, $1) }
        }
    }
}

extension Notification.Name {
    static let fileKeySelect = Notification.Name("fileKeySelect")
    static let fileSelectAll = Notification.Name("fileSelectAll")
    static let fileDeselectAll = Notification.Name("fileDeselectAll")
}

/// Scrolls the file list so that the row of `id` is at the very top (as far as the list allows).
@MainActor func scrollFileListToTop(_ id: String, rows: [FolderNode], offsetFraction: CGFloat = 0, window: NSWindow? = nil) {
    guard let idx = rows.firstIndex(where: { $0.id == id }), let root = window?.contentView ?? NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView,
          let table = findTable(in: root, rows: rows.count), let clip = table.enclosingScrollView?.contentView else { return }
    let y = table.rect(ofRow: idx).minY - clip.bounds.height * offsetFraction
    var o = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)).origin
    o.x = clip.bounds.origin.x
    clip.scroll(to: o)
    table.enclosingScrollView?.reflectScrolledClipView(clip)
    table.needsLayout = true; table.layoutSubtreeIfNeeded(); table.setNeedsDisplay(table.visibleRect)      // no half-drawn rows
}

private func findTable(in v: NSView, rows: Int) -> NSTableView? {
    if let t = v as? NSTableView, t.numberOfRows == rows { return t }
    for c in v.subviews { if let t = findTable(in: c, rows: rows) { return t } }
    return nil
}

/// ⌘A while the keyboard is neither in a text field nor in the file list selects all files of the list.
enum FileKeys {
    private static var monitor: Any?
    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { e in
            if e.keyCode == 0, e.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               !(NSApp.keyWindow?.firstResponder is NSText), !(NSApp.keyWindow?.firstResponder is FileNSTableView),
               AppModel.keyModel() != nil, NSApp.keyWindow?.sheets.isEmpty ?? true {
                NotificationCenter.default.post(name: .fileSelectAll, object: nil)
                return nil
            }
            return e
        }
    }
}

/// Left column: folder structure on top, files of the selected folder below, movable divider between them.
extension View {
    /// The grey bars of the sidebar end like the lists next to them: a few white pixels at the right edge (where the scroll bars sit),
    /// so that the edge to the map is the same from top to bottom.
    /// A bar with a tint that does not let the map behind the sidebar shine through.
    func solidBar(_ tint: Color) -> some View {
        self.background { ZStack { Color(nsColor: .windowBackgroundColor); tint } }
    }

    func sidebarBar() -> some View {
        self
    }
}

struct SidebarView: View, Equatable {
    let tree: FolderNode?
    let displayedFolder: String?
    let foreground: String?
    let dropTarget: String?
    let renamingID: String?
    let fileRevision: Int
    let sort: FileSort
    let files: [FolderNode]
    @StateObject private var search = SearchState()
    let model: AppModel          // plain reference: not observed, so frequent model changes do not rebuild the lists

    static func == (a: SidebarView, b: SidebarView) -> Bool {
        a.tree === b.tree && a.displayedFolder == b.displayedFolder && a.foreground == b.foreground && a.dropTarget == b.dropTarget
            && a.renamingID == b.renamingID && a.fileRevision == b.fileRevision && a.sort == b.sort
    }

    var body: some View {
        VStack(spacing: 0) {
            VSplitView {
                folderPane
                    .frame(minHeight: 130, idealHeight: 260)
                filePane
                    .frame(minHeight: 130, idealHeight: 340)
            }
            Divider()
            RouteListFooter().environmentObject(model).sidebarBar()
        }
    }

    // MARK: folders (top)

    private var folderPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { chooseFolder() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill.badge.gearshape").foregroundStyle(.blue)
                        Text("Folders").font(.system(size: 13, weight: .semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(L("Choose a different folder"))
                Spacer()
                LoadingBadge().environmentObject(model)
                Button { model.newFolder(in: displayedFolder.map { URL(fileURLWithPath: $0) } ?? model.rootURL) } label: {
                    Image(systemName: "folder.badge.plus").foregroundStyle(.blue)
                }
                .buttonStyle(.plain).help(L("New folder in the selected folder"))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .solidBar(Color.blue.opacity(0.10))
            .sidebarBar()
            Divider()
            if let tree {
                FolderOutlineView(tree: tree, displayedFolder: displayedFolder, renamingID: renamingID, fileRevision: fileRevision, model: model)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
    }

    // MARK: files (bottom)

    private var folderTitle: String {
        guard let f = displayedFolder else { return L("Files") }
        return (f as NSString).lastPathComponent
    }

    private var filePane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(model.searchQuery.isEmpty ? folderTitle : L("Search results")).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text("\(files.count)").font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Picker("Sort by", selection: Binding(get: { sort }, set: { model.fileSort = $0 })) {
                        ForEach(FileSort.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Toggle("Reverse Order", isOn: Binding(get: { model.fileSortReversed }, set: { model.fileSortReversed = $0 }))
                } label: {
                    Text(sort.title + (model.fileSortReversed ? " ↑" : "")).font(.system(size: 13))
                }
                .menuStyle(.button).controlSize(.regular).menuIndicator(.hidden).fixedSize()
                .help("Sort files: name, type, date (reversible)")
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .solidBar(Color.secondary.opacity(0.12))
            .sidebarBar()
            SubfoldersToggle().environmentObject(model)
                .solidBar(Color.secondary.opacity(0.06))
                .sidebarBar()
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.system(size: 13))
                TextField("Search this folder", text: $search.text).textFieldStyle(.plain).font(.system(size: 13))
                    .help("Searches file names, folders, track type, track names, waypoint names and symbols in this folder (and its subfolders when they are shown)")
                if !search.text.isEmpty {
                    Button { search.text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .solidBar(Color.secondary.opacity(0.06))
            .sidebarBar()
            .onChange(of: search.text) { text in
                let q = text
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if q == search.text { model.setSearch(q) } }
            }
            .onReceive(model.menuEvents(.searchCleared)) { _ in if !search.text.isEmpty { search.text = "" } }
            Divider()
            FileTableView(files: files, fileRevision: fileRevision, renamingID: renamingID, foreground: foreground, model: model)
                .onAppear { FileKeys.install() }
        }
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false
        p.directoryURL = model.rootURL
        p.prompt = L("Choose")
        if p.runRemembering() == .OK, let u = p.url { model.chooseRoot(u) }
    }
}




/// The number of files that are still being read (observes the model itself, so the lists are not rebuilt by it).
struct LoadingBadge: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if model.loadingCount > 0 {
            HStack(spacing: 4) { ProgressView().controlSize(.small); Text("\(model.loadingCount)").font(.system(size: 13)).monospacedDigit() }
        }
    }
}
