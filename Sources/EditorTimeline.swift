import AppKit
@preconcurrency import AVFoundation
import SwiftUI
import Combine

@MainActor
final class EditorTimeline: NSView {
    private struct Lane {
        let kind: EditorKind
        let index: Int
    }
    private enum Edit { case move, leading, trailing }
    private struct Drag {
        let original: EditorClip
        let origin: CGPoint
        let edit: Edit
    }
    let model: EditorModel
    private let header: CGFloat = 142
    private let ruler: CGFloat = 30
    private let row: CGFloat = 56
    private var drag: Drag?
    private var draft: EditorClip?
    private var snapLine: Double?
    private var scrubbing = false
    private var dropPoint: CGPoint?
    private var thumbs: [URL: NSImage] = [:]
    private var requested: Set<URL> = []
    private var waveforms: [URL: EditorWaveform] = [:]
    private var waveformRequested: Set<URL> = []
    private var waveformFailed: Set<URL> = []
    private var waveformQueue: [URL] = []
    private var waveformWorkers = 0
    private var tracking: NSTrackingArea?
    private let blue = NSColor(srgbRed: 0.30, green: 0.51, blue: 0.91, alpha: 1)
    private let purple = NSColor(srgbRed: 0.58, green: 0.42, blue: 0.84, alpha: 1)
    private let bg = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.125, alpha: 1)
    private let fg = NSColor(srgbRed: 0.88, green: 0.90, blue: 0.95, alpha: 1)
    private var lanes: [Lane] {
        (0..<model.project.videoLanes).reversed().map { Lane(kind: .video, index: $0) } +
        (0..<model.project.audioLanes).map { Lane(kind: .audio, index: $0) }
    }
    private var pps: CGFloat { CGFloat(model.zoom) }
    private var rulerY: CGFloat { visibleRect.minY }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError("Programmatic view") }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }
    func refresh(viewport: CGSize) {
        let pendingEnd = model.pending.map { $0.offset + 2 }.max() ?? 0
        let content = min(86408,max(max(max(model.project.duration + 8, 12), draft.map { $0.finish + 8 } ?? 0), pendingEnd + 8))
        let size = CGSize(width: max(viewport.width, header + CGFloat(content) * pps),
                          height: max(viewport.height, ruler + row * CGFloat(lanes.count) + 10))
        if frame.size != size { setFrameSize(size) }
        setNeedsDisplay(visibleRect)
    }
    private func lane(at y: CGFloat) -> Lane? {
        guard y >= rulerY + ruler else { return nil }
        let i = Int((y-ruler)/row)
        let all = lanes
        return all.indices.contains(i) ? all[i] : nil
    }
    private func rect(_ clip: EditorClip) -> CGRect {
        let index = lanes.firstIndex { $0.kind == clip.kind && $0.index == clip.lane } ?? 0
        return CGRect(x: header + CGFloat(clip.offset)*pps, y: ruler + CGFloat(index)*row + 5,
                      width: max(0.5, CGFloat(clip.length)*pps), height: row - 10)
    }
    private func x(_ t: Double) -> CGFloat { header + CGFloat(t)*pps }
    private func time(_ x: CGFloat) -> Double { max(0, Double((x-header)/pps)) }
    private func line(_ a: CGPoint, _ b: CGPoint, color: NSColor, width: CGFloat = 1) {
        color.setStroke(); let p = NSBezierPath(); p.move(to: a); p.line(to: b); p.lineWidth = width; p.stroke()
    }
    private func fill(_ rect: CGRect, _ color: NSColor, radius: CGFloat = 0) {
        color.setFill()
        if radius == 0 { NSBezierPath(rect: rect).fill() }
        else { NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill() }
    }
    private func text(_ s: String, _ rect: CGRect, size: CGFloat = 11, color: NSColor? = nil, bold: Bool = false) {
        guard rect.width > 2, rect.height > 2 else { return }
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
        (s as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: color ?? fg, .paragraphStyle: style])
    }
    private func symbol(_ name: String, at point: CGPoint, color: NSColor) {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        let target = CGRect(x: point.x, y: point.y, width: 14, height: 14)
        let tinted = image.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) ?? image
        tinted.draw(in: target)
    }
    private func stamp(_ t: Double) -> String {
        let n = Int(max(0,t))
        return String(format: "%02d:%02d", n/60, n%60)
    }
    private func thumbnail(_ clip: EditorClip) {
        guard clip.kind == .video, !requested.contains(clip.url), requested.count < 150 else { return }
        requested.insert(clip.url)
        let url = clip.url
        Task { [weak self] in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 128, height: 80)
            if let result = try? await generator.image(at: EditorEngine.time(min(0.1, clip.duration/2))) {
                guard let self = self else { return }
                self.thumbs[url] = NSImage(cgImage: result.image, size: .zero)
                self.needsDisplay = true
            }
        }
    }
    private func requestWaveform(_ url: URL) {
        guard !waveformRequested.contains(url),waveforms[url] == nil,!waveformFailed.contains(url) else { return }
        waveformRequested.insert(url); waveformQueue.append(url)
        pumpWaveforms()
    }
    private func pumpWaveforms() {
        while waveformWorkers < 2,!waveformQueue.isEmpty {
            let url = waveformQueue.removeFirst()
            waveformWorkers += 1
            Task { [weak self] in
                let result = await Task.detached(priority:.utility) { await EditorWaveform.read(url) }.value
                guard let self = self else { return }
                self.waveformWorkers -= 1
                self.waveformRequested.remove(url)
                if let result = result { self.waveforms[url] = result; self.model.cacheWaveform(result,for:url) }
                else { self.waveformFailed.insert(url) }
                self.setNeedsDisplay(self.visibleRect)
                self.pumpWaveforms()
            }
        }
    }
    private func drawWaveform(_ clip: EditorClip,in rect: CGRect,visible: CGRect) {
        let area = CGRect(x:rect.minX+6,y:rect.minY+24,width:max(0,rect.width-12),height:rect.height-28)
        guard area.width > 3,area.height > 3 else { return }
        requestWaveform(clip.url)
        guard let waveform = waveforms[clip.url] else {
            text(waveformFailed.contains(clip.url) ? "Волна недоступна" : "Анализ звука…",area,size:10,color:NSColor.white.withAlphaComponent(0.65))
            return
        }
        let start = max(area.minX,visible.minX+header)
        let end = min(area.maxX,visible.maxX)
        guard end > start else { return }
        let path = NSBezierPath()
        let strideWidth: CGFloat = 2
        var px = start
        while px < end {
            let a = clip.start + Double((px-area.minX)/area.width)*clip.length
            let b = clip.start + Double(min(1,(px+strideWidth-area.minX)/area.width))*clip.length
            let amplitude = CGFloat(min(1,waveform.peak(from:a,to:b)*Float(clip.volume)))
            let half = max(0.5,amplitude*area.height*0.5)
            path.move(to:CGPoint(x:px,y:area.midY-half)); path.line(to:CGPoint(x:px,y:area.midY+half))
            px += strideWidth
        }
        NSColor.white.withAlphaComponent(0.78).setStroke(); path.lineWidth = 1; path.stroke()
    }
    override func draw(_ dirtyRect: NSRect) {
        bg.setFill(); NSBezierPath(rect: dirtyRect).fill()
        let visible = visibleRect
        let left = visible.minX
        let top = visible.minY
        let all = lanes
        let interval = [0.25,0.5,1,2,5,10,15,30,60,120,300,600,1800,3600,7200,14400,28800].first { $0 * Double(pps) >= 70 } ?? 57600
        var tick = max(0, floor(time(max(header, visible.minX)) / interval) * interval)
        while x(tick) <= visible.maxX + 1 {
            let tx = x(tick)
            line(CGPoint(x: tx, y: top+ruler), CGPoint(x: tx, y: visible.maxY), color: fg.withAlphaComponent(0.08))
            tick += interval
        }
        for (i, lane) in all.enumerated() {
            let y = ruler+CGFloat(i)*row
            if y+row < dirtyRect.minY || y > dirtyRect.maxY { continue }
            let color = lane.kind == .video ? blue : purple
            fill(CGRect(x: header, y: y+1, width: bounds.width-header, height: row-2), color.withAlphaComponent(0.035))
            line(CGPoint(x: header, y: y+row), CGPoint(x: bounds.width, y: y+row), color: fg.withAlphaComponent(0.08))
        }
        for original in model.project.clips {
            let clip = draft.flatMap { $0.id == original.id ? $0 : nil } ?? original
            let r = rect(clip)
            guard r.intersects(dirtyRect), r.maxX > visible.minX+header else { continue }
            let color = clip.kind == .video ? blue : purple
            let selected = model.selected == clip.id
            let muted = model.project.muted(clip.kind, clip.lane)
            let hidden = clip.kind == .video && model.project.hiddenVideo.contains(clip.lane)
            let alpha: CGFloat = muted || hidden ? 0.32 : 0.65
            fill(r, color.withAlphaComponent(alpha), radius: 7)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).addClip()
            if clip.kind == .video {
                thumbnail(clip)
                if let image = thumbs[clip.url], r.width > 42 {
                    let tile = CGRect(x: r.minX+3, y: r.minY+3, width: min(64,r.width-6), height: r.height-6)
                    image.draw(in: tile, from: .zero, operation: .sourceOver, fraction: 0.75, respectFlipped: true, hints: nil)
                }
            }
            let pad: CGFloat = clip.kind == .video && thumbs[clip.url] != nil && r.width > 85 ? 70 : 9
            let title = clip.kind == .audio ? "\(clip.name) · \(EditorGain.label(clip.volume))" : clip.name
            text(title, CGRect(x: r.minX+pad, y: r.minY+7, width: r.width-pad-9, height: 16), size: 11, color: .white, bold: true)
            if clip.kind == .audio {
                drawWaveform(clip,in:r,visible:visible)
            } else {
                let detail = model.sourceSize(clip).map { EditorModel.sizeLabel($0) + " · " } ?? ""
                text(detail + String(format: "%.2fs",clip.length),
                     CGRect(x:r.minX+pad,y:r.minY+24,width:r.width-pad-9,height:15),size:10,color:NSColor.white.withAlphaComponent(0.8))
            }
            if selected {
                fill(CGRect(x: r.minX+2, y: r.midY-10, width: 3, height: 20), .white, radius: 1.5)
                fill(CGRect(x: r.maxX-5, y: r.midY-10, width: 3, height: 20), .white, radius: 1.5)
            }
            NSGraphicsContext.restoreGraphicsState()
            if selected {
                (draft != nil && !model.project.isValid(clip) ? NSColor.systemRed : NSColor.white).setStroke()
                let p = NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7); p.lineWidth = 1.5; p.stroke()
            }
        }
        for pending in model.pending {
            guard let index = all.firstIndex(where: { $0.kind == pending.kind && $0.index == pending.lane }) else { continue }
            let r = CGRect(x: x(pending.offset), y: ruler + CGFloat(index)*row+5, width: max(75,pps), height: row-10)
            fill(r, fg.withAlphaComponent(0.15), radius: 7)
            text("Импорт…", r.insetBy(dx:8,dy:8), bold:true)
            text(pending.url.lastPathComponent, CGRect(x:r.minX+8,y:r.minY+24,width:r.width-16,height:16),size:10)
        }
        if let drop = dropPoint, let target = lane(at: drop.y) {
            let index = all.firstIndex { $0.kind == target.kind && $0.index == target.index } ?? 0
            fill(CGRect(x: max(x(time(drop.x)),left+header), y: ruler+CGFloat(index)*row+5, width: 4, height: row-10), blue, radius: 2)
        }
        if let snapLine = snapLine {
            line(CGPoint(x: x(snapLine), y: 0), CGPoint(x: x(snapLine), y: bounds.height), color: .systemOrange)
        }
        // Draw the pinned ruler over content; it is always a scrub target.
        fill(CGRect(x:left,y:top,width:visible.width,height:ruler),bg)
        tick = max(0, floor(time(max(header,left+header)) / interval) * interval)
        while x(tick) <= visible.maxX + 1 {
            let tx = x(tick)
            let label = interval < 1 ? String(format:"%.2fs",tick) : stamp(tick)
            text(label,CGRect(x:tx+4,y:top+7,width:60,height:17),color:fg.withAlphaComponent(0.65))
            line(CGPoint(x:tx,y:top+ruler-7),CGPoint(x:tx,y:top+ruler),color:fg.withAlphaComponent(0.35))
            tick += interval
        }
        let play = x(model.position)
        line(CGPoint(x: play, y: top), CGPoint(x: play, y: visible.maxY), color: .white, width: 1.5)
        fill(CGRect(x: play-5, y: top, width: 10, height: 15), .white, radius: 2)
        // Track labels are painted last and stay visible while scrolling horizontally.
        fill(CGRect(x: left, y: 0, width: header, height: bounds.height), bg)
        for (i,lane) in all.enumerated() {
            let y = ruler+CGFloat(i)*row
            if y+row < dirtyRect.minY || y > dirtyRect.maxY { continue }
            let color = lane.kind == .video ? blue : purple
            fill(CGRect(x: left+7, y: y+5, width: header-13, height: row-10), color.withAlphaComponent(0.10), radius: 7)
            text((lane.kind == .video ? "Видео " : "Аудио ") + String(lane.index+1), CGRect(x: left+15, y: y+20, width: 75, height: 20), size: 11, bold: true)
            if lane.kind == .video {
                symbol(model.project.hiddenVideo.contains(lane.index) ? "eye.slash" : "eye", at: CGPoint(x: left+91,y:y+21), color: fg)
            }
            symbol(model.project.muted(lane.kind,lane.index) ? "speaker.slash" : "speaker.wave.2", at: CGPoint(x:left+116,y:y+21), color: fg)
        }
        fill(CGRect(x:left,y:top,width:header,height:ruler),bg)
        text("ДОРОЖКИ",CGRect(x:left+12,y:top+8,width:112,height:17),size:10,color:fg.withAlphaComponent(0.55),bold:true)
        line(CGPoint(x: left+header, y: top), CGPoint(x: left+header, y: visible.maxY), color: fg.withAlphaComponent(0.14))
    }
    private func hit(_ p: CGPoint) -> EditorClip? {
        guard p.x >= visibleRect.minX+header, p.y >= rulerY+ruler else { return nil }
        return model.project.clips.first { rect($0).contains(p) }
    }
    private func editMode(_ clip: EditorClip, _ p: CGPoint) -> Edit {
        let r = rect(clip), edge = min(9, r.width/3)
        if p.x-r.minX <= edge { return .leading }
        if r.maxX-p.x <= edge { return .trailing }
        return .move
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let clip = hit(p), !model.locked {
            switch editMode(clip,p) {
            case .move: NSCursor.openHand.set()
            case .leading,.trailing: NSCursor.resizeLeftRight.set()
            }
        } else { NSCursor.arrow.set() }
    }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }
    override func menu(for event:NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow,from:nil)
        guard !model.locked,p.x < visibleRect.minX+header,let lane = lane(at:p.y) else { return nil }
        let menu = NSMenu()
        let add = NSMenuItem(title:lane.kind == .video ? "Добавить видеодорожку" : "Добавить аудиодорожку",action:#selector(addTrackFromMenu(_:)),keyEquivalent:"")
        add.target = self; add.tag = lane.kind == .video ? 0 : 1
        menu.addItem(add)
        let remove = NSMenuItem(title:"Удалить дорожку",action:#selector(removeTrackFromMenu(_:)),keyEquivalent:"")
        remove.target = self; remove.tag = lane.index+(lane.kind == .audio ? 100 : 0)
        menu.addItem(remove)
        menu.autoenablesItems = false
        add.isEnabled = model.project.lanes(lane.kind)<24
        remove.isEnabled = model.project.lanes(lane.kind)>1
        return menu
    }
    @objc private func addTrackFromMenu(_ sender:NSMenuItem) { model.addLane(sender.tag == 0 ? .video : .audio) }
    @objc private func removeTrackFromMenu(_ sender:NSMenuItem) {
        model.requestRemoveLane(sender.tag >= 100 ? .audio : .video,sender.tag % 100)
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        guard !model.exporting else { return }
        if p.x >= visibleRect.minX+header && (p.y < rulerY+ruler || (abs(p.x-x(model.position)) <= 5 && hit(p) == nil)) {
            model.pause(); scrubbing = true; model.seek(time(p.x), precise:false); needsDisplay = true; return
        }
        guard !model.locked else { return }
        if p.x < visibleRect.minX+header {
            guard let lane = lane(at:p.y) else { return }
            let local = p.x-visibleRect.minX
            if local >= 112 { model.toggleMute(lane.kind,lane.index) }
            else if local >= 86 && lane.kind == .video { model.toggleHidden(lane.index) }
            return
        }
        if let clip = hit(p) {
            model.select(clip.id); model.pause()
            drag = Drag(original: clip, origin: p, edit: editMode(clip,p))
            draft = nil
        } else {
            model.select(nil); model.pause(); scrubbing = true
            model.seek(time(p.x), precise: false)
        }
        needsDisplay = true
    }
    private func snap(_ value: Double, excluding id: UUID) -> Double {
        guard model.snap else { return value }
        var points: [Double] = [0.0, model.position]
        for clip in model.project.clips where clip.id != id {
            points.append(clip.offset)
            points.append(clip.finish)
        }
        if let nearest = points.min(by:{abs($0-value)<abs($1-value)}), abs(nearest-value)*Double(pps) <= 7 {
            snapLine = nearest; return nearest
        }
        return value
    }
    override func mouseDragged(with event: NSEvent) {
        guard !model.exporting else { return }
        _ = autoscroll(with: event)
        let p = convert(event.locationInWindow, from:nil)
        if scrubbing { model.seek(time(p.x), precise:false); setNeedsDisplay(visibleRect); return }
        guard !model.locked, let drag = drag else { return }
        snapLine = nil
        let base = drag.original
        var c = base
        let delta = Double((p.x-drag.origin.x)/pps)
        switch drag.edit {
        case .move:
            c.offset = max(0,snap(base.offset+delta, excluding:base.id))
            if snapLine == nil {
                let end = snap(c.offset+c.length, excluding:base.id)
                c.offset = max(0,end-c.length)
            }
            if let lane = lane(at:p.y), lane.kind == c.kind { c.lane = lane.index }
            c.offset = model.project.nearestOffset(for:c,requested:c.offset)
            if let snapLine = snapLine, abs(snapLine-c.offset) > 0.00001 && abs(snapLine-c.finish) > 0.00001 { self.snapLine = nil }
            NSCursor.closedHand.set()
        case .leading:
            c = model.project.boundedTrim(base,leading:true,target:snap(base.offset+delta,excluding:base.id))
        case .trailing:
            c = model.project.boundedTrim(base,leading:false,target:snap(base.finish+delta,excluding:base.id))
        }
        draft = c
        refresh(viewport: enclosingScrollView?.contentSize ?? bounds.size)
    }
    override func mouseUp(with event: NSEvent) {
        let value = draft
        draft = nil; drag = nil; snapLine = nil
        if let value = value { model.update(value) }
        if scrubbing { model.seek(model.position) }
        scrubbing = false
        NSCursor.arrow.set()
        refresh(viewport: enclosingScrollView?.contentSize ?? bounds.size)
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: model.togglePlayback()
        case 51,117: if event.modifierFlags.contains(.shift) { model.rippleDelete() } else { model.removeClip() }
        case 123: model.pause(); model.seek(model.position-1/Double(model.project.fps))
        case 124: model.pause(); model.seek(model.position+1/Double(model.project.fps))
        case 53: draft = nil; drag = nil; snapLine = nil; needsDisplay = true
        default: super.keyDown(with:event)
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !model.locked else { return [] }
        let p = convert(sender.draggingLocation,from:nil)
        guard p.x >= visibleRect.minX+header, lane(at:p.y) != nil else { dropPoint = nil; needsDisplay = true; return [] }
        dropPoint = p; setNeedsDisplay(visibleRect)
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropPoint = nil; needsDisplay = true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropPoint = nil; needsDisplay = true }
        let p = convert(sender.draggingLocation,from:nil)
        guard !model.locked, let lane = lane(at:p.y), p.x >= visibleRect.minX+header,
              let urls = sender.draggingPasteboard.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL],
              !urls.isEmpty else { return false }
        model.importMedia(urls, kind: lane.kind, lane: lane.index, at:time(p.x))
        refresh(viewport:enclosingScrollView?.contentSize ?? bounds.size)
        return true
    }
}

@MainActor
final class EditorTimelineScroll: NSScrollView {
    let timeline: EditorTimeline
    private var lastZoom: Double
    private var lastFit = 0
    private var observation: AnyCancellable?
    private var refreshQueued = false
    private(set) var lastPosition = -1.0
    init(model: EditorModel) {
        timeline = EditorTimeline(model:model)
        lastZoom = model.zoom
        super.init(frame:.zero)
        drawsBackground = false; borderType = .noBorder
        hasHorizontalScroller = true; hasVerticalScroller = true; autohidesScrollers = true
        documentView = timeline
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector:#selector(scrolled(_:)), name:NSView.boundsDidChangeNotification, object:contentView)
        // Observe native view state independently of SwiftUI diffing. Published
        // properties emit before mutation; coalesce redraw on the next main turn.
        observation = model.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
    }
    required init?(coder: NSCoder) { fatalError("Programmatic view") }
    @objc private func scrolled(_ notification: Notification) { timeline.setNeedsDisplay(timeline.visibleRect) }
    private func scheduleRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.refreshQueued = false; self.updateTimeline()
        }
    }
    override func layout() { super.layout(); updateTimeline() }
    func updateTimeline() {
        let zoom = timeline.model.zoom
        let oldX = contentView.bounds.origin.x
        let anchor = max(0,(Double(oldX)+max(0,Double(contentSize.width)-142)/2)/max(0.005,lastZoom))
        timeline.refresh(viewport:contentSize)
        if lastFit != timeline.model.fitRevision || lastZoom != zoom {
            let fit = lastFit != timeline.model.fitRevision
            lastFit = timeline.model.fitRevision; lastZoom = zoom
            let x = fit ? 0 : min(max(0,CGFloat(anchor*zoom)-(contentSize.width-142)/2),max(0,timeline.bounds.width-contentSize.width))
            contentView.scroll(to:CGPoint(x:x,y:contentView.bounds.origin.y)); reflectScrolledClipView(contentView)
        }
        let position = timeline.model.position
        if timeline.model.playing && position != lastPosition {
            let play = 142 + CGFloat(position * zoom)
            let visible = contentView.bounds
            if play > visible.maxX-24 || play < visible.minX+142 {
                let x = min(max(0,play-166),max(0,timeline.bounds.width-contentSize.width))
                contentView.scroll(to:CGPoint(x:x,y:visible.origin.y)); reflectScrolledClipView(contentView)
            }
        }
        lastPosition = position
    }
}

@MainActor
struct EditorTimelineView: NSViewRepresentable {
    let model: EditorModel
    func makeNSView(context: Context) -> NSScrollView { EditorTimelineScroll(model:model) }
    func updateNSView(_ view:NSScrollView, context:Context) {
        (view as? EditorTimelineScroll)?.updateTimeline()
    }
}
