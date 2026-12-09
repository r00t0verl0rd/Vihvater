import AppKit
@preconcurrency import AVFoundation
import QuartzCore
import SwiftUI
import Combine

@MainActor
private final class EditorVideoSurface: NSView {
    let videoLayer = AVPlayerLayer()
    override init(frame:NSRect) {
        super.init(frame:frame)
        wantsLayer = true
        let backing = CALayer(); backing.backgroundColor = NSColor.black.cgColor
        layer = backing
        videoLayer.videoGravity = .resizeAspect
        backing.addSublayer(videoLayer)
    }
    required init?(coder:NSCoder) { fatalError("Programmatic view") }
    override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); videoLayer.frame = bounds; CATransaction.commit() }
}
@MainActor
private struct EditorPlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> EditorVideoSurface {
        let view = EditorVideoSurface(frame:.zero); view.videoLayer.player = player; return view
    }
    func updateNSView(_ view:EditorVideoSurface,context:Context) {
        if view.videoLayer.player !== player { view.videoLayer.player = player }
    }
}
private struct EditorFrameDiagram: View {
    let canvas: CGSize
    let frame: CGRect
    var body: some View {
        GeometryReader { geo in
            let factor = min(max(1,geo.size.width-8)/canvas.width,max(1,geo.size.height-8)/canvas.height)
            let width = canvas.width*factor
            let height = canvas.height*factor
            ZStack(alignment:.topLeading) {
                Rectangle().fill(.black.opacity(0.5))
                Rectangle().fill(.blue.opacity(0.18)).overlay(Rectangle().strokeBorder(.blue,lineWidth:1))
                    .frame(width:max(1,frame.width*factor),height:max(1,frame.height*factor))
                    .position(x:frame.midX*factor,y:frame.midY*factor)
            }.frame(width:width,height:height).clipped().overlay(Rectangle().strokeBorder(.white.opacity(0.6),lineWidth:1))
                .position(x:geo.size.width/2,y:geo.size.height/2)
        }
    }
}

@MainActor
private struct EditorScreen: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var workspace: EditorWorkspaceLayout
    let window: () -> NSWindow?
    private let accent = Color(red: 0.39, green: 0.58, blue: 1)
    private let panel = Color(red: 0.125, green: 0.132, blue: 0.155)

    private func stamp(_ t: Double) -> String {
        let n = Int(max(0,t)*100)
        return String(format: "%02d:%02d.%02d",n/6000,(n/100)%60,n%100)
    }
    private func cloud<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().frame(maxWidth:.infinity,maxHeight:.infinity).padding(12)
            .background(panel,in:RoundedRectangle(cornerRadius:16))
            .overlay(RoundedRectangle(cornerRadius:16).strokeBorder(.white.opacity(0.06)))
    }
    private func tool(_ title:String,_ symbol:String,action:@escaping ()->Void) -> some View {
        Button(action:action) { Image(systemName:symbol).font(.system(size:14,weight:.medium)).frame(width:24,height:22) }
            .buttonStyle(.borderless).help(title).accessibilityLabel(title)
    }
    private func heading(_ title:String) -> some View {
        Text(title).font(.system(size:10,weight:.semibold)).tracking(1).foregroundStyle(.secondary)
    }
    private func control(_ title: String, _ value: String, _ range: ClosedRange<Double>, _ binding: Binding<Double>) -> some View {
        VStack(alignment:.leading,spacing:4) {
            HStack { Text(title); Spacer(); Text(value).monospacedDigit().foregroundStyle(.secondary) }
                .font(.system(size:12))
            Slider(value:binding,in:range)
                .controlSize(.small)
        }
    }

    private var toolbar: some View {
        HStack(spacing:12) {
            HStack(spacing:7) {
                Image(systemName:"film.stack").foregroundStyle(accent)
                Text("Монтаж").font(.system(size:17,weight:.semibold))
            }
            Divider().frame(height:22)
            Button { model.chooseMedia(window:window()) } label: { Label("Импорт",systemImage:"plus") }
                .buttonStyle(.bordered).disabled(model.locked)
            tool("Открыть проект · ⌘O","folder") { model.openProject(window:window()) }.disabled(model.locked)
            tool("Сохранить проект · ⌘S","square.and.arrow.down") { model.saveProject(window:window()) }.disabled(model.locked)
            tool("Отменить · ⌘Z","arrow.uturn.backward") { model.undo() }.disabled(model.locked || model.undoCount == 0)
            tool("Повторить · ⇧⌘Z","arrow.uturn.forward") { model.redo() }.disabled(model.locked || model.redoCount == 0)
            Spacer()
            tool("Новый проект","doc.badge.plus") { model.showReset = true }.disabled(model.locked)
            Button { model.chooseExport(window:window()) } label: {
                Label("Экспорт",systemImage:"square.and.arrow.up").font(.system(size:13,weight:.semibold)).padding(.horizontal,9)
            }.buttonStyle(.borderedProminent).tint(accent).disabled(model.locked || !model.project.hasVideo)
        }
    }
    private var inspector: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                heading("ПРОЕКТ")
                Text(model.canvasLabel).font(.system(size:16,weight:.semibold,design:.monospaced)).lineLimit(1).minimumScaleFactor(0.7)
                Picker("Разрешение",selection:Binding(get:{model.project.size},set:{model.setSize($0)})) {
                    ForEach(EditorSize.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden()
                HStack {
                    Text("Частота").foregroundStyle(.secondary)
                    Spacer()
                    Picker("FPS",selection:Binding(get:{model.project.fps},set:{model.setFPS($0)})) {
                        ForEach([24,25,30,60],id:\.self) { Text("\($0) fps").tag($0) }
                    }.labelsHidden().frame(width:100)
                }.font(.caption)
                Picker("Кодек",selection:$model.codec) {
                    ForEach(VideoCodec.allCases,id:\.self) { Text($0.title).tag($0) }
                }
                Picker("Контейнер",selection:$model.mov) {
                    Text("MP4").tag(false); Text("MOV").tag(true)
                }.pickerStyle(.segmented).disabled(model.codec.requiresMOV)
                Picker("Битрейт",selection:$model.bitrateIndex) {
                    ForEach(VideoBitrate.titles.indices,id:\.self) { Text(VideoBitrate.titles[$0]).tag($0) }
                }.disabled(!model.codec.supportsRateControl)
                Picker("Сжатие",selection:$model.compression) {
                    ForEach(VideoCompression.allCases,id:\.self) { Text($0.title).tag($0) }
                }.disabled(!model.codec.supportsRateControl)
                Divider()
                if let clip = model.clip { clipInspector(clip) }
                else {
                    heading("КЛИП")
                    Text("Выбери клип на таймлайне, чтобы изменить звук, кадр или положение.").font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                heading("БЫСТРЫЕ КОМАНДЫ")
                Text("Пробел — воспроизведение\nDelete — удалить\n⇧ Delete — удалить со сдвигом\n← / → — один кадр\n⌘B — разделить\n⌘D — дублировать")
                    .font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(5)
            }.frame(maxWidth:.infinity,alignment:.leading)
                .padding(.trailing,4)
        }.disabled(model.locked)
    }

    private func clipInspector(_ clip:EditorClip) -> some View {
        VStack(alignment:.leading,spacing:12) {
            heading(clip.kind == .video ? "ВИДЕОКЛИП" : "АУДИОКЛИП")
            Text(clip.name).font(.system(size:13,weight:.semibold)).lineLimit(2)
            HStack { Text("На шкале"); Spacer(); Text(stamp(clip.offset)).monospacedDigit() }.font(.caption)
            HStack { Text("Длительность"); Spacer(); Text(stamp(clip.length)).monospacedDigit() }.font(.caption)
            if clip.kind == .video && clip.audioDetached == true {
                Label("Звук на отдельной дорожке",systemImage:"waveform").font(.caption).foregroundStyle(.secondary)
            } else {
            VStack(alignment:.leading,spacing:6) {
                HStack { Text("Усиление"); Spacer(); Text(EditorGain.label(clip.volume)).monospacedDigit() }.font(.system(size:12))
                Slider(value:Binding(get:{EditorGain.db(model.clip?.volume ?? clip.volume)},set:{model.setGainDB($0)}),
                       in:EditorGain.minimum...EditorGain.maximum,onEditingChanged:{model.gainEditing($0)})
                    .controlSize(.small)
                HStack {
                    ForEach(AudioGain.presets, id:\.self) { db in
                        Button(AudioGain.presetLabel(db)) { model.setGainDB(db) }
                    }
                }.controlSize(.small)
                if let peak = model.estimatedPeak(clip) {
                    HStack { Text("Пик клипа (оценка)"); Spacer(); Text(AudioGain.peakLabel(peak)).monospacedDigit() }.font(.caption2)
                    ProgressView(value:AudioGain.meter(peak)).tint(AudioGain.overloaded(peak) ? .red : .green)
                    if AudioGain.overloaded(peak) { Label(AudioGain.overloadMessage,systemImage:"exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange) }
                } else if clip.volume > 1 {
                    Label("Возможна перегрузка звука",systemImage:"exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
                }
                if clip.volume > 1 { Text("Усиление до +18 дБ может вызвать искажения. Сумма дорожек также может перегружаться.").font(.caption2).foregroundStyle(.secondary) }
            }
            if clip.kind == .video {
                Button { model.detachSelectedAudio() } label: { Label("Отделить аудио",systemImage:"waveform.path") }.controlSize(.small)
            }
            }
            if clip.kind == .video {
                Divider()
                heading("КАДР")
                if let source = model.sourceSize(clip) {
                    let frame = clip.frame(in:model.canvasSize,source:source)
                    VStack(alignment:.leading,spacing:5) {
                        HStack { Text("Исходник"); Spacer(); Text(EditorModel.sizeLabel(source)).monospacedDigit() }
                        HStack { Text("На холсте"); Spacer(); Text(EditorModel.sizeLabel(frame.size)).monospacedDigit() }
                    }.font(.caption)
                    EditorFrameDiagram(canvas:model.canvasSize,frame:frame).frame(height:70)
                } else { Text("Чтение разрешения…").font(.caption).foregroundStyle(.secondary) }
                control("Масштаб","\(Int(clip.scale*100))%",0.1...4,
                        Binding(get: {model.clip?.scale ?? clip.scale}, set: {v in model.changeSelected{$0.scale=v}}))
                control("Прозрачность","\(Int(clip.opacity*100))%",0...1,
                        Binding(get: {model.clip?.opacity ?? clip.opacity}, set: {v in model.changeSelected{$0.opacity=v}}))
                control("X",String(format:"%.0f%%",clip.x*100),-1...1,
                        Binding(get: {model.clip?.x ?? clip.x}, set: {v in model.changeSelected{$0.x=v}}))
                control("Y",String(format:"%.0f%%",clip.y*100),-1...1,
                        Binding(get: {model.clip?.y ?? clip.y}, set: {v in model.changeSelected{$0.y=v}}))
                Button("Сброс кадра") { model.changeSelected { $0.scale=1; $0.opacity=1; $0.x=0; $0.y=0 } }
                    .controlSize(.small)
            }
            Divider()
            HStack {
                Button { model.duplicate() } label:{ Label("Копия",systemImage:"plus.square.on.square") }
                Spacer()
                tool("Удалить","trash") { model.removeClip() }
            }.controlSize(.small)
        }
    }
    private func preview(compact:Bool) -> some View {
        VStack(spacing:8) {
            HStack {
                heading("ХОЛСТ")
                Text(model.canvasLabel).font(.system(size:12,weight:.medium,design:.monospaced)).lineLimit(1).minimumScaleFactor(0.7)
                Spacer()
                Toggle(isOn:$model.showGuides) { Label("Границы",systemImage:"viewfinder") }.toggleStyle(.button).controlSize(.small).help("Показать границы видеослоёв; не влияет на экспорт")
            }
            ZStack {
                RoundedRectangle(cornerRadius:12).fill(.black)
                if model.project.hasVideo {
                    GeometryReader { geo in
                        let canvas = model.canvasSize
                        let scale = min(max(1,geo.size.width-24)/canvas.width,max(1,geo.size.height-24)/canvas.height)
                        let width = canvas.width*scale
                        let height = canvas.height*scale
                        ZStack(alignment:.topLeading) {
                            EditorPlayerView(player:model.player).frame(width:width,height:height)
                            if model.showGuides {
                                Rectangle().strokeBorder(Color.white.opacity(0.55),lineWidth:1)
                                ForEach(model.project.clips.filter { clip in
                                    clip.kind == .video && !model.project.hiddenVideo.contains(clip.lane) &&
                                    clip.offset <= model.position && clip.finish > min(model.position,max(0,model.project.duration-0.001))
                                }) { clip in
                                    if let source = model.sourceSize(clip) {
                                        let frame = clip.frame(in:canvas,source:source)
                                        let color = model.selected == clip.id ? Color.blue : Color.white.opacity(0.6)
                                        ZStack(alignment:.topLeading) {
                                            Rectangle().strokeBorder(color,style:StrokeStyle(lineWidth:1.5,dash:[5,3]))
                                            Text(EditorModel.sizeLabel(source)).font(.system(size:10,weight:.medium,design:.monospaced))
                                                .padding(3).background(.black.opacity(0.72),in:RoundedRectangle(cornerRadius:4)).padding(4)
                                        }.frame(width:max(1,frame.width*scale),height:max(1,frame.height*scale))
                                            .position(x:frame.midX*scale,y:frame.midY*scale)
                                    }
                                }
                            }
                        }.frame(width:width,height:height).clipped()
                            .position(x:geo.size.width/2,y:geo.size.height/2)
                    }
                } else {
                    ViewThatFits(in:.vertical) {
                        VStack(spacing:10) {
                            Image(systemName:"film.stack").font(.system(size:34,weight:.ultraLight)).foregroundStyle(.secondary)
                            Text("Начни с первого видео").font(.headline)
                            Text("Перетащи файл из Finder на дорожку или открой импорт.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button { model.chooseMedia(window:window(),kind:.video) } label: { Label("Добавить видео",systemImage:"plus") }
                                .buttonStyle(.borderedProminent).tint(accent)
                        }.padding(8).fixedSize(horizontal:false,vertical:true)
                        Button { model.chooseMedia(window:window(),kind:.video) } label: { Label("Добавить видео",systemImage:"plus") }
                            .buttonStyle(.borderedProminent).tint(accent)
                    }
                }
                if model.loading || model.preparing {
                    ProgressView().controlSize(.small).padding(10).background(.regularMaterial,in:Capsule())
                        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topTrailing).padding(10)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
            HStack(spacing:compact ? 3 : 12) {
                Text(stamp(model.position)).font(.system(size:12,weight:.medium,design:.monospaced))
                Spacer()
                tool("К началу","backward.end.fill") { model.pause(); model.seek(0) }
                if !compact { tool("Предыдущий кадр","backward.frame.fill") { model.pause(); model.seek(model.position-1/Double(model.project.fps)) } }
                Button { model.togglePlayback() } label: {
                    Image(systemName:model.playing ? "pause.fill":"play.fill").frame(width:32,height:24)
                }.buttonStyle(.borderedProminent).tint(accent).disabled(!model.canTogglePlayback)
                    .help(model.preparing ? "Воспроизвести после подготовки" : (model.playing ? "Пауза" : "Воспроизвести"))
                if !compact { tool("Следующий кадр","forward.frame.fill") { model.pause(); model.seek(model.position+1/Double(model.project.fps)) } }
                tool("К концу","forward.end.fill") { model.pause(); model.seek(model.project.duration) }
                Spacer()
                Text(stamp(model.project.duration)).font(.system(size:12,design:.monospaced)).foregroundStyle(.secondary)
            }
        }
    }
    private func timelineToolbar(width:CGFloat) -> some View {
        HStack(spacing:9) {
            if width >= 680 { heading("ТАЙМЛАЙН") }
            Menu {
                Button("Импорт видео") { model.chooseMedia(window:window(),kind:.video) }
                Button("Импорт аудио") { model.chooseMedia(window:window(),kind:.audio) }
                Divider()
                Button("Видеодорожка") { model.addLane(.video) }.disabled(model.project.videoLanes >= 24)
                Button("Аудиодорожка") { model.addLane(.audio) }.disabled(model.project.audioLanes >= 24)
                Divider()
                Menu("Удалить видеодорожку") {
                    ForEach(0..<model.project.videoLanes,id:\.self) { lane in
                        Button("Видео \(lane+1)") { model.requestRemoveLane(.video,lane) }
                    }
                }.disabled(model.project.videoLanes <= 1)
                Menu("Удалить аудиодорожку") {
                    ForEach(0..<model.project.audioLanes,id:\.self) { lane in
                        Button("Аудио \(lane+1)") { model.requestRemoveLane(.audio,lane) }
                    }
                }.disabled(model.project.audioLanes <= 1)
            } label:{ Label("Добавить",systemImage:"plus") }.disabled(model.locked)
            tool("Разделить · ⌘B","scissors") { model.split() }.disabled(model.locked)
            tool("Удалить со сдвигом · ⇧Delete","arrow.left.to.line") { model.rippleDelete() }.disabled(model.locked || model.clip == nil)
            Toggle(isOn:$model.snap) { Image(systemName:"magnet") }.toggleStyle(.button).help("Привязка клипов к границам и курсору")
            Spacer()
            Image(systemName:"minus.magnifyingglass").foregroundStyle(.secondary)
            Slider(value:Binding(get:{log10(model.zoom)},set:{model.zoom = pow(10,$0)}),in:log10(0.005)...log10(360)).frame(width:width < 680 ? 76 : 110)
            Text(String(format:model.zoom < 1 ? "%.2f px/s" : "%.0f px/s",model.zoom)).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            Image(systemName:"plus.magnifyingglass").foregroundStyle(.secondary)
            tool("Показать весь монтаж","arrow.left.and.right") { model.fitTimeline(width:Double(width)) }
        }.controlSize(.small)
    }
    var body: some View {
        VStack(spacing:10) {
            toolbar.padding(.horizontal,4)
            GeometryReader { geo in
                let g = workspace.geometry(geo.size)
                VStack(spacing:0) {
                    HStack(spacing:0) {
                        cloud { preview(compact:g.previewWidth < 440) }
                            .frame(width:g.previewWidth,height:g.previewHeight).clipped()
                        EditorDivider(vertical:true,onDelta:{workspace.resizeInspector(by:$0,in:geo.size)},onFinish:{workspace.save()},onReset:{workspace.resetInspector()})
                            .frame(width:EditorWorkspaceGeometry.divider,height:g.previewHeight)
                        cloud { inspector }
                            .frame(width:g.inspectorWidth,height:g.previewHeight).clipped()
                    }
                    EditorDivider(vertical:false,onDelta:{workspace.resizeTimeline(by:$0,in:geo.size)},onFinish:{workspace.save()},onReset:{workspace.resetTimeline()})
                        .frame(width:geo.size.width,height:EditorWorkspaceGeometry.divider)
                    cloud {
                        VStack(spacing:7) {
                            timelineToolbar(width:max(0,geo.size.width-24))
                            EditorTimelineView(model:model)
                                .frame(maxWidth:.infinity,maxHeight:.infinity)
                                .clipShape(RoundedRectangle(cornerRadius:9))
                        }
                    }.frame(width:geo.size.width,height:g.timelineHeight).clipped()
                }.frame(width:geo.size.width,height:geo.size.height,alignment:.topLeading)
                    .transaction { $0.animation = nil }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
            if model.exporting || !model.message.isEmpty {
                HStack(spacing:8) {
                    if model.exporting { ProgressView().controlSize(.small) }
                    Text(model.message).font(.caption).lineLimit(2).textSelection(.enabled)
                    Spacer()
                    if model.exporting { Button("Отмена") { model.cancelExport() } }
                }.padding(.horizontal,8)
            }
        }.padding(12)
            .background(Color(red:0.077,green:0.083,blue:0.1))
            .preferredColorScheme(.dark)
            .tint(accent)
            .onReceive(model.clock) { _ in model.tick() }
            .confirmationDialog("Очистить монтаж? Исходные файлы останутся.",isPresented:$model.showReset,titleVisibility:.visible) {
                Button("Очистить",role:.destructive) { model.clear() }
            }
            .alert("Удалить дорожку с клипами?",isPresented:$model.showLaneRemoval) {
                Button("Удалить",role:.destructive) { model.confirmLaneRemoval() }
                Button("Отмена",role:.cancel) { model.cancelLaneRemoval() }
            } message: { Text(model.laneRemovalText) }
    }
}

@MainActor
private final class EditorKeyWindow: NSWindow {
    var shortcut: ((NSEvent)->Bool)?
    override func sendEvent(_ event:NSEvent) {
        if event.type == .keyDown, event.modifierFlags.contains(.command), shortcut?(event) == true { return }
        super.sendEvent(event)
    }
}

@MainActor
final class EditorWindow: NSWindowController, NSWindowDelegate {
    let model = EditorModel()
    let workspace = EditorWorkspaceLayout()
    var didClose:(()->Void)?
    init() {
        let visible = NSScreen.main?.visibleFrame.size ?? CGSize(width:1440,height:900)
        let initial = CGSize(width:min(1240,max(690,visible.width-48)),height:min(840,max(460,visible.height-64)))
        let w = EditorKeyWindow(contentRect:NSRect(origin:.zero,size:initial),
                         styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        super.init(window:w)
        w.title = "Видеоредактор"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.appearance = NSAppearance(named:.darkAqua)
        w.backgroundColor = NSColor(srgbRed:0.077,green:0.083,blue:0.1,alpha:1)
        w.contentMinSize = NSSize(width:690,height:460)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = NSHostingView(rootView:EditorScreen(model:model,workspace:workspace,window:{[weak w] in w}))
        w.shortcut = { [weak self,weak w] event in
            guard let self = self, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
            switch key {
            case "z": if event.modifierFlags.contains(.shift) { self.model.redo() } else { self.model.undo() }
            case "d": self.model.duplicate()
            case "b": self.model.split()
            case "s": self.model.saveProject(window:w)
            case "o": self.model.openProject(window:w)
            default: return false
            }
            return true
        }
        w.center()
        _ = w.setFrameAutosaveName("VihvaterEditorWindow")
    }
    required init?(coder:NSCoder) { fatalError("EditorWindow is created programmatically") }
    func windowShouldClose(_ sender:NSWindow)->Bool { !model.exporting && !model.loading }
    func windowWillClose(_ notification:Notification) { model.pause(); didClose?() }
}
