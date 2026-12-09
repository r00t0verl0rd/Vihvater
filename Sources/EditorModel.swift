import AppKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers
import Combine

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var project = EditorProject()
    @Published var selected: UUID?
    @Published var preset: EditorPreset = .hevc
    @Published var mov = false
    @Published var showReset = false
    @Published var snap = true
    @Published var zoom: Double = 60
    @Published private(set) var loading = false
    @Published private(set) var preparing = false
    @Published private(set) var exporting = false
    @Published private(set) var position: Double = 0
    @Published private(set) var playing = false
    @Published private(set) var message = ""
    @Published private(set) var undoCount = 0
    @Published private(set) var redoCount = 0
    let player = AVPlayer()
    private var previewTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var session: AVAssetExportSession?
    private var readyProject: EditorProject?
    private var revision = 0
    private var undoStack: [EditorProject] = []
    private var redoStack: [EditorProject] = []

    var clip: EditorClip? { project.clips.first { $0.id == selected } }
    var locked: Bool { loading || exporting }
    var canPlay: Bool { !preparing && readyProject == project && project.hasVideo }
    func select(_ id: UUID?) { selected = id }

    private func commit(_ value: EditorProject) {
        guard !locked, value != project, value.validated() else { return }
        undoStack.append(project)
        if undoStack.count > 80 { undoStack.removeFirst() }
        redoStack.removeAll()
        undoCount = undoStack.count; redoCount = 0
        project = value
        refreshSelection()
        rebuild()
    }
    private func refreshSelection() {
        if let selected = selected, !project.clips.contains(where: { $0.id == selected }) { self.selected = nil }
    }
    func undo() {
        guard !locked, let previous = undoStack.popLast() else { return }
        redoStack.append(project); project = previous
        undoCount = undoStack.count; redoCount = redoStack.count
        refreshSelection(); rebuild()
    }
    func redo() {
        guard !locked, let next = redoStack.popLast() else { return }
        undoStack.append(project); project = next
        undoCount = undoStack.count; redoCount = redoStack.count
        refreshSelection(); rebuild()
    }
    func chooseMedia(window: NSWindow?, kind: EditorKind? = nil) {
        guard !locked, let window = window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = kind == .audio ? [.audio, .movie] : kind == .video ? [.movie, .video] : [.movie, .video, .audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Добавить"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                if response == .OK { self?.importMedia(panel.urls, kind: kind) }
            }
        }
    }
    func addVideos(_ urls: [URL]) { importMedia(urls, kind: .video) }

    func importMedia(_ urls: [URL], kind: EditorKind? = nil, lane: Int? = nil, at: Double? = nil) {
        guard !locked, !urls.isEmpty else { return }
        loading = true; message = ""
        Task {
            var next = project
            var latest: UUID?
            var errors: [String] = []
            for url in urls where url.isFileURL {
                do {
                    var clip = try await EditorEngine.clip(url, kind: kind)
                    let target = max(0, min(lane ?? 0, next.lanes(clip.kind) - 1))
                    clip.lane = target
                    let laneEnd = next.clips.filter { $0.kind == clip.kind && $0.lane == target }.map(\.finish).max() ?? 0
                    clip.offset = at ?? laneEnd
                    if !next.isValid(clip) { clip.offset = max(clip.offset, laneEnd) }
                    guard next.isValid(clip), next.clips.count < 2000 else { throw EditorEngine.fail("Не удалось разместить клип.") }
                    next.clips.append(clip); latest = clip.id
                } catch { errors.append(url.lastPathComponent + ": " + error.localizedDescription) }
            }
            loading = false
            commit(next)
            if let latest = latest { selected = latest }
            message = errors.joined(separator: "\n")
        }
    }
    func update(_ clip: EditorClip) {
        guard !locked, let index = project.clips.firstIndex(where: { $0.id == clip.id }), project.isValid(clip) else { return }
        var next = project; next.clips[index] = clip; commit(next)
    }
    func changeSelected(_ action: (inout EditorClip) -> Void) {
        guard var clip = clip else { return }
        action(&clip); update(clip)
    }
    func setSize(_ size: EditorSize) { var next = project; next.size = size; commit(next) }
    func setFPS(_ fps: Int) { var next = project; next.fps = fps; commit(next) }
    func addLane(_ kind: EditorKind) {
        var next = project
        if kind == .video { next.videoLanes += 1 } else { next.audioLanes += 1 }
        commit(next)
    }
    func toggleMute(_ kind: EditorKind, _ lane: Int) {
        var next = project
        if kind == .video {
            if next.mutedVideo.contains(lane) { next.mutedVideo.remove(lane) } else { next.mutedVideo.insert(lane) }
        } else {
            if next.mutedAudio.contains(lane) { next.mutedAudio.remove(lane) } else { next.mutedAudio.insert(lane) }
        }
        commit(next)
    }
    func toggleHidden(_ lane: Int) {
        var next = project
        if next.hiddenVideo.contains(lane) { next.hiddenVideo.remove(lane) } else { next.hiddenVideo.insert(lane) }
        commit(next)
    }
    func removeClip() {
        guard let id = selected else { return }
        var next = project; next.clips.removeAll { $0.id == id }; commit(next)
    }
    func duplicate() {
        guard var value = clip else { return }
        var next = project; value.id = UUID()
        value.offset = next.clips.filter { $0.kind == value.kind && $0.lane == value.lane }.map(\.finish).max() ?? 0
        next.clips.append(value); commit(next)
        if project.clips.contains(where: { $0.id == value.id }) { selected = value.id }
    }
    func split() {
        guard var left = clip ?? project.clips.filter({ $0.kind == .video && $0.offset < position && $0.finish > position }).max(by: { $0.lane < $1.lane }),
              let index = project.clips.firstIndex(where: { $0.id == left.id }) else { return }
        let point = left.start + position - left.offset
        guard point - left.start >= 0.05, left.end - point >= 0.05 else { return }
        var right = left; right.id = UUID(); right.offset = position; right.start = point
        left.end = point
        var next = project; next.clips[index] = left; next.clips.append(right); commit(next)
        if project.clips.contains(where: { $0.id == right.id }) { selected = right.id }
    }
    func rippleDelete() {
        guard let removed = clip else { return }
        var next = project
        next.clips.removeAll { $0.id == removed.id }
        for i in next.clips.indices where next.clips[i].kind == removed.kind && next.clips[i].lane == removed.lane && next.clips[i].offset >= removed.finish - 0.00001 {
            next.clips[i].offset -= removed.length
        }
        commit(next)
    }
    func clear() { commit(EditorProject()); selected = nil; position = 0; message = "" }
    func fitTimeline(width: Double) {
        zoom = min(180, max(2, (width - 140) / max(10, project.duration + 1)))
    }
    func saveProject(window: NSWindow?) {
        guard !locked, let window = window else { return }
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "Монтаж.vihvater.json"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url, let self = self else { return }
                let output = url.standardizedFileURL.resolvingSymlinksInPath()
                guard !self.project.clips.contains(where: { $0.url.standardizedFileURL.resolvingSymlinksInPath() == output }) else {
                    self.message = "Нельзя перезаписать исходный файл."; return
                }
                do {
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try encoder.encode(self.project).write(to: url, options: .atomic)
                    self.message = "Проект сохранён."
                } catch { self.message = error.localizedDescription }
            }
        }
    }
    func openProject(window: NSWindow?) {
        guard !locked, let window = window else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url, let self = self else { return }
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    guard ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 8_000_000 else { throw EditorEngine.fail("Файл проекта слишком большой.") }
                    let data = try Data(contentsOf: url)
                    let value = try JSONDecoder().decode(EditorProject.self, from: data)
                    guard value.validated(), value.clips.allSatisfy({ $0.url.isFileURL && FileManager.default.fileExists(atPath: $0.url.path) }) else {
                        throw EditorEngine.fail("Некорректный проект или отсутствуют исходные файлы.")
                    }
                    self.commit(value); self.selected = nil; self.message = "Проект открыт."
                } catch { self.message = error.localizedDescription }
            }
        }
    }

    private func rebuild() {
        revision += 1
        let generation = revision
        previewTask?.cancel()
        pause()
        position = min(position, project.duration)
        readyProject = nil
        guard project.hasVideo else {
            player.replaceCurrentItem(with: nil)
            preparing = false
            return
        }
        preparing = true
        let snapshot = project
        previewTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let render = try await EditorEngine.build(snapshot, preview: true)
                try Task.checkCancellation()
                guard let self = self, self.revision == generation else { return }
                self.player.replaceCurrentItem(with: render.playerItem())
                self.readyProject = snapshot
                self.preparing = false
                self.seek(self.position)
            } catch {
                guard !Task.isCancelled, let self = self, self.revision == generation else { return }
                self.preparing = false; self.player.replaceCurrentItem(with: nil); self.message = error.localizedDescription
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
    func seek(_ value: Double, precise: Bool = true) {
        position = max(0, min(value, project.duration))
        guard canPlay else { return }
        player.currentItem?.cancelPendingSeeks()
        let tolerance = precise ? CMTime.zero : EditorEngine.time(0.08)
        player.seek(to: EditorEngine.time(position), toleranceBefore: tolerance, toleranceAfter: tolerance)
    }
    func tick() {
        guard playing else { return }
        let t = CMTimeGetSeconds(player.currentTime())
        if t.isFinite { position = min(project.duration, max(0, t)) }
        if position >= project.duration - 0.03 { pause() }
    }

    func chooseExport(window: NSWindow?) {
        guard !locked, project.hasVideo, let window = window else { return }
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
        let sourceURLs = snapshot.clips.map { $0.url }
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
