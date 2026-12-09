// Renders Assets/AppIcon.icns: a coral pixel critter on a dark rounded square.
// Run from the repo root: swift Scripts/make-icon.swift   (only needed when changing the icon)
import AppKit

let sprite = [ // 16×14; c body, h highlight, o eye, l leg
    "................",
    "...hhhhhhhhhh...",
    "..cccccccccccc..",
    "..cccccccccccc..",
    "..ccooccccoocc..",
    "..ccooccccoocc..",
    "cccccccccccccccc",
    "cccccccccccccccc",
    "..cccccccccccc..",
    "..cccccccccccc..",
    "..cccccccccccc..",
    "...l.l....l.l...",
    "...l.l....l.l...",
    "................",
].map(Array.init)

func rgb(_ h: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
}

let S: CGFloat = 1024
let img = NSImage(size: NSSize(width: S, height: S), flipped: true) { _ in
    // Apple icon grid: 824pt body inset 100pt, ~185pt corner radius.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    NSGradient(starting: rgb(0x2A2026), ending: rgb(0x120E12))!.draw(in: shape, angle: 90)
    let px: CGFloat = 40, ox = (S - 16 * px) / 2, oy = (S - 14 * px) / 2 + 20
    for (y, row) in sprite.enumerated() {
        for (x, ch) in row.enumerated() {
            let color: NSColor
            switch ch {
            case "c": color = rgb(0xD97757)
            case "h": color = rgb(0xE8957A)
            case "l": color = rgb(0xB85C3F)
            case "o": // 2×2 eye: white glint top-left, dark elsewhere
                color = sprite[y - 1][x] != "o" && row[x - 1] != "o" ? .white : rgb(0x15121A)
            default: continue
            }
            color.setFill()
            NSRect(x: ox + CGFloat(x) * px, y: oy + CGFloat(y) * px, width: px, height: px).fill()
        }
    }
    return true
}

let fm = FileManager.default
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: set)
try fm.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = base * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = n >= 256 ? .high : .none
        img.draw(in: NSRect(x: 0, y: 0, width: n, height: n))
        NSGraphicsContext.restoreGraphicsState()
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try rep.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
try fm.createDirectory(atPath: "Assets", withIntermediateDirectories: true)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "Assets/AppIcon.icns"]
try p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "wrote Assets/AppIcon.icns" : "iconutil failed")
