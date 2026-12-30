// PortableWM Canvas GLSL Shader — Animated Kanagawa Aurora + Starfield
// Set in portablewm.conf: canvas_shader = config/shaders/canvas_aurora.glsl

precision highp float;

varying vec2 v_uv;
uniform vec2 u_resolution;
uniform vec2 u_camera;
uniform float u_zoom;
uniform float u_time;
uniform vec2 u_mouse;
uniform vec4 u_bg_color;
uniform vec4 u_accent_color;

float hash21(vec2 p) {
    p = fract(p * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

void main() {
    vec2 screenPx = v_uv * u_resolution;
    vec2 worldPx = u_camera + screenPx / max(0.05, u_zoom);
    vec2 w = worldPx * 0.0012;

    // Flowing aurora ribbons anchored in world space
    float t = u_time * 0.35;
    float wave1 = sin(w.x * 2.4 + t + sin(w.y * 1.7 - t * 0.8));
    float wave2 = cos(w.y * 2.1 - t * 0.7 + sin(w.x * 1.9 + t * 0.6));
    float ribbon = smoothstep(-0.3, 0.9, (wave1 + wave2) * 0.5);

    vec3 deep = vec3(0.075, 0.086, 0.125);
    vec3 indigo = vec3(0.145, 0.180, 0.285);
    vec3 teal = vec3(0.240, 0.420, 0.460);
    vec3 sakura = vec3(0.580, 0.360, 0.490);

    vec3 col = mix(deep, indigo, smoothstep(0.0, 1.0, v_uv.y));
    col += teal * ribbon * 0.22;
    col += sakura * pow(max(0.0, wave1 * wave2), 2.0) * 0.18;

    // World-space subtle dot lattice
    vec2 cell = (fract(worldPx / 64.0 + 0.5) - 0.5) * 64.0 * u_zoom;
    float dotMask = (1.0 - smoothstep(0.8, 1.9, length(cell))) * smoothstep(0.28, 0.75, u_zoom);
    col += mix(vec3(0.65, 0.75, 0.95), u_accent_color.rgb, 0.5) * dotMask * 0.18;

    // Faint twinkling world stars
    vec2 sid = floor(worldPx / 180.0);
    vec2 suv = (fract(worldPx / 180.0) - 0.5);
    float rnd = hash21(sid);
    if (rnd > 0.72) {
        vec2 starOff = (vec2(hash21(sid + 13.1), hash21(sid + 29.7)) - 0.5) * 0.7;
        float d = length((suv - starOff) * 180.0 * u_zoom);
        float twinkle = 0.65 + 0.35 * sin(u_time * (1.5 + rnd * 2.5) + rnd * 20.0);
        col += vec3(0.85, 0.90, 1.0) * (1.0 - smoothstep(0.6, 2.2, d)) * twinkle * 0.55;
    }

    // Cursor aura
    float md = length(screenPx - u_mouse);
    col += teal * exp(-md * md / (240.0 * 240.0)) * 0.12;

    gl_FragColor = vec4(col, 1.0);
}
