import AppKit
@preconcurrency import AVFoundation
import AVKit
import SwiftUI
import UniformTypeIdentifiers
import Combine

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var project = EditorProject()
    @Published var selected: UUID?
    @Published var preset: EditorPreset = .hevc
    @Published var mov = false
    // Keep UI state in Combine so standalone Command Line Tools need no SwiftUI macro plugin.
    @Published var showReset = false
    @Published private(set) var loading = false
    @Published private(set) var preparing = false
    @Published private(set) var exporting = false
    @Published private(set) var position: Double = 0
    @Published private(set) var playing = false
    @Published private(set) var message = ""
    let player = AVPlayer()
    private var previewTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var session: AVAssetExportSession?
    private var readyProject: EditorProject?
    private var revision = 0

    var clip: EditorClip? { project.clips.first { $0.id == selected } }
    var locked: Bool { loading || exporting }
    var canPlay: Bool { !preparing && readyProject == project && project.duration > 0 }
    func select(_ id: UUID) { selected = id }

    func chooseVideo(window: NSWindow?) {
        guard !locked else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Добавить"
        if let window = window {
            panel.beginSheetModal(for: window) { [weak self] response in
                MainActor.assumeIsolated { if response == .OK { self?.addVideos(panel.urls) } }
            }
        }
    }

    func addVideos(_ urls: [URL]) {
        guard !locked, !urls.isEmpty else { return }
        loading = true
        message = ""
        Task {
            var added: [EditorClip] = []
            var errors: [String] = []
            for url in urls {
                do { added.append(try await EditorEngine.clip(url)) }
                catch { errors.append(url.lastPathComponent + ": " + error.localizedDescription) }
            }
            loading = false
            if !added.isEmpty {
                project.clips.append(contentsOf: added)
                selected = added.first?.id
                rebuild()
            }
            message = errors.joined(separator: "\n")
        }
    }

    func chooseAudio(window: NSWindow?) {
        guard !locked else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.canChooseDirectories = false
        panel.prompt = "Добавить аудио"
        guard let window = window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                if response == .OK, let url = panel.url { self?.addAudio(url) }
            }
        }
    }

    private func addAudio(_ url: URL) {
        guard !locked else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                project.audio = try await EditorEngine.audio(url)
                message = ""
                rebuild()
            } catch { message = error.localizedDescription }
        }
    }

    func removeAudio() { guard !locked else { return }; project.audio = nil; rebuild() }
    func setGain(_ value: Double, music: Bool) {
        guard !locked else { return }
        if music { project.musicVolume = value } else { project.originalVolume = value }
        rebuild()
    }
    func setOffset(_ value: Double) {
        guard !locked, project.audio != nil else { return }
        project.audio?.offset = max(0, min(value, project.duration))
        rebuild()
    }
    func trim(_ value: Double, isStart: Bool) {
        guard !locked, let index = project.clips.firstIndex(where: { $0.id == selected }) else { return }
        let clip = project.clips[index]
        let minimum = min(0.1, clip.duration)
        if isStart { project.clips[index].start = max(0, min(value, clip.end - minimum)) }
        else { project.clips[index].end = min(clip.duration, max(value, clip.start + minimum)) }
        rebuild()
    }
    func resetTrim() {
        guard !locked, let i = project.clips.firstIndex(where: { $0.id == selected }) else { return }
        project.clips[i].start = 0; project.clips[i].end = project.clips[i].duration
        rebuild()
    }
    func removeClip() {
        guard !locked, let i = project.clips.firstIndex(where: { $0.id == selected }) else { return }
        project.clips.remove(at: i)
        selected = project.clips.isEmpty ? nil : project.clips[min(i, project.clips.count - 1)].id
        rebuild()
    }
    func move(_ step: Int) {
        guard !locked, let i = project.clips.firstIndex(where: { $0.id == selected }),
              project.clips.indices.contains(i + step) else { return }
        project.clips.swapAt(i, i + step)
        rebuild()
    }
    func split() {
        guard !locked else { return }
        var offset = 0.0
        for (i, clip) in project.clips.enumerated() {
            let at = position - offset
            if at >= 0.1 && at <= clip.length - 0.1 {
                let point = clip.start + at
                let right = EditorClip(url: clip.url, duration: clip.duration, start: point, end: clip.end)
                project.clips[i].end = point
                project.clips.insert(right, at: i + 1)
                selected = right.id
                rebuild()
                return
            }
            offset += clip.length
        }
    }
    func clear() {
        guard !locked else { return }
        project = EditorProject(); selected = nil; position = 0; message = ""; rebuild()
    }

    private func rebuild() {
        revision += 1
        let generation = revision
        previewTask?.cancel()
        pause()
        position = min(position, project.duration)
        readyProject = nil
        guard !project.clips.isEmpty else {
            player.replaceCurrentItem(with: nil)
            preparing = false
            return
        }
        preparing = true
        let snapshot = project
        previewTask = Task { [weak self] in
            do {
                // Debounce drag gestures: only the last edit builds a composition.
                try await Task.sleep(nanoseconds: 160_000_000)
                let render = try await EditorEngine.build(snapshot)
                try Task.checkCancellation()
                guard let self = self, self.revision == generation else { return }
                self.player.replaceCurrentItem(with: render.playerItem())
                self.readyProject = snapshot
                self.preparing = false
                self.seek(self.position)
            } catch {
                guard !Task.isCancelled, let self = self, self.revision == generation else { return }
                self.preparing = false
                self.player.replaceCurrentItem(with: nil)
                self.message = error.localizedDescription
            }
        }
    }
    func pause() { player.pause(); playing = false }
    func togglePlayback() {
        guard canPlay else { return }
        if playing { pause() }
        else {
            if position >= project.duration - 0.05 { seek(0) }
            player.play(); playing = true
        }
    }
    func seek(_ value: Double) {
        position = max(0, min(value, project.duration))
        guard canPlay else { return }
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: EditorEngine.time(position), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func tick() {
        guard playing else { return }
        let t = CMTimeGetSeconds(player.currentTime())
        if t.isFinite { position = min(project.duration, max(0, t)) }
        if position >= project.duration - 0.03 { pause() }
    }

    func chooseExport(window: NSWindow?) {
        guard !locked, !project.clips.isEmpty, let window = window else { return }
        let panel = NSSavePanel()
        let useMOV = mov
        panel.allowedContentTypes = [useMOV ? .quickTimeMovie : .mpeg4Movie]
        panel.nameFieldStringValue = "Vihvater-edit." + (useMOV ? "mov" : "mp4")
        panel.prompt = "Экспорт"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                if response == .OK, let url = panel.url { self?.export(url, mov: useMOV) }
            }
        }
    }

    private func export(_ url: URL, mov: Bool) {
        guard !locked else { return }
        let snapshot = project
        let sourceURLs = snapshot.clips.map { $0.url } + [snapshot.audio?.url].compactMap { $0 }
        let destination = url.standardizedFileURL.resolvingSymlinksInPath()
        guard !sourceURLs.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == destination }) else {
            message = "Нельзя перезаписать исходный файл."; return
        }
        let format: AVFileType = mov ? .mov : .mp4
        let preset = self.preset
        let staging = url.deletingLastPathComponent().appendingPathComponent(".vihvater-" + UUID().uuidString + (mov ? ".mov" : ".mp4"))
        let existed = FileManager.default.fileExists(atPath: url.path)
        pause()
        exporting = true; message = "Подготовка экспорта…"
        exportTask = Task {
            defer {
                try? FileManager.default.removeItem(at: staging)
                session = nil; exporting = false; exportTask = nil
            }
            do {
                let render = try await EditorEngine.build(snapshot)
                try Task.checkCancellation()
                guard let encoder = AVAssetExportSession(asset: render.asset, presetName: preset.exportPreset),
                      encoder.supportedFileTypes.contains(format) else {
                    throw EditorEngine.fail("Этот кодек или контейнер недоступен. Попробуйте H.264 / MP4.")
                }
                encoder.videoComposition = render.video
                encoder.audioMix = render.audio
                encoder.shouldOptimizeForNetworkUse = true
                session = encoder
                message = "Кодирование…"
                if #available(macOS 15.0, *) {
                    try await encoder.export(to: staging, as: format)
                } else {
                    encoder.outputURL = staging
                    encoder.outputFileType = format
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        encoder.exportAsynchronously { continuation.resume() }
                    }
                    guard encoder.status == .completed else {
                        throw encoder.error ?? EditorEngine.fail("Экспорт прерван.")
                    }
                }
                try Task.checkCancellation()
                if existed {
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: url)
                }
                message = "Сохранено: " + url.lastPathComponent
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                message = Task.isCancelled ? "Экспорт отменён." : error.localizedDescription
            }
        }
    }
    func cancelExport() {
        exportTask?.cancel()
        if #available(macOS 15.0, *) {
            // The async export API responds to Task cancellation.
        } else { session?.cancelExport() }
    }
}

private struct EditorPlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

@MainActor
private struct EditorScreen: View {
    @ObservedObject var model: EditorModel
    let window: () -> NSWindow?
    private let accent = Color(red: 0.35, green: 0.58, blue: 1)
    private let panel = Color(red: 0.125, green: 0.132, blue: 0.155)
    private let clock = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    private func stamp(_ t: Double) -> String {
        let seconds = Int(max(0, t) * 10)
        return String(format: "%02d:%02d.%d", seconds / 600, (seconds / 10) % 60, seconds % 10)
    }
    private func cloud<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().padding(14)
            .background(panel, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.07)))
    }
    private func tool(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 19, height: 19) }
            .help(title).accessibilityLabel(title)
    }
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "film").foregroundStyle(accent).font(.system(size: 20, weight: .semibold))
                Text("Монтаж").font(.system(size: 19, weight: .semibold))
                Button { model.chooseVideo(window: window()) } label: { Label("Видео", systemImage: "plus") }
                    .disabled(model.locked)
                Button { model.chooseAudio(window: window()) } label: { Label("Аудио", systemImage: "waveform") }
                    .disabled(model.locked)
                Spacer()
                tool("Очистить проект", "trash") { model.showReset = true }
                    .disabled(model.locked || model.project.clips.isEmpty && model.project.audio == nil)
                Picker("Кодек", selection: $model.preset) {
                    ForEach(EditorPreset.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().frame(width: 155).disabled(model.locked)
                Picker("Контейнер", selection: $model.mov) {
                    Text("MP4").tag(false); Text("MOV").tag(true)
                }.labelsHidden().frame(width: 80).disabled(model.locked)
                Button { model.chooseExport(window: window()) } label: {
                    Label("Экспорт", systemImage: "square.and.arrow.up").padding(.horizontal, 6)
                }.buttonStyle(.borderedProminent).tint(accent).disabled(model.locked || model.project.clips.isEmpty)
            }
            HStack(alignment: .top, spacing: 12) {
                cloud {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 15) {
                            Text("КЛИП").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            if let clip = model.clip {
                                Text(clip.name).font(.headline).lineLimit(2)
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack { Text("Начало"); Spacer(); Text(stamp(clip.start)).monospacedDigit() }
                                    Slider(value: Binding(get: { clip.start }, set: { model.trim($0, isStart: true) }), in: 0...clip.duration)
                                    HStack { Text("Конец"); Spacer(); Text(stamp(clip.end)).monospacedDigit() }
                                    Slider(value: Binding(get: { clip.end }, set: { model.trim($0, isStart: false) }), in: 0...clip.duration)
                                    HStack { Text("Длительность").foregroundStyle(.secondary); Spacer(); Text(stamp(clip.length)).monospacedDigit() }
                                }
                                HStack {
                                    Button("Сброс") { model.resetTrim() }
                                    Spacer()
                                    tool("Удалить клип", "trash") { model.removeClip() }
                                }
                            } else { Text("Выберите клип на дорожке").foregroundStyle(.secondary) }
                            Divider()
                            Text("ЗВУК").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text("Оригинал · " + String(Int(model.project.originalVolume * 100)) + "%")
                            Slider(value: Binding(get: { model.project.originalVolume }, set: { model.setGain($0, music: false) }), in: 0...1)
                            if let audio = model.project.audio {
                                HStack {
                                    Text(audio.url.lastPathComponent).lineLimit(2)
                                    Spacer()
                                    tool("Удалить аудио", "xmark") { model.removeAudio() }
                                }
                                Text("Громкость · " + String(Int(model.project.musicVolume * 100)) + "%")
                                Slider(value: Binding(get: { model.project.musicVolume }, set: { model.setGain($0, music: true) }), in: 0...1)
                                Text("Смещение · " + stamp(audio.offset))
                                Slider(value: Binding(get: { min(audio.offset, model.project.duration) }, set: { model.setOffset($0) }), in: 0...max(0.01, model.project.duration))
                            } else { Button("Добавить аудио") { model.chooseAudio(window: window()) } }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.disabled(model.locked)
                }.frame(width: 236)
                cloud {
                    ZStack {
                        RoundedRectangle(cornerRadius: 13).fill(.black)
                        if !model.project.clips.isEmpty {
                            EditorPlayerView(player: model.player).clipShape(RoundedRectangle(cornerRadius: 13))
                        } else {
                            VStack(spacing: 14) {
                                Image(systemName: "film.stack").font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
                                Text("Добавьте видео для монтажа").font(.headline)
                                Button("Открыть видео") { model.chooseVideo(window: window()) }.buttonStyle(.borderedProminent).tint(accent)
                            }
                        }
                        if model.preparing || model.loading {
                            ProgressView().controlSize(.small).padding(12)
                                .background(.regularMaterial, in: Capsule())
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(12)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(maxHeight: .infinity)
            cloud {
                VStack(spacing: 10) {
                    HStack {
                        tool("К началу", "backward.end.fill") { model.seek(0) }
                        tool(model.playing ? "Пауза" : "Воспроизвести", model.playing ? "pause.fill" : "play.fill") { model.togglePlayback() }
                            .disabled(!model.canPlay)
                        Text(stamp(model.position) + " / " + stamp(model.project.duration)).monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        tool("Разделить в позиции курсора", "scissors") { model.split() }.disabled(model.locked || model.project.clips.isEmpty)
                        tool("Переместить влево", "arrow.left") { model.move(-1) }.disabled(model.locked || model.clip == nil)
                        tool("Переместить вправо", "arrow.right") { model.move(1) }.disabled(model.locked || model.clip == nil)
                    }
                    Slider(value: Binding(get: { model.position }, set: { model.seek($0) }), in: 0...max(0.01, model.project.duration))
                        .disabled(!model.canPlay)
                    GeometryReader { geo in
                        ScrollView(.horizontal, showsIndicators: true) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 4) {
                                    ForEach(model.project.clips) { clip in
                                        Button { model.select(clip.id) } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: "film")
                                                Text(clip.name).lineLimit(1)
                                                Spacer(minLength: 0)
                                            }.font(.caption.weight(.medium))
                                                .padding(8)
                                                .frame(width: max(86, (geo.size.width - 4 * CGFloat(max(0, model.project.clips.count - 1))) * CGFloat(clip.length / max(0.01, model.project.duration))), height: 42)
                                                .background(accent.opacity(model.selected == clip.id ? 0.55 : 0.22), in: RoundedRectangle(cornerRadius: 9))
                                                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(accent.opacity(model.selected == clip.id ? 1 : 0.3)))
                                        }.buttonStyle(.plain)
                                    }
                                    if model.project.clips.isEmpty {
                                        Text("Дорожка видео").foregroundStyle(.secondary).frame(width: max(100, geo.size.width), height: 42)
                                    }
                                }
                                if let audio = model.project.audio {
                                    let total = max(0.01, model.project.duration)
                                    let start = min(total, audio.offset)
                                    let length = min(max(0, total - start), audio.duration)
                                    HStack(spacing: 0) {
                                        Color.clear.frame(width: geo.size.width * CGFloat(start / total))
                                        Label(audio.url.lastPathComponent, systemImage: "waveform").lineLimit(1).font(.caption)
                                            .padding(.horizontal, 8)
                                            .frame(width: max(1, geo.size.width * CGFloat(length / total)), height: 28, alignment: .leading)
                                            .background(Color.purple.opacity(0.36), in: RoundedRectangle(cornerRadius: 7))
                                            .clipped()
                                    }
                                }
                            }
                        }
                    }.frame(height: model.project.audio == nil ? 52 : 84)
                }
            }
            if model.exporting || !model.message.isEmpty {
                HStack(spacing: 8) {
                    if model.exporting { ProgressView().controlSize(.small) }
                    Text(model.message).font(.caption).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    if model.exporting { Button("Отмена") { model.cancelExport() } }
                }.padding(.horizontal, 8)
            }
        }.padding(16)
            .background(Color(red: 0.077, green: 0.083, blue: 0.1))
            .preferredColorScheme(.dark)
            .tint(accent)
            .onReceive(clock) { _ in model.tick() }
            .onDisappear { model.pause() }
            .confirmationDialog("Очистить монтаж? Исходные файлы останутся.", isPresented: $model.showReset, titleVisibility: .visible) {
                Button("Очистить", role: .destructive) { model.clear() }
            }
    }
}

@MainActor
final class EditorWindow: NSWindowController, NSWindowDelegate {
    let model = EditorModel()
    var didClose: (() -> Void)?
    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 710),
                         styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        super.init(window: w)
        w.title = "Видеоредактор"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        // Keep traffic lights separate from the editor's toolbar.
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = NSColor(srgbRed: 0.077, green: 0.083, blue: 0.1, alpha: 1)
        w.minSize = NSSize(width: 840, height: 540)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = NSHostingView(rootView: EditorScreen(model: model, window: { [weak w] in w }))
        w.center()
    }
    required init?(coder: NSCoder) { fatalError("EditorWindow is created programmatically") }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !model.exporting && !model.loading }
    func windowWillClose(_ notification: Notification) { model.pause(); didClose?() }
}
