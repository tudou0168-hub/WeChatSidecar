import AppKit

let iconDir = URL(fileURLWithPath: CommandLine.arguments[1])
let g = NSImage(size: NSSize(width: 1024, height: 1024))
g.lockFocus()
let bounds = NSRect(x: 56, y: 56, width: 912, height: 912)
let path = NSBezierPath(roundedRect: bounds, xRadius: 208, yRadius: 208)
NSGradient(
  starting: NSColor(srgbRed: 0.11, green: 0.74, blue: 0.58, alpha: 1),
  ending: NSColor(srgbRed: 0.01, green: 0.39, blue: 0.34, alpha: 1))!.draw(in: path, angle: -75)
NSColor.white.setFill()
NSBezierPath(
  roundedRect: NSRect(x: 201, y: 311, width: 619, height: 454), xRadius: 132, yRadius: 132
).fill()
let p = NSBezierPath()
p.move(to: NSPoint(x: 316, y: 350))
p.line(to: NSPoint(x: 316, y: 217))
p.line(to: NSPoint(x: 489, y: 349))
p.close()
p.fill()
NSColor(srgbRed: 0.035, green: 0.54, blue: 0.45, alpha: 1).setFill()
for (x, y, w, h) in [(330, 574, 229, 51), (330, 448, 160, 51), (641, 440, 51, 192)] {
  NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 25, yRadius: 25)
    .fill()
}
g.unlockFocus()
for n in [16, 32, 128, 256, 512] {
  for s in [1, 2] {
    let r = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: n * s, pixelsHigh: n * s, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    NSGraphicsContext.current!.imageInterpolation = .high
    g.draw(in: NSRect(x: 0, y: 0, width: n * s, height: n * s))
    NSGraphicsContext.restoreGraphicsState()
    let name = "icon_\(n)x\(n)" + (s == 2 ? "@2x" : "") + ".png"
    try r.representation(using: .png, properties: [:])!.write(
      to: iconDir.appendingPathComponent(name))
  }
}
