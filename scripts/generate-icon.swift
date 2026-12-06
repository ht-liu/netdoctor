import AppKit
import Foundation

let output = CommandLine.arguments.dropFirst().first ?? "AppIcon-1024.png"
let size = NSSize(width: 1024, height: 1024)
let image = NSImage(size: size)
image.lockFocus()

guard let context = NSGraphicsContext.current?.cgContext else {
    fatalError("No graphics context")
}

let outer = NSRect(x: 52, y: 52, width: 920, height: 920)
let rounded = NSBezierPath(roundedRect: outer, xRadius: 208, yRadius: 208)

let gradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.035, green: 0.09, blue: 0.22, alpha: 1),
    NSColor(calibratedRed: 0.025, green: 0.25, blue: 0.34, alpha: 1)
])!
gradient.draw(in: rounded, angle: -55)

context.saveGState()
rounded.addClip()

let glow = NSGradient(colors: [
    NSColor(calibratedRed: 0.10, green: 0.75, blue: 0.92, alpha: 0.42),
    NSColor(calibratedRed: 0.10, green: 0.75, blue: 0.92, alpha: 0)
])!
glow.draw(in: NSRect(x: -80, y: 430, width: 920, height: 920), relativeCenterPosition: .zero)

context.restoreGState()

let ringColor = NSColor(calibratedRed: 0.24, green: 0.91, blue: 0.98, alpha: 1)
let green = NSColor(calibratedRed: 0.23, green: 0.88, blue: 0.61, alpha: 1)
let white = NSColor(calibratedWhite: 0.98, alpha: 1)

// Three staggered network arcs, centered on a diagnostic lens.
for (index, radius) in [250.0, 330.0, 410.0].enumerated() {
    let path = NSBezierPath()
    path.appendArc(
        withCenter: NSPoint(x: 500, y: 462),
        radius: radius,
        startAngle: 30,
        endAngle: 150
    )
    path.lineWidth = CGFloat(36 - index * 5)
    path.lineCapStyle = .round
    ringColor.withAlphaComponent(0.92 - Double(index) * 0.18).setStroke()
    path.stroke()
}

// Network nodes.
for point in [NSPoint(x: 500, y: 700), NSPoint(x: 274, y: 554), NSPoint(x: 726, y: 554)] {
    let node = NSBezierPath(ovalIn: NSRect(x: point.x - 28, y: point.y - 28, width: 56, height: 56))
    green.setFill()
    node.fill()
    let inner = NSBezierPath(ovalIn: NSRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20))
    white.withAlphaComponent(0.95).setFill()
    inner.fill()
}

// Diagnostic magnifier: readable silhouette at 16 px.
let lensRect = NSRect(x: 352, y: 260, width: 310, height: 310)
let lens = NSBezierPath(ovalIn: lensRect)
lens.lineWidth = 54
white.setStroke()
lens.stroke()

let glass = NSBezierPath(ovalIn: lensRect.insetBy(dx: 32, dy: 32))
NSColor(calibratedRed: 0.08, green: 0.42, blue: 0.55, alpha: 0.55).setFill()
glass.fill()

let handle = NSBezierPath()
handle.move(to: NSPoint(x: 614, y: 290))
handle.line(to: NSPoint(x: 760, y: 144))
handle.lineWidth = 66
handle.lineCapStyle = .round
white.setStroke()
handle.stroke()

let innerSignal = NSBezierPath()
innerSignal.move(to: NSPoint(x: 442, y: 430))
innerSignal.curve(
    to: NSPoint(x: 572, y: 430),
    controlPoint1: NSPoint(x: 476, y: 500),
    controlPoint2: NSPoint(x: 538, y: 500)
)
innerSignal.lineWidth = 22
innerSignal.lineCapStyle = .round
green.setStroke()
innerSignal.stroke()

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("Unable to encode PNG")
}
try png.write(to: URL(fileURLWithPath: output))
print(output)
