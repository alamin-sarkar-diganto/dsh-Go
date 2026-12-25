// Apple-style liquid glass backdrop: edge lens refraction (background
// bends at the rim), chromatic split, vibrancy, frost blur, specular.
// ui.ImageFilter.shader inside BackdropFilter (Impeller).
#version 460 core
#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec2 u_size;      // backdrop size, physical px (engine)
uniform vec4 u_rect;      // card rect xywh, physical px
uniform float u_radius;   // corner radius, physical px
uniform float u_blur;     // blur radius, physical px
uniform float u_refract;  // lens strength, physical px
uniform sampler2D u_texture;
out vec4 frag_color;

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + r;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

vec3 vibrancy(vec3 c, float amt) {
  float l = dot(c, vec3(0.299, 0.587, 0.114));
  return clamp(mix(vec3(l), c, amt), 0.0, 1.0);
}

void main() {
  vec2 fc = FlutterFragCoord().xy;
  vec2 inv = 1.0 / max(u_size, vec2(1.0));
  vec2 center = u_rect.xy + u_rect.zw * 0.5;
  vec2 halfSize = u_rect.zw * 0.5;
  vec2 p = fc - center;
  float r = min(u_radius, min(halfSize.x, halfSize.y));
  float d = sdRoundBox(p, halfSize, r);
  // SDF gradient = outward normal (finite difference).
  float e = 1.5;
  vec2 grad = vec2(
    sdRoundBox(p + vec2(e, 0.0), halfSize, r) - d,
    sdRoundBox(p + vec2(0.0, e), halfSize, r) - d);
  vec2 normal = normalize(grad + vec2(1e-5));
  // Lens: strongest at rim, zero in the middle (Apple bend).
  float rim = smoothstep(-u_refract * 2.2, 0.0, d);
  float bend = rim * rim * u_refract;
  vec2 baseUv = fc * inv;

  // Frost blur: 8 taps around the refracted sample point.
  vec2 cUv = baseUv - normal * bend * inv;
  vec4 sum = texture(u_texture, cUv);
  float total = 1.0;
  if (u_blur > 0.5) {
    for (int i = 0; i < 8; i++) {
      float a = float(i) * 0.7853981;
      vec2 o = vec2(cos(a), sin(a)) * u_blur * inv;
      sum += texture(u_texture, clamp(cUv + o, vec2(0.0), vec2(1.0))) * 0.6;
      total += 0.6;
    }
  }
  vec3 col = sum.rgb / total;

  // Chromatic aberration at the rim only.
  float chroma = rim * rim * 3.0;
  col.r = mix(col.r,
      texture(u_texture, cUv - normal * chroma * inv).r, rim);
  col.b = mix(col.b,
      texture(u_texture, cUv + normal * chroma * inv).b, rim);

  col = vibrancy(col, 1.35);

  // Specular: top light + rim highlight.
  float topLight = smoothstep(0.6, -1.0, p.y / max(halfSize.y, 1.0));
  col += vec3(1.0) * topLight * 0.10;
  col += vec3(1.0) * rim * 0.14;
  // Inner shadow opposite the light for depth.
  col -= vec3(1.0) * smoothstep(0.2, 1.0, p.y / max(halfSize.y, 1.0)) * 0.05;

  frag_color = vec4(col, 1.0);
}
