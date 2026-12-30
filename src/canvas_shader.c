#define _POSIX_C_SOURCE 200809L
#ifndef WLR_USE_UNSTABLE
#define WLR_USE_UNSTABLE
#endif

#include "canvas_shader.h"
#include "dmabuf_sync.h"

#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <scenefx/render/fx_renderer/fx_renderer.h>
#include <scenefx/types/wlr_scene.h>
#include <wlr/render/allocator.h>
#include <wlr/render/drm_format_set.h>
#include <wlr/render/interface.h>
#include <wlr/render/pass.h>
#include <wlr/render/swapchain.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/render/wlr_texture.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/util/log.h>

struct proxy_prog {
    GLuint program;
    GLint loc_pos;
    GLint loc_uv;
    GLint loc_tex;
    GLint loc_uv_min;
    GLint loc_uv_max;
    GLint loc_step;
    GLint loc_texel;
    GLint loc_mode;
    GLint loc_opacity;
    GLint loc_force_opaque;
};

struct pwm_canvas_shader {
    char *source;
    char path[1024];
    bool source_dirty;
    bool compile_failed;
    bool uses_time;
    bool uses_mouse;

    GLuint program;
    GLuint vbo;
    GLuint dummy_tex;

    GLint loc_pos;
    GLint loc_resolution;
    GLint loc_camera;
    GLint loc_zoom;
    GLint loc_time;
    GLint loc_mouse;
    GLint loc_bg_color;
    GLint loc_accent_color;
    GLint loc_wallpaper;
    GLint loc_wallpaper_size;
    GLint loc_has_wallpaper;

    /* Shared GLES2 programs for crisp supersampled zoomed window compositing */
    bool proxy_inited;
    struct proxy_prog proxy_2d;
    struct proxy_prog proxy_ext;
    GLuint proxy_vbo;

    struct wlr_swapchain *swapchain;
    int sc_w;
    int sc_h;

    struct wlr_texture *wp_tex;
    int wp_w;
    int wp_h;
};

struct pwm_window_proxy {
    struct wlr_swapchain *swapchain;
    int sc_w;
    int sc_h;
    uint64_t last_hash;
    int last_logical_w;
    int last_logical_h;
    float last_opacity;
};

static const char *k_vert_src =
    "attribute vec2 a_pos;\n"
    "varying vec2 v_uv;\n"
    "void main() {\n"
    "    v_uv = a_pos * 0.5 + 0.5;\n"
    "    gl_Position = vec4(a_pos, 0.0, 1.0);\n"
    "}\n";

static const char *k_proxy_vert_src =
    "attribute vec2 a_pos;\n"
    "attribute vec2 a_uv;\n"
    "varying vec2 v_uv;\n"
    "void main() {\n"
    "    v_uv = a_uv;\n"
    "    gl_Position = vec4(a_pos, 0.0, 1.0);\n"
    "}\n";

/* Supersampled area-averaging + Contrast-Adaptive Sharpening (CAS-lite) downscaler.
 * Works identically for GL_TEXTURE_2D and GL_TEXTURE_EXTERNAL_OES (DMA-BUF/Vulkan/GTK4/Chromium). */
static const char *k_proxy_frag_body =
    "varying vec2 v_uv;\n"
    "uniform vec2 u_uv_min;\n"
    "uniform vec2 u_uv_max;\n"
    "uniform vec2 u_step;\n"
    "uniform vec2 u_texel;\n"
    "uniform float u_mode;\n"
    "uniform float u_opacity;\n"
    "uniform float u_force_opaque;\n"
    "vec4 sampleClamped(vec2 uv) {\n"
    "    vec2 pad = min(u_texel * 0.5, (u_uv_max - u_uv_min) * 0.49);\n"
    "    vec2 c = clamp(uv, u_uv_min + pad, u_uv_max - pad);\n"
    "    vec4 s = texture2D(u_tex, c);\n"
    "    if (u_force_opaque > 0.5) s.a = 1.0;\n"
    "    return s;\n"
    "}\n"
    "void main() {\n"
    "    vec4 col;\n"
    "    if (u_mode < 0.5) {\n"
    "        /* Zoomed in (>= 1.0x) or near-1:1: bilinear + gentle CAS edge crispness */\n"
    "        vec4 c = sampleClamped(v_uv);\n"
    "        vec4 n = sampleClamped(v_uv + vec2(0.0, -u_texel.y));\n"
    "        vec4 s = sampleClamped(v_uv + vec2(0.0,  u_texel.y));\n"
    "        vec4 w = sampleClamped(v_uv + vec2(-u_texel.x, 0.0));\n"
    "        vec4 e = sampleClamped(v_uv + vec2( u_texel.x, 0.0));\n"
    "        vec3 mn = min(c.rgb, min(min(n.rgb, s.rgb), min(w.rgb, e.rgb)));\n"
    "        vec3 mx = max(c.rgb, max(max(n.rgb, s.rgb), max(w.rgb, e.rgb)));\n"
    "        vec3 avg = (n.rgb + s.rgb + w.rgb + e.rgb) * 0.25;\n"
    "        vec3 sharp = clamp(c.rgb + (c.rgb - avg) * 0.20, mn, mx);\n"
    "        col = vec4(min(sharp, vec3(c.a)), c.a);\n"
    "    } else if (u_mode < 1.5) {\n"
    "        /* 0.55x .. 0.99x: 2x2 box supersample (4 bilinear taps = 4x4 texel support) + CAS */\n"
    "        vec2 h = u_step * 0.25;\n"
    "        vec4 s00 = sampleClamped(v_uv + vec2(-h.x, -h.y));\n"
    "        vec4 s10 = sampleClamped(v_uv + vec2( h.x, -h.y));\n"
    "        vec4 s01 = sampleClamped(v_uv + vec2(-h.x,  h.y));\n"
    "        vec4 s11 = sampleClamped(v_uv + vec2( h.x,  h.y));\n"
    "        vec4 base = (s00 + s10 + s01 + s11) * 0.25;\n"
    "        vec4 n = sampleClamped(v_uv + vec2(0.0, -u_step.y * 0.75));\n"
    "        vec4 s = sampleClamped(v_uv + vec2(0.0,  u_step.y * 0.75));\n"
    "        vec4 w = sampleClamped(v_uv + vec2(-u_step.x * 0.75, 0.0));\n"
    "        vec4 e = sampleClamped(v_uv + vec2( u_step.x * 0.75, 0.0));\n"
    "        vec3 mn = min(base.rgb, min(min(n.rgb, s.rgb), min(w.rgb, e.rgb)));\n"
    "        vec3 mx = max(base.rgb, max(max(n.rgb, s.rgb), max(w.rgb, e.rgb)));\n"
    "        vec3 avg = (n.rgb + s.rgb + w.rgb + e.rgb) * 0.25;\n"
    "        vec3 sharp = clamp(base.rgb + (base.rgb - avg) * 0.28, mn, mx);\n"
    "        col = vec4(min(sharp, vec3(base.a)), base.a);\n"
    "    } else if (u_mode < 2.5) {\n"
    "        /* 0.33x .. 0.55x: 3x3 tent-weighted supersample (9 bilinear taps) + CAS */\n"
    "        vec2 d = u_step * 0.3333;\n"
    "        vec4 c  = sampleClamped(v_uv);\n"
    "        vec4 n  = sampleClamped(v_uv + vec2(0.0, -d.y));\n"
    "        vec4 s  = sampleClamped(v_uv + vec2(0.0,  d.y));\n"
    "        vec4 w  = sampleClamped(v_uv + vec2(-d.x, 0.0));\n"
    "        vec4 e  = sampleClamped(v_uv + vec2( d.x, 0.0));\n"
    "        vec4 nw = sampleClamped(v_uv + vec2(-d.x, -d.y));\n"
    "        vec4 ne = sampleClamped(v_uv + vec2( d.x, -d.y));\n"
    "        vec4 sw = sampleClamped(v_uv + vec2(-d.x,  d.y));\n"
    "        vec4 se = sampleClamped(v_uv + vec2( d.x,  d.y));\n"
    "        vec4 base = (c * 4.0 + (n + s + w + e) * 2.0 + (nw + ne + sw + se)) / 16.0;\n"
    "        vec4 on = sampleClamped(v_uv + vec2(0.0, -u_step.y));\n"
    "        vec4 os = sampleClamped(v_uv + vec2(0.0,  u_step.y));\n"
    "        vec4 ow = sampleClamped(v_uv + vec2(-u_step.x, 0.0));\n"
    "        vec4 oe = sampleClamped(v_uv + vec2( u_step.x, 0.0));\n"
    "        vec3 mn = min(base.rgb, min(min(on.rgb, os.rgb), min(ow.rgb, oe.rgb)));\n"
    "        vec3 mx = max(base.rgb, max(max(on.rgb, os.rgb), max(ow.rgb, oe.rgb)));\n"
    "        vec3 avg = (on.rgb + os.rgb + ow.rgb + oe.rgb) * 0.25;\n"
    "        vec3 sharp = clamp(base.rgb + (base.rgb - avg) * 0.30, mn, mx);\n"
    "        col = vec4(min(sharp, vec3(base.a)), base.a);\n"
    "    } else {\n"
    "        /* < 0.33x bird's-eye overview: 4x4 stratified supersample (16 bilinear taps) + CAS */\n"
    "        vec4 sum = vec4(0.0);\n"
    "        for (int yi = 0; yi < 4; yi++) {\n"
    "            float fy = (float(yi) - 1.5) * 0.25;\n"
    "            for (int xi = 0; xi < 4; xi++) {\n"
    "                float fx = (float(xi) - 1.5) * 0.25;\n"
    "                sum += sampleClamped(v_uv + vec2(fx, fy) * u_step);\n"
    "            }\n"
    "        }\n"
    "        vec4 base = sum * 0.0625;\n"
    "        vec4 on = sampleClamped(v_uv + vec2(0.0, -u_step.y));\n"
    "        vec4 os = sampleClamped(v_uv + vec2(0.0,  u_step.y));\n"
    "        vec4 ow = sampleClamped(v_uv + vec2(-u_step.x, 0.0));\n"
    "        vec4 oe = sampleClamped(v_uv + vec2( u_step.x, 0.0));\n"
    "        vec3 mn = min(base.rgb, min(min(on.rgb, os.rgb), min(ow.rgb, oe.rgb)));\n"
    "        vec3 mx = max(base.rgb, max(max(on.rgb, os.rgb), max(ow.rgb, oe.rgb)));\n"
    "        vec3 avg = (on.rgb + os.rgb + ow.rgb + oe.rgb) * 0.25;\n"
    "        vec3 sharp = clamp(base.rgb + (base.rgb - avg) * 0.28, mn, mx);\n"
    "        col = vec4(min(sharp, vec3(base.a)), base.a);\n"
    "    }\n"
    "    gl_FragColor = col * u_opacity;\n"
    "}\n";

struct saved_gl_state {
    GLint prog;
    GLint fbo;
    GLint vbo;
    GLint active_tex;
    GLint tex0_2d;
    GLint vp[4];
    GLint blend_src_rgb;
    GLint blend_dst_rgb;
    GLint blend_src_a;
    GLint blend_dst_a;
    GLfloat clear_col[4];
    GLboolean blend;
    GLboolean scissor;
    GLboolean depth;
    GLboolean cull;
};

static void save_gl_state(struct saved_gl_state *st) {
    glGetIntegerv(GL_CURRENT_PROGRAM, &st->prog);
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &st->fbo);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &st->vbo);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &st->active_tex);
    glActiveTexture(GL_TEXTURE0);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &st->tex0_2d);
    glGetIntegerv(GL_VIEWPORT, st->vp);
    glGetIntegerv(GL_BLEND_SRC_RGB, &st->blend_src_rgb);
    glGetIntegerv(GL_BLEND_DST_RGB, &st->blend_dst_rgb);
    glGetIntegerv(GL_BLEND_SRC_ALPHA, &st->blend_src_a);
    glGetIntegerv(GL_BLEND_DST_ALPHA, &st->blend_dst_a);
    glGetFloatv(GL_COLOR_CLEAR_VALUE, st->clear_col);
    st->blend = glIsEnabled(GL_BLEND);
    st->scissor = glIsEnabled(GL_SCISSOR_TEST);
    st->depth = glIsEnabled(GL_DEPTH_TEST);
    st->cull = glIsEnabled(GL_CULL_FACE);
}

static void restore_gl_state(const struct saved_gl_state *st) {
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, (GLuint)st->tex0_2d);
    glActiveTexture((GLenum)st->active_tex);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)st->vbo);
    glUseProgram((GLuint)st->prog);
    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)st->fbo);
    glViewport(st->vp[0], st->vp[1], st->vp[2], st->vp[3]);
    glBlendFuncSeparate(
        (GLenum)st->blend_src_rgb, (GLenum)st->blend_dst_rgb,
        (GLenum)st->blend_src_a, (GLenum)st->blend_dst_a);
    glClearColor(st->clear_col[0], st->clear_col[1], st->clear_col[2], st->clear_col[3]);
    if (st->blend) glEnable(GL_BLEND); else glDisable(GL_BLEND);
    if (st->scissor) glEnable(GL_SCISSOR_TEST); else glDisable(GL_SCISSOR_TEST);
    if (st->depth) glEnable(GL_DEPTH_TEST); else glDisable(GL_DEPTH_TEST);
    if (st->cull) glEnable(GL_CULL_FACE); else glDisable(GL_CULL_FACE);
}

static GLuint compile_stage(GLenum type, const char *src, const char *label) {
    GLuint sh = glCreateShader(type);
    if (!sh) return 0;
    glShaderSource(sh, 1, &src, NULL);
    glCompileShader(sh);

    GLint ok = 0;
    glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log_buf[1024];
        GLsizei len = 0;
        glGetShaderInfoLog(sh, (GLsizei)sizeof(log_buf) - 1, &len, log_buf);
        log_buf[len > 0 ? len : 0] = '\0';
        wlr_log(WLR_ERROR, "canvas_shader: compile failed (%s):\n%s", label, log_buf);
        glDeleteShader(sh);
        return 0;
    }
    return sh;
}

static bool build_proxy_prog(struct proxy_prog *pp, bool external_oes) {
    const char *header = external_oes
        ? "#extension GL_OES_EGL_image_external : require\nprecision highp float;\nuniform samplerExternalOES u_tex;\n"
        : "precision highp float;\nuniform sampler2D u_tex;\n";

    size_t hlen = strlen(header);
    size_t blen = strlen(k_proxy_frag_body);
    char *fsrc = (char *)malloc(hlen + blen + 1);
    if (!fsrc) return false;
    memcpy(fsrc, header, hlen);
    memcpy(fsrc + hlen, k_proxy_frag_body, blen + 1);

    GLuint vs = compile_stage(GL_VERTEX_SHADER, k_proxy_vert_src, "proxy_vert");
    GLuint fs = compile_stage(GL_FRAGMENT_SHADER, fsrc, external_oes ? "proxy_frag_ext" : "proxy_frag_2d");
    free(fsrc);
    if (!vs || !fs) {
        if (vs) glDeleteShader(vs);
        if (fs) glDeleteShader(fs);
        return false;
    }

    GLuint prog = glCreateProgram();
    if (!prog) {
        glDeleteShader(vs);
        glDeleteShader(fs);
        return false;
    }
    glAttachShader(prog, vs);
    glAttachShader(prog, fs);
    glBindAttribLocation(prog, 0, "a_pos");
    glBindAttribLocation(prog, 1, "a_uv");
    glLinkProgram(prog);
    glDeleteShader(vs);
    glDeleteShader(fs);

    GLint linked = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &linked);
    if (!linked) {
        glDeleteProgram(prog);
        return false;
    }

    pp->program = prog;
    pp->loc_pos = glGetAttribLocation(prog, "a_pos");
    pp->loc_uv = glGetAttribLocation(prog, "a_uv");
    pp->loc_tex = glGetUniformLocation(prog, "u_tex");
    pp->loc_uv_min = glGetUniformLocation(prog, "u_uv_min");
    pp->loc_uv_max = glGetUniformLocation(prog, "u_uv_max");
    pp->loc_step = glGetUniformLocation(prog, "u_step");
    pp->loc_texel = glGetUniformLocation(prog, "u_texel");
    pp->loc_mode = glGetUniformLocation(prog, "u_mode");
    pp->loc_opacity = glGetUniformLocation(prog, "u_opacity");
    pp->loc_force_opaque = glGetUniformLocation(prog, "u_force_opaque");
    return true;
}

static void ensure_proxy_programs_in_current_ctx(struct pwm_canvas_shader *cs) {
    if (cs->proxy_inited) return;
    cs->proxy_inited = true;
    (void)build_proxy_prog(&cs->proxy_2d, false);
    const char *exts = (const char *)glGetString(GL_EXTENSIONS);
    if (exts && strstr(exts, "GL_OES_EGL_image_external") != NULL) {
        (void)build_proxy_prog(&cs->proxy_ext, true);
    }
    if (!cs->proxy_vbo) {
        glGenBuffers(1, &cs->proxy_vbo);
    }
    wlr_log(WLR_INFO, "canvas_shader: window proxy shaders ready (2d=%u, ext=%u)",
            cs->proxy_2d.program, cs->proxy_ext.program);
}

static void delete_gl_objects_in_current_ctx(struct pwm_canvas_shader *cs, bool include_proxy) {
    if (cs->program) {
        glDeleteProgram(cs->program);
        cs->program = 0;
    }
    if (cs->vbo) {
        glDeleteBuffers(1, &cs->vbo);
        cs->vbo = 0;
    }
    if (cs->dummy_tex) {
        glDeleteTextures(1, &cs->dummy_tex);
        cs->dummy_tex = 0;
    }
    if (include_proxy) {
        if (cs->proxy_2d.program) {
            glDeleteProgram(cs->proxy_2d.program);
            cs->proxy_2d.program = 0;
        }
        if (cs->proxy_ext.program) {
            glDeleteProgram(cs->proxy_ext.program);
            cs->proxy_ext.program = 0;
        }
        if (cs->proxy_vbo) {
            glDeleteBuffers(1, &cs->proxy_vbo);
            cs->proxy_vbo = 0;
        }
        cs->proxy_inited = false;
    }
}

static bool compile_program_in_current_ctx(struct pwm_canvas_shader *cs) {
    if (cs->program) {
        glDeleteProgram(cs->program);
        cs->program = 0;
    }
    if (!cs->source) {
        cs->compile_failed = true;
        return false;
    }

    GLuint vs = compile_stage(GL_VERTEX_SHADER, k_vert_src, "vertex");
    if (!vs) {
        cs->compile_failed = true;
        return false;
    }
    GLuint fs = compile_stage(GL_FRAGMENT_SHADER, cs->source, cs->path[0] ? cs->path : "fragment");
    if (!fs) {
        glDeleteShader(vs);
        cs->compile_failed = true;
        return false;
    }

    GLuint prog = glCreateProgram();
    if (!prog) {
        glDeleteShader(vs);
        glDeleteShader(fs);
        cs->compile_failed = true;
        return false;
    }

    glAttachShader(prog, vs);
    glAttachShader(prog, fs);
    glBindAttribLocation(prog, 0, "a_pos");
    glLinkProgram(prog);
    glDeleteShader(vs);
    glDeleteShader(fs);

    GLint linked = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log_buf[1024];
        GLsizei len = 0;
        glGetProgramInfoLog(prog, (GLsizei)sizeof(log_buf) - 1, &len, log_buf);
        log_buf[len > 0 ? len : 0] = '\0';
        wlr_log(WLR_ERROR, "canvas_shader: link failed (%s):\n%s", cs->path, log_buf);
        glDeleteProgram(prog);
        cs->compile_failed = true;
        return false;
    }

    cs->program = prog;
    cs->loc_pos = glGetAttribLocation(prog, "a_pos");
    cs->loc_resolution = glGetUniformLocation(prog, "u_resolution");
    cs->loc_camera = glGetUniformLocation(prog, "u_camera");
    cs->loc_zoom = glGetUniformLocation(prog, "u_zoom");
    cs->loc_time = glGetUniformLocation(prog, "u_time");
    cs->loc_mouse = glGetUniformLocation(prog, "u_mouse");
    cs->loc_bg_color = glGetUniformLocation(prog, "u_bg_color");
    cs->loc_accent_color = glGetUniformLocation(prog, "u_accent_color");
    cs->loc_wallpaper = glGetUniformLocation(prog, "u_wallpaper");
    cs->loc_wallpaper_size = glGetUniformLocation(prog, "u_wallpaper_size");
    cs->loc_has_wallpaper = glGetUniformLocation(prog, "u_has_wallpaper");
    cs->uses_time = (cs->loc_time >= 0);
    cs->uses_mouse = (cs->loc_mouse >= 0);

    if (!cs->vbo) {
        static const GLfloat quad[8] = {
            -1.0f, -1.0f,
             1.0f, -1.0f,
            -1.0f,  1.0f,
             1.0f,  1.0f,
        };
        glGenBuffers(1, &cs->vbo);
        glBindBuffer(GL_ARRAY_BUFFER, cs->vbo);
        glBufferData(GL_ARRAY_BUFFER, sizeof(quad), quad, GL_STATIC_DRAW);
    }

    if (!cs->dummy_tex) {
        static const uint8_t px[4] = { 0, 0, 0, 0 };
        glGenTextures(1, &cs->dummy_tex);
        glBindTexture(GL_TEXTURE_2D, cs->dummy_tex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, px);
    }

    cs->source_dirty = false;
    cs->compile_failed = false;
    wlr_log(WLR_INFO, "canvas_shader: compiled %s (u_time=%d, u_mouse=%d)",
            cs->path, cs->uses_time ? 1 : 0, cs->uses_mouse ? 1 : 0);
    return true;
}

static bool ensure_swapchain_generic(
    struct wlr_swapchain **sc_ptr,
    int *sc_w,
    int *sc_h,
    struct wlr_renderer *renderer,
    struct wlr_allocator *allocator,
    int w,
    int h)
{
    if (w <= 0 || h <= 0) return false;
    if (*sc_ptr && *sc_w == w && *sc_h == h) return true;

    if (*sc_ptr) {
        wlr_swapchain_destroy(*sc_ptr);
        *sc_ptr = NULL;
        *sc_w = 0;
        *sc_h = 0;
    }

    const struct wlr_drm_format_set *fmts =
        wlr_renderer_get_texture_formats(renderer, allocator->buffer_caps);
    if (!fmts) return false;

    const struct wlr_drm_format *fmt = wlr_drm_format_set_get(fmts, DRM_FORMAT_ARGB8888);
    if (!fmt) fmt = wlr_drm_format_set_get(fmts, DRM_FORMAT_XRGB8888);
    if (!fmt) return false;

    *sc_ptr = wlr_swapchain_create(allocator, w, h, fmt);
    if (!*sc_ptr) {
        wlr_log(WLR_ERROR, "canvas_shader: wlr_swapchain_create(%dx%d) failed", w, h);
        return false;
    }
    *sc_w = w;
    *sc_h = h;
    return true;
}

struct pwm_canvas_shader *pwm_canvas_shader_create(void) {
    return (struct pwm_canvas_shader *)calloc(1, sizeof(struct pwm_canvas_shader));
}

void pwm_canvas_shader_clear(struct pwm_canvas_shader *cs, struct wlr_renderer *renderer) {
    if (!cs) return;
    free(cs->source);
    cs->source = NULL;
    cs->path[0] = '\0';
    cs->source_dirty = false;
    cs->compile_failed = false;
    cs->uses_time = false;
    cs->uses_mouse = false;

    if (renderer && cs->swapchain && (cs->program || cs->vbo || cs->dummy_tex)) {
        struct wlr_buffer *buf = wlr_swapchain_acquire(cs->swapchain);
        if (buf) {
            struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(renderer, buf, NULL);
            if (pass) {
                delete_gl_objects_in_current_ctx(cs, false);
                wlr_render_pass_submit(pass);
            }
            wlr_buffer_unlock(buf);
        }
    }
    cs->program = 0;
    cs->vbo = 0;
    cs->dummy_tex = 0;

    if (cs->swapchain) {
        wlr_swapchain_destroy(cs->swapchain);
        cs->swapchain = NULL;
        cs->sc_w = 0;
        cs->sc_h = 0;
    }
}

void pwm_canvas_shader_destroy(struct pwm_canvas_shader *cs, struct wlr_renderer *renderer) {
    if (!cs) return;
    if (renderer && cs->swapchain) {
        struct wlr_buffer *buf = wlr_swapchain_acquire(cs->swapchain);
        if (buf) {
            struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(renderer, buf, NULL);
            if (pass) {
                delete_gl_objects_in_current_ctx(cs, true);
                wlr_render_pass_submit(pass);
            }
            wlr_buffer_unlock(buf);
        }
    }
    pwm_canvas_shader_clear(cs, renderer);
    if (cs->wp_tex) {
        wlr_texture_destroy(cs->wp_tex);
        cs->wp_tex = NULL;
    }
    free(cs);
}

bool pwm_canvas_shader_load_file(struct pwm_canvas_shader *cs, const char *path) {
    if (!cs || !path || !path[0]) return false;

    FILE *f = fopen(path, "rb");
    if (!f) {
        wlr_log(WLR_ERROR, "canvas_shader: failed to open %s", path);
        return false;
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return false;
    }
    long sz = ftell(f);
    if (sz <= 0 || sz > 512 * 1024) {
        fclose(f);
        wlr_log(WLR_ERROR, "canvas_shader: invalid file size (%ld) for %s", sz, path);
        return false;
    }
    rewind(f);

    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) {
        fclose(f);
        return false;
    }
    size_t rd = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    buf[rd] = '\0';

    free(cs->source);
    cs->source = buf;
    snprintf(cs->path, sizeof(cs->path), "%s", path);
    cs->uses_time = false;
    cs->uses_mouse = false;
    cs->source_dirty = true;
    cs->compile_failed = false;
    return true;
}

void pwm_canvas_shader_set_wallpaper(
    struct pwm_canvas_shader *cs,
    struct wlr_renderer *renderer,
    struct wlr_buffer *wp_buf,
    int wp_w,
    int wp_h)
{
    if (!cs) return;
    if (cs->wp_tex) {
        wlr_texture_destroy(cs->wp_tex);
        cs->wp_tex = NULL;
    }
    cs->wp_w = 0;
    cs->wp_h = 0;
    if (!renderer || !wp_buf || wp_w <= 0 || wp_h <= 0) return;

    cs->wp_tex = fx_texture_from_buffer(renderer, wp_buf);
    if (cs->wp_tex) {
        cs->wp_w = wp_w;
        cs->wp_h = wp_h;
    }
}

bool pwm_canvas_shader_is_ready(const struct pwm_canvas_shader *cs) {
    return cs && cs->source != NULL && !cs->compile_failed;
}

bool pwm_canvas_shader_uses_time(const struct pwm_canvas_shader *cs) {
    return cs && cs->source != NULL && !cs->compile_failed && cs->uses_time;
}

bool pwm_canvas_shader_uses_mouse(const struct pwm_canvas_shader *cs) {
    return cs && cs->source != NULL && !cs->compile_failed && cs->uses_mouse;
}

bool pwm_canvas_shader_render(
    struct pwm_canvas_shader *cs,
    struct wlr_renderer *renderer,
    struct wlr_allocator *allocator,
    struct wlr_scene_buffer *target_node,
    const struct pwm_canvas_shader_params *params)
{
    if (!cs || !renderer || !allocator || !target_node || !params) return false;
    if (!cs->source || cs->compile_failed) return false;
    if (params->out_w <= 0 || params->out_h <= 0) return false;

    float sc = params->scale;
    if (sc < 0.25f) sc = 0.25f;
    if (sc > 1.0f) sc = 1.0f;
    int rw = (int)lroundf((float)params->out_w * sc);
    int rh = (int)lroundf((float)params->out_h * sc);
    if (rw < 64) rw = 64;
    if (rh < 64) rh = 64;

    if (!ensure_swapchain_generic(&cs->swapchain, &cs->sc_w, &cs->sc_h, renderer, allocator, rw, rh)) {
        return false;
    }

    struct wlr_buffer *dst = wlr_swapchain_acquire(cs->swapchain);
    if (!dst) return false;

    struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(renderer, dst, NULL);
    if (!pass) {
        wlr_buffer_unlock(dst);
        return false;
    }

    struct saved_gl_state st;
    save_gl_state(&st);

    bool ok = true;
    if (cs->source_dirty || cs->program == 0) {
        ok = compile_program_in_current_ctx(cs);
    }

    if (ok && cs->program != 0 && cs->vbo != 0) {
        GLuint fbo = fx_renderer_get_buffer_fbo(renderer, dst);
        if (fbo != 0) {
            glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        }
        glViewport(0, 0, rw, rh);
        glDisable(GL_BLEND);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_CULL_FACE);

        glUseProgram(cs->program);

        if (cs->loc_resolution >= 0) {
            glUniform2f(cs->loc_resolution, (float)params->out_w, (float)params->out_h);
        }
        if (cs->loc_camera >= 0) {
            glUniform2f(cs->loc_camera, params->cam_x, params->cam_y);
        }
        if (cs->loc_zoom >= 0) {
            glUniform1f(cs->loc_zoom, params->zoom);
        }
        if (cs->loc_time >= 0) {
            glUniform1f(cs->loc_time, params->time_sec);
        }
        if (cs->loc_mouse >= 0) {
            glUniform2f(cs->loc_mouse, params->mouse_x, params->mouse_y);
        }
        if (cs->loc_bg_color >= 0) {
            glUniform4fv(cs->loc_bg_color, 1, params->bg_color);
        }
        if (cs->loc_accent_color >= 0) {
            glUniform4fv(cs->loc_accent_color, 1, params->accent_color);
        }

        GLuint wp_gl_tex = cs->dummy_tex;
        float has_wp = 0.0f;
        if (cs->wp_tex) {
            struct fx_texture_attribs attribs;
            fx_texture_get_attribs(cs->wp_tex, &attribs);
            if (attribs.target == GL_TEXTURE_2D && attribs.tex != 0) {
                wp_gl_tex = attribs.tex;
                has_wp = 1.0f;
            }
        }
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, wp_gl_tex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        if (cs->loc_wallpaper >= 0) {
            glUniform1i(cs->loc_wallpaper, 0);
        }
        if (cs->loc_wallpaper_size >= 0) {
            glUniform2f(cs->loc_wallpaper_size, (float)cs->wp_w, (float)cs->wp_h);
        }
        if (cs->loc_has_wallpaper >= 0) {
            glUniform1f(cs->loc_has_wallpaper, has_wp);
        }

        glBindBuffer(GL_ARRAY_BUFFER, cs->vbo);
        if (cs->loc_pos >= 0) {
            glEnableVertexAttribArray((GLuint)cs->loc_pos);
            glVertexAttribPointer((GLuint)cs->loc_pos, 2, GL_FLOAT, GL_FALSE, 0, (const void *)0);
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
            glDisableVertexAttribArray((GLuint)cs->loc_pos);
        }
    }

    restore_gl_state(&st);

    bool submitted = wlr_render_pass_submit(pass);
    if (ok && submitted) {
        wlr_scene_buffer_set_buffer(target_node, dst);
        wlr_scene_buffer_set_dest_size(target_node, params->out_w, params->out_h);
    }
    wlr_buffer_unlock(dst);
    return ok && submitted;
}

/* ============================================================================
 * Per-window GPU supersampled proxy for crisp zoomed Canvas windows (GTK/CSD/Subsurface safe)
 * ============================================================================ */

#define MAX_PROXY_BUFS 64

struct proxy_buf_item {
    struct wlr_scene_buffer *scene_buf;
    int ox;
    int oy;
    int bw;
    int bh;
};

struct proxy_collect_ctx {
    struct proxy_buf_item items[MAX_PROXY_BUFS];
    int count;
    uint64_t hash;
};

static inline uint64_t fnv_mix(uint64_t h, uint64_t v) {
    h ^= v;
    h *= 1099511628211ULL;
    return h;
}

static void walk_scene_tree_recursive(
    struct wlr_scene_tree *tree,
    int ox,
    int oy,
    bool is_root,
    struct proxy_collect_ctx *ctx,
    bool collect_items)
{
    if (!tree) return;
    if (!is_root && !tree->node.enabled) return;

    struct wlr_scene_node *child;
    wl_list_for_each(child, &tree->children, link) {
        if (!child->enabled) continue;
        int cx = ox + child->x;
        int cy = oy + child->y;
        if (child->type == WLR_SCENE_NODE_TREE) {
            struct wlr_scene_tree *sub = wlr_scene_tree_from_node(child);
            walk_scene_tree_recursive(sub, cx, cy, false, ctx, collect_items);
        } else if (child->type == WLR_SCENE_NODE_BUFFER) {
            struct wlr_scene_buffer *sb = wlr_scene_buffer_from_node(child);
            if (!sb->buffer) continue;
            int bw = sb->dst_width;
            int bh = sb->dst_height;
            uint32_t seq = 0;
            struct wlr_scene_surface *ss = wlr_scene_surface_try_from_buffer(sb);
            if (ss && ss->surface) {
                seq = ss->surface->current.seq;
                if (bw <= 0 || bh <= 0) {
                    bw = ss->surface->current.width;
                    bh = ss->surface->current.height;
                }
            }
            if (bw <= 0 || bh <= 0) {
                bw = sb->buffer->width;
                bh = sb->buffer->height;
            }
            if (bw <= 0 || bh <= 0) continue;

            ctx->hash = fnv_mix(ctx->hash, (uint64_t)(uintptr_t)sb->buffer);
            ctx->hash = fnv_mix(ctx->hash, (uint64_t)seq);
            ctx->hash = fnv_mix(ctx->hash, (uint64_t)(uint32_t)cx | ((uint64_t)(uint32_t)cy << 32));
            ctx->hash = fnv_mix(ctx->hash, (uint64_t)(uint32_t)bw | ((uint64_t)(uint32_t)bh << 32));
            ctx->hash = fnv_mix(ctx->hash, (uint64_t)(int32_t)lround(sb->src_box.x * 16.0));
            ctx->hash = fnv_mix(ctx->hash, (uint64_t)(int32_t)lround(sb->src_box.y * 16.0));
            ctx->hash = fnv_mix(ctx->hash, (uint64_t)(int32_t)lround(sb->src_box.width * 16.0));
            ctx->hash = fnv_mix(ctx->hash, (uint64_t)(int32_t)lround(sb->src_box.height * 16.0));

            if (collect_items && ctx->count < MAX_PROXY_BUFS) {
                ctx->items[ctx->count++] = (struct proxy_buf_item){
                    .scene_buf = sb,
                    .ox = cx,
                    .oy = cy,
                    .bw = bw,
                    .bh = bh,
                };
            }
        }
    }
}

struct pwm_window_proxy *pwm_window_proxy_create(void) {
    return (struct pwm_window_proxy *)calloc(1, sizeof(struct pwm_window_proxy));
}

void pwm_window_proxy_release(struct pwm_window_proxy *wp, struct wlr_scene_buffer *target_node) {
    if (target_node) {
        wlr_scene_buffer_set_buffer(target_node, NULL);
        wlr_scene_node_set_enabled(&target_node->node, false);
    }
    if (!wp) return;
    if (wp->swapchain) {
        wlr_swapchain_destroy(wp->swapchain);
        wp->swapchain = NULL;
    }
    wp->sc_w = 0;
    wp->sc_h = 0;
    wp->last_hash = 0;
    wp->last_logical_w = 0;
    wp->last_logical_h = 0;
}

void pwm_window_proxy_destroy(struct pwm_window_proxy *wp, struct wlr_scene_buffer *target_node) {
    if (!wp) return;
    pwm_window_proxy_release(wp, target_node);
    free(wp);
}

uint64_t pwm_window_proxy_tree_hash(struct wlr_scene_tree *xdg_tree) {
    struct proxy_collect_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.hash = 14695981039346656037ULL;
    walk_scene_tree_recursive(xdg_tree, 0, 0, true, &ctx, false);
    return ctx.hash;
}

bool pwm_window_proxy_render(
    struct pwm_canvas_shader *cs,
    struct pwm_window_proxy *wp,
    struct wlr_renderer *renderer,
    struct wlr_allocator *allocator,
    struct wlr_scene_tree *xdg_tree,
    struct wlr_scene_buffer *target_node,
    int logical_w,
    int logical_h,
    int dst_w,
    int dst_h,
    float zoom,
    float opacity)
{
    if (!cs || !wp || !renderer || !allocator || !xdg_tree || !target_node) return false;
    if (logical_w <= 0 || logical_h <= 0 || dst_w <= 0 || dst_h <= 0) return false;

    struct proxy_collect_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.hash = 14695981039346656037ULL;
    walk_scene_tree_recursive(xdg_tree, 0, 0, true, &ctx, true);

    /* Fast path: if size, tree content hash, and opacity are unchanged, reuse existing GPU buffer */
    if (wp->swapchain &&
        wp->sc_w == dst_w &&
        wp->sc_h == dst_h &&
        wp->last_hash == ctx.hash &&
        wp->last_logical_w == logical_w &&
        wp->last_logical_h == logical_h &&
        fabsf(wp->last_opacity - opacity) < 0.002f &&
        target_node->buffer != NULL)
    {
        return true;
    }

    if (!ensure_swapchain_generic(&wp->swapchain, &wp->sc_w, &wp->sc_h, renderer, allocator, dst_w, dst_h)) {
        return false;
    }

    /* Acquire GPU textures for each surface BEFORE entering the render pass */
    struct wlr_texture *textures[MAX_PROXY_BUFS];
    bool own_tex[MAX_PROXY_BUFS];
    for (int i = 0; i < ctx.count; i++) {
        struct wlr_scene_buffer *sb = ctx.items[i].scene_buf;
        textures[i] = NULL;
        own_tex[i] = false;

        /* Ensure implicit-sync Vulkan/DMA-BUF surfaces have finished writing before sampling */
        struct wlr_dmabuf_attributes dmabuf;
        if (wlr_buffer_get_dmabuf(sb->buffer, &dmabuf) && dmabuf.n_planes > 0 && dmabuf.fd[0] >= 0) {
            (void)pwm_dmabuf_wait_read(dmabuf.fd[0], 4);
        }

        textures[i] = fx_texture_from_buffer(renderer, sb->buffer);
        if (textures[i]) {
            own_tex[i] = true;
        }
    }

    struct wlr_buffer *dst = wlr_swapchain_acquire(wp->swapchain);
    if (!dst) {
        for (int i = 0; i < ctx.count; i++) {
            if (own_tex[i] && textures[i]) wlr_texture_destroy(textures[i]);
        }
        return false;
    }

    struct wlr_render_pass *pass = wlr_renderer_begin_buffer_pass(renderer, dst, NULL);
    if (!pass) {
        wlr_buffer_unlock(dst);
        for (int i = 0; i < ctx.count; i++) {
            if (own_tex[i] && textures[i]) wlr_texture_destroy(textures[i]);
        }
        return false;
    }

    struct saved_gl_state st;
    save_gl_state(&st);

    ensure_proxy_programs_in_current_ctx(cs);

    GLuint fbo = fx_renderer_get_buffer_fbo(renderer, dst);
    if (fbo != 0) {
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    }
    glViewport(0, 0, dst_w, dst_h);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_CULL_FACE);

    glClearColor(0.0f, 0.0f, 0.0f, 0.0f);
    glClear(GL_COLOR_BUFFER_BIT);

    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);

    float mode = 0.0f;
    if (zoom < 0.33f) mode = 3.0f;
    else if (zoom < 0.55f) mode = 2.0f;
    else if (zoom < 0.99f) mode = 1.0f;

    float inv_lw = 1.0f / (float)logical_w;
    float inv_lh = 1.0f / (float)logical_h;

    for (int i = 0; i < ctx.count; i++) {
        if (!textures[i]) continue;
        struct wlr_scene_buffer *sb = ctx.items[i].scene_buf;
        struct fx_texture_attribs attribs;
        fx_texture_get_attribs(textures[i], &attribs);
        if (attribs.tex == 0) continue;

        bool is_ext = (attribs.target == GL_TEXTURE_EXTERNAL_OES);
        struct proxy_prog *pp = is_ext ? &cs->proxy_ext : &cs->proxy_2d;
        if (pp->program == 0) continue;

        float x0 = (float)ctx.items[i].ox * inv_lw * 2.0f - 1.0f;
        float x1 = (float)(ctx.items[i].ox + ctx.items[i].bw) * inv_lw * 2.0f - 1.0f;
        float y0 = (float)ctx.items[i].oy * inv_lh * 2.0f - 1.0f;
        float y1 = (float)(ctx.items[i].oy + ctx.items[i].bh) * inv_lh * 2.0f - 1.0f;

        /* Skip subsurfaces completely outside the clipped window geometry */
        if (x1 <= -1.0f || x0 >= 1.0f || y1 <= -1.0f || y0 >= 1.0f) continue;

        float tw = (float)(sb->buffer->width > 0 ? sb->buffer->width : 1);
        float th = (float)(sb->buffer->height > 0 ? sb->buffer->height : 1);
        float u0 = 0.0f, u1 = 1.0f, v0 = 0.0f, v1 = 1.0f;
        if (sb->src_box.width > 0.0 && sb->src_box.height > 0.0) {
            u0 = (float)(sb->src_box.x / (double)tw);
            u1 = (float)((sb->src_box.x + sb->src_box.width) / (double)tw);
            v0 = (float)(sb->src_box.y / (double)th);
            v1 = (float)((sb->src_box.y + sb->src_box.height) / (double)th);
        }

        /* Honor Wayland buffer transforms (e.g. FLIPPED_180 Y-inverted EGL surfaces) */
        float tl_u = u0, tl_v = v0;
        float tr_u = u1, tr_v = v0;
        float bl_u = u0, bl_v = v1;
        float br_u = u1, br_v = v1;
        switch (sb->transform) {
            case WL_OUTPUT_TRANSFORM_180:
                tl_u = u1; tl_v = v1; tr_u = u0; tr_v = v1;
                bl_u = u1; bl_v = v0; br_u = u0; br_v = v0;
                break;
            case WL_OUTPUT_TRANSFORM_FLIPPED:
                tl_u = u1; tl_v = v0; tr_u = u0; tr_v = v0;
                bl_u = u1; bl_v = v1; br_u = u0; br_v = v1;
                break;
            case WL_OUTPUT_TRANSFORM_FLIPPED_180:
                tl_u = u0; tl_v = v1; tr_u = u1; tr_v = v1;
                bl_u = u0; bl_v = v0; br_u = u1; br_v = v0;
                break;
            default:
                break;
        }

        const GLfloat verts[16] = {
            x0, y0, tl_u, tl_v,
            x1, y0, tr_u, tr_v,
            x0, y1, bl_u, bl_v,
            x1, y1, br_u, br_v,
        };

        float uv_min_x = fminf(u0, u1);
        float uv_max_x = fmaxf(u0, u1);
        float uv_min_y = fminf(v0, v1);
        float uv_max_y = fmaxf(v0, v1);

        float dst_sub_w = fmaxf(1.0f, (float)ctx.items[i].bw * ((float)dst_w * inv_lw));
        float dst_sub_h = fmaxf(1.0f, (float)ctx.items[i].bh * ((float)dst_h * inv_lh));
        float step_u = (uv_max_x - uv_min_x) / dst_sub_w;
        float step_v = (uv_max_y - uv_min_y) / dst_sub_h;

        glUseProgram(pp->program);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(attribs.target, attribs.tex);
        glTexParameteri(attribs.target, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(attribs.target, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(attribs.target, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(attribs.target, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

        if (pp->loc_tex >= 0) glUniform1i(pp->loc_tex, 0);
        if (pp->loc_uv_min >= 0) glUniform2f(pp->loc_uv_min, uv_min_x, uv_min_y);
        if (pp->loc_uv_max >= 0) glUniform2f(pp->loc_uv_max, uv_max_x, uv_max_y);
        if (pp->loc_step >= 0) glUniform2f(pp->loc_step, step_u, step_v);
        if (pp->loc_texel >= 0) glUniform2f(pp->loc_texel, 1.0f / tw, 1.0f / th);
        if (pp->loc_mode >= 0) glUniform1f(pp->loc_mode, mode);
        if (pp->loc_opacity >= 0) glUniform1f(pp->loc_opacity, sb->opacity * opacity);
        if (pp->loc_force_opaque >= 0) glUniform1f(pp->loc_force_opaque, attribs.has_alpha ? 0.0f : 1.0f);

        glBindBuffer(GL_ARRAY_BUFFER, cs->proxy_vbo);
        glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STREAM_DRAW);
        if (pp->loc_pos >= 0) {
            glEnableVertexAttribArray((GLuint)pp->loc_pos);
            glVertexAttribPointer((GLuint)pp->loc_pos, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(GLfloat), (const void *)0);
        }
        if (pp->loc_uv >= 0) {
            glEnableVertexAttribArray((GLuint)pp->loc_uv);
            glVertexAttribPointer((GLuint)pp->loc_uv, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(GLfloat), (const void *)(2 * sizeof(GLfloat)));
        }
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        if (pp->loc_pos >= 0) glDisableVertexAttribArray((GLuint)pp->loc_pos);
        if (pp->loc_uv >= 0) glDisableVertexAttribArray((GLuint)pp->loc_uv);
    }

    restore_gl_state(&st);

    bool submitted = wlr_render_pass_submit(pass);

    for (int i = 0; i < ctx.count; i++) {
        if (own_tex[i] && textures[i]) {
            wlr_texture_destroy(textures[i]);
        }
    }

    if (submitted) {
        wlr_scene_buffer_set_buffer(target_node, dst);
        wlr_scene_buffer_set_dest_size(target_node, dst_w, dst_h);
        wp->last_hash = ctx.hash;
        wp->last_logical_w = logical_w;
        wp->last_logical_h = logical_h;
        wp->last_opacity = opacity;
    }
    wlr_buffer_unlock(dst);
    return submitted;
}
