import AppKit
import CoreGraphics

enum DrawingTool: Int {
    case inkBrush, eraser, cursor

    static let minimumDiameter: CGFloat = 1
    var maximumDiameter: CGFloat { self == .eraser ? 100 : 50 }
    func clampedDiameter(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 4 }
        return max(Self.minimumDiameter,min(maximumDiameter,value))
    }

    // The displayed diameter is also the actual nominal cursor/stroke size.
    func nominalDiameter(_ thickness: CGFloat) -> CGFloat {
        clampedDiameter(thickness)
    }
}

// A tilted, rounded nib. At zero it is circular; at full bend its
// minor axis is 22% of its major axis. Both the cursor and swept outline
// use the same ellipse, including the pressure-scaled radii.
private enum InkNib {
    private static let q: CGFloat = 0.7071067811865476
    static func ratio(_ bend: CGFloat) -> CGFloat { 1-0.78*max(0,min(1,bend)) }
    static func append(_ path: CGMutablePath,at p: CGPoint,radius r: CGFloat,ratio: CGFloat) {
        if ratio >= 0.9999 {
            path.move(to:CGPoint(x:p.x+r,y:p.y))
            path.addArc(center:p,radius:r,startAngle:0,endAngle:.pi*2,clockwise:false)
        } else {
            let major = q*r, minor = major*ratio
            let transform = CGAffineTransform(a:major,b:-major,c:minor,d:minor,tx:p.x,ty:p.y)
            path.move(to:CGPoint(x:1,y:0),transform:transform)
            path.addArc(center:.zero,radius:1,startAngle:0,endAngle:.pi*2,clockwise:false,transform:transform)
        }
        path.closeSubpath()
    }
    // Support vector of the ellipse in the segment normal direction.
    // The swept ribbon touches both ellipses tangentially rather than
    // stacking separated dabs or approximating them with round caps.
    static func support(nx: CGFloat,ny: CGFloat,ratio: CGFloat) -> CGPoint {
        if ratio >= 0.9999 { return CGPoint(x:nx,y:ny) }
        let u = q*(nx-ny),v = q*(nx+ny)
        let r2 = ratio*ratio
        let denominator = max(0.0001,sqrt(u*u+r2*v*v))
        return CGPoint(x:q*(u+r2*v)/denominator,y:q*(-u+r2*v)/denominator)
    }
}

final class InkView: NSView {
    private struct Sample {
        var point: CGPoint
        var radius: CGFloat
    }
    // Fixed-size batches keep long eraser gestures cheap to redraw.
    private final class EraserBatch {
        let path = CGMutablePath()
        var bounds = CGRect.null
        var count = 0
    }
    private final class Stroke {
        let color: NSColor
        let width: CGFloat
        let tool: DrawingTool
        let smoothing: CGFloat
        let pressureAllowed: Bool
        let sensitivity: CGFloat = 1
        let trail: CGFloat = 1
        let glow: CGFloat
        let nibRatio: CGFloat
        var usesPressure = false
        var samples: [Sample] = []
        var eraserBatches: [EraserBatch] = []
        var committed = CGMutablePath()
        var tail = CGMutablePath()
        var committedCount = 0
        var committedBounds = CGRect.null
        var tailBounds = CGRect.null
        var raw = CGPoint.zero
        var timestamp: TimeInterval = 0
        var pressure: CGFloat = 0.5
        var speed: CGFloat = 0
        // A tight luminous core plus a broader halo. Width and strength
        // are independent of the stroke's physical geometry.
        var glowPower: CGFloat { pow(max(0,min(1,glow)),0.9) }
        var nearBlur: CGFloat { max(0.5,min(32,width*(0.35+0.55*glowPower))) }
        var farBlur: CGFloat { max(0.5,min(72,width*(0.45+2.1*glowPower))) }
        var eraserBlur: CGFloat { max(0.5,min(48,width*0.5*glowPower)) }
        var glowPadding: CGFloat {
            guard glow > 0 else { return 0 }
            if tool == .eraser { return ceil(eraserBlur*4+8) }
            return tool == .inkBrush ? ceil(farBlur*4+8) : 0
        }
        var bounds: CGRect {
            let b = committedBounds.union(tailBounds)
            return b.insetBy(dx:-glowPadding,dy:-glowPadding)
        }
        init(color: NSColor, width: CGFloat, tool: DrawingTool,
             smoothing: CGFloat, pressureAllowed: Bool, glow: CGFloat, bend: CGFloat) {
            self.color = color; self.width = width; self.tool = tool
            self.smoothing = smoothing; self.pressureAllowed = pressureAllowed
            self.glow = glow
            self.nibRatio = tool == .inkBrush ? InkNib.ratio(bend) : 1
        }
    }
    var ink = NSColor.systemBlue
    private var thickness: CGFloat = 4
    var pressureEnabled = true
    var glowIntensity: CGFloat = 1
    var nibBend: CGFloat = 0 { didSet {
        if oldValue != nibBend && tool == .inkBrush { refreshDrawingCursor() }
    } }
    var eraserOpacity: CGFloat = 1
    var eraserSoftness: CGFloat = 0
    func configureTool(_ selected: DrawingTool,diameter: CGFloat) {
        let size = selected.clampedDiameter(diameter)
        guard tool != selected || thickness != size else { return }
        tool = selected
        thickness = size
        refreshDrawingCursor()
    }
    var allowWindowDrag = false { didSet {
        if oldValue != allowWindowDrag && !allowWindowDrag {
            let wasVisible = geometryVisible
            optionGeometry = false; geometryStart = nil
            if wasVisible { needsDisplay = true }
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
        let ratio = erasing ? CGFloat(1) : InkNib.ratio(nibBend)
        let side = ceil(diameter + (erasing ? 8 : 28))
        // Flipped drawing coordinates and top-left hot spot share an origin.
        let center = CGPoint(x:radius+4,y:radius+(erasing ? 4 : 24))
        let image = NSImage(size:CGSize(width:side,height:side),flipped:true) { _ in
            func outline(_ path: NSBezierPath, fill: NSColor? = nil, width: CGFloat = 1) {
                if let fill = fill { fill.setFill(); path.fill() }
                path.lineJoinStyle = .round; path.lineCapStyle = .round
                NSColor.black.setStroke(); path.lineWidth = width+2; path.stroke()
                NSColor.white.setStroke(); path.lineWidth = width; path.stroke()
            }
            // Exact nominal diameter in points; nothing is filled inside the
            // ring. At low pen pressure the actual ink can be narrower.
            let nib = CGMutablePath()
            InkNib.append(nib,at:center,radius:radius,ratio:ratio)
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.setStrokeColor(NSColor.black.cgColor)
                ctx.setLineWidth(2.9)
                ctx.addPath(nib); ctx.strokePath()
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(0.9)
                ctx.addPath(nib); ctx.strokePath()
                ctx.restoreGState()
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
        guard next != window.frame else { return }
        if e == 0 {
            // Moving an unchanged backing store is a WindowServer operation.
            // Do not repaint the ink or rebuild toolbar/cursor geometry.
            window.setFrameOrigin(next.origin)
        } else {
            window.setFrame(next,display:false)
            needsDisplay = true
        }
    }
    private let smoothing: CGFloat = 1
    private(set) var tool: DrawingTool = .inkBrush
    var paper: NSColor? = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1) { didSet { needsDisplay = true } }
    private var strokes: [Stroke] = []
    private var undone: [Stroke] = []
    private var active: Stroke?
    private var cachedInkContext: CGContext?
    private var cachedInkImage: CGImage?
    private var cachedInkExtent = CGSize.zero
    private var cachedInkCount = 0
    private var cachedBackingScale: CGFloat = 0

    // A compact before/after patch for the last actions, not a full canvas
    // snapshot. Each patch is independent of the main bitmap's storage.
    // Undo and redo swap the patch with the currently visible pixels.
    private struct HistoryPatch {
        let stroke: Stroke
        let pixels: CGRect
        let image: CGImage
        let before: Bool
        var bytes: Int { image.bytesPerRow*image.height }
    }
    private var historyPatches:[HistoryPatch] = []
    private var historyBytes = 0
    private let historyBudget = 32*1024*1024
    private func removePatch(at index:Int) -> HistoryPatch {
        let patch = historyPatches.remove(at:index)
        historyBytes -= patch.bytes
        return patch
    }
    private func storePatch(_ patch:HistoryPatch) {
        if let index = historyPatches.firstIndex(where:{ $0.stroke === patch.stroke }) {
            _ = removePatch(at:index)
        }
        guard patch.bytes <= historyBudget else { return }
        while !historyPatches.isEmpty &&
              (historyBytes+patch.bytes > historyBudget || historyPatches.count >= 80) {
            _ = removePatch(at:0)
        }
        historyPatches.append(patch)
        historyBytes += patch.bytes
    }
    private func takePatch(for stroke:Stroke,before:Bool) -> HistoryPatch? {
        guard let index = historyPatches.lastIndex(where:{ $0.stroke === stroke && $0.before == before }) else {
            return nil
        }
        return removePatch(at:index)
    }
    private func discardRedoPatches() {
        // A new stroke invalidates only the redo branch, not undo history.
        for index in historyPatches.indices.reversed() where !historyPatches[index].before {
            _ = removePatch(at:index)
        }
    }
    private func discardInkCache() {
        cachedInkImage = nil
        cachedInkContext = nil
        cachedInkCount = 0
        cachedInkExtent = .zero
        historyPatches.removeAll()
        historyBytes = 0
    }

    private func pixelRect(for stroke:Stroke,in bitmap:CGContext) -> CGRect {
        let scale = CGFloat(bitmap.width)/cachedInkExtent.width
        let rect = stroke.bounds.insetBy(dx:-4,dy:-4)
        guard !rect.isNull,!rect.isEmpty else { return .null }
        let pixels = CGRect(x:rect.minX*scale,y:rect.minY*scale,
                            width:rect.width*scale,height:rect.height*scale).integral
        return pixels.intersection(CGRect(x:0,y:0,width:bitmap.width,height:bitmap.height))
    }
    private func logicalRect(_ pixels:CGRect,in bitmap:CGContext) -> CGRect {
        let scale = CGFloat(bitmap.width)/cachedInkExtent.width
        return CGRect(x:pixels.minX/scale,y:pixels.minY/scale,
                      width:pixels.width/scale,height:pixels.height/scale)
    }
    private func capturePatch(for stroke:Stroke,pixels:CGRect,before:Bool,in bitmap:CGContext) -> HistoryPatch? {
        guard !pixels.isNull,!pixels.isEmpty else { return nil }
        let w = Int(pixels.width),h = Int(pixels.height)
        guard w > 0,h > 0,w <= historyBudget/4/h else { return nil }
        // Copy the same top-down pixel rows as CGImage.cropping, directly
        // from the RGBA bitmap. Do not snapshot the entire canvas just to
        // save a small undo region.
        guard let copy = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                  space:bitmap.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo:bitmap.bitmapInfo.rawValue),
              let src = bitmap.data,let dst = copy.data,
              bitmap.bitsPerPixel == 32,copy.bitsPerPixel == 32 else { return nil }
        bitmap.flush()
        let offsetX = Int(pixels.minX)*4
        let offsetY = Int(pixels.minY)
        for row in 0..<h {
            dst.advanced(by:row*copy.bytesPerRow).copyMemory(
                from:src.advanced(by:(offsetY+row)*bitmap.bytesPerRow+offsetX),
                byteCount:w*4)
        }
        guard let image = copy.makeImage() else { return nil }
        return HistoryPatch(stroke:stroke,pixels:pixels,image:image,before:before)
    }
    private func restorePatch(_ patch:HistoryPatch,in bitmap:CGContext) {
        let rect = logicalRect(patch.pixels,in:bitmap)
        bitmap.saveGState()
        bitmap.clip(to:rect)
        bitmap.setBlendMode(.copy)
        bitmap.interpolationQuality = .none
        bitmap.translateBy(x:rect.minX,y:rect.maxY)
        bitmap.scaleBy(x:1,y:-1)
        bitmap.draw(patch.image,in:CGRect(origin:.zero,size:rect.size))
        bitmap.restoreGState()
    }
    private func appendCachedStroke(_ stroke:Stroke,in bitmap:CGContext) {
        let pixels = pixelRect(for:stroke,in:bitmap)
        let patch = capturePatch(for:stroke,pixels:pixels,before:true,in:bitmap)
        cachedInkImage = nil
        if let patch = patch { storePatch(patch) }
        if !pixels.isNull,!pixels.isEmpty {
            bitmap.saveGState()
            bitmap.clip(to:logicalRect(pixels,in:bitmap))
            render(stroke,bitmap)
            bitmap.restoreGState()
        }
        cachedInkCount += 1
    }
    private func undoCachedStroke(_ stroke:Stroke) {
        // The vector history has already removed this stroke. If it has
        // not yet been painted, there is nothing to undo in the bitmap.
        guard let bitmap = cachedInkContext,cachedInkCount == strokes.count+1 else { return }
        let pixels = pixelRect(for:stroke,in:bitmap)
        if let before = takePatch(for:stroke,before:true) {
            let after = capturePatch(for:stroke,pixels:before.pixels,before:false,in:bitmap)
            cachedInkImage = nil
            restorePatch(before,in:bitmap)
            if let after = after { storePatch(after) }
        } else if !pixels.isNull,!pixels.isEmpty {
            // Evicted history: recomposite only the affected rectangle,
            // not the entire drawing. Offscreen glow generation already
            // includes the required margin beyond the clip.
            cachedInkImage = nil
            let rect = logicalRect(pixels,in:bitmap)
            bitmap.saveGState()
            bitmap.clip(to:rect)
            bitmap.clear(rect)
            for earlier in strokes where earlier.bounds.insetBy(dx:-2,dy:-2).intersects(rect) {
                render(earlier,bitmap)
            }
            bitmap.restoreGState()
        }
        cachedInkCount -= 1
    }
    private func redoCachedStroke(_ stroke:Stroke) {
        guard let bitmap = cachedInkContext,cachedInkCount == strokes.count-1 else { return }
        if let after = takePatch(for:stroke,before:false) {
            let before = capturePatch(for:stroke,pixels:after.pixels,before:true,in:bitmap)
            cachedInkImage = nil
            restorePatch(after,in:bitmap)
            if let before = before { storePatch(before) }
            cachedInkCount += 1
        } else {
            appendCachedStroke(stroke,in:bitmap)
        }
    }
    private func completedInkImage() -> CGImage? {
        // Clear/restore can retain the finished bitmap without displaying
        // it. Keep an empty cache after undoing the last stroke for redo.
        guard !strokes.isEmpty else { return nil }
        let backing = window?.backingScaleFactor ?? 1
        if cachedInkCount > strokes.count || cachedBackingScale != backing ||
            bounds.width > cachedInkExtent.width || bounds.height > cachedInkExtent.height {
            discardInkCache()
        }
        if cachedInkContext == nil {
            // Allocate for the canvas, not for unused desktop pixels.
            // Keep the native backing scale (normally 2x on Retina).
            // Preserve offscreen vector history when the board is shrunk.
            // Round allocations in blocks to avoid reallocating on every
            // small resize; fall back to direct vectors above the budget.
            let screen = window?.screen?.frame.size ?? bounds.size
            let logicalWidth = ceil(max(bounds.width,min(screen.width,ceil(bounds.width/128)*128)))
            let logicalHeight = ceil(max(bounds.height,min(screen.height,ceil(bounds.height/128)*128)))
            guard logicalWidth > 0,logicalHeight > 0,backing > 0 else { return nil }
            let scale = backing
            let w = Int(ceil(logicalWidth*scale)), h = Int(ceil(logicalHeight*scale))
            guard w > 0,h > 0,w <= (64*1024*1024/4)/h else { return nil }
            guard let bitmap = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            cachedInkContext = bitmap
            cachedBackingScale = backing
            cachedInkExtent = CGSize(width:CGFloat(w)/scale,height:CGFloat(h)/scale)
            bitmap.translateBy(x:0,y:CGFloat(h))
            bitmap.scaleBy(x:scale,y:-scale)
            bitmap.setAllowsAntialiasing(true)
            bitmap.setShouldAntialias(true)
        }
        guard let bitmap = cachedInkContext else { return nil }
        if cachedInkCount < strokes.count {
            for index in cachedInkCount..<strokes.count {
                appendCachedStroke(strokes[index],in:bitmap)
            }
        }
        if cachedInkImage == nil { cachedInkImage = bitmap.makeImage() }
        return cachedInkImage
    }
    private func drawCompletedInk(_ image: CGImage,in ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x:0,y:cachedInkExtent.height)
        ctx.scaleBy(x:1,y:-1)
        // The image and destination have matching pixel grids.
        ctx.interpolationQuality = .none
        ctx.draw(image,in:CGRect(origin:.zero,size:cachedInkExtent))
        ctx.restoreGState()
    }
    // Composite the eraser against the unchanged pre-gesture pixels.
    // Allocate only the dirty region, not an entire transparent canvas.
    private func drawEraserPreview(_ stroke:Stroke,image:CGImage,dirty:CGRect,in ctx:CGContext) -> Bool {
        guard cachedInkExtent.width > 0 else { return false }
        let scale = CGFloat(image.width)/cachedInkExtent.width
        let region = dirty.intersection(CGRect(origin:.zero,size:cachedInkExtent))
        guard !region.isNull,!region.isEmpty else { return true }
        let pixels = CGRect(x:region.minX*scale,y:region.minY*scale,
                            width:region.width*scale,height:region.height*scale).integral
            .intersection(CGRect(x:0,y:0,width:image.width,height:image.height))
        guard !pixels.isNull,!pixels.isEmpty else { return true }
        let w = Int(pixels.width),h = Int(pixels.height)
        guard w > 0,h > 0,w <= (12*1024*1024/4)/h,
              let crop = image.cropping(to:pixels),
              let scratch = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                  space:image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        scratch.interpolationQuality = .none
        scratch.draw(crop,in:CGRect(x:0,y:0,width:w,height:h))
        let rect = CGRect(x:pixels.minX/scale,y:pixels.minY/scale,
                          width:pixels.width/scale,height:pixels.height/scale)
        scratch.translateBy(x:0,y:CGFloat(h))
        scratch.scaleBy(x:scale,y:-scale)
        scratch.translateBy(x:-rect.minX,y:-rect.minY)
        scratch.setAllowsAntialiasing(true)
        scratch.setShouldAntialias(true)
        render(stroke,scratch)
        guard let preview = scratch.makeImage() else { return false }
        ctx.saveGState()
        ctx.translateBy(x:rect.minX,y:rect.maxY)
        ctx.scaleBy(x:1,y:-1)
        ctx.interpolationQuality = .none
        ctx.draw(preview,in:CGRect(origin:.zero,size:rect.size))
        ctx.restoreGState()
        return true
    }
    // Keep only the most recent clear, until another stroke begins.
    private var cleared: (strokes:[Stroke],undone:[Stroke])?
    var onHistoryChange: (() -> Void)?
    var canRestoreClear: Bool { cleared != nil }
    var canClearDrawing: Bool { active == nil && (canRestoreClear || !strokes.isEmpty) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clear(dirtyRect)
        (paper ?? NSColor.black.withAlphaComponent(0.01)).setFill(); dirtyRect.fill()
        // Reuse finished ink; only the active stroke is rendered on pointer
        // events. A separate layer is needed only for a live eraser or fallback.
        if let image = completedInkImage() {
            if let active = active,active.tool == .eraser {
                if !drawEraserPreview(active,image:image,dirty:dirtyRect,in:ctx) {
                    ctx.saveGState()
                    ctx.clip(to:dirtyRect)
                    ctx.beginTransparencyLayer(auxiliaryInfo:nil)
                    drawCompletedInk(image,in:ctx)
                    render(active,ctx)
                    ctx.endTransparencyLayer()
                    ctx.restoreGState()
                }
            } else {
                drawCompletedInk(image,in:ctx)
                if let active = active { render(active,ctx,preview:true) }
            }
        } else if !strokes.isEmpty || active != nil {
            ctx.beginTransparencyLayer(auxiliaryInfo:nil)
            for stroke in strokes where stroke.bounds.insetBy(dx:-2,dy:-2).intersects(dirtyRect) {
                render(stroke,ctx)
            }
            if let active = active { render(active,ctx,preview:true) }
            ctx.endTransparencyLayer()
        }
        ctx.restoreGState()
        if geometryVisible { drawGeometryHandles() }
    }

    private func fillStroke(_ stroke: Stroke,in ctx: CGContext,margin: CGFloat = 0) {
        if stroke.tool == .eraser {
            let clip = ctx.boundingBoxOfClipPath.insetBy(dx:-margin-2,dy:-margin-2)
            for batch in stroke.eraserBatches where batch.bounds.intersects(clip) {
                ctx.addPath(batch.path)
            }
        } else {
            ctx.addPath(stroke.committed); ctx.addPath(stroke.tail)
        }
        // A single nonzero-winding fill prevents overlapping samples from
        // applying 50% opacity repeatedly in the same gesture.
        ctx.fillPath(using:.winding)
    }

    // Compute the full falloff in a padded bitmap, not in the clipped
    // transparency layer of an AppKit dirty rect. Limit work to the visible
    // clip plus a halo margin and cap the temporary allocation.
    private func effectImage(_ stroke: Stroke,clip: CGRect,backingScale:CGFloat,preview:Bool = false) -> (CGImage,CGRect)? {
        let padding = stroke.glowPadding
        let rect = stroke.bounds.intersection(clip.insetBy(dx:-padding,dy:-padding)).integral
        guard !rect.isNull,!rect.isEmpty,rect.width.isFinite,rect.height.isFinite else { return nil }
        // Blur is low-frequency: a smaller live surface is sufficient for
        // wide luminous strokes. Final cached ink uses the normal budget.
        let broadPreview = preview && stroke.tool == .inkBrush && stroke.farBlur >= 24
        let limit: CGFloat = broadPreview ? 700_000 : 3_140_000
        let preferred = broadPreview ? min(backingScale,0.75) : backingScale
        let scale = min(preferred,sqrt(limit/(rect.width*rect.height)))
        guard scale > 0 else { return nil }
        let w = max(1,Int(ceil(rect.width*scale)))
        let h = max(1,Int(ceil(rect.height*scale)))
        guard let bitmap = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
              space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
              bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.translateBy(x:0,y:CGFloat(h))
        bitmap.scaleBy(x:scale,y:-scale)
        bitmap.translateBy(x:-rect.minX,y:-rect.minY)
        bitmap.setAllowsAntialiasing(true)
        bitmap.setShouldAntialias(true)
        let erasing = stroke.tool == .eraser
        let opaque = erasing ? NSColor.black : stroke.color.withAlphaComponent(1)
        bitmap.setFillColor(opaque.cgColor)
        let power = stroke.glowPower
        if erasing {
            bitmap.setShadow(offset:.zero,blur:stroke.eraserBlur*scale,
                color:opaque.withAlphaComponent(power).cgColor)
            fillStroke(stroke,in:bitmap,margin:padding)
        } else {
            bitmap.setShadow(offset:.zero,blur:stroke.farBlur*scale,
                color:opaque.withAlphaComponent(min(1,power*1.25)).cgColor)
            fillStroke(stroke,in:bitmap)
            bitmap.setShadow(offset:.zero,blur:stroke.nearBlur*scale,
                color:opaque.withAlphaComponent(min(1,power*1.1)).cgColor)
            fillStroke(stroke,in:bitmap)
        }
        guard let image = bitmap.makeImage() else { return nil }
        return (image,CGRect(x:rect.minX,y:rect.minY,width:CGFloat(w)/scale,height:CGFloat(h)/scale))
    }
    private func render(_ stroke: Stroke, _ ctx: CGContext,preview:Bool = false) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        let erasing = stroke.tool == .eraser
        if erasing {
            ctx.setBlendMode(.destinationOut)
            if stroke.glow > 0 {
                let scale = max(1,abs(ctx.convertToDeviceSpace(CGSize(width:1,height:0)).width))
                if let (image,rect) = effectImage(stroke,clip:ctx.boundingBoxOfClipPath,backingScale:scale) {
                    // The mask already contains an opaque core and soft edge.
                    // Apply density to the combined mask exactly once.
                    ctx.setAlpha(stroke.color.alphaComponent)
                    ctx.translateBy(x:rect.minX,y:rect.maxY)
                    ctx.scaleBy(x:1,y:-1)
                    ctx.interpolationQuality = .high
                    ctx.draw(image,in:CGRect(origin:.zero,size:rect.size))
                    return
                }
            }
            ctx.setFillColor(stroke.color.cgColor)
            fillStroke(stroke,in:ctx)
            return
        }
        if stroke.glow > 0,let (image,rect) = effectImage(stroke,clip:ctx.boundingBoxOfClipPath,
            backingScale:max(1,abs(ctx.convertToDeviceSpace(CGSize(width:1,height:0)).width)),preview:preview) {
            // Composite the mask and core once at the requested opacity.
            // Keep the vector core sharp at Retina resolution.
            ctx.setBlendMode(.normal)
            let opacity = stroke.color.alphaComponent
            let needsLayer = opacity < 1
            if needsLayer {
                ctx.setAlpha(opacity)
                ctx.beginTransparencyLayer(auxiliaryInfo:nil)
            }
            ctx.saveGState()
            ctx.translateBy(x:rect.minX,y:rect.maxY)
            ctx.scaleBy(x:1,y:-1)
            ctx.interpolationQuality = .high
            ctx.draw(image,in:CGRect(origin:.zero,size:rect.size))
            ctx.restoreGState()
            ctx.setFillColor(stroke.color.withAlphaComponent(1).cgColor)
            fillStroke(stroke,in:ctx)
            if needsLayer { ctx.endTransparencyLayer() }
        } else {
            // Low-memory fallback retains the sharp stroke/eraser without
            // allocating another blur surface.
            ctx.setBlendMode(.normal)
            ctx.setFillColor(stroke.color.cgColor)
            fillStroke(stroke,in:ctx)
        }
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
    private func disk(_ path: CGMutablePath,_ p: CGPoint,_ r: CGFloat,ratio: CGFloat) {
        InkNib.append(path,at:p,radius:r,ratio:ratio)
    }
    private func ribbon(_ path: CGMutablePath,_ a: CGPoint,_ b: CGPoint,_ r0: CGFloat,_ r1: CGFloat,ratio: CGFloat) {
        let d = distance(a,b)
        if d > 0.0001 {
            let n = InkNib.support(nx:-(b.y-a.y)/d,ny:(b.x-a.x)/d,ratio:ratio)
            path.move(to:CGPoint(x:a.x-n.x*r0,y:a.y-n.y*r0))
            path.addLine(to:CGPoint(x:b.x-n.x*r1,y:b.y-n.y*r1))
            path.addLine(to:CGPoint(x:b.x+n.x*r1,y:b.y+n.y*r1))
            path.addLine(to:CGPoint(x:a.x+n.x*r0,y:a.y+n.y*r0))
            path.closeSubpath()
        }
        disk(path,b,r1,ratio:ratio)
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
        disk(path,a.point,a.radius,ratio:stroke.nibRatio)
        let d = distance(a.point,b.point)
        if stroke.smoothing <= 0.001 || d < 0.001 {
            ribbon(path,a.point,b.point,a.radius,b.radius,ratio:stroke.nibRatio)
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
        // Thin, tilted nibs need finer sampling in bends. Straight
        // segments keep the existing inexpensive tangent ribbon.
        let nibWidth = min(a.radius,b.radius)*stroke.nibRatio*2
        let spacing = curve > 0.01 ? max(0.65,min(2.5,nibWidth*0.65)) : 2.5
        let steps = max(1,min(512,Int(ceil(max(length/spacing,sqrt(curve)*8,abs(b.radius-a.radius)/0.2)))))
        var last = a.point, lastR = a.radius
        for j in 1...steps {
            let t = CGFloat(j)/CGFloat(steps), u = 1-t
            let p = CGPoint(x:u*u*u*a.point.x+3*u*u*t*c1.x+3*u*t*t*c2.x+t*t*t*b.point.x,
                            y:u*u*u*a.point.y+3*u*u*t*c1.y+3*u*t*t*c2.y+t*t*t*b.point.y)
            let eased = t*t*(3-2*t)
            let r = a.radius+(b.radius-a.radius)*eased
            ribbon(path,last,p,lastR,r,ratio:stroke.nibRatio)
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
            disk(tail,first.point,first.radius,ratio:stroke.nibRatio)
        } else if stroke.committedCount < count-1 {
            for i in stroke.committedCount..<(count-1) { segment(stroke,i,into:tail) }
        }
        stroke.tail = tail
        stroke.tailBounds = tail.isEmpty ? .null : tail.boundingBoxOfPath
        let changed = dirty.union(stroke.tailBounds)
        invalidate(changed.insetBy(dx:-stroke.glowPadding,dy:-stroke.glowPadding))
    }

    // Eraser input is a constant-width swept disk, not a pressure-sensitive
    // Hermite pen. Join actual consecutive coordinates with round ends;
    // no smoothing lag, no fine tessellation and no provisional tail.
    private func appendEraser(_ stroke:Stroke,to point:CGPoint,first:Bool = false,finishing:Bool = false) {
        let previous = stroke.raw
        guard first || distance(previous,point) >= (finishing ? 0.001 : 0.15) else { return }
        let radius = stroke.width/2
        let batch: EraserBatch
        if let last = stroke.eraserBatches.last,last.count < 24 {
            batch = last
        } else {
            batch = EraserBatch()
            stroke.eraserBatches.append(batch)
        }
        if first {
            disk(batch.path,point,radius,ratio:1)
        } else {
            // Include the start disk so every batch is independently valid.
            if batch.count == 0 { disk(batch.path,previous,radius,ratio:1) }
            ribbon(batch.path,previous,point,radius,radius,ratio:1)
        }
        let start = first ? point : previous
        let box = CGRect(x:min(start.x,point.x),y:min(start.y,point.y),
                         width:abs(start.x-point.x),height:abs(start.y-point.y))
            .insetBy(dx:-radius,dy:-radius)
        batch.count += 1
        batch.bounds = batch.bounds.union(box)
        stroke.committedBounds = stroke.committedBounds.union(box)
        stroke.raw = point
        invalidate(box.insetBy(dx:-stroke.glowPadding,dy:-stroke.glowPadding))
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
        // Nothing to erase on a blank canvas; preserve reversible clear.
        if tool == .eraser && strokes.isEmpty { return }
        if cleared != nil { discardInkCache(); cleared = nil }
        if window?.isKeyWindow != true { window?.makeKey() }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        pointerEvent(event)
        let p = convert(event.locationInWindow,from:nil)
        let strokeColor = tool == .eraser ? NSColor.black.withAlphaComponent(eraserOpacity) : ink
        let stroke = Stroke(color:strokeColor,width:tool.nominalDiameter(thickness),
                            tool:tool,smoothing:max(0,min(1,smoothing)),pressureAllowed:tool == .inkBrush && pressureEnabled,
                            glow:tool == .eraser ? eraserSoftness : max(0,min(1,glowIntensity)),bend:nibBend)
        if stroke.pressureAllowed, let pressure = tabletPressure(event) {
            stroke.usesPressure = true; stroke.pressure = pressure
        }
        stroke.raw = p; stroke.timestamp = event.timestamp
        active = stroke
        onHistoryChange?()
        if stroke.tool == .eraser {
            appendEraser(stroke,to:p,first:true)
        } else {
            stroke.samples.append(Sample(point:p,radius:radius(stroke)))
            rebuildTail(stroke)
        }
    }
    private func append(_ event: NSEvent,to stroke: Stroke,finishing: Bool) {
        let raw = convert(event.locationInWindow,from:nil)
        if stroke.tool == .eraser {
            appendEraser(stroke,to:raw,finishing:finishing)
            return
        }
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
        let tau = 0.006+0.028*amount*amount+0.014*Double(stroke.trail)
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
        if let geometry = geometryStart {
            changeGeometry(keepingAspect:event.modifierFlags.contains(.shift))
            if geometry.edges == 0 { NSCursor.closedHand.set() }
            else { pointerEvent(event) }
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
        // Refresh the complete halo once when the live approximation ends.
        if stroke.tool == .inkBrush && stroke.glow > 0 && stroke.farBlur >= 24 { invalidate(stroke.bounds) }
        strokes.append(stroke); active = nil
        if !undone.isEmpty {
            undone.removeAll()
            discardRedoPatches()
        }
        onHistoryChange?()
    }
    func undoStroke() {
        guard active == nil else { return }
        if canRestoreClear { clear(); return }
        if let s = strokes.popLast() {
            undone.append(s)
            undoCachedStroke(s)
            invalidate(s.bounds)
            onHistoryChange?()
        }
    }
    func redoStroke() {
        guard active == nil else { return }
        if let s = undone.popLast() {
            strokes.append(s)
            redoCachedStroke(s)
            invalidate(s.bounds)
            onHistoryChange?()
        }
    }
    func clear() {
        guard active == nil else { return }
        if let previous = cleared {
            strokes = previous.strokes
            undone = previous.undone
            cleared = nil
        } else {
            guard !strokes.isEmpty else { return }
            // Arrays share their existing stroke references; no image copy.
            cleared = (strokes:strokes,undone:undone)
            strokes.removeAll()
            undone.removeAll()
        }
        // The cache belongs to the saved strokes during a reversible
        // clear. Restoring them does not require rendering the history.
        needsDisplay = true
        onHistoryChange?()
    }
}

// Shared visual metrics for the native toolbar and its color controls.
@MainActor
enum ToolbarStyle {
    static let height: CGFloat = 28
    static let gap: CGFloat = 6
    static let paletteRadius: CGFloat = 8
    static func track(_ bounds: CGRect) -> CGRect { bounds.insetBy(dx:1.5,dy:1.5) }
    static func range(_ track: CGRect) -> CGRect { track.insetBy(dx:7,dy:7) }
    static func shape(_ rect: CGRect) -> NSBezierPath {
        NSBezierPath(roundedRect:rect,xRadius:paletteRadius,yRadius:paletteRadius)
    }
    static func border(_ rect: CGRect) {
        let path = shape(rect)
        NSColor.separatorColor.withAlphaComponent(0.55).setStroke(); path.lineWidth = 1; path.stroke()
    }
    // Fade only the outer edges, leaving the central color mapping intact.
    // Called while the rounded track is clipped, before drawing the marker.
    static func softenEdges(_ rect: CGRect) {
        let edge = NSColor.black.withAlphaComponent(0.27)
        let clear = NSColor.black.withAlphaComponent(0)
        let fade = NSGradient(starting:edge,ending:clear)
        let horizontal = min(9,rect.width/4)
        let vertical = min(7,rect.height/3)
        let midX = rect.midX, midY = rect.midY
        fade?.draw(from:CGPoint(x:rect.minX,y:midY),to:CGPoint(x:rect.minX+horizontal,y:midY),options:[])
        fade?.draw(from:CGPoint(x:rect.maxX,y:midY),to:CGPoint(x:rect.maxX-horizontal,y:midY),options:[])
        fade?.draw(from:CGPoint(x:midX,y:rect.minY),to:CGPoint(x:midX,y:rect.minY+vertical),options:[])
        fade?.draw(from:CGPoint(x:midX,y:rect.maxY),to:CGPoint(x:midX,y:rect.maxY-vertical),options:[])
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
    var hue: CGFloat = 0.6 { didSet { if oldValue != hue { needsDisplay = true } } }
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
        NSColor.black.withAlphaComponent(0.06).setFill()
        track.fill()
        ToolbarStyle.softenEdges(track)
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
    var hue: CGFloat = 0.6 { didSet { if oldValue != hue { needsDisplay = true } } }
    var saturation: CGFloat = 1 { didSet { if oldValue != saturation { needsDisplay = true } } }
    var brightness: CGFloat = 1 { didSet { if oldValue != brightness { needsDisplay = true } } }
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
        ToolbarStyle.softenEdges(track)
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
    var color = NSColor.white { didSet { if oldValue != color { needsDisplay = true } } }
    var onSelectInk: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onSelectInk?() }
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

// This is an ordinary toggle button, not NSColorWell: it selects the
// destination of the shared toolbar palette and never opens NSColorPanel.
final class PaletteTargetButton: NSButton {
    var color = NSColor.black { didSet { if oldValue != color { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        let track = ToolbarStyle.track(bounds)
        let active = state == .on
        let outer = ToolbarStyle.shape(track)
        (active ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        outer.lineWidth = active ? 2.5 : 1
        outer.stroke()
        let inner = track.insetBy(dx:4,dy:4)
        color.withAlphaComponent(isEnabled ? 1 : 0.45).setFill()
        NSBezierPath(roundedRect:inner,xRadius:5,yRadius:5).fill()
    }
}

// Native NSButton action, keyboard and accessibility behavior, with a
// red fill independent of the user's accent color and the bezel style.
// Both right-column actions use the same dimensions, shape and typography.
// The recording accent is confined to the outline, even while recording.
final class ToolbarActionButton: NSButton {
    var isRecordingAction = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx:1.5,dy:1.5)
        let opacity: CGFloat = isEnabled ? 1 : 0.45
        let path = NSBezierPath(roundedRect:rect,xRadius:9,yRadius:9)
        NSColor.labelColor.withAlphaComponent((isHighlighted ? 0.14 : 0.065)*opacity).setFill()
        path.fill()
        let border = isRecordingAction
            ? NSColor(srgbRed:0.91,green:0.20,blue:0.28,alpha:opacity)
            : NSColor.separatorColor.withAlphaComponent(0.55*opacity)
        border.setStroke()
        path.lineWidth = isRecordingAction ? 1.5 : 1
        path.stroke()
        let textColor = NSColor.labelColor.withAlphaComponent(opacity)
        let attrs: [NSAttributedString.Key:Any] = [
            .font:NSFont.systemFont(ofSize:12,weight:.semibold),.foregroundColor:textColor
        ]
        let text = title as NSString
        let size = text.size(withAttributes:attrs)
        let iconSize: CGFloat = 14
        let spacing: CGFloat = 7
        let x = rect.midX-(size.width+iconSize+spacing)/2
        let iconRect = CGRect(x:x,y:rect.midY-iconSize/2,width:iconSize,height:iconSize)
        if isRecordingAction {
            let mark = iconRect.insetBy(dx:2,dy:2)
            textColor.setFill()
            if title == "Стоп" {
                NSBezierPath(roundedRect:mark,xRadius:2,yRadius:2).fill()
            } else {
                NSBezierPath(ovalIn:mark).fill()
            }
        } else if let image = NSImage(systemSymbolName:"gearshape",accessibilityDescription:"Настройки"),
                  let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.clip(to:iconRect)
            ctx.beginTransparencyLayer(auxiliaryInfo:nil)
            image.draw(in:iconRect,from:.zero,operation:.sourceOver,fraction:1,
                       respectFlipped:true,hints:nil)
            ctx.setBlendMode(.sourceIn)
            ctx.setFillColor(textColor.cgColor)
            ctx.fill(iconRect)
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }
        text.draw(at:CGPoint(x:x+iconSize+spacing,y:rect.midY-size.height/2),withAttributes:attrs)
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
