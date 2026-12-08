import AppKit
import CoreGraphics

enum DrawingTool: Int {
    case inkBrush, marker, eraser, cursor

    // A single width calculation for the rendered stroke, cursor and readout.
    func nominalDiameter(_ thickness: CGFloat) -> CGFloat {
        thickness * (self == .marker || self == .eraser ? 4 : 1)
    }
}

// A rigid 45-degree chisel nib. Its broad edge is the nominal width;
// the narrow edge is 24% as wide. The same geometry drives the cursor.
private enum ChiselNib {
    static func corners(at p: CGPoint, width: CGFloat) -> [CGPoint] {
        let q: CGFloat = 0.7071067811865476
        let a: CGFloat = width / 2
        let b: CGFloat = width * 0.12
        let offsets: [(CGFloat,CGFloat)] = [(-a,-b),(a,-b),(a,b),(-a,b)]
        var result: [CGPoint] = []
        for (u,v) in offsets {
            let x: CGFloat = p.x + q * (u + v)
            let y: CGFloat = p.y + q * (v - u)
            result.append(CGPoint(x:x,y:y))
        }
        return result
    }

    private static func cross(_ a: CGPoint,_ b: CGPoint,_ c: CGPoint) -> CGFloat {
        (b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x)
    }
    // Convex hull of the nib at both ends of a short movement is its exact
    // swept footprint. Every polygon winds the same way, so overlaps within
    // a stroke are filled once, without dark seams or round caps.
    static func sweep(_ path: CGMutablePath, from a: CGPoint, to b: CGPoint, width: CGFloat) {
        let points = (corners(at:a,width:width)+corners(at:b,width:width)).sorted {
            $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x
        }
        var lower: [CGPoint] = [], upper: [CGPoint] = []
        for p in points {
            while lower.count >= 2 && cross(lower[lower.count-2],lower[lower.count-1],p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        for p in points.reversed() {
            while upper.count >= 2 && cross(upper[upper.count-2],upper[upper.count-1],p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        let hull = Array(lower.dropLast())+Array(upper.dropLast())
        guard let first = hull.first,hull.count >= 3 else { return }
        path.move(to:first)
        for p in hull.dropFirst() { path.addLine(to:p) }
        path.closeSubpath()
    }
}

final class InkView: NSView {
    private struct Sample {
        var point: CGPoint
        var radius: CGFloat
    }
    private final class Stroke {
        let color: NSColor
        let width: CGFloat
        let tool: DrawingTool
        let smoothing: CGFloat
        let pressureAllowed: Bool
        var sensitivity: CGFloat = 0.5
        var trail: CGFloat = 0.45
        var usesPressure = false
        var samples: [Sample] = []
        var committed = CGMutablePath()
        var tail = CGMutablePath()
        var committedCount = 0
        var committedBounds = CGRect.null
        var tailBounds = CGRect.null
        var raw = CGPoint.zero
        var timestamp: TimeInterval = 0
        var pressure: CGFloat = 0.5
        var speed: CGFloat = 0
        var bounds: CGRect {
            let b = committedBounds.union(tailBounds)
            return tool == .inkBrush ? b.insetBy(dx:-width*0.8-4,dy:-width*0.8-4) : b
        }
        init(color: NSColor, width: CGFloat, tool: DrawingTool,
             smoothing: CGFloat, pressureAllowed: Bool) {
            self.color = color; self.width = width; self.tool = tool
            self.smoothing = smoothing; self.pressureAllowed = pressureAllowed
        }
    }
    var ink = NSColor.systemBlue
    var thickness: CGFloat = 4 { didSet { refreshDrawingCursor() } }
    var pressureEnabled = true
    var pressureSensitivity: CGFloat = 0.5
    var brushTrail: CGFloat = 0.45
    var allowWindowDrag = false { didSet {
        if !allowWindowDrag {
            optionGeometry = false; geometryStart = nil
            needsDisplay = true
            refreshDrawingCursor()
        }
    } }
    private var optionGeometry = false
    private var geometryVisible: Bool { editingGeometry || optionGeometry || geometryStart != nil }
    func updateModifiers(_ flags: NSEvent.ModifierFlags) {
        let next = allowWindowDrag && flags.contains(.option)
        if next != optionGeometry {
            optionGeometry = next
            needsDisplay = true
            window?.invalidateCursorRects(for:self)
        }
        if geometryStart != nil { changeGeometry(keepingAspect:flags.contains(.shift)) }
        updateCursorUnderPointer()
    }
    override func flagsChanged(with event: NSEvent) {
        updateModifiers(event.modifierFlags)
        super.flagsChanged(with:event)
    }
    var editingGeometry = false { didSet {
        if oldValue != editingGeometry { needsDisplay = true; refreshDrawingCursor() }
    } }
    var onGeometryChange: (() -> Void)?
    var onGeometryEnd: (() -> Void)?
    private var geometryStart: (mouse: CGPoint, frame: CGRect, screen: CGRect, edges: Int)?
    private let grip: CGFloat = 18
    private func resizeEdges(at point: CGPoint) -> Int {
        var e = 0
        if point.x <= grip { e |= 1 }
        else if point.x >= bounds.width-grip { e |= 2 }
        if point.y <= grip { e |= 4 }
        else if point.y >= bounds.height-grip { e |= 8 }
        return e
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        guard geometryVisible else {
            addCursorRect(bounds,cursor:drawingCursor())
            return
        }
        addCursorRect(bounds,cursor:.openHand)
        addCursorRect(CGRect(x:0,y:0,width:grip,height:bounds.height),cursor:.resizeLeftRight)
        addCursorRect(CGRect(x:bounds.width-grip,y:0,width:grip,height:bounds.height),cursor:.resizeLeftRight)
        addCursorRect(CGRect(x:0,y:0,width:bounds.width,height:grip),cursor:.resizeUpDown)
        addCursorRect(CGRect(x:0,y:bounds.height-grip,width:bounds.width,height:grip),cursor:.resizeUpDown)
        for x in [CGFloat(0),bounds.width-grip] {
            for y in [CGFloat(0),bounds.height-grip] {
                addCursorRect(CGRect(x:x,y:y,width:grip,height:grip),cursor:.crosshair)
            }
        }
    }
    private var cachedCursor: NSCursor?
    private var pointerTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        if let old = pointerTracking { removeTrackingArea(old) }
        let area = NSTrackingArea(rect:.zero,
            options:[.activeAlways,.inVisibleRect,.mouseEnteredAndExited,.mouseMoved,.cursorUpdate],
            owner:self,userInfo:nil)
        pointerTracking = area
        addTrackingArea(area)
        super.updateTrackingAreas()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        refreshDrawingCursor()
    }
    private func cursor(at point: CGPoint) -> NSCursor {
        if geometryVisible {
            let e = resizeEdges(at:point)
            if e == 0 { return geometryStart == nil ? .openHand : .closedHand }
            if e & 3 != 0 && e & 12 != 0 { return .crosshair }
            return e & 3 != 0 ? .resizeLeftRight : .resizeUpDown
        }
        return drawingCursor()
    }
    // Never set the drawing cursor on the toolbar, a popover or another
    // application's window. Track events independently of key-window status.
    func updateCursorUnderPointer() {
        guard let w = window,w.isVisible,!w.ignoresMouseEvents else { return }
        let screenPoint = NSEvent.mouseLocation
        let local = convert(w.convertPoint(fromScreen:screenPoint),from:nil)
        guard bounds.contains(local),
            NSWindow.windowNumber(at:screenPoint,belowWindowWithWindowNumber:0) == w.windowNumber else { return }
        cursor(at:local).set()
    }
    private func refreshDrawingCursor() {
        cachedCursor = nil
        // Build now rather than waiting until the first cursor-rect update.
        _ = drawingCursor()
        window?.invalidateCursorRects(for:self)
        updateCursorUnderPointer()
    }
    private func pointerEvent(_ event: NSEvent) {
        let next = allowWindowDrag && event.modifierFlags.contains(.option)
        if next != optionGeometry {
            optionGeometry = next
            needsDisplay = true
            window?.invalidateCursorRects(for:self)
        }
        // Tracking events carry the actual receiver even on non-key overlays.
        guard let w = window,w.isVisible,!w.ignoresMouseEvents else { return }
        let local = convert(event.locationInWindow,from:nil)
        if bounds.contains(local) { cursor(at:local).set() }
    }
    override func mouseEntered(with event: NSEvent) { pointerEvent(event) }
    override func mouseMoved(with event: NSEvent) { pointerEvent(event) }
    override func cursorUpdate(with event: NSEvent) { pointerEvent(event) }
    override func mouseExited(with event: NSEvent) {
        // Leave the next window's cursor alone.
        if geometryStart == nil && optionGeometry {
            optionGeometry = false; needsDisplay = true; window?.invalidateCursorRects(for:self)
        }
    }
    private func drawingCursor() -> NSCursor {
        if tool == .cursor { return .arrow }
        if let cachedCursor = cachedCursor { return cachedCursor }

        let selectedTool = tool
        let diameter = selectedTool.nominalDiameter(thickness)
        let radius = diameter/2
        let erasing = selectedTool == .eraser
        let side = ceil(diameter + (erasing ? 8 : 30))
        // Flipped drawing coordinates and top-left hot spot share an origin.
        let center = CGPoint(x:radius+4,y:radius+(erasing ? 4 : 26))
        let image = NSImage(size:CGSize(width:side,height:side),flipped:true) { _ in
            func outline(_ path: NSBezierPath, fill: NSColor? = nil, width: CGFloat = 1) {
                if let fill = fill { fill.setFill(); path.fill() }
                path.lineJoinStyle = .round; path.lineCapStyle = .round
                NSColor.black.setStroke(); path.lineWidth = width+2; path.stroke()
                NSColor.white.setStroke(); path.lineWidth = width; path.stroke()
            }
            // Exact nominal diameter in points; nothing is filled inside the
            // ring. At low pen pressure the actual ink can be narrower.
            if selectedTool == .marker {
                let nib = NSBezierPath()
                let points = ChiselNib.corners(at:center,width:diameter)
                if let first = points.first {
                    nib.move(to:first)
                    for p in points.dropFirst() { nib.line(to:p) }
                    nib.close()
                }
                outline(nib,width:0.9)
            } else {
                let circle = NSBezierPath(ovalIn:CGRect(x:center.x-radius,y:center.y-radius,
                                                        width:diameter,height:diameter))
                outline(circle,width:0.9)
            }
            guard !erasing else { return true }

            // Place the small tool silhouette above/right of the ring so it
            // never covers the actual contact point or the newly drawn ink.
            let origin = CGPoint(x:center.x+radius+1,y:center.y-radius-22)
            func point(_ x: CGFloat,_ y: CGFloat) -> CGPoint {
                CGPoint(x:origin.x+x,y:origin.y+y)
            }
            func polygon(_ points: [(CGFloat,CGFloat)]) -> NSBezierPath {
                let path = NSBezierPath()
                if let first = points.first {
                    path.move(to:point(first.0,first.1))
                    for p in points.dropFirst() { path.line(to:point(p.0,p.1)) }
                    path.close()
                }
                return path
            }
            let dark = NSColor(white:0.18,alpha:1)
            let light = NSColor(white:0.94,alpha:1)
            if selectedTool == .inkBrush {
                // Slanted handle, ferrule, and tapered curved bristles.
                let handle = polygon([(9,9),(18,0.8),(21,3.8),(12,13)])
                outline(handle,fill:dark,width:0.9)
                let ferrule = polygon([(7.2,10.5),(10.2,8),(14.2,12),(11.6,15)])
                outline(ferrule,fill:light,width:0.9)
                let bristles = NSBezierPath()
                bristles.move(to:point(7.5,12))
                bristles.curve(to:point(1,21.5),controlPoint1:point(3,12.5),controlPoint2:point(4,17.5))
                bristles.curve(to:point(11.5,15),controlPoint1:point(6.5,22),controlPoint2:point(12,19))
                bristles.close()
                outline(bristles,fill:dark,width:0.9)
            } else {
                // The highlighter is a diagonal bar with a broad chisel nib.
                let body = polygon([(4,13),(16,1),(22,7),(10,19)])
                outline(body,fill:dark,width:0.9)
                let nib = polygon([(4,13),(10,19),(5.5,22),(1,17.5)])
                outline(nib,fill:light,width:0.9)
                let stripe = NSBezierPath()
                stripe.move(to:point(8.5,10)); stripe.line(to:point(14.5,16))
                outline(stripe,width:0.75)
            }
            return true
        }
        let cursor = NSCursor(image:image,hotSpot:center)
        cachedCursor = cursor
        return cursor
    }
    private func drawGeometryHandles() {
        let border = bounds.insetBy(dx:2,dy:2)
        NSColor.systemBlue.setStroke()
        let path = NSBezierPath(rect:border); path.lineWidth = 3; path.stroke()
        NSColor.white.setFill()
        for x in [CGFloat(6),bounds.midX,bounds.maxX-6] {
            for y in [CGFloat(6),bounds.midY,bounds.maxY-6] {
                if x == bounds.midX && y == bounds.midY { continue }
                NSBezierPath(roundedRect:CGRect(x:x-4,y:y-4,width:8,height:8),xRadius:2,yRadius:2).fill()
            }
        }
        let title = "⌥ края — размер · ⌥⇧ — пропорции · внутри — перемещение" as NSString
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:13,weight:.medium),.foregroundColor:NSColor.white]
        let size = title.size(withAttributes:attrs)
        if bounds.width > size.width+30 {
            let bubble = CGRect(x:bounds.midX-size.width/2-12,y:14,width:size.width+24,height:size.height+12)
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect:bubble,xRadius:7,yRadius:7).fill()
            title.draw(at:CGPoint(x:bubble.minX+12,y:bubble.minY+6),withAttributes:attrs)
        }
    }
    private func changeGeometry(keepingAspect: Bool) {
        guard let start = geometryStart,let window = window else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x-start.mouse.x,dy = mouse.y-start.mouse.y
        let f = start.frame,limit = start.screen
        let e = start.edges
        var next = f
        if e == 0 {
            next.origin.x = min(max(f.minX+dx,limit.minX),limit.maxX-f.width)
            next.origin.y = min(max(f.minY+dy,limit.minY),limit.maxY-f.height)
        } else if keepingAspect {
            // Keep the opposite corner (or opposite edge midpoint) fixed.
            // Project corner motion onto the original diagonal. For an
            // edge, the orthogonal dimension expands symmetrically.
            let sx: CGFloat = e & 1 != 0 ? -1 : (e & 2 != 0 ? 1 : 0)
            let sy: CGFloat = e & 4 != 0 ? 1 : (e & 8 != 0 ? -1 : 0)
            let ax = sx < 0 ? f.maxX : (sx > 0 ? f.minX : f.midX)
            let ay = sy < 0 ? f.maxY : (sy > 0 ? f.minY : f.midY)
            let vx = sx*f.width,vy = sy*f.height
            let lengthSquared = vx*vx+vy*vy
            let requested = 1+(vx*dx+vy*dy)/max(1,lengthSquared)
            let maxWidth = sx < 0 ? ax-limit.minX :
                (sx > 0 ? limit.maxX-ax : 2*min(ax-limit.minX,limit.maxX-ax))
            let maxHeight = sy < 0 ? ay-limit.minY :
                (sy > 0 ? limit.maxY-ay : 2*min(ay-limit.minY,limit.maxY-ay))
            let upper = max(0.01,min(maxWidth/f.width,maxHeight/f.height))
            let lower = min(upper,max(240/f.width,160/f.height))
            let scale = max(lower,min(upper,requested))
            let width = f.width*scale,height = f.height*scale
            let x = sx < 0 ? ax-width : (sx > 0 ? ax : ax-width/2)
            let y = sy < 0 ? ay-height : (sy > 0 ? ay : ay-height/2)
            next = CGRect(x:x,y:y,width:width,height:height)
            // Do not round the two dimensions independently: preserve ratio.
        } else {
            var l = f.minX,r = f.maxX,b = f.minY,t = f.maxY
            if e & 1 != 0 { l = min(r-240,max(limit.minX,f.minX+dx)) }
            if e & 2 != 0 { r = max(l+240,min(limit.maxX,f.maxX+dx)) }
            if e & 4 != 0 { t = max(b+160,min(limit.maxY,f.maxY+dy)) }
            if e & 8 != 0 { b = min(t-160,max(limit.minY,f.minY+dy)) }
            next = CGRect(x:l,y:b,width:r-l,height:t-b).integral
        }
        if next != window.frame {
            window.setFrame(next,display:true)
            needsDisplay = true
            window.invalidateCursorRects(for:self)
            onGeometryChange?()
        }
    }
    private let smoothing: CGFloat = 1
    var tool: DrawingTool = .inkBrush { didSet { refreshDrawingCursor() } }
    var paper: NSColor? = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1) { didSet { needsDisplay = true } }
    private var strokes: [Stroke] = []
    private var undone: [Stroke] = []
    private var active: Stroke?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clear(dirtyRect)
        (paper ?? NSColor.black.withAlphaComponent(0.01)).setFill(); dirtyRect.fill()
        // Composite the ink separately so an eraser never erases the paper.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        for stroke in strokes where stroke.bounds.insetBy(dx:-2,dy:-2).intersects(dirtyRect) {
            render(stroke,ctx)
        }
        if let active = active { render(active,ctx) }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
        if geometryVisible { drawGeometryHandles() }
    }

    private func render(_ stroke: Stroke, _ ctx: CGContext) {
        ctx.saveGState()
        if stroke.tool == .eraser {
            ctx.setBlendMode(.clear); ctx.setFillColor(NSColor.black.cgColor)
        } else {
            ctx.setFillColor(stroke.color.cgColor)
        }
        // Fill all overlapping ribbons in one nonzero-winding operation.
        // Opacity is applied once, not once for every input sample.
        if stroke.tool == .inkBrush && stroke.trail > 0.01 {
            let strength = stroke.trail
            ctx.setShadow(offset:.zero,blur:max(0.5,stroke.width*0.65*strength),
                color:stroke.color.withAlphaComponent(stroke.color.alphaComponent*0.62*strength).cgColor)
        }
        ctx.addPath(stroke.committed); ctx.addPath(stroke.tail)
        ctx.fillPath(using:.winding)
        ctx.restoreGState()
    }

    private func tabletPressure(_ event: NSEvent) -> CGFloat? {
        guard event.type == .tabletPoint || event.subtype == .tabletPoint else { return nil }
        // Native tablets and MiniPen synthetic tablet-point mouse events.
        let field = event.cgEvent?.getDoubleValueField(.tabletEventPointPressure)
        let raw = field.map { $0 > 0 ? $0 : Double(event.pressure) } ?? Double(event.pressure)
        guard raw.isFinite else { return nil }
        return max(0,min(1,CGFloat(raw)))
    }
    private func distance(_ a: CGPoint,_ b: CGPoint) -> CGFloat { hypot(b.x-a.x,b.y-a.y) }
    private func lerp(_ a: CGPoint,_ b: CGPoint,_ t: CGFloat) -> CGPoint {
        CGPoint(x:a.x+(b.x-a.x)*t,y:a.y+(b.y-a.y)*t)
    }
    private func radius(_ stroke: Stroke) -> CGFloat {
        guard stroke.usesPressure else { return stroke.width/2 }
        // An ink-like response: low pressure stays thin; fast movement is
        // subtly lighter. Maximum pressure at low speed reaches brush size.
        let p = max(0,min(1,stroke.pressure))
        let exponent = 1.65-1.25*stroke.sensitivity
        let velocity = stroke.tool == .inkBrush ? 0.67+0.33/(1+stroke.speed/850) : 1
        let floor: CGFloat = stroke.tool == .inkBrush ? 0.025 : 0.12
        return max(0.12,stroke.width*(floor+(1-floor)*pow(p,exponent))*velocity/2)
    }
    private func disk(_ path: CGMutablePath,_ p: CGPoint,_ r: CGFloat) {
        path.move(to:CGPoint(x:p.x+r,y:p.y))
        path.addArc(center:p,radius:r,startAngle:0,endAngle:.pi*2,clockwise:false)
        path.closeSubpath()
    }
    private func ribbon(_ path: CGMutablePath,_ a: CGPoint,_ b: CGPoint,_ r0: CGFloat,_ r1: CGFloat) {
        let d = distance(a,b)
        if d > 0.0001 {
            let nx = -(b.y-a.y)/d, ny = (b.x-a.x)/d
            path.move(to:CGPoint(x:a.x-nx*r0,y:a.y-ny*r0))
            path.addLine(to:CGPoint(x:b.x-nx*r1,y:b.y-ny*r1))
            path.addLine(to:CGPoint(x:b.x+nx*r1,y:b.y+ny*r1))
            path.addLine(to:CGPoint(x:a.x+nx*r0,y:a.y+ny*r0))
            path.closeSubpath()
        }
        disk(path,b,r1)
    }
    private func unit(_ a: CGPoint,_ b: CGPoint) -> CGPoint {
        let d = distance(a,b)
        return d > 0.001 ? CGPoint(x:(b.x-a.x)/d,y:(b.y-a.y)/d) : .zero
    }
    private func tangent(_ a: CGPoint,_ b: CGPoint,_ c: CGPoint) -> CGPoint {
        let u = unit(a,b), v = unit(b,c)
        if distance(a,b) < 0.001 { return v }
        if distance(b,c) < 0.001 { return u }
        return CGPoint(x:(u.x+v.x)/2,y:(u.y+v.y)/2)
    }
    // Distance-weighted Catmull–Rom-style cubic Hermite interpolation:
    // neighbouring segments share tangent directions, even at irregular
    // input intervals. Chord-sized handles avoid overshooting sharp turns.
    private func segment(_ stroke: Stroke,_ i: Int, into path: CGMutablePath) {
        let points = stroke.samples
        let a = points[i], b = points[i+1]
        let chisel = stroke.tool == .marker
        if !chisel { disk(path,a.point,a.radius) }
        let d = distance(a.point,b.point)
        if stroke.smoothing <= 0.001 || d < 0.001 {
            if chisel { ChiselNib.sweep(path,from:a.point,to:b.point,width:stroke.width) }
            else { ribbon(path,a.point,b.point,a.radius,b.radius) }
            return
        }
        let p0 = points[max(0,i-1)].point
        let p3 = points[min(points.count-1,i+2)].point
        let t0 = tangent(p0,a.point,b.point), t1 = tangent(a.point,b.point,p3)
        let k = d/3
        let c1 = CGPoint(x:a.point.x+t0.x*k,y:a.point.y+t0.y*k)
        let c2 = CGPoint(x:b.point.x-t1.x*k,y:b.point.y-t1.y*k)
        let length = distance(a.point,c1)+distance(c1,c2)+distance(c2,b.point)
        // The old engine used samples up to 18 points apart, causing visible
        // facets. Use fine spatial tessellation, finer still as curvature grows.
        let curve = max(0,length-d)
        let steps = max(1,min(512,Int(ceil(max(length/2.5,sqrt(curve)*6,abs(b.radius-a.radius)/0.25)))))
        var last = a.point, lastR = a.radius
        for j in 1...steps {
            let t = CGFloat(j)/CGFloat(steps), u = 1-t
            let p = CGPoint(x:u*u*u*a.point.x+3*u*u*t*c1.x+3*u*t*t*c2.x+t*t*t*b.point.x,
                            y:u*u*u*a.point.y+3*u*u*t*c1.y+3*u*t*t*c2.y+t*t*t*b.point.y)
            let eased = t*t*(3-2*t)
            let r = a.radius+(b.radius-a.radius)*eased
            if chisel { ChiselNib.sweep(path,from:last,to:p,width:stroke.width) }
            else { ribbon(path,last,p,lastR,r) }
            last = p; lastR = r
        }
    }
    private func invalidate(_ rect: CGRect) {
        guard !rect.isNull, !rect.isEmpty else { return }
        let dirty = rect.insetBy(dx:-3,dy:-3).integral.intersection(bounds)
        if !dirty.isNull && !dirty.isEmpty { setNeedsDisplay(dirty) }
    }
    // Only the two most recent segments remain provisional. Older geometry
    // never needs to be rebuilt; the tail gives immediate visual feedback.
    private func rebuildTail(_ stroke: Stroke, finished: Bool = false) {
        var dirty = stroke.tailBounds
        let count = stroke.samples.count
        let stable = finished ? max(0,count-1) : max(0,count-3)
        if stroke.committedCount < stable {
            let added = CGMutablePath()
            for i in stroke.committedCount..<stable { segment(stroke,i,into:added) }
            let box = added.boundingBoxOfPath
            stroke.committed.addPath(added)
            stroke.committedBounds = stroke.committedBounds.union(box)
            dirty = dirty.union(box)
            stroke.committedCount = stable
        }
        let tail = CGMutablePath()
        if count == 1, let first = stroke.samples.first {
            if stroke.tool == .marker { ChiselNib.sweep(tail,from:first.point,to:first.point,width:stroke.width) }
            else { disk(tail,first.point,first.radius) }
        } else if stroke.committedCount < count-1 {
            for i in stroke.committedCount..<(count-1) { segment(stroke,i,into:tail) }
        }
        stroke.tail = tail
        stroke.tailBounds = tail.isEmpty ? .null : tail.boundingBoxOfPath
        let changed = dirty.union(stroke.tailBounds)
        invalidate(stroke.tool == .inkBrush ? changed.insetBy(dx:-stroke.width-4,dy:-stroke.width-4) : changed)
    }

    override func mouseDown(with event: NSEvent) {
        if (editingGeometry || (allowWindowDrag && event.modifierFlags.contains(.option))),
           let window = window, let screen = window.screen {
            optionGeometry = allowWindowDrag && event.modifierFlags.contains(.option)
            geometryStart = (NSEvent.mouseLocation,window.frame,screen.frame,resizeEdges(at:convert(event.locationInWindow,from:nil)))
            window.makeFirstResponder(self)
            needsDisplay = true
            pointerEvent(event)
            return
        }
        guard tool != .cursor else { return }
        window?.makeKey()
        window?.makeFirstResponder(self)
        pointerEvent(event)
        let p = convert(event.locationInWindow,from:nil)
        let color = tool == .marker ? ink.withAlphaComponent(ink.alphaComponent*0.35) : ink
        let stroke = Stroke(color:color,width:tool.nominalDiameter(thickness),
                            tool:tool,smoothing:max(0,min(1,smoothing)),pressureAllowed:tool == .inkBrush && pressureEnabled)
        stroke.sensitivity = pressureSensitivity; stroke.trail = brushTrail
        if stroke.pressureAllowed, let pressure = tabletPressure(event) {
            stroke.usesPressure = true; stroke.pressure = pressure
        }
        stroke.raw = p; stroke.timestamp = event.timestamp
        stroke.samples.append(Sample(point:p,radius:radius(stroke)))
        active = stroke
        rebuildTail(stroke)
    }
    private func append(_ event: NSEvent,to stroke: Stroke,finishing: Bool) {
        let raw = convert(event.locationInWindow,from:nil)
        let previous = stroke.samples[stroke.samples.count-1].point
        let dt = max(1.0/240,min(0.05,event.timestamp-stroke.timestamp))
        let instantSpeed = min(6000,distance(stroke.raw,raw)/CGFloat(dt))
        let speedWeight = CGFloat(1-exp(-dt/0.028))
        stroke.speed += (instantSpeed-stroke.speed)*speedWeight
        if stroke.pressureAllowed,!finishing,let p = tabletPressure(event) {
            if !stroke.usesPressure {
                stroke.usesPressure = true; stroke.pressure = p
                // Some drivers report tablet pressure only on the first drag.
                if stroke.committedCount == 0 {
                    for i in stroke.samples.indices { stroke.samples[i].radius = radius(stroke) }
                }
            } else {
                let weight = CGFloat(1-exp(-dt/0.018))
                stroke.pressure += (p-stroke.pressure)*weight
            }
        }
        let amount = Double(stroke.smoothing)
        let tau = 0.006+0.028*amount*amount+(stroke.tool == .inkBrush ? 0.014*Double(stroke.trail) : 0)
        let alpha: CGFloat = amount <= 0.001 || finishing ? 1 : CGFloat(1-exp(-dt/tau))
        let p = lerp(previous,raw,alpha)
        let r = radius(stroke)
        if distance(previous,p) > 0.08 || abs(stroke.samples[stroke.samples.count-1].radius-r) > 0.05 {
            stroke.samples.append(Sample(point:p,radius:r))
        } else if finishing && distance(previous,raw) > 0.0001 {
            stroke.samples.append(Sample(point:raw,radius:r))
        }
        stroke.raw = raw; stroke.timestamp = event.timestamp
        if finishing,stroke.tool == .inkBrush,stroke.usesPressure,stroke.samples.count > 1 {
            // Taper only the uncommitted end, over a short physical distance.
            // Avoid retroactively changing the body of the stroke.
            let end = stroke.samples.count-1
            let taperLength = max(3,min(32,stroke.width*(0.8+stroke.trail*1.6)))
            var remaining: CGFloat = 0
            let first = min(end,stroke.committedCount+1)
            for i in stride(from:end,through:first,by:-1) {
                if i < end { remaining += distance(stroke.samples[i].point,stroke.samples[i+1].point) }
                let t = min(1,remaining/taperLength)
                stroke.samples[i].radius *= 0.24+0.76*t*t*(3-2*t)
            }
        }
        rebuildTail(stroke,finished:finishing)
    }
    override func mouseDragged(with event: NSEvent) {
        if geometryStart != nil {
            changeGeometry(keepingAspect:event.modifierFlags.contains(.shift))
            pointerEvent(event)
            return
        }
        guard let stroke = active else { return }
        pointerEvent(event)
        append(event,to:stroke,finishing:false)
    }
    override func mouseUp(with event: NSEvent) {
        if geometryStart != nil {
            changeGeometry(keepingAspect:event.modifierFlags.contains(.shift))
            geometryStart = nil
            optionGeometry = allowWindowDrag && event.modifierFlags.contains(.option)
            needsDisplay = true
            window?.invalidateCursorRects(for:self)
            updateCursorUnderPointer()
            onGeometryEnd?()
            return
        }
        guard let stroke = active else { return }
        pointerEvent(event)
        append(event,to:stroke,finishing:true)
        // Completed paths are retained for undo, not the input samples.
        if !stroke.tail.isEmpty {
            stroke.committed.addPath(stroke.tail)
            stroke.committedBounds = stroke.committedBounds.union(stroke.tailBounds)
            stroke.tail = CGMutablePath(); stroke.tailBounds = .null
        }
        stroke.samples.removeAll(keepingCapacity:false)
        strokes.append(stroke); active = nil; undone.removeAll()
    }
    func undoStroke() { if let s = strokes.popLast() { undone.append(s); invalidate(s.bounds) } }
    func redoStroke() { if let s = undone.popLast() { strokes.append(s); invalidate(s.bounds) } }
    func clear() { strokes.removeAll(); undone.removeAll(); active = nil; needsDisplay = true }
}

// Shared visual metrics for the native toolbar and its color controls.
@MainActor
enum ToolbarStyle {
    static let height: CGFloat = 32
    static let gap: CGFloat = 7
    static let paletteRadius: CGFloat = 9
    static func track(_ bounds: CGRect) -> CGRect { bounds.insetBy(dx:1.5,dy:1.5) }
    static func range(_ track: CGRect) -> CGRect { track.insetBy(dx:7,dy:7) }
    static func shape(_ rect: CGRect) -> NSBezierPath {
        NSBezierPath(roundedRect:rect,xRadius:paletteRadius,yRadius:paletteRadius)
    }
    static func border(_ rect: CGRect) {
        let path = shape(rect)
        NSColor.separatorColor.setStroke(); path.lineWidth = 1; path.stroke()
    }
    static func marker(at p: CGPoint, color: NSColor) {
        let ring = NSBezierPath(ovalIn:CGRect(x:p.x-5,y:p.y-5,width:10,height:10))
        color.withAlphaComponent(1).setFill(); ring.fill()
        NSColor.black.withAlphaComponent(0.85).setStroke(); ring.lineWidth = 3; ring.stroke()
        NSColor.white.setStroke(); ring.lineWidth = 1.5; ring.stroke()
    }
}

final class HueStrip: NSView {
    var onColor: ((NSColor) -> Void)?
    var hue: CGFloat = 0.6 { didSet { needsDisplay = true } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let track = ToolbarStyle.track(bounds), range = ToolbarStyle.range(track)
        guard range.width > 0,range.height > 0 else { return }
        let colors = (0...6).map { NSColor(hue:CGFloat($0)/6,saturation:1,brightness:1,alpha:1) }
        NSGraphicsContext.saveGraphicsState()
        ToolbarStyle.shape(track).addClip()
        NSGradient(colors:colors)?.draw(from:CGPoint(x:range.minX,y:range.midY),
            to:CGPoint(x:range.maxX,y:range.midY),
            options:[.drawsBeforeStartingLocation,.drawsAfterEndingLocation])
        NSGraphicsContext.restoreGraphicsState()
        ToolbarStyle.border(track)
        ToolbarStyle.marker(at:CGPoint(x:range.minX+hue*range.width,y:range.midY),
                            color:NSColor(hue:hue,saturation:1,brightness:1,alpha:1))
    }
    override func mouseDown(with event: NSEvent) { pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
    private func pick(_ event: NSEvent) {
        let range = ToolbarStyle.range(ToolbarStyle.track(bounds))
        hue = max(0,min(1,(convert(event.locationInWindow,from:nil).x-range.minX)/max(1,range.width)))
        onColor?(NSColor(hue:hue,saturation:1,brightness:1,alpha:1))
    }
}

final class InkColorField: NSView {
    var hue: CGFloat = 0.6 { didSet { needsDisplay = true } }
    var saturation: CGFloat = 1 { didSet { needsDisplay = true } }
    var brightness: CGFloat = 1 { didSet { needsDisplay = true } }
    var onChange: ((CGFloat,CGFloat)->Void)?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let track = ToolbarStyle.track(bounds),range = ToolbarStyle.range(track)
        guard range.width > 0,range.height > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        ToolbarStyle.shape(track).addClip()
        let vivid = NSColor(hue:hue,saturation:1,brightness:1,alpha:1)
        let extend: NSGradient.DrawingOptions = [.drawsBeforeStartingLocation,.drawsAfterEndingLocation]
        NSGradient(starting:.white,ending:vivid)?.draw(
            from:CGPoint(x:range.minX,y:range.midY),to:CGPoint(x:range.maxX,y:range.midY),options:extend)
        NSGradient(starting:NSColor.black.withAlphaComponent(0),ending:.black)?.draw(
            from:CGPoint(x:range.midX,y:range.minY),to:CGPoint(x:range.midX,y:range.maxY),options:extend)
        NSGraphicsContext.restoreGraphicsState()
        ToolbarStyle.border(track)
        ToolbarStyle.marker(at:CGPoint(x:range.minX+saturation*range.width,
                                      y:range.minY+(1-brightness)*range.height),
                            color:NSColor(hue:hue,saturation:saturation,brightness:brightness,alpha:1))
    }
    override func mouseDown(with event: NSEvent) { pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
    private func pick(_ event: NSEvent) {
        let p = convert(event.locationInWindow,from:nil)
        let range = ToolbarStyle.range(ToolbarStyle.track(bounds))
        saturation = max(0,min(1,(p.x-range.minX)/max(1,range.width)))
        brightness = 1-max(0,min(1,(p.y-range.minY)/max(1,range.height)))
        onChange?(saturation,brightness)
    }
}

final class InkColorPreview: NSView {
    var color = NSColor.white { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let track = ToolbarStyle.track(bounds)
        guard track.width > 0,track.height > 0 else { return }
        let path = ToolbarStyle.shape(track)
        NSGraphicsContext.saveGraphicsState(); path.addClip()
        if color.alphaComponent < 0.999 {
            let tile: CGFloat = 6
            for y in 0..<max(1,Int(ceil(track.height/tile))) {
                for x in 0..<max(1,Int(ceil(track.width/tile))) {
                    ((x+y)%2 == 0 ? NSColor.lightGray : NSColor.darkGray).setFill()
                    CGRect(x:track.minX+CGFloat(x)*tile,y:track.minY+CGFloat(y)*tile,width:tile,height:tile).fill()
                }
            }
        }
        color.setFill(); path.fill()
        NSGraphicsContext.restoreGraphicsState()
        ToolbarStyle.border(track)
    }
}

// Native NSButton action, keyboard and accessibility behavior, with a
// red fill independent of the user's accent color and the bezel style.
final class RecordToolbarButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx:1,dy:1)
        let opacity: CGFloat = isEnabled ? 1 : 0.48
        let shade = isHighlighted ? NSColor(srgbRed:0.72,green:0.07,blue:0.12,alpha:opacity) :
            NSColor(srgbRed:0.88,green:0.12,blue:0.20,alpha:opacity)
        shade.setFill()
        NSBezierPath(roundedRect:rect,xRadius:10,yRadius:10).fill()
        let textColor = NSColor.white.withAlphaComponent(isEnabled ? 1 : 0.8)
        let attrs: [NSAttributedString.Key:Any] = [
            .font:NSFont.systemFont(ofSize:12,weight:.semibold),.foregroundColor:textColor
        ]
        let text = title as NSString
        let size = text.size(withAttributes:attrs)
        let x = rect.midX-(size.width+18)/2
        let icon = CGRect(x:x,y:rect.midY-5,width:10,height:10)
        textColor.setFill()
        if title == "Стоп" {
            NSBezierPath(roundedRect:icon,xRadius:2,yRadius:2).fill()
        } else {
            NSBezierPath(ovalIn:icon).fill()
        }
        text.draw(at:CGPoint(x:x+18,y:rect.midY-size.height/2),withAttributes:attrs)
    }
}

final class KeyPanel: NSPanel {
    var onKeyboardEvent: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown || event.type == .flagsChanged {
            if onKeyboardEvent?(event) == true { return }
        }
        super.sendEvent(event)
    }
}

final class RegionView: NSView {
    var onSelect: ((CGRect?) -> Void)?
    private var start: CGPoint?
    private var selection: CGRect = .zero
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.38).setFill(); bounds.fill()
        if !selection.isEmpty {
            NSGraphicsContext.current?.cgContext.clear(selection)
            NSColor.systemBlue.setStroke()
            let p = NSBezierPath(rect: selection); p.lineWidth = 2; p.stroke()
        }
        let message = "Выделите область мышью · Esc — отмена" as NSString
        message.draw(at: CGPoint(x: 20, y: 20), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 18), .foregroundColor: NSColor.white])
    }
    override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil) }
    override func mouseDragged(with event: NSEvent) {
        guard let a = start else { return }
        let b = convert(event.locationInWindow, from: nil)
        selection = CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y)).intersection(bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        if selection.width >= 32 && selection.height >= 32 { onSelect?(selection) }
        else { start = nil; selection = .zero; needsDisplay = true }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onSelect?(nil) } else { super.keyDown(with: event) }
    }
}


// A separate click-through guide; excluded from ScreenCaptureKit by window ID.
final class RegionBorderView: NSView {
    var outline: CGRect = .zero { didSet { needsDisplay = true } }
    var recording = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.cgContext.clear(dirtyRect)
        let r = outline.insetBy(dx: -1, dy: -1).intersection(bounds.insetBy(dx: 2, dy: 2))
        guard !r.isEmpty else { return }
        let path = NSBezierPath(rect: r)
        path.lineWidth = 5
        NSColor.black.withAlphaComponent(0.85).setStroke(); path.stroke()
        path.lineWidth = 2.5
        (recording ? NSColor.systemRed : NSColor.systemCyan).setStroke(); path.stroke()
    }
}
