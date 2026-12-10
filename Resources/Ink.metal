#include <metal_stdlib>
using namespace metal;

// Only the core is rasterized. The halo is a convolution of the union
// of all core segments, never a separate glow emitted by each segment.
struct Segment { float4 a; float4 b; };
struct StampUniforms { float4 surface; float4 orientation; };
struct StampVertex {
    float4 position [[position]];
    float4 a [[flat]];
    float4 b [[flat]];
    float4 metric [[flat]];
};
static float2 nibMetric(float2 p,float ratio,float2 orientation) {
    if(ratio>=0.9999) return p;
    // Rotate into the nib's major/minor axes before stretching.
    return float2(dot(p,orientation),dot(p,float2(-orientation.y,orientation.x))/ratio);
}
vertex StampVertex ink_stamp_vertex(uint vertexID [[vertex_id]],
                                   uint instanceID [[instance_id]],
                                   constant Segment *segments [[buffer(0)]],
                                   constant StampUniforms &u [[buffer(1)]]) {
    const float2 corners[6]={float2(0,0),float2(1,0),float2(0,1),
                             float2(0,1),float2(1,0),float2(1,1)};
    Segment s=segments[instanceID];
    float margin=max(s.a.z,s.b.z)+2.0/u.surface.z;
    float2 lo=min(s.a.xy,s.b.xy)-margin;
    float2 hi=max(s.a.xy,s.b.xy)+margin;
    float2 clip=mix(lo,hi,corners[vertexID])*u.surface.z/u.surface.xy*2.0-1.0;
    float2 ab=nibMetric(s.b.xy-s.a.xy,u.surface.w,u.orientation.xy);
    float len=length(ab);
    float dr=s.b.z-s.a.z;
    float slope=abs(dr)<len ? dr*rsqrt(max(0.000001,len*len-dr*dr)) : 0.0;
    StampVertex out;
    out.position=float4(clip.x,-clip.y,0,1);
    out.a=s.a; out.b=s.b;
    out.metric=float4(ab/max(len,0.0001),len,slope);
    return out;
}
fragment float4 ink_core_fragment(StampVertex in [[stage_in]],
                                  constant StampUniforms &u [[buffer(1)]]) {
    float ratio=u.surface.w;
    float2 p=in.position.xy/u.surface.z;
    float2 pa=nibMetric(p-in.a.xy,ratio,u.orientation.xy);
    float2 axis=in.metric.xy;
    float len=in.metric.z;
    float dr=in.b.z-in.a.z;
    float t=0.0;
    if(len>0.0001 && abs(dr)<len) {
        float along=dot(pa,axis);
        float correction=abs(dr)>0.00001 ? in.metric.w*abs(pa.x*axis.y-pa.y*axis.x) : 0.0;
        t=clamp((along+correction)/len,0.0,1.0);
    } else { t=dr>0.0?1.0:0.0; }
    float2 delta=pa-axis*(len*t);
    float radial=length(delta);
    float distance=radial-mix(in.a.z,in.b.z,t);
    if(ratio<0.9999) {
        float2 n=radial>0.0001?delta/radial:float2(1,0);
        distance/=max(1.0,length(float2(n.x,n.y/ratio)));
    }
    float aa=0.5/u.surface.z;
    float softness=u.orientation.z;
    float coverage;
    if(softness>0.0) {
        // Feather INWARD from the nominal eraser boundary. The center
        // retains full strength and 100% softness has a radial falloff
        // over the entire radius. MAX blending unions the coverage of
        // a gesture, so repeated samples do not accumulate density.
        float radius=mix(in.a.z,in.b.z,t);
        float feather=max(aa,radius*softness);
        // Keep the 0% limit continuous with the existing antialiasing.
        coverage=1.0-smoothstep(-feather,aa,distance);
    } else {
        coverage=1.0-smoothstep(-aa,aa,distance);
    }
    return float4(coverage,0,0,0);
}

// A separable normalized Gaussian. Each float4 is two paired linear
// taps (near offset/weight, far offset/weight). Horizontal and vertical
// passes are limited to the changed output region and its required support.
struct BlurUniforms { uint4 rect; float4 weights; };
// Box-prefilter exactly four Retina mask pixels. Do this before the
// Gaussian so paired linear taps interpolate the downsampled signal,
// rather than accidentally skipping pixels of the full-res mask.
kernel void ink_downsample(texture2d<float,access::read> core [[texture(0)]],
                           texture2d<float,access::write> reduced [[texture(1)]],
                           constant BlurUniforms &u [[buffer(0)]],
                           uint2 tid [[thread_position_in_grid]]) {
    if(any(tid>=u.rect.zw)) return;
    uint2 xy=tid+u.rect.xy;
    uint2 p=xy*2;
    float a=core.read(p).r+core.read(p+uint2(1,0)).r+
            core.read(p+uint2(0,1)).r+core.read(p+uint2(1,1)).r;
    reduced.write(float4(a*0.25,0,0,0),xy);
}
kernel void ink_blur_horizontal(texture2d<float,access::sample> core [[texture(0)]],
                                texture2d<float,access::write> scratch [[texture(1)]],
                                constant BlurUniforms &u [[buffer(0)]],
                                constant float4 *taps [[buffer(1)]],
                                uint2 tid [[thread_position_in_grid]]) {
    if(any(tid>=u.rect.zw)) return;
    uint2 xy=tid+u.rect.xy;
    constexpr sampler linearSampler(coord::normalized,address::clamp_to_zero,filter::linear);
    float2 inv=1.0/float2(scratch.get_width(),scratch.get_height());
    float2 uv=(float2(xy)+0.5)*inv;
    float center=core.sample(linearSampler,uv).r;
    float2 sum=center*u.weights.xy;
    for(uint k=0;k<uint(u.weights.z);++k) {
        float4 t=taps[k];
        if(t.y>0.0) {
            float2 off=float2(t.x*inv.x,0);
            sum.x+=(core.sample(linearSampler,uv-off).r+core.sample(linearSampler,uv+off).r)*t.y;
        }
        if(t.w>0.0) {
            float2 off=float2(t.z*inv.x,0);
            sum.y+=(core.sample(linearSampler,uv-off).r+core.sample(linearSampler,uv+off).r)*t.w;
        }
    }
    scratch.write(float4(sum,0,0),xy);
}
kernel void ink_blur_vertical(texture2d<float,access::sample> scratch [[texture(0)]],
                              texture2d<float,access::write> halo [[texture(1)]],
                              constant BlurUniforms &u [[buffer(0)]],
                              constant float4 *taps [[buffer(1)]],
                              uint2 tid [[thread_position_in_grid]]) {
    if(any(tid>=u.rect.zw)) return;
    uint2 xy=tid+u.rect.xy;
    constexpr sampler linearSampler(coord::normalized,address::clamp_to_zero,filter::linear);
    float2 inv=1.0/float2(halo.get_width(),halo.get_height());
    float2 uv=(float2(xy)+0.5)*inv;
    float2 sum=scratch.sample(linearSampler,uv).rg*u.weights.xy;
    for(uint k=0;k<uint(u.weights.z);++k) {
        float4 t=taps[k];
        if(t.y>0.0) {
            float2 off=float2(0,t.x*inv.y);
            sum.x+=(scratch.sample(linearSampler,uv-off).r+scratch.sample(linearSampler,uv+off).r)*t.y;
        }
        if(t.w>0.0) {
            float2 off=float2(0,t.z*inv.y);
            sum.y+=(scratch.sample(linearSampler,uv-off).g+scratch.sample(linearSampler,uv+off).g)*t.w;
        }
    }
    halo.write(float4(sum,0,0),xy);
}
struct FullVertex { float4 position [[position]]; };
vertex FullVertex ink_full_vertex(uint vid [[vertex_id]]) {
    const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};
    return {float4(p[vid],0,1)};
}
struct CompositeUniforms { float4 color; float4 paper; float4 flags; float4 activeRect; float4 glow; };
static float4 strokeSource(float2 pixel,texture2d<float,access::read> core,
                           texture2d<float,access::sample> halo,
                           constant CompositeUniforms &u) {
    float coverage=core.read(uint2(pixel)).r;
    if(u.flags.w>0.5) {
        constexpr sampler linearSampler(coord::normalized,address::clamp_to_zero,filter::linear);
        float2 uv=pixel/float2(core.get_width(),core.get_height());
        float2 glow=clamp(halo.sample(linearSampler,uv).rg*u.glow.xy,0.0,1.0);
        // Same source-over layering principle as the old two shadows.
        // Opacity is applied once to the complete stroke, including glow.
        coverage=1.0-(1.0-coverage)*(1.0-glow.x)*(1.0-glow.y);
    }
    float a=coverage*u.color.a;
    return float4(u.color.rgb*a,a);
}
fragment float4 ink_commit_fragment(FullVertex in [[stage_in]],
                                    texture2d<float,access::read> core [[texture(0)]],
                                    texture2d<float,access::sample> halo [[texture(1)]],
                                    constant CompositeUniforms &u [[buffer(0)]]) {
    return strokeSource(in.position.xy,core,halo,u);
}
fragment float4 ink_present_fragment(FullVertex in [[stage_in]],
                                     texture2d<float,access::read> ink [[texture(0)]],
                                     texture2d<float,access::read> core [[texture(1)]],
                                     texture2d<float,access::sample> halo [[texture(2)]],
                                     constant CompositeUniforms &u [[buffer(0)]]) {
    uint2 xy=uint2(in.position.xy);
    float4 base=u.flags.x>0.5?ink.read(xy):float4(0);
    if(u.flags.y>0.5 && all(in.position.xy>=u.activeRect.xy) &&
       all(in.position.xy<u.activeRect.zw)) {
        float4 src=strokeSource(in.position.xy,core,halo,u);
        base=u.flags.z>0.5?base*(1.0-src.a):src+base*(1.0-src.a);
    }
    float4 result=base+u.paper*(1.0-base.a);
    // Quantize only once, at the 8-bit drawable. Screen-space interleaved
    // gradient noise is stable across frames and shared by RGB and alpha,
    // preserving premultiplied color (including transparent overlay mode).
    // Leave untouched paper and fully transparent pixels unchanged.
    if(base.a>0.0) {
        float threshold=fract(52.9829189*fract(dot(floor(in.position.xy),float2(0.06711056,0.00583715))));
        result=floor(clamp(result,0.0,1.0)*255.0+threshold)/255.0;
    }
    return result;
}
struct GeometryUniforms { float4 viewport; };
fragment float4 ink_geometry_fragment(FullVertex in [[stage_in]],
                                     constant GeometryUniforms &u [[buffer(0)]]) {
    float2 p=in.position.xy/u.viewport.z;
    float2 size=u.viewport.xy/u.viewport.z;
    float edge=min(min(p.x,p.y),min(size.x-p.x,size.y-p.y));
    float border=1.0-smoothstep(1.5,2.5,edge);
    float2 nearest=abs(p-float2(p.x<size.x*0.25?6.0:(p.x>size.x*0.75?size.x-6.0:size.x*0.5),
                                p.y<size.y*0.25?6.0:(p.y>size.y*0.75?size.y-6.0:size.y*0.5)));
    float handle=(abs(p.x-size.x*0.5)<size.x*0.25 && abs(p.y-size.y*0.5)<size.y*0.25)?0.0:
        1.0-smoothstep(3.5,4.5,max(nearest.x,nearest.y));
    float4 blue=float4(0.1,0.5,1.0,1.0)*border;
    return float4(handle)+blue*(1.0-handle);
}
