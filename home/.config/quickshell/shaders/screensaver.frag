#version 440

// Topographic isolines screensaver shader.
// Uses quintic C2 value noise, a 1-octave domain warp, and a 2-octave heightfield
// (4 noise evals, 16 vec2 hashes/px vs 12 evals, 48 vec3 hashes/px previously) for
// smooth rounded contours at full native resolution and refresh rate.
// Rebuild after editing: /usr/lib/qt6/bin/qsb --qt6 -o screensaver.frag.qsb screensaver.frag

layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;

layout(std140, binding = 0) uniform buf {
	mat4 qt_Matrix;
	float qt_Opacity;
	float uTime;
	vec2 uResolution;
	vec4 uBg;
	vec4 uMuted;
	vec4 uBlue;
	vec4 uPurple;
	vec4 uTeal;
	vec4 uBright;
};

float hash12(vec2 p) {
	p = fract(p * vec2(0.1031, 0.1030));
	p += dot(p, p.yx + 33.33);
	return fract((p.x + p.y) * p.x);
}

// Quintic C2 interpolation keeps contour curvature continuous across grid edges.
float noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
	vec2 a = vec2(hash12(i), hash12(i + vec2(0.0, 1.0)));
	vec2 b = vec2(hash12(i + vec2(1.0, 0.0)), hash12(i + vec2(1.0, 1.0)));
	vec2 r = mix(a, b, u.x);
	return mix(r.x, r.y, u.y);
}

float fbm2(vec2 p) {
	const mat2 rot = mat2(0.80, -0.60, 0.60, 0.80);
	return 0.68 * noise(p) + 0.32 * noise(rot * p * 1.72 + vec2(17.1, 31.7));
}

vec3 deepBg() {
	// Keep lighter themes (Nord, Everforest, Gruvbox) deep and high-contrast without washing out hues.
	float lum = dot(uBg.rgb, vec3(0.2126, 0.7152, 0.0722));
	return uBg.rgb * mix(1.0, 0.52, smoothstep(0.03, 0.16, lum));
}

vec3 palette(float h) {
	vec3 valley = mix(deepBg(), uMuted.rgb, 0.55);
	vec3 low = mix(valley, uBlue.rgb, smoothstep(0.15, 0.52, h));
	vec3 mid = mix(low, uPurple.rgb, smoothstep(0.48, 0.76, h));
	return mix(mid, uTeal.rgb, smoothstep(0.72, 0.96, h));
}

void main() {
	vec2 uv = qt_TexCoord0;
	vec2 px = uv * uResolution;
	float aspect = uResolution.x / max(uResolution.y, 1.0);
	vec2 p = (uv - 0.5) * vec2(aspect, 1.0) * 2.15;
	float t = uTime;

	// Gentle low-frequency domain warp creates calm, rounded elevation ridges.
	vec2 q = vec2(
		noise(p * 0.75 + vec2(t * 0.030, -t * 0.020)),
		noise(p * 0.75 + vec2(5.2 - t * 0.024, 1.3 + t * 0.027))
	);
	float rawH = fbm2(p + 0.72 * q + vec2(t * 0.014, t * 0.011));
	float h = clamp((rawH - 0.18) / 0.64, 0.0, 1.0);

	// Analytic anti-aliased contour isolines at two scales (minor + major index contours).
	// Use unclamped rawH so deep valleys/peaks stay smooth instead of flat-clamping on a contour.
	float levels = 11.0;
	float scaled = rawH * levels / 0.64;
	float f = abs(fract(scaled - 0.5) - 0.5);
	float minorLine = 1.0 - smoothstep(0.0, max(fwidth(scaled), 0.002) * 1.35, f);

	float majorScaled = rawH * (levels / 3.0) / 0.64;
	float fm = abs(fract(majorScaled - 0.5) - 0.5);
	float majorLine = 1.0 - smoothstep(0.0, max(fwidth(majorScaled), 0.002) * 1.8, fm);
	float majorGlow = exp(-fm * 10.0) * 0.22;

	vec3 bg = deepBg();
	vec3 tint = palette(h);
	vec3 col = bg + tint * smoothstep(0.35, 0.95, h) * 0.065;

	// Faint precision coordinate crosshairs on a 128 px grid.
	vec2 cell = mod(px + 64.0, 128.0) - 64.0;
	float crossArm = (abs(cell.x) < 0.75 && abs(cell.y) < 4.5) || (abs(cell.y) < 0.75 && abs(cell.x) < 4.5) ? 1.0 : 0.0;
	col = mix(col, mix(uMuted.rgb, tint, 0.45), crossArm * (0.12 + 0.16 * h));

	// Minor and major contours with subtle luminous halo.
	col += tint * minorLine * (0.20 + 0.28 * h);
	col += mix(tint, uBright.rgb, 0.25) * majorLine * (0.45 + 0.35 * h);
	col += tint * majorGlow * (0.5 + 0.5 * h);

	// Calm peripheral vignette so edges melt smoothly into the bezel.
	vec2 dv = (uv - 0.5) * 1.35;
	col = mix(bg * 0.72, col, clamp(1.0 - dot(dv, dv) * 0.24, 0.0, 1.0));

	fragColor = vec4(col, 1.0) * qt_Opacity;
}
