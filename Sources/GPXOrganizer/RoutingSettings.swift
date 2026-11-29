import SwiftUI
import AppKit
import BCCore

final class RoutingTabState: ObservableObject {
    @Published var page = 0
    @Published var profile: RouteProfile = .hiking
    @Published var expanded: Set<String> = []
    @Published var search = ""
}

/// Settings → Routing: regions for routing on the local computer, and the wishes for every kind of route.
struct RoutingSettingsView: View {
    @ObservedObject private var manager = RegionManager.shared
    @ObservedObject private var prefs = RoutingPrefs.shared
    @StateObject private var tab = RoutingTabState()
    @AppStorage("localRouting") private var useLocal = true

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab.page) {
                Text("Regions").tag(0)
                Text("Route preferences").tag(1)
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 4)
            if tab.page == 0 { regionsPage } else { preferencesPage }
        }
        .onAppear { manager.loadCatalog(); manager.refreshFree() }
    }

    // MARK: regions

    private var regionsPage: some View {
        Form {
            Section {
                Text("With a downloaded region the program calculates routes on the local computer, without internet and without sending your route points anywhere. A region contains the roads and paths (OpenStreetMap) with their names and numbers, the places, and the elevation data; the same data is used wherever the program needs heights or the name of a place or road. Routes that no region covers are calculated online.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Calculate routes on the local computer when a downloaded region covers them", isOn: $useLocal)
            }
            Section {
                if manager.installed.isEmpty {
                    Text("No region downloaded yet.").foregroundStyle(.secondary)
                }
                ForEach(manager.installed) { r in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.name)
                            Text(L("%@ (roads %@, elevation %@)", bytes(r.bytes), bytes(r.graphBytes), bytes(r.demBytes)))
                                .font(.caption).foregroundStyle(.secondary)
                            if manager.outdated.contains(r.id) {
                                Text("This region was made by another version of the program and cannot be used. Delete it and download it again.")
                                    .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        Button("Delete …") { confirmDelete(r) }
                    }
                }
                HStack {
                    Text(L("Used: %@", bytes(manager.installedBytes)))
                    Spacer()
                    if manager.freeBytes > 0 { Text(L("Free on the disk: %@", bytes(manager.freeBytes))).foregroundStyle(.secondary) }
                }
                .font(.caption)
            } header: { Text("Downloaded regions").font(.headline) }
            Section {
                if manager.catalog.isEmpty {
                    HStack {
                        Text(manager.catalogNote.isEmpty ? L("Loading the list of regions …") : manager.catalogNote).foregroundStyle(.secondary)
                        Spacer()
                        Button("Try Again") { manager.loadCatalog(force: true) }
                    }
                } else {
                    TextField("Search regions", text: $tab.search).textFieldStyle(.roundedBorder)
                    ForEach(visibleRows(), id: \.node.id) { r in row(r.node, depth: r.depth) }
                    Text("Download sizes are those of the OpenStreetMap extract (Geofabrik); after preparing, a region needs less. Preparing needs about four times the download size in memory, so choose parts of countries rather than whole continents.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } header: { Text("Available regions").font(.headline) }
        }
        .formStyle(.grouped)
    }

    /// The list as flat rows: all matches while searching, otherwise the tree with the opened entries.
    private func visibleRows() -> [(node: CatalogNode, depth: Int)] {
        var out: [(CatalogNode, Int)] = []
        let q = tab.search.trimmingCharacters(in: .whitespaces)
        func walk(_ nodes: [CatalogNode], _ depth: Int) {
            for n in nodes {
                if q.isEmpty {
                    out.append((n, depth))
                    if let kids = n.children, tab.expanded.contains(n.id) { walk(kids, depth + 1) }
                } else {
                    if n.pbf != nil, n.name.localizedCaseInsensitiveContains(q) { out.append((n, 0)) }
                    if let kids = n.children { walk(kids, 0) }
                }
            }
        }
        walk(manager.catalog, 0)
        return out
    }

    /// The sub-regions of the regions that are installed: their data is part of the large region already.
    private func coveredIDs() -> Set<String> {
        var out = Set<String>()
        if manager.installed.isEmpty { return out }
        func all(_ n: CatalogNode) { for k in n.children ?? [] { out.insert(k.id); all(k) } }
        func walk(_ nodes: [CatalogNode]) {
            for n in nodes {
                if manager.installed.contains(where: { $0.id == n.id }) { all(n) } else { walk(n.children ?? []) }
            }
        }
        walk(manager.catalog)
        return out
    }

    private func row(_ node: CatalogNode, depth: Int) -> some View {
        HStack(spacing: 8) {
            if depth > 0 { Spacer().frame(width: CGFloat(depth) * 18) }
            if node.children != nil && tab.search.isEmpty {
                Button { if tab.expanded.contains(node.id) { tab.expanded.remove(node.id) } else { tab.expanded.insert(node.id) } } label: {
                    Image(systemName: tab.expanded.contains(node.id) ? "chevron.down" : "chevron.right").frame(width: 12)
                }.buttonStyle(.plain)
            } else if tab.search.isEmpty { Spacer().frame(width: 12) }
            Text(node.name)
            Spacer()
            if let r = manager.installed.first(where: { $0.id == node.id }) {
                Label("Downloaded", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                Button("Delete …") { confirmDelete(r) }.controlSize(.small)
            } else if coveredIDs().contains(node.id) {
                Label("Downloaded", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                Text("Part of the larger region").font(.caption).foregroundStyle(.secondary)
            } else if let job = manager.jobs[node.id] {
                if job.failed {
                    Text(job.text).font(.caption).foregroundStyle(.red).lineLimit(2).frame(maxWidth: 220, alignment: .trailing)
                    Button("OK") { manager.cancel(node.id) }.controlSize(.small)
                } else {
                    Text(job.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let f = job.fraction {
                        ProgressView(value: f).frame(width: 60)
                        Text("\(Int((f * 100).rounded())) %").font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                    } else { ProgressView().controlSize(.small) }
                    Button("Cancel") { manager.cancel(node.id) }.controlSize(.small)
                }
            } else if node.pbf != nil {
                if let s = manager.sizes[node.id] { Text(bytes(s)).font(.caption).foregroundStyle(.secondary) }
                Button("Download") { manager.install(node) }.controlSize(.small)
            }
        }
        .onAppear { manager.requestSize(node) }
    }

    private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    private func confirmDelete(_ r: RegionInfo) {
        let a = NSAlert()
        a.messageText = L("Delete the region “%@”?", r.name)
        a.informativeText = L("The roads and the elevation data of this region (%@) are deleted from the local computer. You can download the region again later.", bytes(r.bytes))
        a.addButton(withTitle: L("Delete")); a.addButton(withTitle: L("Cancel"))
        if a.runModal() == .alertFirstButtonReturn { manager.delete(r.id) }
    }

    // MARK: preferences

    private var preferencesPage: some View {
        let p = tab.profile
        let v = prefs.prefs(p)
        let mode = prefs.mode(p)
        return Form {
            Section {
                Picker("Route type", selection: $tab.profile) {
                    ForEach(RoutingPrefs.order, id: \.self) { Text(L($0.title)).tag($0) }
                }
                Text("These wishes apply to routes that are calculated on the local computer from downloaded regions.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Picker("Prefer", selection: Binding(get: { v.mode == 2 && p != .motorcycle ? 0 : v.mode }, set: { m in prefs.set(p) { $0.mode = m } })) {
                    Text("Fast routes").tag(0)
                    Text("Short routes").tag(1)
                    if p == .motorcycle { Text("Winding routes").tag(2) }
                }
                Text(modeNote(p, v.mode)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Avoid ferries", isOn: Binding(get: { v.avoidFerries }, set: { x in prefs.set(p) { $0.avoidFerries = x } }))
                Toggle("Avoid toll roads", isOn: Binding(get: { v.avoidTolls }, set: { x in prefs.set(p) { $0.avoidTolls = x } }))
            } header: { Text("Route").font(.headline) }
            Section {
                ForEach(RouteWay.available(for: p)) { w in
                    Picker(w.title, selection: Binding(get: { prefs.level(p, w) }, set: { l in prefs.set(p) { $0.setLevel(w, l, mode: mode) } })) {
                        ForEach(0..<RouteLevel.names.count, id: \.self) { Text(RouteLevel.names[$0]).tag($0) }
                    }
                }
                HStack {
                    Spacer()
                    Button("Reset Preferences") { prefs.reset(p) }
                }
            } header: { Text("Weight of the kinds of ways").font(.headline) }
            footer: { Text(L("These weights are kept separately for fast, short and winding routes; they apply to the kind chosen above: %@.", mode == 1 ? L("Short routes") : (mode == 2 ? L("Winding routes") : L("Fast routes")))).font(.caption).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
    }

    private func modeNote(_ p: RouteProfile, _ mode: Int) -> String {
        switch p == .motorcycle ? mode : min(mode, 1) {
        case 1: return L("The shortest distance; the kind of way matters little.")
        case 2: return L("Winding country roads and district roads are preferred, federal roads are avoided, and motorways come last.")
        default: return L("The quickest way, taking the kind of way, the surface and the climbs into account.")
        }
    }
}
