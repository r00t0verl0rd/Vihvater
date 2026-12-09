import AppKit
import SwiftUI
import Combine

// All dimensions are in logical points. Keep the requested fractions separate
// from the clamped geometry so shrinking a window does not erase its layout.
struct EditorWorkspaceGeometry {
    static let divider: CGFloat = 10
    static let defaultInspector: CGFloat = 0.26
    static let defaultTimeline: CGFloat = 0.40
    let size: CGSize
    let inspectorFraction: CGFloat
    let timelineFraction: CGFloat
    var availableWidth: CGFloat { max(0,size.width-Self.divider) }
    var availableHeight: CGFloat { max(0,size.height-Self.divider) }
    static func split(_ available: CGFloat, fraction: CGFloat, minimum: CGFloat, otherMinimum: CGFloat) -> CGFloat {
        let total = max(0,available)
        let ratio = fraction.isFinite ? min(1,max(0,fraction)) : 0.5
        let minSum = minimum+otherMinimum
        // Unexpected tiny sizes (e.g. transient layouts) must remain valid.
        if total < minSum { return total*minimum/minSum }
        return min(total-otherMinimum,max(minimum,total*ratio))
    }
    var inspectorWidth: CGFloat { Self.split(availableWidth,fraction:inspectorFraction,minimum:232,otherMinimum:320) }
    var previewWidth: CGFloat { availableWidth-inspectorWidth }
    var timelineHeight: CGFloat { Self.split(availableHeight,fraction:timelineFraction,minimum:128,otherMinimum:170) }
    var previewHeight: CGFloat { availableHeight-timelineHeight }
}

@MainActor
final class EditorWorkspaceLayout: ObservableObject {
    @Published private(set) var inspectorFraction: CGFloat
    @Published private(set) var timelineFraction: CGFloat
    private let defaults: UserDefaults?
    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        func fraction(_ key: String,_ fallback: CGFloat) -> CGFloat {
            guard let raw = defaults?.object(forKey:key) as? NSNumber,raw.doubleValue.isFinite else { return fallback }
            return min(1,max(0,CGFloat(raw.doubleValue)))
        }
        inspectorFraction = fraction("editorInspectorFraction",EditorWorkspaceGeometry.defaultInspector)
        timelineFraction = fraction("editorTimelineFraction",EditorWorkspaceGeometry.defaultTimeline)
    }
    func geometry(_ size:CGSize) -> EditorWorkspaceGeometry {
        EditorWorkspaceGeometry(size:size,inspectorFraction:inspectorFraction,timelineFraction:timelineFraction)
    }
    func resizeInspector(by delta:CGFloat,in size:CGSize) {
        let g = geometry(size)
        guard g.availableWidth > 0 else { return }
        let target = EditorWorkspaceGeometry.split(g.availableWidth,fraction:(g.inspectorWidth-delta)/g.availableWidth,minimum:232,otherMinimum:320)
        let value = target/g.availableWidth
        if value != inspectorFraction { inspectorFraction = value }
    }
    func resizeTimeline(by delta:CGFloat,in size:CGSize) {
        let g = geometry(size)
        guard g.availableHeight > 0 else { return }
        let target = EditorWorkspaceGeometry.split(g.availableHeight,fraction:(g.timelineHeight-delta)/g.availableHeight,minimum:128,otherMinimum:170)
        let value = target/g.availableHeight
        if value != timelineFraction { timelineFraction = value }
    }
    func resetInspector() { inspectorFraction = EditorWorkspaceGeometry.defaultInspector; save() }
    func resetTimeline() { timelineFraction = EditorWorkspaceGeometry.defaultTimeline; save() }
    func save() {
        defaults?.set(Double(inspectorFraction),forKey:"editorInspectorFraction")
        defaults?.set(Double(timelineFraction),forKey:"editorTimelineFraction")
    }
}

// Native drag handle; use window coordinates, not coordinates relative to
// the moving handle. No implicit SwiftUI animations or gesture-state resets.
@MainActor
final class EditorDividerView: NSView {
    var vertical = true
    var onDelta: (CGFloat)->Void = { _ in }
    var onFinish: ()->Void = {}
    var onReset: ()->Void = {}
    private var previous: CGPoint?
    private var hovered = false
    private var tracking: NSTrackingArea?
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        addCursorRect(bounds,cursor:vertical ? .resizeLeftRight : .resizeUpDown)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect:.zero,options:[.inVisibleRect,.activeInKeyWindow,.mouseEnteredAndExited],owner:self,userInfo:nil)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event:NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event:NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event:NSEvent) {
        if event.clickCount == 2 { previous = nil; onReset(); needsDisplay = true; return }
        previous = event.locationInWindow; needsDisplay = true
    }
    override func mouseDragged(with event:NSEvent) {
        guard let last = previous else { return }
        let point = event.locationInWindow
        previous = point
        onDelta(vertical ? point.x-last.x : last.y-point.y)
        (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
    }
    override func mouseUp(with event:NSEvent) {
        if previous != nil { previous = nil; onFinish() }
        needsDisplay = true
    }
    override func draw(_ dirtyRect:NSRect) {
        let active = hovered || previous != nil
        let length = min(36,vertical ? bounds.height : bounds.width)
        let thickness: CGFloat = active ? 3 : 2
        let grip = vertical
            ? CGRect(x:bounds.midX-thickness/2,y:bounds.midY-length/2,width:thickness,height:length)
            : CGRect(x:bounds.midX-length/2,y:bounds.midY-thickness/2,width:length,height:thickness)
        (active ? NSColor.controlAccentColor : NSColor.secondaryLabelColor.withAlphaComponent(0.38)).setFill()
        NSBezierPath(roundedRect:grip,xRadius:1.5,yRadius:1.5).fill()
    }
}

@MainActor
struct EditorDivider: NSViewRepresentable {
    let vertical: Bool
    let onDelta: (CGFloat)->Void
    let onFinish: ()->Void
    let onReset: ()->Void
    func makeNSView(context:Context) -> EditorDividerView {
        let view = EditorDividerView(frame:.zero)
        view.vertical = vertical
        view.setAccessibilityLabel(vertical ? "Ширина инспектора" : "Высота таймлайна")
        view.toolTip = "Перетащите для изменения размера. Двойной щелчок — сброс."
        updateNSView(view,context:context)
        return view
    }
    func updateNSView(_ view:EditorDividerView,context:Context) {
        view.onDelta = onDelta; view.onFinish = onFinish; view.onReset = onReset
    }
}
