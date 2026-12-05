import SwiftUI
import AppKit
import BCCore

/// General facts about one track file, for the "Info …" window.
struct TrackInfo {
    var name = "", path = ""
    var fileSize = 0, points = 0
    var fileDate: Date?, trackDate: Date?, trackEnd: Date?
    var profile: Profile
    /// Share of the time (0…1) for "below zone 1" and zones 1 … 5.
    var zoneShare = [Double](repeating: 0, count: 6)
    var maxHR = 190.0

    init?(url: URL) {
        guard let doc = GPXDocument.parse(url) else { return nil }
        name = url.lastPathComponent
        path = url.deletingLastPathComponent().path
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        fileSize = (attrs?[.size] as? Int) ?? 0
        fileDate = attrs?[.modificationDate] as? Date
        points = doc.pointCount
        profile = doc.profile()
        if let t = profile.time.first(where: { $0.isFinite }) { trackDate = Date(timeIntervalSince1970: t) }
        if let t = profile.time.last(where: { $0.isFinite }) { trackEnd = Date(timeIntervalSince1970: t) }
        maxHR = HRZone.maxHR
        let p = profile
        if p.hasHeartRate, p.hr.count == p.dist.count, p.dist.count > 1 {
            var total = 0.0
            for i in 0..<(p.dist.count - 1) {
                // the share of the time (gaps of more than 3 minutes, e.g. a pause with the recording stopped, do not count);
                // without time stamps the length stands in
                var d = p.dist[i + 1] - p.dist[i]
                if p.time.count == p.dist.count, p.time[i].isFinite, p.time[i + 1].isFinite { d = p.time[i + 1] - p.time[i]; if d > 180 { d = 0 } }
                guard d > 0 else { continue }
                let hr = p.hr[i] > 0 ? p.hr[i] : p.hr[i + 1]
                guard hr > 0 else { continue }
                zoneShare[HRZone.zone(hr, max: maxHR) ?? 0] += d
                total += d
            }
            if total > 0 { zoneShare = zoneShare.map { $0 / total } }
        }
    }

    static func stats(_ v: [Double]) -> (min: Double, avg: Double, max: Double)? {
        let a = v.filter { $0.isFinite && $0 > 0 }
        guard !a.isEmpty else { return nil }
        return (a.min()!, a.reduce(0, +) / Double(a.count), a.max()!)
    }
}

@MainActor
enum TrackInfoWindow {
    private static var windows: [String: NSWindow] = [:]

    static func show(path: String) {
        if let w = windows[path], w.isVisible { w.makeKeyAndOrderFront(nil); return }
        let url = URL(fileURLWithPath: path)
        Task {
            let info = await Task.detached(priority: .userInitiated) { TrackInfo(url: url) }.value
            guard let info else { return }
            let w = InfoWindow()
            let host = NSHostingController(rootView: TrackInfoView(info: info, close: { [weak w] in w?.close() }))
            w.contentViewController = host
            w.title = L("info.title")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            windows[path] = w
            w.makeKeyAndOrderFront(nil)
        }
    }

    final class InfoWindow: NSWindow {
        override func cancelOperation(_ sender: Any?) { close() }          // ESC
    }
}

struct TrackInfoView: View {
    let info: TrackInfo
    let close: () -> Void

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).lineLimit(1).fixedSize().frame(minWidth: 100, alignment: .trailing).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled).lineLimit(1).fixedSize().gridColumnAlignment(.leading)
        }
    }
    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) { content() }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
    private func date(_ d: Date?, time: Bool) -> String {
        d.map { $0.formatted(date: .long, time: time ? .standard : .omitted) } ?? "–"
    }
    private func km(_ m: Double) -> String { m >= 100_000 ? String(format: "%.0f km", m / 1000) : String(format: "%.2f km", m / 1000) }

    var body: some View {
        let p = info.profile
        let pw = TrackInfo.stats(p.power), cd = TrackInfo.stats(p.cad), hr = TrackInfo.stats(p.hr)
        let mx = info.maxHR
        VStack(alignment: .leading, spacing: 14) {
            section(L("info.file")) {
                row(L("info.name"), info.name)
                row(L("info.path"), info.path)
                row(L("info.size"), String(format: "%.1f kB", Double(info.fileSize) / 1000))
                row(L("info.fileDate"), date(info.fileDate, time: true))
            }
            Divider()
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    section(L("info.track")) {
                        row(L("info.trackDate"), date(info.trackDate, time: true))
                        row(L("info.trackEnd"), date(info.trackEnd, time: true))
                        row(L("info.points"), "\(info.points)")
                        row(L("info.length"), km(p.totalDistance))
                    }
                    if p.hasElevation {
                        section(L("Elevation")) {
                            row(L("info.ascDesc"), String(format: "%.0f %@ / %.0f %@", p.ascent, L("info.hm"), p.descent, L("info.hm")))
                            row(L("info.lowHigh"), String(format: "%.0f m / %.0f m", p.minEle, p.maxEle))
                        }
                    }
                    if p.hasSpeed {
                        section(L("info.speed")) {
                            row(L("info.avg"), String(format: "%.1f km/h", p.avgSpeed))
                            row(L("info.max"), String(format: "%.1f km/h", p.maxSpeed))
                        }
                    }
                    if let pw {
                        section(L("info.power")) {
                            row(L("info.avg"), String(format: "%.0f W", pw.avg))
                            row(L("info.max"), String(format: "%.0f W", pw.max))
                        }
                    }
                    if let cd {
                        section(L("info.cadence")) {
                            row(L("info.avg"), String(format: "%.0f rpm", cd.avg))
                            row(L("info.max"), String(format: "%.0f rpm", cd.max))
                        }
                    }
                }
                if let hr {
                    VStack(alignment: .leading, spacing: 14) {
                        section(L("Heart rate")) {
                            row(L("info.min"), String(format: "%.0f bpm", hr.min))
                            row(L("info.avg"), String(format: "%.0f bpm", hr.avg))
                            row(L("info.max"), String(format: "%.0f bpm", hr.max))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("Heart rate zones")).font(.headline)
                            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                                ForEach(0..<6, id: \.self) { z in
                                    GridRow {
                                        Circle().fill(HRZone.color(z)).frame(width: 9, height: 9)
                                        Text(z == 0 ? "< Z1" : "Z\(z)").lineLimit(1).fixedSize().gridColumnAlignment(.leading)
                                        Text(z == 0 ? "< \(Int((0.5 * mx).rounded())) bpm" : "\(Int((Double(z + 4) / 10 * mx).rounded()))–\(z == 5 ? Int(mx) : Int((Double(z + 5) / 10 * mx).rounded()) - 1) bpm")
                                            .foregroundStyle(.secondary).font(.caption).lineLimit(1).fixedSize().gridColumnAlignment(.leading)
                                        ZStack(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.15)).frame(width: 90, height: 8)
                                            RoundedRectangle(cornerRadius: 2).fill(HRZone.color(z)).frame(width: 90 * info.zoneShare[z], height: 8)
                                        }
                                        Text(String(format: "%.1f %%", info.zoneShare[z] * 100)).monospacedDigit().lineLimit(1).fixedSize().gridColumnAlignment(.trailing)
                                    }
                                }
                            }
                            Text(String(format: L("info.maxHRNote"), Int(mx))).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            HStack { Spacer(); Button(L("OK")) { close() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(minWidth: 700)
        .fixedSize(horizontal: false, vertical: true)
    }
}
