#version 440

// Monochrome luminance tint for bar icons: preserves internal dark detail while mapping
// bright and white icons (such as monochrome SVGs) directly onto `tint`.
// Rebuild after editing: /usr/lib/qt6/bin/qsb --qt6 -o mono.frag.qsb mono.frag

layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;

layout(std140, binding = 0) uniform buf {
	mat4 qt_Matrix;
	float qt_Opacity;
	vec4 tint;
};

layout(binding = 1) uniform sampler2D source;

void main() {
	vec4 c = texture(source, qt_TexCoord0);
	float a = c.a;
	vec3 rgb = a > 0.0001 ? c.rgb / a : vec3(0.0);
	float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
	// Qt passes color uniforms premultiplied (`tint.rgb` already includes `tint.a`).
	vec3 outRgb = tint.rgb * pow(clamp(luma, 0.0, 1.0), 0.7);
	fragColor = vec4(outRgb * a, a * tint.a) * qt_Opacity;
}
