import AppKit
let destination = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let image = NSImage(size: NSSize(width: pixels, height: pixels))
        image.lockFocus()
        let unit = CGFloat(pixels) / 1024
        NSColor(calibratedRed: 0.08, green: 0.34, blue: 0.33, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 24*unit, y: 24*unit, width: 976*unit, height: 976*unit), xRadius: 220*unit, yRadius: 220*unit).fill()
        NSColor(calibratedRed: 0.91, green: 0.96, blue: 0.92, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 180*unit, y: 265*unit, width: 664*unit, height: 505*unit), xRadius: 135*unit, yRadius: 135*unit).fill()
        let tail = NSBezierPath(); tail.move(to: NSPoint(x: 265*unit, y: 320*unit)); tail.line(to: NSPoint(x: 265*unit, y: 175*unit)); tail.line(to: NSPoint(x: 430*unit, y: 310*unit)); tail.close(); tail.fill()
        NSColor(calibratedRed: 0.12, green: 0.46, blue: 0.43, alpha: 1).setFill()
        for (index, height) in [110, 205, 310, 205, 110].enumerated() {
            NSBezierPath(roundedRect: NSRect(x: CGFloat(300 + index * 88)*unit, y: CGFloat(520-height/2)*unit, width: 54*unit, height: CGFloat(height)*unit), xRadius: 27*unit, yRadius: 27*unit).fill()
        }
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { fatalError("PNG") }
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try png.write(to: URL(fileURLWithPath: destination).appendingPathComponent(name))
    }
}
