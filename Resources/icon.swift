import AppKit

// Full-bleed, resolution-independent Dock icon. The status item uses the
// same canvas/ink/record motif in simplified monochrome form.
let size = 1024
func rgb(_ r: CGFloat,_ g: CGFloat,_ b: CGFloat,_ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed:r,green:g,blue:b,alpha:a)
}
let image = NSImage(size:NSSize(width:size,height:size),flipped:false) { rect in
    let body = NSBezierPath(roundedRect:rect.insetBy(dx:18,dy:18),xRadius:222,yRadius:222)
    NSGraphicsContext.saveGraphicsState()
    body.addClip()
    NSGradient(starting:rgb(0.19,0.22,0.29),ending:rgb(0.045,0.052,0.075))?.draw(in:body,angle:-62)

    // Soft light catching the edges of a dark graphite canvas.
    NSGradient(starting:rgb(0.33,0.46,0.65,0.26),ending:rgb(0.12,0.16,0.23,0))?
        .draw(fromCenter:CGPoint(x:195,y:895),radius:0,toCenter:CGPoint(x:195,y:895),radius:850,
              options:[.drawsAfterEndingLocation])
    let inset = NSBezierPath(roundedRect:rect.insetBy(dx:34,dy:34),xRadius:204,yRadius:204)
    rgb(1,1,1,0.13).setStroke(); inset.lineWidth = 3; inset.stroke()

    // Screen outline has generous optical weight and an open REC corner.
    let screen = NSBezierPath()
    screen.move(to:CGPoint(x:700,y:800))
    screen.line(to:CGPoint(x:220,y:800))
    screen.curve(to:CGPoint(x:124,y:704),controlPoint1:CGPoint(x:167,y:800),controlPoint2:CGPoint(x:124,y:757))
    screen.line(to:CGPoint(x:124,y:313))
    screen.curve(to:CGPoint(x:220,y:217),controlPoint1:CGPoint(x:124,y:260),controlPoint2:CGPoint(x:167,y:217))
    screen.line(to:CGPoint(x:804,y:217))
    screen.curve(to:CGPoint(x:900,y:313),controlPoint1:CGPoint(x:857,y:217),controlPoint2:CGPoint(x:900,y:260))
    screen.line(to:CGPoint(x:900,y:640))
    screen.lineWidth = 25; screen.lineCapStyle = .round; screen.lineJoinStyle = .round
    rgb(0.87,0.92,1,0.9).setStroke(); screen.stroke()

    // Large, pressure-shaped ink flourish: tapered points, thick shoulders,
    // a cool cyan-to-violet gradient, no text or tiny decorative details.
    let ink = NSBezierPath()
    ink.move(to:CGPoint(x:199,y:344))
    ink.curve(to:CGPoint(x:402,y:704),controlPoint1:CGPoint(x:261,y:428),controlPoint2:CGPoint(x:321,y:756))
    ink.curve(to:CGPoint(x:536,y:437),controlPoint1:CGPoint(x:482,y:654),controlPoint2:CGPoint(x:451,y:440))
    ink.curve(to:CGPoint(x:818,y:733),controlPoint1:CGPoint(x:613,y:432),controlPoint2:CGPoint(x:731,y:674))
    ink.curve(to:CGPoint(x:562,y:349),controlPoint1:CGPoint(x:764,y:567),controlPoint2:CGPoint(x:663,y:342))
    ink.curve(to:CGPoint(x:383,y:587),controlPoint1:CGPoint(x:446,y:355),controlPoint2:CGPoint(x:441,y:597))
    ink.curve(to:CGPoint(x:199,y:344),controlPoint1:CGPoint(x:338,y:581),controlPoint2:CGPoint(x:267,y:415))
    ink.close()
    NSGraphicsContext.saveGraphicsState()
    let glow = NSShadow()
    glow.shadowColor = rgb(0.21,0.63,1,0.38)
    glow.shadowBlurRadius = 45
    glow.shadowOffset = .zero
    glow.set()
    rgb(0.25,0.72,1).setFill(); ink.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors:[rgb(0.25,0.96,1),rgb(0.28,0.59,1),rgb(0.72,0.39,1)])?
        .draw(in:ink,angle:18)

    // Distinct recording accent, readable at Dock and Finder sizes.
    let outerDot = NSBezierPath(ovalIn:CGRect(x:765,y:707,width:144,height:144))
    rgb(1,0.24,0.31,0.17).setFill(); outerDot.fill()
    let dot = NSBezierPath(ovalIn:CGRect(x:787,y:729,width:100,height:100))
    NSGradient(starting:rgb(1,0.49,0.40),ending:rgb(0.98,0.14,0.28))?.draw(in:dot,angle:-90)
    rgb(1,0.77,0.7,0.65).setStroke(); dot.lineWidth = 3; dot.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return true
}

guard CommandLine.arguments.count == 2,let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data:tiff),let png = rep.representation(using:.png,properties:[:]) else { exit(1) }
try png.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
