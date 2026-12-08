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
    // Segment direction in nib coordinates, length and taper slope.
    float4 metric [[flat]];
};
static float2 nibMetric(float2 p,float ratio) {
    constexpr float q=0.70710678118;
    return ratio>=0.9999 ? p : float2((p.x-p.y)*q,(p.x+p.y)*q/ratio);
}
vertex StampVertex ink_stamp_vertex(uint vertexID [[vertex_id]],
                                   uint instanceID [[instance_id]],
                                   constant Segment *segments [[buffer(0)]],
                                   constant StampUniforms &u [[buffer(1)]]) {
    const float2 corners[6] = {float2(0,0),float2(1,0),float2(0,1),
                               float2(0,1),float2(1,0),float2(1,1)};
    Segment s = segments[instanceID];
    float radius=max(s.a.z,s.b.z);
    float padding=u.effect.w;
    // Brush glow follows the actual pressure-scaled radius. The eraser
    // retains its independent softness and full nominal support.
    if (padding>0.0 && u.strength.w<0.5) {
        float fraction=clamp(2.0*radius/u.strength.z,0.0,1.0);
        float nearSigma=max(min(u.effect.y,0.8),u.effect.y*fraction);
        float farSigma=max(min(u.effect.z,1.4),u.effect.z*fraction);
        padding=3.5*max(nearSigma,farSigma);
    }
    float margin=radius+padding+2.0/u.surface.z;
    float2 lo = min(s.a.xy,s.b.xy)-margin;
    float2 hi = max(s.a.xy,s.b.xy)+margin;
    float2 pixel = mix(lo,hi,corners[vertexID])*u.surface.z;
    float2 clip = pixel/u.surface.xy*2.0-1.0;
    StampVertex out;
    out.position = float4(clip.x,-clip.y,0,1);
    out.a=s.a; out.b=s.b;
    float2 ab=nibMetric(s.b.xy-s.a.xy,u.effect.x);
    float len=length(ab);
    float dr=s.b.z-s.a.z;
    float slope=abs(dr)<len ? dr*rsqrt(max(0.000001,len*len-dr*dr)) : 0.0;
    out.metric=float4(ab/max(len,0.0001),len,slope);
    return out;
}
static float falloff(float distance,float sigma,float strength) {
    if (sigma <= 0.0 || strength <= 0.0) return 0.0;
    float x=max(0.0,distance)/sigma;
    // Smoothly reach zero at the finite support radius.
    return exp(-0.5*x*x)*(1.0-smoothstep(3.0,4.0,x))*strength;
}
// Signed edge distance and the local half-width in the edge-normal
// direction. The latter accounts for both pressure and a tilted nib.
static float2 nibGeometry(StampVertex in,constant StampUniforms &u) {
    float ratio=u.effect.x;
    float2 p=in.position.xy/u.surface.z;
    float2 pa=nibMetric(p-in.a.xy,ratio);
    float2 axis=in.metric.xy;
    float len=in.metric.z;
    float dr=in.b.z-in.a.z;
    float t=0.0;
    if (len>0.0001) {
        if (abs(dr)>=len) { t=dr>0.0?1.0:0.0; }
        else {
            float along=dot(pa,axis);
            // Constant-radius tools need no perpendicular distance or
            // taper correction (the eraser and ordinary mouse strokes).
            float correction=0.0;
            if (abs(dr)>0.00001) {
                float across=abs(pa.x*axis.y-pa.y*axis.x);
                correction=in.metric.w*across;
            }
            t=clamp((along+correction)/len,0.0,1.0);
        }
    }
    else { t=dr>0.0?1.0:0.0; }
    float2 delta=pa-axis*(len*t);
    float radial=length(delta);
    float radius=mix(in.a.z,in.b.z,t);
    if (ratio>=0.9999) return float2(radial-radius,radius);
    float2 normal=radial>0.0001?delta/radial:float2(1,0);
    float g=max(1.0,length(float2(normal.x,normal.y/ratio)));
    // Keep the true elliptical contour, but use an area-equivalent
    // radius for glow. A changing edge normal must not make the halo
    // flare at corners or on the sides of the very same nib.
    return float2((radial-radius)/g,radius*sqrt(ratio));
}
fragment float4 ink_core_fragment(StampVertex in [[stage_in]],
                                  constant StampUniforms &u [[buffer(1)]]) {
    float aa=0.5/u.surface.z;
    return float4(1.0-smoothstep(-aa,aa,nibGeometry(in,u).x),0,0,0);
}
fragment float4 ink_halo_fragment(StampVertex in [[stage_in]],
                                  constant StampUniforms &u [[buffer(1)]]) {
    float2 geometry=nibGeometry(in,u);
    float distance=geometry.x;
    if (u.strength.w>0.5) {
        // Eraser softness is deliberately unchanged.
        return float4(falloff(distance,u.effect.y,u.strength.x),0,0,0);
    }
    float radius=geometry.y;
    float fraction=clamp(2.0*radius/u.strength.z,0.0,1.0);
    float nearSigma=max(min(u.effect.y,0.8),u.effect.y*fraction);
    float farSigma=max(min(u.effect.z,1.4),u.effect.z*fraction);
    // Approximate the energy of a blurred finite-width strip rather
    // than emitting a full-brightness Gaussian at every edge. Thin pen
    // tips cannot produce the same halo as a fully pressed broad nib.
    float nearEnergy=radius/(radius+nearSigma*0.7);
    float farEnergy=radius/(radius+farSigma);
    float xn=max(0.0,distance)/nearSigma;
    float xf=max(0.0,distance)/farSigma;
    // A soft edge diffusion profile: the steepest fall is next to the
    // ink rather than an overly bright flat shoulder. exp2 is efficient
    // on Metal hardware. Smooth finite support avoids a rectangular rim.
    float near=exp2(-0.72134752*xn*xn-0.34*xn)*(1.0-smoothstep(2.5,3.5,xn))*u.strength.x*nearEnergy;
    float far=exp2(-0.72134752*xf*xf-0.22*xf)*(1.0-smoothstep(2.5,3.5,xf))*u.strength.y*farEnergy;
    return float4(near,far,0,0);
}
struct FullVertex { float4 position [[position]]; };
vertex FullVertex ink_full_vertex(uint vid [[vertex_id]]) {
    const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};
    return {float4(p[vid],0,1)};
}
struct CompositeUniforms { float4 color; float4 paper; float4 flags; float4 activeRect; };
fragment float4 ink_clear_fragment(FullVertex in [[stage_in]]) {
    return float4(0);
}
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
    if(u.flags.y>0.5 && all(in.position.xy>=u.activeRect.xy) &&
       all(in.position.xy<u.activeRect.zw)) {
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
