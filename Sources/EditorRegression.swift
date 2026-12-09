import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo

@MainActor
enum EditorRegression {
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw EditorEngine.fail("Editor regression: " + message) }
    }
    private static func near(_ a: Double,_ b: Double) -> Bool { abs(a-b)<0.0001 }

    static func run() async throws {
        try layoutChecks()
        try meterChecks()
        try check(near(EditorGain.linear(18),7.943282347) && near(EditorGain.linear(0),1) && EditorGain.linear(-60) == 0,"decibel conversion")
        for db in [-60.0,-20,0,6,12,18] {
            let gain = AudioGain.linear(db)
            var samples:[Float] = [0.05,-0.05,0.9,-0.9]
            AudioGain.apply(&samples,gain:Float(gain))
            try check(near(Double(samples[0]),0.05*gain) && near(Double(samples[1]),-0.05*gain),"shared PCM gain")
            try check(near(Double(samples[2]),min(1,0.9*gain)) && near(Double(samples[3]),-min(1,0.9*gain)),"shared PCM saturation")
        }
        let url = URL(fileURLWithPath:"/tmp/vihvater-editor-test.mov")
        let first = EditorClip(url:url,duration:12,kind:.video,offset:2,start:2,end:6)
        let second = EditorClip(url:url,duration:5,kind:.video,offset:8,end:4)
        var project = EditorProject()
        try check(project.videoLanes == 1 && project.audioLanes == 1,"one default track per kind")
        project.videoLanes = 2
        project.clips = [first,second]
        try check(project.validated(),"valid project")
        var proposed = first; proposed.id = UUID()
        try check(near(project.availableOffset(for:proposed,requested:3),12),"overlap import placement")
        try check(near(project.nearestOffset(for:first,requested:7),4),"move to nearest free slot")
        let extended = project.boundedTrim(first,leading:false,target:9)
        try check(near(extended.finish,8) && project.isValid(extended),"trim right at neighbour")
        let leading = project.boundedTrim(first,leading:true,target:-5)
        try check(near(leading.offset,0) && near(leading.start,0) && project.isValid(leading),"trim left at media boundary")
        var upper = first; upper.lane = 1; upper.id = UUID()
        try check(project.isValid(upper),"separate video lanes overlap")
        var portrait = first; portrait.sourceWidth = 1080; portrait.sourceHeight = 1920
        let box = portrait.frame(in:CGSize(width:1920,height:1080),source:CGSize(width:1080,height:1920))
        try check(near(box.height,1080) && near(box.width,607.5) && near(box.midX,960),"portrait fit geometry")
        var tracks = project; tracks.videoLanes = 3; tracks.audioLanes = 2
        var third = first; third.id = UUID(); third.lane = 2; tracks.clips.append(third)
        tracks.hiddenVideo = [0,2]; tracks.mutedVideo = [1,2]
        let trackModel = EditorModel(project:tracks)
        trackModel.requestRemoveLane(.video,0)
        try check(trackModel.showLaneRemoval && trackModel.project == tracks,"occupied track confirmation")
        trackModel.cancelLaneRemoval()
        try check(trackModel.project == tracks,"cancel track deletion")
        trackModel.requestRemoveLane(.video,0); trackModel.confirmLaneRemoval()
        try check(trackModel.project.videoLanes == 2 && trackModel.project.clips.count == 1 && trackModel.project.clips[0].lane == 1 && trackModel.project.hiddenVideo == [1] && trackModel.project.mutedVideo == [0,1],"remove track shifts clips and flags")
        trackModel.undo(); try check(trackModel.project == tracks,"undo track deletion")
        trackModel.requestRemoveLane(.audio,1)
        try check(trackModel.project.audioLanes == 1 && !trackModel.showLaneRemoval,"empty track removed directly")
        trackModel.requestRemoveLane(.audio,0); try check(trackModel.project.audioLanes == 1,"last track protected")
        let restored = try JSONDecoder().decode(EditorProject.self,from:JSONEncoder().encode(project))
        try check(restored == project,"project serialization")
        var audioProject = EditorProject()
        let audio = EditorClip(url:url,duration:6,kind:.audio,offset:1,end:4,volume:2)
        audioProject.clips = [audio]
        let model = EditorModel(project:audioProject)
        let scroll = EditorTimelineScroll(model:model)
        scroll.frame = CGRect(x:0,y:0,width:800,height:300)
        scroll.layout()
        model.select(audio.id); model.seek(3)
        try await Task.sleep(nanoseconds:80_000_000)
        try check(near(scroll.lastPosition,3),"native timeline refresh from model")
        model.split()
        try check(model.project.clips.count == 2 && model.project.validated(),"split at playhead")
        model.undo()
        try check(model.project == audioProject,"undo split")
        model.redo()
        try check(model.project.clips.count == 2,"redo split")
        model.select(audio.id); model.rippleDelete()
        try check(model.project.clips.count == 1 && near(model.project.clips[0].offset,1),"ripple deletion")
        model.seek(100)
        try check(near(model.position,model.project.duration),"seek clamping")
        model.clear()
        try check(model.project.clips.isEmpty && model.position == 0,"clear resets playhead")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vihvater-tests-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let wav = folder.appendingPathComponent("tone.wav")
        try makeTone(wav)
        guard let waveform = await EditorWaveform.read(wav) else { throw EditorEngine.fail("Editor regression: PCM decode") }
        try check(waveform.peak(from:0.02,to:0.45)<0.01,"silent waveform interval")
        try check(waveform.peak(from:0.55,to:0.98)>0.4,"real waveform amplitude")
        let video = folder.appendingPathComponent("video.mov")
        try await makeVideo(video)
        let clip = try await EditorEngine.clip(video)
        try check(clip.sourceWidth == 320 && clip.sourceHeight == 240,"source dimensions")
        var composition = EditorProject()
        composition.size = .vertical
        composition.clips = [clip]
        let sound = try await EditorEngine.clip(wav,kind:.audio)
        var boosted = sound; boosted.volume = EditorGain.linear(18); boosted.start = 0.55; boosted.end = min(boosted.start+clip.length,sound.duration)
        composition.clips.append(boosted)
        let rendered = try await EditorEngine.build(composition,preview:true)
        try check(rendered.video.renderSize == CGSize(width:720,height:1280),"preview dimensions")
        try check(rendered.audio.inputParameters.count == 1 && rendered.audio.inputParameters[0].audioTapProcessor != nil,"one physical audio track with PCM tap")
        let generator = AVAssetImageGenerator(asset:rendered.asset)
        generator.videoComposition = rendered.video
        let image = try await generator.image(at:EditorEngine.time(0.1))
        try check(image.image.width == 720 && image.image.height == 1280,"actual rendered preview frame")
        var unity = composition; unity.clips[1].volume = 1
        let live = try await EditorEngine.build(unity,preview:true)
        try check(live.audio.inputParameters.count == 1,"one tap at unity")
        live.routing.update(composition)
        try check(live.audio.inputParameters.count == 1 && !live.routing.failed,"live gain retains same audio mix")
        let quiet = folder.appendingPathComponent("quiet.wav")
        try makeTone(quiet,amplitude:0.05)
        var quietClip = try await EditorEngine.clip(quiet,kind:.audio)
        quietClip.start = boosted.start; quietClip.end = boosted.end; quietClip.volume = boosted.volume
        composition.clips[1] = quietClip
        try await playbackChecks(composition)
        var edited = composition
        var firstSound = quietClip; firstSound.end = firstSound.start+0.2; firstSound.volume = 1
        var secondSound = quietClip; secondSound.id = UUID(); secondSound.offset = 0.2; secondSound.start += 0.2
        edited.clips = [clip,firstSound,secondSound]
        let editedRender = try await EditorEngine.build(edited,preview:true)
        try check(editedRender.audio.inputParameters.count == 1,"two clips share one track")
        let firstPeak = try await pcmPeak(editedRender,from:0.03,to:0.16)
        let secondPeak = try await pcmPeak(editedRender,from:0.24,to:0.36)
        try check(firstPeak > 0.025 && firstPeak < 0.08 && secondPeak > 0.25 && secondPeak < 0.55,"different clip gains on one track")
        edited.clips[1].volume = EditorGain.maximumLinear; edited.clips[2].volume = 0
        editedRender.routing.update(edited)
        let raised = try await pcmPeak(editedRender,from:0.03,to:0.16)
        let muted = try await pcmPeak(editedRender,from:0.24,to:0.36)
        try check(raised > 0.25 && muted < 0.01,"live atomic gain and mute")
        let exported = folder.appendingPathComponent("export.mp4")
        try await EditorExporter.write(composition,to:exported,container:.mp4,codec:.h264,compression:.balanced,bitrate:800000)
        let exportedClip = try await EditorEngine.clip(exported)
        try check(exportedClip.sourceWidth == 1080 && exportedClip.sourceHeight == 1920,"export dimensions")
        guard let exportedWave = await EditorWaveform.read(exported) else { throw EditorEngine.fail("Editor regression: exported audio missing") }
        let peak = exportedWave.peak(from:0.05,to:0.3)
        try check(peak > 0.20 && peak < 0.8,"exported quiet tone amplified without clipping")
        print("Editor timeline, model, waveform, geometry, export and AVFoundation regression tests passed.")
    }

    private static func playbackChecks(_ project:EditorProject) async throws {
        let model = EditorModel(project:project)
        defer { model.pause() }
        model.togglePlayback() // Play before the item is ready must be queued.
        try check(model.playing,"Play accepted while preview prepares")
        try await waitForPlayback(model)
        model.pause()
        try check(!model.playing,"pause")
        model.seek(project.duration)
        model.togglePlayback()
        try await waitForPlayback(model)
        model.pause()
        try check(!model.playing,"pause after replay")
        model.select(project.clips[1].id); model.setGainDB(0)
        model.seek(0)
        model.togglePlayback()
        try await waitForPlayback(model)
    }

    private static func waitForPlayback(_ model:EditorModel) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime+12
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds:20_000_000)
            model.tick()
            let actual = CMTimeGetSeconds(model.player.currentTime())
            if model.canPlay,actual.isFinite,actual >= 0.06,actual < model.project.duration-0.02,
               model.player.rate > 0 { return }
            if !model.playing { throw EditorEngine.fail("Editor regression: playback stopped — "+model.message) }
        }
        throw EditorEngine.fail("Editor regression: Play did not advance — "+model.message)
    }

    private static func pcmPeak(_ render:EditorRender,from start:Double,to end:Double) async throws -> Float {
        let asset:AVAsset = render.asset
        let tracks = try await asset.loadTracks(withMediaType:.audio)
        let reader = try AVAssetReader(asset:asset)
        var settings = MicPCM.settings
        settings[AVSampleRateKey] = 48000
        settings[AVNumberOfChannelsKey] = 1
        let output = AVAssetReaderAudioMixOutput(audioTracks:tracks,audioSettings:settings)
        output.audioMix = render.audio
        guard reader.canAdd(output) else { throw EditorEngine.fail("Editor regression: audio mix output") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorEngine.fail("Editor regression: audio read") }
        var peak:Float = 0
        while let sample = output.copyNextSampleBuffer() {
            let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            let values = try MicPCM.samples(sample)
            guard let format = CMSampleBufferGetFormatDescription(sample),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  asbd.mSampleRate > 0 else { throw EditorEngine.fail("Editor regression: invalid PCM format") }
            let channels = Int(asbd.mChannelsPerFrame)
            guard channels > 0 else { throw EditorEngine.fail("Editor regression: missing channels") }
            for (index,value) in values.enumerated() {
                let t = time+Double(index/channels)/asbd.mSampleRate
                if t >= start && t < end { peak = max(peak,abs(value)) }
            }
        }
        guard reader.status == .completed,!render.routing.failed else { throw reader.error ?? EditorEngine.fail("Editor regression: PCM tap failed") }
        return peak
    }

    private static func meterChecks() throws {
        let samples:[Float] = [0,-0.75,0.2,.nan,.infinity]
        let peak = samples.withUnsafeBufferPointer { VihvaterPCMPeak($0.baseAddress,$0.count) }
        try check(near(Double(peak),0.75),"PCM peak ignores nonfinite values")
        guard let meter = VihvaterPeakCreate() else { throw EditorEngine.fail("Editor regression: peak mailbox") }
        defer { VihvaterPeakDestroy(meter) }
        try check(VihvaterPeakTake(meter) == -1,"empty peak mailbox")
        VihvaterPeakPush(meter,0.25); VihvaterPeakPush(meter,0.8); VihvaterPeakPush(meter,0.4)
        try check(near(Double(VihvaterPeakTake(meter)),0.8),"peak mailbox keeps loudest buffer")
        try check(VihvaterPeakTake(meter) == -1,"peak read resets mailbox")
        VihvaterPeakPush(meter,0)
        try check(VihvaterPeakTake(meter) == 0,"silence is a valid measurement")
    }

    private static func layoutChecks() throws {
        let layout = EditorWorkspaceLayout(defaults:nil)
        for size in [CGSize(width:666,height:360),CGSize(width:1200,height:700),CGSize(width:2400,height:1200),CGSize(width:80,height:70)] {
            for fraction in [CGFloat(0),0.25,0.5,0.75,1] {
                let g = EditorWorkspaceGeometry(size:size,inspectorFraction:fraction,timelineFraction:fraction)
                try check(g.previewWidth >= 0 && g.inspectorWidth >= 0 && g.previewHeight >= 0 && g.timelineHeight >= 0,"nonnegative panels")
                try check(near(Double(g.previewWidth+g.inspectorWidth+EditorWorkspaceGeometry.divider),Double(size.width)),"horizontal layout fills workspace")
                try check(near(Double(g.previewHeight+g.timelineHeight+EditorWorkspaceGeometry.divider),Double(size.height)),"vertical layout fills workspace")
                if size.width >= 562 { try check(g.previewWidth >= 320 && g.inspectorWidth >= 232,"horizontal minima") }
                if size.height >= 308 { try check(g.previewHeight >= 170 && g.timelineHeight >= 128,"vertical minima") }
            }
        }
        let size = CGSize(width:1200,height:700)
        let original = layout.geometry(size)
        layout.resizeInspector(by:-100,in:size); layout.resizeTimeline(by:-80,in:size)
        let resized = layout.geometry(size)
        try check(near(Double(resized.inspectorWidth-original.inspectorWidth),100),"horizontal drag")
        try check(near(Double(resized.timelineHeight-original.timelineHeight),80),"vertical drag")
        layout.resizeInspector(by:-10000,in:size); layout.resizeTimeline(by:-10000,in:size)
        let maxed = layout.geometry(size)
        try check(near(Double(maxed.previewWidth),320) && near(Double(maxed.previewHeight),170),"drag clamp maximum")
        layout.resizeInspector(by:10000,in:size); layout.resizeTimeline(by:10000,in:size)
        let minned = layout.geometry(size)
        try check(near(Double(minned.inspectorWidth),232) && near(Double(minned.timelineHeight),128),"drag clamp minimum")
        layout.resetInspector(); layout.resetTimeline()
        try check(near(Double(layout.geometry(size).inspectorWidth),Double(original.inspectorWidth)) && near(Double(layout.geometry(size).timelineHeight),Double(original.timelineHeight)),"reset splits")
    }

    private static func makeTone(_ url: URL,amplitude:Double = 0.5) throws {
        let rate = 8000, frames = 8000
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf:text.utf8) }
        func short(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of:&v) { data.append(contentsOf:$0) } }
        func word(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of:&v) { data.append(contentsOf:$0) } }
        ascii("RIFF"); word(UInt32(36+frames*2)); ascii("WAVEfmt "); word(16)
        short(1); short(1); word(UInt32(rate)); word(UInt32(rate*2)); short(2); short(16)
        ascii("data"); word(UInt32(frames*2))
        for i in 0..<frames {
            let sample = i < frames/2 ? 0 : Int16(sin(Double(i)*2*Double.pi*440/Double(rate))*32767*amplitude)
            short(UInt16(bitPattern:sample))
        }
        try data.write(to:url)
    }

    private static func makeVideo(_ url:URL) async throws {
        let writer = try AVAssetWriter(outputURL:url,fileType:.mov)
        let input = AVAssetWriterInput(mediaType:.video,outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:320,AVVideoHeightKey:240
        ])
        guard writer.canAdd(input) else { throw EditorEngine.fail("Editor regression: test encoder unavailable") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? EditorEngine.fail("Editor regression: test writer") }
        writer.startSession(atSourceTime:.zero)
        var pixel: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault,320,240,kCVPixelFormatType_32BGRA,nil,&pixel) == kCVReturnSuccess,let pixel = pixel else {
            throw EditorEngine.fail("Editor regression: pixel buffer")
        }
        CVPixelBufferLockBaseAddress(pixel,[])
        if let base = CVPixelBufferGetBaseAddress(pixel) { memset(base,0,CVPixelBufferGetBytesPerRow(pixel)*240) }
        CVPixelBufferUnlockBaseAddress(pixel,[])
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:pixel,formatDescriptionOut:&format) == noErr,let format = format else {
            throw EditorEngine.fail("Editor regression: sample format")
        }
        for i in 0..<12 {
            var attempts = 0
            while !input.isReadyForMoreMediaData && writer.status == .writing && attempts < 300 {
                attempts += 1; try await Task.sleep(nanoseconds:10_000_000)
            }
            var timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:30),presentationTimeStamp:CMTime(value:Int64(i),timescale:30),decodeTimeStamp:.invalid)
            var sample: CMSampleBuffer?
            guard input.isReadyForMoreMediaData,
                  CMSampleBufferCreateReadyWithImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:pixel,formatDescription:format,sampleTiming:&timing,sampleBufferOut:&sample) == noErr,
                  let sample = sample,input.append(sample) else { throw writer.error ?? EditorEngine.fail("Editor regression: append test frame") }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime:CMTime(value:12,timescale:30))
        await withCheckedContinuation { (c:CheckedContinuation<Void,Never>) in writer.finishWriting { c.resume() } }
        guard writer.status == .completed else { throw writer.error ?? EditorEngine.fail("Editor regression: finalize test video") }
    }
}
