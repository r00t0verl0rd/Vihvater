import AppKit
import CoreGraphics

enum DrawingTool: Int {
    case pen, inkBrush, marker, eraser, cursor
    case line, arrow, rectangle, ellipse, text, badge, mosaic
    var isAnnotation: Bool { rawValue >= DrawingTool.line.rawValue }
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
        var annotationText = ""
        var annotationOrigin = CGPoint.zero
        var annotationEnd = CGPoint.zero
        var textRect = CGRect.null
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
            let b = committedBounds.union(tailBounds).union(textRect)
            return tool == .inkBrush ? b.insetBy(dx:-width*0.8-4,dy:-width*0.8-4) : b
        }
        init(color: NSColor, width: CGFloat, tool: DrawingTool,
             smoothing: CGFloat, pressureAllowed: Bool) {
            self.color = color; self.width = width; self.tool = tool
            self.smoothing = smoothing; self.pressureAllowed = pressureAllowed
        }
    }
    var ink = NSColor.systemBlue
    var thickness: CGFloat = 4
    var pressureEnabled = true
    var pressureSensitivity: CGFloat = 0.5
    var brushTrail: CGFloat = 0.45
    var annotationText = "Текст"
    var allowWindowDrag = false { didSet {
        if !allowWindowDrag { optionGeometry = false; geometryStart = nil; needsDisplay = true; window?.invalidateCursorRects(for:self) }
    } }
    private var optionGeometry = false
    private var geometryVisible: Bool { editingGeometry || optionGeometry }
    override func flagsChanged(with event: NSEvent) {
        let next = allowWindowDrag && event.modifierFlags.contains(.option)
        if next != optionGeometry {
            optionGeometry = next; needsDisplay = true; window?.invalidateCursorRects(for:self)
        }
        super.flagsChanged(with:event)
    }
    var editingGeometry = false { didSet { if oldValue != editingGeometry { needsDisplay = true; window?.invalidateCursorRects(for:self) } } }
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
        guard geometryVisible else { return }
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
        let title = "Перетащите края или углы · внутри — перемещение" as NSString
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:13,weight:.medium),.foregroundColor:NSColor.white]
        let size = title.size(withAttributes:attrs)
        if bounds.width > size.width+30 {
            let bubble = CGRect(x:bounds.midX-size.width/2-12,y:14,width:size.width+24,height:size.height+12)
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect:bubble,xRadius:7,yRadius:7).fill()
            title.draw(at:CGPoint(x:bubble.minX+12,y:bubble.minY+6),withAttributes:attrs)
        }
    }
    private func changeGeometry() {
        guard let start = geometryStart, let window = window else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x-start.mouse.x, dy = mouse.y-start.mouse.y
        let f = start.frame, limit = start.screen
        var l = f.minX,r = f.maxX,b = f.minY,t = f.maxY
        if start.edges == 0 {
            l = min(max(f.minX+dx,limit.minX),limit.maxX-f.width); r = l+f.width
            b = min(max(f.minY+dy,limit.minY),limit.maxY-f.height); t = b+f.height
        } else {
            if start.edges & 1 != 0 { l = min(r-240,max(limit.minX,f.minX+dx)) }
            if start.edges & 2 != 0 { r = max(l+240,min(limit.maxX,f.maxX+dx)) }
            if start.edges & 4 != 0 { t = max(b+160,min(limit.maxY,f.maxY+dy)) }
            if start.edges & 8 != 0 { b = min(t-160,max(limit.minY,f.minY+dy)) }
        }
        let next = CGRect(x:l,y:b,width:r-l,height:t-b).integral
        if next != window.frame { window.setFrame(next,display:true); needsDisplay = true; onGeometryChange?() }
    }
    var smoothing: CGFloat = 0.65
    var tool: DrawingTool = .pen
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
        if stroke.tool.isAnnotation {
            drawAnnotation(stroke,ctx)
        } else {
            if stroke.tool == .inkBrush && stroke.trail > 0.01 {
                // A zero-offset soft shadow follows the filled silhouette.
                // No internal ribbon edges, timer or full-screen filter.
                let strength = stroke.trail
                ctx.setShadow(offset:.zero,blur:max(0.5,stroke.width*0.65*strength),
                    color:stroke.color.withAlphaComponent(stroke.color.alphaComponent*0.62*strength).cgColor)
            }
            ctx.addPath(stroke.committed); ctx.addPath(stroke.tail)
            ctx.fillPath(using:.winding)
        }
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
        disk(path,a.point,a.radius)
        let d = distance(a.point,b.point)
        if stroke.smoothing <= 0.001 || d < 0.001 {
            ribbon(path,a.point,b.point,a.radius,b.radius); return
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
            ribbon(path,last,p,lastR,r)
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
            disk(tail,first.point,first.radius)
        } else if stroke.committedCount < count-1 {
            for i in stroke.committedCount..<(count-1) { segment(stroke,i,into:tail) }
        }
        stroke.tail = tail
        stroke.tailBounds = tail.isEmpty ? .null : tail.boundingBoxOfPath
        let changed = dirty.union(stroke.tailBounds)
        invalidate(stroke.tool == .inkBrush ? changed.insetBy(dx:-stroke.width-4,dy:-stroke.width-4) : changed)
    }

    private func annotationRect(_ stroke: Stroke) -> CGRect {
        let a = stroke.annotationOrigin,b = stroke.annotationEnd
        return CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(b.x-a.x),height:abs(b.y-a.y))
    }
    private func annotationAttrs(_ stroke: Stroke) -> [NSAttributedString.Key:Any] {
        let font = NSFont.systemFont(ofSize:max(15,stroke.width*4),weight:.semibold)
        return [.font:font,.foregroundColor:stroke.color]
    }
    private func updateAnnotation(_ stroke: Stroke, to end: CGPoint) {
        let old = stroke.bounds
        stroke.annotationEnd = end
        let a = stroke.annotationOrigin, b = end
        let path = CGMutablePath()
        stroke.textRect = .null
        switch stroke.tool {
        case .rectangle:
            path.addRoundedRect(in:annotationRect(stroke),cornerWidth:4,cornerHeight:4)
        case .ellipse:
            path.addEllipse(in:annotationRect(stroke))
        case .line,.arrow:
            path.move(to:a); path.addLine(to:b)
            if stroke.tool == .arrow {
                let d = distance(a,b)
                if d > 1 {
                    let u = unit(a,b), n = CGPoint(x:-u.y,y:u.x)
                    let length = min(d*0.7,max(12,stroke.width*4))
                    let side = length*0.48
                    let base = CGPoint(x:b.x-u.x*length,y:b.y-u.y*length)
                    path.move(to:CGPoint(x:base.x+n.x*side,y:base.y+n.y*side)); path.addLine(to:b)
                    path.addLine(to:CGPoint(x:base.x-n.x*side,y:base.y-n.y*side))
                }
            }
        case .text:
            let size = (stroke.annotationText as NSString).size(withAttributes:annotationAttrs(stroke))
            stroke.textRect = CGRect(origin:a,size:size).insetBy(dx:-2,dy:-2)
        case .badge:
            let r = max(14,stroke.width*3)
            stroke.textRect = CGRect(x:a.x-r,y:a.y-r,width:2*r,height:2*r)
        case .mosaic:
            stroke.textRect = annotationRect(stroke)
        default: break
        }
        stroke.tail = CGMutablePath()
        if !path.isEmpty {
            let outline = path.copy(strokingWithWidth:stroke.width,lineCap:.round,lineJoin:.round,miterLimit:2)
            stroke.tail.addPath(outline)
        }
        stroke.tailBounds = stroke.tail.isEmpty ? .null : stroke.tail.boundingBoxOfPath
        invalidate(old.union(stroke.bounds))
    }
    private func drawAnnotation(_ stroke: Stroke,_ ctx: CGContext) {
        switch stroke.tool {
        case .text:
            (stroke.annotationText as NSString).draw(at:stroke.annotationOrigin,withAttributes:annotationAttrs(stroke))
        case .badge:
            ctx.setFillColor(stroke.color.cgColor); ctx.fillEllipse(in:stroke.textRect)
            let text = stroke.annotationText as NSString
            let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.boldSystemFont(ofSize:stroke.textRect.height*0.53),.foregroundColor:NSColor.white]
            let size = text.size(withAttributes:attrs)
            text.draw(at:CGPoint(x:stroke.textRect.midX-size.width/2,y:stroke.textRect.midY-size.height/2),withAttributes:attrs)
        case .mosaic:
            // Opaque mosaic-style mask, deliberately independent of captured
            // pixels; unlike a blur, underlying text is not recoverable visually.
            let r = stroke.textRect
            guard !r.isEmpty else { return }
            ctx.saveGState(); ctx.clip(to:r)
            ctx.setFillColor(NSColor(white:0.23,alpha:1).cgColor); ctx.fill(r)
            let step: CGFloat = max(12,ceil(max(r.width,r.height)/70))
            let cols = Int(ceil(r.width/step)), rows = Int(ceil(r.height/step))
            for y in 0..<rows { for x in 0..<cols {
                let shade = CGFloat((x*13+y*7+x*y*3)%5)*0.07+0.19
                ctx.setFillColor(NSColor(white:shade,alpha:1).cgColor)
                ctx.fill(CGRect(x:r.minX+CGFloat(x)*step,y:r.minY+CGFloat(y)*step,width:step,height:step))
            }}
            ctx.restoreGState()
        default:
            ctx.setFillColor(stroke.color.cgColor)
            ctx.addPath(stroke.tail); ctx.fillPath()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if (editingGeometry || (allowWindowDrag && event.modifierFlags.contains(.option))),
           let window = window, let screen = window.screen {
            optionGeometry = allowWindowDrag && event.modifierFlags.contains(.option)
            geometryStart = (NSEvent.mouseLocation,window.frame,screen.frame,resizeEdges(at:convert(event.locationInWindow,from:nil)))
            needsDisplay = true
            return
        }
        guard tool != .cursor else { return }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow,from:nil)
        let color = tool == .marker ? ink.withAlphaComponent(ink.alphaComponent*0.35) : ink
        let stroke = Stroke(color:color,width:thickness*(tool == .marker || tool == .eraser ? 4 : 1),
                            tool:tool,smoothing:max(0,min(1,smoothing)),pressureAllowed:(tool == .pen || tool == .inkBrush) && pressureEnabled)
        stroke.sensitivity = pressureSensitivity; stroke.trail = brushTrail
        if tool.isAnnotation {
            stroke.annotationOrigin = p
            stroke.annotationText = tool == .badge ? String(strokes.filter { $0.tool == .badge }.count+1) : annotationText
            active = stroke; updateAnnotation(stroke,to:p); return
        }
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
        if geometryStart != nil { changeGeometry(); return }
        guard let stroke = active else { return }
        if stroke.tool.isAnnotation { updateAnnotation(stroke,to:convert(event.locationInWindow,from:nil)); return }
        append(event,to:stroke,finishing:false)
    }
    override func mouseUp(with event: NSEvent) {
        if geometryStart != nil { changeGeometry(); geometryStart = nil; optionGeometry = allowWindowDrag && event.modifierFlags.contains(.option); needsDisplay = true; onGeometryEnd?(); return }
        guard let stroke = active else { return }
        if stroke.tool.isAnnotation {
            updateAnnotation(stroke,to:convert(event.locationInWindow,from:nil))
            strokes.append(stroke); active = nil; undone.removeAll(); return
        }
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

final class HueStrip: NSView {
    var onColor: ((NSColor) -> Void)?
    var hue: CGFloat = 0.6 { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let colors = (0...6).map { NSColor(hue: CGFloat($0)/6, saturation: 1, brightness: 1, alpha: 1) }
        NSGradient(colors: colors)?.draw(in: bounds.insetBy(dx: 1, dy: 3), angle: 0)
        let x = 1 + hue * (bounds.width - 2)
        NSColor.white.setStroke()
        let marker = NSBezierPath(ovalIn: NSRect(x: x-5, y: bounds.midY-6, width: 10, height: 12))
        marker.lineWidth = 2; marker.stroke()
    }
    override func mouseDown(with event: NSEvent) { pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
    private func pick(_ event: NSEvent) {
        hue = max(0, min(1, convert(event.locationInWindow, from: nil).x / max(1, bounds.width)))
        onColor?(NSColor(hue: hue, saturation: 1, brightness: 1, alpha: 1))
        needsDisplay = true
    }
}

// Compact two-dimensional saturation/brightness field, kept inside the
// existing excluded toolbar window (no extra capture-visible popup).
final class InkColorField: NSView {
    var hue: CGFloat = 0.6 { didSet { needsDisplay = true } }
    var saturation: CGFloat = 1 { didSet { needsDisplay = true } }
    var brightness: CGFloat = 1 { didSet { needsDisplay = true } }
    var onChange: ((CGFloat,CGFloat)->Void)?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx:2,dy:2)
        guard r.width > 0,r.height > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect:r,xRadius:5,yRadius:5).addClip()
        let vivid = NSColor(hue:hue,saturation:1,brightness:1,alpha:1)
        NSGradient(starting:.white,ending:vivid)?.draw(in:r,angle:0)
        // Explicit gradient endpoints, independent of flipped view coordinates.
        NSGradient(starting:NSColor.black.withAlphaComponent(0),ending:.black)?
            .draw(from:CGPoint(x:r.midX,y:r.minY),to:CGPoint(x:r.midX,y:r.maxY),options:[])
        NSGraphicsContext.restoreGraphicsState()
        let x = r.minX+saturation*r.width, y = r.minY+(1-brightness)*r.height
        let ring = NSBezierPath(ovalIn:CGRect(x:x-5,y:y-5,width:10,height:10))
        NSColor.black.setStroke(); ring.lineWidth = 3; ring.stroke()
        NSColor.white.setStroke(); ring.lineWidth = 1.5; ring.stroke()
    }
    override func mouseDown(with event: NSEvent) { pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
    private func pick(_ event: NSEvent) {
        let p = convert(event.locationInWindow,from:nil), r = bounds.insetBy(dx:2,dy:2)
        saturation = max(0,min(1,(p.x-r.minX)/max(1,r.width)))
        brightness = 1-max(0,min(1,(p.y-r.minY)/max(1,r.height)))
        onChange?(saturation,brightness)
    }
}
final class InkColorPreview: NSView {
    var color = NSColor.white { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx:2,dy:2)
        let path = NSBezierPath(roundedRect:r,xRadius:5,yRadius:5)
        NSGraphicsContext.saveGraphicsState(); path.addClip()
        let tile: CGFloat = 6
        for y in 0..<max(1,Int(ceil(r.height/tile))) {
            for x in 0..<max(1,Int(ceil(r.width/tile))) {
                ((x+y)%2 == 0 ? NSColor.lightGray : NSColor.darkGray).setFill()
                CGRect(x:r.minX+CGFloat(x)*tile,y:r.minY+CGFloat(y)*tile,width:tile,height:tile).fill()
            }
        }
        color.setFill(); path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke(); path.lineWidth = 1; path.stroke()
    }
}

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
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
