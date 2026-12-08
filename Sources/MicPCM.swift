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
    static func amplified(_ sample: CMSampleBuffer, gain: Float) throws -> CMSampleBuffer {
        let (format,frameBytes,_,bytes) = try layout(sample)
        var values = try samples(sample)
        for i in values.indices {
            let value = values[i] * gain
            values[i] = value.isFinite ? max(-1, min(1, value)) : 0
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                  memoryBlock: nil, blockLength: bytes, blockAllocator: kCFAllocatorDefault,
                  customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                  flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block = block else { throw CaptureFailure.message("Ошибка буфера аудио.") }
        let status = values.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes)
        }
        guard status == noErr else { throw CaptureFailure.message("Ошибка усиления аудио.") }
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

// Session state is confined to sessionQueue; meter accumulation to callbackQueue.
final class MicPreview: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let sessionQueue = DispatchQueue(label: "local.vihvater.microphone")
    private let callbackQueue = DispatchQueue(label: "local.vihvater.mic-preview")
    private let onPeak: @Sendable (Double) -> Void
    private var session: AVCaptureSession?
    private var lastUpdate: TimeInterval = 0
    private var peak: Float = 0
    init(onPeak: @escaping @Sendable (Double)->Void) { self.onPeak = onPeak; super.init() }
    func start(device: AVCaptureDevice) async throws {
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
        if let values = try? MicPCM.samples(sampleBuffer) {
            for value in values where value.isFinite { peak = max(peak, abs(value)) }
        } else {
            for channel in connection.audioChannels {
                peak = max(peak, pow(10,channel.peakHoldLevel/20))
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now-lastUpdate >= 0.1 { onPeak(Double(peak)); peak = 0; lastUpdate = now }
    }
}
