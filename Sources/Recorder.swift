import AppKit
@preconcurrency import AVFoundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import VideoToolbox
import AudioToolbox

enum CaptureFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}

enum VideoContainer: Int, CaseIterable, Sendable {
    case mp4, mov
    var title: String { self == .mp4 ? "MP4" : "MOV" }
    var fileExtension: String { self == .mp4 ? "mp4" : "mov" }
    var fileType: AVFileType { self == .mp4 ? .mp4 : .mov }
}
enum VideoCodec: Int, CaseIterable, Sendable {
    case hevc, h264, proRes, uncompressed
    var title: String {
        switch self {
        case .hevc: return "HEVC / H.265"
        case .h264: return "H.264 / AVC"
        case .proRes: return "Apple ProRes 422"
        case .uncompressed: return "Без сжатия"
        }
    }
    var requiresMOV: Bool { self == .proRes || self == .uncompressed }
    var supportsRateControl: Bool { self == .hevc || self == .h264 }
    var pixelFormat: OSType {
        supportsRateControl ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
    }
    func writerSettings(width:Int,height:Int,fps:Int,bitrate:Int?,compression:VideoCompression) -> [String:Any] {
        guard let avCodec = avCodec else { return [:] }
            var settings: [String:Any] = [
                AVVideoCodecKey:avCodec,
                AVVideoWidthKey:width,
                AVVideoHeightKey:height,
                AVVideoEncoderSpecificationKey:[
                    kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String:true
                ]
            ]
            if supportsRateControl {
                var properties: [String:Any] = [
                    AVVideoExpectedSourceFrameRateKey:fps,
                    AVVideoMaxKeyFrameIntervalKey:fps*compression.keyFrameSeconds,
                    AVVideoAllowFrameReorderingKey:compression.allowFrameReordering
                ]
                if let bitrate = bitrate { properties[AVVideoAverageBitRateKey] = bitrate }
                settings[AVVideoCompressionPropertiesKey] = properties
            }
        return settings
    }
    var avCodec: AVVideoCodecType? {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        case .proRes: return .proRes422
        case .uncompressed: return nil
        }
    }
}

enum VideoBitrate {
    static let values: [Int?] = [800000,2000000,4000000,8000000,nil]
    static let titles = ["0.8 Мбит/с","2 Мбит/с","4 Мбит/с","8 Мбит/с","Автоматический"]
}

// Interframe coding efficiency controls, separate from the average bitrate.
enum VideoCompression: Int, CaseIterable, Sendable {
    case fast, balanced, strong
    var title: String {
        switch self {
        case .fast: return "Быстрое"
        case .balanced: return "Сбалансированное"
        case .strong: return "Сильное"
        }
    }
    var keyFrameSeconds: Int {
        switch self {
        case .fast: return 2
        case .balanced: return 4
        case .strong: return 8
        }
    }
    var allowFrameReordering: Bool { self == .balanced || self == .strong }
}

// The stream and microphone callbacks share one serial queue. Only that queue
// mutates the writer; no polling loop or frame copying in the capture path.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    // Do not run encoding at an elevated QoS competing with interactive
    // input, including external tablet drivers such as PenFlow.
    private let queue = DispatchQueue(label: "local.vihvater.media", qos: .default)
    // Capture lifecycle work can contend with WindowServer input delivery.
    // Keep it separate from the real-time sample queue and at utility QoS.
    private let lifecycleQueue = DispatchQueue(label: "local.vihvater.capture-lifecycle", qos: .utility)
    private let sessionQueue = MicPreview.sessionQueue
    private var stream: SCStream?
    private var mic: AVCaptureSession?
    private var writer: AVAssetWriter?
    private var video: AVAssetWriterInput?
    private var audio: AVAssetWriterInput?
    private var startPTS: CMTime?
    private var lastVideoPTS: CMTime?
    private var lastFrame: CMSampleBuffer?
    private var stopping = false
    private var failureSent = false
    private var failure: Error?
    // Immutable callback; mutable media state belongs to queue. Session start/stop
    // is serialized separately on sessionQueue. One start/stop lifecycle per instance.
    private let onFailure: @Sendable (Error) -> Void
    init(onFailure: @escaping @Sendable (Error) -> Void) {
        self.onFailure = onFailure
        super.init()
    }
    private var target: URL?
    private var gain: Float = 1
    private var frameDuration = CMTime(value:1,timescale:30)

    func start(filter: SCContentFilter, configuration: SCStreamConfiguration,
               bitrate: Int?, fps: Int, container: VideoContainer, codec: VideoCodec,
               compression: VideoCompression, microphone: AVCaptureDevice?, gainDB: Double, url: URL) async throws {
        if microphone != nil {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw CaptureFailure.message("Разрешите доступ к микрофону в настройках macOS.")
            }
        }
        // Explicit asynchronous dispatch avoids inheriting the caller's
        // interactive priority during writer/stream and microphone setup.
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async(qos: .default, flags: .enforceQoS) {
                do {
                    let sc = try self.prepare(filter: filter, configuration: configuration,
                        bitrate: bitrate, fps: fps, container: container, codec: codec,
                        compression: compression, microphone: microphone, gainDB: gainDB, url: url)
                    let session = self.mic
                    self.lifecycleQueue.async(qos: .utility, flags: .enforceQoS) {
                    sc.startCapture { error in
                        if let error = error {
                            self.queue.async(qos: .default, flags: .enforceQoS) {
                                self.stopping = true
                                self.writer?.cancelWriting()
                                try? FileManager.default.removeItem(at: url)
                                c.resume(throwing: error)
                            }
                        } else if let session = session {
                            self.sessionQueue.async(qos: .default, flags: .enforceQoS) {
                                session.startRunning()
                                c.resume()
                            }
                        } else {
                            c.resume()
                        }
                    }
                    }
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
    }

    // Only called on the media queue, before capture callbacks can arrive.
    private func prepare(filter: SCContentFilter, configuration: SCStreamConfiguration,
                         bitrate: Int?, fps: Int, container: VideoContainer, codec: VideoCodec,
                         compression: VideoCompression, microphone: AVCaptureDevice?, gainDB: Double,
                         url: URL) throws -> SCStream {
        guard !codec.requiresMOV || container == .mov else {
            throw CaptureFailure.message("Выбранный кодек требует контейнер MOV.")
        }
        let w = try AVAssetWriter(outputURL:url,fileType:container.fileType)
        // Avoid relocating the whole file when finalizing large local recordings.
        // The resulting file remains playable after successful finalization.
        w.shouldOptimizeForNetworkUse = false
        let v: AVAssetWriterInput
        if codec.avCodec != nil {
            let settings = codec.writerSettings(width:configuration.width,height:configuration.height,fps:fps,bitrate:bitrate,compression:compression)
            guard w.canApply(outputSettings:settings,forMediaType:.video) else {
                throw CaptureFailure.message("Кодек \(codec.title) недоступен для выбранных параметров.")
            }
            v = AVAssetWriterInput(mediaType:.video,outputSettings:settings)
        } else {
            // MOV permits uncompressed video samples without an encoder.
            v = AVAssetWriterInput(mediaType:.video,outputSettings:nil)
        }
        v.expectsMediaDataInRealTime = true
        guard w.canAdd(v) else { throw CaptureFailure.message("Не удалось создать видеодорожку.") }
        w.add(v)
        var a: AVAssetWriterInput?
        var session: AVCaptureSession?
        if let device = microphone {
            let s = AVCaptureSession()
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureAudioDataOutput()
            guard s.canAddInput(input), s.canAddOutput(output) else {
                throw CaptureFailure.message("Микрофон недоступен.")
            }
            s.addInput(input)
            s.addOutput(output)
            if AudioGain.linear(gainDB) != 1 { output.audioSettings = MicPCM.settings }
            output.setSampleBufferDelegate(self, queue: queue)
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96000
            ])
            ai.expectsMediaDataInRealTime = true
            guard w.canAdd(ai) else { throw CaptureFailure.message("Не удалось создать аудиодорожку.") }
            w.add(ai)
            a = ai
            session = s
        }
        let sc = SCStream(filter: filter, configuration: configuration, delegate: self)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        guard w.startWriting() else { throw w.error ?? CaptureFailure.message("Ошибка создания видеофайла.") }
        writer = w; video = v; audio = a; stream = sc; mic = session; target = url
        gain = Float(AudioGain.linear(gainDB))
        frameDuration = CMTime(value:1,timescale:Int32(fps))
        return sc
    }

    private func report(_ error: Error) {
        guard !failureSent else { return }
        failureSent = true
        failure = error
        DispatchQueue.main.async { [weak self] in self?.onFailure(error) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self = self, !self.stopping else { return }
            self.report(error)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard outputType == .screen, !stopping, let w = writer, let v = video,
              CMSampleBufferIsValid(sampleBuffer), CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int,
           raw != SCFrameStatus.complete.rawValue { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric else { return }
        if startPTS == nil {
            w.startSession(atSourceTime: pts)
            startPTS = pts
        }
        if let last = lastVideoPTS, CMTimeCompare(pts, last) <= 0 { return }
        guard v.isReadyForMoreMediaData else {
            if w.status == .failed { report(w.error ?? CaptureFailure.message("Ошибка кодирования.")) }
            return
        }
        if v.append(sampleBuffer) {
            lastVideoPTS = pts
            lastFrame = sampleBuffer
        } else if w.status == .failed {
            report(w.error ?? CaptureFailure.message("Ошибка записи кадра."))
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !stopping, let start = startPTS, let a = audio, let w = writer,
              a.isReadyForMoreMediaData else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric, CMTimeCompare(pts, start) >= 0 else { return }
        let audioSample: CMSampleBuffer
        if gain == 1 { audioSample = sampleBuffer }
        else {
            do { audioSample = try MicPCM.amplified(sampleBuffer, gain: gain) }
            catch { report(error); return }
        }
        if !a.append(audioSample), w.status == .failed {
            report(w.error ?? CaptureFailure.message("Ошибка записи аудио."))
        }
    }

    func stop() async throws {
        // Do not synchronously wait for a busy encoder or donate the
        // caller's QoS to it. Preserve the requested stop timestamp.
        let stopTime = CMClockGetTime(CMClockGetHostTimeClock())
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async(qos: .default, flags: .enforceQoS) {
                self.stopping = true
                let session = self.mic
                let finishCapture: @Sendable () -> Void = {
                    if let session = session {
                        self.sessionQueue.async(qos: .default, flags: .enforceQoS) {
                            session.stopRunning()
                            c.resume()
                        }
                    } else {
                        c.resume()
                    }
                }
                if let sc = self.stream {
                    self.lifecycleQueue.async(qos: .utility, flags: .enforceQoS) {
                        sc.stopCapture { _ in finishCapture() }
                    }
                } else {
                    finishCapture()
                }
            }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async(qos: .default, flags: .enforceQoS) {
                // Capture and microphone have stopped; release their resources
                // before the writer starts finalizing the file.
                self.stream = nil
                self.mic = nil
                guard let w = self.writer, self.lastVideoPTS != nil else {
                    self.writer?.cancelWriting()
                    if let url = self.target { try? FileManager.default.removeItem(at: url) }
                    c.resume(throwing: CaptureFailure.message("Не получено ни одного кадра."))
                    return
                }
                guard w.status == .writing else {
                    c.resume(throwing: w.error ?? self.failure ?? CaptureFailure.message("Запись прервана."))
                    return
                }
                // A static screen may not produce frames continuously. Extend the
                // final image to the stop timestamp using the same IOSurface.
                if let frame = self.lastFrame, let last = self.lastVideoPTS,
                   let v = self.video, v.isReadyForMoreMediaData,
                   CMTimeCompare(stopTime, last) > 0 {
                    var timing = CMSampleTimingInfo(duration: self.frameDuration,
                                                    presentationTimeStamp: stopTime,
                                                    decodeTimeStamp: .invalid)
                    var copy: CMSampleBuffer?
                    if CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                         sampleBuffer: frame, sampleTimingEntryCount: 1,
                         sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr,
                       let copy = copy { _ = v.append(copy) }
                }
                self.lastFrame = nil
                guard w.status == .writing else {
                    c.resume(throwing: w.error ?? self.failure ?? CaptureFailure.message("Запись прервана."))
                    return
                }
                let failure = self.failure
                self.video?.markAsFinished()
                self.audio?.markAsFinished()
                // The completion can run on AVFoundation's own queue.
                // Return to our media queue before accessing the writer;
                // do not capture the non-Sendable AVAssetWriter in it.
                w.finishWriting { [self] in
                    queue.async(qos: .default, flags: .enforceQoS) { [self] in
                        guard let completedWriter = writer else {
                            c.resume(throwing: CaptureFailure.message("Видеофайл недоступен."))
                            return
                        }
                        if completedWriter.status == .completed {
                            if let failure = failure { c.resume(throwing: failure) }
                            else { c.resume() }
                        } else {
                            c.resume(throwing: completedWriter.error ?? CaptureFailure.message("Не удалось завершить видеофайл."))
                        }
                    }
                }
            }
        }
    }
}

func outputSize(_ source: CGSize, percent: Int) -> (Int, Int) {
    let factor = CGFloat(max(1,min(100,percent))) / 100
    // HEVC 4:2:0 requires even dimensions.
    return (max(2, Int(source.width * factor) / 2 * 2),
            max(2, Int(source.height * factor) / 2 * 2))
}
