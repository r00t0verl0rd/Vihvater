import AppKit
let size = 1024
let image = NSImage(size: NSSize(width: size,height: size), flipped: false) { rect in
    let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 92,dy: 92), xRadius: 190,yRadius: 190)
    NSGradient(starting: NSColor(srgbRed: 0.12,green: 0.20,blue: 0.36,alpha: 1),
               ending: NSColor(srgbRed: 0.04,green: 0.07,blue: 0.14,alpha: 1))?.draw(in: shape,angle: -90)
    NSColor.white.withAlphaComponent(0.9).setStroke()
    let screen = NSBezierPath(roundedRect: NSRect(x: 242,y: 322,width: 540,height: 380), xRadius: 45,yRadius: 45)
    screen.lineWidth = 27; screen.stroke()
    NSColor(srgbRed: 1,green: 0.30,blue: 0.32,alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 635,y: 550,width: 82,height: 82)).fill()
    NSColor(srgbRed: 0.32,green: 0.74,blue: 1,alpha: 1).setStroke()
    let pen = NSBezierPath()
    pen.move(to: NSPoint(x: 309,y: 401))
    pen.curve(to: NSPoint(x: 562,y: 570),controlPoint1: NSPoint(x: 450,y: 690),controlPoint2: NSPoint(x: 415,y: 320))
    pen.lineWidth = 39; pen.lineCapStyle = .round; pen.stroke()
    return true
}
guard CommandLine.arguments.count == 2, let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
