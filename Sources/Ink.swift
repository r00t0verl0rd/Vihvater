import AppKit
import CoreGraphics
import QuartzCore
@preconcurrency import Metal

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

final class InkView: NSView {
    private let renderer:MetalInkRenderer
    private let metalLayer=CAMetalLayer()
    private var renderScheduled=false
    private var renderPending=true
    private var inFlight=0
    private var drawableRetries=0
    private var gpuFailurePending=false
    private var gpuFailures=0
    private let reportMetalTiming=ProcessInfo.processInfo.environment["VIHVATER_METAL_STATS"]=="1"
    private var gpuSamples=0
    private var gpuTotal=0.0
    private var gpuWorst=0.0
    private var strokes:[MetalInkStroke]=[]
    private var undone:[MetalInkStroke]=[]
    private var active:MetalInkStroke?
    private var cleared:(strokes:[MetalInkStroke],undone:[MetalInkStroke])?
    var onHistoryChange:(()->Void)?
    var onPointerDown:(()->Void)?
    var canRestoreClear:Bool { cleared != nil }
    var canClearDrawing:Bool { active == nil && (canRestoreClear || !strokes.isEmpty) }
    var paper:NSColor?=NSColor(srgbRed:0.11,green:0.11,blue:0.12,alpha:1) {
        didSet { if oldValue != paper { requestRender() } }
    }
    override var isFlipped:Bool { true }
    override var acceptsFirstResponder:Bool { true }
    override func acceptsFirstMouse(for event:NSEvent?)->Bool { true }
    init(frame:CGRect,renderer:MetalInkRenderer) {
        self.renderer=renderer
        super.init(frame:frame)
        metalLayer.device=renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly=true
        metalLayer.isOpaque=false
        metalLayer.colorspace=CGColorSpace(name:CGColorSpace.sRGB)
        metalLayer.maximumDrawableCount=3
        metalLayer.allowsNextDrawableTimeout=true
        metalLayer.presentsWithTransaction=false
        layer=metalLayer
        wantsLayer=true
    }
    required init?(coder:NSCoder) { return nil }
    override func layout() { super.layout(); requestRender() }
    override func setFrameSize(_ newSize:NSSize) {
        guard frame.size != newSize else { return }
        super.setFrameSize(newSize)
        requestRender()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestRender()
    }
    // Coalesce input events into a single submission. Allow at most two
    // in-flight frames so an overloaded GPU cannot queue seconds of input.
    func requestRender() {
        renderPending=true
        guard !renderScheduled,inFlight<2,!gpuFailurePending else { return }
        renderScheduled=true
        DispatchQueue.main.async { [weak self] in self?.renderIfNeeded() }
    }
    private func renderIfNeeded() {
        renderScheduled=false
        guard renderPending,inFlight<2,!gpuFailurePending,let window=window,window.isVisible,
              bounds.width>0,bounds.height>0 else { return }
        let backing=window.backingScaleFactor
        let size=CGSize(width:ceil(bounds.width*backing),height:ceil(bounds.height*backing))
        // A hosted layer owns its geometry. Match the view without implicit
        // Core Animation transitions when the board is resized.
        if metalLayer.frame != bounds || metalLayer.drawableSize != size || metalLayer.contentsScale != backing {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.frame=bounds
            metalLayer.contentsScale=backing
            metalLayer.drawableSize=size
            CATransaction.commit()
        }
        renderPending=false
        // All input samples are retained, but intermediate mesh rebuilds
        // that could never be presented are coalesced into this frame.
        if let stroke=active,stroke.curvePending { stroke.rebuildTail() }
        let submitted=renderer.draw(layer:metalLayer,backing:backing,
            strokes:cleared?.strokes ?? strokes,active:active,hiddenHistory:cleared != nil,
            paper:paper,geometry:geometryVisible) { [weak self] success,gpuMS in
                DispatchQueue.main.async {
                    guard let self=self else { return }
                    self.inFlight=max(0,self.inFlight-1)
                    if self.reportMetalTiming && success && gpuMS>0 {
                        self.gpuSamples+=1
                        self.gpuTotal+=gpuMS
                        self.gpuWorst=max(self.gpuWorst,gpuMS)
                        if self.gpuSamples>=120 {
                            NSLog("Vihvater Metal: mean %.2f ms, max %.2f ms / 120 GPU frames",
                                  self.gpuTotal/Double(self.gpuSamples),self.gpuWorst)
                            self.gpuSamples=0; self.gpuTotal=0; self.gpuWorst=0
                        }
                    }
                    if !success { self.gpuFailurePending=true; self.renderPending=true }
                    if self.gpuFailurePending {
                        // Never reuse potentially incomplete mask/history
                        // data. Drain already submitted commands first.
                        guard self.inFlight==0 else { return }
                        self.renderer.invalidateGPUCache()
                        self.gpuFailurePending=false; self.gpuFailures+=1
                        if self.gpuFailures>2 { return }
                    } else if success { self.gpuFailures=0 }
                    if self.renderPending { self.requestRender() }
                }
            }
        if submitted { inFlight+=1; drawableRetries=0 }
        else {
            // A drawable can be temporarily unavailable while the window
            // changes spaces or size. Retry without dropping the last input.
            renderPending=true
            drawableRetries+=1
            if !renderScheduled && drawableRetries<=3 {
                renderScheduled=true
                DispatchQueue.main.asyncAfter(deadline:.now()+0.03) { [weak self] in self?.renderIfNeeded() }
            } else {
                // Do not spin indefinitely after GPU allocation failure.
                // The next user event or window update can try again.
                drawableRetries=0
            }
        }
    }
    private var tool:DrawingTool = .inkBrush
    var ink = NSColor.systemBlue
    private var thickness: CGFloat = 4
    var pressureEnabled = true
    var glowIntensity: CGFloat = 1
    var nibBend: CGFloat = 0 { didSet {
        if oldValue != nibBend && tool == .inkBrush { refreshDrawingCursor() }
    } }
    var calligraphy=CalligraphySettings.standard { didSet {
        if oldValue.angle != calligraphy.angle && tool == .inkBrush { refreshDrawingCursor() }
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
            if wasVisible { requestRender() }
            refreshDrawingCursor()
        }
    } }
    private var optionGeometry = false
    private var geometryVisible: Bool { editingGeometry || optionGeometry || geometryStart != nil }
    func updateModifiers(_ flags: NSEvent.ModifierFlags) {
        let next = allowWindowDrag && flags.contains(.option)
        if next != optionGeometry {
            optionGeometry = next
            requestRender()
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
        if oldValue != editingGeometry { requestRender(); refreshDrawingCursor() }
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
        requestRender()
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
            requestRender()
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
            optionGeometry = false; requestRender(); window?.invalidateCursorRects(for:self)
        }
    }
    private func drawingCursor() -> NSCursor {
        if tool == .cursor { return .arrow }
        if let cachedCursor = cachedCursor { return cachedCursor }

        let selectedTool = tool
        let diameter = selectedTool.nominalDiameter(thickness)
        let radius = diameter/2
        let erasing = selectedTool == .eraser
        let ratio = erasing ? CGFloat(1) : 1-0.78*max(0,min(1,nibBend))
        let angle=erasing ? CGFloat(0) : calligraphy.angle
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
            // AppKit cursor artwork only; canvas pixels are never drawn here.
            let nib = NSBezierPath(ovalIn:CGRect(x:-radius,y:-radius*ratio,width:diameter,height:diameter*ratio))
            let transform = AffineTransform(translationByX:center.x,byY:center.y)
            var rotation = AffineTransform(rotationByDegrees:angle)
            rotation.append(transform)
            nib.transform(using:rotation)
            outline(nib,width:0.9)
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
            requestRender()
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
    private func radius(_ stroke:MetalInkStroke) -> CGFloat {
        guard stroke.usesPressure else { return stroke.width/2 }
        return stroke.calligraphy.pressureRadius(width:stroke.width,pressure:stroke.pressure,speed:stroke.speed)
    }

    override func mouseDown(with event:NSEvent) {
        onPointerDown?()
        if (editingGeometry || (allowWindowDrag && event.modifierFlags.contains(.option))),
           let window=window,let screen=window.screen {
            optionGeometry=allowWindowDrag && event.modifierFlags.contains(.option)
            geometryStart=(NSEvent.mouseLocation,window.frame,screen.frame,resizeEdges(at:convert(event.locationInWindow,from:nil)))
            window.makeFirstResponder(self)
            requestRender(); pointerEvent(event); return
        }
        guard tool != .cursor,active == nil else { return }
        if tool == .eraser && strokes.isEmpty { return }
        cleared=nil
        if window?.isKeyWindow != true { window?.makeKey() }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        pointerEvent(event)
        let point=convert(event.locationInWindow,from:nil)
        let color=tool == .eraser ? NSColor.black.withAlphaComponent(eraserOpacity) : ink
        let stroke=MetalInkStroke(color:color,tool:tool,width:thickness,bend:nibBend,
            effect:tool == .eraser ? eraserSoftness : glowIntensity,pressureAllowed:tool == .inkBrush && pressureEnabled,
            calligraphy:calligraphy)
        if stroke.pressureAllowed,let pressure=tabletPressure(event) {
            stroke.usesPressure=true; stroke.pressure=pressure
        }
        stroke.raw=point; stroke.point=point; stroke.timestamp=event.timestamp
        stroke.lastRadius=radius(stroke)
        if tool == .eraser {
            stroke.add(from:point,radius:stroke.lastRadius,to:point,radius:stroke.lastRadius)
        } else {
            stroke.samples.append(MetalInkSample(point:point,radius:stroke.lastRadius))
            stroke.curvePending=true
        }
        active=stroke
        onHistoryChange?(); requestRender()
    }
    private func append(_ event: NSEvent,to stroke: MetalInkStroke,finishing: Bool) {
        let raw = convert(event.locationInWindow,from:nil)
        if stroke.tool == .eraser {
            let previous=stroke.point
            guard distance(previous,raw) >= (finishing ? 0.001 : 0.15) else { return }
            stroke.add(from:previous,radius:stroke.width/2,to:raw,radius:stroke.width/2)
            stroke.point=raw; stroke.raw=raw
            if !finishing { requestRender() }
            return
        }
        let previous = stroke.samples[stroke.samples.count-1].point
        let dt = max(1.0/240,min(0.05,event.timestamp-stroke.timestamp))
        if stroke.pressureAllowed {
            let instantSpeed = min(6000,distance(stroke.raw,raw)/CGFloat(dt))
            let speedWeight = CGFloat(1-exp(-dt/0.028))
            stroke.speed += (instantSpeed-stroke.speed)*speedWeight
        }
        var changed=false
        if stroke.pressureAllowed,!finishing,let p = tabletPressure(event) {
            if !stroke.usesPressure {
                stroke.usesPressure = true; stroke.pressure = p
                // Some drivers report tablet pressure only on the first drag.
                if stroke.committedCount == 0 {
                    let initialRadius=radius(stroke)
                    for i in stroke.samples.indices { stroke.samples[i].radius=initialRadius }
                    changed=true
                }
            } else {
                let weight = CGFloat(1-exp(-dt/0.018))
                stroke.pressure += (p-stroke.pressure)*weight
            }
        }
        let alpha:CGFloat = finishing ? 1 : stroke.calligraphy.positionWeight(dt:dt)
        let p = lerp(previous,raw,alpha)
        let r = radius(stroke)
        let delta=distance(previous,p)
        let threshold=max(0.08,min(0.22,stroke.width*0.008))
        // Preserve pressure-only samples even when the pen barely moves.
        if delta>threshold || abs(stroke.samples[stroke.samples.count-1].radius-r)>0.05 ||
           (finishing && delta>0.0001) {
            stroke.samples.append(MetalInkSample(point:p,radius:r))
            changed=true
        }
        stroke.raw = raw; stroke.timestamp = event.timestamp
        if finishing,stroke.tool == .inkBrush,stroke.usesPressure,stroke.calligraphy.taper>0,stroke.samples.count > 1 {
            // Taper only the uncommitted end, over a short physical distance.
            // Avoid retroactively changing the body of the stroke.
            let end = stroke.samples.count-1
            let taperLength = max(3,min(32,stroke.width*2.4))
            var remaining: CGFloat = 0
            let first = min(end,stroke.committedCount+1)
            for i in stride(from:end,through:first,by:-1) {
                if i < end { remaining += distance(stroke.samples[i].point,stroke.samples[i+1].point) }
                let t = min(1,remaining/taperLength)
                stroke.samples[i].radius *= stroke.calligraphy.taperFactor(t)
            }
        }
        if finishing {
            // Finalize even if mouseUp did not add a point; keep the
            // original release position and taper unchanged.
            stroke.rebuildTail(finished:true)
        } else if changed {
            stroke.curvePending=true
            requestRender()
        }
    }
    override func mouseDragged(with event:NSEvent) {
        if let geometry=geometryStart {
            changeGeometry(keepingAspect:event.modifierFlags.contains(.shift))
            if geometry.edges==0 { NSCursor.closedHand.set() } else { pointerEvent(event) }
            return
        }
        guard let active=active else { return }
        append(event,to:active,finishing:false)
    }
    override func mouseUp(with event:NSEvent) {
        if geometryStart != nil {
            changeGeometry(keepingAspect:event.modifierFlags.contains(.shift))
            geometryStart=nil
            optionGeometry=allowWindowDrag && event.modifierFlags.contains(.option)
            requestRender(); window?.invalidateCursorRects(for:self); updateCursorUnderPointer()
            onGeometryEnd?(); return
        }
        guard let stroke=active else { return }
        append(event,to:stroke,finishing:true)
        stroke.samples.removeAll(keepingCapacity:false)
        strokes.append(stroke); active=nil
        undone.removeAll(keepingCapacity:true)
        onHistoryChange?(); requestRender()
    }
    func undoStroke() {
        guard active == nil else { return }
        if canRestoreClear { clear(); return }
        if let stroke=strokes.popLast() { undone.append(stroke); onHistoryChange?(); requestRender() }
    }
    func redoStroke() {
        guard active == nil,let stroke=undone.popLast() else { return }
        strokes.append(stroke); onHistoryChange?(); requestRender()
    }
    func clear() {
        guard active == nil else { return }
        if let saved=cleared {
            strokes=saved.strokes; undone=saved.undone; cleared=nil
        } else {
            guard !strokes.isEmpty else { return }
            cleared=(strokes,undone); strokes.removeAll(); undone.removeAll()
        }
        onHistoryChange?(); requestRender()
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
        let next=max(0,min(1,(convert(event.locationInWindow,from:nil).x-range.minX)/max(1,range.width)))
        guard next != hue else { return }
        hue=next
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
        let sat=max(0,min(1,(p.x-range.minX)/max(1,range.width)))
        let val=1-max(0,min(1,(p.y-range.minY)/max(1,range.height)))
        guard sat != saturation || val != brightness else { return }
        saturation=sat; brightness=val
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

final class PenSettingsButton: NSButton {
    override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }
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
