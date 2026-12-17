// Renders Resources/AppIcon.icns: a macOS-style rounded-square icon with two
// overlapping panes of frosted glass, and the full-bleed square iOS uses for the iPhone and iPad app
// (iOS/App/Assets.xcassets). Run: swift scripts/make-icon.swift
import AppKit

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

func bitmap(_ px: Int, _ draw: (CGContext, CGFloat) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(NSGraphicsContext.current!.cgContext, CGFloat(px))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func white(_ a: CGFloat) -> CGColor { CGColor(colorSpace: rgb, components: [1, 1, 1, a])! }

/// Top-to-bottom gradient across `r`, drawn into the current clip.
func vertical(_ ctx: CGContext, _ r: CGRect, _ colors: [CGColor], _ stops: [CGFloat]? = nil) {
    let g = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: stops)!
    ctx.drawLinearGradient(g, start: CGPoint(x: r.midX, y: r.maxY), end: CGPoint(x: r.midX, y: r.minY), options: [])
}

/// A bright rim that fades down the shape, like light catching the edge of glass.
func rim(_ ctx: CGContext, _ path: CGPath, _ r: CGRect, width: CGFloat, top: CGFloat, bottom: CGFloat) {
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    ctx.addPath(path); ctx.setLineWidth(width * 2); ctx.replacePathWithStrokedPath(); ctx.clip()
    vertical(ctx, r, [white(top), white(bottom * 0.6), white(bottom)], [0, 0.55, 1])
    ctx.restoreGState()
}

/// - Parameter fullBleed: fill the whole square and leave the shape to the system, as iOS icons do.
func render(_ px: Int, fullBleed: Bool = false) -> NSBitmapImageRep {
    let s = CGFloat(px)
    // macOS icon grid: 824/1024 body with shadow.
    let inset = fullBleed ? 0 : s * 100 / 1024
    let body = CGRect(x: inset, y: inset * 1.12, width: s - inset * 2, height: s - inset * 2)
    let corner = fullBleed ? 0 : body.width * 0.225
    let bodyPath = CGPath(roundedRect: body, cornerWidth: corner, cornerHeight: corner, transform: nil)
    // The panes keep their place in the body: on a full-bleed icon they grow with it.
    let k: CGFloat = fullBleed ? 1.16 : 1
    func placed(_ r: CGRect) -> CGRect {
        CGRect(x: s / 2 + (r.minX - s / 2) * k, y: s / 2 + (r.minY - s * 0.5) * k, width: r.width * k, height: r.height * k)
    }
    let radius = s * 0.058 * k
    let back = placed(CGRect(x: s * 0.185, y: s * 0.415, width: s * 0.45, height: s * 0.34))
    let front = placed(CGRect(x: s * 0.355, y: s * 0.245, width: s * 0.46, height: s * 0.35))
    let backPath = CGPath(roundedRect: back, cornerWidth: radius, cornerHeight: radius, transform: nil)
    let frontPath = CGPath(roundedRect: front, cornerWidth: radius, cornerHeight: radius, transform: nil)

    func pane(_ ctx: CGContext, _ path: CGPath, _ r: CGRect, tint: (CGFloat, CGFloat), shadow: CGFloat) {
        // Drop shadow only (the fill itself is knocked out so the glass stays clear).
        ctx.saveGState()
        ctx.addRect(CGRect(x: 0, y: 0, width: s, height: s)); ctx.addPath(path); ctx.clip(using: .evenOdd)
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.014), blur: s * 0.04,
                      color: CGColor(colorSpace: rgb, components: [0, 0.10, 0.35, shadow])!)
        ctx.addPath(path); ctx.setFillColor(white(1)); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        vertical(ctx, r, [white(tint.0), white(tint.1)])
        // Soft sheen across the top third.
        let sheen = CGRect(x: r.minX, y: r.maxY - r.height * 0.42, width: r.width, height: r.height * 0.42)
        vertical(ctx, sheen, [white(0.22), white(0)])
        ctx.restoreGState()
        rim(ctx, path, r, width: max(1, s * 0.0045), top: 0.95, bottom: 0.30)
    }

    // Layer 1: body and the back pane. Kept separate so the front pane can frost what is behind it.
    let under = bitmap(px) { ctx, _ in
        if !fullBleed {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: CGColor(gray: 0, alpha: 0.35))
            ctx.addPath(bodyPath); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.saveGState()
        ctx.addPath(bodyPath); ctx.clip()
        let g = CGGradient(colorsSpace: rgb, colors: [CGColor(colorSpace: rgb, components: [0.05, 0.30, 0.95, 1])!,
                                                      CGColor(colorSpace: rgb, components: [0.10, 0.55, 1.00, 1])!,
                                                      CGColor(colorSpace: rgb, components: [0.30, 0.86, 0.98, 1])!] as CFArray,
                           locations: [0, 0.5, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: body.minX, y: body.minY), end: CGPoint(x: body.maxX, y: body.maxY), options: [])
        // Light pooling in the top-left corner.
        let glow = CGGradient(colorsSpace: rgb, colors: [white(0.38), white(0)] as CFArray, locations: nil)!
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: body.minX + body.width * 0.22, y: body.maxY - body.height * 0.10), startRadius: 0,
                               endCenter: CGPoint(x: body.minX + body.width * 0.22, y: body.maxY - body.height * 0.10), endRadius: body.width * 0.75, options: [])
        ctx.restoreGState()
        if !fullBleed { rim(ctx, bodyPath, body, width: max(1, s * 0.006), top: 0.60, bottom: 0.12) }
        pane(ctx, backPath, back, tint: (0.34, 0.14), shadow: 0.22)
    }

    return bitmap(px) { ctx, _ in
        let full = CGRect(x: 0, y: 0, width: s, height: s)
        let base = CIImage(bitmapImageRep: under)!
        let ci = CIContext()
        ctx.draw(ci.createCGImage(base, from: base.extent)!, in: full)
        // Frosted: a blurred copy of what is behind, seen through the front pane.
        let blurred = base.clampedToExtent().applyingGaussianBlur(sigma: Double(s) * 0.022).cropped(to: base.extent)
        // Shadow first, then the frosted fill over it.
        ctx.saveGState()
        ctx.addRect(full); ctx.addPath(frontPath); ctx.clip(using: .evenOdd)
        ctx.addPath(bodyPath); ctx.clip()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.05,
                      color: CGColor(colorSpace: rgb, components: [0, 0.10, 0.35, 0.38])!)
        ctx.addPath(frontPath); ctx.setFillColor(white(1)); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(frontPath); ctx.clip()
        ctx.draw(ci.createCGImage(blurred, from: base.extent)!, in: full)
        vertical(ctx, front, [white(0.62), white(0.30)])
        let sheen = CGRect(x: front.minX, y: front.maxY - front.height * 0.45, width: front.width, height: front.height * 0.45)
        vertical(ctx, sheen, [white(0.30), white(0)])
        ctx.restoreGState()
        rim(ctx, frontPath, front, width: max(1, s * 0.005), top: 1.0, bottom: 0.40)
    }
}

let fm = FileManager.default
let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = fm.temporaryDirectory.appendingPathComponent("Tailgate.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! render(base * scale).representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
let out = root.appendingPathComponent("Resources/AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try! p.run(); p.waitUntilExit()
try! render(512).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("Resources/AppIcon-preview.png"))
print("Wrote \(out.path)")

// iOS: one opaque 1024 px square.
let iosIcon = root.appendingPathComponent("iOS/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
if fm.fileExists(atPath: iosIcon.deletingLastPathComponent().path) {
    let rep = render(1024, fullBleed: true)
    let flat = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    flat.draw(rep.cgImage!, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
    let opaque = NSBitmapImageRep(cgImage: flat.makeImage()!)
    try! opaque.representation(using: .png, properties: [:])!.write(to: iosIcon)
    print("Wrote \(iosIcon.path)")
}
