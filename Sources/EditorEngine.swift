import AppKit
@preconcurrency import AVFoundation
import CoreMedia

enum EditorKind: String, Codable, Sendable {
    case video, audio
}

struct EditorClip: Identifiable, Equatable, Codable, Sendable {
    var id = UUID()
    let url: URL
    let duration: Double
    let kind: EditorKind
    var lane: Int = 0
    var offset: Double = 0
    var start: Double = 0
    var end: Double
    var volume: Double = 1
    var opacity: Double = 1
    var scale: Double = 1
    var x: Double = 0
    var y: Double = 0
    var length: Double { end - start }
    var finish: Double { offset + length }
    var name: String { url.lastPathComponent }
}

enum EditorSize: String, CaseIterable, Identifiable, Codable, Sendable {
    case source = "Исходное"
    case hd = "HD · 1280 × 720"
    case full = "Full HD · 1920 × 1080"
    case ultra = "4K · 3840 × 2160"
    case vertical = "9:16 · 1080 × 1920"
    case square = "1:1 · 1080 × 1080"
    var id: String { rawValue }
    func dimensions(_ source: CGSize) -> CGSize {
        switch self {
        case .source: return CGSize(width: max(2, floor(source.width / 2) * 2), height: max(2, floor(source.height / 2) * 2))
        case .hd: return CGSize(width: 1280, height: 720)
        case .full: return CGSize(width: 1920, height: 1080)
        case .ultra: return CGSize(width: 3840, height: 2160)
        case .vertical: return CGSize(width: 1080, height: 1920)
        case .square: return CGSize(width: 1080, height: 1080)
        }
    }
}

enum EditorPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case hevc = "HEVC / H.265"
    case h264 = "H.264 / AVC"
    var id: String { rawValue }
    var exportPreset: String {
        switch self {
        case .hevc: return AVAssetExportPresetHEVCHighestQuality
        case .h264: return AVAssetExportPresetHighestQuality
        }
    }
}

struct EditorProject: Equatable, Codable, Sendable {
    var clips: [EditorClip] = []
    var videoLanes = 2
    var audioLanes = 3
    var mutedVideo: Set<Int> = []
    var mutedAudio: Set<Int> = []
    var hiddenVideo: Set<Int> = []
    var size: EditorSize = .full
    var fps = 30
    var duration: Double { clips.map(\.finish).max() ?? 0 }
    var hasVideo: Bool { clips.contains { $0.kind == .video } }
    func lanes(_ kind: EditorKind) -> Int { kind == .video ? videoLanes : audioLanes }
    func muted(_ kind: EditorKind, _ lane: Int) -> Bool {
        (kind == .video ? mutedVideo : mutedAudio).contains(lane)
    }
    func isValid(_ clip: EditorClip) -> Bool {
        let numbers = [clip.duration, clip.offset, clip.start, clip.end, clip.volume, clip.opacity, clip.scale, clip.x, clip.y]
        return numbers.allSatisfy(\.isFinite) && clip.duration > 0 && clip.start >= 0 &&
            clip.end <= clip.duration + 0.00001 && clip.length >= 0.049 && clip.offset >= 0 &&
            clip.finish <= 86400 && (0..<lanes(clip.kind)).contains(clip.lane) &&
            (0...2).contains(clip.volume) && (0...1).contains(clip.opacity) && (0.1...4).contains(clip.scale) &&
            abs(clip.x) <= 1 && abs(clip.y) <= 1 &&
            !clips.contains { $0.id != clip.id && $0.kind == clip.kind && $0.lane == clip.lane &&
                $0.offset < clip.finish - 0.00001 && $0.finish > clip.offset + 0.00001 }
    }
    func validated() -> Bool {
        (1...24).contains(videoLanes) && (1...24).contains(audioLanes) &&
            [24, 25, 30, 60].contains(fps) && clips.count <= 2000 &&
            Set(clips.map(\.id)).count == clips.count && clips.allSatisfy { isValid($0) }
    }
}

struct EditorRender {
    let asset: AVMutableComposition
    let video: AVMutableVideoComposition
    let audio: AVMutableAudioMix
    func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = video
        item.audioMix = audio
        return item
    }
}

private struct EditorLayer {
    let clip: EditorClip
    let track: AVMutableCompositionTrack
    let transform: CGAffineTransform
    let from: CMTime
    let to: CMTime
}

enum EditorEngine {
    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60000) }
    static func fail(_ message: String) -> CaptureFailure { .message(message) }

    static func clip(_ url: URL, kind forced: EditorKind? = nil) async throws -> EditorClip {
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video).first
        let kind = forced ?? (video == nil ? .audio : .video)
        let track: AVAssetTrack?
        if kind == .video { track = video }
        else { track = try await asset.loadTracks(withMediaType: .audio).first }
        guard let track = track else { throw fail("Нет нужной дорожки: " + url.lastPathComponent) }
        let range = try await track.load(.timeRange)
        let duration = CMTimeGetSeconds(range.duration)
        guard duration.isFinite, duration >= 0.05, duration <= 86400 else { throw fail("Некорректная длительность файла.") }
        return EditorClip(url: url, duration: duration, kind: kind, end: duration, volume: kind == .audio ? 0.8 : 1)
    }

    // One video/audio composition track per lane, not per clip. Layer instructions
    // are rebuilt only at edit boundaries, with the highest video lane in front.
    static func build(_ project: EditorProject, preview: Bool = false) async throws -> EditorRender {
        guard project.validated(), project.hasVideo else { throw fail("Добавьте видео и проверьте расположение клипов.") }
        let composition = AVMutableComposition()
        let video = AVMutableVideoComposition()
        let mix = AVMutableAudioMix()
        var layers: [EditorLayer] = []
        var parameters: [AVAudioMixInputParameters] = []
        var canvas = CGSize.zero
        let ordered = project.clips.sorted { ($0.lane, $0.offset) < ($1.lane, $1.offset) }
        var assets: [URL: AVURLAsset] = [:]
        func asset(_ url: URL) -> AVURLAsset {
            if let cached = assets[url] { return cached }
            let value = AVURLAsset(url: url); assets[url] = value; return value
        }
        guard let first = ordered.first(where: { $0.kind == .video }),
              let firstTrack = try await asset(first.url).loadTracks(withMediaType: .video).first else {
            throw fail("Исходное видео недоступно.")
        }
        let firstSize = try await firstTrack.load(.naturalSize)
        let firstTransform = try await firstTrack.load(.preferredTransform)
        let firstBounds = CGRect(origin: .zero, size: firstSize).applying(firstTransform).standardized
        canvas = project.size.dimensions(firstBounds.size)
        guard canvas.width.isFinite, canvas.height.isFinite, canvas.width > 0, canvas.height > 0 else {
            throw fail("Некорректное разрешение.")
        }
        if preview {
            let factor = min(1, 1280 / max(canvas.width, canvas.height))
            canvas = CGSize(width: max(2, floor(canvas.width * factor / 2) * 2), height: max(2, floor(canvas.height * factor / 2) * 2))
        }
        for kind in [EditorKind.video, .audio] {
            for lane in 0..<project.lanes(kind) {
                let clips = ordered.filter { $0.kind == kind && $0.lane == lane }
                if clips.isEmpty { continue }
                try Task.checkCancellation()
                let videoTrack = kind == .video ? composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
                guard let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw fail("Не удалось создать аудиодорожку.")
                }
                let gain = AVMutableAudioMixInputParameters(track: audioTrack)
                // AVAudioMix volume is restricted to 0...1. Sum a second
                // synchronized audio track only when a clip needs extra gain.
                let boostTrack = clips.contains { $0.volume > 1 } && !project.muted(kind, lane)
                    ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
                let boostGain = boostTrack.map { AVMutableAudioMixInputParameters(track: $0) }
                if clips.contains(where: { $0.volume > 1 }) && !project.muted(kind, lane) && boostTrack == nil {
                    throw fail("Не удалось создать дорожку усиления.")
                }
                for clip in clips {
                    try Task.checkCancellation()
                    let source = asset(clip.url)
                    let at = time(clip.offset)
                    var sourceStart = CMTime.zero
                    var sourceEnd = time(clip.duration)
                    if kind == .video {
                        guard let destination = videoTrack,
                              let track = try await source.loadTracks(withMediaType: .video).first else {
                            throw fail("Видео недоступно: " + clip.name)
                        }
                        let range = try await track.load(.timeRange)
                        sourceStart = range.start; sourceEnd = CMTimeRangeGetEnd(range)
                        let trim = CMTimeRange(start: CMTimeAdd(sourceStart, time(clip.start)), end: CMTimeMinimum(sourceEnd, CMTimeAdd(sourceStart, time(clip.end))))
                        guard CMTimeCompare(trim.duration, .zero) > 0 else { throw fail("Пустой клип: " + clip.name) }
                        try destination.insertTimeRange(trim, of: track, at: at)
                        let natural = try await track.load(.naturalSize)
                        let orientation = try await track.load(.preferredTransform)
                        let bounds = CGRect(origin: .zero, size: natural).applying(orientation).standardized
                        guard bounds.width > 0, bounds.height > 0 else { throw fail("Некорректный размер клипа.") }
                        let scale = min(canvas.width / bounds.width, canvas.height / bounds.height) * CGFloat(clip.scale)
                        let transform = orientation
                            .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
                            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                            .concatenating(CGAffineTransform(translationX: (canvas.width - bounds.width * scale) / 2 + canvas.width * CGFloat(clip.x),
                                                            y: (canvas.height - bounds.height * scale) / 2 + canvas.height * CGFloat(clip.y)))
                        layers.append(EditorLayer(clip: clip, track: destination, transform: transform, from: at, to: CMTimeAdd(at, trim.duration)))
                    }
                    if let track = try await source.loadTracks(withMediaType: .audio).first {
                        let range = try await track.load(.timeRange)
                        if kind == .audio { sourceStart = range.start; sourceEnd = CMTimeRangeGetEnd(range) }
                        let requested = CMTimeRange(start: CMTimeAdd(sourceStart, time(clip.start)),
                                                    end: CMTimeMinimum(sourceEnd, CMTimeAdd(sourceStart, time(clip.end))))
                        let intersection = requested.intersection(range)
                        if intersection.isValid && CMTimeCompare(intersection.duration, .zero) > 0 {
                            let position = CMTimeAdd(at, CMTimeSubtract(intersection.start, requested.start))
                            try audioTrack.insertTimeRange(intersection, of: track, at: position)
                            gain.setVolume(project.muted(kind, lane) ? 0 : Float(min(1, clip.volume)), at: position)
                            if clip.volume > 1, let boostTrack = boostTrack, let boostGain = boostGain {
                                try boostTrack.insertTimeRange(intersection, of: track, at: position)
                                boostGain.setVolume(Float(clip.volume - 1), at: position)
                            }
                        }
                    } else if kind == .audio { throw fail("Аудио недоступно: " + clip.name) }
                }
                if audioTrack.segments.isEmpty { composition.removeTrack(audioTrack) }
                else { parameters.append(gain) }
                if let boostTrack = boostTrack, let boostGain = boostGain {
                    if boostTrack.segments.isEmpty { composition.removeTrack(boostTrack) }
                    else { parameters.append(boostGain) }
                }
            }
        }
        guard let fallback = layers.first else { throw fail("Нет видеодорожки.") }
        let total = time(project.duration)
        if CMTimeCompare(total, composition.duration) > 0 {
            composition.insertEmptyTimeRange(CMTimeRange(start: composition.duration, end: total))
        }
        let edges = Array(Set(([CMTime.zero, total] + layers.flatMap { [$0.from, $0.to] }).map { CMTimeConvertScale($0, timescale: 60000, method: .default).value })).sorted()
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        for (start, end) in zip(edges, edges.dropFirst()) where end > start {
            let from = CMTime(value: start, timescale: 60000)
            let to = CMTime(value: end, timescale: 60000)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: from, end: to)
            instruction.backgroundColor = NSColor.black.cgColor
            let active = layers.filter { CMTimeCompare($0.from, from) <= 0 && CMTimeCompare($0.to, from) > 0 && !project.hiddenVideo.contains($0.clip.lane) }
                .sorted { $0.clip.lane > $1.clip.lane }
            if active.isEmpty {
                let blank = AVMutableVideoCompositionLayerInstruction(assetTrack: fallback.track)
                blank.setOpacity(0, at: from)
                instruction.layerInstructions = [blank]
            } else {
                instruction.layerInstructions = active.map { layer in
                    let item = AVMutableVideoCompositionLayerInstruction(assetTrack: layer.track)
                    item.setTransform(layer.transform, at: from)
                    item.setOpacity(Float(layer.clip.opacity), at: from)
                    return item
                }
            }
            instructions.append(instruction)
        }
        video.renderSize = canvas
        video.frameDuration = CMTime(value: 1, timescale: Int32(project.fps))
        video.instructions = instructions
        mix.inputParameters = parameters
        return EditorRender(asset: composition, video: video, audio: mix)
    }
}
