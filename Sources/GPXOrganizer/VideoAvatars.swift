import Foundation
import AppKit
import SceneKit
import simd

/// The basic colour of an avatar (the frame of the motorcycle, the shirt of the runner …); the other colours are chosen to match it.
enum VideoColor: String, CaseIterable, Identifiable {
    case white, red, blue, green, yellow, orange, brown, black, multi
    var id: String { rawValue }
    var title: String {
        switch self {
        case .white: return L("White")
        case .red: return L("Red")
        case .blue: return L("Blue")
        case .green: return L("Green")
        case .yellow: return L("Yellow")
        case .orange: return L("Orange")
        case .brown: return L("Brown")
        case .black: return L("Black")
        case .multi: return L("Colourful")
        }
    }
}

/// The colours of one avatar: the base colour, a darker (or, for dark bases, lighter) tone, a contrast colour and, for "colourful", a wild mix.
struct AvatarPalette {
    let multi: Bool
    let base: NSColor, deep: NSColor, accent: NSColor
    private static func c(_ r: Double, _ g: Double, _ b: Double) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    static let wildColors: [NSColor] = [c(0.9, 0.14, 0.12), c(0.12, 0.4, 0.95), c(1.0, 0.8, 0.08), c(0.14, 0.65, 0.28),
                                        c(0.97, 0.5, 0.08), c(0.6, 0.22, 0.82), c(0.05, 0.75, 0.8), c(0.97, 0.97, 0.97)]

    init(_ v: VideoColor) {
        multi = v == .multi
        let b: NSColor
        switch v {
        case .white: b = Self.c(0.96, 0.96, 0.97)
        case .red, .multi: b = Self.c(0.86, 0.12, 0.1)
        case .blue: b = Self.c(0.12, 0.36, 0.9)
        case .green: b = Self.c(0.12, 0.6, 0.25)
        case .yellow: b = Self.c(1.0, 0.8, 0.08)
        case .orange: b = Self.c(0.97, 0.5, 0.08)
        case .brown: b = Self.c(0.5, 0.3, 0.15)
        case .black: b = Self.c(0.1, 0.1, 0.12)
        }
        base = b
        let r = Double(b.redComponent), g = Double(b.greenComponent), bl = Double(b.blueComponent)
        let lum = 0.3 * r + 0.59 * g + 0.11 * bl
        if v == .white { deep = Self.c(0.62, 0.64, 0.68) }
        else if v == .black { deep = Self.c(0.3, 0.31, 0.35) }
        else { deep = Self.c(r * 0.6, g * 0.6, bl * 0.6) }
        accent = lum > 0.62 ? Self.c(0.12, 0.14, 0.2) : Self.c(0.96, 0.96, 0.97)
    }

    /// A part that is mixed wildly in "colourful" and has the given colour otherwise.
    func wild(_ i: Int, _ fallback: NSColor) -> NSColor { multi ? Self.wildColors[(i * 3 + 1) % Self.wildColors.count] : fallback }
    /// The main colour (in "colourful": a mixed one).
    func main(_ i: Int = 0) -> NSColor { multi ? Self.wildColors[(i * 3) % Self.wildColors.count] : base }
}

/// The figures that drive along the route in the 3D video: small 3D models (made of simple shapes), standing on the ground and
/// looking along -Z. Every model is scaled to a largest dimension of 1.
enum VideoAvatar: String, CaseIterable, Identifiable {
    case dot, dotRing, arrow, arrowSlim, carSmall, carSedan, carSUV, bus, truck, motoTouring, motoCrossover, motoNaked, bicycle, runner, hiker
    var id: String { rawValue }

    var title: String {
        switch self {
        case .dot: return L("Dot with ring")
        case .dotRing: return L("Dot")
        case .arrow: return L("Arrow")
        case .arrowSlim: return L("Arrow (slim)")
        case .carSmall: return L("Car – small car")
        case .carSedan: return L("Car – saloon")
        case .carSUV: return L("Car – SUV")
        case .bus: return L("Coach")
        case .truck: return L("Articulated lorry")
        case .motoTouring: return L("Motorcycle – touring")
        case .motoCrossover: return L("Motorcycle – crossover")
        case .motoNaked: return L("Motorcycle – naked bike")
        case .bicycle: return L("Bicycle")
        case .runner: return L("Runner")
        case .hiker: return L("Hiker")
        }
    }

    // MARK: building blocks

    private static func color(_ r: Double, _ g: Double, _ b: Double) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }

    private static func mat(_ c: NSColor, shiny: Double = 0.35, glow: Double = 0) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .blinn
        m.diffuse.contents = c
        m.specular.contents = NSColor(white: shiny, alpha: 1)
        m.shininess = 0.35
        if glow > 0 { m.emission.contents = c.withAlphaComponent(glow) }
        return m
    }

    private static func box(_ w: Double, _ h: Double, _ l: Double, chamfer: Double = 0.05, _ m: SCNMaterial, _ x: Double, _ y: Double, _ z: Double) -> SCNNode {
        let g = SCNBox(width: w, height: h, length: l, chamferRadius: chamfer)
        g.chamferSegmentCount = 3
        g.materials = [m]
        let n = SCNNode(geometry: g); n.position = SCNVector3(x, y, z); return n
    }

    private static func ball(_ r: Double, _ m: SCNMaterial, _ x: Double, _ y: Double, _ z: Double) -> SCNNode {
        let g = SCNSphere(radius: r); g.segmentCount = 28; g.materials = [m]
        let n = SCNNode(geometry: g); n.position = SCNVector3(x, y, z); return n
    }

    /// A wheel: its axis points to the sides (X).
    private static func wheel(radius: Double, width: Double, tire: SCNMaterial, rim: SCNMaterial, _ x: Double, _ y: Double, _ z: Double) -> SCNNode {
        let n = SCNNode(); n.position = SCNVector3(x, y, z); n.eulerAngles.z = .pi / 2
        let t = SCNCylinder(radius: radius, height: width); t.radialSegmentCount = 32; t.materials = [tire]
        n.addChildNode(SCNNode(geometry: t))
        let r = SCNCylinder(radius: radius * 0.58, height: width * 1.04); r.radialSegmentCount = 24; r.materials = [rim]
        n.addChildNode(SCNNode(geometry: r))
        return n
    }

    /// A rod (or a capsule) from one point to another.
    private static func rod(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ r: Double, _ m: SCNMaterial, capsule: Bool = false) -> SCNNode {
        let d = b - a, len = simd_length(d)
        let g: SCNGeometry
        if capsule { let c = SCNCapsule(capRadius: r, height: Double(len) + 2 * r); c.radialSegmentCount = 16; g = c }
        else { let c = SCNCylinder(radius: r, height: Double(max(len, 0.001))); c.radialSegmentCount = 16; g = c }
        g.materials = [m]
        let n = SCNNode(geometry: g)
        n.simdPosition = (a + b) / 2
        let dir = d / max(len, 1e-6)
        n.simdOrientation = dir.y < -0.9999 ? simd_quatf(angle: .pi, axis: SIMD3<Float>(1, 0, 0)) : simd_quatf(from: SIMD3<Float>(0, 1, 0), to: dir)
        return n
    }

    private static func p(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> { SIMD3<Float>(x, y, z) }

    private static func flatArrow(_ pts: [(Double, Double)], _ c: NSColor, edge: NSColor) -> SCNNode {
        func shape(_ scale: Double, depth: Double, _ m: SCNMaterial, lift: Double) -> SCNNode {
            let path = NSBezierPath()
            for (i, q) in pts.enumerated() { let pt = NSPoint(x: q.0 * scale, y: q.1 * scale); i == 0 ? path.move(to: pt) : path.line(to: pt) }
            path.close()
            let s = SCNShape(path: path, extrusionDepth: depth)
            s.chamferRadius = 0.035; s.materials = [m]
            let n = SCNNode(geometry: s); n.eulerAngles.x = -.pi / 2; n.position = SCNVector3(0, lift, 0)
            return n
        }
        let root = SCNNode()
        root.addChildNode(shape(1.16, depth: 0.1, mat(edge, shiny: 0.1), lift: 0.05))
        root.addChildNode(shape(1.0, depth: 0.2, mat(c, shiny: 0.5, glow: 0.18), lift: 0.14))
        return root
    }

    private static func dot(_ c: NSColor, ring: NSColor?) -> SCNNode {
        let root = SCNNode()
        root.addChildNode(ball(0.5, mat(c, shiny: 0.8, glow: 0.2), 0, 0.52, 0))
        let rc = ring ?? c
        let t = SCNTorus(ringRadius: 0.78, pipeRadius: 0.07); t.materials = [mat(rc, shiny: 0.4, glow: 0.4)]
        let tn = SCNNode(geometry: t); tn.position = SCNVector3(0, 0.07, 0); root.addChildNode(tn)
        return root
    }

    // MARK: the models

    private static let sidePanelGlass = mat(color(0.1, 0.14, 0.2), shiny: 0.9)

    private static func rider(_ root: SCNNode, hip: SIMD3<Float>, shoulder: SIMD3<Float>, hands: SIMD3<Float>, knee: SIMD3<Float>, foot: SIMD3<Float>,
                              jacket: SCNMaterial, trousers: SCNMaterial, helmet: SCNMaterial) {
        root.addChildNode(rod(hip, shoulder, 0.19, jacket, capsule: true))
        root.addChildNode(ball(0.19, helmet, Double(shoulder.x), Double(shoulder.y) + 0.3, Double(shoulder.z) - 0.06))
        for s in [Float(-1), 1] {
            root.addChildNode(rod(p(s * 0.22, shoulder.y - 0.05, shoulder.z), p(s * abs(hands.x), hands.y, hands.z), 0.07, jacket, capsule: true))
            root.addChildNode(rod(p(s * 0.16, hip.y, hip.z), p(s * 0.3, knee.y, knee.z), 0.1, trousers, capsule: true))
            root.addChildNode(rod(p(s * 0.3, knee.y, knee.z), p(s * 0.26, foot.y, foot.z), 0.08, trousers, capsule: true))
        }
    }

    /// A passenger car; looks along -Z.
    private static func car(_ root: SCNNode, _ pal: AvatarPalette, length: Double, width: Double, bodyH: Double, cabinH: Double, cabinL: Double, cabinZ: Double,
                            wheelR: Double, trunk: Bool, roofRails: Bool = false) {
        let body = mat(pal.main(0), shiny: 0.7), glass = sidePanelGlass, dark = mat(color(0.08, 0.08, 0.1), shiny: 0.2), silver = mat(color(0.72, 0.74, 0.78), shiny: 0.8)
        let trim = mat(pal.wild(2, NSColor(white: 0.12, alpha: 1)), shiny: 0.3)
        let wy = wheelR, by = wheelR + bodyH / 2 - 0.05
        for (x, z) in [(-width / 2 + 0.1, -length * 0.31), (width / 2 - 0.1, -length * 0.31), (-width / 2 + 0.1, length * 0.31), (width / 2 - 0.1, length * 0.31)] {
            root.addChildNode(wheel(radius: wheelR, width: wheelR * 0.78, tire: dark, rim: silver, x, wy, z))
        }
        root.addChildNode(box(width, bodyH, length, chamfer: 0.16, body, 0, by, 0))
        let cy = by + bodyH / 2 + cabinH / 2 - 0.04
        root.addChildNode(box(width * 0.84, cabinH, cabinL, chamfer: 0.2, glass, 0, cy, cabinZ))
        root.addChildNode(box(width * 0.78, 0.07, cabinL * 0.82, chamfer: 0.03, mat(pal.wild(3, pal.base), shiny: 0.7), 0, cy + cabinH / 2 + 0.01, cabinZ + 0.04))
        root.addChildNode(box(width * 0.86, cabinH * 0.9, 0.18, chamfer: 0.05, body, 0, cy, cabinZ - cabinL / 2 + 0.1))          // A-pillar
        if trunk { root.addChildNode(box(width * 0.92, bodyH * 0.2, length * 0.2, chamfer: 0.05, body, 0, by + bodyH / 2 + 0.05, length * 0.4)) }
        if roofRails { for x in [-1.0, 1.0] { root.addChildNode(box(0.05, 0.05, cabinL * 0.8, chamfer: 0.02, silver, x * width * 0.36, cy + cabinH / 2 + 0.08, cabinZ + 0.04)) } }
        root.addChildNode(box(width * 0.94, 0.16, 0.16, chamfer: 0.04, trim, 0, wy + 0.1, -length / 2))                             // bumpers
        root.addChildNode(box(width * 0.94, 0.16, 0.16, chamfer: 0.04, trim, 0, wy + 0.1, length / 2))
        let tail = mat(color(1, 0.12, 0.1), glow: 0.8), head = mat(color(1, 0.95, 0.75), glow: 0.8)
        for x in [-1.0, 1.0] {
            root.addChildNode(box(width * 0.22, 0.14, 0.06, chamfer: 0.02, tail, x * width * 0.34, by + 0.12, length / 2 + 0.01))
            root.addChildNode(box(width * 0.2, 0.14, 0.06, chamfer: 0.02, head, x * width * 0.34, by + 0.12, -length / 2 - 0.01))
        }
    }

    /// A motorcycle with a rider; looks along -Z. `style`: 0 touring, 1 crossover, 2 naked bike.
    private static func motorcycle(_ root: SCNNode, _ pal: AvatarPalette, style: Int) {
        let dark = mat(color(0.08, 0.08, 0.1), shiny: 0.2), silver = mat(color(0.72, 0.74, 0.78), shiny: 0.8)
        let body = mat(pal.main(0), shiny: 0.7), second = mat(pal.wild(2, pal.deep), shiny: 0.6)
        let gold = mat(color(0.86, 0.66, 0.16), shiny: 0.8), metal = mat(color(0.3, 0.31, 0.34))
        let jacket = mat(pal.wild(4, pal.accent), shiny: 0.2), trousers = mat(color(0.16, 0.17, 0.22), shiny: 0.1), helmet = mat(pal.wild(5, pal.accent), shiny: 0.8)
        let R: Double = style == 0 ? 0.46 : (style == 1 ? 0.41 : 0.36)
        let rimMat = style == 0 ? gold : (style == 1 ? mat(pal.wild(6, pal.deep), shiny: 0.6) : silver)
        let fz = style == 0 ? 0.8 : (style == 1 ? 0.78 : 0.72), rz = fz
        for z in [-fz, rz] {
            let rr = z < 0 ? R : R * 0.93
            let t = SCNTorus(ringRadius: rr - 0.1, pipeRadius: 0.1); t.materials = [dark]
            let n = SCNNode(geometry: t); n.position = SCNVector3(0, rr, z); n.eulerAngles.z = .pi / 2; root.addChildNode(n)
            let rim = SCNTorus(ringRadius: rr - 0.17, pipeRadius: 0.025); rim.materials = [rimMat]
            let rn = SCNNode(geometry: rim); rn.position = SCNVector3(0, rr, z); rn.eulerAngles.z = .pi / 2; root.addChildNode(rn)
            let h = SCNCylinder(radius: 0.06, height: 0.14); h.materials = [silver]
            let hn = SCNNode(geometry: h); hn.position = SCNVector3(0, rr, z); hn.eulerAngles.z = .pi / 2; root.addChildNode(hn)
            let disc = SCNCylinder(radius: rr * 0.5, height: 0.015); disc.materials = [silver]
            let dn = SCNNode(geometry: disc); dn.position = SCNVector3(0.07, rr, z); dn.eulerAngles.z = .pi / 2; root.addChildNode(dn)
        }
        let head = style == 0 ? 1.34 : (style == 1 ? 1.3 : 1.18)                                                              // top of the steering head
        let hz = style == 0 ? -0.62 : (style == 1 ? -0.6 : -0.52)
        for x in [-0.1, 0.1] {
            root.addChildNode(rod(p(Float(x), Float(R), Float(-fz)), p(Float(x), Float(head), Float(hz)), style == 2 ? 0.045 : 0.035, style == 2 ? silver : gold))   // fork
        }
        root.addChildNode(rod(p(-0.42, Float(head + 0.12), Float(hz + 0.05)), p(0.42, Float(head + 0.12), Float(hz + 0.05)), 0.03, dark))                // handlebar
        for s in [-1.0, 1.0] {                                                                                                                   // swingarm and mirrors
            root.addChildNode(rod(p(Float(s * 0.1), 0.52, 0.1), p(Float(s * 0.1), Float(R * 0.93), Float(rz)), 0.04, dark))
            root.addChildNode(rod(p(Float(s * 0.4), Float(head + 0.14), Float(hz + 0.05)), p(Float(s * 0.46), Float(head + 0.4), Float(hz + 0.1)), 0.02, dark))
            root.addChildNode(box(0.12, 0.08, 0.02, chamfer: 0.01, dark, s * 0.46, head + 0.42, hz + 0.1))
        }
        root.addChildNode(box(0.3, 0.36, 0.7, chamfer: 0.06, metal, 0, 0.64, 0.05))                                                    // engine
        root.addChildNode(rod(p(0.22, 0.36, Float(rz + 0.2)), p(0.22, 0.5, 0.0), 0.055, silver))                                       // exhaust
        let seatY: Double, seatZ: Double
        switch style {
        case 0:
            seatY = 1.03; seatZ = 0.5
            root.addChildNode(box(0.46, 0.5, 0.9, chamfer: 0.12, body, 0, 1.0, -0.28))                                               // tank / fairing
            root.addChildNode(box(0.3, 0.16, 0.7, chamfer: 0.06, body, 0, 1.1, 0.78))                                                // tail
            let beak = box(0.26, 0.08, 0.5, chamfer: 0.03, second, 0, 1.0, -0.98); beak.eulerAngles.x = 0.4; root.addChildNode(beak)    // beak
            let screen = box(0.4, 0.5, 0.025, chamfer: 0.01, mat(color(0.7, 0.78, 0.85), shiny: 0.9), 0, 1.62, -0.5)
            screen.eulerAngles.x = -0.45; screen.geometry?.firstMaterial?.transparency = 0.45; root.addChildNode(screen)
            root.addChildNode(box(0.34, 0.22, 0.14, chamfer: 0.04, dark, 0, 1.26, -0.78))                                            // lamp
            root.addChildNode(ball(0.08, mat(color(1, 0.95, 0.75), glow: 0.8), 0, 1.26, -0.86))
            root.addChildNode(box(0.2, 0.04, 0.5, chamfer: 0.02, second, 0, R + 0.2, -fz))                                          // front mudguard
            for s in [-1.0, 1.0] { root.addChildNode(box(0.26, 0.4, 0.55, chamfer: 0.04, silver, s * 0.4, 0.98, 0.6)) }           // panniers
            root.addChildNode(box(0.3, 0.1, 0.7, chamfer: 0.04, silver, 0, 0.28, 0.0))                                               // skid plate
        case 1:
            seatY = 1.0; seatZ = 0.46
            root.addChildNode(box(0.5, 0.52, 0.86, chamfer: 0.1, body, 0, 0.98, -0.26))                                              // tank covers
            root.addChildNode(box(0.46, 0.46, 0.5, chamfer: 0.1, second, 0, 1.1, -0.72))                                             // front fairing
            let screen = box(0.36, 0.36, 0.025, chamfer: 0.01, mat(color(0.7, 0.78, 0.85), shiny: 0.9), 0, 1.58, -0.6)
            screen.eulerAngles.x = -0.5; screen.geometry?.firstMaterial?.transparency = 0.45; root.addChildNode(screen)
            root.addChildNode(ball(0.1, mat(color(1, 0.95, 0.75), glow: 0.8), 0, 1.18, -0.98))
            root.addChildNode(box(0.34, 0.12, 0.6, chamfer: 0.04, body, 0, 0.88, 0.72))                                              // rear body
            for s in [-1.0, 1.0] { root.addChildNode(box(0.26, 0.38, 0.5, chamfer: 0.04, silver, s * 0.4, 0.92, 0.62)) }
            root.addChildNode(box(0.46, 0.34, 0.54, chamfer: 0.05, dark, 0, 1.3, 0.92))                                               // top case
            root.addChildNode(box(0.3, 0.1, 0.6, chamfer: 0.04, second, 0, 0.3, 0.0))
        default:
            seatY = 0.98; seatZ = 0.4
            root.addChildNode(box(0.34, 0.3, 0.6, chamfer: 0.1, body, 0, 1.12, -0.2))                                                // tank
            root.addChildNode(box(0.2, 0.14, 0.36, chamfer: 0.04, body, 0, 1.06, 0.74))                                               // tail
            root.addChildNode(box(0.3, 0.34, 0.56, chamfer: 0.05, dark, 0, 0.72, 0.0))                                               // battery / engine
            for s in [-1.0, 1.0] {                                                                                                   // trellis frame
                root.addChildNode(rod(p(Float(s * 0.15), Float(head - 0.1), Float(hz + 0.08)), p(Float(s * 0.15), 0.56, 0.38), 0.03, body))
                root.addChildNode(rod(p(Float(s * 0.15), Float(head - 0.1), Float(hz + 0.08)), p(Float(s * 0.15), 1.0, 0.7), 0.03, body))
                root.addChildNode(rod(p(Float(s * 0.15), 0.56, 0.38), p(Float(s * 0.15), 0.44, -0.3), 0.03, body))
                root.addChildNode(rod(p(Float(s * 0.15), 0.9, 0.2), p(Float(s * 0.15), 0.5, -0.1), 0.025, body))
            }
            root.addChildNode(box(0.26, 0.24, 0.12, chamfer: 0.05, dark, 0, 1.28, -0.6))                                              // lamp
            root.addChildNode(ball(0.07, mat(color(1, 0.95, 0.75), glow: 0.8), 0, 1.28, -0.67))
            root.addChildNode(box(0.18, 0.04, 0.46, chamfer: 0.02, second, 0, R + 0.18, -fz))
        }
        root.addChildNode(box(0.3, 0.12, style == 2 ? 0.6 : 0.72, chamfer: 0.05, dark, 0, seatY - 0.06, seatZ))                       // seat
        rider(root, hip: p(0, Float(seatY + 0.05), Float(seatZ)), shoulder: p(0, Float(seatY + 0.6), Float(seatZ - 0.22)),
              hands: p(0.42, Float(head + 0.1), Float(hz + 0.05)), knee: p(0.3, Float(seatY - 0.3), Float(seatZ - 0.55)),
              foot: p(0.26, 0.4, Float(seatZ - 0.35)), jacket: jacket, trousers: trousers, helmet: helmet)
    }

    private static func patchTexture() -> CGImage? {
        guard let ctx = CGContext(data: nil, width: 256, height: 128, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        var seed: UInt64 = 7
        func rnd() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }
        for gx in 0..<8 { for gy in 0..<4 {
            ctx.setFillColor(AvatarPalette.wildColors[rnd() % AvatarPalette.wildColors.count].cgColor)
            ctx.fill(CGRect(x: gx * 32, y: gy * 32, width: 32, height: 32))
        } }
        return ctx.makeImage()
    }

    /// The model, scaled to a largest dimension of 1 (its feet on the ground, looking along -Z).
    func makeNode(color col: VideoColor = .red) -> SCNNode {
        let root = SCNNode()
        var unit = 1.0
        let pal = AvatarPalette(col)
        let dark = Self.mat(Self.color(0.08, 0.08, 0.1), shiny: 0.2), silver = Self.mat(Self.color(0.72, 0.74, 0.78), shiny: 0.8)
        func rgb(_ c: NSColor) -> NSColor { c }
        switch self {
        case .dot, .dotRing:
            let ballMat = Self.mat(self == .dot ? pal.base : pal.accent, shiny: 0.8, glow: 0.2)
            if pal.multi { ballMat.diffuse.contents = Self.patchTexture(); ballMat.emission.contents = NSColor.clear }
            let b = SCNSphere(radius: 0.5); b.segmentCount = 28; b.materials = [ballMat]
            let bn = SCNNode(geometry: b); bn.position = SCNVector3(0, 0.52, 0); root.addChildNode(bn)
            let ringColor = self == .dot ? pal.wild(1, pal.accent) : pal.wild(1, pal.base)
            let t = SCNTorus(ringRadius: self == .dot ? 0.78 : 0.82, pipeRadius: self == .dot ? 0.07 : 0.12); t.materials = [Self.mat(ringColor, shiny: 0.4, glow: 0.4)]
            let tn = SCNNode(geometry: t); tn.position = SCNVector3(0, 0.07, 0); root.addChildNode(tn)
            unit = 1.7
        case .arrow:
            root.addChildNode(Self.flatArrow([(0, 1), (0.62, -0.7), (0, -0.28), (-0.62, -0.7)], pal.main(2), edge: pal.wild(4, pal.accent))); unit = 2.0
        case .arrowSlim:
            root.addChildNode(Self.flatArrow([(-0.15, -0.95), (0.15, -0.95), (0.15, 0.1), (0.46, 0.1), (0, 0.98), (-0.46, 0.1), (-0.15, 0.1)], pal.main(2), edge: pal.wild(4, pal.accent))); unit = 2.1
        case .carSmall:
            Self.car(root, pal, length: 3.6, width: 1.65, bodyH: 0.62, cabinH: 0.6, cabinL: 2.3, cabinZ: 0.28, wheelR: 0.3, trunk: false); unit = 5.0
        case .carSedan:
            Self.car(root, pal, length: 4.7, width: 1.8, bodyH: 0.55, cabinH: 0.5, cabinL: 2.1, cabinZ: 0.1, wheelR: 0.33, trunk: true); unit = 4.8
        case .carSUV:
            Self.car(root, pal, length: 4.7, width: 1.95, bodyH: 0.82, cabinH: 0.6, cabinL: 2.8, cabinZ: 0.4, wheelR: 0.42, trunk: false, roofRails: true); unit = 4.8
        case .bus:
            let body = Self.mat(pal.main(0), shiny: 0.6), glass = Self.sidePanelGlass, roofM = Self.mat(pal.wild(3, pal.accent), shiny: 0.5)
            for (x, z) in [(-1.12, -4.0), (1.12, -4.0), (-1.12, 2.8), (1.12, 2.8), (-1.12, 4.3), (1.12, 4.3)] { root.addChildNode(Self.wheel(radius: 0.52, width: 0.4, tire: dark, rim: silver, x, 0.52, z)) }
            root.addChildNode(Self.box(2.5, 1.1, 12, chamfer: 0.12, body, 0, 1.0, 0))
            root.addChildNode(Self.box(2.52, 0.95, 11.3, chamfer: 0.12, glass, 0, 2.0, 0))
            root.addChildNode(Self.box(2.5, 0.5, 12, chamfer: 0.14, roofM, 0, 2.72, 0))
            root.addChildNode(Self.box(2.3, 1.2, 0.08, chamfer: 0.03, glass, 0, 2.0, -6.0))
            root.addChildNode(Self.box(2.2, 0.28, 0.1, chamfer: 0.03, Self.mat(Self.color(1, 0.95, 0.75), glow: 0.7), 0, 0.85, -6.01))
            unit = 7.1
        case .truck:
            let cab = Self.mat(pal.main(0), shiny: 0.7), glass = Self.sidePanelGlass
            let trailer = Self.mat(pal.wild(3, NSColor(white: 0.88, alpha: 1)), shiny: 0.3), stripe = Self.mat(pal.main(2), shiny: 0.4)
            let frame = Self.mat(Self.color(0.15, 0.15, 0.17), shiny: 0.2)
            for z in [-7.0, -4.4, -3.1, 5.2, 6.4, 7.6] { for x in [-1.1, 1.1] { root.addChildNode(Self.wheel(radius: 0.5, width: 0.4, tire: dark, rim: silver, x, 0.5, z)) } }
            root.addChildNode(Self.box(2.3, 0.4, 16, chamfer: 0.05, frame, 0, 0.85, 0))
            root.addChildNode(Self.box(2.5, 2.7, 2.3, chamfer: 0.2, cab, 0, 2.3, -6.9))
            root.addChildNode(Self.box(2.2, 1.0, 0.06, chamfer: 0.03, glass, 0, 2.75, -8.07))
            root.addChildNode(Self.box(2.0, 0.5, 0.5, chamfer: 0.05, cab, 0, 1.2, -8.2))
            root.addChildNode(Self.box(2.55, 3.4, 11, chamfer: 0.05, trailer, 0, 2.75, 2.3))
            root.addChildNode(Self.box(2.58, 0.55, 11.02, chamfer: 0.02, stripe, 0, 1.75, 2.3))
            unit = 9.5
        case .motoTouring: Self.motorcycle(root, pal, style: 0); unit = 2.3
        case .motoCrossover: Self.motorcycle(root, pal, style: 1); unit = 2.3
        case .motoNaked: Self.motorcycle(root, pal, style: 2); unit = 2.2
        case .bicycle:
            let frame = Self.mat(pal.main(0), shiny: 0.7), jersey = Self.mat(pal.wild(2, pal.base), shiny: 0.2)
            let trousers = Self.mat(Self.color(0.14, 0.17, 0.26), shiny: 0.1), helmet = Self.mat(pal.wild(4, pal.accent), shiny: 0.7)
            for z in [-0.58, 0.58] {
                let t = SCNTorus(ringRadius: 0.36, pipeRadius: 0.035); t.materials = [dark]
                let n = SCNNode(geometry: t); n.position = SCNVector3(0, 0.38, z); n.eulerAngles.z = .pi / 2; root.addChildNode(n)
                root.addChildNode(Self.rod(Self.p(-0.015, 0.38, Float(z)), Self.p(0.015, 0.38, Float(z)), 0.04, silver))
            }
            root.addChildNode(Self.rod(Self.p(0, 0.38, 0.58), Self.p(0, 0.9, 0.18), 0.03, frame))
            root.addChildNode(Self.rod(Self.p(0, 0.9, 0.18), Self.p(0, 0.92, -0.46), 0.03, frame))
            root.addChildNode(Self.rod(Self.p(0, 0.4, 0.0), Self.p(0, 0.92, -0.46), 0.03, frame))
            root.addChildNode(Self.rod(Self.p(0, 0.38, 0.58), Self.p(0, 0.4, 0.0), 0.025, frame))
            root.addChildNode(Self.rod(Self.p(0, 0.4, 0.0), Self.p(0, 0.9, 0.18), 0.03, frame))
            root.addChildNode(Self.rod(Self.p(0, 0.38, -0.58), Self.p(0, 1.0, -0.5), 0.028, silver))
            root.addChildNode(Self.rod(Self.p(-0.27, 1.04, -0.5), Self.p(0.27, 1.04, -0.5), 0.025, dark))
            root.addChildNode(Self.box(0.14, 0.05, 0.28, chamfer: 0.02, dark, 0, 0.97, 0.2))
            root.addChildNode(Self.rod(Self.p(0, 1.0, 0.24), Self.p(0, 1.55, -0.05), 0.17, jersey, capsule: true))
            root.addChildNode(Self.ball(0.17, helmet, 0, 1.82, -0.15))
            for s in [-1.0, 1.0] {
                let sx = Float(s)
                root.addChildNode(Self.rod(Self.p(sx * 0.2, 1.5, -0.04), Self.p(sx * 0.27, 1.04, -0.5), 0.055, jersey, capsule: true))
                root.addChildNode(Self.rod(Self.p(sx * 0.1, 0.98, 0.22), Self.p(sx * 0.14, 0.66, -0.06 + (s < 0 ? 0.2 : -0.2)), 0.08, trousers, capsule: true))
                root.addChildNode(Self.rod(Self.p(sx * 0.14, 0.66, -0.06 + (s < 0 ? 0.2 : -0.2)), Self.p(sx * 0.15, 0.3, 0.0), 0.065, trousers, capsule: true))
            }
            unit = 1.95
        case .runner:
            let shirt = Self.mat(pal.main(0), shiny: 0.15), tights = Self.mat(pal.wild(2, pal.base), shiny: 0.1)
            let skin = Self.mat(Self.color(0.95, 0.76, 0.62), shiny: 0.2), hair = Self.mat(Self.color(0.22, 0.15, 0.1), shiny: 0.1), shoe = Self.mat(pal.wild(4, pal.accent), shiny: 0.5)
            root.addChildNode(Self.rod(Self.p(0, 1.0, 0.0), Self.p(0.02, 1.52, -0.12), 0.2, shirt, capsule: true))
            root.addChildNode(Self.ball(0.15, skin, 0.02, 1.78, -0.16))
            root.addChildNode(Self.ball(0.155, hair, 0.02, 1.8, -0.12))
            // a long stride: the front foot stands, the rear foot pushes off with the toe on the ground
            root.addChildNode(Self.rod(Self.p(-0.11, 0.98, 0), Self.p(-0.13, 0.55, -0.26), 0.1, tights, capsule: true))
            root.addChildNode(Self.rod(Self.p(-0.13, 0.55, -0.26), Self.p(-0.12, 0.12, -0.3), 0.075, tights, capsule: true))
            root.addChildNode(Self.box(0.16, 0.08, 0.3, chamfer: 0.03, shoe, -0.12, 0.05, -0.36))
            root.addChildNode(Self.rod(Self.p(0.11, 0.98, 0), Self.p(0.13, 0.52, 0.26), 0.1, tights, capsule: true))
            root.addChildNode(Self.rod(Self.p(0.13, 0.52, 0.26), Self.p(0.12, 0.1, 0.58), 0.075, tights, capsule: true))
            root.addChildNode(Self.box(0.16, 0.08, 0.3, chamfer: 0.03, shoe, 0.12, 0.05, 0.64))
            root.addChildNode(Self.rod(Self.p(0.24, 1.46, -0.1), Self.p(0.32, 1.22, -0.36), 0.06, shirt, capsule: true))
            root.addChildNode(Self.rod(Self.p(0.32, 1.22, -0.36), Self.p(0.22, 1.42, -0.5), 0.05, skin, capsule: true))
            root.addChildNode(Self.rod(Self.p(-0.24, 1.46, -0.1), Self.p(-0.32, 1.24, 0.16), 0.06, shirt, capsule: true))
            root.addChildNode(Self.rod(Self.p(-0.32, 1.24, 0.16), Self.p(-0.24, 1.4, 0.36), 0.05, skin, capsule: true))
            unit = 1.95
        case .hiker:
            let shirt = Self.mat(pal.main(0), shiny: 0.15), trousers = Self.mat(Self.color(0.42, 0.33, 0.22), shiny: 0.1)
            let skin = Self.mat(Self.color(0.95, 0.76, 0.62), shiny: 0.2), boot = Self.mat(Self.color(0.25, 0.17, 0.1), shiny: 0.3)
            let hat = Self.mat(Self.color(0.16, 0.45, 0.2), shiny: 0.1), pack = Self.mat(pal.wild(3, pal.accent), shiny: 0.15)
            let wood = Self.mat(Self.color(0.5, 0.35, 0.18), shiny: 0.2)
            root.addChildNode(Self.rod(Self.p(0, 1.0, 0.02), Self.p(0, 1.52, -0.02), 0.2, shirt, capsule: true))
            root.addChildNode(Self.box(0.42, 0.62, 0.26, chamfer: 0.08, pack, 0, 1.3, 0.24))            // rucksack
            root.addChildNode(Self.ball(0.15, skin, 0, 1.76, -0.04))
            let brim = SCNCylinder(radius: 0.3, height: 0.025); brim.radialSegmentCount = 32; brim.materials = [hat]     // the hat
            let bn = SCNNode(geometry: brim); bn.position = SCNVector3(0, 1.85, -0.04); root.addChildNode(bn)
            let crown = SCNCylinder(radius: 0.15, height: 0.2); crown.radialSegmentCount = 32; crown.materials = [hat]
            let cn = SCNNode(geometry: crown); cn.position = SCNVector3(0, 1.96, -0.04); root.addChildNode(cn)
            // walking: both boots on the ground, one a step ahead
            root.addChildNode(Self.rod(Self.p(-0.11, 0.98, 0), Self.p(-0.12, 0.52, -0.22), 0.1, trousers, capsule: true))
            root.addChildNode(Self.rod(Self.p(-0.12, 0.52, -0.22), Self.p(-0.12, 0.12, -0.3), 0.075, trousers, capsule: true))
            root.addChildNode(Self.box(0.16, 0.1, 0.3, chamfer: 0.03, boot, -0.12, 0.06, -0.36))
            root.addChildNode(Self.rod(Self.p(0.11, 0.98, 0), Self.p(0.12, 0.5, 0.14), 0.1, trousers, capsule: true))
            root.addChildNode(Self.rod(Self.p(0.12, 0.5, 0.14), Self.p(0.12, 0.12, 0.26), 0.075, trousers, capsule: true))
            root.addChildNode(Self.box(0.16, 0.1, 0.3, chamfer: 0.03, boot, 0.12, 0.06, 0.2))
            // right arm with the stick, left arm swinging
            root.addChildNode(Self.rod(Self.p(0.24, 1.46, 0), Self.p(0.3, 1.18, -0.22), 0.06, shirt, capsule: true))
            root.addChildNode(Self.rod(Self.p(0.3, 1.18, -0.22), Self.p(0.3, 1.02, -0.42), 0.05, skin, capsule: true))
            root.addChildNode(Self.rod(Self.p(0.3, 1.5, -0.1), Self.p(0.3, 0.0, -0.62), 0.028, wood))
            root.addChildNode(Self.rod(Self.p(-0.24, 1.46, 0), Self.p(-0.3, 1.2, 0.1), 0.06, shirt, capsule: true))
            root.addChildNode(Self.rod(Self.p(-0.3, 1.2, 0.1), Self.p(-0.28, 1.0, 0.2), 0.05, skin, capsule: true))
            unit = 2.0
        }
        let wrap = SCNNode()
        wrap.scale = SCNVector3(1 / unit, 1 / unit, 1 / unit)
        wrap.addChildNode(root)
        // a soft shadow below
        let shadow = SCNPlane(width: 0.9, height: 0.9)
        let m = SCNMaterial(); m.lightingModel = .constant; m.isDoubleSided = true; m.writesToDepthBuffer = false
        m.diffuse.contents = Self.shadowImage
        shadow.materials = [m]
        let sn = SCNNode(geometry: shadow); sn.eulerAngles.x = -.pi / 2; sn.position = SCNVector3(0, 0.003, 0); sn.renderingOrder = -1
        let top = SCNNode(); top.addChildNode(sn); top.addChildNode(wrap)
        return top
    }

    private static let shadowImage: CGImage? = {
        guard let ctx = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [CGColor(gray: 0, alpha: 0.4), CGColor(gray: 0, alpha: 0)] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: 64, y: 64), startRadius: 0, endCenter: CGPoint(x: 64, y: 64), endRadius: 64, options: [])
        return ctx.makeImage()
    }()

    // MARK: picture for the dialog

    private static var previews: [String: CGImage] = [:]

    /// A small picture of the model (from the back, above, a little from the side).
    func preview(color: VideoColor, size: Int = 224) -> CGImage? {
        let key = rawValue + "/" + color.rawValue
        if let c = Self.previews[key] { return c }
        let scene = SCNScene()
        scene.background.contents = NSColor.clear
        let node = makeNode(color: color)
        node.eulerAngles.y = .pi * 0.8
        scene.rootNode.addChildNode(node)
        let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.fieldOfView = 30
        cam.position = SCNVector3(0, 1.1, 2.6); cam.look(at: SCNVector3(0, 0.38, 0))
        scene.rootNode.addChildNode(cam)
        let amb = SCNNode(); amb.light = SCNLight(); amb.light!.type = .ambient; amb.light!.intensity = 650; scene.rootNode.addChildNode(amb)
        let sun = SCNNode(); sun.light = SCNLight(); sun.light!.type = .directional; sun.light!.intensity = 900
        sun.eulerAngles = SCNVector3(-0.9, 0.6, 0); scene.rootNode.addChildNode(sun)
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let r = SCNRenderer(device: device, options: nil)
        r.scene = scene; r.pointOfView = cam
        let img = r.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .multisampling4X)
        let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if let cg { Self.previews[key] = cg }
        return cg
    }
}
