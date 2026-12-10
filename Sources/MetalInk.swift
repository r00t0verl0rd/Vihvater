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
// Values are snapshotted at mouseDown, so changing a control never
// changes a completed stroke or its undo/redo geometry.
struct CalligraphySettings {
    var angle:CGFloat = -45
    var sensitivity:CGFloat = 1
    var minimumWidth:CGFloat = 0.025
    var taper:CGFloat = 0.76
    var smoothing:CGFloat = 0.85
    static let standard=CalligraphySettings()
    // Time-based rather than per-event smoothing, so tablet and mouse
    // sampling rates do not change the feel. The default retains the
    // previous 48 ms time constant, including the ink-like release tail.
    func positionWeight(dt:TimeInterval)->CGFloat {
        let amount=max(0,min(1,smoothing))
        guard amount>0 else { return 1 }
        let tau=0.006+0.058*Double(amount*amount)
        return CGFloat(1-exp(-max(0,dt)/tau))
    }
    func pressureRadius(width:CGFloat,pressure:CGFloat,speed:CGFloat)->CGFloat {
        let p=max(0,min(1,pressure))
        let exponent=1.65-1.25*max(0,min(1,sensitivity))
        let floor=max(0,min(0.5,minimumWidth))
        let velocity=0.67+0.33/(1+max(0,speed)/850)
        return max(0.12,width*(floor+(1-floor)*pow(p,exponent))*velocity/2)
    }
    func taperFactor(_ distanceFraction:CGFloat)->CGFloat {
        let t=max(0,min(1,distanceFraction))
        let amount=max(0,min(1,taper))
        return 1-amount+amount*t*t*(3-2*t)
    }
}
struct MetalInkSample {
    var point:CGPoint
    var radius:CGFloat
}
final class MetalInkStroke {
    let color: SIMD4<Float>
    let tool: DrawingTool
    let width: CGFloat
    let ratio: CGFloat
    let effect: CGFloat
    let pressureAllowed: Bool
    let calligraphy:CalligraphySettings
    let orientation:SIMD2<Float>
    private(set) var stable:[MetalInkSegment]=[]
    private(set) var tail:[MetalInkSegment]=[]
    var samples:[MetalInkSample]=[]
    private(set) var committedCount=0
    private(set) var stableBounds=CGRect.null
    private(set) var tailBounds=CGRect.null
    private(set) var revision=0
    var curvePending=false
    var raw=CGPoint.zero
    var point=CGPoint.zero
    var lastRadius:CGFloat=0
    var pressure:CGFloat=0.5
    var usesPressure=false
    var timestamp:TimeInterval=0
    var speed:CGFloat=0
    let power:CGFloat
    let nearSigma:CGFloat
    let farSigma:CGFloat
    // Restore the pre-Metal shadow scales. CGContext's blur-radius
    // convention is not identical to Gaussian sigma; use half the old
    // radius as the initial Gaussian calibration.
    var hasGlow:Bool { tool == .inkBrush && effect>0 }
    var eraserFeather:CGFloat { tool == .eraser ? effect : 0 }
    var padding:CGFloat { hasGlow ? max(nearSigma,farSigma)*3.5+8 : 3 }
    var coreBounds:CGRect { stableBounds.union(tailBounds) }
    var affectedBounds:CGRect {
        coreBounds.isNull ? .null : coreBounds.insetBy(dx:-padding,dy:-padding)
    }
    var glowWeights:SIMD4<Float> {
        SIMD4(Float(min(1,power*1.1)),Float(min(1,power*1.25)),0,0)
    }
    init(color:NSColor,tool:DrawingTool,width:CGFloat,bend:CGFloat,effect:CGFloat,pressureAllowed:Bool,
         calligraphy:CalligraphySettings = .standard) {
        self.color=MetalInkRenderer.rgba(color)
        self.tool=tool; self.width=width
        self.ratio=tool == .eraser ? 1 : 1-0.78*max(0,min(1,bend))
        self.calligraphy=calligraphy
        let radians=Double(calligraphy.angle)*Double.pi/180
        self.orientation=SIMD2(Float(cos(radians)),Float(sin(radians)))
        let amount=max(0,min(1,effect))
        self.effect=amount
        let strength=pow(amount,0.9)
        self.power=strength
        self.nearSigma=tool == .inkBrush && amount>0
            ? 0.5*max(0.5,min(32,width*(0.35+0.55*strength))) : 0
        self.farSigma=tool == .inkBrush && amount>0
            ? 0.5*max(0.5,min(72,width*(0.45+2.1*strength))) : 0
        self.pressureAllowed=pressureAllowed
    }
    static func bounds(of segment:MetalInkSegment)->CGRect {
        let a=segment.a,b=segment.b
        let r=CGFloat(max(a.z,b.z))
        return CGRect(x:CGFloat(min(a.x,b.x))-r,y:CGFloat(min(a.y,b.y))-r,
            width:CGFloat(abs(a.x-b.x))+2*r,height:CGFloat(abs(a.y-b.y))+2*r)
    }
    // Eraser remains an immediate, unsmoothed swept circle.
    func add(from p:CGPoint,radius r:CGFloat,to q:CGPoint,radius s:CGFloat) {
        let segment=MetalInkSegment(p,r,q,s)
        stable.append(segment)
        stableBounds=stableBounds.union(Self.bounds(of:segment))
        revision+=1
    }
    private func distance(_ a:CGPoint,_ b:CGPoint)->CGFloat { hypot(b.x-a.x,b.y-a.y) }
    // Local spatial smoothing of the filtered centerline. Distance
    // weighting prevents sparse points from pulling a nearby point too
    // far. Endpoints are never shifted. The two provisional intervals
    // provide the lookahead needed for a stable committed prefix.
    private func center(at index:Int)->CGPoint {
        let b=samples[index].point
        guard calligraphy.smoothing>0,index>0,index<samples.count-1 else { return b }
        let a=samples[index-1].point,c=samples[index+1].point
        let h0=distance(a,b),h1=distance(b,c)
        guard h0>0.001,h1>0.001 else { return b }
        let t=h0/(h0+h1)
        let chord=CGPoint(x:a.x+(c.x-a.x)*t,y:a.y+(c.y-a.y)*t)
        // Do not round away intentional cusps; concentrate the filter
        // on the shallow direction changes typical of hand-drawn arcs.
        let cosine=((b.x-a.x)*(c.x-b.x)+(b.y-a.y)*(c.y-b.y))/(h0*h1)
        let corner=max(0,min(1,(cosine+0.2)/1.2))
        let weight=0.48*calligraphy.smoothing*corner
        return CGPoint(x:b.x+(chord.x-b.x)*weight,y:b.y+(chord.y-b.y)*weight)
    }
    private func tangent(_ a:CGPoint,_ b:CGPoint,_ c:CGPoint)->CGPoint {
        let h0=distance(a,b),h1=distance(b,c)
        if h0<0.001 { return h1>0.001 ? CGPoint(x:(c.x-b.x)/h1,y:(c.y-b.y)/h1) : .zero }
        if h1<0.001 { return CGPoint(x:(b.x-a.x)/h0,y:(b.y-a.y)/h0) }
        let ux=(b.x-a.x)/h0,uy=(b.y-a.y)/h0
        let vx=(c.x-b.x)/h1,vy=(c.y-b.y)/h1
        return CGPoint(x:(ux+vx)/2,y:(uy+vy)/2)
    }
    // Shape-preserving radius slopes (weighted harmonic mean).
    // Equal adjacent slopes give a continuous thickness derivative;
    // a local maximum/minimum has zero slope, avoiding overshoot.
    private func radiusSlope(at index:Int)->CGFloat {
        guard index>0,index<samples.count-1 else { return 0 }
        let a=samples[index-1],b=samples[index],c=samples[index+1]
        let h0=distance(a.point,b.point),h1=distance(b.point,c.point)
        guard h0>0.001,h1>0.001 else { return 0 }
        let d0=(b.radius-a.radius)/h0,d1=(c.radius-b.radius)/h1
        guard d0*d1>0 else { return 0 }
        let w0=2*h1+h0,w1=h1+2*h0
        return (w0+w1)/(w0/d0+w1/d1)
    }
    // Cubic centerline with a screen-space error bound. A straight,
    // constant-width interval is a single exact swept nib; a bend is
    // subdivided only as far as the chord-error and radius-error require.
    private func segment(_ index:Int,into output:inout [MetalInkSegment]) {
        let a=samples[index],b=samples[index+1]
        let p0=center(at:index),p3=center(at:index+1)
        let d=distance(p0,p3)
        if d<0.001 {
            output.append(MetalInkSegment(p0,a.radius,p3,b.radius))
            return
        }
        let amount=max(0,min(1,calligraphy.smoothing))
        let chord=CGPoint(x:(p3.x-p0.x)/d,y:(p3.y-p0.y)/d)
        let t0=amount>0 ? tangent(center(at:max(0,index-1)),p0,p3) : chord
        let t1=amount>0 ? tangent(p0,p3,center(at:min(samples.count-1,index+2))) : chord
        let k=d/3
        let c1=CGPoint(x:p0.x+t0.x*k,y:p0.y+t0.y*k)
        let c2=CGPoint(x:p3.x-t1.x*k,y:p3.y-t1.y*k)
        // Bound the deviation of a cubic from its piecewise linear
        // interpolation using max |P''|/(8*n*n). Tighten for thin nibs.
        let acceleration0=hypot(p0.x-2*c1.x+c2.x,p0.y-2*c1.y+c2.y)
        let acceleration1=hypot(c1.x-2*c2.x+p3.x,c1.y-2*c2.y+p3.y)
        let nibWidth=min(a.radius,b.radius)*ratio*2
        let tolerance=max(0.035,min(0.14-0.065*amount,nibWidth*0.12))
        let geometrySteps=sqrt(0.75*max(acceleration0,acceleration1)/tolerance)
        let m0=radiusSlope(at:index)*d,m1=radiusSlope(at:index+1)*d
        let dr=b.radius-a.radius
        let radiusA=m0+m1-2*dr
        let radiusB=3*dr-2*m0-m1
        let radiusAcceleration=max(abs(2*radiusB),abs(6*radiusA+2*radiusB))
        let radiusSteps=sqrt(radiusAcceleration/(8*tolerance))
        let steps=max(1,min(512,Int(ceil(max(geometrySteps,radiusSteps)))))
        // Horner form uses fewer multiplies than Bernstein evaluation.
        let x1=3*(c1.x-p0.x),y1=3*(c1.y-p0.y)
        let x2=3*(c2.x-c1.x)-x1,y2=3*(c2.y-c1.y)-y1
        let x3=p3.x-p0.x-x1-x2,y3=p3.y-p0.y-y1-y2
        var last=p0,lastR=a.radius
        for j in 1...steps {
            let t=CGFloat(j)/CGFloat(steps)
            let p=j==steps ? p3 : CGPoint(x:((x3*t+x2)*t+x1)*t+p0.x,
                                         y:((y3*t+y2)*t+y1)*t+p0.y)
            let value=((radiusA*t+radiusB)*t+m0)*t+a.radius
            let radius=j==steps ? b.radius : max(min(a.radius,b.radius),min(max(a.radius,b.radius),value))
            output.append(MetalInkSegment(last,lastR,p,radius))
            last=p; lastR=radius
        }
    }

    // Original two-segment provisional tail. The stable prefix is never
    // modified, so the GPU can upload it incrementally. The provisional
    // tail can be erased/replaced without leaving a ghost at its old position.
    func rebuildTail(finished:Bool=false) {
        curvePending=false
        let count=samples.count
        let limit=finished ? max(0,count-1) : max(0,count-3)
        if committedCount<limit {
            var added:[MetalInkSegment]=[]
            for index in committedCount..<limit { segment(index,into:&added) }
            for item in added { stableBounds=stableBounds.union(Self.bounds(of:item)) }
            stable.append(contentsOf:added)
            committedCount=limit
        }
        // Reuse provisional storage instead of allocating a new array
        // on each input event.
        var next:[MetalInkSegment]=[]
        swap(&next,&tail)
        next.removeAll(keepingCapacity:true)
        if count==1,let first=samples.first {
            next.append(MetalInkSegment(first.point,first.radius,first.point,first.radius))
        } else if committedCount<count-1 {
            for index in committedCount..<(count-1) { segment(index,into:&next) }
        }
        tailBounds=next.reduce(CGRect.null) { $0.union(Self.bounds(of:$1)) }
        swap(&next,&tail)
        revision+=1
    }
}

// Keep committed strokes in high precision; only the drawable is 8-bit.
private enum InkStorage {
    static let format:MTLPixelFormat = .rgba16Float
    static let bytesPerPixel=8
}

@MainActor
final class MetalInkRenderer {
    private struct StampUniforms {
        var surface:SIMD4<Float>
        var orientation:SIMD4<Float>
    }
    private struct BlurUniforms {
        var rect:SIMD4<UInt32>
        var weights:SIMD4<Float>
    }
    private struct Gaussian {
        let taps:[SIMD4<Float>]
        let weights:SIMD4<Float>
        let radius:Int
        init(near:CGFloat,far:CGFloat,scale:CGFloat) {
            func kernel(_ sigma:CGFloat)->(Float,[(Float,Float)],Int) {
                guard sigma>0 else { return (0,[],0) }
                let s=max(0.15,Double(sigma*scale))
                let radius=max(1,Int(ceil(3.5*s)))
                let raw=(0...radius).map { exp(-0.5*pow(Double($0)/s,2)) }
                let norm=raw[0]+2*raw.dropFirst().reduce(0,+)
                var pairs:[(Float,Float)]=[]
                for j in stride(from:1,through:radius,by:2) {
                    let a=raw[j]/norm,b=j<radius ? raw[j+1]/norm : 0
                    let weight=a+b
                    if weight>0 { pairs.append((Float(Double(j)+b/weight),Float(weight))) }
                }
                return (Float(raw[0]/norm),pairs,radius)
            }
            let a=kernel(near),b=kernel(far)
            let count=max(a.1.count,b.1.count)
            var values:[SIMD4<Float>]=[]
            for k in 0..<count {
                let x=k<a.1.count ? a.1[k] : (Float(0),Float(0))
                let y=k<b.1.count ? b.1[k] : (Float(0),Float(0))
                values.append(SIMD4(x.0,x.1,y.0,y.1))
            }
            taps=values
            weights=SIMD4(a.0,b.0,Float(count),0)
            radius=max(a.2,b.2)
        }
    }
    private struct CompositeUniforms {
        var color: SIMD4<Float>
        var paper: SIMD4<Float>
        var flags: SIMD4<Float>
        var activeRect: SIMD4<Float> = .zero
        var glow:SIMD4<Float> = .zero
    }
    private struct Patch {
        let stroke: MetalInkStroke
        let texture: MTLTexture
        let rect: MTLRegion
        var bytes:Int { texture.width*texture.height*InkStorage.bytesPerPixel }
    }
    private final class Pipelines {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let coreStamp: MTLRenderPipelineState
        let downsample:MTLComputePipelineState
        let blurHorizontal:MTLComputePipelineState
        let blurVertical:MTLComputePipelineState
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
            guard let reduce=library.makeFunction(name:"ink_downsample"),
                  let horizontal=library.makeFunction(name:"ink_blur_horizontal"),
                  let vertical=library.makeFunction(name:"ink_blur_vertical") else {
                throw CaptureFailure.message("Шейдеры размытия Metal недоступны.")
            }
            downsample=try device.makeComputePipelineState(function:reduce)
            blurHorizontal=try device.makeComputePipelineState(function:horizontal)
            blurVertical=try device.makeComputePipelineState(function:vertical)
            commit=try pipeline("ink_full_vertex","ink_commit_fragment",InkStorage.format,blend:"over")
            erase=try pipeline("ink_full_vertex","ink_commit_fragment",InkStorage.format,blend:"erase")
            present=try pipeline("ink_full_vertex","ink_present_fragment",.bgra8Unorm)
            geometry=try pipeline("ink_full_vertex","ink_geometry_fragment",.bgra8Unorm,blend:"over")
        }
    }
    private static var shared:Pipelines?
    private let gpu:Pipelines
    var device:MTLDevice { gpu.device }
    private var ink:MTLTexture?
    private var stableMask:MTLTexture?
    private var mask:MTLTexture?
    private var halo:MTLTexture?
    private var scratch:MTLTexture?
    private var reducedMask:MTLTexture?
    private var scale:CGFloat=0
    private var rendered:[MetalInkStroke]=[]
    private var maskStroke:MetalInkStroke?
    private var maskCount=0
    private var maskRevision = -1
    private var previousTail=CGRect.null
    private var gaussian:Gaussian?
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
    private func texture(_ w:Int,_ h:Int,format:MTLPixelFormat = InkStorage.format,render:Bool=true,compute:Bool=false) -> MTLTexture? {
        let d=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:w,height:h,mipmapped:false)
        d.storageMode = .private
        d.usage=render ? [.renderTarget,.shaderRead] : [.shaderRead]
        if compute { d.usage.insert(.shaderWrite) }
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
        if let ink=ink,stableMask != nil,mask != nil,halo != nil,scratch != nil,reducedMask != nil,scale == backing,ink.width>=width,ink.height>=height { return true }
        // Block growth avoids churn during board resize. Never downsample
        // the drawable: preserve native Retina coverage.
        let sameScale=scale==backing
        let w=min(16384,max(width,sameScale ? ink?.width ?? 0 : 0))
        let h=min(16384,max(height,sameScale ? ink?.height ?? 0 : 0))
        guard w>=width,h>=height,
              let next=texture(w,h),let nextStable=texture(w,h,format:.r8Unorm),
              let nextMask=texture(w,h,format:.r8Unorm),
              let nextHalo=texture(w/2,h/2,format:.rg16Float,compute:true),
              let nextScratch=texture(w/2,h/2,format:.rg16Float,render:false,compute:true),
              let nextReduced=texture(w/2,h/2,format:.r16Float,compute:true) else { return false }
        ink=next; stableMask=nextStable; mask=nextMask; halo=nextHalo
        scratch=nextScratch; reducedMask=nextReduced; scale=backing
        rendered.removeAll(keepingCapacity:true)
        patches.removeAll(); patchBytes=0
        maskStroke=nil; maskCount=0; maskRevision = -1
        previousTail = .null; gaussian=nil
        clearTexture(next,command)
        return true
    }
    private func region(for stroke:MetalInkStroke,in target:MTLTexture,factor:CGFloat? = nil) -> MTLRegion? {
        return pixelRegion(stroke.affectedBounds,in:target,factor:factor ?? scale)
    }
    private func pixelRegion(_ rect:CGRect,in target:MTLTexture,factor pixelsPerPoint:CGFloat)->MTLRegion? {
        guard !rect.isNull,!rect.isEmpty else { return nil }
        let x=max(0,Int(floor(rect.minX*pixelsPerPoint)))
        let y=max(0,Int(floor(rect.minY*pixelsPerPoint)))
        let right=min(target.width,Int(ceil(rect.maxX*pixelsPerPoint)))
        let bottom=min(target.height,Int(ceil(rect.maxY*pixelsPerPoint)))
        guard right>x,bottom>y else { return nil }
        return MTLRegionMake2D(x,y,right-x,bottom-y)
    }
    private func stamp(_ segments:[MetalInkSegment],start:Int,target:MTLTexture,
                       stroke:MetalInkStroke,command:MTLCommandBuffer) {
        guard start<segments.count,
              let encoder=command.makeRenderCommandEncoder(descriptor:pass(target,clear:false)) else { return }
        encoder.setRenderPipelineState(gpu.coreStamp)
        var u=StampUniforms(surface:SIMD4(Float(target.width),Float(target.height),Float(scale),Float(stroke.ratio)),
            orientation:SIMD4(stroke.orientation.x,stroke.orientation.y,Float(stroke.eraserFeather),0))
        encoder.setVertexBytes(&u,length:MemoryLayout<StampUniforms>.stride,index:1)
        encoder.setFragmentBytes(&u,length:MemoryLayout<StampUniforms>.stride,index:1)
        let stride=MemoryLayout<MetalInkSegment>.stride
        segments.withUnsafeBufferPointer { buffer in
            guard let base=buffer.baseAddress else { return }
            var offset=start
            while offset<buffer.count {
                let count=min(128,buffer.count-offset)
                encoder.setVertexBytes(base.advanced(by:offset),length:count*stride,index:0)
                encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6,instanceCount:count)
                offset+=count
            }
        }
        encoder.endEncoding()
    }
    private func blur(_ dirty:CGRect,stroke:MetalInkStroke,command:MTLCommandBuffer) {
        guard stroke.hasGlow,let core=mask,let halo=halo,let scratch=scratch,let reduced=reducedMask,
              let kernel=gaussian,!kernel.taps.isEmpty,
              let changed=pixelRegion(dirty,in:reduced,factor:scale/2),
              let output=pixelRegion(dirty.insetBy(dx:-stroke.padding,dy:-stroke.padding),in:halo,factor:scale/2) else { return }
        // The intermediate horizontal pass needs the full vertical
        // convolution support around the output rectangle, not the
        // entire canvas. Clamp to the texture; the sampler treats
        // pixels beyond its boundary as transparent.
        let margin=kernel.radius+2
        let top=max(0,output.origin.y-margin)
        let bottom=min(halo.height,output.origin.y+output.size.height+margin)
        let horizontal=MTLRegionMake2D(output.origin.x,top,output.size.width,bottom-top)
        func run(_ pipeline:MTLComputePipelineState,_ source:MTLTexture,_ destination:MTLTexture,
                 _ rect:MTLRegion,withTaps:Bool=true) {
            guard let encoder=command.makeComputeCommandEncoder() else { return }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(source,index:0); encoder.setTexture(destination,index:1)
            var u=BlurUniforms(rect:SIMD4(UInt32(rect.origin.x),UInt32(rect.origin.y),
                UInt32(rect.size.width),UInt32(rect.size.height)),weights:kernel.weights)
            encoder.setBytes(&u,length:MemoryLayout<BlurUniforms>.stride,index:0)
            if withTaps {
                kernel.taps.withUnsafeBufferPointer { buffer in
                    if let base=buffer.baseAddress {
                        encoder.setBytes(base,length:buffer.count*MemoryLayout<SIMD4<Float>>.stride,index:1)
                    }
                }
            }
            let threads=MTLSize(width:8,height:8,depth:1)
            encoder.dispatchThreadgroups(MTLSize(width:(rect.size.width+7)/8,height:(rect.size.height+7)/8,depth:1),
                                        threadsPerThreadgroup:threads)
            encoder.endEncoding()
        }
        run(gpu.downsample,core,reduced,changed,withTaps:false)
        run(gpu.blurHorizontal,reduced,scratch,horizontal)
        run(gpu.blurVertical,scratch,halo,output)
    }
    private func updateMask(_ stroke:MetalInkStroke,command:MTLCommandBuffer) {
        guard let stableMask=stableMask,let mask=mask,let halo=halo,let reduced=reducedMask else { return }
        let fresh=maskStroke !== stroke
        if !fresh && maskRevision==stroke.revision { return }
        if fresh {
            // Fast clear once per gesture. Old halo data cannot leak
            // into blank corners of the new gesture's bounding box.
            if stroke.tool != .eraser { clearTexture(stableMask,command) }
            clearTexture(mask,command)
            if stroke.hasGlow {
                clearTexture(halo,command)
                clearTexture(reduced,command)
            }
            maskStroke=stroke; maskCount=0; previousTail = .null
            gaussian=stroke.hasGlow ? Gaussian(near:stroke.nearSigma,far:stroke.farSigma,scale:scale/2) : nil
        }
        if stroke.tool == .eraser {
            stamp(stroke.stable,start:maskCount,target:mask,stroke:stroke,command:command)
            maskCount=stroke.stable.count
            maskRevision=stroke.revision
            return
        }
        var dirty=previousTail.union(stroke.tailBounds)
        if maskCount<stroke.stable.count {
            for index in maskCount..<stroke.stable.count {
                dirty=dirty.union(MetalInkStroke.bounds(of:stroke.stable[index]))
            }
            stamp(stroke.stable,start:maskCount,target:stableMask,stroke:stroke,command:command)
        }
        // Restore only the old/new provisional tail area from the stable
        // prefix, then rasterize the replacement tail. MAX blending
        // creates a single coverage mask with round, seamless joins.
        if !dirty.isNull,let rect=pixelRegion(dirty.insetBy(dx:-3,dy:-3),in:mask,factor:scale),
           let blit=command.makeBlitCommandEncoder() {
            blit.copy(from:stableMask,sourceSlice:0,sourceLevel:0,sourceOrigin:rect.origin,sourceSize:rect.size,
                to:mask,destinationSlice:0,destinationLevel:0,destinationOrigin:rect.origin)
            blit.endEncoding()
            stamp(stroke.tail,start:0,target:mask,stroke:stroke,command:command)
            if stroke.hasGlow { blur(dirty.insetBy(dx:-3,dy:-3),stroke:stroke,command:command) }
        }
        maskCount=stroke.stable.count
        previousTail=stroke.tailBounds
        maskRevision=stroke.revision
    }
    private func savePatch(_ stroke:MetalInkStroke,region:MTLRegion,command:MTLCommandBuffer) {
        guard let ink=ink else { return }
        let w=region.size.width,h=region.size.height,bytes=w*h*InkStorage.bytesPerPixel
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
                var u=CompositeUniforms(color:stroke.color,paper:.zero,flags:SIMD4(0,0,0,stroke.hasGlow ? 1:0),glow:stroke.glowWeights)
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
        ink=nil; stableMask=nil; mask=nil; halo=nil; scratch=nil; reducedMask=nil
        rendered.removeAll(keepingCapacity:true)
        patches.removeAll(); patchBytes=0
        maskStroke=nil; maskCount=0; maskRevision = -1
        previousTail = .null; gaussian=nil; scale=0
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
            flags:SIMD4(hiddenHistory ? 0:1,activeRegion == nil ? 0:1,active?.tool == .eraser ? 1:0,active?.hasGlow == true ? 1:0),
            activeRect:activeRect,glow:active?.glowWeights ?? .zero)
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
    // Regression test entry point, used by CI and by --test-ink on a
    // real Mac. Only the test reads pixels back or waits for GPU work.
    static func runSelfTests() throws {
        func check(_ condition:Bool,_ message:String) throws {
            if !condition { throw CaptureFailure.message("Ink regression: "+message) }
        }
        let curve=MetalInkStroke(color:.white,tool:.inkBrush,width:12,bend:0,effect:0.6,pressureAllowed:true)
        for point in [CGPoint(x:20,y:80),CGPoint(x:60,y:30),CGPoint(x:120,y:20)] {
            curve.samples.append(MetalInkSample(point:point,radius:6))
            curve.rebuildTail()
        }
        try check(curve.stable.isEmpty && curve.tail.count>2,"initial cubic tail")
        curve.samples.append(MetalInkSample(point:CGPoint(x:180,y:60),radius:4))
        curve.rebuildTail()
        let prefix=curve.stable
        try check(curve.committedCount==1 && !prefix.isEmpty,"stable prefix")
        // The middle curved interval should contain positions off its
        // straight chord: interpolating only line segments must fail.
        let chordA=SIMD2<Float>(60,30),chordB=SIMD2<Float>(120,20)
        let chord=chordB-chordA
        let curved=curve.tail.contains { segment in
            let q=SIMD2<Float>(segment.b.x,segment.b.y)
            let v=q-chordA
            return q.x>65 && q.x<115 && abs(v.x*chord.y-v.y*chord.x)>40
        }
        try check(curved,"cubic interpolation must bend between sparse input points")
        curve.samples.append(MetalInkSample(point:CGPoint(x:195,y:105),radius:1))
        curve.rebuildTail()
        curve.rebuildTail(finished:true)
        try check(curve.tail.isEmpty && curve.committedCount==4,"finished tail")
        try check(zip(prefix,curve.stable).allSatisfy { pair in pair.0.a==pair.1.a && pair.0.b==pair.1.b },
                  "committed segments must not move")
        let last=curve.stable.last?.b
        try check(last?.x==195 && last?.y==105 && last?.z==1,"endpoint and pressure")
        let standard=CalligraphySettings.standard
        var unfiltered=standard; unfiltered.smoothing=0
        var maximum=standard; maximum.smoothing=1
        try check(unfiltered.positionWeight(dt:1.0/60)==1 &&
                  maximum.positionWeight(dt:1.0/60)<standard.positionWeight(dt:1.0/60),
                  "adjustable time-based smoothing")
        let straight=MetalInkStroke(color:.white,tool:.inkBrush,width:10,bend:0,effect:0,pressureAllowed:false)
        straight.samples=[MetalInkSample(point:CGPoint(x:10,y:20),radius:5),
                          MetalInkSample(point:CGPoint(x:210,y:20),radius:5)]
        straight.rebuildTail(finished:true)
        try check(straight.stable.count==1 && straight.tail.isEmpty,"straight constant-width stroke uses one segment")
        let rawCurve=MetalInkStroke(color:.white,tool:.inkBrush,width:10,bend:0,effect:0,pressureAllowed:false,calligraphy:unfiltered)
        rawCurve.samples=[MetalInkSample(point:CGPoint(x:0,y:0),radius:5),
                          MetalInkSample(point:CGPoint(x:40,y:20),radius:5),
                          MetalInkSample(point:CGPoint(x:80,y:0),radius:5)]
        rawCurve.rebuildTail(finished:true)
        try check(rawCurve.stable.count==2,"zero smoothing preserves polygonal input")
        var soft=standard; soft.sensitivity=0
        let highResponse=standard.pressureRadius(width:20,pressure:0.25,speed:0)
        let lowResponse=soft.pressureRadius(width:20,pressure:0.25,speed:0)
        try check(highResponse > lowResponse,"pressure sensitivity")
        var untapered=standard; untapered.taper=0
        try check(abs(standard.taperFactor(0)-0.24)<0.00001 && untapered.taperFactor(0)==1,"adjustable taper")
        var upright=standard; upright.angle=90
        let tilted=MetalInkStroke(color:.white,tool:.inkBrush,width:12,bend:1,effect:0,pressureAllowed:true,calligraphy:upright)
        try check(abs(tilted.orientation.x)<0.00001 && abs(tilted.orientation.y-1)<0.00001,"nib orientation")
        for (x,radius) in [(20.0,2.0),(70.0,3.0),(120.0,5.0),(170.0,6.0)] {
            tilted.samples.append(MetalInkSample(point:CGPoint(x:x,y:150),radius:CGFloat(radius)))
            tilted.rebuildTail()
        }
        tilted.rebuildTail(finished:true)
        try check(tilted.stable.allSatisfy { $0.a.z >= 2 && $0.b.z <= 6 && $0.b.z >= $0.a.z },
                  "monotone radius interpolation")
        let g=Gaussian(near:5,far:16,scale:1)
        let near=g.weights.x+2*g.taps.reduce(Float(0)) { $0+$1.y }
        let far=g.weights.y+2*g.taps.reduce(Float(0)) { $0+$1.w }
        try check(abs(near-1)<0.00001 && abs(far-1)<0.00001,"normalized Gaussian weights")
        let softEraser=MetalInkStroke(color:.black,tool:.eraser,width:40,bend:0,effect:1,pressureAllowed:false)
        try check(softEraser.eraserFeather==1 && !softEraser.hasGlow &&
                  softEraser.nearSigma==0 && softEraser.farSigma==0,"eraser uses feather, not glow")
        print("Ink geometry and Gaussian tests passed.")
        guard MTLCreateSystemDefaultDevice() != nil else {
            print("Metal GPU unavailable; offscreen test skipped.")
            return
        }
        let renderer=try MetalInkRenderer()
        guard let command=renderer.gpu.queue.makeCommandBuffer(),
              renderer.ensureTextures(width:256,height:256,backing:1,command:command),
              let image=renderer.ink else {
            throw CaptureFailure.message("Ink regression: GPU allocation")
        }
        let size=256,row=size*InkStorage.bytesPerPixel,bytes=row*size
        guard let buffer=renderer.device.makeBuffer(length:bytes*9,options:.storageModeShared) else {
            throw CaptureFailure.message("Ink regression: readback allocation")
        }
        func snapshot(_ slot:Int) throws {
            guard let blit=command.makeBlitCommandEncoder() else {
                throw CaptureFailure.message("Ink regression: readback encoder")
            }
            blit.copy(from:image,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),
                sourceSize:MTLSize(width:size,height:size,depth:1),to:buffer,
                destinationOffset:slot*bytes,destinationBytesPerRow:row,destinationBytesPerImage:bytes)
            blit.endEncoding()
        }
        let dot=MetalInkStroke(color:.white,tool:.inkBrush,width:12,bend:0,effect:0.6,pressureAllowed:false)
        let center=CGPoint(x:64,y:64)
        dot.samples=[MetalInkSample(point:center,radius:6)]
        dot.rebuildTail(finished:true)
        renderer.commitStroke(dot,command:command)
        try snapshot(0)
        let eraser=MetalInkStroke(color:NSColor.black.withAlphaComponent(0.5),tool:.eraser,width:20,bend:0,effect:0,pressureAllowed:false)
        eraser.add(from:center,radius:10,to:center,radius:10)
        renderer.commitStroke(eraser,command:command)
        try snapshot(1)
        try check(renderer.restoreLast(command:command),"GPU history patch")
        try snapshot(2)
        // Uniform opaque ink under the eraser: measure the actual
        // radial opacity profile rather than confusing it with brush glow.
        let stripe=MetalInkStroke(color:.white,tool:.inkBrush,width:50,bend:0,effect:0,pressureAllowed:false)
        stripe.add(from:CGPoint(x:30,y:180),radius:25,to:CGPoint(x:220,y:180),radius:25)
        renderer.commitStroke(stripe,command:command)
        try snapshot(3)
        let eraserCenter=CGPoint(x:128,y:180)
        for (index,softness) in [CGFloat(0),0.5,1].enumerated() {
            let e=MetalInkStroke(color:NSColor.black.withAlphaComponent(0.5),tool:.eraser,
                width:40,bend:0,effect:softness,pressureAllowed:false)
            e.add(from:eraserCenter,radius:20,to:eraserCenter,radius:20)
            // Duplicate coverage must not increase erasure.
            e.add(from:eraserCenter,radius:20,to:eraserCenter,radius:20)
            renderer.commitStroke(e,command:command)
            try snapshot(4+index)
            try check(renderer.restoreLast(command:command),"soft eraser undo")
        }
        let full=MetalInkStroke(color:.black,tool:.eraser,width:40,bend:0,effect:1,pressureAllowed:false)
        full.add(from:eraserCenter,radius:20,to:eraserCenter,radius:20)
        renderer.commitStroke(full,command:command)
        try snapshot(7)
        // Exercise the real 8-bit presentation shader as well as storage.
        guard let display=renderer.texture(size,size,format:.bgra8Unorm),
              let mask=renderer.mask,let halo=renderer.halo,
              let present=command.makeRenderCommandEncoder(descriptor:renderer.pass(display,clear:false)) else {
            throw CaptureFailure.message("Ink regression: presentation allocation")
        }
        var u=CompositeUniforms(color:.zero,paper:.zero,flags:SIMD4(1,0,0,0))
        present.setRenderPipelineState(renderer.gpu.present)
        present.setFragmentTexture(image,index:0)
        present.setFragmentTexture(mask,index:1)
        present.setFragmentTexture(halo,index:2)
        present.setFragmentBytes(&u,length:MemoryLayout<CompositeUniforms>.stride,index:0)
        present.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        present.endEncoding()
        guard let readDisplay=command.makeBlitCommandEncoder() else {
            throw CaptureFailure.message("Ink regression: presentation readback")
        }
        readDisplay.copy(from:display,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),
            sourceSize:MTLSize(width:size,height:size,depth:1),to:buffer,
            destinationOffset:bytes*8,destinationBytesPerRow:size*4,destinationBytesPerImage:size*size*4)
        readDisplay.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        try check(command.status == .completed,"GPU command: "+(command.error?.localizedDescription ?? "unknown"))
        let data=buffer.contents().assumingMemoryBound(to:UInt16.self)
        func alphaRaw(_ x:Int,_ y:Int,_ slot:Int)->Float {
            Float(Float16(bitPattern:data[(slot*bytes+y*row+x*InkStorage.bytesPerPixel)/2+3]))
        }
        func alpha(_ x:Int,_ y:Int,_ slot:Int)->Int { Int((alphaRaw(x,y,slot)*255).rounded()) }
        try check((0..<51).contains { x in
            let a=alphaRaw(x,64,0)
            return a>0 && a<0.5/255
        },"committed glow retains sub-8-bit alpha levels")
        let displayData=buffer.contents().advanced(by:bytes*8).assumingMemoryBound(to:UInt8.self)
        func displayedAlpha(_ x:Int,_ y:Int)->Int { Int(displayData[(y*size+x)*4+3]) }
        var ditheredTail=false
        for y in 32..<96 {
            for x in 0..<51 {
                let a=alphaRaw(x,y,0)*255
                let shown=displayedAlpha(x,y)
                try check(abs(Float(shown)-a)<=1.001,"presentation stays within one 8-bit level")
                if a>0 && a<0.5 && shown==1 { ditheredTail=true }
            }
        }
        try check(ditheredTail && displayedAlpha(255,0)==0,"dither preserves faint halo without polluting transparent pixels")
        try check(alpha(64,64,0)>=250,"opaque center")
        let haloLeft=alpha(51,64,0),haloRight=alpha(76,64,0)
        try check(haloLeft>0 && haloLeft<200 && abs(haloLeft-haloRight)<=3,"symmetric soft halo")
        try check(abs(alpha(64,64,1)-128)<=2,"50 percent eraser")
        try check(alphaRaw(64,64,2)==alphaRaw(64,64,0) &&
                  (0..<51).allSatisfy { alphaRaw($0,64,2)==alphaRaw($0,64,0) },"undo restores high-precision pixels")
        try check(alpha(128,180,3)==255 && alpha(143,180,3)==255,"uniform test ink")
        let hardEdge=alpha(143,180,4)
        let mediumEdge=alpha(143,180,5)
        let softEdge=alpha(143,180,6)
        try check(abs(hardEdge-128)<=2 && mediumEdge>hardEdge+20 && softEdge>mediumEdge+15,
                  "eraser softness must increase feathering inside nominal radius")
        for slot in 4...6 {
            try check(abs(alpha(128,180,slot)-128)<=2,"density independent of softness and repeated samples")
            try check(alpha(151,180,slot)==255,"no erasure outside nominal diameter")
        }
        try check(alpha(128,180,7)<=2 && alpha(143,180,7)>100 && alpha(143,180,7)<255,
                  "full-density soft eraser clears center and feathers edge")
        print("Metal offscreen halo, eraser softness, density and undo tests passed.")
    }

}
