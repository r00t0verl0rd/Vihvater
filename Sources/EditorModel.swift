import AppKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers
import Combine

struct EditorPendingImport: Identifiable {
    let id = UUID()
    let url: URL
    let kind: EditorKind
    let lane: Int
    let offset: Double
}

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var project = EditorProject()
    @Published var selected: UUID?
    @Published var codec: VideoCodec = VideoCodec(rawValue:UserDefaults.standard.integer(forKey:"videoCodec")) ?? .hevc {
        didSet { if codec.requiresMOV { mov = true } }
    }
    @Published var mov = UserDefaults.standard.integer(forKey:"videoContainer") == VideoContainer.mov.rawValue
    @Published var compression: VideoCompression = VideoCompression(rawValue:UserDefaults.standard.integer(forKey:"compressionMode")) ?? .fast
    @Published var bitrateIndex = UserDefaults.standard.object(forKey:"bitrate") == nil ? 1 : min(4,max(0,UserDefaults.standard.integer(forKey:"bitrate")))
    @Published var showReset = false
    @Published var showLaneRemoval = false
    private(set) var pendingLaneRemoval: (kind:EditorKind,lane:Int)?
    @Published var snap = true
    @Published var showGuides = true
    @Published private(set) var sourceSizes: [UUID: CGSize] = [:]
    @Published var zoom: Double = 60
    @Published private(set) var fitRevision = 0
    @Published private(set) var waveforms: [URL: EditorWaveform] = [:]
    @Published private(set) var loading = false
    @Published private(set) var pending: [EditorPendingImport] = []
    @Published private(set) var preparing = false
    @Published private(set) var exporting = false
    @Published private(set) var position: Double = 0
    @Published private(set) var playing = false
    @Published private(set) var message = ""
    @Published private(set) var undoCount = 0
    @Published private(set) var redoCount = 0
    let player = AVPlayer()
    let clock = Timer.publish(every: 1.0/30, on: .main, in: .common).autoconnect()
    private var lastScrub = -Double.infinity
    private var previewTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var readyRevision: Int?
    private var usingFallbackAudio = false
    private var playbackStarting = false
    private var playbackToken = 0
    private var audioRouting: EditorAudioRouting?
    private var gainStart: EditorProject?
    private var itemObservation: NSKeyValueObservation?
    private var revision = 0
    private var undoStack: [EditorProject] = []
    private var redoStack: [EditorProject] = []

    init(project: EditorProject = EditorProject()) {
        self.project = project; if codec.requiresMOV { mov = true }
        player.automaticallyWaitsToMinimizeStalling = false
        if project.hasVideo { rebuild() }
    }

    var clip: EditorClip? { project.clips.first { $0.id == selected } }
    func sourceSize(_ clip: EditorClip) -> CGSize? { sourceSizes[clip.id] ?? clip.sourceSize }
    var canvasSize: CGSize {
        let source = project.firstVideo.flatMap { sourceSize($0) } ?? CGSize(width:1920,height:1080)
        return project.size.dimensions(source)
    }
    var canvasLabel: String {
        if project.size == .source && project.firstVideo.flatMap({sourceSize($0)}) == nil { return "Исходное · ожидается видео" }
        return Self.sizeLabel(canvasSize)
    }
    static func sizeLabel(_ size: CGSize) -> String { "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))" }
    var locked: Bool { loading || exporting }
    var canPlay: Bool { !locked && !preparing && readyRevision == revision && project.hasVideo && player.currentItem?.status == .readyToPlay }
    var canTogglePlayback: Bool { !locked && project.hasVideo }
    func select(_ id: UUID?) { if selected != id { gainEditing(false); selected = id } }

    private func remember(_ value: EditorProject) {
        undoStack.append(value)
        if undoStack.count > 80 { undoStack.removeFirst() }
        redoStack.removeAll()
        undoCount = undoStack.count; redoCount = 0
    }
    func cacheWaveform(_ waveform: EditorWaveform,for url:URL) { if waveforms[url] == nil { waveforms[url] = waveform } }
    func estimatedPeak(_ clip:EditorClip) -> Double? { waveforms[clip.url].map { Double($0.peak(from:clip.start,to:clip.end))*clip.volume } }
    func gainEditing(_ active:Bool) {
        if locked { gainStart = nil; return }
        if active { if gainStart == nil { gainStart = project } }
        else { if let before = gainStart,before != project { remember(before) }; gainStart = nil }
    }
    func setGainDB(_ db:Double) {
        guard !locked,db.isFinite,let id = selected,let index = project.clips.firstIndex(where:{$0.id == id}) else { return }
        let value = EditorGain.linear(db)
        guard value != project.clips[index].volume else { return }
        if gainStart == nil { remember(project) }
        project.clips[index].volume = value
        applyLiveMix()
    }
    private func applyLiveMix() {
        guard let route = audioRouting,readyRevision == revision else { return }
        if usingFallbackAudio { player.currentItem?.audioMix = route.fallbackMix(project) }
        else { route.update(project) }
    }
    private func recoverPreviewAudio() {
        guard !usingFallbackAudio,let route = audioRouting,let item = player.currentItem else { return }
        usingFallbackAudio = true
        item.audioMix = route.fallbackMix(project)
        message = "Предпросмотр: PCM недоступен. Звук воспроизводится без усиления выше 0 дБ; экспорт не изменён."
    }
    private func refreshAfterChange(_ old:EditorProject) {
        var normalized = old
        normalized.mutedAudio = project.mutedAudio; normalized.mutedVideo = project.mutedVideo
        if normalized.clips.count == project.clips.count {
            for i in normalized.clips.indices { normalized.clips[i].volume = project.clips[i].volume }
            if normalized == project { applyLiveMix(); return }
        }
        rebuild()
    }
    private func commit(_ value: EditorProject) {
        guard !locked, value != project, value.validated() else { return }
        gainEditing(false)
        let old = project
        remember(old)
        project = value
        refreshSelection()
        refreshAfterChange(old)
    }
    private func refreshSelection() {
        if let selected = selected, !project.clips.contains(where: { $0.id == selected }) { self.selected = nil }
    }
    func undo() {
        gainEditing(false)
        guard !locked, let previous = undoStack.popLast() else { return }
        let old = project
        redoStack.append(old); project = previous
        undoCount = undoStack.count; redoCount = redoStack.count
        refreshSelection(); refreshAfterChange(old)
    }
    func redo() {
        gainEditing(false)
        guard !locked, let next = redoStack.popLast() else { return }
        let old = project
        undoStack.append(old); project = next
        undoCount = undoStack.count; redoCount = redoStack.count
        refreshSelection(); refreshAfterChange(old)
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
        let files = Array(urls.filter(\.isFileURL).prefix(max(0, 2000-project.clips.count)))
        guard !files.isEmpty else { return }
        let before = project
        var placeholders: [EditorPendingImport] = []
        for url in files {
            let inferredKind: EditorKind = kind ?? (UTType(filenameExtension:url.pathExtension)?.conforms(to:.audio) == true ? .audio : .video)
            let targetLane = max(0,min(lane ?? 0,project.lanes(inferredKind)-1))
            let initial = min(86400,max(0,at ?? (project.clips.filter { $0.kind == inferredKind && $0.lane == targetLane }.map(\.finish).max() ?? 0)))
            let count = placeholders.filter { $0.kind == inferredKind && $0.lane == targetLane }.count
            placeholders.append(EditorPendingImport(url:url,kind:inferredKind,lane:targetLane,offset:min(86400,initial+Double(count)*2)))
        }
        pending = placeholders
        loading = true; message = ""; pause()
        Task {
            var errors: [String] = []
            for (index, url) in files.enumerated() {
                do {
                    var clip = try await EditorEngine.clip(url, kind: kind)
                    let target = max(0, min(lane ?? 0, project.lanes(clip.kind) - 1))
                    clip.lane = target
                    clip.offset = project.availableOffset(for: clip, requested: at ?? (project.clips.filter { $0.kind == clip.kind && $0.lane == target }.map(\.finish).max() ?? 0))
                    guard project.isValid(clip), project.clips.count < 2000 else { throw EditorEngine.fail("Не удалось разместить клип.") }
                    var next = project
                    if clip.kind == .video, let sound = try await EditorEngine.detachedAudio(for:clip) {
                        if next.clips.count < 1999, let separated = Self.placeAudio(sound,in:&next,preferred:clip.lane) {
                            clip.audioDetached = true; next.clips.append(separated)
                        }
                    }
                    next.clips.append(clip)
                    project = next
                    selected = clip.id
                } catch { errors.append(url.lastPathComponent + ": " + error.localizedDescription) }
                if !pending.isEmpty { pending.removeFirst() }
                message = index + 1 < files.count ? "Импорт: \(index+1) / \(files.count)" : errors.joined(separator: "\n")
            }
            pending = []; loading = false
            if before != project { remember(before); rebuild() }
        }
    }
    // Preserve sync on import. Overlapping audio belongs on another lane,
    // never at a different timestamp. Keep embedded audio when all lanes are full.
    private static func placeAudio(_ sound: EditorClip,in project: inout EditorProject,preferred: Int) -> EditorClip? {
        var result = sound
        let first = min(max(0,preferred),project.audioLanes-1)
        let lanes = [first] + Array(0..<project.audioLanes).filter { $0 != first }
        for lane in lanes {
            result.lane = lane
            if !project.muted(.audio,lane) && project.isValid(result) { return result }
        }
        if project.audioLanes < 24 {
            result.lane = project.audioLanes; project.audioLanes += 1
            if project.isValid(result) { return result }
            project.audioLanes -= 1
        }
        return nil
    }
    func detachSelectedAudio() {
        guard !locked, let original = clip, original.kind == .video, original.audioDetached != true else { return }
        loading = true; pause()
        Task {
            defer { loading = false }
            do {
                guard let audio = try await EditorEngine.detachedAudio(for:original) else { throw EditorEngine.fail("В клипе нет звука.") }
                var next = project
                guard next.clips.count < 2000, let index = next.clips.firstIndex(where: { $0.id == original.id }),
                      let separated = Self.placeAudio(audio,in:&next,preferred:original.lane) else { throw EditorEngine.fail("Нет свободной аудиодорожки.") }
                next.clips[index].audioDetached = true
                next.clips.append(separated)
                loading = false; commit(next); selected = separated.id; message = ""
            } catch { message = error.localizedDescription }
        }
    }
    func update(_ clip: EditorClip) {
        guard !locked, let index = project.clips.firstIndex(where: { $0.id == clip.id }) else { return }
        guard project.isValid(clip) else { message = "Клип пересекается с другим клипом или выходит за границы."; return }
        message = ""
        var next = project; next.clips[index] = clip; commit(next)
    }
    func changeSelected(_ action: (inout EditorClip) -> Void) {
        guard var clip = clip else { return }
        action(&clip); update(clip)
    }
    func setSize(_ size: EditorSize) { var next = project; next.size = size; commit(next) }
    func setFPS(_ fps: Int) { var next = project; next.fps = fps; commit(next) }
    func addLane(_ kind: EditorKind) {
        guard !locked,project.lanes(kind)<24 else { return }
        var next = project
        if kind == .video { next.videoLanes += 1 } else { next.audioLanes += 1 }
        commit(next)
    }
    func requestRemoveLane(_ kind:EditorKind,_ lane:Int) {
        guard !locked,project.lanes(kind)>1,(0..<project.lanes(kind)).contains(lane) else { return }
        if project.clips.contains(where:{$0.kind == kind && $0.lane == lane}) {
            pendingLaneRemoval = (kind,lane)
            showLaneRemoval = true
        } else { removeLane(kind,lane) }
    }
    var laneRemovalText:String {
        guard let pending = pendingLaneRemoval else { return "" }
        let count = project.clips.filter { $0.kind == pending.kind && $0.lane == pending.lane }.count
        let name = pending.kind == .video ? "Видео" : "Аудио"
        return "\(name) \(pending.lane+1) · клипов: \(count). Исходные файлы останутся. Действие можно отменить."
    }
    func confirmLaneRemoval() {
        guard let pending = pendingLaneRemoval else { return }
        pendingLaneRemoval = nil; showLaneRemoval = false
        removeLane(pending.kind,pending.lane)
    }
    func cancelLaneRemoval() { pendingLaneRemoval = nil; showLaneRemoval = false }
    func removeLane(_ kind:EditorKind,_ lane:Int) {
        guard !locked else { return }
        var next = project
        guard next.removeLane(kind,lane) else { return }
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
        let underCursor = clip.flatMap { $0.offset < position && $0.finish > position ? $0 : nil }
        guard var left = underCursor ?? project.clips.filter({ $0.kind == .video && $0.offset < position && $0.finish > position }).max(by: { $0.lane < $1.lane }),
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
    func clear() { guard !locked else { return }; commit(EditorProject()); selected = nil; position = 0; message = "" }
    func fitTimeline(width: Double) {
        zoom = min(360,max(0.005,(width-156)/max(1,project.duration*1.03)))
        fitRevision += 1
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
        readyRevision = nil
        audioRouting = nil
        usingFallbackAudio = false
        itemObservation?.invalidate(); itemObservation = nil
        guard project.hasVideo else {
            sourceSizes = [:]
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
                if self.sourceSizes != render.sourceSizes { self.sourceSizes = render.sourceSizes }
                let item = render.playerItem()
                self.audioRouting = render.routing
                render.routing.update(self.project)
                self.player.replaceCurrentItem(with:item)
                self.itemObservation = item.observe(\.status,options:[.initial,.new]) { [weak self] _,_ in
                    DispatchQueue.main.async {
                        guard let self = self,self.revision == generation,let current = self.player.currentItem else { return }
                        switch current.status {
                        case .readyToPlay:
                            self.readyRevision = generation
                            self.preparing = false
                            self.applyLiveMix()
                            if self.playing { self.beginPlayback() }
                            else { self.seek(self.position) }
                        case .failed:
                            self.readyRevision = nil; self.preparing = false; self.pause()
                            self.message = current.error?.localizedDescription ?? "Не удалось подготовить видео."
                        default: break
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, let self = self, self.revision == generation else { return }
                self.preparing = false; self.pause(); self.player.replaceCurrentItem(with: nil); self.message = error.localizedDescription
            }
        }
    }
    func pause() {
        playbackToken += 1; playbackStarting = false
        player.pause()
        if playing { playing = false }
    }
    func togglePlayback() {
        guard canTogglePlayback else { return }
        if playing { pause(); return }
        if !canPlay {
            if !preparing { rebuild() }
            // Queue Play while AVFoundation is preparing; another click cancels.
            playing = true
            return
        }
        playing = true; beginPlayback()
    }
    private func beginPlayback() {
        guard playing,canPlay,let item = player.currentItem else { return }
        if audioRouting?.failed == true { recoverPreviewAudio() }
        if position >= project.duration-0.015 { position = 0 }
        playbackToken += 1
        let token = playbackToken
        playbackStarting = true
        player.pause()
        item.cancelPendingSeeks()
        let target = min(position,max(0,project.duration-1.0/Double(project.fps)))
        player.seek(to:EditorEngine.time(target),toleranceBefore:.zero,toleranceAfter:.zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self,self.playbackToken == token,self.playing else { return }
                self.playbackStarting = false
                guard finished,self.canPlay else {
                    self.pause()
                    self.message = "Не удалось перейти к кадру. Нажмите Play ещё раз."
                    return
                }
                self.player.playImmediately(atRate:1)
            }
        }
    }
    func seek(_ value: Double, precise: Bool = true) {
        guard value.isFinite else { return }
        let target = max(0, min(value, project.duration))
        if position != target { position = target }
        guard canPlay else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Every mouse event updates the UI, but decode requests are limited.
        guard precise || now - lastScrub >= 1.0/30 else { return }
        lastScrub = now
        let tolerance = precise ? CMTime.zero : EditorEngine.time(0.04)
        let actual = min(target, max(0, project.duration - 1.0/Double(project.fps)))
        player.seek(to: EditorEngine.time(actual), toleranceBefore: tolerance, toleranceAfter: tolerance)
    }
    func tick() {
        guard playing,!preparing,!playbackStarting else { return }
        if audioRouting?.failed == true && !usingFallbackAudio {
            recoverPreviewAudio()
            player.playImmediately(atRate:1)
        }
        let t = CMTimeGetSeconds(player.currentTime())
        if t.isFinite {
            let next = min(project.duration, max(0, t))
            if next != position { position = next }
        }
        if let item = player.currentItem, item.status == .failed {
            message = item.error?.localizedDescription ?? "Не удалось воспроизвести видео."; pause()
        } else if position >= project.duration - 0.015 || (player.rate == 0 && player.timeControlStatus == .paused && position > 0 && position >= project.duration - 1.0/Double(project.fps)) {
            position = project.duration; pause()
        }
    }

    func chooseExport(window: NSWindow?) {
        guard !locked, project.hasVideo, let window = window else { return }
        let panel = NSSavePanel()
        let useMOV = mov || codec.requiresMOV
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
        let format: VideoContainer = mov ? .mov : .mp4
        let codec = self.codec
        let compression = self.compression
        let bitrate = VideoBitrate.values[min(4,max(0,bitrateIndex))]
        let staging = url.deletingLastPathComponent().appendingPathComponent(".vihvater-" + UUID().uuidString + (mov ? ".mov" : ".mp4"))
        let existed = FileManager.default.fileExists(atPath: url.path)
        pause()
        exporting = true; message = "Подготовка экспорта…"
        exportTask = Task {
            defer {
                try? FileManager.default.removeItem(at: staging)
                exporting = false; exportTask = nil
            }
            do {
                message = "Кодирование…"
                try await EditorExporter.write(snapshot,to:staging,container:format,codec:codec,compression:compression,bitrate:bitrate)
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
        // The reader/writer loop checks cancellation between samples.
    }
}
