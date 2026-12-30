// PortableWM Canvas GLSL Shader — Animated Cyber Blueprint Grid
// Set in portablewm.conf: canvas_shader = config/shaders/canvas_synthwave.glsl

precision highp float;

varying vec2 v_uv;
uniform vec2 u_resolution;
uniform vec2 u_camera;
uniform float u_zoom;
uniform float u_time;
uniform vec2 u_mouse;

float lineMask(vec2 worldPos, float spacing, float widthPx) {
    vec2 c = abs(fract(worldPos / spacing - 0.5) - 0.5) * spacing * u_zoom;
    return 1.0 - smoothstep(widthPx - 0.6, widthPx + 0.8, min(c.x, c.y));
}

void main() {
    vec2 screenPx = v_uv * u_resolution;
    vec2 worldPx = u_camera + screenPx / max(0.05, u_zoom);

    vec3 col = mix(vec3(0.045, 0.035, 0.095), vec3(0.095, 0.045, 0.155), v_uv.y);

    float pulse = 0.75 + 0.25 * sin(u_time * 1.4 - length(worldPx) * 0.0025);
    float sub = lineMask(worldPx, 80.0, 1.0) * smoothstep(0.30, 0.80, u_zoom);
    float mainG = lineMask(worldPx, 320.0, 1.35);

    vec3 cyan = vec3(0.20, 0.82, 0.95);
    vec3 magenta = vec3(0.92, 0.28, 0.68);

    col += cyan * sub * 0.14 * pulse;
    col += mix(cyan, magenta, 0.45 + 0.45 * sin(worldPx.x * 0.001 + u_time * 0.4)) * mainG * 0.30;

    float md = length(screenPx - u_mouse);
    float glow = exp(-md * md / (220.0 * 220.0));
    col += magenta * glow * (0.08 + 0.28 * (sub + mainG));

    vec2 c = v_uv - 0.5;
    col *= clamp(1.0 - dot(c, c) * 0.55, 0.5, 1.0);

    gl_FragColor = vec4(col, 1.0);
}
