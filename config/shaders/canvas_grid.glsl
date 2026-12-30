// PortableWM Canvas GLSL Shader — Infinite Spatial Dot + Blueprint Grid
// Edit this file and press Mod+R to hot-reload live!
//
// Available uniforms:
//   varying vec2 v_uv;              // 0..1 screen UV, (0,0) = top-left
//   uniform vec2 u_resolution;      // screen size in pixels
//   uniform vec2 u_camera;          // world top-left coordinate (cam_x, cam_y)
//   uniform float u_zoom;           // canvas zoom level (0.20 .. 1.50)
//   uniform float u_time;           // seconds since shader start
//   uniform vec2 u_mouse;           // cursor position in screen pixels
//   uniform vec4 u_bg_color;        // background_color from portablewm.conf
//   uniform vec4 u_accent_color;    // border_color_active from portablewm.conf
//   uniform sampler2D u_wallpaper;  // loaded wallpaper texture
//   uniform vec2 u_wallpaper_size;  // wallpaper size in pixels
//   uniform float u_has_wallpaper;  // 1.0 if wallpaper loaded, else 0.0

precision highp float;

varying vec2 v_uv;
uniform vec2 u_resolution;
uniform vec2 u_camera;
uniform float u_zoom;
uniform vec2 u_mouse;
uniform vec4 u_bg_color;
uniform vec4 u_accent_color;
uniform sampler2D u_wallpaper;
uniform vec2 u_wallpaper_size;
uniform float u_has_wallpaper;

vec3 sampleWallpaperCover(vec2 uv) {
    float imgAspect = u_wallpaper_size.x / max(1.0, u_wallpaper_size.y);
    float outAspect = u_resolution.x / max(1.0, u_resolution.y);
    vec2 wuv = uv;
    if (imgAspect > outAspect) {
        float scale = outAspect / imgAspect;
        wuv.x = (uv.x - 0.5) * scale + 0.5;
    } else {
        float scale = imgAspect / outAspect;
        wuv.y = (uv.y - 0.5) * scale + 0.5;
    }
    return texture2D(u_wallpaper, clamp(wuv, 0.0, 1.0)).rgb;
}

float gridLines(vec2 worldPos, float spacing, float lineWidthPx) {
    vec2 cell = abs(fract(worldPos / spacing - 0.5) - 0.5) * spacing * u_zoom;
    float d = min(cell.x, cell.y);
    return 1.0 - smoothstep(lineWidthPx - 0.6, lineWidthPx + 0.6, d);
}

float gridDots(vec2 worldPos, float spacing, float radiusPx) {
    vec2 cell = (fract(worldPos / spacing + 0.5) - 0.5) * spacing * u_zoom;
    float d = length(cell);
    return 1.0 - smoothstep(radiusPx - 0.5, radiusPx + 0.6, d);
}

void main() {
    vec2 screenPx = v_uv * u_resolution;
    vec2 worldPx = u_camera + screenPx / max(0.05, u_zoom);

    // Base: user wallpaper with subtle spatial depth dim as you zoom out, or bg_color
    vec3 base = u_bg_color.rgb;
    if (u_has_wallpaper > 0.5) {
        // Gentle parallax so you feel motion without losing wallpaper framing
        vec2 parallax = clamp((u_camera / max(u_resolution, vec2(1.0))) * 0.025, -0.06, 0.06);
        vec2 wpUv = (v_uv - 0.5) * (0.94 + 0.06 * clamp(u_zoom, 0.2, 1.5)) + 0.5 + parallax;
        vec3 wp = sampleWallpaperCover(wpUv);
        // Darken slightly more in zoomed-out overview so windows pop clearly
        float dim = mix(0.42, 0.72, smoothstep(0.25, 1.0, u_zoom));
        base = mix(u_bg_color.rgb * 0.85, wp, dim);
    }

    // Multi-level LOD world grid (fine dots fade out smoothly as you zoom out, macro lines stay crisp)
    float minorFade = smoothstep(0.32, 0.75, u_zoom);
    float fineDots = gridDots(worldPx, 48.0, 1.35) * minorFade;
    float majorLines = gridLines(worldPx, 240.0, 1.0);
    float macroLines = gridLines(worldPx, 1200.0, 1.35);

    // Subtle origin cross at world (0, 0) so you always feel home orientation
    vec2 originDist = abs(worldPx) * u_zoom;
    float originAxis = (1.0 - smoothstep(0.8, 2.0, min(originDist.x, originDist.y))) *
                       (1.0 - smoothstep(40.0, 420.0, max(originDist.x, originDist.y)));

    // Soft spotlight around cursor revealing nearby dots
    float mouseDist = length(screenPx - u_mouse);
    float cursorGlow = exp(-mouseDist * mouseDist / (260.0 * 260.0));

    vec3 accent = mix(vec3(0.55, 0.68, 0.92), u_accent_color.rgb, 0.65);
    vec3 col = base;
    col = mix(col, accent, fineDots * (0.14 + 0.28 * cursorGlow));
    col = mix(col, accent, majorLines * (0.09 + 0.14 * cursorGlow));
    col = mix(col, accent, macroLines * 0.18);
    col = mix(col, accent * 1.25, originAxis * 0.45);

    // Gentle edge vignette stronger when zoomed out (overview depth)
    vec2 centered = v_uv - 0.5;
    float vig = 1.0 - dot(centered, centered) * mix(0.65, 0.25, smoothstep(0.25, 1.0, u_zoom));
    col *= clamp(vig, 0.55, 1.0);

    gl_FragColor = vec4(col, 1.0);
}
