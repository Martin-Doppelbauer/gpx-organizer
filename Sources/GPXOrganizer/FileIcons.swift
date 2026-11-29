import SwiftUI
import AppKit
import BCCore

extension AppModel {
    /// Sets (or with nil clears) the icon of the given files by writing its *name* into the GPX file
    /// (`gpxorg:icon` in the metadata). The files are the only place icons are kept; other formats cannot store one.
    func setIcon(_ idsIn: [String], _ name: String?) {
        guard let ids = convertToGPXIfNeeded(idsIn) else { return }
        var failed: [String] = []
        for id in ids {
            let url = URL(fileURLWithPath: id)
            guard url.pathExtension.lowercased() == "gpx", writeMeta(url, ["icon": name]) else { failed.append(url.lastPathComponent); continue }
            fileIcons[id] = name
            cache[id]?.iconOverride = name
            cache[id]?.embeddedIcon = name
            // a file with one marker: file icon and marker icon are the same thing, the marker takes the new icon as well
            if let f = cache[id], f.isWaypointFile, f.waypoints.count == 1, f.waypoints[0].iconID != nil, name != nil,
               dropMarkerIcon(url) { cache[id]?.waypoints[0].iconID = nil }
        }
        refreshWaypointKinds()
        applySort()                                   // the file moves to its new place in the list …
        viewRevision += 1
        if let first = ids.first(where: { !failed.contains(URL(fileURLWithPath: $0).lastPathComponent) }) {
            for delay in [0.15, 0.5] {                // … and the list scrolls so that it can be found there
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    scrollFileListToTop(first, rows: self.fileRows, offsetFraction: 0.3)
                }
            }
        }
        if !failed.isEmpty {
            let a = NSAlert()
            a.messageText = (failed.count == 1 ? L("The icon could not be stored in this file") : L("The icon could not be stored in %@ files", "\(failed.count)"))
            a.informativeText = L("Icons are stored inside GPX files only. Not changed: ") + failed.prefix(5).joined(separator: ", ") + (failed.count > 5 ? " …" : "")
            a.runModal()
        }
    }

    /// Patches values (icon, color, width) into the GPX text and keeps the modification date. Returns false if the file
    /// cannot take them (not UTF-8, unusual metadata, result would not be well-formed XML); the file is then left unchanged.
    func writeMeta(_ url: URL, _ values: [String: String?]) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        guard let patched = GPXIconTag.apply(to: text, values: values) else { return false }
        if patched == text { return true }
        let fm = FileManager.default
        let old = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard trashCopyOfOriginal(url) else { return false }
        do { try patched.writeKeepingMetadata(to: url) } catch { return false }
        if let old { try? fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        return true
    }

    /// Removes the own icon of the markers in a GPX file (they then show the icon of the file). Keeps the modification date.
    private func dropMarkerIcon(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let re = try? NSRegularExpression(pattern: "<gpxorg:micon>[^<]*</gpxorg:micon>") else { return false }
        let out = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        if out == text { return true }
        let fm = FileManager.default
        let old = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        do { try out.writeKeepingMetadata(to: url) } catch { return false }
        if let old { try? fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        return true
    }

    /// Speed limits changed: classify all loaded tracks again.
    func reclassify() {
        trackKinds = [:]
        refreshWaypointKinds()
        fileRevision += 1
    }

    func showIconPicker(for ids: [String]) { iconPickerIDs = ids; iconPickerHome = false; iconPickerOpen = true }

    /// What the file list shows for a file: symbol, tint, and whether it sits in a colored disc (waypoint files).
    func rowIcon(_ id: String) -> (name: String, color: Color, disc: Bool) {
        if let c = waypointColors[id] {
            return (waypointIcons[id] ?? "mappin", Color(red: c[0], green: c[1], blue: c[2]), true)
        }
        let kind = trackKinds[id] ?? .other
        let custom = fileIconColors[id].map { Color(red: $0[0], green: $0[1], blue: $0[2]) }
        if let o = fileIcons[id] { return (IconCatalog.symbol(for: o), custom ?? IconCatalog.color(o), false) }
        let tint: Color
        switch kind { case .planned: tint = .gray; case .hike: tint = .green; case .run: tint = .purple; case .bike: tint = .orange; case .car: tint = .indigo; case .other: tint = .teal }
        return (kind.iconName, custom ?? tint, false)
    }
}

/// Which symbol and color a waypoint marker gets. A chosen icon (or icon color) in the file wins; otherwise the Garmin symbol
/// is turned into the matching icon of the icon menu with that menu's default color (symbols that name a color keep it).
enum IconStyle {
    static func catalogID(forSymbol sym: String) -> String {
        let s = sym.lowercased()
        let table: [(String, String)] = [("city (large)", "city"), ("city (medium)", "town"), ("city", "village"), ("summit", "mountains"),
            ("parking", "parking"), ("lodge", "lodging"), ("residence", "home"), ("trail head", "hike"), ("campground", "camp"),
            ("restaurant", "restaurant"), ("shower", "spring"), ("boat ramp", "sailing"), ("park", "tree"), ("scenic", "viewpoint"),
            ("bank", "cash"), ("navaid", "radio-tower"), ("triangle", "triangle"), ("circle", "circle"), ("flag", "flag"), ("pin", "pin")]
        for (k, v) in table where s.contains(k) { return v }
        return "waypoint"
    }

    /// Default color of a menu icon as RGB.
    static func rgb(ofIcon stored: String) -> [Double]? {
        guard let e = IconCatalog.entry(stored), let c = NSColor(e.color).usingColorSpace(.sRGB) else { return nil }
        return [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
    }

    static func marker(file: GPXFile?, sym: String) -> (symbol: String, rgb: [Double]) {
        let override = file?.iconOverride
        let id = override ?? catalogID(forSymbol: sym)
        let symbol = IconCatalog.symbol(for: id)
        if let hex = file?.embeddedIconColor, let c = Waypoint.rgb(fromHex: hex) { return (symbol, c) }
        if override != nil, let c = rgb(ofIcon: id) { return (symbol, c) }
        let s = sym.lowercased()
        if ["blue", "red", "green", "yellow", "orange"].contains(where: s.contains) { return (symbol, Waypoint.rgb(forSymbol: sym)) }
        return (symbol, rgb(ofIcon: id) ?? Waypoint.rgb(forSymbol: sym))
    }
}

/// All icons the user can pick from. Each has a plain, generic name (`id`) that is what gets written into the GPX file;
/// the SF Symbol behind it is only how this app draws it (only symbols that exist on this macOS are offered).
enum IconCatalog {
    struct Entry { let id: String; let symbol: String; let label: String; let color: Color }
    static let groups: [(String, [Entry])] = [
        (L("Geography"), [
            e("mountains", "mountain.2.fill", L("Mountains"), .brown), e("hills", "mountain.2", L("Hills"), .brown),
            e("pass", "custom.mountain-pass", L("Mountain pass"), .brown),
            e("river", "water.waves", L("River"), .blue), e("waterfall", "custom.waterfall", L("Waterfall"), .blue),
            e("spring", "drop.fill", L("Spring"), .cyan), e("well", "drop.circle.fill", L("Well / water point"), .teal),
            e("lake", "humidity.fill", L("Lake"), .blue)]),
        (L("Nature"), [
            e("tree", "tree.fill", L("Tree / forest"), .green), e("nature", "leaf.fill", L("Nature"), .green), e("snow", "snowflake", L("Snow / winter"), .cyan),
            e("sun", "sun.max.fill", L("Sun"), .yellow), e("rain", "cloud.rain.fill", L("Rain"), .gray), e("fire", "flame.fill", L("Fire place"), .orange),
            e("viewpoint", "binoculars.fill", L("Viewpoint / scenic area"), .brown), e("photo", "camera.fill", L("Photo spot"), .gray),
            e("lightning", "bolt.fill", L("Lightning / power"), .yellow)]),
        (L("Places"), [
            e("waypoint", "mappin", L("Waypoint"), .red), e("pin", "pin.fill", L("Pin"), .pink), e("flag", "flag.fill", L("Flag"), .red),
            e("favorite", "star.fill", L("Favourite"), .yellow), e("heart", "heart.fill", L("Heart"), .red), e("home", "house.fill", L("Home"), .brown),
            e("city", "building.2.fill", L("City"), .orange), e("town", "building.2", L("Town"), .orange), e("village", "building", L("Village"), .yellow), e("official-building", "building.columns.fill", L("Bank / museum / official building"), .brown),
            e("camp", "tent.fill", L("Campground"), .green), e("lodging", "bed.double.fill", L("Lodging"), .purple),
            e("mountain-hut", "custom.mountain-hut", L("Mountain hut"), .brown),
            e("castle", "custom.castle", L("Castle"), .brown), e("palace", "custom.palace", L("Palace"), Color(white: 0.72)),
            e("church", "custom.church", L("Church"), .indigo), e("cathedral", "custom.cathedral", L("Cathedral"), .indigo), e("monastery", "custom.monastery", L("Monastery"), .indigo),
            e("summit-cross", "custom.summit-cross", L("Summit cross"), .indigo),
            e("radio-tower", "antenna.radiowaves.left.and.right", L("Navigation aid / radio signal"), .gray),
            e("transmitter-tower", "custom.transmitter-tower", L("Transmitter tower"), .gray),
            e("lookout-tower", "custom.lookout-tower", L("Lookout tower"), .brown), e("parking", "parkingsign", L("Parking"), .blue),
            e("fuel", "fuelpump.fill", L("Fuel station"), .orange), e("cash", "banknote", L("Cash point"), .green), e("restaurant", "fork.knife", L("Restaurant"), .orange),
            e("cafe", "cup.and.saucer.fill", L("Café"), .brown), e("shop", "cart.fill", L("Shop"), .pink), e("first-aid", "cross.case.fill", L("First aid / pharmacy"), .red),
            e("phone", "phone.fill", L("Telephone"), .green),
            e("coal-plant", "custom.coal-plant", L("Coal power plant"), .gray), e("wind-turbine", "custom.wind-turbine", L("Wind turbine"), .teal),
            e("solar-plant", "custom.solar-plant", L("Solar (PV) plant"), .blue), e("nuclear-plant", "custom.nuclear-plant", L("Nuclear power plant"), .yellow)]),
        (L("Tracks"), [
            e("planned-route", "pencil.and.ruler.fill", L("Planned route (no recorded times)"), .gray),
            e("track", "point.topleft.down.to.point.bottomright.curvepath", L("Track (kind unknown)"), .teal),
            e("hike", "figure.hiking", L("Hike"), .green), e("walk", "figure.walk", L("Walk"), .mint), e("run", "figure.run", L("Run / trail run"), .teal),
            e("mountain-bike", "figure.outdoor.cycle", L("Mountain bike ride"), .orange), e("road-bike", "bicycle", L("Road bike / cycling"), .yellow),
            e("car", "car.fill", L("Car trip"), .indigo), e("motorcycle", "motorcycle.fill", L("Motorcycle ride"), .red), e("bus", "bus.fill", L("Bus"), .blue),
            e("train", "tram.fill", L("Train / tram"), .red), e("flight", "airplane", L("Flight"), .cyan), e("sailing", "sailboat.fill", L("Sailing / boat trip"), .blue),
            e("ferry", "ferry.fill", L("Ferry"), .cyan), e("skiing", "figure.skiing.downhill", L("Skiing"), .blue), e("climbing", "figure.climbing", L("Climbing"), .brown),
            e("finish", "flag.checkered", L("Race / finish"), .primary)]),
        (L("Marks"), [
            e("circle", "circle.fill", L("Circle"), .blue), e("triangle", "triangle.fill", L("Triangle"), .green), e("square", "square.fill", L("Square"), .red),
            e("diamond", "diamond.fill", L("Diamond"), .purple), e("hexagon", "hexagon.fill", L("Hexagon"), .orange),
            e("warning", "exclamationmark.triangle.fill", L("Warning"), .yellow), e("question", "questionmark.circle.fill", L("Question"), .blue),
            e("blocked", "xmark.circle.fill", L("Blocked"), .red), e("ok", "checkmark.circle.fill", L("Done / OK"), .green),
            e("location", "location.fill", L("Location"), .blue),
            e("target", "scope", L("Target"), .red)])
    ]
    private static func e(_ id: String, _ sym: String, _ l: String, _ c: Color) -> Entry { Entry(id: id, symbol: sym, label: l, color: c) }

    static var all: [(String, [Entry])] {
        groups.map { ($0.0, $0.1.filter { CustomIcons.isCustom($0.symbol) || NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) != nil }) }
    }
    /// Looks a stored name up; older files may still hold an SF Symbol name, which is accepted too.
    static func entry(_ stored: String) -> Entry? {
        let id = stored == "shower" || stored == "shower.fill" ? "waterfall" : stored      // files written earlier used "shower"
        return groups.flatMap { $0.1 }.first { $0.id == id || $0.symbol == id }
    }
    static func symbol(for stored: String) -> String { entry(stored)?.symbol ?? stored }
    static func color(_ stored: String) -> Color { entry(stored)?.color ?? .teal }
}

final class HoverLabel: ObservableObject { @Published var entry: IconCatalog.Entry? }

/// Sheet with a matrix of colored icons; hovering shows the name at once, clicking assigns the icon to all chosen files.
struct IconPickerSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var hover = HoverLabel()
    private let cols = Array(repeating: GridItem(.fixed(46), spacing: 6), count: 8)

    private var title: String {
        if model.iconPickerHome { return L("Icon for the home point") }
        return model.iconPickerIDs.count == 1
            ? L("Icon for “%@”", "\(URL(fileURLWithPath: model.iconPickerIDs[0]).deletingPathExtension().lastPathComponent)")
            : L("Icon for all %@ selected files", "\(model.iconPickerIDs.count)")
    }

    /// The icon that all chosen files have at the moment (nil when they differ or none is set).
    private var currentID: String? {
        if model.iconPickerHome { return IconCatalog.entry(HomePoint.info?.icon ?? HomePoint.defaultIcon)?.id }
        let names = model.iconPickerIDs.map { model.fileIcons[$0].flatMap { IconCatalog.entry($0)?.id } }
        guard let first = names.first, let id = first, names.allSatisfy({ $0 == id }) else { return nil }
        return id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            ScrollViewReader { sv in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(IconCatalog.all, id: \.0) { group in
                        Text(group.0).font(.caption).foregroundStyle(.secondary)
                        LazyVGrid(columns: cols, alignment: .leading, spacing: 6) {
                            ForEach(group.1, id: \.id) { entry in
                                Button {
                                    if model.iconPickerHome { HomePoint.setIcon(entry.id); model.viewRevision += 1 } else { model.setIcon(model.iconPickerIDs, entry.id) }; dismiss()
                                } label: {
                                    IconImage(name: entry.symbol).font(.system(size: 20)).foregroundStyle(entry.color)
                                        .frame(width: 42, height: 42)
                                        .background(RoundedRectangle(cornerRadius: 8).fill(entry.id == currentID ? Color.accentColor.opacity(0.35)
                                                                                           : (hover.entry?.id == entry.id ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))))
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: entry.id == currentID ? 2.5 : 0))
                                }
                                .buttonStyle(.plain)
                                .id(entry.id)
                                .onHover { inside in
                                    if inside { hover.entry = entry } else if hover.entry?.id == entry.id { hover.entry = nil }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)        // room for the frame of the chosen icon
            }
            .onAppear { if let c = currentID { DispatchQueue.main.async { sv.scrollTo(c, anchor: .center) } } }
            }
            // instant "tooltip": no waiting time
            HStack(spacing: 8) {
                if let e = hover.entry {
                    IconImage(name: e.symbol).foregroundStyle(e.color).frame(width: 22)
                    Text(e.label).fontWeight(.medium)
                } else {
                    Text("Move the pointer over an icon to see what it means").foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(height: 26)
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
            HStack {
                Button("Automatic") { if model.iconPickerHome { HomePoint.setIcon(HomePoint.defaultIcon); model.viewRevision += 1 } else { model.setIcon(model.iconPickerIDs, nil) }; dismiss() }
                    .help("Remove the chosen icon; the app picks one from the file's contents again")
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 490, height: 520)
    }
}
