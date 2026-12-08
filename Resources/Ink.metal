#include <metal_stdlib>
using namespace metal;

// All distances are expressed in logical AppKit points. The mask is
// accumulated with MAX blending: overlapping dabs never multiply opacity.
struct Segment { float4 a; float4 b; };
struct StampUniforms { float4 surface; float4 effect; float4 strength; };
struct StampVertex {
    float4 position [[position]];
    float4 a [[flat]];
    float4 b [[flat]];
};
vertex StampVertex ink_stamp_vertex(uint vertexID [[vertex_id]],
                                   uint instanceID [[instance_id]],
                                   constant Segment *segments [[buffer(0)]],
                                   constant StampUniforms &u [[buffer(1)]]) {
    const float2 corners[6] = {float2(0,0),float2(1,0),float2(0,1),
                               float2(0,1),float2(1,0),float2(1,1)};
    Segment s = segments[instanceID];
    float margin = max(s.a.z,s.b.z)+u.effect.w+2.0/u.surface.z;
    float2 lo = min(s.a.xy,s.b.xy)-margin;
    float2 hi = max(s.a.xy,s.b.xy)+margin;
    float2 pixel = mix(lo,hi,corners[vertexID])*u.surface.z;
    float2 clip = pixel/u.surface.xy*2.0-1.0;
    StampVertex out;
    out.position = float4(clip.x,-clip.y,0,1);
    out.a=s.a; out.b=s.b;
    return out;
}
static float2 nibMetric(float2 p,float ratio) {
    constexpr float q = 0.70710678118;
    return float2((p.x-p.y)*q,(p.x+p.y)*q/ratio);
}
static float falloff(float distance,float sigma,float strength) {
    if (sigma <= 0.0 || strength <= 0.0) return 0.0;
    float x=max(0.0,distance)/sigma;
    // Smoothly reach zero at the finite support radius.
    return exp(-0.5*x*x)*(1.0-smoothstep(3.0,4.0,x))*strength;
}
static float nibDistance(StampVertex in,constant StampUniforms &u) {
    float ratio=u.effect.x;
    float2 p=in.position.xy/u.surface.z;
    float2 pa=nibMetric(p-in.a.xy,ratio);
    float2 ab=nibMetric(in.b.xy-in.a.xy,ratio);
    float len=length(ab);
    float dr=in.b.z-in.a.z;
    float t=0.0;
    if (len>0.0001) {
        if (abs(dr)>=len) { t=dr>0.0?1.0:0.0; }
        else {
            float2 axis=ab/len;
            float along=dot(pa,axis);
            float across=length(pa-axis*along);
            t=clamp((along+dr*across/sqrt(max(0.000001,len*len-dr*dr)))/len,0.0,1.0);
        }
    }
    else { t=dr>0.0?1.0:0.0; }
    float2 delta=pa-ab*t;
    float radial=length(delta);
    float2 normal=radial>0.0001?delta/radial:float2(1,0);
    float gradient=length(float2(normal.x,normal.y/ratio));
    return (radial-mix(in.a.z,in.b.z,t))/max(1.0,gradient);
}
fragment float4 ink_core_fragment(StampVertex in [[stage_in]],
                                  constant StampUniforms &u [[buffer(1)]]) {
    float aa=0.5/u.surface.z;
    return float4(1.0-smoothstep(-aa,aa,nibDistance(in,u)),0,0,0);
}
fragment float4 ink_halo_fragment(StampVertex in [[stage_in]],
                                  constant StampUniforms &u [[buffer(1)]]) {
    float distance=nibDistance(in,u);
    return float4(falloff(distance,u.effect.y,u.strength.x),
                  falloff(distance,u.effect.z,u.strength.y),0,0);
}
struct FullVertex { float4 position [[position]]; };
vertex FullVertex ink_full_vertex(uint vid [[vertex_id]]) {
    const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};
    return {float4(p[vid],0,1)};
}
struct CompositeUniforms { float4 color; float4 paper; float4 flags; };
static float4 strokeSource(float2 pixel,texture2d<float,access::read> core,
                           texture2d<float,access::sample> halo,
                           constant CompositeUniforms &u) {
    float coverage=core.read(uint2(pixel)).r;
    if (u.flags.w>0.5) {
        constexpr sampler linearSampler(coord::normalized,address::clamp_to_edge,filter::linear);
        float2 uv=pixel/float2(core.get_width(),core.get_height());
        float2 glow=halo.sample(linearSampler,uv).rg;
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
    if(u.flags.y>0.5) {
        float4 src=strokeSource(in.position.xy,core,halo,u);
        base=u.flags.z>0.5?base*(1.0-src.a):src+base*(1.0-src.a);
    }
    return base+u.paper*(1.0-base.a);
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
