import AppKit
@preconcurrency import Metal
import QuartzCore

// CPU holds only compact input geometry and stroke metadata. Pixel storage,
// masking, glow, erasure, composition and history patches stay on the GPU.
struct MetalInkSegment {
    var a: SIMD4<Float>
    var b: SIMD4<Float>
    init(_ p:CGPoint,_ r:CGFloat,_ q:CGPoint,_ s:CGFloat) {
        a = SIMD4(Float(p.x),Float(p.y),Float(r),0)
        b = SIMD4(Float(q.x),Float(q.y),Float(s),0)
    }
}
final class MetalInkStroke {
    let color: SIMD4<Float>
    let tool: DrawingTool
    let width: CGFloat
    let ratio: CGFloat
    let effect: CGFloat
    let pressureAllowed: Bool
    var segments:[MetalInkSegment] = []
    var raw = CGPoint.zero
    var point = CGPoint.zero
    var lastRadius: CGFloat = 0
    var pressure: CGFloat = 0.5
    var usesPressure = false
    var timestamp: TimeInterval = 0
    var speed: CGFloat = 0
    let power: CGFloat
    let nearSigma: CGFloat
    let farSigma: CGFloat
    var padding: CGFloat { max(nearSigma,farSigma)*(tool == .eraser ? 4 : 3.5) }
    private(set) var affectedBounds=CGRect.null
    private func localPadding(radius:CGFloat) -> CGFloat {
        guard effect>0 else { return 0 }
        if tool == .eraser { return padding }
        let fraction=max(0,min(1,2*radius/width))
        let near=max(min(nearSigma,0.8),nearSigma*fraction)
        let far=max(min(farSigma,1.4),farSigma*fraction)
        return 3.5*max(near,far)
    }
    init(color:NSColor,tool:DrawingTool,width:CGFloat,bend:CGFloat,effect:CGFloat,pressureAllowed:Bool) {
        self.color = MetalInkRenderer.rgba(color)
        self.tool = tool; self.width = width
        self.ratio = tool == .eraser ? 1 : 1-0.78*max(0,min(1,bend))
        let amount=max(0,min(1,effect))
        self.effect=amount
        let strength=pow(amount,0.9)
        self.power=strength
        // Compact bright rim, restrained outer halo. These are maximum
        // sigmas; the shader further scales them by the local nib width.
        self.nearSigma=amount==0 ? 0 : (tool == .eraser ? min(48,width*0.5*strength) : min(12,width*(0.12+0.14*strength)))
        self.farSigma=tool == .inkBrush && amount>0 ? min(28,width*(0.25+0.38*strength)) : 0
        self.pressureAllowed = pressureAllowed
    }
    func add(from p:CGPoint,radius r:CGFloat,to q:CGPoint,radius s:CGFloat) {
        segments.append(MetalInkSegment(p,r,q,s))
        let margin=max(r,s)
        let rect=CGRect(x:min(p.x,q.x)-margin,y:min(p.y,q.y)-margin,
                        width:abs(p.x-q.x)+2*margin,height:abs(p.y-q.y)+2*margin)
        // Keep undo copies and commit scissor as small as the actual stroke.
        // Include the bilinear footprint of the half-resolution halo,
        // even on a non-Retina screen.
        let pad=localPadding(radius:margin)+4
        affectedBounds=affectedBounds.union(rect.insetBy(dx:-pad,dy:-pad))
    }
}

@MainActor
final class MetalInkRenderer {
    private struct StampUniforms {
        var surface: SIMD4<Float>
        var effect: SIMD4<Float>
        var strength: SIMD4<Float>
    }
    private struct CompositeUniforms {
        var color: SIMD4<Float>
        var paper: SIMD4<Float>
        var flags: SIMD4<Float>
        var activeRect: SIMD4<Float> = .zero
    }
    private struct Patch {
        let stroke: MetalInkStroke
        let texture: MTLTexture
        let rect: MTLRegion
        var bytes:Int { texture.width*texture.height*4 }
    }
    private final class Pipelines {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let coreStamp: MTLRenderPipelineState
        let haloStamp: MTLRenderPipelineState
        let clearCore: MTLRenderPipelineState
        let clearHalo: MTLRenderPipelineState
        let commit: MTLRenderPipelineState
        let erase: MTLRenderPipelineState
        let present: MTLRenderPipelineState
        let geometry: MTLRenderPipelineState
        init() throws {
            guard let device=MTLCreateSystemDefaultDevice(),let queue=device.makeCommandQueue() else {
                throw CaptureFailure.message("Для рисования Vihvater требуется Metal.")
            }
            self.device=device; self.queue=queue
            guard let url=Bundle.main.url(forResource:"Ink",withExtension:"metal") else {
                throw CaptureFailure.message("Шейдеры Metal не найдены в приложении.")
            }
            let library:MTLLibrary
            if let compiled=Bundle.main.url(forResource:"Ink",withExtension:"metallib") {
                library=try device.makeLibrary(URL:compiled)
            } else {
                let source=try String(contentsOf:url,encoding:.utf8)
                library=try device.makeLibrary(source:source,options:nil)
            }
            func pipeline(_ vertex:String,_ fragment:String,_ format:MTLPixelFormat,
                          blend:String = "") throws -> MTLRenderPipelineState {
                let d=MTLRenderPipelineDescriptor()
                d.vertexFunction=library.makeFunction(name:vertex)
                d.fragmentFunction=library.makeFunction(name:fragment)
                let c=d.colorAttachments[0]!
                c.pixelFormat=format
                if blend == "max" {
                    c.isBlendingEnabled=true
                    c.rgbBlendOperation = .max; c.alphaBlendOperation = .max
                    c.sourceRGBBlendFactor = .one; c.destinationRGBBlendFactor = .one
                    c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .one
                } else if !blend.isEmpty {
                    c.isBlendingEnabled=true
                    c.sourceRGBBlendFactor = blend == "erase" ? .zero : .one
                    c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    c.sourceAlphaBlendFactor = blend == "erase" ? .zero : .one
                    c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                return try device.makeRenderPipelineState(descriptor:d)
            }
            coreStamp=try pipeline("ink_stamp_vertex","ink_core_fragment",.r8Unorm,blend:"max")
            haloStamp=try pipeline("ink_stamp_vertex","ink_halo_fragment",.rg8Unorm,blend:"max")
            clearCore=try pipeline("ink_full_vertex","ink_clear_fragment",.r8Unorm)
            clearHalo=try pipeline("ink_full_vertex","ink_clear_fragment",.rg8Unorm)
            commit=try pipeline("ink_full_vertex","ink_commit_fragment",.rgba8Unorm,blend:"over")
            erase=try pipeline("ink_full_vertex","ink_commit_fragment",.rgba8Unorm,blend:"erase")
            present=try pipeline("ink_full_vertex","ink_present_fragment",.bgra8Unorm)
            geometry=try pipeline("ink_full_vertex","ink_geometry_fragment",.bgra8Unorm,blend:"over")
        }
    }
    private static var shared:Pipelines?
    private let gpu:Pipelines
    var device:MTLDevice { gpu.device }
    private var ink:MTLTexture?
    private var mask:MTLTexture?
    private var halo:MTLTexture?
    private var scale:CGFloat=0
    private var rendered:[MetalInkStroke]=[]
    private var maskStroke:MetalInkStroke?
    private var maskCount=0
    private var patches:[Patch]=[]
    private var patchBytes=0
    private let patchBudget=64*1024*1024
    init() throws {
        if let shared=Self.shared { gpu=shared }
        else { let new=try Pipelines(); Self.shared=new; gpu=new }
    }
    nonisolated static func rgba(_ color:NSColor) -> SIMD4<Float> {
        let c=color.usingColorSpace(.sRGB) ?? NSColor.white
        return SIMD4(Float(c.redComponent),Float(c.greenComponent),Float(c.blueComponent),Float(c.alphaComponent))
    }
    private func texture(_ w:Int,_ h:Int,format:MTLPixelFormat = .rgba8Unorm,render:Bool=true) -> MTLTexture? {
        let d=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:w,height:h,mipmapped:false)
        d.storageMode = .private
        d.usage=render ? [.renderTarget,.shaderRead] : [.shaderRead]
        return device.makeTexture(descriptor:d)
    }
    private func pass(_ target:MTLTexture,clear:Bool) -> MTLRenderPassDescriptor {
        let d=MTLRenderPassDescriptor()
        let c=d.colorAttachments[0]!
        c.texture=target; c.loadAction=clear ? .clear : .load
        c.storeAction = .store; c.clearColor=MTLClearColorMake(0,0,0,0)
        return d
    }
    private func clearTexture(_ target:MTLTexture,_ command:MTLCommandBuffer) {
        command.makeRenderCommandEncoder(descriptor:pass(target,clear:true))?.endEncoding()
    }
    private func ensureTextures(width:Int,height:Int,backing:CGFloat,command:MTLCommandBuffer) -> Bool {
        if let ink=ink,mask != nil,halo != nil,scale == backing,ink.width>=width,ink.height>=height { return true }
        // Block growth avoids churn during board resize. Never downsample
        // the drawable: preserve native Retina coverage.
        let sameScale=scale==backing
        let w=min(16384,max(width,sameScale ? ink?.width ?? 0 : 0))
        let h=min(16384,max(height,sameScale ? ink?.height ?? 0 : 0))
        guard w>=width,h>=height,
              let next=texture(w,h),let nextMask=texture(w,h,format:.r8Unorm),
              let nextHalo=texture(w/2,h/2,format:.rg8Unorm) else { return false }
        ink=next; mask=nextMask; halo=nextHalo; scale=backing
        rendered.removeAll(keepingCapacity:true)
        patches.removeAll(); patchBytes=0
        maskStroke=nil; maskCount=0
        clearTexture(next,command)
        clearTexture(nextMask,command)
        clearTexture(nextHalo,command)
        return true
    }
    private func region(for stroke:MetalInkStroke,in target:MTLTexture,factor:CGFloat? = nil) -> MTLRegion? {
        let rect=stroke.affectedBounds
        let pixelsPerPoint=factor ?? scale
        guard !rect.isNull,!rect.isEmpty else { return nil }
        let x=max(0,Int(floor(rect.minX*pixelsPerPoint)))
        let y=max(0,Int(floor(rect.minY*pixelsPerPoint)))
        let right=min(target.width,Int(ceil(rect.maxX*pixelsPerPoint)))
        let bottom=min(target.height,Int(ceil(rect.maxY*pixelsPerPoint)))
        guard right>x,bottom>y else { return nil }
        return MTLRegionMake2D(x,y,right-x,bottom-y)
    }
    private func clearMaskRegion(_ stroke:MetalInkStroke,target:MTLTexture,factor:CGFloat,
                                 pipeline:MTLRenderPipelineState,command:MTLCommandBuffer) {
        guard let rect=region(for:stroke,in:target,factor:factor) else { return }
        // Large gestures can be cleared more efficiently using a load
        // action instead of reading and overwriting almost every pixel.
        if rect.size.width*rect.size.height>=target.width*target.height/2 {
            clearTexture(target,command)
            return
        }
        guard let encoder=command.makeRenderCommandEncoder(descriptor:pass(target,clear:false)) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setScissorRect(MTLScissorRect(x:rect.origin.x,y:rect.origin.y,
            width:rect.size.width,height:rect.size.height))
        encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        encoder.endEncoding()
    }
    private func updateMask(_ stroke:MetalInkStroke,command:MTLCommandBuffer) {
        guard let mask=mask,let halo=halo else { return }
        let fresh=maskStroke !== stroke
        if fresh {
            if let previous=maskStroke {
                clearMaskRegion(previous,target:mask,factor:scale,pipeline:gpu.clearCore,command:command)
                if previous.effect>0 {
                    clearMaskRegion(previous,target:halo,factor:scale/2,pipeline:gpu.clearHalo,command:command)
                }
            }
            maskStroke=stroke; maskCount=0
        }
        guard fresh || maskCount<stroke.segments.count else { return }
        let power=Float(stroke.power)
        let erase=stroke.tool == .eraser
        let stride=MemoryLayout<MetalInkSegment>.stride
        func stamp(_ target:MTLTexture,scale factor:CGFloat,isHalo:Bool) {
            guard let encoder=command.makeRenderCommandEncoder(descriptor:pass(target,clear:false)) else { return }
            encoder.setRenderPipelineState(isHalo ? gpu.haloStamp : gpu.coreStamp)
            var u=StampUniforms(surface:SIMD4(Float(target.width),Float(target.height),Float(factor),0),
                effect:SIMD4(Float(stroke.ratio),Float(stroke.nearSigma),Float(stroke.farSigma),isHalo ? Float(stroke.padding) : 0),
                strength:SIMD4(erase ? power : power*0.54,erase ? 0 : power*0.28,
                               Float(stroke.width),erase ? 1:0))
            encoder.setVertexBytes(&u,length:MemoryLayout<StampUniforms>.stride,index:1)
            encoder.setFragmentBytes(&u,length:MemoryLayout<StampUniforms>.stride,index:1)
            stroke.segments.withUnsafeBufferPointer { buffer in
                guard let base=buffer.baseAddress else { return }
                var offset=maskCount
                while offset<buffer.count {
                    let count=min(128,buffer.count-offset)
                    encoder.setVertexBytes(base.advanced(by:offset),length:count*stride,index:0)
                    encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6,instanceCount:count)
                    offset+=count
                }
            }
            encoder.endEncoding()
        }
        // Native-resolution R8 core, half-resolution RG8 soft halo.
        // Broad glow shades one quarter as many pixels; edges stay crisp.
        stamp(mask,scale:scale,isHalo:false)
        if stroke.effect>0 { stamp(halo,scale:scale/2,isHalo:true) }
        maskCount=stroke.segments.count
    }
    private func savePatch(_ stroke:MetalInkStroke,region:MTLRegion,command:MTLCommandBuffer) {
        guard let ink=ink else { return }
        let w=region.size.width,h=region.size.height,bytes=w*h*4
        guard bytes<=patchBudget else { return }
        while !patches.isEmpty && (patchBytes+bytes>patchBudget || patches.count>=80) {
            patchBytes-=patches.removeFirst().bytes
        }
        guard let copy=texture(w,h,render:false),let blit=command.makeBlitCommandEncoder() else { return }
        blit.copy(from:ink,sourceSlice:0,sourceLevel:0,sourceOrigin:region.origin,sourceSize:region.size,
                  to:copy,destinationSlice:0,destinationLevel:0,destinationOrigin:MTLOrigin(x:0,y:0,z:0))
        blit.endEncoding()
        let patch=Patch(stroke:stroke,texture:copy,rect:region)
        patches.append(patch); patchBytes+=patch.bytes
    }
    private func commitStroke(_ stroke:MetalInkStroke,command:MTLCommandBuffer) {
        guard let ink=ink,let mask=mask,let halo=halo else { return }
        if let rect=region(for:stroke,in:ink) {
            updateMask(stroke,command:command)
            savePatch(stroke,region:rect,command:command)
            if let encoder=command.makeRenderCommandEncoder(descriptor:pass(ink,clear:false)) {
                encoder.setRenderPipelineState(stroke.tool == .eraser ? gpu.erase : gpu.commit)
                encoder.setScissorRect(MTLScissorRect(x:rect.origin.x,y:rect.origin.y,width:rect.size.width,height:rect.size.height))
                var u=CompositeUniforms(color:stroke.color,paper:.zero,flags:SIMD4(0,0,0,stroke.effect>0 ? 1:0))
                encoder.setFragmentTexture(mask,index:0)
                encoder.setFragmentTexture(halo,index:1)
                encoder.setFragmentBytes(&u,length:MemoryLayout<CompositeUniforms>.stride,index:0)
                encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
                encoder.endEncoding()
            }
        }
        rendered.append(stroke)
    }
    private func restoreLast(command:MTLCommandBuffer) -> Bool {
        guard let ink=ink,let stroke=rendered.last else { return false }
        if region(for:stroke,in:ink)==nil { rendered.removeLast(); return true }
        guard let patch=patches.last,patch.stroke === stroke,let blit=command.makeBlitCommandEncoder() else { return false }
        blit.copy(from:patch.texture,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),
                  sourceSize:patch.rect.size,to:ink,destinationSlice:0,destinationLevel:0,destinationOrigin:patch.rect.origin)
        blit.endEncoding()
        patchBytes-=patches.removeLast().bytes
        rendered.removeLast()
        return true
    }
    private func reconcile(_ strokes:[MetalInkStroke],command:MTLCommandBuffer) {
        guard let ink=ink else { return }
        var common=min(rendered.count,strokes.count)
        // Histories are prefix stacks with unique stroke identities.
        while common>0 && rendered[common-1] !== strokes[common-1] { common-=1 }
        if common==0 && rendered.count>1 {
            // New branch after clearing: discard old pixels once.
            clearTexture(ink,command)
            rendered.removeAll(keepingCapacity:true)
            patches.removeAll(); patchBytes=0
        }
        while rendered.count>common {
            if !restoreLast(command:command) {
                // Older actions can outlive the bounded GPU history.
                // Replay their retained geometry only on such an undo.
                clearTexture(ink,command)
                rendered.removeAll(keepingCapacity:true)
                patches.removeAll(); patchBytes=0
                common=0
                break
            }
        }
        if common<strokes.count {
            for index in common..<strokes.count { commitStroke(strokes[index],command:command) }
        }
    }
    func invalidateGPUCache() {
        ink=nil; mask=nil; halo=nil
        rendered.removeAll(keepingCapacity:true)
        patches.removeAll(); patchBytes=0
        maskStroke=nil; maskCount=0; scale=0
    }
    // Called only on the main thread. The queue retains textures until GPU
    // execution completes; no waitUntilCompleted and no CPU pixel readback.
    func draw(layer:CAMetalLayer,backing:CGFloat,strokes:[MetalInkStroke],active:MetalInkStroke?,
              hiddenHistory:Bool,paper:NSColor?,geometry:Bool,
              completed:@escaping @Sendable (Bool,Double)->Void) -> Bool {
        let width=Int(layer.drawableSize.width),height=Int(layer.drawableSize.height)
        guard width>0,height>0,width<=16384,height<=16384,
              let drawable=layer.nextDrawable(),let command=gpu.queue.makeCommandBuffer() else { return false }
        let roundedWidth=min(16384,((width+255)/256)*256)
        let roundedHeight=min(16384,((height+255)/256)*256)
        guard ensureTextures(width:roundedWidth,height:roundedHeight,backing:backing,command:command),
              let ink=ink,let mask=mask,let halo=halo else { return false }
        reconcile(strokes,command:command)
        if let active=active { updateMask(active,command:command) }
        let d=pass(drawable.texture,clear:false)
        // The fullscreen triangle covers the entire drawable.
        d.colorAttachments[0].loadAction = .dontCare
        guard let encoder=command.makeRenderCommandEncoder(descriptor:d) else { return false }
        encoder.setRenderPipelineState(gpu.present)
        let background=Self.rgba(paper ?? NSColor.black.withAlphaComponent(0.01))
        let activeRegion=active.flatMap { region(for:$0,in:ink) }
        let activeRect:SIMD4<Float>
        if let rect=activeRegion {
            activeRect=SIMD4(Float(rect.origin.x),Float(rect.origin.y),
                             Float(rect.origin.x+rect.size.width),Float(rect.origin.y+rect.size.height))
        } else { activeRect = .zero }
        var u=CompositeUniforms(color:active?.color ?? .zero,
            paper:SIMD4(background.x*background.w,background.y*background.w,background.z*background.w,background.w),
            flags:SIMD4(hiddenHistory ? 0:1,activeRegion == nil ? 0:1,active?.tool == .eraser ? 1:0,(active?.effect ?? 0)>0 ? 1:0),
            activeRect:activeRect)
        encoder.setFragmentTexture(ink,index:0); encoder.setFragmentTexture(mask,index:1)
        encoder.setFragmentTexture(halo,index:2)
        encoder.setFragmentBytes(&u,length:MemoryLayout<CompositeUniforms>.stride,index:0)
        encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        if geometry {
            encoder.setRenderPipelineState(gpu.geometry)
            var viewport=SIMD4(Float(width),Float(height),Float(backing),0)
            encoder.setFragmentBytes(&viewport,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
            encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        }
        encoder.endEncoding()
        command.present(drawable)
        command.addCompletedHandler { buffer in
            if buffer.status == .error {
                NSLog("Vihvater Metal command failed: %@",buffer.error?.localizedDescription ?? "unknown error")
            }
            let elapsed=max(0,buffer.gpuEndTime-buffer.gpuStartTime)*1000
            completed(buffer.status == .completed,elapsed)
        }
        command.commit()
        return true
    }
}
