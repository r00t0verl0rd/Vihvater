import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import AudioToolbox

enum EditorExporter {
    // All media work is outside the UI actor. Backpressure is handled for
    // both inputs together so a full video queue cannot starve the audio queue.
    static func write(_ project: EditorProject,to url:URL,container:VideoContainer,codec:VideoCodec,compression:VideoCompression,bitrate:Int?) async throws {
        guard !codec.requiresMOV || container == .mov else { throw EditorEngine.fail("Этот кодек требует MOV.") }
        let render = try await EditorEngine.build(project)
        try Task.checkCancellation()
        let asset: AVAsset = render.asset
        let videoTracks = try await asset.loadTracks(withMediaType:.video)
        let audioTracks = try await asset.loadTracks(withMediaType:.audio)
        let reader = try AVAssetReader(asset:asset)
        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks:videoTracks,videoSettings:[
            kCVPixelBufferPixelFormatTypeKey as String:codec.pixelFormat
        ])
        videoOutput.videoComposition = render.video
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw EditorEngine.fail("Не удалось прочитать видеокомпозицию.") }
        reader.add(videoOutput)
        let writer = try AVAssetWriter(outputURL:url,fileType:container.fileType)
        writer.shouldOptimizeForNetworkUse = false
        let size = render.video.renderSize
        let settings = codec.avCodec == nil ? nil : codec.writerSettings(width:Int(size.width),height:Int(size.height),fps:project.fps,bitrate:bitrate,compression:compression)
        if let settings = settings, !writer.canApply(outputSettings:settings,forMediaType:.video) {
            throw EditorEngine.fail("Кодек \(codec.title) недоступен для этого разрешения.")
        }
        let videoInput = AVAssetWriterInput(mediaType:.video,outputSettings:settings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw EditorEngine.fail("Не удалось создать видео.") }
        writer.add(videoInput)
        var audioOutput: AVAssetReaderAudioMixOutput?
        var audioInput: AVAssetWriterInput?
        if !audioTracks.isEmpty {
            var pcm = MicPCM.settings
            pcm[AVSampleRateKey] = 48000
            pcm[AVNumberOfChannelsKey] = 2
            let output = AVAssetReaderAudioMixOutput(audioTracks:audioTracks,audioSettings:pcm)
            output.audioMix = render.audio
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType:.audio,outputSettings:[
                AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48000,AVNumberOfChannelsKey:2,AVEncoderBitRateKey:160000
            ])
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output),writer.canAdd(input) else { throw EditorEngine.fail("Не удалось создать звук.") }
            reader.add(output); writer.add(input)
            audioOutput = output; audioInput = input
        }
        guard reader.startReading() else { throw reader.error ?? EditorEngine.fail("Не удалось начать чтение.") }
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard writer.startWriting() else { throw writer.error ?? EditorEngine.fail("Не удалось начать кодирование.") }
        writer.startSession(atSourceTime:.zero)
        var videoDone = false
        var audioDone = audioInput == nil
        var lastProgress = ProcessInfo.processInfo.systemUptime
        while !videoDone || !audioDone {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? EditorEngine.fail("Кодирование прервано.") }
            guard reader.status != .failed,reader.status != .cancelled else { throw reader.error ?? EditorEngine.fail("Чтение прервано.") }
            var advanced = false
            if !videoDone,videoInput.isReadyForMoreMediaData {
                if let sample = videoOutput.copyNextSampleBuffer() {
                    guard videoInput.append(sample) else { throw writer.error ?? EditorEngine.fail("Ошибка записи видеокадра.") }
                } else { videoInput.markAsFinished(); videoDone = true }
                advanced = true
            }
            if !audioDone,let input = audioInput,let output = audioOutput,input.isReadyForMoreMediaData {
                if let sample = output.copyNextSampleBuffer() {
                    guard input.append(sample) else { throw writer.error ?? EditorEngine.fail("Ошибка записи звука.") }
                } else { input.markAsFinished(); audioDone = true }
                advanced = true
            }
            if advanced { lastProgress = ProcessInfo.processInfo.systemUptime }
            else {
                if ProcessInfo.processInfo.systemUptime-lastProgress > 60 { throw EditorEngine.fail("Кодировщик перестал отвечать.") }
                try await Task.sleep(nanoseconds:5_000_000)
            }
        }
        guard reader.status != .failed,reader.status != .cancelled else { throw reader.error ?? EditorEngine.fail("Ошибка чтения.") }
        try Task.checkCancellation()
        guard !render.routing.failed else { throw EditorEngine.fail("Не удалось обработать PCM звука при экспорте.") }
        await withCheckedContinuation { (c:CheckedContinuation<Void,Never>) in writer.finishWriting { c.resume() } }
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? EditorEngine.fail("Не удалось завершить экспорт.") }
    }
}
