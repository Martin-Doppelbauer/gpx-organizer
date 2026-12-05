import SwiftUI
import AppKit
import SceneKit
import AVFoundation
import BCCore
import UniformTypeIdentifiers

// Export of a 3D video (MP4): a point drives along the selected route, the camera follows it.

// MARK: the options (kept between runs)

@MainActor
final class VideoOptions: ObservableObject {
    static let shared = VideoOptions()
    private let d = UserDefaults.standard

    private func pick<T: RawRepresentable>(_ key: String, _ def: T) -> T where T.RawValue == String { d.string(forKey: key).flatMap { T(rawValue: $0) } ?? def }
    private func save(_ key: String, _ v: String) { d.set(v, forKey: key) }

    @Published var format: VideoFormat { didSet { save("video.format", format.rawValue) } }
    @Published var resolution: VideoResolution { didSet { d.set(resolution.rawValue, forKey: "video.resolution") } }
    @Published var fps: Int { didSet { d.set(fps, forKey: "video.fps") } }
    @Published var distance: VideoDistance { didSet { save("video.distance", distance.rawValue) } }
    @Published var angle: VideoAngle { didSet { save("video.angle", angle.rawValue) } }
    @Published var turn: VideoTurn { didSet { save("video.turn", turn.rawValue) } }
    @Published var overviewStart: VideoOverview { didSet { save("video.ovStart", overviewStart.rawValue) } }
    @Published var overviewEnd: VideoOverview { didSet { save("video.ovEnd", overviewEnd.rawValue) } }
    /// The route duration as typed (not stored: it depends on the route) and the route it was set for.
    @Published var durationText = ""
    @Published var durationFile: String?
    @Published var avatar: VideoAvatar { didSet { save("video.avatar", avatar.rawValue) } }
    @Published var avatarSize: VideoAvatarSize { didSet { save("video.avatarSize", avatarSize.rawValue) } }
    @Published var sunStart: VideoSun { didSet {
        save("video.sunStart", sunStart.rawValue)
        if sunStart == .diffuse { if sunEnd != .diffuse { sunEnd = .diffuse } } else if sunEnd.order < sunStart.order { sunEnd = sunStart }
    } }
    @Published var sunEnd: VideoSun { didSet {
        save("video.sunEnd", sunEnd.rawValue)
        if sunStart == .diffuse { if sunEnd != .diffuse { sunEnd = .diffuse } } else if sunEnd.order < sunStart.order { sunEnd = sunStart }
    } }
    @Published var cloudStart: VideoCloud { didSet { save("video.cloudStart", cloudStart.rawValue) } }
    @Published var cloudEnd: VideoCloud { didSet { save("video.cloudEnd", cloudEnd.rawValue) } }
    @Published var guidance: VideoGuidance { didSet { save("video.guidance", guidance.rawValue) } }
    @Published var track: VideoTrack { didSet { save("video.track", track.rawValue) } }
    @Published var orientation: VideoOrientation { didSet { save("video.orientation", orientation.rawValue) } }
    @Published var quality: VideoQuality { didSet { save("video.quality", quality.rawValue) } }
    @Published var avatarColor: VideoColor { didSet { save("video.avatarColor", avatarColor.rawValue) } }

    init() {
        format = VideoOptions.read("video.format", .landscape)
        resolution = VideoResolution(rawValue: UserDefaults.standard.integer(forKey: "video.resolution")) ?? .p1080
        let f = UserDefaults.standard.integer(forKey: "video.fps")
        fps = [24, 25, 30, 50, 60].contains(f) ? f : 30
        distance = VideoOptions.read("video.distance", .normal)
        angle = VideoOptions.read("video.angle", .normal)
        turn = VideoOptions.read("video.turn", .normal)
        overviewStart = VideoOptions.read("video.ovStart", .heading)
        overviewEnd = VideoOptions.read("video.ovEnd", .heading)
        avatar = VideoOptions.read("video.avatar", .carSedan)
        avatarColor = VideoOptions.read("video.avatarColor", .red)
        quality = VideoOptions.read("video.quality", .final)
        orientation = VideoOptions.read("video.orientation", .heading)
        guidance = VideoOptions.read("video.guidance", .drone)
        track = VideoOptions.read("video.track", .always)
        sunStart = VideoOptions.read("video.sunStart", .diffuse)
        sunEnd = VideoOptions.read("video.sunEnd", .diffuse)
        cloudStart = VideoOptions.read("video.cloudStart", .clear)
        cloudEnd = VideoOptions.read("video.cloudEnd", .clear)
        avatarSize = VideoOptions.read("video.avatarSize", .normal)
    }

    private static func read<T: RawRepresentable>(_ key: String, _ def: T) -> T where T.RawValue == String {
        UserDefaults.standard.string(forKey: key).flatMap { T(rawValue: $0) } ?? def
    }

    var settings: VideoSettings {
        VideoSettings(format: format, resolution: resolution, fps: quality == .preview ? 24 : fps, distance: distance, angle: angle, turn: turn,
                      overviewStart: overviewStart, overviewEnd: overviewEnd, avatar: avatar, avatarColor: avatarColor, avatarSize: avatarSize, quality: quality, orientation: orientation, guidance: guidance, track: track, sunStart: sunStart, sunEnd: sunEnd, cloudStart: cloudStart, cloudEnd: cloudEnd)
    }
}

// MARK: the exporter

@MainActor
final class VideoExporter: ObservableObject {
    static let shared = VideoExporter()
    @Published var running = false
    @Published var progress = 0.0
    @Published var message = ""
    @Published var finished: URL?
    private var cancelRequested = false

    func cancel() { cancelRequested = true; if running { message = L("Cancelling …") } }

    func export(file: GPXFile, tracks: [TrackInput], markers: [MarkerInput], settings s0: VideoSettings, spec spec0: TerrainTextureSpec, to url: URL) async {
        guard !running else { return }
        // "Very high" needs the aerial photograph; without it the film is made in "High"
        var s = s0, spec = spec0
        if s.quality == .ultra && spec.imagery == nil { s.quality = .final }
        spec.enhance = s.quality == .ultra
        running = true; cancelRequested = false; finished = nil; progress = 0
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "3D video export")
        defer { ProcessInfo.processInfo.endActivity(activity); running = false }

        guard let path = RoutePath(file: file) else { message = L("The route is too short for a film."); return }
        message = L("Preparing …")
        let plan = VideoPlan(path: path, settings: s)
        let size = s.size
        let w = Int(size.width), h = Int(size.height)

        // the scene: the same terrain as in the 3D view, but nobody sees it; this program takes the pictures
        let ctl = Scene3DController()
        let view = Scene3DView(frame: CGRect(origin: .zero, size: size), options: nil)
        view.setUp(ctl)
        view.exportSetUp(size: size, fov: s.fov, final: s.quality.isHigh)
        view.sourcesChanged(spec)
        view.tracksChanged(tracks)                                        // all routes of the normal view, the film's route emphasised
        view.markersChanged(markers, key: "video")                        // and the markers (no photos)
        view.exportSetAvatar(s.avatar.makeNode(color: s.avatarColor))
        let avatarSize = s.avatarMeters(base: plan.baseDistance)
        // the drone pilot plans the whole flight in advance, with the landscape around the route
        var shots: [DroneShot]?
        if s.guidance == .drone {
            message = L("Planning the camera flight …")
            let ground = await DronePilot.ground(path: path, margin: 1.7 * plan.baseDistance + 300)
            let poses = plan.poses, fps = s.fps, north = s.orientation == .north
            shots = await Task.detached(priority: .userInitiated) {
                DronePilot.plan(poses: poses, path: path, fps: fps, lockNorth: north, avatarSize: avatarSize, ground: ground)
            }.value
        }
        if s.quality.isHigh {
            // the whole film gets one big terrain with the best picture; all tiles of the fine patch are loaded before the first picture
            let minX = path.xs.min()!, maxX = path.xs.max()!, minZ = path.zs.min()!, maxZ = path.zs.max()!
            let routeHalf = max(maxX - minX, maxZ - minZ) / 2
            let margin = min(120_000, max(25_000, 60 * plan.baseDistance))
            let c = path.mercator(x: (minX + maxX) / 2, z: (minZ + maxZ) / 2)
            let rectMargin = min(30_000, max(5_000, 6 * plan.baseDistance))
            view.exportUseStaticTerrain(cmx: c.mx, cmy: c.my, half: (routeHalf + margin) / path.k,
                                        rectCmx: c.mx, rectCmy: c.my, rectHalfM: routeHalf + rectMargin,
                                        nearHalfM: max(600, 2 * plan.baseDistance), midHalfM: min(16_000, max(4_000, 8 * plan.baseDistance)), ultra: s.quality == .ultra)
            var centers: [(mx: Double, my: Double)] = []
            let stepM = max(50, plan.baseDistance * 0.5)
            var sPos = 0.0
            while sPos <= path.length { let q = path.position(at: sPos); centers.append(path.mercator(x: q.x, z: q.z)); sPos += stepM }
            let e = path.position(at: path.length); centers.append(path.mercator(x: e.x, z: e.z))
            message = L("Loading map tiles …")
            await view.exportPrefetch(centers: centers, progress: { [weak self] f in self?.message = L("Loading map tiles …") + String(format: " %.0f %%", f * 100) }, stop: { [weak self] in self?.cancelRequested ?? true })
            message = L("Building the terrain …")
        }
        var pitchSmooth = 0.0
        defer { view.shutDown() }

        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { message = L("The file could not be written."); return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: s.bitrate, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                              AVVideoExpectedSourceFrameRateKey: s.fps, AVVideoMaxKeyFrameIntervalKey: s.fps * 2]])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        guard writer.startWriting() else { message = L("The file could not be written."); return }
        writer.startSession(atSourceTime: .zero)

        let total = plan.frameCount
        let useWeather = s.quality.isHigh && (s.sunStart != .diffuse || s.cloudStart != .clear || s.cloudEnd != .clear)
        let fov = s.fov
        _ = fov
        var groundSmooth: Double?
        var lift = 0.0
        var needSm: Double?
        let dt = 1.0 / Double(s.fps)
        var lastFrameTime = Date()
        var secondsPerFrame = 0.0                   // moving average of the time one picture takes (the first ones are slower: tiles load)
        var shownLeft = Double.infinity             // the remaining time as shown: steps of 30 s, rising again only by a clear margin
        let o = path.origin, k = path.k

        for f in 0..<total {
            if cancelRequested { break }
            let p = plan.poses[f]
            let eye: (mx: Double, my: Double), tgt: (mx: Double, my: Double)
            var eyeY: Double, ty: Double
            if let q = shots?[f] {
                // the drone: the planned flight; it only climbs when the drawn landscape under it and just in front of it is higher than
                // the one of the plan
                tgt = path.mercator(x: q.target.x, z: q.target.z)
                ctl.mx = tgt.mx; ctl.my = tgt.my; ctl.distance = q.dist
                await view.exportEnsureLoaded(stop: { [weak self] in self?.cancelRequested ?? true })
                eye = path.mercator(x: q.eye.x, z: q.eye.z)
                ty = q.target.y
                let clear = max(12, 0.07 * q.dist)
                var need = view.groundHeight(mx: eye.mx, my: eye.my) + clear
                for fr in [0.06, 0.12, 0.18, 0.24] {
                    let g = view.groundHeight(mx: eye.mx + (tgt.mx - eye.mx) * fr, my: eye.my + (tgt.my - eye.my) * fr) + 0.5 * clear * (1 - fr)
                    need = max(need, (g - fr * ty) / (1 - fr))
                }
                needSm = needSm.map { $0 + (need - $0) * (1 - exp(-dt / (need > $0 ? 0.35 : 1.5))) } ?? need
                eyeY = max(q.eye.y, needSm! - 0.6 * clear)
            } else {
                tgt = path.mercator(x: p.tx, z: p.tz)
                ctl.mx = tgt.mx; ctl.my = tgt.my; ctl.distance = p.dist
                await view.exportEnsureLoaded(stop: { [weak self] in self?.cancelRequested ?? true })
                // the target point stands on the ground; its height is followed with a delay
                let gNow = view.groundHeight(mx: tgt.mx, my: tgt.my)
                groundSmooth = groundSmooth.map { $0 + (gNow - $0) * (1 - exp(-dt / 2.5)) } ?? gNow
                ty = groundSmooth!
                let hx = sin(p.az), hz = -cos(p.az)
                let back = p.dist * sin(p.tilt), up = p.dist * cos(p.tilt)
                eye = path.mercator(x: p.tx - hx * back, z: p.tz - hz * back)
                let baseY = ty + up
                // the camera does not touch the mountains: above the ground below it, and the line of sight to the target is free
                let clear = max(12, 0.07 * p.dist)
                var need = view.groundHeight(mx: eye.mx, my: eye.my) + clear
                // (the required clearance shrinks towards the target, which stands on the ground; the last part is not examined,
                //  otherwise small unevenness of the ground would be multiplied up to tenfold)
                for fr in stride(from: 0.12, through: 0.75, by: 0.13) {
                    let mx = eye.mx + (tgt.mx - eye.mx) * fr, my = eye.my + (tgt.my - eye.my) * fr
                    let g = view.groundHeight(mx: mx, my: my) + 0.5 * clear * (1 - fr)
                    need = max(need, (g - fr * ty) / (1 - fr))
                }
                // only the part of the height that avoids the terrain is smoothed: rising in about 1 s, sinking in about 3 s
                let wanted = max(0, need - baseY)
                lift += (wanted - lift) * (1 - exp(-dt / (wanted > lift ? 1.0 : 3.0)))
                eyeY = max(baseY + lift, need - 0.6 * clear)
            }
            view.exportPlaceCamera(eye: (eye.mx, eye.my, eyeY), target: (tgt.mx, tgt.my, ty))
            if s.track == .builds { view.exportSetTrackProgress(p.progress) }
            // sun, sky, clouds, fog: only in the quality "High" and when something other than the plain light was chosen
            var rainAmount = 0.0, fogVeil = 0.0
            var fogColor = CGColor(gray: 0.85, alpha: 1)
            if useWeather {
                let light = VideoLighting.state(sunStart: s.sunStart, sunEnd: s.sunEnd, cloudStart: s.cloudStart, cloudEnd: s.cloudEnd, t: p.progress)
                view.exportSetLighting(light)
                rainAmount = light.rain
                fogVeil = light.fog
                let hz = VideoSkyRenderer.colors(light).horizon
                fogColor = CGColor(red: CGFloat(hz.x), green: CGFloat(hz.y), blue: CGFloat(hz.z), alpha: 1)
            }
            // the figure stands on the ground, looks along the route and follows the slope
            let av = path.mercator(x: p.avatar.x, z: p.avatar.z)
            let step = avatarSize * 0.45
            let fx = av.mx + sin(p.avatarAz) * step / k, fy = av.my - cos(p.avatarAz) * step / k
            let bx = av.mx - sin(p.avatarAz) * step / k, by = av.my + cos(p.avatarAz) * step / k
            let slope = (view.groundHeight(mx: fx, my: fy) - view.groundHeight(mx: bx, my: by)) * ctl.exaggeration / (2 * step)
            pitchSmooth += (max(-0.6, min(0.6, atan(slope))) - pitchSmooth) * (1 - exp(-dt / 0.25))
            view.exportPlaceAvatar(mx: av.mx, my: av.my, az: p.avatarAz, pitch: pitchSmooth, size: avatarSize)
            view.exportFaceMarkers()
            _ = (o, k)

            guard let cg = view.exportSnapshot(size: size, time: Double(f) * dt) else { continue }
            while !input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 5_000_000) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let buf = pb else { break }
            CVPixelBufferLockBaseAddress(buf, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buf),
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                if fogVeil > 0.01 {                                  // a light veil over the whole picture
                    ctx.setFillColor(fogColor.copy(alpha: CGFloat(0.22 * fogVeil)) ?? fogColor)
                    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                }
                VideoRain.draw(in: ctx, width: w, height: h, amount: rainAmount, frame: f)
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            adaptor.append(buf, withPresentationTime: CMTime(value: Int64(f), timescale: Int32(s.fps)))

            progress = Double(f + 1) / Double(total)
            let now = Date()
            let took = now.timeIntervalSince(lastFrameTime); lastFrameTime = now
            secondsPerFrame = f == 0 ? took : secondsPerFrame + (took - secondsPerFrame) * max(0.04, 1 / Double(f + 1))
            let left = secondsPerFrame * Double(total - f - 1)
            let stepped = (left / 30).rounded(.up) * 30                      // 30, 60, 90 … ("30" means: less than 30 s)
            if stepped < shownLeft || stepped >= shownLeft + 60 { shownLeft = stepped }
            message = f < 20 ? L("Frame %d of %d", f + 1, total)          // the first pictures say nothing yet (tiles load)
                : shownLeft <= 30 ? L("Frame %d of %d – less than 30 s left", f + 1, total)
                                      : L("Frame %d of %d – about %@ left", f + 1, total, Self.duration(shownLeft))
            try? await Task.sleep(nanoseconds: 1_000_000)          // lets the window draw the progress
        }

        if cancelRequested {
            input.markAsFinished()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            message = L("Cancelled.")
            return
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status == .completed { finished = url; message = L("The film is ready."); progress = 1 }
        else { message = L("The file could not be written.") + " " + (writer.error?.localizedDescription ?? "") }
    }

    static func duration(_ seconds: Double) -> String {
        let t = Int(seconds.rounded())
        return t >= 3600 ? String(format: "%d:%02d h", t / 3600, (t % 3600) / 60) : (t >= 60 ? String(format: "%d:%02d min", t / 60, t % 60) : "\(t) s")
    }
}

// MARK: the window

@MainActor
enum VideoExportWindow {
    private static var window: NSWindow?
    private static var closer: WindowCloser?

    static func show(model: AppModel) {
        window?.close()
        let host = NSHostingController(rootView: VideoExportView(model: model))
        let w = EscapeWindow(contentViewController: host)
        w.title = L("Export Video")
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        let c = WindowCloser()
        w.delegate = c
        closer = c
        window = w
        w.center()
        w.makeKeyAndOrderFront(nil)
    }

    /// A window that closes with the ESC key.
    final class EscapeWindow: NSWindow {
        override func cancelOperation(_ sender: Any?) { close() }
    }

    final class WindowCloser: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) { MainActor.assumeIsolated { VideoExporter.shared.cancel() } }
    }
}

struct VideoExportView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var o = VideoOptions.shared
    @ObservedObject private var ex = VideoExporter.shared

    private var file: GPXFile? { model.foreground.flatMap { $0.isWaypointFile ? nil : $0 } }
    private var path: RoutePath? { file.flatMap { RoutePath(file: $0) } }

    private let controlWidth: CGFloat = 190

    /// The route duration as typed (whole seconds); reset to the suggestion when another route is selected.
    @FocusState private var durationFocus: Bool

    private var minDuration: Double { path.map { VideoPlan.minDuration(length: $0.length) } ?? 1 }
    /// The typed value, but never below the minimum (while typing it is only used, not corrected).
    private var duration: Double {
        guard let p = path else { return 30 }
        return max(VideoPlan.minDuration(length: p.length), Double(o.durationText.trimmingCharacters(in: .whitespaces)) ?? VideoPlan.defaultDuration(length: p.length))
    }
    private var currentSettings: VideoSettings { var s = o.settings; s.duration = duration; return s }
    private func resetDuration() {
        o.durationFile = file?.id
        o.durationText = path.map { String(Int(VideoPlan.defaultDuration(length: $0.length))) } ?? ""
    }
    /// Invalid or too short entries are replaced: by the suggestion (no number) or by the minimum.
    private func commitDuration() { o.durationText = String(Int(duration.rounded())) }

    /// One row: the title (right-aligned), a pop-up of equal width, and room for a picture; all rows share the same columns.
    /// Captions above the two fields of a row for the start and the end of the route.
    private func pairHeader() -> some View {
        GridRow {
            Color.clear.frame(height: 12)
            HStack(spacing: 12) {
                Text(L("Route start")).font(.caption).foregroundStyle(.secondary).frame(width: pairWidth, alignment: .leading)
                Text(L("Route end")).font(.caption).foregroundStyle(.secondary).frame(width: pairWidth, alignment: .leading)
            }.gridCellColumns(2)
        }
    }

    private var pairWidth: CGFloat { 160 }

    /// One row with two pop-ups side by side (value at the start and at the end of the route).
    private func pairPicker<T: Hashable>(_ title: String, _ a: Binding<T>, _ b: Binding<T>, _ items: [T], _ text: @escaping (T) -> String,
                                         enabled: Bool, endEnabled: Bool, endDisabled: @escaping (T) -> Bool) -> some View {
        GridRow {
            Text(title).lineLimit(1).fixedSize().gridColumnAlignment(.trailing)
            HStack(spacing: 12) {
                FixedPopUp(items: items.map(text), selected: items.firstIndex(of: a.wrappedValue) ?? 0, width: pairWidth, enabled: enabled) { i in
                    if items.indices.contains(i) { a.wrappedValue = items[i] }
                }
                .frame(width: pairWidth).disabled(!enabled)
                FixedPopUp(items: items.map(text), selected: items.firstIndex(of: b.wrappedValue) ?? 0, width: pairWidth, enabled: endEnabled,
                           disabledItems: Set(items.indices.filter { endDisabled(items[$0]) })) { i in
                    if items.indices.contains(i) { b.wrappedValue = items[i] }
                }
                .frame(width: pairWidth).disabled(!endEnabled)
            }.gridCellColumns(2)
        }
    }

    private func picker<T: Hashable>(_ title: String, _ sel: Binding<T>, _ items: [T], _ text: @escaping (T) -> String, extra: AnyView? = nil, enabled: Bool = true, disabledItems: Set<Int> = [], help: String? = nil) -> some View {
        GridRow {
            Text(title).lineLimit(1).fixedSize().gridColumnAlignment(.trailing)
            FixedPopUp(items: items.map(text), selected: items.firstIndex(of: sel.wrappedValue) ?? 0, width: controlWidth, enabled: enabled, disabledItems: disabledItems) { i in
                if items.indices.contains(i) { sel.wrappedValue = items[i] }
            }
            .frame(width: controlWidth)
            .disabled(!enabled)
            .help(help ?? "")
            (extra ?? AnyView(Color.clear)).frame(width: 72, height: 24)
        }
    }

    var body: some View {
        let s = currentSettings
        VStack(spacing: 12) {
            VStack(spacing: 2) {
                if let f = file, let p = path {
                    Text(f.url.deletingPathExtension().lastPathComponent).font(.headline)
                    Text(String(format: "%.1f km", p.length / 1000) + " – " + L("Film length: about %@", VideoExporter.duration(VideoPlan.estimate(path: p, s))))
                        .foregroundStyle(.secondary)
                } else {
                    Text(L("Select a route first: the film follows the selected route.")).foregroundStyle(.orange)
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                picker(L("Format"), $o.format, VideoFormat.allCases) { $0.title }
                picker(L("Quality"), $o.quality, VideoQuality.allCases, { $0.title }, disabledItems: model.activeImagery == nil ? [2] : [])
                // the preview is always 480p with 24 frames per second: both fields are fixed then
                picker(L("Resolution"), $o.resolution, VideoResolution.allCases, { r in
                    var t = s; t.resolution = r; t.quality = .final
                    return "\(r.title)  (\(Int(t.size.width)) × \(Int(t.size.height)))"
                }, enabled: o.quality.isHigh)
                picker(L("Frame rate"), o.quality.isHigh ? $o.fps : .constant(24), [24, 25, 30, 50, 60], { "\($0)p" }, enabled: o.quality.isHigh)
                Divider().padding(.vertical, 6).gridCellColumns(3)
                pairHeader()
                pairPicker(L("Sun position"), $o.sunStart, $o.sunEnd, VideoSun.allCases, { $0.title }, enabled: o.quality.isHigh,
                           endEnabled: o.quality.isHigh && o.sunStart != .diffuse,
                           endDisabled: { s in o.sunStart == .diffuse ? s != .diffuse : s.order < o.sunStart.order })
                pairPicker(L("Clouds"), $o.cloudStart, $o.cloudEnd, VideoCloud.allCases, { $0.title }, enabled: o.quality.isHigh,
                           endEnabled: o.quality.isHigh, endDisabled: { _ in false })
                Divider().padding(.vertical, 6).gridCellColumns(3)
                GridRow {
                    Text(L("Driving time")).lineLimit(1).fixedSize().gridColumnAlignment(.trailing)
                    HStack(spacing: 6) {
                        TextField("", text: $o.durationText)
                            .multilineTextAlignment(.trailing).frame(width: 64)
                            .focused($durationFocus)
                            .onSubmit { commitDuration() }
                            .onChange(of: durationFocus) { if !durationFocus { commitDuration() } }
                        Text(L("s")).foregroundStyle(.secondary)
                        Text(L("at least %d s", Int(minDuration))).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .frame(width: controlWidth)
                    .disabled(path == nil)
                    .help(L("How long the figure drives, in seconds. At least the route length in km divided by 10 s; the suggestion is half the length in km, rounded down to whole tens."))
                    Color.clear.frame(width: 72, height: 24)
                }
                picker(L("Camera guidance"), $o.guidance, VideoGuidance.allCases) { $0.title }
                picker(L("Camera distance"), $o.distance, VideoDistance.allCases) { $0.title }
                picker(L("Camera angle"), $o.angle, VideoAngle.allCases) { $0.title }
                picker(L("Camera orientation"), $o.orientation, VideoOrientation.allCases) { $0.title }
                picker(L("Map rotation speed"), $o.turn, VideoTurn.allCases, { $0.title }, enabled: o.orientation == .heading,
                       help: L("Only available with the camera orientation “Direction of travel”: with “North up” the map does not turn."))
                picker(L("Overview at the start"), $o.overviewStart, VideoOverview.allCases) { $0.title }
                picker(L("Overview at the end"), $o.overviewEnd, VideoOverview.allCases) { $0.title }
                Divider().padding(.vertical, 6).gridCellColumns(3)
                picker(L("Track"), $o.track, VideoTrack.allCases) { $0.title }
                picker(L("Avatar"), $o.avatar, VideoAvatar.allCases, { $0.title },
                       extra: AnyView(Group { if let img = o.avatar.preview(color: o.avatarColor) {
                    let k: CGFloat = 64                                    // the preview is always shown as for the size "Large"
                    Image(decorative: img, scale: 2).resizable().scaledToFit().frame(width: k, height: k)
                        .frame(width: 72, height: 72)
                } }))
                picker(L("Colour"), $o.avatarColor, VideoColor.allCases) { $0.title }
                picker(L("Size"), $o.avatarSize, VideoAvatarSize.allCases) { $0.title }
            }
            .frame(maxWidth: .infinity)
            Divider()
            if ex.running {
                ProgressView(value: ex.progress)
                Text(ex.message).font(.caption).foregroundStyle(.secondary)
                HStack { Spacer(); Button(L("Cancel")) { ex.cancel() } }
            } else {
                if !ex.message.isEmpty { Text(ex.message).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    if let url = ex.finished { Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
                    Spacer()
                    Button(L("Export …")) { startExport() }.keyboardShortcut(.defaultAction).disabled(file == nil || path == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 620)
        .onAppear { resetDuration() }
        .onChange(of: file?.id) { resetDuration() }
    }

    private func startExport() {
        guard let f = file else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = f.url.deletingPathExtension().lastPathComponent + ".mp4"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let spec = TerrainTextureSpec(tile: model.selectedTileSource, imagery: model.activeImagery, alpha: model.aerialOpacity,
                                      map: model.selectedTileSource == nil ? model.selectedMap : nil)
        // all routes of the normal view (the film's route emphasised) and the markers; no photos
        let tracks = model.tracks.filter { !(o.track == .hidden && $0.id == f.id) }.map { t in TrackInput(file: t, color: model.styles[t.id]?.cgColor ?? t.color, selected: t.id == f.id, width: (model.styles[t.id]?.width ?? 3.2) / 3.2) }
        let markers = Scene3DContainer.markerInputs(model).list
        let settings = currentSettings
        Task { await VideoExporter.shared.export(file: f, tracks: tracks, markers: markers, settings: settings, spec: spec, to: url) }
    }
}

/// A pop-up button of a fixed width (SwiftUI's pickers shrink to their text).
struct FixedPopUp: NSViewRepresentable {
    var items: [String]
    var selected: Int
    var width: CGFloat
    var enabled = true
    var disabledItems: Set<Int> = []
    var onSelect: (Int) -> Void

    final class Coordinator: NSObject {
        var onSelect: (Int) -> Void = { _ in }
        @objc func changed(_ sender: NSPopUpButton) { onSelect(sender.indexOfSelectedItem) }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.target = context.coordinator; b.action = #selector(Coordinator.changed(_:))
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: width).isActive = true
        return b
    }

    func updateNSView(_ b: NSPopUpButton, context: Context) {
        context.coordinator.onSelect = onSelect
        b.isEnabled = enabled
        if b.itemTitles != items { b.removeAllItems(); b.addItems(withTitles: items) }
        if b.indexOfSelectedItem != selected { b.selectItem(at: selected) }
        b.menu?.autoenablesItems = false
        for (i, item) in b.itemArray.enumerated() { item.isEnabled = !disabledItems.contains(i) }
    }
}
