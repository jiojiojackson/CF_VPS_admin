import AppKit
import Foundation

let outputIcnsPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/AppIcon.icns"

func renderPNG(pt: Int, scale: Int) -> Data? {
    let px = pt * scale
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    // Set point size so 1x = 72 DPI and 2x = 144 DPI in the iconset
    rep.size = NSSize(width: pt, height: pt)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let size = CGFloat(pt)
    let inset = size * 0.08
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = size * 0.22
    let bgPath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.96, green: 0.48, blue: 0.12, alpha: 1.0),
        NSColor(calibratedRed: 0.11, green: 0.39, blue: 0.88, alpha: 1.0)
    ])
    gradient?.draw(in: bgPath, angle: -45)

    // Subtle cloud-tunnel arc at the top
    NSColor.white.withAlphaComponent(0.24).setStroke()
    let arcPath = NSBezierPath()
    let arcCenter = NSPoint(x: rect.midX, y: rect.minY + rect.height * 0.72)
    arcPath.appendArc(
        withCenter: arcCenter,
        radius: rect.width * 0.28,
        startAngle: 15,
        endAngle: 165,
        clockwise: false
    )
    arcPath.lineWidth = max(1.0, rect.width * 0.045)
    arcPath.lineCapStyle = .round
    arcPath.stroke()

    // Server rack bars
    NSColor.white.withAlphaComponent(0.95).setFill()
    let barWidth = rect.width * 0.58
    let barHeight = rect.height * 0.13
    let barX = rect.minX + (rect.width - barWidth) / 2.0
    let startY = rect.minY + rect.height * 0.20
    let gap = rect.height * 0.17

    for i in 0..<3 {
        let barRect = NSRect(x: barX, y: startY + CGFloat(i) * gap, width: barWidth, height: barHeight)
        let barPath = NSBezierPath(roundedRect: barRect, xRadius: barHeight * 0.35, yRadius: barHeight * 0.35)
        barPath.fill()

        let dotSize = barHeight * 0.42
        let dotRect = NSRect(
            x: barRect.minX + barHeight * 0.35,
            y: barRect.minY + (barHeight - dotSize) / 2.0,
            width: dotSize,
            height: dotSize
        )
        let dotColor = i == 2
            ? NSColor(calibratedRed: 0.98, green: 0.54, blue: 0.14, alpha: 1.0)
            : NSColor(calibratedRed: 0.14, green: 0.82, blue: 0.48, alpha: 1.0)
        dotColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        NSColor.white.withAlphaComponent(0.95).setFill()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let fm = FileManager.default
let pid = ProcessInfo.processInfo.processIdentifier
let iconsetURL = URL(fileURLWithPath: "/tmp/AppIcon_\(pid).iconset", isDirectory: true)
try? fm.removeItem(at: iconsetURL)
try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: iconsetURL) }

let slots: [(filename: String, pt: Int, scale: Int)] = [
    ("icon_16x16.png", 16, 1),
    ("icon_16x16@2x.png", 16, 2),
    ("icon_32x32.png", 32, 1),
    ("icon_32x32@2x.png", 32, 2),
    ("icon_128x128.png", 128, 1),
    ("icon_128x128@2x.png", 128, 2),
    ("icon_256x256.png", 256, 1),
    ("icon_256x256@2x.png", 256, 2),
    ("icon_512x512.png", 512, 1),
    ("icon_512x512@2x.png", 512, 2)
]

for slot in slots {
    guard let png = renderPNG(pt: slot.pt, scale: slot.scale) else {
        fputs("Failed to render \(slot.filename)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetURL.appendingPathComponent(slot.filename))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetURL.path, "-o", outputIcnsPath]
try proc.run()
proc.waitUntilExit()

if proc.terminationStatus != 0 {
    fputs("iconutil failed with exit code \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}
