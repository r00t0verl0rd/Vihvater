import AppKit
import CoreGraphics

enum DrawingTool: Int { case pen, marker, eraser, cursor }

final class InkView: NSView {
    struct Stroke {
        var path: NSBezierPath
        var color: NSColor
        var width: CGFloat
        var tool: DrawingTool
        var outline: CGMutablePath? = nil
    }
    var ink = NSColor.systemBlue
    var thickness: CGFloat = 4
    var pressureEnabled = true
    var allowWindowDrag = false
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
        guard editingGeometry else { return }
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
    private var previous: CGPoint = .zero
    private var filtered: CGPoint = .zero
    private var strokeSmoothing: CGFloat = 0
    private var lastRadius: CGFloat = 0
    private var filteredPressure: CGFloat = 1

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clear(dirtyRect)
        (paper ?? NSColor.black.withAlphaComponent(0.01)).setFill(); dirtyRect.fill()
        // A temporary transparency layer makes eraser strokes remove ink,
        // never the background or the screen underneath the overlay.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        for stroke in strokes { render(stroke, ctx) }
        if let active = active { render(active, ctx) }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
        if editingGeometry { drawGeometryHandles() }
    }
    private func render(_ stroke: Stroke, _ ctx: CGContext) {
        ctx.saveGState()
        if stroke.tool == .eraser { ctx.setBlendMode(.clear); NSColor.black.setStroke() }
        else { stroke.color.setStroke() }
        if let outline = stroke.outline {
            ctx.addPath(outline)
            ctx.setFillColor(stroke.color.cgColor)
            ctx.fillPath(using: .winding)
            ctx.restoreGState()
            return
        }
        stroke.path.lineWidth = stroke.width
        stroke.path.lineCapStyle = .round
        stroke.path.lineJoinStyle = .round
        stroke.path.stroke()
        ctx.restoreGState()
    }
    override func mouseDown(with event: NSEvent) {
        if editingGeometry, let window = window, let screen = window.screen {
            geometryStart = (NSEvent.mouseLocation,window.frame,screen.frame,resizeEdges(at:convert(event.locationInWindow,from:nil)))
            return
        }
        if allowWindowDrag && event.modifierFlags.contains(.option) {
            window?.performDrag(with: event); return
        }
        guard tool != .cursor else { return }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        previous = p; filtered = p
        strokeSmoothing = smoothing
        let path = NSBezierPath()
        path.move(to: p)
        path.line(to: CGPoint(x: p.x + 0.01, y: p.y))
        let color = tool == .marker ? ink.withAlphaComponent(0.35) : ink
        let width = thickness * (tool == .marker || tool == .eraser ? 4 : 1)
        let pressure = tabletPressure(event)
        var outline: CGMutablePath?
        if tool == .pen, pressureEnabled, let pressure = pressure {
            filteredPressure = pressure
            lastRadius = inkRadius(pressure, width: width)
            let shape = CGMutablePath()
            addDisk(shape, center: p, radius: lastRadius)
            outline = shape
        }
        active = Stroke(path: path, color: color, width: width, tool: tool, outline: outline)
        invalidate(points: [p, path.currentPoint], width: width)
    }

    private func tabletPressure(_ event: NSEvent) -> CGFloat? {
        // MiniPen also emits mouse events with the tablet-point subtype.
        guard event.subtype == .tabletPoint else { return nil }
        let p = CGFloat(event.pressure)
        return p.isFinite ? max(0, min(1, p)) : nil
    }
    private func inkRadius(_ pressure: CGFloat, width: CGFloat) -> CGFloat {
        // Preserve a thin visible tip at the lightest contact, and make the
        // width respond smoothly rather than jump at each hardware sample.
        width * (0.12 + 0.88 * pow(max(0, min(1, pressure)), 0.75)) / 2
    }
    private func addDisk(_ path: CGMutablePath, center: CGPoint, radius: CGFloat) {
        // Explicit winding matches the connecting quadrilaterals below.
        path.move(to: CGPoint(x: center.x + radius,y: center.y))
        path.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        path.closeSubpath()
    }
    private func addRibbon(_ path: CGMutablePath, from a: CGPoint, to b: CGPoint,
                           r0: CGFloat, r1: CGFloat) {
        let dx = b.x-a.x, dy = b.y-a.y, d = hypot(dx,dy)
        if d > 0.0001 {
            let nx = -dy/d, ny = dx/d
            path.move(to: CGPoint(x:a.x-nx*r0,y:a.y-ny*r0))
            path.addLine(to: CGPoint(x:b.x-nx*r1,y:b.y-ny*r1))
            path.addLine(to: CGPoint(x:b.x+nx*r1,y:b.y+ny*r1))
            path.addLine(to: CGPoint(x:a.x+nx*r0,y:a.y+ny*r0))
            path.closeSubpath()
        }
        addDisk(path, center:b, radius:r1)
    }
    private func appendInk(_ stroke: Stroke, from a: CGPoint, c1: CGPoint, c2: CGPoint,
                           to b: CGPoint, pressure: CGFloat?) {
        guard let shape = stroke.outline else { return }
        if let p = pressure { filteredPressure += 0.65 * (p-filteredPressure) }
        let target = inkRadius(filteredPressure,width:stroke.width)
        // Sample the cubic in a bounded number of steps. A straight,
        // fast movement is connected by continuous geometry, never dots.
        let chord = hypot(b.x-a.x,b.y-a.y)
        let polygon = hypot(c1.x-a.x,c1.y-a.y)+hypot(c2.x-c1.x,c2.y-c1.y)+hypot(b.x-c2.x,b.y-c2.y)
        let steps = max(1,min(32,Int(ceil(max(chord/18,(polygon-chord)/2)))))
        var last = a, radius = lastRadius
        for i in 1...steps {
            let t = CGFloat(i)/CGFloat(steps), u = 1-t
            let p = CGPoint(x:u*u*u*a.x+3*u*u*t*c1.x+3*u*t*t*c2.x+t*t*t*b.x,
                            y:u*u*u*a.y+3*u*u*t*c1.y+3*u*t*t*c2.y+t*t*t*b.y)
            let r = lastRadius+(target-lastRadius)*t
            addRibbon(shape, from:last,to:p,r0:radius,r1:r)
            last = p; radius = r
        }
        lastRadius = target
    }

    // The entire Bézier segment lies inside the bounding box of its endpoints
    // and control points. Expand every edge by half the stroke width and an
    // antialias margin; do not derive size from the latest input delta.
    private func invalidate(points: [CGPoint], width: CGFloat) {
        guard let first = points.first else { return }
        var loX = first.x, hiX = first.x, loY = first.y, hiY = first.y
        for p in points.dropFirst() {
            loX = min(loX, p.x); hiX = max(hiX, p.x)
            loY = min(loY, p.y); hiY = max(hiY, p.y)
        }
        let pad = width / 2 + 3
        let dirty = CGRect(x: loX - pad, y: loY - pad,
                           width: hiX - loX + 2 * pad, height: hiY - loY + 2 * pad)
            .integral.intersection(bounds)
        if !dirty.isNull && !dirty.isEmpty { setNeedsDisplay(dirty) }
    }

    override func mouseDragged(with event: NSEvent) {
        if geometryStart != nil { if editingGeometry { changeGeometry() }; return }
        guard let stroke = active else { return }
        let p = convert(event.locationInWindow, from: nil)
        let s = strokeSmoothing
        let from = stroke.path.currentPoint
        if s == 0 {
            stroke.path.line(to: p)
            appendInk(stroke, from: from, c1: from, c2: p, to: p, pressure: tabletPressure(event))
            filtered = p
            invalidate(points: [from, p], width: stroke.width)
        } else {
            let alpha = 1 - 0.72 * s * s
            filtered = CGPoint(x: filtered.x + alpha * (p.x - filtered.x),
                               y: filtered.y + alpha * (p.y - filtered.y))
            let mid = CGPoint(x: (previous.x + filtered.x) / 2, y: (previous.y + filtered.y) / 2)
            // Use the actual path endpoint, not the most recent raw sample.
            let c1 = CGPoint(x: from.x + (previous.x - from.x) * 2/3,
                             y: from.y + (previous.y - from.y) * 2/3)
            let c2 = CGPoint(x: mid.x + (previous.x - mid.x) * 2/3,
                             y: mid.y + (previous.y - mid.y) * 2/3)
            stroke.path.curve(to: mid, controlPoint1: c1, controlPoint2: c2)
            appendInk(stroke, from: from, c1: c1, c2: c2, to: mid, pressure: tabletPressure(event))
            invalidate(points: [from, c1, c2, mid], width: stroke.width)
        }
        previous = filtered
    }
    override func mouseUp(with event: NSEvent) {
        if geometryStart != nil { if editingGeometry { changeGeometry() }; geometryStart = nil; onGeometryEnd?(); return }
        guard let stroke = active else { return }
        // Keep the release coordinate even when the final drag event was
        // coalesced by AppKit. Join it to the existing path, never a new path.
        let end = convert(event.locationInWindow, from: nil)
        let from = stroke.path.currentPoint
        if strokeSmoothing == 0 {
            stroke.path.line(to: end)
            appendInk(stroke, from: from, c1: from, c2: end, to: end, pressure: nil)
            invalidate(points: [from, end], width: stroke.width)
        } else {
            let c1 = CGPoint(x: from.x + (filtered.x - from.x) * 2/3,
                             y: from.y + (filtered.y - from.y) * 2/3)
            let c2 = CGPoint(x: end.x + (filtered.x - end.x) * 2/3,
                             y: end.y + (filtered.y - end.y) * 2/3)
            stroke.path.curve(to: end, controlPoint1: c1, controlPoint2: c2)
            appendInk(stroke, from: from, c1: c1, c2: c2, to: end, pressure: nil)
            invalidate(points: [from, c1, c2, end], width: stroke.width)
        }
        strokes.append(stroke)
        active = nil
        undone.removeAll()
        // A final bounded redraw also repairs any stale join at release.
        let dirty = stroke.path.controlPointBounds.insetBy(dx: -(stroke.width / 2 + 3),
                                                            dy: -(stroke.width / 2 + 3)).integral.intersection(bounds)
        if !dirty.isNull && !dirty.isEmpty { setNeedsDisplay(dirty) }
    }
    func undoStroke() { if let s = strokes.popLast() { undone.append(s); needsDisplay = true } }
    func redoStroke() { if let s = undone.popLast() { strokes.append(s); needsDisplay = true } }
    func clear() { strokes.removeAll(); undone.removeAll(); active = nil; needsDisplay = true }
}

final class HueStrip: NSView {
    var onColor: ((NSColor) -> Void)?
    private var hue: CGFloat = 0.6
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
