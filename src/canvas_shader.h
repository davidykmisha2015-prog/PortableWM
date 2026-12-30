#ifndef PORTABLEWM_CANVAS_SHADER_H
#define PORTABLEWM_CANVAS_SHADER_H

#include <stdbool.h>
#include <stdint.h>

struct wlr_allocator;
struct wlr_buffer;
struct wlr_renderer;
struct wlr_scene_buffer;
struct wlr_scene_tree;

struct pwm_canvas_shader;
struct pwm_window_proxy;

struct pwm_canvas_shader_params {
    int out_w;
    int out_h;
    float scale;          /* 0.25 .. 1.0 render resolution scale */
    float cam_x;          /* world X at screen (0,0) */
    float cam_y;          /* world Y at screen (0,0) */
    float zoom;           /* canvas zoom (0.2 .. 1.5) */
    float time_sec;       /* elapsed seconds */
    float mouse_x;        /* cursor screen X */
    float mouse_y;        /* cursor screen Y */
    float bg_color[4];    /* background_color RGBA */
    float accent_color[4];/* border_color_active RGBA */
};

struct pwm_canvas_shader *pwm_canvas_shader_create(void);
void pwm_canvas_shader_destroy(struct pwm_canvas_shader *cs, struct wlr_renderer *renderer);

/* Load GLSL fragment shader source from file path (compiles lazily on next GPU render). */
bool pwm_canvas_shader_load_file(struct pwm_canvas_shader *cs, const char *path);

/* Disable shader and release source/buffers (keeps ctx reusable). */
void pwm_canvas_shader_clear(struct pwm_canvas_shader *cs, struct wlr_renderer *renderer);

/* Update optional wallpaper texture bound as u_wallpaper. Pass wp_buf=NULL to clear. */
void pwm_canvas_shader_set_wallpaper(
    struct pwm_canvas_shader *cs,
    struct wlr_renderer *renderer,
    struct wlr_buffer *wp_buf,
    int wp_w,
    int wp_h);

/* True when a shader file is loaded and did not fail compilation. */
bool pwm_canvas_shader_is_ready(const struct pwm_canvas_shader *cs);

/* True when the compiled GLSL program actively uses u_time. */
bool pwm_canvas_shader_uses_time(const struct pwm_canvas_shader *cs);

/* True when the compiled GLSL program actively uses u_mouse. */
bool pwm_canvas_shader_uses_mouse(const struct pwm_canvas_shader *cs);

/* Render one Canvas background shader frame into a swapchain GPU buffer and attach to target_node. */
bool pwm_canvas_shader_render(
    struct pwm_canvas_shader *cs,
    struct wlr_renderer *renderer,
    struct wlr_allocator *allocator,
    struct wlr_scene_buffer *target_node,
    const struct pwm_canvas_shader_params *params);

/* --- Per-window GPU supersampled proxy for crisp, glitch-free zoomed Canvas rendering --- */

struct pwm_window_proxy *pwm_window_proxy_create(void);
void pwm_window_proxy_release(struct pwm_window_proxy *wp, struct wlr_scene_buffer *target_node);
void pwm_window_proxy_destroy(struct pwm_window_proxy *wp, struct wlr_scene_buffer *target_node);

/* Compute a fast signature of all buffers/positions/sizes inside an xdg_tree (to skip redundant renders). */
uint64_t pwm_window_proxy_tree_hash(struct wlr_scene_tree *xdg_tree);

/* Composite all surfaces/subsurfaces inside xdg_tree (clipped to logical_w x logical_h) into a
 * supersampled, contrast-adaptive sharpened dst_w x dst_h GPU buffer and attach to target_node. */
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
    float opacity);

#endif
