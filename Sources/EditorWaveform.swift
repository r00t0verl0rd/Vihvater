import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import AudioToolbox

// Compact cache of real peak amplitudes, not a decorative waveform.
struct EditorWaveform: Sendable {
    let duration: Double
    let peaks: [Float]

    func peak(from start: Double, to end: Double) -> Float {
        guard duration > 0, !peaks.isEmpty else { return 0 }
        let count = Double(peaks.count)
        let a = min(peaks.count-1,max(0,Int(floor(start/duration*count))))
        let b = min(peaks.count-1,max(a,Int(ceil(end/duration*count))-1))
        return peaks[a...b].max() ?? 0
    }

    static func read(_ url: URL) async -> EditorWaveform? {
        do {
            let asset = AVURLAsset(url:url)
            guard let track = try await asset.loadTracks(withMediaType:.audio).first else { return nil }
            let range = try await track.load(.timeRange)
            let duration = CMTimeGetSeconds(range.duration)
            guard duration.isFinite,duration > 0,duration <= 86400 else { return nil }
            let reader = try AVAssetReader(asset:asset)
            let output = AVAssetReaderTrackOutput(track:track,outputSettings:MicPCM.settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            reader.timeRange = range
            guard reader.startReading() else { return nil }
            defer { if reader.status == .reading { reader.cancelReading() } }
            let count = 2048
            var peaks = [Float](repeating:0,count:count)
            var found = false
            while !Task.isCancelled, let sample = output.copyNextSampleBuffer() {
                autoreleasepool {
                    guard let format = CMSampleBufferGetFormatDescription(sample),
                          let layout = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                          layout.mSampleRate > 0,layout.mChannelsPerFrame > 0,
                          let values = try? MicPCM.samples(sample) else { return }
                    let channels = Int(layout.mChannelsPerFrame)
                    let frames = min(CMSampleBufferGetNumSamples(sample),values.count/channels)
                    let start = CMTimeGetSeconds(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample),range.start))
                    guard start.isFinite,frames > 0 else { return }
                    let perFrame = Double(count)/(duration*layout.mSampleRate)
                    let first = start/duration*Double(count)
                    // Sample in blocks when several PCM frames occupy a single
                    // pixel bin. Every channel contributes to the peak.
                    for frame in stride(from:0,to:frames,by:4) {
                        let bin = min(count-1,max(0,Int(first+Double(frame)*perFrame)))
                        var peak = peaks[bin]
                        for index in frame*channels..<min(frames,frame+4)*channels {
                            let value = abs(values[index])
                            if value.isFinite { peak = max(peak,min(1,value)) }
                        }
                        peaks[bin] = peak
                    }
                    found = true
                }
            }
            guard !Task.isCancelled,found,reader.status == .completed else { return nil }
            return EditorWaveform(duration:duration,peaks:peaks)
        } catch { return nil }
    }
}
