import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import AudioToolbox

enum MicPCM {
    static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]
    private static func layout(_ sample: CMSampleBuffer) throws -> (CMAudioFormatDescription, Int, CMBlockBuffer, Int) {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBitsPerChannel == 32,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              let data = CMSampleBufferGetDataBuffer(sample) else {
            throw CaptureFailure.message("Не удалось получить PCM для усиления микрофона.")
        }
        let bytes = CMBlockBufferGetDataLength(data)
        let frameBytes = Int(asbd.mBytesPerFrame)
        guard frameBytes > 0, bytes > 0, bytes % 4 == 0,
              bytes == CMSampleBufferGetNumSamples(sample) * frameBytes else {
            throw CaptureFailure.message("Неподдерживаемый формат микрофона.")
        }
        return (format, frameBytes, data, bytes)
    }
    static func samples(_ sample: CMSampleBuffer) throws -> [Float] {
        let (_,_,data,bytes) = try layout(sample)
        var values = [Float](repeating: 0, count: bytes/4)
        let status = values.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes, destination: raw.baseAddress!)
        }
        guard status == noErr else { throw CaptureFailure.message("Ошибка чтения аудио.") }
        return values
    }
    // AVCapture delivers contiguous Float32 PCM in the usual case. Inspect
    // the existing block directly; only fragmented buffers need a copy.
    static func peak(_ sample:CMSampleBuffer) throws -> Float {
        let (_,_,data,bytes) = try layout(sample)
        var length = 0
        var pointer:UnsafeMutablePointer<Int8>?
        if CMBlockBufferGetDataPointer(data,atOffset:0,lengthAtOffsetOut:&length,totalLengthOut:nil,dataPointerOut:&pointer) == noErr,
           length >= bytes,let pointer = pointer,Int(bitPattern:pointer)%MemoryLayout<Float>.alignment == 0 {
            return VihvaterPCMPeak(UnsafeRawPointer(pointer).assumingMemoryBound(to:Float.self),bytes/4)
        }
        let values = try samples(sample)
        return values.withUnsafeBufferPointer { VihvaterPCMPeak($0.baseAddress,$0.count) }
    }
    static func amplified(_ sample: CMSampleBuffer, gain: Float) throws -> CMSampleBuffer {
        let (format,frameBytes,source,bytes) = try layout(sample)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                  memoryBlock: nil, blockLength: bytes, blockAllocator: kCFAllocatorDefault,
                  customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                  flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block = block else { throw CaptureFailure.message("Ошибка буфера аудио.") }
        // One owned output buffer, one copy, then in-place DSP. The source
        // belongs to AVCapture and must never be mutated.
        var length = 0
        var pointer:UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block,atOffset:0,lengthAtOffsetOut:&length,totalLengthOut:nil,dataPointerOut:&pointer) == noErr,
              length >= bytes,let pointer = pointer,Int(bitPattern:pointer)%MemoryLayout<Float>.alignment == 0 else {
            throw CaptureFailure.message("Ошибка буфера усиления аудио.")
        }
        if gain == 0 {
            memset(pointer,0,bytes)
        } else {
            guard CMBlockBufferCopyDataBytes(source,atOffset:0,dataLength:bytes,destination:pointer) == noErr else {
                throw CaptureFailure.message("Ошибка усиления аудио.")
            }
            VihvaterPCMApplyGain(UnsafeMutableRawPointer(pointer).assumingMemoryBound(to:Float.self),bytes/4,gain)
        }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else {
            throw CaptureFailure.message("Ошибка временной метки аудио.")
        }
        var size = frameBytes
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                  formatDescription: format, sampleCount: CMSampleBufferGetNumSamples(sample),
                  sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                  sampleSizeEntryCount: 1, sampleSizeArray: &size,
                  sampleBufferOut: &result) == noErr, let result = result else {
            throw CaptureFailure.message("Ошибка создания аудиосэмпла.")
        }
        return result
    }
}

// Session state is confined to sessionQueue. Peak values cross threads through
// a lock-free atomic mailbox; the main thread pulls at its own display rate.
final class MicPreview: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let sessionQueue = DispatchQueue(label: "local.vihvater.microphone")
    private let callbackQueue = DispatchQueue(label:"local.vihvater.mic-preview",qos:.userInitiated)
    private let meter = VihvaterPeakCreate()
    private var session: AVCaptureSession?
    deinit { VihvaterPeakDestroy(meter) }
    func takePeak() -> Double? {
        let peak = VihvaterPeakTake(meter)
        return peak >= 0 ? Double(peak) : nil
    }
    func start(device: AVCaptureDevice) async throws {
        guard meter != nil else { throw CaptureFailure.message("Не удалось создать индикатор микрофона.") }
        let deviceID = device.uniqueID
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            Self.sessionQueue.async {
                do {
                    let s = AVCaptureSession()
                    guard let selected = AVCaptureDevice(uniqueID: deviceID) else {
                        throw CaptureFailure.message("Микрофон отключён.")
                    }
                    let input = try AVCaptureDeviceInput(device: selected)
                    let output = AVCaptureAudioDataOutput()
                    guard s.canAddInput(input), s.canAddOutput(output) else {
                        throw CaptureFailure.message("Микрофон недоступен.")
                    }
                    s.addInput(input); s.addOutput(output)
                    output.audioSettings = MicPCM.settings
                    output.setSampleBufferDelegate(self, queue: self.callbackQueue)
                    self.session = s
                    s.startRunning()
                    guard s.isRunning else { throw CaptureFailure.message("Не удалось включить микрофон.") }
                    c.resume()
                } catch { c.resume(throwing: error) }
            }
        }
    }
    func stop() {
        Self.sessionQueue.async { self.session?.stopRunning(); self.session = nil }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if let peak = try? MicPCM.peak(sampleBuffer) {
            VihvaterPeakPush(meter,peak)
        } else {
            var peak:Float = 0
            for channel in connection.audioChannels { peak = max(peak,pow(10,channel.peakHoldLevel/20)) }
            VihvaterPeakPush(meter,peak)
        }
    }
}
