import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import MediaToolbox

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
    // Optional metadata keeps older JSON projects readable.
    var audioDetached: Bool?
    var sourceWidth: Int?
    var sourceHeight: Int?
    var sourceSize: CGSize? {
        guard let width = sourceWidth, let height = sourceHeight,
              (1...65536).contains(width), (1...65536).contains(height) else { return nil }
        return CGSize(width:width,height:height)
    }
    func frame(in canvas: CGSize, source: CGSize) -> CGRect {
        let factor = min(canvas.width/source.width,canvas.height/source.height)*CGFloat(scale)
        let size = CGSize(width:source.width*factor,height:source.height*factor)
        return CGRect(x:(canvas.width-size.width)/2+canvas.width*CGFloat(x),
                      y:(canvas.height-size.height)/2+canvas.height*CGFloat(y),width:size.width,height:size.height)
    }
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
    var videoLanes = 1
    var audioLanes = 1
    var mutedVideo: Set<Int> = []
    var mutedAudio: Set<Int> = []
    var hiddenVideo: Set<Int> = []
    var size: EditorSize = .full
    var fps = 30
    var duration: Double { clips.map(\.finish).max() ?? 0 }
    var hasVideo: Bool { clips.contains { $0.kind == .video } }
    var firstVideo: EditorClip? { clips.filter { $0.kind == .video }.min { ($0.lane,$0.offset) < ($1.lane,$1.offset) } }
    func lanes(_ kind: EditorKind) -> Int { kind == .video ? videoLanes : audioLanes }
    mutating func removeLane(_ kind:EditorKind,_ lane:Int) -> Bool {
        guard lanes(kind)>1,(0..<lanes(kind)).contains(lane) else { return false }
        clips.removeAll { $0.kind == kind && $0.lane == lane }
        for index in clips.indices where clips[index].kind == kind && clips[index].lane > lane {
            clips[index].lane -= 1
        }
        func shifted(_ values:Set<Int>) -> Set<Int> {
            Set(values.filter { $0 != lane }.map { $0 > lane ? $0-1 : $0 })
        }
        if kind == .video {
            videoLanes -= 1
            mutedVideo = shifted(mutedVideo); hiddenVideo = shifted(hiddenVideo)
        } else {
            audioLanes -= 1; mutedAudio = shifted(mutedAudio)
        }
        return true
    }
    func muted(_ kind: EditorKind, _ lane: Int) -> Bool {
        (kind == .video ? mutedVideo : mutedAudio).contains(lane)
    }
    func isValid(_ clip: EditorClip) -> Bool {
        let numbers = [clip.duration, clip.offset, clip.start, clip.end, clip.volume, clip.opacity, clip.scale, clip.x, clip.y]
        return numbers.allSatisfy(\.isFinite) && clip.duration > 0 && clip.start >= 0 &&
            clip.end <= clip.duration + 0.00001 && clip.length >= 0.049 && clip.offset >= 0 &&
            clip.finish <= 86400 && (0..<lanes(clip.kind)).contains(clip.lane) &&
            (0...EditorGain.maximumLinear).contains(clip.volume) && (0...1).contains(clip.opacity) && (0.1...4).contains(clip.scale) &&
            abs(clip.x) <= 1 && abs(clip.y) <= 1 &&
            !clips.contains { $0.id != clip.id && $0.kind == clip.kind && $0.lane == clip.lane &&
                $0.offset < clip.finish - 0.00001 && $0.finish > clip.offset + 0.00001 }
    }
    // Find the first gap at or after the requested position on this lane.
    func availableOffset(for clip: EditorClip, requested: Double) -> Double {
        var offset = requested.isFinite ? max(0, requested) : 0
        let occupied = clips.filter { $0.id != clip.id && $0.kind == clip.kind && $0.lane == clip.lane }.sorted { $0.offset < $1.offset }
        for item in occupied {
            if offset + clip.length <= item.offset + 0.00001 { break }
            if offset < item.finish - 0.00001 { offset = item.finish }
        }
        return offset
    }
    // Resolve a move to the closest free slot instead of silently rejecting
    // drops that overlap another clip. Other lanes remain independent.
    func nearestOffset(for clip: EditorClip, requested: Double) -> Double {
        let target = min(max(0,requested.isFinite ? requested : 0),max(0,86400-clip.length))
        let occupied = clips.filter { $0.id != clip.id && $0.kind == clip.kind && $0.lane == clip.lane }.sorted { $0.offset < $1.offset }
        var best: Double?
        var distance = Double.infinity
        var lower = 0.0
        for index in 0...occupied.count {
            let upper = index < occupied.count ? occupied[index].offset : 86400.0
            let limit = upper-clip.length
            if limit >= lower-0.00001 {
                let candidate = max(lower,min(target,limit))
                let delta = abs(candidate-target)
                if delta < distance { best = candidate; distance = delta }
            }
            if index < occupied.count { lower = max(lower,occupied[index].finish) }
        }
        return best ?? target
    }
    // Clamp trim against its immediate neighbours, preserving source alignment.
    func boundedTrim(_ clip: EditorClip, leading: Bool, target: Double) -> EditorClip {
        var result = clip
        let other = clips.filter { $0.id != clip.id && $0.kind == clip.kind && $0.lane == clip.lane }
        let previous = other.filter { $0.finish <= clip.offset + 0.00001 }.map(\.finish).max() ?? 0
        let following = other.filter { $0.offset >= clip.finish - 0.00001 }.map(\.offset).min() ?? 86400
        let minimum = min(0.05, clip.duration)
        if leading {
            let lower = max(previous, clip.offset - clip.start)
            let applied = min(clip.length - minimum, max(lower - clip.offset, target - clip.offset))
            result.offset = max(0, clip.offset + applied); result.start = max(0, clip.start + applied)
        } else {
            result.end = min(clip.duration, min(clip.end + following - clip.finish, max(clip.start + minimum, clip.end + target - clip.finish)))
        }
        return result
    }
    func validated() -> Bool {
        (1...24).contains(videoLanes) && (1...24).contains(audioLanes) &&
            [24, 25, 30, 60].contains(fps) && clips.count <= 2000 &&
            Set(clips.map(\.id)).count == clips.count && clips.allSatisfy { isValid($0) }
    }
}

struct EditorAudioSegment {
    let id: UUID
    let range: CMTimeRange
}
struct EditorAudioRoute {
    let track: CMPersistentTrackID
    let segments: [EditorAudioSegment]
}
struct EditorAudioRouting {
    struct Route {
        let tap: MTAudioProcessingTap
        let track: CMPersistentTrackID
        let segments: [EditorAudioSegment]
    }
    let routes: [Route]
    let mix: AVMutableAudioMix
    init(routes source:[EditorAudioRoute],project:EditorProject) throws {
        let clips = Dictionary(uniqueKeysWithValues:project.clips.map { ($0.id,$0) })
        var routes:[Route] = []
        var inputs:[AVAudioMixInputParameters] = []
        for route in source {
            let segments = route.segments.sorted { CMTimeCompare($0.range.start,$1.range.start) < 0 }
            let starts = segments.map { CMTimeGetSeconds($0.range.start) }
            let ends = segments.map { CMTimeGetSeconds(CMTimeRangeGetEnd($0.range)) }
            let gains = segments.map { segment -> Float in
                guard let clip = clips[segment.id],!project.muted(clip.kind,clip.lane) else { return 0 }
                return Float(clip.volume)
            }
            guard let pointer = VihvaterGainTapCreate(starts,ends,gains,segments.count) else {
                throw EditorEngine.fail("Не удалось создать процессор усиления звука.")
            }
            let tap = Unmanaged<MTAudioProcessingTap>.fromOpaque(pointer).takeRetainedValue()
            let parameter = AVMutableAudioMixInputParameters()
            parameter.trackID = route.track
            parameter.audioTapProcessor = tap
            inputs.append(parameter)
            routes.append(Route(tap:tap,track:route.track,segments:segments))
        }
        let mix = AVMutableAudioMix(); mix.inputParameters = inputs
        self.mix = mix; self.routes = routes
    }
    // Update atomics only. Neither AVPlayerItem nor AVAudioMix is replaced.
    func update(_ project:EditorProject) {
        let clips = Dictionary(uniqueKeysWithValues:project.clips.map { ($0.id,$0) })
        for route in routes {
            let pointer = Unmanaged.passUnretained(route.tap).toOpaque()
            for (index,segment) in route.segments.enumerated() {
                let gain:Float
                if let clip = clips[segment.id],!project.muted(clip.kind,clip.lane) { gain = Float(clip.volume) }
                else { gain = 0 }
                VihvaterGainTapSet(pointer,index,gain)
            }
        }
    }
    // Emergency preview only: maintain playback if the device's PCM format
    // cannot be processed by the tap. AVAudioMix can attenuate, but not boost.
    func fallbackMix(_ project:EditorProject) -> AVMutableAudioMix {
        let clips = Dictionary(uniqueKeysWithValues:project.clips.map { ($0.id,$0) })
        let mix = AVMutableAudioMix()
        mix.inputParameters = routes.map { route in
            let parameter = AVMutableAudioMixInputParameters()
            parameter.trackID = route.track
            for segment in route.segments {
                guard let clip = clips[segment.id] else { continue }
                let volume = project.muted(clip.kind,clip.lane) ? 0 : min(1,clip.volume)
                parameter.setVolume(Float(volume),at:segment.range.start)
            }
            return parameter
        }
        return mix
    }
    var failed:Bool {
        routes.contains { VihvaterGainTapFailed(Unmanaged.passUnretained($0.tap).toOpaque()) != 0 }
    }
}
struct EditorRender {
    let asset: AVMutableComposition
    let video: AVMutableVideoComposition
    let audio: AVMutableAudioMix
    let sourceSizes: [UUID: CGSize]
    let routing: EditorAudioRouting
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
        var result = EditorClip(url: url, duration: duration, kind: kind, end: duration, volume: kind == .audio ? 0.8 : 1)
        if kind == .video {
            let natural = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let size = CGRect(origin:.zero,size:natural).applying(transform).standardized.size
            guard size.width.isFinite,size.height.isFinite,size.width > 0,size.height > 0,size.width <= 65536,size.height <= 65536 else { throw fail("Некорректное разрешение клипа.") }
            result.sourceWidth = Int(size.width.rounded()); result.sourceHeight = Int(size.height.rounded())
        }
        return result
    }

    // Match the source time ranges, including files with delayed audio starts.
    static func detachedAudio(for clip: EditorClip) async throws -> EditorClip? {
        guard clip.kind == .video else { return nil }
        let asset = AVURLAsset(url:clip.url)
        guard let video = try await asset.loadTracks(withMediaType:.video).first,
              let audio = try await asset.loadTracks(withMediaType:.audio).first else { return nil }
        let videoRange = try await video.load(.timeRange)
        let audioRange = try await audio.load(.timeRange)
        let requested = CMTimeRange(start:CMTimeAdd(videoRange.start,time(clip.start)),duration:time(clip.length))
        let common = requested.intersection(audioRange)
        let length = CMTimeGetSeconds(common.duration)
        let duration = CMTimeGetSeconds(audioRange.duration)
        guard common.isValid,length.isFinite,length >= 0.05,duration.isFinite,duration <= 86400 else { return nil }
        let start = max(0,CMTimeGetSeconds(CMTimeSubtract(common.start,audioRange.start)))
        let offset = max(0,clip.offset+CMTimeGetSeconds(CMTimeSubtract(common.start,requested.start)))
        return EditorClip(url:clip.url,duration:duration,kind:.audio,offset:offset,start:start,end:min(duration,start+length),volume:clip.volume)
    }

    // One video/audio composition track per lane, not per clip. Layer instructions
    // are rebuilt only at edit boundaries, with the highest video lane in front.
    static func build(_ project: EditorProject, preview: Bool = false) async throws -> EditorRender {
        guard project.validated(), project.hasVideo else { throw fail("Добавьте видео и проверьте расположение клипов.") }
        let composition = AVMutableComposition()
        let video = AVMutableVideoComposition()
        var layers: [EditorLayer] = []
        var sourceSizes: [UUID: CGSize] = [:]
        var routes: [EditorAudioRoute] = []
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
        guard firstBounds.width.isFinite,firstBounds.height.isFinite,firstBounds.width > 0,firstBounds.height > 0,firstBounds.width <= 65536,firstBounds.height <= 65536 else { throw fail("Некорректное разрешение исходника.") }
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
                var segments: [EditorAudioSegment] = []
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
                        guard bounds.width.isFinite,bounds.height.isFinite,bounds.width > 0,bounds.height > 0,bounds.width <= 65536,bounds.height <= 65536 else { throw fail("Некорректный размер клипа.") }
                        sourceSizes[clip.id] = bounds.size
                        let frame = clip.frame(in:canvas,source:bounds.size)
                        let scale = frame.width/bounds.width
                        let transform = orientation
                            .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
                            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                            .concatenating(CGAffineTransform(translationX: frame.minX, y: frame.minY))
                        layers.append(EditorLayer(clip: clip, track: destination, transform: transform, from: at, to: CMTimeAdd(at, trim.duration)))
                    }
                    if kind == .video && clip.audioDetached == true { continue }
                    if let track = try await source.loadTracks(withMediaType: .audio).first {
                        let range = try await track.load(.timeRange)
                        if kind == .audio { sourceStart = range.start; sourceEnd = CMTimeRangeGetEnd(range) }
                        let requested = CMTimeRange(start: CMTimeAdd(sourceStart, time(clip.start)),
                                                    end: CMTimeMinimum(sourceEnd, CMTimeAdd(sourceStart, time(clip.end))))
                        let intersection = requested.intersection(range)
                        if intersection.isValid && CMTimeCompare(intersection.duration, .zero) > 0 {
                            let position = CMTimeAdd(at, CMTimeSubtract(intersection.start, requested.start))
                            try audioTrack.insertTimeRange(intersection,of:track,at:position)
                            segments.append(EditorAudioSegment(id:clip.id,range:CMTimeRange(start:position,duration:intersection.duration)))
                        }
                    } else if kind == .audio { throw fail("Аудио недоступно: " + clip.name) }
                }
                if audioTrack.segments.isEmpty {
                    composition.removeTrack(audioTrack)
                } else {
                    routes.append(EditorAudioRoute(track:audioTrack.trackID,segments:segments))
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
        let routing = try EditorAudioRouting(routes:routes,project:project)
        return EditorRender(asset:composition,video:video,audio:routing.mix,sourceSizes:sourceSizes,routing:routing)
    }
}
