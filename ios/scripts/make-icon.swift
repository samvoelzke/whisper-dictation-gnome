// Renders the iOS app icon (1024 px, full bleed – iOS applies the mask) with the brand gradient,
// a white waveform on system red.
// Usage: swift scripts/make-icon.swift WhisperRekorder/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png
import AppKit

let output = URL(filePath: CommandLine.arguments[1])
let px = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let s = CGFloat(px)
let rect = NSRect(x: 0, y: 0, width: s, height: s)
// System red, slightly lighter at the top – like Apple's own icons.
NSGradient(colors: [
    NSColor(red: 1.0, green: 0.42, blue: 0.38, alpha: 1),
    NSColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1),
])!.draw(in: rect, angle: -90)

let heights: [CGFloat] = [0.22, 0.42, 0.68, 0.9, 0.58, 0.78, 0.46, 0.28]
let barWidth = s * 0.055
let gap = s * 0.034
let total = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
var x = s / 2 - total / 2
NSColor.white.setFill()
for h in heights {
    let height = s * 0.5 * h
    let bar = NSRect(x: x, y: s / 2 - height / 2, width: barWidth, height: height)
    NSBezierPath(roundedRect: bar, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
    x += barWidth + gap
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: output)
