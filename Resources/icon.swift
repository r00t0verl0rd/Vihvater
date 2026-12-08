import AppKit

// Soft, light macOS artwork, rendered at 1024 px and downsampled by build.sh.
// Keep the full-size tile, with a simple ink gesture and capture accent.
let size = 1024
func rgb(_ r: CGFloat,_ g: CGFloat,_ b: CGFloat,_ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed:r,green:g,blue:b,alpha:a)
}
let image = NSImage(size:NSSize(width:size,height:size),flipped:false) { rect in
    let body = NSBezierPath(roundedRect:rect.insetBy(dx:18,dy:18),xRadius:226,yRadius:226)
    NSGraphicsContext.saveGraphicsState()
    body.addClip()
    NSGradient(starting:rgb(0.995,0.995,1),ending:rgb(0.855,0.895,0.985))?.draw(in:body,angle:-62)

    // Diffuse pastel light, rather than a dark frame or neon outline.
    NSGradient(starting:rgb(0.78,0.72,1,0.30),ending:rgb(0.78,0.72,1,0))?
        .draw(fromCenter:CGPoint(x:840,y:240),radius:0,toCenter:CGPoint(x:840,y:240),radius:650,
              options:[.drawsAfterEndingLocation])
    let rim = NSBezierPath(roundedRect:rect.insetBy(dx:23,dy:23),xRadius:221,yRadius:221)
    rgb(1,1,1,0.84).setStroke(); rim.lineWidth = 6; rim.stroke()

    // Two rounded capture corners suggest a screen without a heavy border.
    let corners = NSBezierPath()
    corners.move(to:CGPoint(x:156,y:610))
    corners.line(to:CGPoint(x:156,y:723))
    corners.curve(to:CGPoint(x:231,y:798),controlPoint1:CGPoint(x:156,y:765),controlPoint2:CGPoint(x:189,y:798))
    corners.line(to:CGPoint(x:369,y:798))
    corners.move(to:CGPoint(x:868,y:414))
    corners.line(to:CGPoint(x:868,y:301))
    corners.curve(to:CGPoint(x:793,y:226),controlPoint1:CGPoint(x:868,y:259),controlPoint2:CGPoint(x:835,y:226))
    corners.line(to:CGPoint(x:655,y:226))
    corners.lineWidth = 32; corners.lineCapStyle = .round; corners.lineJoinStyle = .round
    rgb(0.48,0.54,0.74,0.59).setStroke(); corners.stroke()

    // One recognizable calligraphic gesture, generously sized for Finder.
    let ink = NSBezierPath()
    ink.move(to:CGPoint(x:180,y:351))
    ink.curve(to:CGPoint(x:390,y:727),controlPoint1:CGPoint(x:250,y:438),controlPoint2:CGPoint(x:306,y:768))
    ink.curve(to:CGPoint(x:535,y:438),controlPoint1:CGPoint(x:495,y:676),controlPoint2:CGPoint(x:437,y:441))
    ink.curve(to:CGPoint(x:835,y:728),controlPoint1:CGPoint(x:623,y:431),controlPoint2:CGPoint(x:750,y:680))
    ink.curve(to:CGPoint(x:560,y:324),controlPoint1:CGPoint(x:779,y:555),controlPoint2:CGPoint(x:674,y:321))
    ink.curve(to:CGPoint(x:377,y:590),controlPoint1:CGPoint(x:433,y:328),controlPoint2:CGPoint(x:443,y:609))
    ink.curve(to:CGPoint(x:180,y:351),controlPoint1:CGPoint(x:327,y:576),controlPoint2:CGPoint(x:248,y:423))
    ink.close()
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = rgb(0.33,0.36,0.73,0.18)
    shadow.shadowBlurRadius = 28
    shadow.shadowOffset = CGSize(width:0,height:-13)
    shadow.set()
    rgb(0.37,0.51,0.90).setFill(); ink.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors:[rgb(0.28,0.72,0.88),rgb(0.36,0.49,0.89),rgb(0.62,0.39,0.85)])?
        .draw(in:ink,angle:20)

    // Small coral recording accent on the airy canvas.
    let dot = NSBezierPath(ovalIn:CGRect(x:771,y:765,width:92,height:92))
    NSGradient(starting:rgb(1,0.56,0.53),ending:rgb(0.94,0.30,0.43))?.draw(in:dot,angle:-90)
    NSGraphicsContext.restoreGraphicsState()
    return true
}

guard CommandLine.arguments.count == 2,let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data:tiff),let png = rep.representation(using:.png,properties:[:]) else { exit(1) }
try png.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
