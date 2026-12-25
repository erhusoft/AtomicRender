// What shaders.metallib is made of. The library is kept compiled, as not every Mac has the Metal compiler.
#include <metal_stdlib>
using namespace metal;
#if __has_include(<SwiftUI/SwiftUI_Metal.h>)
#include <SwiftUI/SwiftUI_Metal.h>
#else
namespace SwiftUI { struct Layer { texture2d<half> tex; float2 info[5];
  half4 sample(float2 p) const { p = fma(p.x, info[0], fma(p.y, info[1], info[2])); p = clamp(p, info[3], info[4]); return tex.sample(sampler(filter::linear), p); } }; }
#endif
[[ stitchable ]] half4 swapped(float2 p, half4 c) { return c.gbra; }
[[ stitchable ]] half4 fade(float2 p, half4 c, float k) { return c * half(k); }
[[ stitchable ]] half4 ramp(float2 p, half4 c, float4 box) { return half4(half(p.x / box.z), half(p.y / box.w), 0, 1) * c.a; }
[[ stitchable ]] half4 fill(float2 p, half4 c, half4 other) { return other; }
[[ stitchable ]] half4 pick(float2 p, half4 c, device const half4 *colors, int count) { return colors[int(p.x / 10) % count] * c.a; }
[[ stitchable ]] half4 photo(float2 p, half4 c, texture2d<half> t) { return t.sample(sampler(filter::linear), p / 40) * c.a; }
[[ stitchable ]] float2 shifted(float2 p, float2 by) { return p + by; }
[[ stitchable ]] half4 soften(float2 p, SwiftUI::Layer l, float d) { return (l.sample(p - float2(d, 0)) + l.sample(p + float2(d, 0)) + l.sample(p)) / 3; }
[[ stitchable ]] half4 checks(float2 p, float size, half4 a, half4 b) { return (int(floor(p.x / size)) + int(floor(p.y / size))) & 1 ? b : a; }
