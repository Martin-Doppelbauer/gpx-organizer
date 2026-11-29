import SwiftUI
import AppKit
import BCCore

// Search for a place by name (city, village, mountain, street …) and show it in the middle of the map.
// The names come from the free OpenStreetMap search service (Nominatim); only the search text is sent, nothing else.

struct PlaceResult: Identifiable {
    let id: Int
    let title: String
    let detail: String
    let kind: String
    let lat: Double
    let lon: Double
    let box: (south: Double, north: Double, west: Double, east: Double)?
}

@MainActor
final class PlaceSearch: ObservableObject {
    @Published var query = ""
    @Published private(set) var results: [PlaceResult] = []
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    private var task: Task<Void, Never>?

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 20
        c.httpAdditionalHeaders = ["User-Agent": "GPX Organizer"]
        return URLSession(configuration: c)
    }()

    /// Searches; with exactly one hit `onlyHit` is called at once.
    func search(onlyHit: @escaping (PlaceResult) -> Void) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return }
        task?.cancel()
        busy = true; message = ""; results = []
        task = Task {
            defer { busy = false }
            var c = URLComponents(string: "https://nominatim.openstreetmap.org/search")!
            c.queryItems = [URLQueryItem(name: "q", value: q), URLQueryItem(name: "format", value: "jsonv2"), URLQueryItem(name: "limit", value: "15"),
                            URLQueryItem(name: "accept-language", value: Locale.preferredLanguages.prefix(2).joined(separator: ","))]
            guard let url = c.url else { return }
            do {
                let (data, resp) = try await Self.session.data(from: url)
                if Task.isCancelled { return }
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                    message = L("The search service answered with an error. Try again later."); return
                }
                let list = Self.parse(data)
                if list.isEmpty { message = L("No place found."); return }
                if list.count == 1 { onlyHit(list[0]); return }
                results = list
            } catch is CancellationError {
            } catch let e as URLError where e.code == .cancelled {
            } catch {
                message = L("The search is not available (%@). Check the internet connection.", error.localizedDescription)
            }
        }
    }

    private static func parse(_ data: Data) -> [PlaceResult] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [PlaceResult] = []
        for (i, o) in arr.enumerated() {
            guard let la = (o["lat"] as? String).flatMap(Double.init), let lo = (o["lon"] as? String).flatMap(Double.init),
                  abs(la) <= 90, abs(lo) <= 180 else { continue }
            let full = (o["display_name"] as? String) ?? ""
            let parts = full.components(separatedBy: ", ")
            let title = ((o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }) ?? parts.first ?? full
            let detail = parts.count > 1 ? parts.dropFirst().joined(separator: ", ") : ""
            var box: (Double, Double, Double, Double)?
            if let b = (o["boundingbox"] as? [String])?.compactMap(Double.init), b.count == 4 { box = (b[0], b[1], b[2], b[3]) }
            let kind = ((o["addresstype"] as? String) ?? (o["type"] as? String) ?? "").replacingOccurrences(of: "_", with: " ")
            out.append(PlaceResult(id: i, title: title, detail: detail, kind: kind, lat: la, lon: lo, box: box.map { (south: $0.0, north: $0.1, west: $0.2, east: $0.3) }))
        }
        return out
    }
}

extension AppModel {
    /// Shows the place in the middle of the map, zoomed so that the whole place (town, area) is visible.
    func showPlace(_ p: PlaceResult) {
        view.mx = Merc.x(lon: p.lon); view.my = Merc.y(lat: p.lat)
        var ws = 4_194_304.0                                           // about zoom 14 when the place has no extent
        if let b = p.box {
            let w = abs(Merc.x(lon: b.east) - Merc.x(lon: b.west)), h = abs(Merc.y(lat: b.south) - Merc.y(lat: b.north))
            if w > 1e-9 || h > 1e-9 {
                ws = min(Double(view.width) * 0.8 / max(w, 1e-9), Double(view.height) * 0.8 / max(h, 1e-9))
            }
        }
        view.worldSize = max(131_072, min(33_554_432, ws))            // between zoom 9 and zoom 17
        viewRevision += 1
    }
}

struct SearchButton: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var open = FlagState()
    var body: some View {
        ToolButton("magnifyingglass", L("Search for a place and show it in the middle of the map"), on: open.on) { open.on.toggle() }
            .popover(isPresented: $open.on, arrowEdge: .bottom) { SearchPanel(close: { open.on = false }).environmentObject(model) }
            .onReceive(model.menuEvents(.searchPlace)) { _ in open.on = true }          // Cmd-F and the Map menu
    }
}

struct SearchPanel: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var s = PlaceSearch()
    @FocusState private var focused: Bool
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Place or city name", text: $s.query)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { run() }
                Button("Search") { run() }.disabled(s.query.trimmingCharacters(in: .whitespaces).count < 2 || s.busy)
            }
            if s.busy { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Searching …").foregroundStyle(.secondary) } }
            if !s.message.isEmpty { Text(s.message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if !s.results.isEmpty {
                Text(L("%@ places found. Choose one:", "\(s.results.count)")).font(.caption).foregroundStyle(.secondary)
                List(s.results) { r in
                    VStack(alignment: .leading, spacing: 1) {
                        HStack {
                            Text(r.title).bold().lineLimit(1)
                            if !r.kind.isEmpty { Text(r.kind).font(.caption2).foregroundStyle(.secondary) }
                        }
                        if !r.detail.isEmpty { Text(r.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { go(r) }
                }
                .frame(height: min(CGFloat(s.results.count) * 46 + 8, 340))
            }
            Text("Search by OpenStreetMap (Nominatim): the search text is sent to that service.").font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(width: 420)
        .onAppear { focused = true }
    }

    private func run() { s.search { go($0) } }
    private func go(_ r: PlaceResult) { model.showPlace(r); close() }
}
