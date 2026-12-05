import SwiftUI
import AppKit
import SceneKit
import BCCore

// Markers, waypoints and photo stamps for the 3D view: little pictures that always face the camera and keep their size on the screen.

struct MarkerInput {
    var id: String
    var mx: Double, my: Double
    var symbol: String
    var rgb: [Double]
    var size: Double
    var name: String
    var desc: String = ""
    var file: String = ""
    var selected: Bool
}

enum OverlayImages {
    private static var markerCache: [String: CGImage] = [:]
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func context(_ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
    }

    /// The round marker as in the 2D map (96 × 96 pixels; the circle has a radius of 36).
    static func marker(symbol: String, rgb: [Double], highlighted: Bool) -> CGImage? {
        let key = "\(symbol)|\(rgb.map { String(format: "%.2f", $0) }.joined(separator: ","))|\(highlighted)|\(MarkerSize.index)"
        if let c = markerCache[key] { return c }
        guard let ctx = context(96, 96) else { return nil }
        ctx.translateBy(x: 0, y: 96); ctx.scaleBy(x: 1, y: -1)                  // flipped, like the views drawMarker is made for
        drawMarker(ctx, at: CGPoint(x: 48, y: 48), rgb: rgb.count >= 3 ? rgb : [0.95, 0.5, 0.1], icon: symbol, k: 36 / (9 * MarkerSize.factor), highlighted: highlighted)
        let img = ctx.makeImage()
        if let img { markerCache[key] = img }
        return img
    }

    /// A text on a rounded light background; `size` is the size in points of the picture at scale 1.
    static func label(_ text: String) -> (CGImage, CGSize)? {
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.black]
        let str = NSAttributedString(string: text, attributes: a)
        let sz = str.size()
        let w = Int(ceil(sz.width)) + 12, h = Int(ceil(sz.height)) + 4
        let s = 2
        guard let ctx = context(w * s, h * s) else { return nil }
        ctx.scaleBy(x: CGFloat(s), y: CGFloat(s))
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.88))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerWidth: 5, cornerHeight: 5, transform: nil)); ctx.fillPath()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        str.draw(at: CGPoint(x: 6, y: 2))
        NSGraphicsContext.restoreGraphicsState()
        guard let img = ctx.makeImage() else { return nil }
        return (img, CGSize(width: w, height: h))
    }

    /// A photo stamp as on the 2D map: the newest photo of the place, its date and the number of photos (128 × 124 pixels).
    static func stamp(_ it: PhotoItem, count: Int) -> CGImage? {
        guard let ctx = context(128, 124) else { return nil }
        ctx.translateBy(x: 0, y: 124); ctx.scaleBy(x: 2, y: -2)                      // flipped, 64 × 62 points
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let w: CGFloat = 64, h: CGFloat = 62
        ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let imgRect = CGRect(x: 4, y: 4, width: w - 8, height: 42)
        if let img = PhotoThumbs.shared.cached(it) {
            ctx.saveGState(); ctx.clip(to: imgRect)
            let iw = img.size.width, ih = img.size.height
            let sc = max(imgRect.width / iw, imgRect.height / ih)
            img.draw(in: CGRect(x: imgRect.midX - iw * sc / 2, y: imgRect.midY - ih * sc / 2, width: iw * sc, height: ih * sc),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            ctx.restoreGState()
        } else { ctx.setFillColor(CGColor(gray: 0.82, alpha: 1)); ctx.fill(imgRect) }
        let ta: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7.5, weight: .semibold), .foregroundColor: NSColor(white: 0.15, alpha: 1)]
        let str = NSAttributedString(string: it.shortDate, attributes: ta)
        str.draw(at: CGPoint(x: w / 2 - str.size().width / 2, y: h - 14))
        if count > 1 {
            let bd: CGFloat = 20
            let br = CGRect(x: w - bd - 1, y: 1, width: bd, height: bd)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillEllipse(in: br.insetBy(dx: -1.5, dy: -1.5))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.15, blue: 0.2, alpha: 1)); ctx.fillEllipse(in: br)
            let ca: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: count > 99 ? 8 : 10), .foregroundColor: NSColor.white]
            let cs = NSAttributedString(string: count > 999 ? "999+" : "\(count)", attributes: ca)
            cs.draw(at: CGPoint(x: br.midX - cs.size().width / 2, y: br.midY - cs.size().height / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}

/// Shared with the render thread: the height of the view in points.
final class RenderInfo { var viewHeight = 800.0 }

/// The little tooltip near the pointer.
final class TipView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6; layer?.borderWidth = 0.8
        label.isSelectable = false; label.maximumNumberOfLines = 0
        addSubview(label)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }                  // never takes mouse clicks

    func show(_ lines: [String], boldFirst: Bool, at p: CGPoint, in area: CGRect) {
        guard !lines.isEmpty else { hide(); return }
        let wrap = NSMutableParagraphStyle(); wrap.lineBreakMode = .byWordWrapping
        let text = NSMutableAttributedString()
        for (i, l) in lines.enumerated() {
            let f = (boldFirst && i == 0) ? NSFont.boldSystemFont(ofSize: 12) : NSFont.systemFont(ofSize: 12)
            text.append(NSAttributedString(string: l + (i < lines.count - 1 ? "\n" : ""), attributes: [.font: f, .foregroundColor: NSColor.labelColor, .paragraphStyle: wrap]))
        }
        let maxW = max(120, min(380, area.width - 40))
        let box = text.boundingRect(with: CGSize(width: maxW, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let w = ceil(box.width) + 16, h = ceil(box.height) + 10
        label.attributedStringValue = text
        label.frame = CGRect(x: 8, y: 5, width: ceil(box.width) + 2, height: ceil(box.height))
        var x = p.x + 14, y = p.y - h - 18                                    // below and to the right of the pointer (y grows upwards)
        if x + w > area.width - 4 { x = max(4, p.x - w - 8) }
        if y < 4 { y = min(area.height - h - 4, p.y + 18) }
        frame = CGRect(x: x, y: y, width: w, height: h)
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.96).cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
        isHidden = false
    }
    func hide() { isHidden = true }
}
