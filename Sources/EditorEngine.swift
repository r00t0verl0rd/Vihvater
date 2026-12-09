import AppKit
@preconcurrency import AVFoundation
import CoreMedia

struct EditorClip: Identifiable, Equatable, Sendable {
    let id = UUID()
    let url: URL
    let duration: Double
    var start: Double = 0
    var end: Double
    var length: Double { end - start }
    var name: String { url.lastPathComponent }
}

struct EditorAudio: Equatable, Sendable {
    let url: URL
    let duration: Double
    var offset: Double = 0
}

struct EditorProject: Equatable, Sendable {
    var clips: [EditorClip] = []
    var audio: EditorAudio?
    var originalVolume: Double = 1
    var musicVolume: Double = 0.65
    var duration: Double { clips.reduce(0) { $0 + $1.length } }
}

enum EditorPreset: String, CaseIterable, Identifiable, Hashable {
    case hevc = "HEVC · 1080p"
    case h264 = "H.264 · 1080p"
    case small = "H.264 · 720p"
    var id: String { rawValue }
    var exportPreset: String {
        switch self {
        case .hevc: return AVAssetExportPresetHEVC1920x1080
        case .h264: return AVAssetExportPreset1920x1080
        case .small: return AVAssetExportPreset1280x720
        }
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

enum EditorEngine {
    static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 60000)
    }
    static func fail(_ message: String) -> CaptureFailure { .message(message) }

    static func clip(_ url: URL) async throws -> EditorClip {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw fail("В файле нет видеодорожки: " + url.lastPathComponent)
        }
        let range = try await track.load(.timeRange)
        let duration = CMTimeGetSeconds(range.duration)
        guard duration.isFinite, duration >= 0.05 else { throw fail("Некорректная длительность видео.") }
        return EditorClip(url: url, duration: duration, end: duration)
    }

    static func audio(_ url: URL) async throws -> EditorAudio {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw fail("В файле нет аудиодорожки.")
        }
        let duration = CMTimeGetSeconds(try await track.load(.timeRange).duration)
        guard duration.isFinite, duration > 0 else { throw fail("Некорректная длительность аудио.") }
        return EditorAudio(url: url, duration: duration)
    }

    // Only metadata and edit ranges are loaded. AVFoundation decodes on demand.
    static func build(_ project: EditorProject) async throws -> EditorRender {
        guard !project.clips.isEmpty else { throw fail("Добавьте видео.") }
        let composition = AVMutableComposition()
        let video = AVMutableVideoComposition()
        let mix = AVMutableAudioMix()
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        var parameters: [AVAudioMixInputParameters] = []
        var cursor = CMTime.zero
        var canvas = CGSize.zero
        var frameRate: Int32 = 30

        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let original = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw fail("Не удалось создать дорожки.")
        }
        for clip in project.clips {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: clip.url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else { throw fail("Видео недоступно: " + clip.name) }
            let sourceRange = try await source.load(.timeRange)
            let natural = try await source.load(.naturalSize)
            let orientation = try await source.load(.preferredTransform)
            let bounds = CGRect(origin: .zero, size: natural).applying(orientation).standardized
            guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
                throw fail("Некорректный размер видео.")
            }
            if canvas == .zero {
                let scale = min(1, min(1920 / bounds.width, 1080 / bounds.height))
                canvas = CGSize(width: max(2, floor(bounds.width * scale / 2) * 2),
                                height: max(2, floor(bounds.height * scale / 2) * 2))
                let fps = try await source.load(.nominalFrameRate)
                if fps.isFinite && fps >= 50 { frameRate = 60 }
                else if fps.isFinite && fps >= 23 && fps < 30 { frameRate = fps >= 25 ? 25 : 24 }
            }
            let start = CMTimeAdd(sourceRange.start, time(clip.start))
            let end = CMTimeMinimum(CMTimeRangeGetEnd(sourceRange), CMTimeAdd(sourceRange.start, time(clip.end)))
            let range = CMTimeRange(start: start, end: end)
            guard CMTimeGetSeconds(range.duration) > 0 else { throw fail("Пустой клип.") }
            try videoTrack.insertTimeRange(range, of: source, at: cursor)
            let scale = min(canvas.width / bounds.width, canvas.height / bounds.height)
            let transform = orientation
                .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: (canvas.width - bounds.width * scale) / 2,
                                                y: (canvas.height - bounds.height * scale) / 2))
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: range.duration)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            layer.setTransform(transform, at: cursor)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)

            if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first {
                let audioRange = CMTimeRangeGetIntersection(range, try await sourceAudio.load(.timeRange))
                if audioRange.isValid && CMTimeCompare(audioRange.duration, .zero) > 0 {
                    let position = CMTimeAdd(cursor, CMTimeSubtract(audioRange.start, range.start))
                    try original.insertTimeRange(audioRange, of: sourceAudio, at: position)
                }
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }
        if !original.segments.isEmpty {
            let gain = AVMutableAudioMixInputParameters(track: original)
            gain.setVolume(Float(project.originalVolume), at: .zero)
            parameters.append(gain)
        } else {
            composition.removeTrack(original)
        }
        if let music = project.audio, music.offset < CMTimeGetSeconds(cursor) {
            let asset = AVURLAsset(url: music.url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw fail("Аудиодорожка недоступна.")
            }
            let range = try await source.load(.timeRange)
            let position = time(music.offset)
            let length = CMTimeMinimum(range.duration, CMTimeSubtract(cursor, position))
            if CMTimeCompare(length, .zero) > 0 {
                try track.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: source, at: position)
                let gain = AVMutableAudioMixInputParameters(track: track)
                gain.setVolume(Float(project.musicVolume), at: .zero)
                parameters.append(gain)
            }
        }
        video.renderSize = canvas
        video.frameDuration = CMTime(value: 1, timescale: frameRate)
        video.instructions = instructions
        mix.inputParameters = parameters
        return EditorRender(asset: composition, video: video, audio: mix)
    }
}
