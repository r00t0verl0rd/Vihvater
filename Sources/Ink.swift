import AppKit

enum DrawingTool: Int { case pen, marker, eraser, cursor }

final class InkView: NSView {
    struct Stroke {
        var path: NSBezierPath
        var color: NSColor
        var width: CGFloat
        var tool: DrawingTool
    }
    var ink = NSColor.systemBlue
    var thickness: CGFloat = 4
    var smoothing: CGFloat = 0.65
    var tool: DrawingTool = .pen
    var paper: NSColor? = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1) { didSet { needsDisplay = true } }
    private var strokes: [Stroke] = []
    private var undone: [Stroke] = []
    private var active: Stroke?
    private var previous: CGPoint = .zero
    private var filtered: CGPoint = .zero
    private var strokeSmoothing: CGFloat = 0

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
    }
    private func render(_ stroke: Stroke, _ ctx: CGContext) {
        ctx.saveGState()
        if stroke.tool == .eraser { ctx.setBlendMode(.clear); NSColor.black.setStroke() }
        else { stroke.color.setStroke() }
        stroke.path.lineWidth = stroke.width
        stroke.path.lineCapStyle = .round
        stroke.path.lineJoinStyle = .round
        stroke.path.stroke()
        ctx.restoreGState()
    }
    override func mouseDown(with event: NSEvent) {
        guard tool != .cursor else { return }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        previous = p; filtered = p
        strokeSmoothing = smoothing
        let path = NSBezierPath()
        path.move(to: p)
        path.line(to: CGPoint(x: p.x + 0.01, y: p.y))
        let color = tool == .marker ? ink.withAlphaComponent(0.35) : ink
        let pressure: CGFloat = event.subtype == .tabletPoint && event.pressure > 0
            ? 0.4 + CGFloat(event.pressure) * 0.6 : 1
        let width = thickness * (tool == .marker || tool == .eraser ? 4 : pressure)
        active = Stroke(path: path, color: color, width: width, tool: tool)
        invalidate(points: [p, path.currentPoint], width: width)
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
        guard let stroke = active else { return }
        let p = convert(event.locationInWindow, from: nil)
        let s = strokeSmoothing
        let from = stroke.path.currentPoint
        if s == 0 {
            stroke.path.line(to: p)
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
            invalidate(points: [from, c1, c2, mid], width: stroke.width)
        }
        previous = filtered
    }
    override func mouseUp(with event: NSEvent) {
        guard let stroke = active else { return }
        // Keep the release coordinate even when the final drag event was
        // coalesced by AppKit. Join it to the existing path, never a new path.
        let end = convert(event.locationInWindow, from: nil)
        let from = stroke.path.currentPoint
        if strokeSmoothing == 0 {
            stroke.path.line(to: end)
            invalidate(points: [from, end], width: stroke.width)
        } else {
            let c1 = CGPoint(x: from.x + (filtered.x - from.x) * 2/3,
                             y: from.y + (filtered.y - from.y) * 2/3)
            let c2 = CGPoint(x: end.x + (filtered.x - end.x) * 2/3,
                             y: end.y + (filtered.y - end.y) * 2/3)
            stroke.path.curve(to: end, controlPoint1: c1, controlPoint2: c2)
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
