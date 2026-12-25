// Draws Resources/AppIcon.icns from docs/logo/u-voice.svg. Run from the project's root: swift scripts/make-icon.swift <empty folder for the pictures> Resources/AppIcon.icns
import AppKit

// The mark, at Apple's grid already: a tile of 824 in 1024.
let mark = NSImage(contentsOf: URL(filePath: "docs/logo/u-voice.svg"))!

func draw(_ pixels: Int, _ picture: () -> Void) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    picture()
    NSGraphicsContext.current?.flushGraphics()
    return bitmap.representation(using: .png, properties: [:])!
}

func draw(_ pixels: Int) -> Data {
    draw(pixels) { mark.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels)) }
}

/// Shrunk to 16 pixels the mark smudges, so that size is drawn on its own, on whole pixels: a larger u, 2 thick, the
/// middle bar only, and a tile with a sharp edge. From the bottom left.
func drawSmallest() -> Data {
    func colour(_ hex: Int) -> NSColor {
        NSColor(
            red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255,
            alpha: 1)
    }
    return draw(16) {
        let tile = NSBezierPath(roundedRect: NSRect(x: 1, y: 1, width: 14, height: 14), xRadius: 3, yRadius: 3)
        NSGradient(starting: colour(0x6AA8FB), ending: colour(0x2766DC))!.draw(in: tile, angle: -90)
        let u = NSBezierPath()
        u.move(to: NSPoint(x: 5, y: 12))
        u.line(to: NSPoint(x: 5, y: 7))
        u.appendArc(withCenter: NSPoint(x: 8, y: 7), radius: 3, startAngle: 180, endAngle: 360, clockwise: false)
        u.line(to: NSPoint(x: 11, y: 12))
        u.lineWidth = 2
        NSColor.white.setStroke()
        u.stroke()
        colour(0xCFE2FF).setFill()
        NSRect(x: 7, y: 8, width: 2, height: 3).fill()
    }
}

let folder = URL(filePath: CommandLine.arguments[1]).appending(path: "AppIcon.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try (size == 16 ? drawSmallest() : draw(size)).write(to: folder.appending(path: "icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: folder.appending(path: "icon_\(size)x\(size)@2x.png"))
}
let tool = try Process.run(
    URL(filePath: "/usr/bin/iconutil"), arguments: ["-c", "icns", folder.path, "-o", CommandLine.arguments[2]])
tool.waitUntilExit()
exit(tool.terminationStatus)
