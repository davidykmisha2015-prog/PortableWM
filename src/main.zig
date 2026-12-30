const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");

var debug_gpa: if (build_options.leak_check) std.heap.DebugAllocator(.{}) else void =
    if (build_options.leak_check) .init else {};
const allocator: std.mem.Allocator = if (build_options.leak_check) debug_gpa.allocator() else std.heap.c_allocator;
const num_workspaces: usize = 9;

const LayoutMode = enum { dwindle, i3 };
const WindowMode = enum { tiling, floating, canvas };
const SplitDir = enum { horizontal, vertical };
const FocusDir = enum { left, right, up, down };
const VrrMode = enum { off, on, fullscreen };
const TearingMode = enum { off, fullscreen, on };

const BindAction = enum {
    exec,
    close,
    fullscreen,
    floating,
    cycle_mode,
    set_mode,
    canvas_center,
    canvas_zoom_in,
    canvas_zoom_out,
    canvas_zoom_reset,
    canvas_overview,
    canvas_shader_toggle,
    toggle_layout,
    split_h,
    split_v,
    toggle_split,
    focus_next,
    focus_prev,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    workspace,
    move_to_workspace,
    next_layout,
    lock,
    reload,
    exit,
};

const Keybind = struct {
    uses_mod: bool = false,
    fixed_mods: u32 = 0,
    sym: c.xkb_keysym_t = c.XKB_KEY_NoSymbol,
    action: BindAction = .close,
    ws_index: usize = 0,
    target_mode: WindowMode = .tiling,
    arg_buf: [256]u8 = @splat(0),
    arg_len: usize = 0,

    fn effectiveMods(self: *const Keybind, mod_mask: u32) u32 {
        return self.fixed_mods | (if (self.uses_mod) mod_mask else 0);
    }

    fn argZ(self: *const Keybind) [*:0]const u8 {
        return @ptrCast(&self.arg_buf);
    }
};

const SplitNode = struct {
    parent: ?*SplitNode = null,
    kind: union(enum) {
        leaf: *Toplevel,
        split: struct {
            dir: SplitDir,
            first: *SplitNode,
            second: *SplitNode,
        },
    },
};

const Config = struct {
    const max_binds = 96;

    layout: LayoutMode = .dwindle,
    window_mode: WindowMode = .tiling,
    gap: i32 = 12,
    border_width: i32 = 2,
    corner_radius: i32 = 12,
    border_color_active: [4]f32 = .{ 0.612, 0.639, 0.686, 1.0 }, // #9ca3af
    border_color_inactive: [4]f32 = .{ 0.247, 0.267, 0.318, 1.0 }, // #3f4451
    background_color: [4]f32 = .{ 0.11, 0.12, 0.15, 1.0 }, // #1c1f26
    fade_duration_ms: i32 = 90,
    zoom_duration_ms: i32 = 340,
    zoom_animation: bool = true,
    zoom_ratio: f32 = 0.72,
    refresh_rate_hz: i32 = 0, // 0 = auto max refresh at native resolution
    adaptive_sync: VrrMode = .off,
    direct_scanout: bool = true,
    allow_tearing: TearingMode = .off,
    vfr: bool = true,
    max_render_time_ms: i32 = 0, // 0 = immediate (best for 120/165Hz+), 1..16 = manual ms delay
    hardware_cursors: bool = true,
    explicit_sync: bool = true,
    xwayland: bool = true,
    kb_layout_buf: [128]u8 = @splat(0),
    kb_layout_len: usize = 0,
    kb_variant_buf: [128]u8 = @splat(0),
    kb_variant_len: usize = 0,
    kb_options_buf: [256]u8 = @splat(0),
    kb_options_len: usize = 0,
    wallpaper_buf: [1024]u8 = undefined,
    wallpaper_len: usize = 0,
    canvas_shader_buf: [512]u8 = undefined,
    canvas_shader_len: usize = 0,
    canvas_shader_set: bool = false,
    canvas_shader_fps: i32 = 60,
    canvas_shader_scale: f32 = 1.0,
    canvas_zoom: f64 = 1.0,
    autostart_bufs: [32][512]u8 = undefined,
    autostart_lens: [32]usize = @splat(0),
    autostart_count: usize = 0,
    binds: [max_binds]Keybind = undefined,
    bind_count: usize = 0,

    fn kbLayoutZ(self: *const Config) ?[*:0]const u8 {
        if (self.kb_layout_len == 0) return null;
        return @ptrCast(&self.kb_layout_buf);
    }

    fn kbVariantZ(self: *const Config) ?[*:0]const u8 {
        if (self.kb_variant_len == 0) return null;
        return @ptrCast(&self.kb_variant_buf);
    }

    fn kbOptionsZ(self: *const Config) ?[*:0]const u8 {
        if (self.kb_options_len == 0) return null;
        return @ptrCast(&self.kb_options_buf);
    }

    fn wallpaperPath(self: *const Config) ?[]const u8 {
        if (self.wallpaper_len == 0) return null;
        return self.wallpaper_buf[0..self.wallpaper_len];
    }

    fn canvasShaderPath(self: *const Config) ?[]const u8 {
        if (!self.canvas_shader_set) return "config/shaders/canvas_grid.glsl";
        if (self.canvas_shader_len == 0) return null;
        return self.canvas_shader_buf[0..self.canvas_shader_len];
    }

    fn autostartCmdZ(self: *const Config, idx: usize) [*:0]const u8 {
        return @ptrCast(&self.autostart_bufs[idx]);
    }
};

fn cornerRadiiAll(radius: i32) c.struct_fx_corner_radii {
    const r: u16 = @intCast(std.math.clamp(radius, 0, 65535));
    return .{ .top_left = r, .top_right = r, .bottom_right = r, .bottom_left = r };
}

fn configureHollowBorder(rect: *c.wlr_scene_rect, x: i32, y: i32, total_w: i32, total_h: i32, bw: i32, inner_radius: i32) void {
    const clamped_bw = @max(0, bw);
    if (clamped_bw == 0 or total_w <= 0 or total_h <= 0) {
        c.wlr_scene_node_set_enabled(&rect.node, false);
        return;
    }
    const cw = @max(0, total_w - 2 * clamped_bw);
    const ch = @max(0, total_h - 2 * clamped_bw);
    const max_r = @divTrunc(@min(cw, ch), 2);
    const r = std.math.clamp(inner_radius, 0, max_r);
    const outer_r: c_int = if (r > 0) r + clamped_bw else 0;

    c.wlr_scene_node_set_enabled(&rect.node, true);
    c.wlr_scene_node_set_position(&rect.node, x, y);
    c.wlr_scene_rect_set_size(rect, total_w, total_h);
    c.wlr_scene_rect_set_corner_radius(rect, outer_r);
    c.wlr_scene_rect_set_clipped_region(rect, .{
        .area = .{ .x = clamped_bw, .y = clamped_bw, .width = cw, .height = ch },
        .corners = cornerRadiiAll(r),
    });
}

fn timespecToNs(ts: c.struct_timespec) i64 {
    return @as(i64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(i64, @intCast(ts.tv_nsec));
}

fn nowNs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return timespecToNs(ts);
}

fn parseBoolVal(val: []const u8) bool {
    return std.ascii.eqlIgnoreCase(val, "on") or
        std.ascii.eqlIgnoreCase(val, "true") or
        std.mem.eql(u8, val, "1") or
        std.ascii.eqlIgnoreCase(val, "yes");
}

// Nanosecond VBlank presentation clock (ported from niri's FrameClock)
const FrameClock = struct {
    last_present_ns: i64 = 0,
    refresh_ns: i64 = 0,
    vrr: bool = false,
    has_hw_clock: bool = false,
    last_seq: c_uint = 0,
    missed_vblanks: u64 = 0,

    fn setRefreshMhz(self: *FrameClock, refresh_mhz: i32) void {
        if (refresh_mhz > 0) {
            self.refresh_ns = @divTrunc(@as(i64, 1_000_000_000_000), @as(i64, refresh_mhz));
        } else {
            self.refresh_ns = 0;
        }
    }

    fn setVrr(self: *FrameClock, vrr: bool) void {
        if (self.vrr == vrr) return;
        self.vrr = vrr;
        self.last_present_ns = 0;
    }

    fn presented(self: *FrameClock, when_ns: i64, refresh_ns: i64, seq: c_uint, flags: u32) bool {
        var missed = false;
        if (self.last_seq != 0 and seq > self.last_seq + 1) {
            self.missed_vblanks += @as(u64, seq - self.last_seq - 1);
            missed = true;
        }
        if (seq != 0) self.last_seq = seq;
        if (refresh_ns > 0) self.refresh_ns = refresh_ns;
        if (when_ns > 0) self.last_present_ns = when_ns;
        if ((flags & c.WLR_OUTPUT_PRESENT_HW_CLOCK) != 0) self.has_hw_clock = true;
        return missed;
    }

    fn nextPresentationTimeNs(self: *const FrameClock, now_ns: i64) i64 {
        if (self.refresh_ns <= 0 or self.last_present_ns <= 0) return now_ns;
        var cur_now = now_ns;
        if (cur_now <= self.last_present_ns) {
            cur_now += self.refresh_ns;
            if (cur_now < self.last_present_ns) {
                cur_now = self.last_present_ns + self.refresh_ns;
            }
        }
        const since_last = cur_now - self.last_present_ns;
        const to_next = (@divTrunc(since_last, self.refresh_ns) + 1) * self.refresh_ns;
        if (self.vrr and to_next > self.refresh_ns) {
            return cur_now;
        }
        return self.last_present_ns + to_next;
    }
};

fn easeOutCubic(t: f32) f32 {
    const inv = 1.0 - std.math.clamp(t, 0.0, 1.0);
    return 1.0 - inv * inv * inv;
}

fn evalBezier(raw_t: f32, x1: f64, y1: f64, x2: f64, y2: f64) f32 {
    const t = std.math.clamp(raw_t, 0.0, 1.0);
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;

    const cx = 3.0 * x1;
    const bx = 3.0 * (x2 - x1) - cx;
    const ax = 1.0 - cx - bx;

    const cy = 3.0 * y1;
    const by = 3.0 * (y2 - y1) - cy;
    const ay = 1.0 - cy - by;

    var u: f64 = @floatCast(t);
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const cur_x = ((ax * u + bx) * u + cx) * u - @as(f64, @floatCast(t));
        const dx = (3.0 * ax * u + 2.0 * bx) * u + cx;
        if (@abs(dx) < 1e-6) break;
        u = std.math.clamp(u - cur_x / dx, 0.0, 1.0);
    }

    return @floatCast(((ay * u + by) * u + cy) * u);
}

// Real visible springy overshoot (~4% bounce settle) for window open & tile glide
fn easeSpring(raw_t: f32) f32 {
    return evalBezier(raw_t, 0.34, 1.35, 0.64, 1.00);
}

// Crisp monotone ease-out for 1:1 clipped tile dimensions (prevents border gap)
fn easeTileSize(raw_t: f32) f32 {
    return evalBezier(raw_t, 0.22, 1.00, 0.36, 1.00);
}

// Lively workspace slide with gentle ~2% spring settle
fn easeWsSlide(raw_t: f32) f32 {
    return evalBezier(raw_t, 0.28, 1.24, 0.50, 1.00);
}

// Smooth accelerating-out curve for solid close swoop (clearly visible, no FadeOut)
fn easeClose(raw_t: f32) f32 {
    return evalBezier(raw_t, 0.42, 0.00, 0.75, 0.55);
}

fn lerpI32(a: i32, b: i32, t: f32) i32 {
    const af: f64 = @floatFromInt(a);
    const bf: f64 = @floatFromInt(b);
    return @intFromFloat(@round(af + (bf - af) * @as(f64, @floatCast(t))));
}

fn scaleColor(col: [4]f32, alpha: f32) [4]f32 {
    const a = std.math.clamp(alpha, 0.0, 1.0);
    return .{ col[0] * a, col[1] * a, col[2] * a, col[3] * a };
}

fn parseHexColor(raw: []const u8) ?[4]f32 {
    const s = if (raw.len > 0 and raw[0] == '#') raw[1..] else raw;
    if (s.len != 6 and s.len != 8) return null;

    const r = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, s[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, s[4..6], 16) catch return null;
    const a: u8 = if (s.len == 8) (std.fmt.parseInt(u8, s[6..8], 16) catch return null) else 255;

    const af = @as(f32, @floatFromInt(a)) / 255.0;
    return .{
        (@as(f32, @floatFromInt(r)) / 255.0) * af,
        (@as(f32, @floatFromInt(g)) / 255.0) * af,
        (@as(f32, @floatFromInt(b)) / 255.0) * af,
        af,
    };
}

fn parseKeysym(raw_name: []const u8) ?c.xkb_keysym_t {
    const trimmed = std.mem.trim(u8, raw_name, " \t");
    if (trimmed.len == 0) return null;

    const mapped: []const u8 = if (std.ascii.eqlIgnoreCase(trimmed, "enter"))
        "Return"
    else if (std.ascii.eqlIgnoreCase(trimmed, "esc"))
        "Escape"
    else if (std.ascii.eqlIgnoreCase(trimmed, "bs"))
        "BackSpace"
    else if (std.ascii.eqlIgnoreCase(trimmed, "del"))
        "Delete"
    else if (std.ascii.eqlIgnoreCase(trimmed, "equals") or std.mem.eql(u8, trimmed, "="))
        "equal"
    else if (std.mem.eql(u8, trimmed, "-"))
        "minus"
    else if (std.mem.eql(u8, trimmed, "+"))
        "plus"
    else
        trimmed;

    if (mapped.len >= 64) return null;
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..mapped.len], mapped);
    buf[mapped.len] = 0;

    const sym = c.xkb_keysym_from_name(@ptrCast(&buf), c.XKB_KEYSYM_CASE_INSENSITIVE);
    if (sym == c.XKB_KEY_NoSymbol) return null;
    return c.xkb_keysym_to_lower(sym);
}

fn parseBindAction(raw: []const u8) ?BindAction {
    if (std.ascii.eqlIgnoreCase(raw, "exec")) return .exec;
    if (std.ascii.eqlIgnoreCase(raw, "close") or std.ascii.eqlIgnoreCase(raw, "kill")) return .close;
    if (std.ascii.eqlIgnoreCase(raw, "fullscreen")) return .fullscreen;
    if (std.ascii.eqlIgnoreCase(raw, "floating") or std.ascii.eqlIgnoreCase(raw, "toggle_floating")) return .floating;
    if (std.ascii.eqlIgnoreCase(raw, "cycle_mode") or std.ascii.eqlIgnoreCase(raw, "next_mode")) return .cycle_mode;
    if (std.ascii.eqlIgnoreCase(raw, "mode") or std.ascii.eqlIgnoreCase(raw, "set_mode")) return .set_mode;
    if (std.ascii.eqlIgnoreCase(raw, "canvas_center") or std.ascii.eqlIgnoreCase(raw, "center_canvas")) return .canvas_center;
    if (std.ascii.eqlIgnoreCase(raw, "canvas_zoom_in") or std.ascii.eqlIgnoreCase(raw, "zoom_in")) return .canvas_zoom_in;
    if (std.ascii.eqlIgnoreCase(raw, "canvas_zoom_out") or std.ascii.eqlIgnoreCase(raw, "zoom_out")) return .canvas_zoom_out;
    if (std.ascii.eqlIgnoreCase(raw, "canvas_zoom_reset") or std.ascii.eqlIgnoreCase(raw, "zoom_reset")) return .canvas_zoom_reset;
    if (std.ascii.eqlIgnoreCase(raw, "canvas_overview") or std.ascii.eqlIgnoreCase(raw, "overview")) return .canvas_overview;
    if (std.ascii.eqlIgnoreCase(raw, "canvas_shader_toggle") or std.ascii.eqlIgnoreCase(raw, "toggle_canvas_shader")) return .canvas_shader_toggle;
    if (std.ascii.eqlIgnoreCase(raw, "toggle_layout")) return .toggle_layout;
    if (std.ascii.eqlIgnoreCase(raw, "split_h")) return .split_h;
    if (std.ascii.eqlIgnoreCase(raw, "split_v")) return .split_v;
    if (std.ascii.eqlIgnoreCase(raw, "toggle_split")) return .toggle_split;
    if (std.ascii.eqlIgnoreCase(raw, "focus_next")) return .focus_next;
    if (std.ascii.eqlIgnoreCase(raw, "focus_prev")) return .focus_prev;
    if (std.ascii.eqlIgnoreCase(raw, "focus_left")) return .focus_left;
    if (std.ascii.eqlIgnoreCase(raw, "focus_right")) return .focus_right;
    if (std.ascii.eqlIgnoreCase(raw, "focus_up")) return .focus_up;
    if (std.ascii.eqlIgnoreCase(raw, "focus_down")) return .focus_down;
    if (std.ascii.eqlIgnoreCase(raw, "workspace")) return .workspace;
    if (std.ascii.eqlIgnoreCase(raw, "move_to_workspace")) return .move_to_workspace;
    if (std.ascii.eqlIgnoreCase(raw, "next_layout") or std.ascii.eqlIgnoreCase(raw, "switch_layout")) return .next_layout;
    if (std.ascii.eqlIgnoreCase(raw, "lock")) return .lock;
    if (std.ascii.eqlIgnoreCase(raw, "reload")) return .reload;
    if (std.ascii.eqlIgnoreCase(raw, "exit") or std.ascii.eqlIgnoreCase(raw, "quit")) return .exit;
    return null;
}

fn parseBindLine(val: []const u8) ?Keybind {
    const comma1 = std.mem.indexOfScalar(u8, val, ',') orelse {
        std.log.warn("Invalid bind (missing comma): '{s}'", .{val});
        return null;
    };
    const combo_str = std.mem.trim(u8, val[0..comma1], " \t");
    const rest = std.mem.trim(u8, val[comma1 + 1 ..], " \t");

    var action_str = rest;
    var arg_str: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, ',')) |comma2| {
        action_str = std.mem.trim(u8, rest[0..comma2], " \t");
        arg_str = std.mem.trim(u8, rest[comma2 + 1 ..], " \t");
    }

    const action = parseBindAction(action_str) orelse {
        std.log.warn("Unknown bind action '{s}' in '{s}'", .{ action_str, val });
        return null;
    };

    var bind = Keybind{ .action = action };

    var parts_buf: [8][]const u8 = undefined;
    var parts_len: usize = 0;
    var it = std.mem.splitScalar(u8, combo_str, '+');
    while (it.next()) |raw_tok| {
        const tok = std.mem.trim(u8, raw_tok, " \t");
        if (tok.len == 0) continue;
        if (parts_len >= parts_buf.len) {
            std.log.warn("Too many key tokens in bind: '{s}'", .{val});
            return null;
        }
        parts_buf[parts_len] = tok;
        parts_len += 1;
    }
    if (parts_len == 0) {
        std.log.warn("Empty key combo in bind: '{s}'", .{val});
        return null;
    }

    for (parts_buf[0 .. parts_len - 1]) |mod_tok| {
        if (std.ascii.eqlIgnoreCase(mod_tok, "mod")) {
            bind.uses_mod = true;
        } else if (std.ascii.eqlIgnoreCase(mod_tok, "super") or
            std.ascii.eqlIgnoreCase(mod_tok, "logo") or
            std.ascii.eqlIgnoreCase(mod_tok, "win") or
            std.ascii.eqlIgnoreCase(mod_tok, "meta") or
            std.ascii.eqlIgnoreCase(mod_tok, "mod4"))
        {
            bind.fixed_mods |= c.WLR_MODIFIER_LOGO;
        } else if (std.ascii.eqlIgnoreCase(mod_tok, "alt") or std.ascii.eqlIgnoreCase(mod_tok, "mod1")) {
            bind.fixed_mods |= c.WLR_MODIFIER_ALT;
        } else if (std.ascii.eqlIgnoreCase(mod_tok, "ctrl") or std.ascii.eqlIgnoreCase(mod_tok, "control")) {
            bind.fixed_mods |= c.WLR_MODIFIER_CTRL;
        } else if (std.ascii.eqlIgnoreCase(mod_tok, "shift")) {
            bind.fixed_mods |= c.WLR_MODIFIER_SHIFT;
        } else if (std.ascii.eqlIgnoreCase(mod_tok, "none")) {
            // Explicit no-modifier prefix
        } else {
            std.log.warn("Unknown modifier '{s}' in bind: '{s}'", .{ mod_tok, val });
            return null;
        }
    }

    const key_tok = parts_buf[parts_len - 1];
    bind.sym = parseKeysym(key_tok) orelse {
        std.log.warn("Unknown key '{s}' in bind: '{s}'", .{ key_tok, val });
        return null;
    };

    switch (action) {
        .exec => {
            if (arg_str.len == 0 or arg_str.len >= bind.arg_buf.len) {
                std.log.warn("Invalid exec command in bind: '{s}'", .{val});
                return null;
            }
            @memcpy(bind.arg_buf[0..arg_str.len], arg_str);
            bind.arg_buf[arg_str.len] = 0;
            bind.arg_len = arg_str.len;
        },
        .workspace, .move_to_workspace => {
            const ws_num = std.fmt.parseInt(usize, arg_str, 10) catch {
                std.log.warn("Invalid workspace number '{s}' in bind: '{s}'", .{ arg_str, val });
                return null;
            };
            if (ws_num < 1 or ws_num > num_workspaces) {
                std.log.warn("Workspace out of range (1..{d}) in bind: '{s}'", .{ num_workspaces, val });
                return null;
            }
            bind.ws_index = ws_num - 1;
        },
        .set_mode => {
            if (std.ascii.eqlIgnoreCase(arg_str, "tiling") or std.ascii.eqlIgnoreCase(arg_str, "tile")) {
                bind.target_mode = .tiling;
            } else if (std.ascii.eqlIgnoreCase(arg_str, "floating") or std.ascii.eqlIgnoreCase(arg_str, "float")) {
                bind.target_mode = .floating;
            } else if (std.ascii.eqlIgnoreCase(arg_str, "canvas")) {
                bind.target_mode = .canvas;
            } else {
                std.log.warn("Unknown window mode '{s}' in bind: '{s}' (use tiling|floating|canvas)", .{ arg_str, val });
                return null;
            }
        },
        else => {},
    }

    return bind;
}

fn addDefaultBind(cfg: *Config, uses_mod: bool, fixed_mods: u32, sym: c.xkb_keysym_t, action: BindAction, arg: []const u8) void {
    if (cfg.bind_count >= Config.max_binds) return;
    var b = Keybind{
        .uses_mod = uses_mod,
        .fixed_mods = fixed_mods,
        .sym = c.xkb_keysym_to_lower(sym),
        .action = action,
    };
    if (arg.len > 0 and arg.len < b.arg_buf.len) {
        @memcpy(b.arg_buf[0..arg.len], arg);
        b.arg_buf[arg.len] = 0;
        b.arg_len = arg.len;
    }
    cfg.binds[cfg.bind_count] = b;
    cfg.bind_count += 1;
}

fn populateDefaultBinds(cfg: *Config) void {
    addDefaultBind(cfg, true, 0, c.XKB_KEY_Return, .exec, "kitty");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_d, .exec, "rofi -show drun");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_space, .exec, "wofi --show drun");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_f, .fullscreen, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_l, .toggle_layout, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_h, .split_h, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_s, .split_v, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_e, .toggle_split, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_q, .close, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_v, .floating, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_m, .cycle_mode, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_c, .canvas_center, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_z, .canvas_overview, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_equal, .canvas_zoom_in, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_minus, .canvas_zoom_out, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_0, .canvas_zoom_reset, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_g, .canvas_shader_toggle, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_x, .lock, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_j, .focus_next, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_Tab, .focus_next, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_k, .focus_prev, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_Left, .focus_left, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_Right, .focus_right, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_Up, .focus_up, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_Down, .focus_down, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_r, .reload, "");
    addDefaultBind(cfg, true, 0, c.XKB_KEY_Escape, .exit, "");
}

fn loadConfig() Config {
    var cfg = Config{};

    var path_buf: [4096]u8 = undefined;
    const path_len: usize = blk: {
        if (c.getenv("XDG_CONFIG_HOME")) |dir_ptr| {
            const dir = std.mem.span(dir_ptr);
            if (dir.len > 0) {
                const s = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/portablewm.conf", .{dir}) catch {
                    populateDefaultBinds(&cfg);
                    return cfg;
                };
                break :blk s.len;
            }
        }
        if (c.getenv("PORTABLEWM_ROOT")) |root_ptr| {
            const root = std.mem.span(root_ptr);
            if (root.len > 0) {
                const s = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/config/portablewm.conf", .{root}) catch {
                    populateDefaultBinds(&cfg);
                    return cfg;
                };
                break :blk s.len;
            }
        }
        if (c.getenv("HOME")) |home_ptr| {
            const home = std.mem.span(home_ptr);
            const s = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/PortableWM/config/portablewm.conf", .{home}) catch {
                populateDefaultBinds(&cfg);
                return cfg;
            };
            break :blk s.len;
        }
        populateDefaultBinds(&cfg);
        return cfg;
    };
    path_buf[path_len] = 0;

    const fp = c.fopen(@ptrCast(&path_buf), "r") orelse {
        std.log.info("Config not found at {s}, using defaults", .{path_buf[0..path_len]});
        populateDefaultBinds(&cfg);
        return cfg;
    };
    defer _ = c.fclose(fp);

    var file_buf: [16384]u8 = undefined;
    const n = c.fread(&file_buf, 1, file_buf.len, fp);
    const content = file_buf[0..n];

    var zoom_dur_set = false;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const trimmed_raw = std.mem.trim(u8, raw_line, " \t\r");
        if (trimmed_raw.len == 0 or trimmed_raw[0] == '#') continue;

        const eq = std.mem.indexOfScalar(u8, trimmed_raw, '=') orelse continue;
        const key = std.mem.trim(u8, trimmed_raw[0..eq], " \t");
        const val = std.mem.trim(u8, trimmed_raw[eq + 1 ..], " \t");

        if (std.mem.eql(u8, key, "layout")) {
            if (std.mem.eql(u8, val, "i3")) {
                cfg.layout = .i3;
            } else if (std.mem.eql(u8, val, "dwindle")) {
                cfg.layout = .dwindle;
            }
        } else if (std.mem.eql(u8, key, "window_mode") or std.mem.eql(u8, key, "mode")) {
            if (std.ascii.eqlIgnoreCase(val, "floating") or std.ascii.eqlIgnoreCase(val, "float")) {
                cfg.window_mode = .floating;
            } else if (std.ascii.eqlIgnoreCase(val, "canvas")) {
                cfg.window_mode = .canvas;
            } else if (std.ascii.eqlIgnoreCase(val, "tiling") or std.ascii.eqlIgnoreCase(val, "tile")) {
                cfg.window_mode = .tiling;
            }
        } else if (std.mem.eql(u8, key, "gap")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.gap = std.math.clamp(v, 0, 200);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "border_width")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.border_width = std.math.clamp(v, 0, 50);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "corner_radius")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.corner_radius = std.math.clamp(v, 0, 64);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "animation_duration_ms")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                const clamped = std.math.clamp(v, 0, 2000);
                cfg.fade_duration_ms = clamped;
                if (!zoom_dur_set) cfg.zoom_duration_ms = clamped;
            } else |_| {}
        } else if (std.mem.eql(u8, key, "fade_duration_ms")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.fade_duration_ms = std.math.clamp(v, 0, 2000);
                if (!zoom_dur_set) cfg.zoom_duration_ms = cfg.fade_duration_ms;
            } else |_| {}
        } else if (std.mem.eql(u8, key, "zoom_duration_ms")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.zoom_duration_ms = std.math.clamp(v, 0, 2000);
                zoom_dur_set = true;
            } else |_| {}
        } else if (std.mem.eql(u8, key, "zoom_animation")) {
            cfg.zoom_animation = std.mem.eql(u8, val, "on") or
                std.mem.eql(u8, val, "true") or
                std.mem.eql(u8, val, "1");
        } else if (std.mem.eql(u8, key, "zoom_ratio")) {
            if (std.fmt.parseFloat(f32, val)) |v| {
                cfg.zoom_ratio = std.math.clamp(v, 0.20, 0.99);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "refresh_rate")) {
            if (std.mem.eql(u8, val, "max") or std.mem.eql(u8, val, "auto")) {
                cfg.refresh_rate_hz = 0;
            } else if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.refresh_rate_hz = std.math.clamp(v, 0, 1000);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "adaptive_sync") or std.mem.eql(u8, key, "vrr")) {
            if (std.ascii.eqlIgnoreCase(val, "fullscreen") or
                std.ascii.eqlIgnoreCase(val, "on-demand") or
                std.ascii.eqlIgnoreCase(val, "ondemand") or
                std.mem.eql(u8, val, "2"))
            {
                cfg.adaptive_sync = .fullscreen;
            } else if (parseBoolVal(val)) {
                cfg.adaptive_sync = .on;
            } else {
                cfg.adaptive_sync = .off;
            }
        } else if (std.mem.eql(u8, key, "direct_scanout")) {
            cfg.direct_scanout = parseBoolVal(val);
        } else if (std.mem.eql(u8, key, "allow_tearing")) {
            if (std.ascii.eqlIgnoreCase(val, "fullscreen")) {
                cfg.allow_tearing = .fullscreen;
            } else if (parseBoolVal(val)) {
                cfg.allow_tearing = .on;
            } else {
                cfg.allow_tearing = .off;
            }
        } else if (std.mem.eql(u8, key, "vfr")) {
            cfg.vfr = parseBoolVal(val);
        } else if (std.mem.eql(u8, key, "max_render_time") or std.mem.eql(u8, key, "frame_pacing")) {
            if (std.ascii.eqlIgnoreCase(val, "off") or std.ascii.eqlIgnoreCase(val, "false") or std.ascii.eqlIgnoreCase(val, "auto")) {
                cfg.max_render_time_ms = 0;
            } else if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.max_render_time_ms = std.math.clamp(v, 0, 16);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "hardware_cursors")) {
            cfg.hardware_cursors = parseBoolVal(val);
        } else if (std.mem.eql(u8, key, "explicit_sync")) {
            cfg.explicit_sync = parseBoolVal(val);
        } else if (std.mem.eql(u8, key, "xwayland")) {
            cfg.xwayland = parseBoolVal(val);
        } else if (std.mem.eql(u8, key, "kb_layout") or std.mem.eql(u8, key, "xkb_layout")) {
            if (val.len < cfg.kb_layout_buf.len) {
                @memcpy(cfg.kb_layout_buf[0..val.len], val);
                cfg.kb_layout_buf[val.len] = 0;
                cfg.kb_layout_len = val.len;
            }
        } else if (std.mem.eql(u8, key, "kb_variant") or std.mem.eql(u8, key, "xkb_variant")) {
            if (val.len < cfg.kb_variant_buf.len) {
                @memcpy(cfg.kb_variant_buf[0..val.len], val);
                cfg.kb_variant_buf[val.len] = 0;
                cfg.kb_variant_len = val.len;
            }
        } else if (std.mem.eql(u8, key, "kb_options") or std.mem.eql(u8, key, "xkb_options")) {
            if (val.len < cfg.kb_options_buf.len) {
                @memcpy(cfg.kb_options_buf[0..val.len], val);
                cfg.kb_options_buf[val.len] = 0;
                cfg.kb_options_len = val.len;
            }
        } else if (std.mem.eql(u8, key, "border_color_active")) {
            if (parseHexColor(val)) |col| cfg.border_color_active = col;
        } else if (std.mem.eql(u8, key, "border_color_inactive")) {
            if (parseHexColor(val)) |col| cfg.border_color_inactive = col;
        } else if (std.mem.eql(u8, key, "background_color")) {
            if (parseHexColor(val)) |col| cfg.background_color = col;
        } else if (std.mem.eql(u8, key, "wallpaper")) {
            if (val.len > 0 and val.len < cfg.wallpaper_buf.len) {
                @memcpy(cfg.wallpaper_buf[0..val.len], val);
                cfg.wallpaper_len = val.len;
            } else if (val.len == 0) {
                cfg.wallpaper_len = 0;
            }
        } else if (std.mem.eql(u8, key, "canvas_shader")) {
            cfg.canvas_shader_set = true;
            if (val.len == 0 or std.ascii.eqlIgnoreCase(val, "none") or std.ascii.eqlIgnoreCase(val, "off")) {
                cfg.canvas_shader_len = 0;
            } else if (val.len < cfg.canvas_shader_buf.len) {
                @memcpy(cfg.canvas_shader_buf[0..val.len], val);
                cfg.canvas_shader_len = val.len;
            }
        } else if (std.mem.eql(u8, key, "canvas_shader_fps")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                cfg.canvas_shader_fps = std.math.clamp(v, 0, 240);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "canvas_shader_scale")) {
            if (std.fmt.parseFloat(f32, val)) |v| {
                cfg.canvas_shader_scale = std.math.clamp(v, 0.25, 1.0);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "canvas_zoom")) {
            if (std.fmt.parseFloat(f64, val)) |v| {
                cfg.canvas_zoom = std.math.clamp(v, 0.20, 1.50);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "exec") or std.mem.eql(u8, key, "exec-once")) {
            if (val.len > 0 and cfg.autostart_count < cfg.autostart_bufs.len and val.len < cfg.autostart_bufs[0].len) {
                const idx = cfg.autostart_count;
                @memcpy(cfg.autostart_bufs[idx][0..val.len], val);
                cfg.autostart_bufs[idx][val.len] = 0;
                cfg.autostart_lens[idx] = val.len;
                cfg.autostart_count += 1;
            }
        } else if (std.mem.eql(u8, key, "bind")) {
            if (cfg.bind_count < Config.max_binds) {
                if (parseBindLine(val)) |b| {
                    cfg.binds[cfg.bind_count] = b;
                    cfg.bind_count += 1;
                }
            }
        }
    }

    if (cfg.bind_count == 0) {
        populateDefaultBinds(&cfg);
    }

    std.log.info("Loaded config {s}: mode={s}, layout={s}, gap={d}, border_width={d}, radius={d}, fade={d}ms, zoom={} ({d}ms), refresh_hz={d}, vrr={s}, direct_scanout={}, tearing={s}, vfr={}, max_render_time={d}, hw_cursors={}, explicit_sync={}, kb_layout='{s}', kb_options='{s}', binds={d}, autostart={d}", .{
        path_buf[0..path_len],
        @tagName(cfg.window_mode),
        @tagName(cfg.layout),
        cfg.gap,
        cfg.border_width,
        cfg.corner_radius,
        cfg.fade_duration_ms,
        cfg.zoom_animation,
        cfg.zoom_duration_ms,
        cfg.refresh_rate_hz,
        @tagName(cfg.adaptive_sync),
        cfg.direct_scanout,
        @tagName(cfg.allow_tearing),
        cfg.vfr,
        cfg.max_render_time_ms,
        cfg.hardware_cursors,
        cfg.explicit_sync,
        if (cfg.kb_layout_len > 0) cfg.kb_layout_buf[0..cfg.kb_layout_len] else "default",
        if (cfg.kb_options_len > 0) cfg.kb_options_buf[0..cfg.kb_options_len] else "none",
        cfg.bind_count,
        cfg.autostart_count,
    });
    return cfg;
}

const PixelBuffer = struct {
    base: c.wlr_buffer = undefined,
    data: [*]u8,
    stride: usize,
    format: u32 = c.DRM_FORMAT_XRGB8888,

    const impl = c.wlr_buffer_impl{
        .destroy = handleDestroy,
        .get_dmabuf = null,
        .get_shm = null,
        .begin_data_ptr_access = handleBeginDataPtrAccess,
        .end_data_ptr_access = handleEndDataPtrAccess,
    };

    fn create(data: [*]u8, width: i32, height: i32, stride: usize) *PixelBuffer {
        return createWithFormat(data, width, height, stride, c.DRM_FORMAT_XRGB8888);
    }

    fn createWithFormat(data: [*]u8, width: i32, height: i32, stride: usize, format: u32) *PixelBuffer {
        const pb = allocator.create(PixelBuffer) catch @panic("OOM");
        pb.* = .{
            .data = data,
            .stride = stride,
            .format = format,
        };
        c.wlr_buffer_init(&pb.base, &impl, width, height);
        return pb;
    }

    fn handleDestroy(wlr_buf: [*c]c.wlr_buffer) callconv(.c) void {
        const pb: *PixelBuffer = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(wlr_buf)));
        c.free(pb.data);
        allocator.destroy(pb);
    }

    fn handleBeginDataPtrAccess(
        wlr_buf: [*c]c.wlr_buffer,
        flags: u32,
        data: [*c]?*anyopaque,
        format: [*c]u32,
        stride: [*c]usize,
    ) callconv(.c) bool {
        if ((flags & c.WLR_BUFFER_DATA_PTR_ACCESS_WRITE) != 0) return false;
        const pb: *PixelBuffer = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(wlr_buf)));
        data.* = pb.data;
        format.* = pb.format;
        stride.* = pb.stride;
        return true;
    }

    fn handleEndDataPtrAccess(_: [*c]c.wlr_buffer) callconv(.c) void {}
};

fn setBufferOpacityCb(scene_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const opacity_ptr: *const f32 = @ptrCast(@alignCast(user_data.?));
    c.wlr_scene_buffer_set_opacity(scene_buf, opacity_ptr.*);
}

const CornerCtx = struct {
    win_x: i32,
    win_y: i32,
    win_w: i32,
    win_h: i32,
    radius: i32,
};

fn setSceneBufCornerRadiiIfChanged(scene_buf: [*c]c.wlr_scene_buffer, new_r: c.struct_fx_corner_radii) void {
    const cur = scene_buf.*.corners;
    if (cur.top_left != new_r.top_left or
        cur.top_right != new_r.top_right or
        cur.bottom_right != new_r.bottom_right or
        cur.bottom_left != new_r.bottom_left)
    {
        c.wlr_scene_buffer_set_corner_radii(scene_buf, new_r);
    }
}

fn setBufferCornerRadiusCb(scene_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *const CornerCtx = @ptrCast(@alignCast(user_data.?));
    if (ctx.radius <= 0 or ctx.win_w <= 0 or ctx.win_h <= 0) {
        setSceneBufCornerRadiiIfChanged(scene_buf, cornerRadiiAll(0));
        return;
    }

    var bx: c_int = 0;
    var by: c_int = 0;
    if (!c.wlr_scene_node_coords(&scene_buf.*.node, &bx, &by)) {
        return;
    }

    var buf_w: i32 = scene_buf.*.dst_width;
    var buf_h: i32 = scene_buf.*.dst_height;
    if (buf_w <= 0 or buf_h <= 0) {
        if (c.wlr_scene_surface_try_from_buffer(scene_buf)) |surf| {
            buf_w = surf.*.surface.*.current.width;
            buf_h = surf.*.surface.*.current.height;
        } else if (scene_buf.*.buffer != null) {
            buf_w = scene_buf.*.buffer.*.width;
            buf_h = scene_buf.*.buffer.*.height;
        }
    }
    if (buf_w <= 0 or buf_h <= 0) {
        setSceneBufCornerRadiiIfChanged(scene_buf, cornerRadiiAll(0));
        return;
    }

    const max_r = @divTrunc(@min(buf_w, buf_h), 2);
    const r_i32 = @min(ctx.radius, max_r);
    if (r_i32 <= 0) {
        setSceneBufCornerRadiiIfChanged(scene_buf, cornerRadiiAll(0));
        return;
    }
    const r: u16 = @intCast(std.math.clamp(r_i32, 0, 65535));

    const tol: i32 = 2;
    const touches_left = bx <= ctx.win_x + tol;
    const touches_top = by <= ctx.win_y + tol;
    const touches_right = bx + buf_w >= ctx.win_x + ctx.win_w - tol;
    const touches_bottom = by + buf_h >= ctx.win_y + ctx.win_h - tol;

    setSceneBufCornerRadiiIfChanged(scene_buf, .{
        .top_left = if (touches_top and touches_left) r else 0,
        .top_right = if (touches_top and touches_right) r else 0,
        .bottom_right = if (touches_bottom and touches_right) r else 0,
        .bottom_left = if (touches_bottom and touches_left) r else 0,
    });
}

const ScaleCtx = struct {
    scale_x: f64,
    scale_y: f64,
    restore: bool,
};

fn scaleSurfaceBufferCb(scene_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *const ScaleCtx = @ptrCast(@alignCast(user_data.?));
    const scene_surf = c.wlr_scene_surface_try_from_buffer(scene_buf) orelse return;
    const nat_w = scene_surf.*.surface.*.current.width;
    const nat_h = scene_surf.*.surface.*.current.height;
    if (nat_w <= 0 or nat_h <= 0) return;

    c.wlr_scene_buffer_set_filter_mode(scene_buf, c.WLR_SCALE_FILTER_BILINEAR);
    if (ctx.restore) {
        if (scene_buf.*.dst_width != nat_w or scene_buf.*.dst_height != nat_h) {
            c.wlr_scene_buffer_set_dest_size(scene_buf, nat_w, nat_h);
        }
    } else {
        const dw: c_int = @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(nat_w)) * ctx.scale_x))));
        const dh: c_int = @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(nat_h)) * ctx.scale_y))));
        if (scene_buf.*.dst_width != dw or scene_buf.*.dst_height != dh) {
            c.wlr_scene_buffer_set_dest_size(scene_buf, dw, dh);
        }
    }
}

const GhostBuf = struct {
    node: *c.wlr_scene_buffer,
    orig_x: i32,
    orig_y: i32,
    orig_w: i32,
    orig_h: i32,
};

const GhostFade = struct {
    tree: *c.wlr_scene_tree,
    bufs: std.ArrayList(GhostBuf) = .empty,
    border_rect: ?*c.wlr_scene_rect = null,
    border_base_color: [4]f32,
    origin_x: i32,
    origin_y: i32,
    origin_w: i32,
    origin_h: i32,
    border_bw: i32,
    corner_radius: i32,
    zoom_enabled: bool,
    zoom_ratio: f32,
    start_ns: i64,
    fade_duration_ms: i32,
    zoom_duration_ms: i32,
    start_opacity: f32,

    fn deinit(self: *GhostFade) void {
        self.bufs.deinit(allocator);
        c.wlr_scene_node_destroy(&self.tree.node);
        allocator.destroy(self);
    }
};

fn snapshotBufferCb(src_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const raw_buf = src_buf.*.buffer orelse return;
    const ghost: *GhostFade = @ptrCast(@alignCast(user_data.?));
    var lx: c_int = 0;
    var ly: c_int = 0;
    if (!c.wlr_scene_node_coords(&src_buf.*.node, &lx, &ly)) return;

    // Wait briefly if this is an implicit-sync DMA-BUF so the close snapshot never freezes half-written VRAM
    var dmabuf: c.wlr_dmabuf_attributes = undefined;
    if (c.wlr_buffer_get_dmabuf(raw_buf, &dmabuf) and dmabuf.n_planes > 0 and dmabuf.fd[0] >= 0) {
        _ = c.pwm_dmabuf_wait_read(dmabuf.fd[0], 4);
    }

    const dst_buf: *c.wlr_scene_buffer = c.wlr_scene_buffer_create(ghost.tree, raw_buf) orelse return;
    c.wlr_scene_node_set_position(&dst_buf.node, lx, ly);
    c.wlr_scene_buffer_set_transform(dst_buf, src_buf.*.transform);
    if (src_buf.*.src_box.width > 0 and src_buf.*.src_box.height > 0) {
        c.wlr_scene_buffer_set_source_box(dst_buf, &src_buf.*.src_box);
    }
    var orig_w: i32 = src_buf.*.dst_width;
    var orig_h: i32 = src_buf.*.dst_height;
    if (orig_w <= 0 or orig_h <= 0) {
        if (c.wlr_scene_surface_try_from_buffer(src_buf)) |surf| {
            orig_w = surf.*.surface.*.current.width;
            orig_h = surf.*.surface.*.current.height;
        } else {
            orig_w = src_buf.*.buffer.*.width;
            orig_h = src_buf.*.buffer.*.height;
        }
    }
    if (orig_w > 0 and orig_h > 0) {
        c.wlr_scene_buffer_set_dest_size(dst_buf, orig_w, orig_h);
    }
    c.wlr_scene_buffer_set_opacity(dst_buf, src_buf.*.opacity);
    c.wlr_scene_buffer_set_corner_radii(dst_buf, src_buf.*.corners);
    ghost.bufs.append(allocator, .{
        .node = dst_buf,
        .orig_x = lx,
        .orig_y = ly,
        .orig_w = orig_w,
        .orig_h = orig_h,
    }) catch {};
}

const LayerFadeOut = struct {
    tree: *c.wlr_scene_tree,
    bufs: std.ArrayList(*c.wlr_scene_buffer) = .empty,
    start_ns: i64,
    duration_ms: i32,
    start_opacity: f32,

    fn deinit(self: *LayerFadeOut) void {
        self.bufs.deinit(allocator);
        c.wlr_scene_node_destroy(&self.tree.node);
        allocator.destroy(self);
    }
};

fn snapshotLayerBufferCb(src_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    if (src_buf.*.buffer == null) return;
    const fade: *LayerFadeOut = @ptrCast(@alignCast(user_data.?));
    var lx: c_int = 0;
    var ly: c_int = 0;
    if (!c.wlr_scene_node_coords(&src_buf.*.node, &lx, &ly)) return;
    const dst_buf: *c.wlr_scene_buffer = c.wlr_scene_buffer_create(fade.tree, src_buf.*.buffer) orelse return;
    c.wlr_scene_node_set_position(&dst_buf.node, lx, ly);
    c.wlr_scene_buffer_set_transform(dst_buf, src_buf.*.transform);
    if (src_buf.*.src_box.width > 0 and src_buf.*.src_box.height > 0) {
        c.wlr_scene_buffer_set_source_box(dst_buf, &src_buf.*.src_box);
    }
    var orig_w: i32 = src_buf.*.dst_width;
    var orig_h: i32 = src_buf.*.dst_height;
    if (orig_w <= 0 or orig_h <= 0) {
        if (c.wlr_scene_surface_try_from_buffer(src_buf)) |surf| {
            orig_w = surf.*.surface.*.current.width;
            orig_h = surf.*.surface.*.current.height;
        } else {
            orig_w = src_buf.*.buffer.*.width;
            orig_h = src_buf.*.buffer.*.height;
        }
    }
    if (orig_w > 0 and orig_h > 0) {
        c.wlr_scene_buffer_set_dest_size(dst_buf, orig_w, orig_h);
    }
    c.wlr_scene_buffer_set_opacity(dst_buf, fade.start_opacity);
    c.wlr_scene_buffer_set_corner_radii(dst_buf, src_buf.*.corners);
    fade.bufs.append(allocator, dst_buf) catch {};
}

fn isRofiNamespace(ns_ptr: [*c]const u8) bool {
    if (ns_ptr == null) return false;
    const ns = std.mem.span(ns_ptr);
    if (ns.len < 4) return false;
    var i: usize = 0;
    while (i + 4 <= ns.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(ns[i .. i + 4], "rofi")) return true;
    }
    return false;
}

const GrabMode = enum { none, move, resize, pan_canvas };

const GrabState = struct {
    mode: GrabMode = .none,
    toplevel: ?*Toplevel = null,
    start_cursor_x: f64 = 0,
    start_cursor_y: f64 = 0,
    start_x: i32 = 0,
    start_y: i32 = 0,
    start_w: i32 = 0,
    start_h: i32 = 0,
    start_cam_x: f64 = 0,
    start_cam_y: f64 = 0,
};

const LockState = struct {
    const max_dots = 24;
    const backdrop_color = [4]f32{ 0.055, 0.067, 0.094, 1.0 }; // #0e1118
    const card_color = [4]f32{ 0.098, 0.114, 0.165, 1.0 }; // #191d2a
    const border_idle = [4]f32{ 0.478, 0.635, 0.969, 1.0 }; // #7aa2f7
    const border_typing = [4]f32{ 0.620, 0.808, 0.416, 1.0 }; // #9ece6a
    const border_error = [4]f32{ 0.969, 0.463, 0.557, 1.0 }; // #f7768e
    const dot_color = [4]f32{ 0.753, 0.792, 0.961, 1.0 }; // #c0caf5

    locked: bool = false,
    anim_active: bool = false,
    anim_start_ns: i64 = 0,
    anim_from: f32 = 0.0,
    anim_to: f32 = 0.0,
    opacity: f32 = 0.0,

    backdrop: *c.wlr_scene_rect,
    card_bg: *c.wlr_scene_rect,
    card_border: *c.wlr_scene_rect,
    dots: [max_dots]*c.wlr_scene_rect,

    pw_buf: [128]u8 = @splat(0),
    pw_len: usize = 0,
    error_until_ns: i64 = 0,
    saved_focus: ?*Toplevel = null,

    fn init(layer: *c.wlr_scene_tree) !LockState {
        const backdrop = c.wlr_scene_rect_create(layer, 1280, 720, &backdrop_color) orelse return error.SceneRectFailed;
        const card_border = c.wlr_scene_rect_create(layer, 364, 100, &border_idle) orelse return error.SceneRectFailed;
        const card_bg = c.wlr_scene_rect_create(layer, 360, 96, &card_color) orelse return error.SceneRectFailed;

        var dots: [max_dots]*c.wlr_scene_rect = undefined;
        for (&dots) |*d| {
            d.* = c.wlr_scene_rect_create(layer, 8, 8, &dot_color) orelse return error.SceneRectFailed;
            c.wlr_scene_rect_set_corner_radius(d.*, 4);
            c.wlr_scene_node_set_enabled(&d.*.node, false);
        }

        c.wlr_scene_node_set_enabled(&layer.node, false);

        return .{
            .backdrop = backdrop,
            .card_bg = card_bg,
            .card_border = card_border,
            .dots = dots,
        };
    }

    fn layout(self: *LockState, box: c.wlr_box) void {
        c.wlr_scene_node_set_position(&self.backdrop.node, box.x, box.y);
        c.wlr_scene_rect_set_size(self.backdrop, box.width, box.height);

        const card_w: i32 = 380;
        const card_h: i32 = 88;
        const bw: i32 = 2;
        const card_r: i32 = 12;
        const cx = box.x + @divTrunc(box.width - card_w, 2);
        const cy = box.y + @divTrunc(box.height - card_h, 2);

        configureHollowBorder(self.card_border, cx - bw, cy - bw, card_w + 2 * bw, card_h + 2 * bw, bw, card_r);

        c.wlr_scene_node_set_position(&self.card_bg.node, cx, cy);
        c.wlr_scene_rect_set_size(self.card_bg, card_w, card_h);
        c.wlr_scene_rect_set_corner_radius(self.card_bg, card_r);

        // Centered password dots inside card
        const visible_dots: usize = @min(self.pw_len, max_dots);
        const dot_size: i32 = 10;
        const dot_gap: i32 = 5;
        const total_w: i32 = if (visible_dots > 0)
            @as(i32, @intCast(visible_dots)) * dot_size + @as(i32, @intCast(visible_dots - 1)) * dot_gap
        else
            0;
        const start_x = cx + @divTrunc(card_w - total_w, 2);
        const dot_y = cy + @divTrunc(card_h - dot_size, 2);

        for (self.dots, 0..) |dot, i| {
            if (i < visible_dots) {
                const dx = start_x + @as(i32, @intCast(i)) * (dot_size + dot_gap);
                c.wlr_scene_node_set_position(&dot.node, dx, dot_y);
                c.wlr_scene_rect_set_size(dot, dot_size, dot_size);
                c.wlr_scene_node_set_enabled(&dot.node, true);
            } else {
                c.wlr_scene_node_set_enabled(&dot.node, false);
            }
        }
    }

    fn applyColors(self: *LockState, now_ns: i64) void {
        const a = self.opacity;
        const bg_c = scaleColor(backdrop_color, a);
        const card_c = scaleColor(card_color, a);
        const dot_c = scaleColor(dot_color, a);
        const border_base = if (now_ns < self.error_until_ns)
            border_error
        else if (self.pw_len > 0)
            border_typing
        else
            border_idle;
        const border_c = scaleColor(border_base, a);

        c.wlr_scene_rect_set_color(self.backdrop, &bg_c);
        c.wlr_scene_rect_set_color(self.card_bg, &card_c);
        c.wlr_scene_rect_set_color(self.card_border, &border_c);
        for (self.dots) |d| {
            c.wlr_scene_rect_set_color(d, &dot_c);
        }
    }
};

const Server = struct {
    wl_display: *c.wl_display,
    backend: *c.wlr_backend,
    session: ?*c.wlr_session,
    renderer: *c.wlr_renderer,
    wlr_allocator: *c.wlr_allocator,

    scene: *c.wlr_scene,
    output_layout: *c.wlr_output_layout,
    scene_layout: *c.wlr_scene_output_layout,

    bg_rect: *c.wlr_scene_rect,
    wallpaper_node: *c.wlr_scene_buffer,
    wallpaper_w: i32 = 0,
    wallpaper_h: i32 = 0,
    loaded_wallpaper_buf: [1024]u8 = @splat(0),
    loaded_wallpaper_len: usize = 0,

    canvas_shader: *c.pwm_canvas_shader,
    canvas_shader_node: *c.wlr_scene_buffer,
    canvas_shader_enabled: bool = true,
    canvas_shader_start_ns: i64 = 0,
    canvas_shader_last_render_ns: i64 = 0,
    canvas_shader_dirty: bool = true,
    canvas_shader_last_w: i32 = 0,
    canvas_shader_last_h: i32 = 0,

    layer_bg: *c.wlr_scene_tree,
    layer_bottom: *c.wlr_scene_tree,
    layer_tiled: *c.wlr_scene_tree,
    layer_floating: *c.wlr_scene_tree,
    layer_top: *c.wlr_scene_tree,
    layer_fullscreen: *c.wlr_scene_tree,
    layer_fade: *c.wlr_scene_tree,
    layer_overlay: *c.wlr_scene_tree,
    layer_lock: *c.wlr_scene_tree,

    xdg_shell: *c.wlr_xdg_shell,
    xdg_decoration_mgr: *c.wlr_xdg_decoration_manager_v1,
    xdg_activation: *c.wlr_xdg_activation_v1,
    layer_shell: *c.wlr_layer_shell_v1,
    ext_workspace_mgr: *c.wlr_ext_workspace_manager_v1,
    ext_workspace_group: *c.wlr_ext_workspace_group_handle_v1,
    ext_workspaces: [num_workspaces]*c.wlr_ext_workspace_handle_v1,
    foreign_toplevel_mgr: *c.wlr_foreign_toplevel_manager_v1,
    tearing_mgr: *c.wlr_tearing_control_manager_v1,
    relative_pointer_mgr: *c.wlr_relative_pointer_manager_v1,
    pointer_constraints: *c.wlr_pointer_constraints_v1,
    active_constraint: ?*c.wlr_pointer_constraint_v1 = null,
    xwayland: ?*c.wlr_xwayland = null,
    drm_fd: c_int = -1,
    shutting_down: bool = false,

    cursor: *c.wlr_cursor,
    cursor_mgr: *c.wlr_xcursor_manager,
    cursor_shape_mgr: *c.wlr_cursor_shape_manager_v1,
    seat: *c.wlr_seat,

    config: Config,
    layout_mode: LayoutMode = .dwindle,
    ws_mode: [num_workspaces]WindowMode = @splat(.tiling),
    ws_cam_x: [num_workspaces]f64 = @splat(0.0),
    ws_cam_y: [num_workspaces]f64 = @splat(0.0),
    ws_cam_zoom: [num_workspaces]f64 = @splat(1.0),
    ws_cam_anim_active: [num_workspaces]bool = @splat(false),
    ws_cam_start_ns: [num_workspaces]i64 = @splat(0),
    ws_cam_start_x: [num_workspaces]f64 = @splat(0.0),
    ws_cam_start_y: [num_workspaces]f64 = @splat(0.0),
    ws_cam_start_zoom: [num_workspaces]f64 = @splat(1.0),
    ws_cam_target_x: [num_workspaces]f64 = @splat(0.0),
    ws_cam_target_y: [num_workspaces]f64 = @splat(0.0),
    ws_cam_target_zoom: [num_workspaces]f64 = @splat(1.0),
    float_cascade_idx: [num_workspaces]i32 = @splat(0),
    active_ws: usize = 0,
    ws_anim_active: bool = false,
    ws_anim_start_ns: i64 = 0,
    ws_anim_from_ws: usize = 0,
    ws_anim_dir: i32 = 1,
    ws_focused: [num_workspaces]?*Toplevel = @splat(null),
    i3_roots: [num_workspaces]?*SplitNode = @splat(null),
    i3_next_split: ?SplitDir = null,
    usable_area: c.wlr_box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    outputs: std.ArrayList(*Output) = .empty,
    toplevels: std.ArrayList(*Toplevel) = .empty,
    layer_surfaces: std.ArrayList(*LayerSurface) = .empty,
    ghosts: std.ArrayList(*GhostFade) = .empty,
    layer_fades: std.ArrayList(*LayerFadeOut) = .empty,
    tearing_controllers: std.ArrayList(*TearingController) = .empty,
    pointer_constraint_items: std.ArrayList(*PointerConstraint) = .empty,
    xwayland_unmanaged: std.ArrayList(*XWaylandUnmanaged) = .empty,
    focused: ?*Toplevel = null,
    last_hover_toplevel: ?*Toplevel = null,
    focused_layer: ?*c.wlr_layer_surface_v1 = null,
    keyboards: std.ArrayList(*Keyboard) = .empty,
    mod_mask: u32 = c.WLR_MODIFIER_LOGO,

    grab: GrabState = .{},
    lock: LockState,

    new_output: c.wl_listener = undefined,
    new_input: c.wl_listener = undefined,
    renderer_lost: c.wl_listener = undefined,
    tearing_new_object: c.wl_listener = undefined,
    new_pointer_constraint: c.wl_listener = undefined,
    xwayland_ready: c.wl_listener = undefined,
    xwayland_new_surface: c.wl_listener = undefined,
    new_xdg_toplevel: c.wl_listener = undefined,
    new_xdg_popup: c.wl_listener = undefined,
    new_xdg_decoration: c.wl_listener = undefined,
    new_layer_surface: c.wl_listener = undefined,
    request_activate: c.wl_listener = undefined,
    ext_workspace_commit: c.wl_listener = undefined,

    cursor_motion: c.wl_listener = undefined,
    cursor_motion_absolute: c.wl_listener = undefined,
    cursor_button: c.wl_listener = undefined,
    cursor_axis: c.wl_listener = undefined,
    cursor_frame: c.wl_listener = undefined,

    request_cursor: c.wl_listener = undefined,
    request_cursor_shape: c.wl_listener = undefined,
    request_set_selection: c.wl_listener = undefined,
    request_set_primary_selection: c.wl_listener = undefined,

    fn scheduleAllOutputs(self: *Server) void {
        for (self.outputs.items) |out| {
            c.wlr_output_schedule_frame(out.wlr_output);
        }
    }

    fn layoutWallpaper(self: *Server, box: c.wlr_box) void {
        if (self.wallpaper_w <= 0 or self.wallpaper_h <= 0) return;

        const img_w: f64 = @floatFromInt(self.wallpaper_w);
        const img_h: f64 = @floatFromInt(self.wallpaper_h);
        const out_w: f64 = @floatFromInt(box.width);
        const out_h: f64 = @floatFromInt(box.height);

        const img_aspect = img_w / img_h;
        const out_aspect = out_w / out_h;

        var src_box: c.wlr_fbox = undefined;
        if (img_aspect > out_aspect) {
            const crop_w = img_h * out_aspect;
            src_box = .{
                .x = (img_w - crop_w) * 0.5,
                .y = 0,
                .width = crop_w,
                .height = img_h,
            };
        } else {
            const crop_h = img_w / out_aspect;
            src_box = .{
                .x = 0,
                .y = (img_h - crop_h) * 0.5,
                .width = img_w,
                .height = crop_h,
            };
        }

        c.wlr_scene_node_set_position(&self.wallpaper_node.node, box.x, box.y);
        c.wlr_scene_buffer_set_source_box(self.wallpaper_node, &src_box);
        c.wlr_scene_buffer_set_dest_size(self.wallpaper_node, box.width, box.height);
        // Mark wallpaper fully opaque so scenefx culls bg_rect underneath
        var opaque_reg: c.pixman_region32_t = undefined;
        c.pixman_region32_init_rect(&opaque_reg, 0, 0, @intCast(@max(0, box.width)), @intCast(@max(0, box.height)));
        c.wlr_scene_buffer_set_opaque_region(self.wallpaper_node, &opaque_reg);
        c.pixman_region32_fini(&opaque_reg);
    }

    fn applyWallpaper(self: *Server) void {
        c.wlr_scene_rect_set_color(self.bg_rect, &self.config.background_color);

        const raw_path = self.config.wallpaperPath() orelse {
            self.wallpaper_w = 0;
            self.wallpaper_h = 0;
            self.loaded_wallpaper_len = 0;
            c.wlr_scene_buffer_set_buffer(self.wallpaper_node, null);
            c.wlr_scene_node_set_enabled(&self.wallpaper_node.node, false);
            c.pwm_canvas_shader_set_wallpaper(self.canvas_shader, self.renderer, null, 0, 0);
            self.canvas_shader_dirty = true;
            return;
        };

        var path_buf: [4096]u8 = undefined;
        const resolved = blk: {
            if (raw_path[0] == '/') {
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}", .{raw_path}) catch return;
            } else if (std.mem.startsWith(u8, raw_path, "~/")) {
                const home_ptr = c.getenv("HOME") orelse return;
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/{s}", .{ std.mem.span(home_ptr), raw_path[2..] }) catch return;
            } else if (c.getenv("PORTABLEWM_ROOT")) |root_ptr| {
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/{s}", .{ std.mem.span(root_ptr), raw_path }) catch return;
            } else {
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}", .{raw_path}) catch return;
            }
        };
        path_buf[resolved.len] = 0;

        // Avoid blocking the event loop re-decoding the exact same wallpaper image on Mod+R
        if (self.wallpaper_w > 0 and self.wallpaper_h > 0 and
            self.loaded_wallpaper_len == resolved.len and
            std.mem.eql(u8, self.loaded_wallpaper_buf[0..self.loaded_wallpaper_len], resolved))
        {
            return;
        }

        var pixels: [*c]u8 = null;
        var w: c_int = 0;
        var h: c_int = 0;
        var stride: usize = 0;

        if (!c.pwm_load_image(@ptrCast(&path_buf), &pixels, &w, &h, &stride) or pixels == null) {
            std.log.warn("Wallpaper not loaded: {s}", .{resolved});
            self.wallpaper_w = 0;
            self.wallpaper_h = 0;
            self.loaded_wallpaper_len = 0;
            c.wlr_scene_buffer_set_buffer(self.wallpaper_node, null);
            c.wlr_scene_node_set_enabled(&self.wallpaper_node.node, false);
            c.pwm_canvas_shader_set_wallpaper(self.canvas_shader, self.renderer, null, 0, 0);
            self.canvas_shader_dirty = true;
            return;
        }

        const pb = PixelBuffer.create(@ptrCast(pixels), w, h, stride);
        c.wlr_scene_buffer_set_buffer(self.wallpaper_node, &pb.base);
        c.pwm_canvas_shader_set_wallpaper(self.canvas_shader, self.renderer, &pb.base, w, h);
        c.wlr_buffer_drop(&pb.base);
        c.wlr_scene_node_set_enabled(&self.wallpaper_node.node, true);
        self.canvas_shader_dirty = true;

        self.wallpaper_w = w;
        self.wallpaper_h = h;
        if (resolved.len <= self.loaded_wallpaper_buf.len) {
            @memcpy(self.loaded_wallpaper_buf[0..resolved.len], resolved);
            self.loaded_wallpaper_len = resolved.len;
        } else {
            self.loaded_wallpaper_len = 0;
        }
        std.log.info("Loaded wallpaper {s} ({d}x{d})", .{ resolved, w, h });

        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, null, &box);
        if (box.width > 0 and box.height > 0) {
            self.layoutWallpaper(box);
        }
    }

    fn applyCanvasShader(self: *Server) void {
        const raw_path = self.config.canvasShaderPath() orelse {
            c.wlr_scene_buffer_set_buffer(self.canvas_shader_node, null);
            c.wlr_scene_node_set_enabled(&self.canvas_shader_node.node, false);
            c.pwm_canvas_shader_clear(self.canvas_shader, self.renderer);
            self.canvas_shader_dirty = false;
            return;
        };

        var path_buf: [4096]u8 = undefined;
        const resolved = blk: {
            if (raw_path[0] == '/') {
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}", .{raw_path}) catch return;
            } else if (std.mem.startsWith(u8, raw_path, "~/")) {
                const home_ptr = c.getenv("HOME") orelse return;
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/{s}", .{ std.mem.span(home_ptr), raw_path[2..] }) catch return;
            } else if (c.getenv("PORTABLEWM_ROOT")) |root_ptr| {
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/{s}", .{ std.mem.span(root_ptr), raw_path }) catch return;
            } else {
                break :blk std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}", .{raw_path}) catch return;
            }
        };
        path_buf[resolved.len] = 0;

        if (c.pwm_canvas_shader_load_file(self.canvas_shader, @ptrCast(&path_buf))) {
            self.canvas_shader_start_ns = nowNs();
            self.canvas_shader_last_render_ns = 0;
            self.canvas_shader_dirty = true;
            std.log.info("Loaded canvas GLSL shader: {s}", .{resolved});
        } else {
            c.wlr_scene_buffer_set_buffer(self.canvas_shader_node, null);
            c.wlr_scene_node_set_enabled(&self.canvas_shader_node.node, false);
            self.canvas_shader_dirty = false;
        }
    }

    fn toggleCanvasShader(self: *Server) void {
        self.canvas_shader_enabled = !self.canvas_shader_enabled;
        self.canvas_shader_dirty = true;
        if (!self.canvas_shader_enabled) {
            c.wlr_scene_node_set_enabled(&self.canvas_shader_node.node, false);
        }
        std.log.info("Canvas GLSL shader: {s}", .{if (self.canvas_shader_enabled) "on" else "off"});
        self.scheduleAllOutputs();
    }

    fn updateCanvasShader(self: *Server, target_ns: i64) bool {
        const ws = self.active_ws;
        const active = self.ws_mode[ws] == .canvas and
            !self.lock.locked and
            !self.hasActiveFullscreen() and
            self.canvas_shader_enabled and
            c.pwm_canvas_shader_is_ready(self.canvas_shader);

        if (!active) {
            if (self.canvas_shader_node.node.enabled) {
                c.wlr_scene_node_set_enabled(&self.canvas_shader_node.node, false);
            }
            return false;
        }

        var full_box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, null, &full_box);
        if (full_box.width <= 0 or full_box.height <= 0) return false;

        if (full_box.width != self.canvas_shader_last_w or full_box.height != self.canvas_shader_last_h) {
            self.canvas_shader_last_w = full_box.width;
            self.canvas_shader_last_h = full_box.height;
            self.canvas_shader_dirty = true;
        }

        const uses_time = c.pwm_canvas_shader_uses_time(self.canvas_shader);
        var should_render = self.canvas_shader_dirty or !self.canvas_shader_node.node.enabled;
        if (!should_render and uses_time) {
            const fps = self.config.canvas_shader_fps;
            const min_interval_ns: i64 = if (fps > 0) @divTrunc(1_000_000_000, @as(i64, fps)) else 0;
            if (self.canvas_shader_last_render_ns == 0 or (target_ns - self.canvas_shader_last_render_ns) >= min_interval_ns) {
                should_render = true;
            }
        }

        if (should_render) {
            const elapsed_sec: f32 = @floatCast(@as(f64, @floatFromInt(@max(0, target_ns - self.canvas_shader_start_ns))) / 1_000_000_000.0);
            const params = c.pwm_canvas_shader_params{
                .out_w = full_box.width,
                .out_h = full_box.height,
                .scale = self.config.canvas_shader_scale,
                .cam_x = @floatCast(self.ws_cam_x[ws]),
                .cam_y = @floatCast(self.ws_cam_y[ws]),
                .zoom = @floatCast(self.ws_cam_zoom[ws]),
                .time_sec = elapsed_sec,
                .mouse_x = @floatCast(self.cursor.x - @as(f64, @floatFromInt(full_box.x))),
                .mouse_y = @floatCast(self.cursor.y - @as(f64, @floatFromInt(full_box.y))),
                .bg_color = self.config.background_color,
                .accent_color = self.config.border_color_active,
            };
            if (c.pwm_canvas_shader_render(self.canvas_shader, self.renderer, self.wlr_allocator, self.canvas_shader_node, &params)) {
                c.wlr_scene_node_set_position(&self.canvas_shader_node.node, full_box.x, full_box.y);
                c.wlr_scene_node_set_enabled(&self.canvas_shader_node.node, true);
                self.canvas_shader_last_render_ns = target_ns;
                self.canvas_shader_dirty = false;
            } else {
                c.wlr_scene_node_set_enabled(&self.canvas_shader_node.node, false);
                self.canvas_shader_dirty = false;
                return false;
            }
        }

        return uses_time;
    }

    fn layerTreeFor(self: *Server, layer: c.enum_zwlr_layer_shell_v1_layer) *c.wlr_scene_tree {
        return switch (layer) {
            c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND => self.layer_bg,
            c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM => self.layer_bottom,
            c.ZWLR_LAYER_SHELL_V1_LAYER_TOP => self.layer_top,
            c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY => self.layer_overlay,
            else => self.layer_top,
        };
    }

    fn arrangeLayers(self: *Server, full_area: c.wlr_box) c.wlr_box {
        var usable = full_area;
        const order = [_]c.enum_zwlr_layer_shell_v1_layer{
            c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
            c.ZWLR_LAYER_SHELL_V1_LAYER_TOP,
            c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM,
            c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND,
        };

        // Pass 1: surfaces with exclusive_zone > 0 reserve screen edges (e.g. waybar)
        for (order) |layer| {
            for (self.layer_surfaces.items) |ls| {
                if (!ls.layer_surface.initialized) continue;
                if (ls.layer_surface.current.layer != layer) continue;
                if (ls.layer_surface.current.exclusive_zone > 0) {
                    c.wlr_scene_layer_surface_v1_configure(ls.scene_layer, &full_area, &usable);
                }
            }
        }

        // Pass 2: non-exclusive surfaces (e.g. rofi, wofi, notifications)
        for (order) |layer| {
            for (self.layer_surfaces.items) |ls| {
                if (!ls.layer_surface.initialized) continue;
                if (ls.layer_surface.current.layer != layer) continue;
                if (ls.layer_surface.current.exclusive_zone <= 0) {
                    c.wlr_scene_layer_surface_v1_configure(ls.scene_layer, &full_area, &usable);
                }
            }
        }

        self.usable_area = usable;
        return usable;
    }

    fn focusLayerSurface(self: *Server, layer_surface: *c.wlr_layer_surface_v1) void {
        if (self.lock.locked) return;
        self.focused_layer = layer_surface;
        if (c.wlr_seat_get_keyboard(self.seat)) |kb| {
            c.wlr_seat_keyboard_notify_enter(
                self.seat,
                layer_surface.surface,
                &kb.*.keycodes,
                kb.*.num_keycodes,
                &kb.*.modifiers,
            );
        }
    }

    fn updateLayerFocus(self: *Server) void {
        if (self.lock.locked) return;

        // Exclusive keyboard layer surfaces (e.g. rofi, wofi) get top priority
        const priority = [_]c.enum_zwlr_layer_shell_v1_layer{
            c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
            c.ZWLR_LAYER_SHELL_V1_LAYER_TOP,
        };
        for (priority) |layer| {
            var i: usize = self.layer_surfaces.items.len;
            while (i > 0) {
                i -= 1;
                const ls = self.layer_surfaces.items[i];
                if (!ls.mapped) continue;
                if (ls.layer_surface.current.layer != layer) continue;
                if (ls.layer_surface.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE) {
                    self.focusLayerSurface(ls.layer_surface);
                    return;
                }
            }
        }

        // Check if currently focused layer surface is still mapped and interactive
        if (self.focused_layer) |cur| {
            var still_valid = false;
            for (self.layer_surfaces.items) |ls| {
                if (ls.layer_surface == cur and ls.mapped and
                    ls.layer_surface.current.keyboard_interactive != c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE)
                {
                    still_valid = true;
                    break;
                }
            }
            if (!still_valid) {
                self.focused_layer = null;
                const prev = self.focused;
                self.focused = null;
                const next_focus = blk: {
                    if (prev) |p| {
                        if (p.mapped and p.workspace == self.active_ws) break :blk p;
                    }
                    break :blk self.lastToplevelOnWorkspace(self.active_ws);
                };
                self.focusToplevel(next_focus);
            }
        }
    }

    fn i3FreeTree(node: ?*SplitNode) void {
        const n = node orelse return;
        switch (n.kind) {
            .leaf => {},
            .split => |sp| {
                i3FreeTree(sp.first);
                i3FreeTree(sp.second);
            },
        }
        allocator.destroy(n);
    }

    fn i3FindLeaf(node: ?*SplitNode, target: *Toplevel) ?*SplitNode {
        const n = node orelse return null;
        return switch (n.kind) {
            .leaf => |t| if (t == target) n else null,
            .split => |sp| i3FindLeaf(sp.first, target) orelse i3FindLeaf(sp.second, target),
        };
    }

    fn i3RightmostLeaf(node: ?*SplitNode) ?*SplitNode {
        var cur = node orelse return null;
        while (true) {
            switch (cur.kind) {
                .leaf => return cur,
                .split => |sp| cur = sp.second,
            }
        }
    }

    fn predictNewTileSize(self: *Server) struct { w: i32, h: i32 } {
        const gap = self.config.gap;
        const bw = self.config.border_width;
        const ws = self.active_ws;

        if (self.i3_roots[ws] == null) {
            var box = self.usable_area;
            if (box.width <= 0 or box.height <= 0) {
                c.wlr_output_layout_get_box(self.output_layout, null, &box);
            }
            if (box.width <= 0 or box.height <= 0) return .{ .w = 0, .h = 0 };
            const slot_w = @max(1, box.width - 2 * gap);
            const slot_h = @max(1, box.height - 2 * gap);
            return .{ .w = @max(1, slot_w - 2 * bw), .h = @max(1, slot_h - 2 * bw) };
        }

        const anchor = blk: {
            var hover_surf: ?*c.wlr_surface = null;
            var hsx: f64 = 0;
            var hsy: f64 = 0;
            if (self.toplevelAt(self.cursor.x, self.cursor.y, &hover_surf, &hsx, &hsy)) |ht| {
                if (ht.workspace == ws and !ht.floating) {
                    if (i3FindLeaf(self.i3_roots[ws], ht)) |leaf| break :blk leaf;
                }
            }
            if (self.focused) |f| {
                if (i3FindLeaf(self.i3_roots[ws], f)) |leaf| break :blk leaf;
            }
            break :blk i3RightmostLeaf(self.i3_roots[ws]).?;
        };

        const anchor_t = anchor.kind.leaf;
        if (anchor_t.cur_w <= 0 or anchor_t.cur_h <= 0) return .{ .w = 0, .h = 0 };

        const auto_dir: SplitDir = if (anchor_t.cur_w >= anchor_t.cur_h) .horizontal else .vertical;
        const dir: SplitDir = if (self.layout_mode == .i3)
            (self.i3_next_split orelse auto_dir)
        else
            auto_dir;

        var slot_w = anchor_t.cur_w;
        var slot_h = anchor_t.cur_h;
        if (dir == .horizontal) {
            const w1 = @max(1, @divTrunc(anchor_t.cur_w - gap, 2));
            slot_w = @max(1, anchor_t.cur_w - w1 - gap);
        } else {
            const h1 = @max(1, @divTrunc(anchor_t.cur_h - gap, 2));
            slot_h = @max(1, anchor_t.cur_h - h1 - gap);
        }
        return .{ .w = @max(1, slot_w - 2 * bw), .h = @max(1, slot_h - 2 * bw) };
    }

    fn i3Insert(self: *Server, ws: usize, new_t: *Toplevel) void {
        if (i3FindLeaf(self.i3_roots[ws], new_t) != null) return;

        const new_leaf = allocator.create(SplitNode) catch @panic("OOM");
        new_leaf.* = .{ .parent = null, .kind = .{ .leaf = new_t } };

        if (self.i3_roots[ws] == null) {
            self.i3_roots[ws] = new_leaf;
            return;
        }

        const anchor = blk: {
            if (ws == self.active_ws) {
                var hover_surf: ?*c.wlr_surface = null;
                var hsx: f64 = 0;
                var hsy: f64 = 0;
                if (self.toplevelAt(self.cursor.x, self.cursor.y, &hover_surf, &hsx, &hsy)) |ht| {
                    if (ht.workspace == ws and !ht.floating) {
                        if (i3FindLeaf(self.i3_roots[ws], ht)) |leaf| break :blk leaf;
                    }
                }
                if (self.focused) |f| {
                    if (i3FindLeaf(self.i3_roots[ws], f)) |leaf| break :blk leaf;
                }
            } else if (self.ws_focused[ws]) |wf| {
                if (i3FindLeaf(self.i3_roots[ws], wf)) |leaf| break :blk leaf;
            }
            break :blk i3RightmostLeaf(self.i3_roots[ws]).?;
        };

        const anchor_t = anchor.kind.leaf;
        const auto_dir: SplitDir = if (anchor_t.cur_w >= anchor_t.cur_h) .horizontal else .vertical;
        const dir: SplitDir = if (self.layout_mode == .i3)
            (self.i3_next_split orelse auto_dir)
        else
            auto_dir;
        self.i3_next_split = null;

        const split_node = allocator.create(SplitNode) catch @panic("OOM");
        const old_parent = anchor.parent;
        split_node.* = .{
            .parent = old_parent,
            .kind = .{
                .split = .{
                    .dir = dir,
                    .first = anchor,
                    .second = new_leaf,
                },
            },
        };
        anchor.parent = split_node;
        new_leaf.parent = split_node;

        if (old_parent) |p| {
            if (p.kind.split.first == anchor) {
                p.kind.split.first = split_node;
            } else {
                p.kind.split.second = split_node;
            }
        } else {
            self.i3_roots[ws] = split_node;
        }
    }

    fn i3Remove(self: *Server, ws: usize, target: *Toplevel) void {
        const leaf = i3FindLeaf(self.i3_roots[ws], target) orelse return;
        const p = leaf.parent orelse {
            allocator.destroy(leaf);
            self.i3_roots[ws] = null;
            return;
        };

        const sibling = if (p.kind.split.first == leaf) p.kind.split.second else p.kind.split.first;
        const grandparent = p.parent;
        sibling.parent = grandparent;

        if (grandparent) |gp| {
            if (gp.kind.split.first == p) {
                gp.kind.split.first = sibling;
            } else {
                gp.kind.split.second = sibling;
            }
        } else {
            self.i3_roots[ws] = sibling;
        }

        allocator.destroy(leaf);
        allocator.destroy(p);
    }

    fn i3LayoutNode(node: *SplitNode, x: i32, y: i32, w: i32, h: i32, gap: i32, bw: i32) void {
        switch (node.kind) {
            .leaf => |t| {
                if (!t.fullscreen) {
                    t.setGeometry(x, y, w, h, bw);
                }
            },
            .split => |sp| {
                if (sp.dir == .horizontal) {
                    const w1 = @max(1, @divTrunc(w - gap, 2));
                    const w2 = @max(1, w - w1 - gap);
                    i3LayoutNode(sp.first, x, y, w1, h, gap, bw);
                    i3LayoutNode(sp.second, x + w1 + gap, y, w2, h, gap, bw);
                } else {
                    const h1 = @max(1, @divTrunc(h - gap, 2));
                    const h2 = @max(1, h - h1 - gap);
                    i3LayoutNode(sp.first, x, y, w, h1, gap, bw);
                    i3LayoutNode(sp.second, x, y + h1 + gap, w, h2, gap, bw);
                }
            },
        }
    }

    fn i3ToggleSplit(self: *Server) void {
        if (self.layout_mode != .i3) return;
        const f = self.focused orelse return;
        const leaf = i3FindLeaf(self.i3_roots[self.active_ws], f) orelse return;
        const p = leaf.parent orelse return;
        p.kind.split.dir = if (p.kind.split.dir == .horizontal) .vertical else .horizontal;
        self.arrangeTiling();
    }

    fn lastToplevelOnWorkspace(self: *Server, ws: usize) ?*Toplevel {
        var i: usize = self.toplevels.items.len;
        while (i > 0) {
            i -= 1;
            if (self.toplevels.items[i].workspace == ws) {
                return self.toplevels.items[i];
            }
        }
        return null;
    }

    fn syncExtWorkspaces(self: *Server) void {
        var occupied: [num_workspaces]bool = @splat(false);
        for (self.toplevels.items) |t| {
            if (t.mapped and t.workspace < num_workspaces) {
                occupied[t.workspace] = true;
            }
        }
        for (self.ext_workspaces, 0..) |ws_handle, i| {
            const is_active = (i == self.active_ws);
            // Keep workspaces 1..5 always visible (like persistent-workspaces: 5),
            // and automatically show 6..9 whenever active or containing a window.
            const visible = (i < 5) or is_active or occupied[i];
            c.wlr_ext_workspace_handle_v1_set_active(ws_handle, is_active);
            c.wlr_ext_workspace_handle_v1_set_hidden(ws_handle, !visible);
        }
    }

    fn finishWorkspaceAnim(self: *Server) void {
        if (!self.ws_anim_active) return;
        self.ws_anim_active = false;
        for (self.toplevels.items) |t| {
            const visible = (t.workspace == self.active_ws);
            c.wlr_scene_node_set_enabled(&t.container.node, visible);
            if (visible) {
                c.wlr_scene_node_set_position(&t.container.node, t.vis_x, t.vis_y);
            } else {
                c.wlr_scene_node_set_position(&t.container.node, t.cur_x, t.cur_y);
            }
        }
    }

    fn switchWorkspace(self: *Server, ws: usize) void {
        if (ws >= num_workspaces or ws == self.active_ws) return;
        self.finishWorkspaceAnim();
        self.grab = .{};

        const old_ws = self.active_ws;
        self.ws_focused[old_ws] = self.focused;
        self.active_ws = ws;

        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, null, &box);
        const can_slide = self.config.zoom_animation and self.config.zoom_duration_ms > 0 and box.width > 0;

        if (can_slide) {
            const dir: i32 = if (ws > old_ws) 1 else -1;
            self.ws_anim_active = true;
            self.ws_anim_start_ns = 0; // Anchor to first rendered VBlank frame
            self.ws_anim_from_ws = old_ws;
            self.ws_anim_dir = dir;

            for (self.toplevels.items) |t| {
                const keep_visible = (t.workspace == ws or t.workspace == old_ws);
                c.wlr_scene_node_set_enabled(&t.container.node, keep_visible);
                t.geom_anim_active = false;
                t.geom_anim_scale = false;
                if (t.workspace == old_ws) {
                    t.applyVisualGeometry(t.cur_x, t.cur_y, t.cur_w, t.cur_h, t.cur_bw, false);
                }
            }

            const target_focus = blk: {
                if (self.ws_focused[ws]) |wf| {
                    if (wf.mapped and wf.workspace == ws) break :blk wf;
                }
                break :blk self.lastToplevelOnWorkspace(ws);
            };
            self.focusToplevel(target_focus);
            self.arrangeTiling();

            // Place incoming workspace off-screen at t=0 so there is no 1-frame flash
            for (self.toplevels.items) |t| {
                if (t.workspace == ws) {
                    t.geom_anim_active = false;
                    t.geom_anim_scale = false;
                    t.applyVisualGeometry(t.cur_x, t.cur_y, t.cur_w, t.cur_h, t.cur_bw, false);
                    c.wlr_scene_node_set_position(&t.container.node, t.vis_x + dir * box.width, t.vis_y);
                }
            }
            self.scheduleAllOutputs();
        } else {
            for (self.toplevels.items) |t| {
                const visible = (t.workspace == self.active_ws);
                c.wlr_scene_node_set_enabled(&t.container.node, visible);
                if (!visible) {
                    t.geom_anim_active = false;
                    t.geom_anim_scale = false;
                }
            }

            const target_focus = blk: {
                if (self.ws_focused[ws]) |wf| {
                    if (wf.mapped and wf.workspace == ws) break :blk wf;
                }
                break :blk self.lastToplevelOnWorkspace(ws);
            };
            self.focusToplevel(target_focus);
            self.arrangeTiling();
        }

        if (self.ws_mode[ws] == .canvas) {
            self.canvas_shader_dirty = true;
        }
        self.setActiveConstraint(null);
        self.syncExtWorkspaces();
        self.syncAllOutputsVrr();
        self.canvas_shader_dirty = true;
        self.scheduleAllOutputs();
        std.log.info("Switched to workspace {d}", .{ws + 1});
    }

    fn moveFocusedToWorkspace(self: *Server, target_ws: usize) void {
        if (target_ws >= num_workspaces) return;
        self.finishWorkspaceAnim();
        const t = self.focused orelse return;
        if (t.workspace == target_ws) return;

        if (self.grab.toplevel == t) self.grab = .{};

        const old_ws = t.workspace;
        self.i3Remove(old_ws, t);
        t.workspace = target_ws;
        t.has_canvas_geom = false;
        if (self.ws_mode[target_ws] == .tiling and !t.floating) {
            self.i3Insert(target_ws, t);
            if (!t.fullscreen) {
                c.wlr_scene_node_reparent(&t.container.node, self.layer_tiled);
            }
        } else if (!t.fullscreen) {
            c.wlr_scene_node_reparent(&t.container.node, self.layer_floating);
        }

        t.geom_anim_active = false;
        t.geom_anim_scale = false;
        c.wlr_scene_node_set_enabled(&t.container.node, false);
        self.ws_focused[target_ws] = t;

        if (self.ws_focused[old_ws] == t) self.ws_focused[old_ws] = null;
        self.focusToplevel(self.lastToplevelOnWorkspace(old_ws));
        self.arrangeTiling();
        self.syncExtWorkspaces();
        std.log.info("Moved window to workspace {d}", .{target_ws + 1});
    }

    fn toggleLayout(self: *Server) void {
        self.layout_mode = if (self.layout_mode == .dwindle) .i3 else .dwindle;
        self.i3_next_split = null;
        std.log.info("Switched layout to {s}", .{@tagName(self.layout_mode)});
        self.arrangeTiling();
    }

    fn initFloatingGeometry(self: *Server, t: *Toplevel, area: c.wlr_box) void {
        if (t.float_w > 0 and t.float_h > 0) return;
        const geom = t.surfaceGeometry();
        const max_w = @max(360, @divTrunc(area.width * 72, 100));
        const max_h = @max(260, @divTrunc(area.height * 78, 100));
        const def_w = @max(420, @divTrunc(area.width * 60, 100));
        const def_h = @max(300, @divTrunc(area.height * 68, 100));
        const bw = self.config.border_width;
        const w = if (geom.width >= 120) std.math.clamp(geom.width + 2 * bw, 160, max_w) else def_w;
        const h = if (geom.height >= 80) std.math.clamp(geom.height + 2 * bw, 100, max_h) else def_h;
        const step = @mod(self.float_cascade_idx[t.workspace], 6);
        self.float_cascade_idx[t.workspace] += 1;
        const offset = (step - 2) * 28;
        t.float_w = w;
        t.float_h = h;
        t.float_x = std.math.clamp(area.x + @divTrunc(area.width - w, 2) + offset, area.x + 8, @max(area.x + 8, area.x + area.width - w - 8));
        t.float_y = std.math.clamp(area.y + @divTrunc(area.height - h, 2) + offset, area.y + 8, @max(area.y + 8, area.y + area.height - h - 8));
    }

    fn initCanvasGeometry(self: *Server, t: *Toplevel, area: c.wlr_box) void {
        if (t.has_canvas_geom and t.canvas_w > 0 and t.canvas_h > 0) return;
        const ws = t.workspace;
        const gap = @max(16, self.config.gap * 2);
        const bw = self.config.border_width;
        const geom = t.surfaceGeometry();
        const max_w = @max(420, @divTrunc(area.width * 72, 100));
        const max_h = @max(300, @divTrunc(area.height * 78, 100));
        const def_w = @max(480, @divTrunc(area.width * 56, 100));
        const def_h = @max(340, @divTrunc(area.height * 72, 100));
        const w = if (t.cur_w > 0 and t.has_geometry)
            t.cur_w
        else if (geom.width >= 120)
            std.math.clamp(geom.width + 2 * bw, 160, max_w)
        else
            def_w;
        const h = if (t.cur_h > 0 and t.has_geometry)
            t.cur_h
        else if (geom.height >= 80)
            std.math.clamp(geom.height + 2 * bw, 100, max_h)
        else
            def_h;

        // Place neatly to the right of the focused (or rightmost) window on this canvas so windows never overlap
        var anchor: ?*Toplevel = null;
        if (self.focused) |f| {
            if (f != t and f.mapped and f.workspace == ws and f.has_canvas_geom and !f.fullscreen) {
                anchor = f;
            }
        }
        if (anchor == null) {
            var rightmost_edge: i32 = std.math.minInt(i32);
            for (self.toplevels.items) |other| {
                if (other == t or !other.mapped or other.workspace != ws or !other.has_canvas_geom or other.fullscreen) continue;
                const edge = other.canvas_x + other.canvas_w;
                if (edge > rightmost_edge) {
                    rightmost_edge = edge;
                    anchor = other;
                }
            }
        }

        t.canvas_w = w;
        t.canvas_h = h;
        if (anchor) |a| {
            t.canvas_x = a.canvas_x + a.canvas_w + gap;
            t.canvas_y = a.canvas_y;
        } else {
            const cam_xi: i32 = @intFromFloat(@round(self.ws_cam_x[ws]));
            const cam_yi: i32 = @intFromFloat(@round(self.ws_cam_y[ws]));
            t.canvas_x = cam_xi + area.x + @divTrunc(area.width - w, 2);
            t.canvas_y = cam_yi + area.y + @divTrunc(area.height - h, 2);
        }
        t.has_canvas_geom = true;
    }

    const canvas_min_zoom: f64 = 0.20;
    const canvas_max_zoom: f64 = 1.50;

    fn getCanvasViewArea(self: *Server) c.wlr_box {
        var area = self.usable_area;
        if (area.width <= 0 or area.height <= 0) {
            c.wlr_output_layout_get_box(self.output_layout, null, &area);
        }
        return area;
    }

    fn applyCanvasWindowVisual(self: *Server, t: *Toplevel, ws: usize) void {
        const z = self.ws_cam_zoom[ws];
        const cam_x = self.ws_cam_x[ws];
        const cam_y = self.ws_cam_y[ws];
        const bw = self.config.border_width;
        const sx: i32 = @intFromFloat(@round((@as(f64, @floatFromInt(t.canvas_x)) - cam_x) * z));
        const sy: i32 = @intFromFloat(@round((@as(f64, @floatFromInt(t.canvas_y)) - cam_y) * z));
        const sw: i32 = @max(16, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(t.canvas_w)) * z))));
        const sh: i32 = @max(16, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(t.canvas_h)) * z))));
        const sbw: i32 = if (bw > 0) @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(bw)) * z)))) else 0;
        const zoomed = @abs(z - 1.0) > 0.001;

        t.cur_x = sx;
        t.cur_y = sy;
        t.cur_w = sw;
        t.cur_h = sh;
        t.cur_bw = sbw;
        if (!t.geom_anim_active) {
            t.applyVisualGeometry(sx, sy, sw, sh, sbw, zoomed);
        }
    }

    fn updateCanvasWindowPositions(self: *Server, ws: usize) void {
        if (self.ws_mode[ws] != .canvas) return;
        for (self.toplevels.items) |t| {
            if (!t.mapped or t.workspace != ws or t.fullscreen or !t.has_canvas_geom) continue;
            self.applyCanvasWindowVisual(t, ws);
        }
        if (ws == self.active_ws) {
            self.canvas_shader_dirty = true;
        }
        self.scheduleAllOutputs();
    }

    fn panZoomCanvasTo(self: *Server, ws: usize, target_x: f64, target_y: f64, target_zoom_raw: f64, animate: bool) void {
        if (self.ws_mode[ws] != .canvas) return;
        const target_zoom = std.math.clamp(target_zoom_raw, canvas_min_zoom, canvas_max_zoom);
        if (animate and self.config.zoom_animation and self.config.zoom_duration_ms > 0) {
            self.ws_cam_anim_active[ws] = true;
            self.ws_cam_start_ns[ws] = 0; // Anchor on first rendered VBlank
            self.ws_cam_start_x[ws] = self.ws_cam_x[ws];
            self.ws_cam_start_y[ws] = self.ws_cam_y[ws];
            self.ws_cam_start_zoom[ws] = self.ws_cam_zoom[ws];
            self.ws_cam_target_x[ws] = target_x;
            self.ws_cam_target_y[ws] = target_y;
            self.ws_cam_target_zoom[ws] = target_zoom;
            if (ws == self.active_ws) self.canvas_shader_dirty = true;
            self.scheduleAllOutputs();
        } else {
            self.ws_cam_anim_active[ws] = false;
            self.ws_cam_x[ws] = target_x;
            self.ws_cam_y[ws] = target_y;
            self.ws_cam_zoom[ws] = target_zoom;
            self.ws_cam_target_x[ws] = target_x;
            self.ws_cam_target_y[ws] = target_y;
            self.ws_cam_target_zoom[ws] = target_zoom;
            self.updateCanvasWindowPositions(ws);
        }
    }

    fn panCanvasTo(self: *Server, ws: usize, target_x: f64, target_y: f64, animate: bool) void {
        const cur_z = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_zoom[ws] else self.ws_cam_zoom[ws];
        self.panZoomCanvasTo(ws, target_x, target_y, cur_z, animate);
    }

    fn panCanvasBy(self: *Server, ws: usize, dx: f64, dy: f64) void {
        const base_x = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_x[ws] else self.ws_cam_x[ws];
        const base_y = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_y[ws] else self.ws_cam_y[ws];
        const base_z = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_zoom[ws] else self.ws_cam_zoom[ws];
        self.panZoomCanvasTo(ws, base_x + dx / base_z, base_y + dy / base_z, base_z, true);
    }

    fn zoomCanvasAt(self: *Server, ws: usize, factor: f64, pivot_sx: f64, pivot_sy: f64, animate: bool) void {
        if (self.ws_mode[ws] != .canvas) return;
        const base_x = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_x[ws] else self.ws_cam_x[ws];
        const base_y = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_y[ws] else self.ws_cam_y[ws];
        const base_z = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_zoom[ws] else self.ws_cam_zoom[ws];
        const new_z = std.math.clamp(base_z * factor, canvas_min_zoom, canvas_max_zoom);
        if (@abs(new_z - base_z) < 0.001) return;

        // Keep world point under (pivot_sx, pivot_sy) pinned in place
        const world_px = base_x + pivot_sx / base_z;
        const world_py = base_y + pivot_sy / base_z;
        const new_cam_x = world_px - pivot_sx / new_z;
        const new_cam_y = world_py - pivot_sy / new_z;
        self.panZoomCanvasTo(ws, new_cam_x, new_cam_y, new_z, animate);
    }

    fn zoomCanvasStep(self: *Server, factor: f64) void {
        const ws = self.active_ws;
        if (self.ws_mode[ws] != .canvas) return;
        const area = self.getCanvasViewArea();
        const px = if (area.width > 0) @as(f64, @floatFromInt(area.x)) + @as(f64, @floatFromInt(area.width)) * 0.5 else self.cursor.x;
        const py = if (area.height > 0) @as(f64, @floatFromInt(area.y)) + @as(f64, @floatFromInt(area.height)) * 0.5 else self.cursor.y;
        self.zoomCanvasAt(ws, factor, px, py, true);
    }

    fn resetCanvasZoom(self: *Server) void {
        const ws = self.active_ws;
        if (self.ws_mode[ws] != .canvas) return;
        const area = self.getCanvasViewArea();
        if (area.width <= 0 or area.height <= 0) return;
        const view_cx = @as(f64, @floatFromInt(area.x)) + @as(f64, @floatFromInt(area.width)) * 0.5;
        const view_cy = @as(f64, @floatFromInt(area.y)) + @as(f64, @floatFromInt(area.height)) * 0.5;
        if (self.focused) |t| {
            if (t.mapped and t.workspace == ws and !t.fullscreen and t.has_canvas_geom) {
                const win_cx = @as(f64, @floatFromInt(t.canvas_x)) + @as(f64, @floatFromInt(t.canvas_w)) * 0.5;
                const win_cy = @as(f64, @floatFromInt(t.canvas_y)) + @as(f64, @floatFromInt(t.canvas_h)) * 0.5;
                self.panZoomCanvasTo(ws, win_cx - view_cx, win_cy - view_cy, 1.0, true);
                return;
            }
        }
        const cur_z = self.ws_cam_zoom[ws];
        const center_wx = self.ws_cam_x[ws] + view_cx / cur_z;
        const center_wy = self.ws_cam_y[ws] + view_cy / cur_z;
        self.panZoomCanvasTo(ws, center_wx - view_cx, center_wy - view_cy, 1.0, true);
    }

    fn toggleCanvasOverview(self: *Server) void {
        const ws = self.active_ws;
        if (self.ws_mode[ws] != .canvas) return;
        const cur_z = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_zoom[ws] else self.ws_cam_zoom[ws];
        if (cur_z < 0.92) {
            self.resetCanvasZoom();
            return;
        }

        const area = self.getCanvasViewArea();
        if (area.width <= 0 or area.height <= 0) return;
        const view_cx = @as(f64, @floatFromInt(area.x)) + @as(f64, @floatFromInt(area.width)) * 0.5;
        const view_cy = @as(f64, @floatFromInt(area.y)) + @as(f64, @floatFromInt(area.height)) * 0.5;

        var min_x: i32 = std.math.maxInt(i32);
        var min_y: i32 = std.math.maxInt(i32);
        var max_x: i32 = std.math.minInt(i32);
        var max_y: i32 = std.math.minInt(i32);
        var count: usize = 0;
        for (self.toplevels.items) |t| {
            if (!t.mapped or t.workspace != ws or t.fullscreen or !t.has_canvas_geom) continue;
            min_x = @min(min_x, t.canvas_x);
            min_y = @min(min_y, t.canvas_y);
            max_x = @max(max_x, t.canvas_x + t.canvas_w);
            max_y = @max(max_y, t.canvas_y + t.canvas_h);
            count += 1;
        }

        if (count == 0) {
            self.zoomCanvasAt(ws, 0.55, view_cx, view_cy, true);
            return;
        }

        const pad: f64 = 120.0;
        const span_w: f64 = @max(320.0, @as(f64, @floatFromInt(max_x - min_x)) + pad * 2.0);
        const span_h: f64 = @max(240.0, @as(f64, @floatFromInt(max_y - min_y)) + pad * 2.0);
        const fit_w = @as(f64, @floatFromInt(area.width)) / span_w;
        const fit_h = @as(f64, @floatFromInt(area.height)) / span_h;
        const target_z = std.math.clamp(@min(fit_w, fit_h), canvas_min_zoom, 0.72);

        const box_cx = (@as(f64, @floatFromInt(min_x)) + @as(f64, @floatFromInt(max_x))) * 0.5;
        const box_cy = (@as(f64, @floatFromInt(min_y)) + @as(f64, @floatFromInt(max_y))) * 0.5;
        const target_cam_x = box_cx - view_cx / target_z;
        const target_cam_y = box_cy - view_cy / target_z;
        self.panZoomCanvasTo(ws, target_cam_x, target_cam_y, target_z, true);
    }

    fn panCanvasToCenter(self: *Server, ws: usize, t: *Toplevel) void {
        if (self.ws_mode[ws] != .canvas or !t.has_canvas_geom or t.fullscreen) return;
        const area = self.getCanvasViewArea();
        if (area.width <= 0 or area.height <= 0) return;
        const z = if (self.ws_cam_anim_active[ws]) self.ws_cam_target_zoom[ws] else self.ws_cam_zoom[ws];
        const win_cx = @as(f64, @floatFromInt(t.canvas_x)) + @as(f64, @floatFromInt(t.canvas_w)) * 0.5;
        const win_cy = @as(f64, @floatFromInt(t.canvas_y)) + @as(f64, @floatFromInt(t.canvas_h)) * 0.5;
        const view_cx = @as(f64, @floatFromInt(area.x)) + @as(f64, @floatFromInt(area.width)) * 0.5;
        const view_cy = @as(f64, @floatFromInt(area.y)) + @as(f64, @floatFromInt(area.height)) * 0.5;
        self.panZoomCanvasTo(ws, win_cx - view_cx / z, win_cy - view_cy / z, z, true);
    }

    fn centerCanvas(self: *Server) void {
        const ws = self.active_ws;
        if (self.ws_mode[ws] != .canvas) return;
        if (self.focused) |t| {
            if (t.mapped and t.workspace == ws and !t.fullscreen and t.has_canvas_geom) {
                self.panCanvasToCenter(ws, t);
                return;
            }
        }
        self.panZoomCanvasTo(ws, 0.0, 0.0, 1.0, true);
    }

    fn setWorkspaceMode(self: *Server, ws: usize, new_mode: WindowMode) void {
        if (ws >= num_workspaces) return;
        const old_mode = self.ws_mode[ws];
        if (old_mode == new_mode) return;

        self.grab = .{};
        self.ws_cam_anim_active[ws] = false;
        self.ws_mode[ws] = new_mode;

        const all_edges: u32 = c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT;
        const cam_xi: i32 = @intFromFloat(@round(self.ws_cam_x[ws]));
        const cam_yi: i32 = @intFromFloat(@round(self.ws_cam_y[ws]));

        for (self.toplevels.items) |t| {
            if (!t.mapped or t.workspace != ws or t.fullscreen) continue;
            switch (new_mode) {
                .tiling => {
                    if (!t.floating) {
                        self.i3Insert(ws, t);
                        c.wlr_scene_node_reparent(&t.container.node, self.layer_tiled);
                        t.setTiledState(all_edges);
                    } else {
                        c.wlr_scene_node_reparent(&t.container.node, self.layer_floating);
                    }
                },
                .floating => {
                    if (t.float_w <= 0 or t.float_h <= 0) {
                        if (t.cur_w > 0 and t.cur_h > 0) {
                            t.float_x = t.cur_x;
                            t.float_y = t.cur_y;
                            t.float_w = t.cur_w;
                            t.float_h = t.cur_h;
                        }
                    }
                    c.wlr_scene_node_reparent(&t.container.node, self.layer_floating);
                    t.setTiledState(c.WLR_EDGE_NONE);
                },
                .canvas => {
                    if (!t.has_canvas_geom or t.canvas_w <= 0 or t.canvas_h <= 0) {
                        if (t.cur_w > 0 and t.cur_h > 0) {
                            t.canvas_x = t.cur_x + cam_xi;
                            t.canvas_y = t.cur_y + cam_yi;
                            t.canvas_w = t.cur_w;
                            t.canvas_h = t.cur_h;
                            t.has_canvas_geom = true;
                        }
                    }
                    c.wlr_scene_node_reparent(&t.container.node, self.layer_floating);
                    t.setTiledState(c.WLR_EDGE_NONE);
                },
            }
        }

        if (self.focused) |f| {
            if (f.workspace == ws and !f.fullscreen) {
                c.wlr_scene_node_raise_to_top(&f.container.node);
            }
        }

        std.log.info("Workspace {d} mode -> {s}", .{ ws + 1, @tagName(new_mode) });
        if (ws == self.active_ws) {
            self.canvas_shader_dirty = true;
            self.arrangeTiling();
            self.scheduleAllOutputs();
        }
    }

    fn cycleWorkspaceMode(self: *Server) void {
        const next: WindowMode = switch (self.ws_mode[self.active_ws]) {
            .tiling => .floating,
            .floating => .canvas,
            .canvas => .tiling,
        };
        self.setWorkspaceMode(self.active_ws, next);
    }

    fn arrangeDwindle(self: *Server, box: c.wlr_box, gap: i32, bw: i32) void {
        // Count tiled (non-floating, non-fullscreen) windows on active workspace
        var tiled_count: usize = 0;
        for (self.toplevels.items) |t| {
            if (t.workspace == self.active_ws and !t.floating and !t.fullscreen) tiled_count += 1;
        }
        if (tiled_count == 0) return;

        var rx = box.x + gap;
        var ry = box.y + gap;
        var rw = @max(1, box.width - 2 * gap);
        var rh = @max(1, box.height - 2 * gap);

        var idx: usize = 0;
        for (self.toplevels.items) |t| {
            if (t.workspace != self.active_ws or t.floating or t.fullscreen) continue;
            if (idx == tiled_count - 1) {
                t.setGeometry(rx, ry, rw, rh, bw);
                break;
            }
            if (rw >= rh) {
                const w1 = @max(1, @divTrunc(rw - gap, 2));
                t.setGeometry(rx, ry, w1, rh, bw);
                rx += w1 + gap;
                rw = @max(1, rw - w1 - gap);
            } else {
                const h1 = @max(1, @divTrunc(rh - gap, 2));
                t.setGeometry(rx, ry, rw, h1, bw);
                ry += h1 + gap;
                rh = @max(1, rh - h1 - gap);
            }
            idx += 1;
        }
    }

    fn arrangeTiling(self: *Server) void {
        var full_box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, null, &full_box);
        if (full_box.width <= 0 or full_box.height <= 0) return;

        c.wlr_scene_node_set_position(&self.bg_rect.node, full_box.x, full_box.y);
        c.wlr_scene_rect_set_size(self.bg_rect, full_box.width, full_box.height);
        self.layoutWallpaper(full_box);

        if (self.lock.locked or self.lock.anim_active) {
            self.lock.layout(full_box);
        }

        const box = self.arrangeLayers(full_box);
        if (box.width <= 0 or box.height <= 0) return;
        self.syncXWaylandWorkareas();

        const gap = self.config.gap;
        const bw = self.config.border_width;
        const mode = self.ws_mode[self.active_ws];

        switch (mode) {
            .tiling => {
                // Lay out tiled windows on active workspace using cursor-anchored BSP tree
                // (dwindle auto-splits along longer edge; i3 additionally honors Mod+H/S/E split overrides)
                if (self.i3_roots[self.active_ws]) |root| {
                    const ix = box.x + gap;
                    const iy = box.y + gap;
                    const iw = @max(1, box.width - 2 * gap);
                    const ih = @max(1, box.height - 2 * gap);
                    i3LayoutNode(root, ix, iy, iw, ih, gap, bw);
                }

                // Apply fullscreen & per-window floating geometries on active workspace
                for (self.toplevels.items) |t| {
                    if (t.workspace != self.active_ws) continue;
                    if (t.fullscreen) {
                        t.setGeometry(full_box.x, full_box.y, full_box.width, full_box.height, 0);
                    } else if (t.floating) {
                        self.initFloatingGeometry(t, box);
                        t.setGeometry(t.float_x, t.float_y, t.float_w, t.float_h, bw);
                    }
                }
            },
            .floating => {
                for (self.toplevels.items) |t| {
                    if (t.workspace != self.active_ws) continue;
                    if (t.fullscreen) {
                        t.setGeometry(full_box.x, full_box.y, full_box.width, full_box.height, 0);
                    } else {
                        self.initFloatingGeometry(t, box);
                        t.setGeometry(t.float_x, t.float_y, t.float_w, t.float_h, bw);
                    }
                }
            },
            .canvas => {
                const ws = self.active_ws;
                const z = self.ws_cam_zoom[ws];
                const zoomed = @abs(z - 1.0) > 0.001;
                for (self.toplevels.items) |t| {
                    if (t.workspace != ws) continue;
                    if (t.fullscreen) {
                        t.setGeometry(full_box.x, full_box.y, full_box.width, full_box.height, 0);
                    } else {
                        self.initCanvasGeometry(t, box);
                        // Keep logical client size at 1:1 world dimensions so zooming is pure GPU scaling
                        const cw = @max(1, t.canvas_w - 2 * bw);
                        const ch = @max(1, t.canvas_h - 2 * bw);
                        const cam_xi: i32 = @intFromFloat(@round(self.ws_cam_x[ws]));
                        const cam_yi: i32 = @intFromFloat(@round(self.ws_cam_y[ws]));
                        if (zoomed) {
                            t.configureGeometry(t.canvas_x - cam_xi + bw, t.canvas_y - cam_yi + bw, cw, ch);
                            t.geom_anim_active = false;
                            t.geom_anim_scale = false;
                            t.has_geometry = true;
                            self.applyCanvasWindowVisual(t, ws);
                        } else {
                            t.setGeometry(t.canvas_x - cam_xi, t.canvas_y - cam_yi, t.canvas_w, t.canvas_h, bw);
                        }
                    }
                }
            },
        }
    }

    fn setFullscreen(self: *Server, t: *Toplevel, want_fs: bool) void {
        if (t.fullscreen == want_fs) {
            if (t.xdgBase()) |xb| {
                if (xb.initialized) {
                    _ = c.wlr_xdg_surface_schedule_configure(xb);
                }
            }
            return;
        }

        if (self.grab.toplevel == t) self.grab = .{};
        t.fullscreen = want_fs;
        t.geom_anim_active = false;

        const ws_mode = self.ws_mode[t.workspace];
        t.setFullscreenState(want_fs);
        if (want_fs or ws_mode != .tiling or t.floating) {
            t.setTiledState(c.WLR_EDGE_NONE);
        } else {
            const all_edges: u32 = c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT;
            t.setTiledState(all_edges);
        }

        if (want_fs) {
            c.wlr_scene_node_reparent(&t.container.node, self.layer_fullscreen);
            c.wlr_scene_node_raise_to_top(&t.container.node);
        } else {
            const use_float_layer = (ws_mode != .tiling) or t.floating;
            c.wlr_scene_node_reparent(&t.container.node, if (use_float_layer) self.layer_floating else self.layer_tiled);
        }

        if (t.foreign_handle) |fh| {
            c.wlr_foreign_toplevel_handle_v1_set_fullscreen(fh, want_fs);
        }

        if (t.mapped) {
            c.wlr_scene_node_set_enabled(&t.container.node, t.workspace == self.active_ws);
            self.arrangeTiling();
            t.applyCornerRadius();
            self.syncAllOutputsVrr();
            self.scheduleAllOutputs();
        }
    }

    fn toggleFullscreen(self: *Server) void {
        const t = self.focused orelse return;
        self.setFullscreen(t, !t.fullscreen);
    }

    fn toggleFloating(self: *Server) void {
        if (self.ws_mode[self.active_ws] != .tiling) {
            // In floating/canvas mode, Mod+V toggles the workspace back to tiling
            self.setWorkspaceMode(self.active_ws, .tiling);
            return;
        }
        const t = self.focused orelse return;
        if (t.fullscreen) {
            self.setFullscreen(t, false);
        }
        const bw = self.config.border_width;

        if (!t.floating) {
            self.i3Remove(t.workspace, t);
            t.floating = true;
            c.wlr_scene_node_reparent(&t.container.node, self.layer_floating);
            c.wlr_scene_node_raise_to_top(&t.container.node);
            t.setTiledState(c.WLR_EDGE_NONE);

            var box: c.wlr_box = undefined;
            const cursor_out = c.wlr_output_layout_output_at(self.output_layout, self.cursor.x, self.cursor.y);
            c.wlr_output_layout_get_box(self.output_layout, cursor_out, &box);
            if (box.width <= 0 or box.height <= 0) {
                c.wlr_output_layout_get_box(self.output_layout, null, &box);
            }
            if (t.float_w <= 0 or t.float_h <= 0) {
                t.float_w = @max(320, @divTrunc(box.width * 65, 100));
                t.float_h = @max(240, @divTrunc(box.height * 70, 100));
                t.float_x = box.x + @divTrunc(box.width - t.float_w, 2);
                t.float_y = box.y + @divTrunc(box.height - t.float_h, 2);
            }
            t.setGeometry(t.float_x, t.float_y, t.float_w, t.float_h, bw);
            self.arrangeTiling();
        } else {
            if (self.grab.toplevel == t) self.grab = .{};
            t.float_x = t.cur_x;
            t.float_y = t.cur_y;
            t.float_w = t.cur_w;
            t.float_h = t.cur_h;
            t.floating = false;
            self.i3Insert(t.workspace, t);
            c.wlr_scene_node_reparent(&t.container.node, self.layer_tiled);
            const all_edges: u32 = c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT;
            t.setTiledState(all_edges);
            self.arrangeTiling();
        }
    }

    fn spawnGhostFade(self: *Server, t: *Toplevel) void {
        if (!self.config.zoom_animation or self.config.zoom_duration_ms <= 0 or t.opacity <= 0.01) return;
        const zoom_dur = self.config.zoom_duration_ms;

        const ghost_tree: *c.wlr_scene_tree = c.wlr_scene_tree_create(self.layer_fade) orelse return;
        const ghost = allocator.create(GhostFade) catch {
            c.wlr_scene_node_destroy(&ghost_tree.node);
            return;
        };

        const base_col = if (self.focused == t)
            self.config.border_color_active
        else
            self.config.border_color_inactive;

        ghost.* = .{
            .tree = ghost_tree,
            .border_base_color = base_col,
            .origin_x = t.vis_x,
            .origin_y = t.vis_y,
            .origin_w = t.vis_w,
            .origin_h = t.vis_h,
            .border_bw = t.cur_bw,
            .corner_radius = if (t.fullscreen) 0 else self.config.corner_radius,
            .zoom_enabled = true,
            .zoom_ratio = self.config.zoom_ratio,
            .start_ns = 0, // Anchor to first rendered VBlank frame
            .fade_duration_ms = 0,
            .zoom_duration_ms = zoom_dur,
            .start_opacity = t.opacity,
        };

        // Snapshot hollow rounded border ring behind buffers so close swoop keeps its border
        const col = scaleColor(base_col, t.opacity);
        if (t.border_rect.node.enabled and t.vis_w > 0 and t.vis_h > 0 and t.cur_bw > 0) {
            if (c.wlr_scene_rect_create(ghost_tree, t.vis_w, t.vis_h, &col)) |r| {
                configureHollowBorder(r, t.vis_x, t.vis_y, t.vis_w, t.vis_h, t.cur_bw, ghost.corner_radius);
                ghost.border_rect = r;
            }
        }

        if (t.using_zoom_proxy) {
            c.wlr_scene_node_for_each_buffer(&t.zoom_proxy_node.node, snapshotBufferCb, ghost);
        } else {
            c.wlr_scene_node_for_each_buffer(&t.xdg_tree.node, snapshotBufferCb, ghost);
        }

        if (c.getenv("PORTABLEWM_DEBUG") != null) {
            std.log.info("Close anim spawned: bufs={d}, border={}, rect=({d},{d},{d}x{d})", .{
                ghost.bufs.items.len,
                ghost.border_rect != null,
                t.vis_x,
                t.vis_y,
                t.vis_w,
                t.vis_h,
            });
        }

        if (ghost.bufs.items.len == 0 and ghost.border_rect == null) {
            ghost.deinit();
            return;
        }

        self.ghosts.append(allocator, ghost) catch {
            ghost.deinit();
            return;
        };
        self.scheduleAllOutputs();
    }

    fn spawnLayerFadeOut(self: *Server, ls: *LayerSurface) void {
        if (!ls.is_rofi or self.config.fade_duration_ms <= 0 or ls.opacity <= 0.01) return;
        const parent_tree = self.layerTreeFor(ls.current_layer);
        const fade_tree: *c.wlr_scene_tree = c.wlr_scene_tree_create(parent_tree) orelse return;
        const fade = allocator.create(LayerFadeOut) catch {
            c.wlr_scene_node_destroy(&fade_tree.node);
            return;
        };
        fade.* = .{
            .tree = fade_tree,
            .start_ns = 0, // Anchor to first rendered VBlank frame
            .duration_ms = @max(1, @divTrunc(self.config.fade_duration_ms * 85, 100)),
            .start_opacity = ls.opacity,
        };
        c.wlr_scene_node_for_each_buffer(&ls.scene_layer.tree.*.node, snapshotLayerBufferCb, fade);
        if (fade.bufs.items.len == 0) {
            fade.deinit();
            return;
        }
        if (c.getenv("PORTABLEWM_DEBUG") != null) {
            std.log.info("Rofi Alpha-Out started: bufs={d}, dur={d}ms", .{ fade.bufs.items.len, fade.duration_ms });
        }
        self.layer_fades.append(allocator, fade) catch {
            fade.deinit();
            return;
        };
        self.scheduleAllOutputs();
    }

    fn switchKeyboardLayout(self: *Server) void {
        for (self.keyboards.items) |kb| {
            const km = kb.wlr_keyboard.keymap orelse continue;
            const num_layouts = c.xkb_keymap_num_layouts(km);
            if (num_layouts <= 1) continue;
            const next_group: u32 = (kb.wlr_keyboard.modifiers.group + 1) % num_layouts;
            c.wlr_keyboard_notify_modifiers(
                kb.wlr_keyboard,
                kb.wlr_keyboard.modifiers.depressed,
                kb.wlr_keyboard.modifiers.latched,
                kb.wlr_keyboard.modifiers.locked,
                next_group,
            );
            const name_ptr = c.xkb_keymap_layout_get_name(km, next_group);
            if (name_ptr != null) {
                std.log.info("Keyboard layout -> [{d}] {s}", .{ next_group, std.mem.span(name_ptr) });
            }
        }
    }

    fn enterLockscreen(self: *Server) void {
        if (self.lock.locked) return;
        self.finishWorkspaceAnim();
        self.grab = .{};
        self.lock.locked = true;
        self.lock.saved_focus = self.focused;
        @memset(&self.lock.pw_buf, 0);
        self.lock.pw_len = 0;
        self.lock.error_until_ns = 0;

        self.setActiveConstraint(null);
        c.wlr_seat_keyboard_notify_clear_focus(self.seat);
        c.wlr_seat_pointer_clear_focus(self.seat);
        c.wlr_cursor_set_xcursor(self.cursor, self.cursor_mgr, "default");

        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, null, &box);
        if (box.width > 0 and box.height > 0) {
            self.lock.layout(box);
        }

        const now_ns = nowNs();
        c.wlr_scene_node_set_enabled(&self.layer_lock.node, true);
        if (self.config.fade_duration_ms > 0) {
            self.lock.anim_active = true;
            self.lock.anim_start_ns = now_ns;
            self.lock.anim_from = self.lock.opacity;
            self.lock.anim_to = 1.0;
        } else {
            self.lock.anim_active = false;
            self.lock.opacity = 1.0;
        }
        self.lock.applyColors(now_ns);
        self.scheduleAllOutputs();
        std.log.info("Session locked", .{});
    }

    fn exitLockscreen(self: *Server) void {
        if (!self.lock.locked) return;
        self.lock.locked = false;
        @memset(&self.lock.pw_buf, 0);
        self.lock.pw_len = 0;
        self.lock.error_until_ns = 0;

        const now_ns = nowNs();
        if (self.config.fade_duration_ms > 0) {
            self.lock.anim_active = true;
            self.lock.anim_start_ns = now_ns;
            self.lock.anim_from = self.lock.opacity;
            self.lock.anim_to = 0.0;
        } else {
            self.lock.anim_active = false;
            self.lock.opacity = 0.0;
            c.wlr_scene_node_set_enabled(&self.layer_lock.node, false);
        }
        self.lock.applyColors(now_ns);

        // Validate focused_layer in case a layer surface died while locked
        if (self.focused_layer) |fl| {
            var still_valid = false;
            for (self.layer_surfaces.items) |ls| {
                if (ls.layer_surface == fl and ls.mapped) {
                    still_valid = true;
                    break;
                }
            }
            if (!still_valid) self.focused_layer = null;
        }

        const restore = blk: {
            if (self.lock.saved_focus) |sf| {
                if (sf.mapped and sf.workspace == self.active_ws) break :blk sf;
            }
            break :blk self.lastToplevelOnWorkspace(self.active_ws);
        };
        self.lock.saved_focus = null;

        // Re-apply keyboard focus cleanly (respecting any active exclusive layer)
        self.focused = null;
        self.updateLayerFocus();
        if (self.focused_layer == null) {
            self.focusToplevel(restore);
        }
        self.scheduleAllOutputs();
        std.log.info("Session unlocked", .{});
    }

    fn hasActiveAnimations(self: *const Server) bool {
        if (self.ws_anim_active or self.ghosts.items.len > 0 or self.layer_fades.items.len > 0 or self.lock.anim_active) {
            return true;
        }
        for (self.ws_cam_anim_active) |active| {
            if (active) return true;
        }
        if (self.lock.locked and self.lock.error_until_ns > 0) return true;
        for (self.toplevels.items) |t| {
            if (t.fade_in_active or t.geom_anim_active) return true;
        }
        for (self.layer_surfaces.items) |ls| {
            if (ls.fade_in_active) return true;
        }
        return false;
    }

    fn hasActiveFullscreen(self: *const Server) bool {
        if (self.lock.locked) return false;
        for (self.toplevels.items) |t| {
            if (t.mapped and t.workspace == self.active_ws and t.fullscreen) return true;
        }
        return false;
    }

    fn syncAllOutputsVrr(self: *Server) void {
        for (self.outputs.items) |out| {
            updateOutputVrr(self, out);
        }
    }

    fn allowTearingForOutput(self: *const Server, _: *const Output) bool {
        if (self.config.allow_tearing == .off or self.lock.locked) return false;
        const t = self.focused orelse return false;
        if (!t.mapped or t.workspace != self.active_ws) return false;
        return switch (self.config.allow_tearing) {
            .off => false,
            .on => t.tearing_hint,
            .fullscreen => t.fullscreen and t.tearing_hint,
        };
    }

    fn stepAnimations(self: *Server, target_ns: i64, frame_step_ns: i64) bool {
        var any_active = false;
        const anchor_step: i64 = if (frame_step_ns > 0) frame_step_ns else 6_060_606;

        // 1. Fade-in + smooth zoom/glide animations for mapped windows (evaluated at predicted VBlank ns)
        for (self.toplevels.items) |t| {
            if (t.fade_in_active) {
                if (t.fade_start_ns == 0) t.fade_start_ns = target_ns - anchor_step;
                const dur: f64 = @floatFromInt(@max(1, self.config.fade_duration_ms));
                const elapsed_ms: f64 = @as(f64, @floatFromInt(@max(0, target_ns - t.fade_start_ns))) / 1_000_000.0;
                const raw_t: f32 = @floatCast(elapsed_ms / dur);
                if (raw_t >= 1.0) {
                    t.opacity = 1.0;
                    t.fade_in_active = false;
                } else {
                    t.opacity = 0.35 + 0.65 * easeOutCubic(raw_t);
                    any_active = true;
                }
                t.applyOpacity();
            }

            if (t.geom_anim_active) {
                if (t.geom_anim_start_ns == 0) t.geom_anim_start_ns = target_ns - anchor_step;
                const dur: f64 = @floatFromInt(@max(1, self.config.zoom_duration_ms));
                const elapsed_ms: f64 = @as(f64, @floatFromInt(@max(0, target_ns - t.geom_anim_start_ns))) / 1_000_000.0;
                const raw_t: f32 = @floatCast(elapsed_ms / dur);
                if (raw_t >= 1.0 or !self.config.zoom_animation or self.config.zoom_duration_ms <= 0) {
                    t.geom_anim_active = false;
                    t.geom_anim_scale = false;
                    t.applyVisualGeometry(t.cur_x, t.cur_y, t.cur_w, t.cur_h, t.cur_bw, false);
                } else {
                    const p_pos = easeSpring(raw_t);
                    const p_size = if (t.geom_anim_scale) p_pos else easeTileSize(raw_t);
                    const vx = lerpI32(t.start_x, t.cur_x, p_pos);
                    const vy = lerpI32(t.start_y, t.cur_y, p_pos);
                    const vw = @max(1, lerpI32(t.start_w, t.cur_w, p_size));
                    const vh = @max(1, lerpI32(t.start_h, t.cur_h, p_size));
                    if (vx != t.vis_x or vy != t.vis_y or vw != t.vis_w or vh != t.vis_h) {
                        t.applyVisualGeometry(vx, vy, vw, vh, t.cur_bw, t.geom_anim_scale);
                    }
                    any_active = true;
                }
            }
        }

        // 1b. Horizontal workspace slide (1:1 crisp pixels with subtle spring settle)
        if (self.ws_anim_active) {
            if (self.ws_anim_start_ns == 0) self.ws_anim_start_ns = target_ns - anchor_step;
            var box: c.wlr_box = undefined;
            const cursor_out = c.wlr_output_layout_output_at(self.output_layout, self.cursor.x, self.cursor.y);
            c.wlr_output_layout_get_box(self.output_layout, cursor_out, &box);
            if (box.width <= 0 or box.height <= 0) {
                c.wlr_output_layout_get_box(self.output_layout, null, &box);
            }
            const dur: f64 = @floatFromInt(@max(1, self.config.zoom_duration_ms));
            const elapsed_ms: f64 = @as(f64, @floatFromInt(@max(0, target_ns - self.ws_anim_start_ns))) / 1_000_000.0;
            const raw_t: f32 = @floatCast(elapsed_ms / dur);
            if (raw_t >= 1.0 or !self.config.zoom_animation or self.config.zoom_duration_ms <= 0 or box.width <= 0) {
                self.finishWorkspaceAnim();
            } else {
                const p = easeWsSlide(raw_t);
                const old_dx = lerpI32(0, -self.ws_anim_dir * box.width, p);
                const new_dx = lerpI32(self.ws_anim_dir * box.width, 0, p);
                for (self.toplevels.items) |t| {
                    if (!t.mapped) continue;
                    if (t.workspace == self.ws_anim_from_ws) {
                        c.wlr_scene_node_set_position(&t.container.node, t.cur_x + old_dx, t.cur_y);
                    } else if (t.workspace == self.active_ws) {
                        c.wlr_scene_node_set_position(&t.container.node, t.vis_x + new_dx, t.vis_y);
                    }
                }
                any_active = true;
            }
        }

        // 1c. Smooth 2D infinite canvas camera pan + zero-drift zoom (pure GPU scaling/translation)
        for (0..num_workspaces) |ws| {
            if (!self.ws_cam_anim_active[ws]) continue;
            if (self.ws_cam_start_ns[ws] == 0) self.ws_cam_start_ns[ws] = target_ns - anchor_step;
            const dur: f64 = @floatFromInt(@max(1, self.config.zoom_duration_ms));
            const elapsed_ms: f64 = @as(f64, @floatFromInt(@max(0, target_ns - self.ws_cam_start_ns[ws]))) / 1_000_000.0;
            const raw_t: f32 = @floatCast(elapsed_ms / dur);
            if (raw_t >= 1.0 or !self.config.zoom_animation or self.config.zoom_duration_ms <= 0) {
                self.ws_cam_x[ws] = self.ws_cam_target_x[ws];
                self.ws_cam_y[ws] = self.ws_cam_target_y[ws];
                self.ws_cam_zoom[ws] = self.ws_cam_target_zoom[ws];
                self.ws_cam_anim_active[ws] = false;
            } else {
                const p: f64 = @floatCast(easeTileSize(raw_t));
                const z0 = self.ws_cam_start_zoom[ws];
                const z1 = self.ws_cam_target_zoom[ws];
                const z = std.math.clamp(z0 + (z1 - z0) * p, canvas_min_zoom, canvas_max_zoom);
                // Hyperbolic 1/z blend keeps zoom pivot pinned with zero pixel drift
                const q: f64 = if (@abs(z1 - z0) > 1e-4)
                    (1.0 / z - 1.0 / z0) / (1.0 / z1 - 1.0 / z0)
                else
                    @floatCast(easeWsSlide(raw_t));
                self.ws_cam_zoom[ws] = z;
                self.ws_cam_x[ws] = self.ws_cam_start_x[ws] + (self.ws_cam_target_x[ws] - self.ws_cam_start_x[ws]) * q;
                self.ws_cam_y[ws] = self.ws_cam_start_y[ws] + (self.ws_cam_target_y[ws] - self.ws_cam_start_y[ws]) * q;
                any_active = true;
            }
            if (ws == self.active_ws and self.ws_mode[ws] == .canvas) {
                self.canvas_shader_dirty = true;
                for (self.toplevels.items) |t| {
                    if (!t.mapped or t.workspace != ws or t.fullscreen or !t.has_canvas_geom) continue;
                    if (!self.ws_anim_active) {
                        self.applyCanvasWindowVisual(t, ws);
                    }
                }
            }
        }

        // 2. Smooth close (solid swoop-shrink + drop — no FadeOut ghosting)
        var gi: usize = 0;
        while (gi < self.ghosts.items.len) {
            const g = self.ghosts.items[gi];
            if (g.start_ns == 0) g.start_ns = target_ns - anchor_step;
            const total_dur_ms = @max(1, @divTrunc(g.zoom_duration_ms * 75, 100));
            const elapsed_ns = @max(0, target_ns - g.start_ns);
            const total_dur_ns: i64 = @as(i64, total_dur_ms) * 1_000_000;
            if (g.zoom_duration_ms <= 0 or elapsed_ns >= total_dur_ns or g.origin_w <= 0 or g.origin_h <= 0) {
                g.deinit();
                _ = self.ghosts.swapRemove(gi);
                continue;
            }
            const zt: f32 = @floatCast(@min(1.0, @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(total_dur_ns))));
            const p = easeClose(zt);
            const scale: f64 = 1.0 - @as(f64, p);
            if (scale <= 0.02) {
                g.deinit();
                _ = self.ghosts.swapRemove(gi);
                continue;
            }

            const cx = @as(f64, @floatFromInt(g.origin_x)) + @as(f64, @floatFromInt(g.origin_w)) * 0.5;
            const orig_cy = @as(f64, @floatFromInt(g.origin_y)) + @as(f64, @floatFromInt(g.origin_h)) * 0.5;
            const drop_y: f64 = 44.0 * @as(f64, p);

            for (g.bufs.items) |gb| {
                const nx: c_int = @intFromFloat(@round(cx + (@as(f64, @floatFromInt(gb.orig_x)) - cx) * scale));
                const ny: c_int = @intFromFloat(@round(orig_cy + drop_y + (@as(f64, @floatFromInt(gb.orig_y)) - orig_cy) * scale));
                const nw: c_int = @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(gb.orig_w)) * scale))));
                const nh: c_int = @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(gb.orig_h)) * scale))));
                c.wlr_scene_node_set_position(&gb.node.node, nx, ny);
                c.wlr_scene_buffer_set_dest_size(gb.node, nw, nh);
            }

            if (g.border_rect) |r| {
                const sw: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(g.origin_w)) * scale))));
                const sh: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(g.origin_h)) * scale))));
                const sx: i32 = @intFromFloat(@round(cx - @as(f64, @floatFromInt(sw)) * 0.5));
                const sy: i32 = @intFromFloat(@round(orig_cy + drop_y - @as(f64, @floatFromInt(sh)) * 0.5));
                const scaled_r: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(g.corner_radius)) * scale));
                configureHollowBorder(r, sx, sy, sw, sh, g.border_bw, scaled_r);
            }
            any_active = true;
            gi += 1;
        }

        // 2b. Rofi Alpha-In & Alpha-Out
        for (self.layer_surfaces.items) |ls| {
            if (ls.fade_in_active) {
                if (ls.fade_start_ns == 0) ls.fade_start_ns = target_ns - anchor_step;
                const dur: f64 = @floatFromInt(@max(1, self.config.fade_duration_ms));
                const elapsed_ms: f64 = @as(f64, @floatFromInt(@max(0, target_ns - ls.fade_start_ns))) / 1_000_000.0;
                const raw_t: f32 = @floatCast(elapsed_ms / dur);
                if (raw_t >= 1.0 or self.config.fade_duration_ms <= 0) {
                    ls.opacity = 1.0;
                    ls.fade_in_active = false;
                } else {
                    ls.opacity = easeOutCubic(raw_t);
                    any_active = true;
                }
                var op = ls.opacity;
                c.wlr_scene_node_for_each_buffer(&ls.scene_layer.tree.*.node, setBufferOpacityCb, &op);
            }
        }

        var lfi: usize = 0;
        while (lfi < self.layer_fades.items.len) {
            const lf = self.layer_fades.items[lfi];
            if (lf.start_ns == 0) lf.start_ns = target_ns - anchor_step;
            const dur: f64 = @floatFromInt(@max(1, lf.duration_ms));
            const elapsed_ms: f64 = @as(f64, @floatFromInt(@max(0, target_ns - lf.start_ns))) / 1_000_000.0;
            const raw_t: f32 = @floatCast(elapsed_ms / dur);
            if (raw_t >= 1.0 or lf.duration_ms <= 0) {
                lf.deinit();
                _ = self.layer_fades.swapRemove(lfi);
                continue;
            }
            const op = lf.start_opacity * (1.0 - easeOutCubic(raw_t));
            for (lf.bufs.items) |b| {
                c.wlr_scene_buffer_set_opacity(b, op);
            }
            any_active = true;
            lfi += 1;
        }

        // 3. Lockscreen fade + wrong-password error border timer
        if (self.lock.anim_active) {
            const dur: f64 = @floatFromInt(@max(1, self.config.fade_duration_ms));
            const elapsed_ms: f64 = @as(f64, @floatFromInt(@max(0, target_ns - self.lock.anim_start_ns))) / 1_000_000.0;
            const raw_t: f32 = @floatCast(elapsed_ms / dur);
            if (raw_t >= 1.0) {
                self.lock.opacity = self.lock.anim_to;
                self.lock.anim_active = false;
                if (!self.lock.locked and self.lock.opacity <= 0.001) {
                    c.wlr_scene_node_set_enabled(&self.layer_lock.node, false);
                }
            } else {
                const eased = easeOutCubic(raw_t);
                self.lock.opacity = self.lock.anim_from + (self.lock.anim_to - self.lock.anim_from) * eased;
                any_active = true;
            }
            self.lock.applyColors(target_ns);
        } else if (self.lock.locked and self.lock.error_until_ns > 0) {
            if (target_ns >= self.lock.error_until_ns) {
                self.lock.error_until_ns = 0;
                self.lock.applyColors(target_ns);
            } else {
                any_active = true;
            }
        }

        return any_active;
    }

    fn reloadConfig(self: *Server) void {
        const old_default_mode = self.config.window_mode;
        self.config = loadConfig();
        self.layout_mode = self.config.layout;
        if (self.config.window_mode != old_default_mode) {
            for (0..num_workspaces) |i| {
                if (i != self.active_ws and self.lastToplevelOnWorkspace(i) == null) {
                    self.ws_mode[i] = self.config.window_mode;
                }
            }
            self.setWorkspaceMode(self.active_ws, self.config.window_mode);
        }
        self.applyWallpaper();
        self.applyCanvasShader();
        for (self.keyboards.items) |kb| {
            applyKeyboardKeymap(&self.config, kb.wlr_keyboard);
            c.wlr_seat_set_keyboard(self.seat, kb.wlr_keyboard);
            c.wlr_seat_keyboard_notify_modifiers(self.seat, &kb.wlr_keyboard.modifiers);
        }
        for (self.outputs.items) |out| {
            out.vrr_failed = false;
            applyOutputConfig(self, out);
            applyOutputAccelSettings(self, out);
            updateOutputVrr(self, out);
        }
        for (self.toplevels.items) |t| {
            t.updateBorderColor(self.focused == t);
            t.applyCornerRadius();
        }
        self.arrangeTiling();
        self.scheduleAllOutputs();
    }

    fn focusToplevel(self: *Server, toplevel: ?*Toplevel) void {
        if (self.lock.locked) return;
        if (self.focused_layer) |fl| {
            if (fl.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE) {
                return;
            }
            self.focused_layer = null;
        }
        if (self.focused == toplevel) return;

        if (self.focused) |prev| {
            prev.setActivated(false);
            if (prev.foreign_handle) |fh| {
                c.wlr_foreign_toplevel_handle_v1_set_activated(fh, false);
            }
            prev.updateBorderColor(false);
        }

        self.focused = toplevel;

        if (toplevel) |t| {
            t.setActivated(true);
            if (t.foreign_handle) |fh| {
                c.wlr_foreign_toplevel_handle_v1_set_activated(fh, true);
            }
            t.updateBorderColor(true);
            c.wlr_scene_node_raise_to_top(&t.container.node);

            if (t.wlrSurface()) |surf| {
                if (c.wlr_seat_get_keyboard(self.seat)) |kb| {
                    c.wlr_seat_keyboard_notify_enter(
                        self.seat,
                        surf,
                        &kb.*.keycodes,
                        kb.*.num_keycodes,
                        &kb.*.modifiers,
                    );
                }
            }
        } else {
            c.wlr_seat_keyboard_notify_clear_focus(self.seat);
        }
        self.updatePointerConstraint();
    }

    fn setActiveConstraint(self: *Server, constraint: ?*c.wlr_pointer_constraint_v1) void {
        if (self.active_constraint == constraint) return;
        if (self.active_constraint) |old| {
            if (old.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED and old.current.cursor_hint.enabled) {
                for (self.toplevels.items) |t| {
                    if (t.mapped and t.wlrSurface() == old.surface) {
                        const geo = t.surfaceGeometry();
                        const lx = @as(f64, @floatFromInt(t.vis_x + t.cur_bw - geo.x)) + old.current.cursor_hint.x;
                        const ly = @as(f64, @floatFromInt(t.vis_y + t.cur_bw - geo.y)) + old.current.cursor_hint.y;
                        c.wlr_cursor_warp_closest(self.cursor, null, lx, ly);
                        break;
                    }
                }
            }
            self.active_constraint = null;
            c.wlr_pointer_constraint_v1_send_deactivated(old);
        }
        if (constraint) |new_c| {
            self.active_constraint = new_c;
            c.wlr_pointer_constraint_v1_send_activated(new_c);
        }
    }

    fn updatePointerConstraint(self: *Server) void {
        if (self.lock.locked or self.grab.mode != .none) {
            self.setActiveConstraint(null);
            return;
        }
        const ptr_surf = self.seat.pointer_state.focused_surface orelse {
            self.setActiveConstraint(null);
            return;
        };
        const c_for_surf = c.wlr_pointer_constraints_v1_constraint_for_surface(
            self.pointer_constraints,
            ptr_surf,
            self.seat,
        );
        self.setActiveConstraint(c_for_surf);
    }

    fn syncXWaylandWorkareas(self: *Server) void {
        const xw = self.xwayland orelse return;
        if (xw.xwm == null) return;
        var area = self.usable_area;
        if (area.width <= 0 or area.height <= 0) {
            c.wlr_output_layout_get_box(self.output_layout, null, &area);
        }
        if (area.width > 0 and area.height > 0) {
            c.wlr_xwayland_set_workareas(xw, &area, 1);
        }
    }

    fn warpCursorToToplevel(self: *Server, t: *Toplevel) void {
        if (t.cur_w <= 0 or t.cur_h <= 0) return;
        const tx = @as(f64, @floatFromInt(t.cur_x)) + @as(f64, @floatFromInt(t.cur_w)) * 0.5;
        const ty = @as(f64, @floatFromInt(t.cur_y)) + @as(f64, @floatFromInt(t.cur_h)) * 0.5;
        c.wlr_cursor_warp_closest(self.cursor, null, tx, ty);
        self.last_hover_toplevel = t;
        var surface: ?*c.wlr_surface = null;
        var sx: f64 = 0;
        var sy: f64 = 0;
        _ = self.toplevelAt(self.cursor.x, self.cursor.y, &surface, &sx, &sy);
        if (surface) |s| {
            c.wlr_seat_pointer_notify_enter(self.seat, s, sx, sy);
        }
    }

    fn focusDirection(self: *Server, dir: FocusDir) void {
        if (self.lock.locked) return;
        const cur = self.focused orelse {
            if (self.lastToplevelOnWorkspace(self.active_ws)) |fallback| {
                self.focusToplevel(fallback);
                self.warpCursorToToplevel(fallback);
            }
            return;
        };
        if (cur.fullscreen) return;

        const is_canvas = (self.ws_mode[self.active_ws] == .canvas);
        const cur_x = if (is_canvas and cur.has_canvas_geom) cur.canvas_x else cur.cur_x;
        const cur_y = if (is_canvas and cur.has_canvas_geom) cur.canvas_y else cur.cur_y;
        const cur_w = if (is_canvas and cur.has_canvas_geom) cur.canvas_w else cur.cur_w;
        const cur_h = if (is_canvas and cur.has_canvas_geom) cur.canvas_h else cur.cur_h;
        const cx = @as(f64, @floatFromInt(cur_x)) + @as(f64, @floatFromInt(cur_w)) * 0.5;
        const cy = @as(f64, @floatFromInt(cur_y)) + @as(f64, @floatFromInt(cur_h)) * 0.5;
        const cur_r = cur_x + cur_w;
        const cur_b = cur_y + cur_h;

        var best_overlap: ?*Toplevel = null;
        var best_overlap_score: f64 = std.math.inf(f64);
        var best_any: ?*Toplevel = null;
        var best_any_score: f64 = std.math.inf(f64);

        for (self.toplevels.items) |cand| {
            if (!cand.mapped or cand == cur or cand.workspace != self.active_ws) continue;

            const cand_x = if (is_canvas and cand.has_canvas_geom) cand.canvas_x else cand.cur_x;
            const cand_y = if (is_canvas and cand.has_canvas_geom) cand.canvas_y else cand.cur_y;
            const cand_w = if (is_canvas and cand.has_canvas_geom) cand.canvas_w else cand.cur_w;
            const cand_h = if (is_canvas and cand.has_canvas_geom) cand.canvas_h else cand.cur_h;
            const tx = @as(f64, @floatFromInt(cand_x)) + @as(f64, @floatFromInt(cand_w)) * 0.5;
            const ty = @as(f64, @floatFromInt(cand_y)) + @as(f64, @floatFromInt(cand_h)) * 0.5;
            const cand_r = cand_x + cand_w;
            const cand_b = cand_y + cand_h;

            var primary_dist: f64 = 0;
            var secondary_dist: f64 = 0;
            var overlaps: bool = false;

            switch (dir) {
                .left => {
                    if (tx >= cx - 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cur_x - cand_r)));
                    secondary_dist = @abs(ty - cy);
                    overlaps = (cand_y < cur_b) and (cand_b > cur_y);
                },
                .right => {
                    if (tx <= cx + 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cand_x - cur_r)));
                    secondary_dist = @abs(ty - cy);
                    overlaps = (cand_y < cur_b) and (cand_b > cur_y);
                },
                .up => {
                    if (ty >= cy - 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cur_y - cand_b)));
                    secondary_dist = @abs(tx - cx);
                    overlaps = (cand_x < cur_r) and (cand_r > cur_x);
                },
                .down => {
                    if (ty <= cy + 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cand_y - cur_b)));
                    secondary_dist = @abs(tx - cx);
                    overlaps = (cand_x < cur_r) and (cand_r > cur_x);
                },
            }

            const score = primary_dist * 4.0 + secondary_dist;
            if (overlaps and score < best_overlap_score) {
                best_overlap = cand;
                best_overlap_score = score;
            }
            if (score < best_any_score) {
                best_any = cand;
                best_any_score = score;
            }
        }

        if (best_overlap orelse best_any) |target| {
            self.focusToplevel(target);
            if (is_canvas) {
                self.panCanvasToCenter(self.active_ws, target);
            } else {
                self.warpCursorToToplevel(target);
            }
        }
    }

    fn cycleFocus(self: *Server, step: isize) void {
        var ws_list: [128]*Toplevel = undefined;
        var len: usize = 0;
        var cur_idx: usize = 0;
        for (self.toplevels.items) |t| {
            if (t.workspace != self.active_ws) continue;
            if (len >= ws_list.len) break;
            if (self.focused == t) cur_idx = len;
            ws_list[len] = t;
            len += 1;
        }
        if (len < 2) return;

        const next_idx: usize = @intCast(@mod(@as(isize, @intCast(cur_idx)) + step, @as(isize, @intCast(len))));
        const target = ws_list[next_idx];
        self.focusToplevel(target);
        if (self.ws_mode[self.active_ws] == .canvas) {
            self.panCanvasToCenter(self.active_ws, target);
        }
    }

    fn toplevelAt(self: *Server, lx: f64, ly: f64, surface_out: *?*c.wlr_surface, sx: *f64, sy: *f64) ?*Toplevel {
        const node = c.wlr_scene_node_at(&self.scene.tree.node, lx, ly, sx, sy) orelse return null;
        if (node.*.type != c.WLR_SCENE_NODE_BUFFER) return null;

        const scene_buf = c.wlr_scene_buffer_from_node(node);

        // Locate owning Toplevel first so zoomed Canvas proxy buffers map pixel-perfectly
        // through wlr_xdg_surface_surface_at (honoring GTK/CSD geometry + all subsurfaces)
        var owner: ?*Toplevel = null;
        var tree = node.*.parent;
        while (tree != null) : (tree = tree.*.node.parent) {
            if (tree.*.node.data) |ptr| {
                owner = @ptrCast(@alignCast(ptr));
                break;
            }
        }

        if (owner) |t| {
            if (t.using_zoom_proxy and scene_buf == t.zoom_proxy_node) {
                const clamped_bw = @max(0, t.cur_bw);
                const dst_w: f64 = @floatFromInt(@max(1, t.vis_w - 2 * clamped_bw));
                const dst_h: f64 = @floatFromInt(@max(1, t.vis_h - 2 * clamped_bw));
                const orig_bw = @max(0, self.config.border_width);
                const logical_w: f64 = @floatFromInt(@max(1, t.canvas_w - 2 * orig_bw));
                const logical_h: f64 = @floatFromInt(@max(1, t.canvas_h - 2 * orig_bw));
                const geo = t.surfaceGeometry();
                const wx = sx.* * (logical_w / dst_w) + @as(f64, @floatFromInt(geo.x));
                const wy = sy.* * (logical_h / dst_h) + @as(f64, @floatFromInt(geo.y));
                var sub_sx: f64 = 0;
                var sub_sy: f64 = 0;
                if (t.surfaceAt(wx, wy, &sub_sx, &sub_sy)) |s| {
                    surface_out.* = s;
                    sx.* = sub_sx;
                    sy.* = sub_sy;
                }
                return t;
            }
        }

        const scene_surface = c.wlr_scene_surface_try_from_buffer(scene_buf) orelse return null;
        surface_out.* = scene_surface.*.surface;
        return owner;
    }

    fn processCursorMotion(self: *Server, time_msec: u32) void {
        if (self.lock.locked) {
            c.wlr_cursor_set_xcursor(self.cursor, self.cursor_mgr, "default");
            return;
        }

        if (self.grab.mode != .none) {
            if (self.grab.mode == .pan_canvas) {
                const ws = self.active_ws;
                const z = @max(0.05, self.ws_cam_zoom[ws]);
                self.ws_cam_anim_active[ws] = false;
                self.ws_cam_x[ws] = self.grab.start_cam_x - (self.cursor.x - self.grab.start_cursor_x) / z;
                self.ws_cam_y[ws] = self.grab.start_cam_y - (self.cursor.y - self.grab.start_cursor_y) / z;
                self.ws_cam_target_x[ws] = self.ws_cam_x[ws];
                self.ws_cam_target_y[ws] = self.ws_cam_y[ws];
                self.ws_cam_target_zoom[ws] = self.ws_cam_zoom[ws];
                self.updateCanvasWindowPositions(ws);
                return;
            }
            if (self.grab.toplevel) |t| {
                const raw_dx = self.cursor.x - self.grab.start_cursor_x;
                const raw_dy = self.cursor.y - self.grab.start_cursor_y;
                const bw = self.config.border_width;
                if (self.ws_mode[t.workspace] == .canvas) {
                    const z = @max(0.05, self.ws_cam_zoom[t.workspace]);
                    const dx: i32 = @intFromFloat(@round(raw_dx / z));
                    const dy: i32 = @intFromFloat(@round(raw_dy / z));
                    if (self.grab.mode == .move) {
                        t.canvas_x = self.grab.start_x + dx;
                        t.canvas_y = self.grab.start_y + dy;
                        self.applyCanvasWindowVisual(t, t.workspace);
                        self.scheduleAllOutputs();
                    } else if (self.grab.mode == .resize) {
                        t.canvas_w = @max(180, self.grab.start_w + dx);
                        t.canvas_h = @max(120, self.grab.start_h + dy);
                        const cw = @max(1, t.canvas_w - 2 * bw);
                        const ch = @max(1, t.canvas_h - 2 * bw);
                        const cam_xi: i32 = @intFromFloat(@round(self.ws_cam_x[t.workspace]));
                        const cam_yi: i32 = @intFromFloat(@round(self.ws_cam_y[t.workspace]));
                        t.configureGeometry(t.canvas_x - cam_xi + bw, t.canvas_y - cam_yi + bw, cw, ch);
                        self.applyCanvasWindowVisual(t, t.workspace);
                        self.scheduleAllOutputs();
                    }
                } else {
                    const dx: i32 = @intFromFloat(raw_dx);
                    const dy: i32 = @intFromFloat(raw_dy);
                    if (self.grab.mode == .move) {
                        t.float_x = self.grab.start_x + dx;
                        t.float_y = self.grab.start_y + dy;
                        t.setGeometry(t.float_x, t.float_y, t.float_w, t.float_h, bw);
                    } else if (self.grab.mode == .resize) {
                        t.float_w = @max(180, self.grab.start_w + dx);
                        t.float_h = @max(120, self.grab.start_h + dy);
                        t.setGeometry(t.float_x, t.float_y, t.float_w, t.float_h, bw);
                    }
                }
            }
            return;
        }

        if (self.ws_mode[self.active_ws] == .canvas and
            self.canvas_shader_enabled and
            c.pwm_canvas_shader_uses_mouse(self.canvas_shader))
        {
            self.canvas_shader_dirty = true;
            self.scheduleAllOutputs();
        }

        var surface: ?*c.wlr_surface = null;
        var sx: f64 = 0;
        var sy: f64 = 0;
        const hovered = self.toplevelAt(self.cursor.x, self.cursor.y, &surface, &sx, &sy);

        if (surface) |s| {
            const surface_changed = (self.seat.pointer_state.focused_surface != s);
            if (surface_changed) {
                c.wlr_cursor_set_xcursor(self.cursor, self.cursor_mgr, "default");
            }
            if (hovered) |t| {
                if (t.workspace == self.active_ws and t != self.focused and !self.ws_anim_active and
                    (surface_changed or t != self.last_hover_toplevel))
                {
                    self.focusToplevel(t);
                }
                self.last_hover_toplevel = t;
            } else {
                self.last_hover_toplevel = null;
            }
            c.wlr_seat_pointer_notify_enter(self.seat, s, sx, sy);
            c.wlr_seat_pointer_notify_motion(self.seat, time_msec, sx, sy);
            self.updatePointerConstraint();
        } else {
            self.last_hover_toplevel = null;
            c.wlr_cursor_set_xcursor(self.cursor, self.cursor_mgr, "default");
            c.wlr_seat_pointer_clear_focus(self.seat);
            self.updatePointerConstraint();
        }
    }
};

const Output = struct {
    server: *Server,
    wlr_output: *c.wlr_output,
    first_frame_logged: bool = false,
    frame_clock: FrameClock = .{},
    repaint_timer: ?*c.wl_event_source = null,
    repaint_scheduled: bool = false,
    scanout_locked: bool = false,
    sw_cursor_locked: bool = false,
    vrr_failed: bool = false,
    vrr_active: bool = false,
    last_zero_copy: bool = false,
    implicit_ptrs: [32]?*c.wlr_surface = @splat(null),
    implicit_seqs: [32]u32 = @splat(0),
    implicit_count: usize = 0,
    fps_window_start_ns: i64 = 0,
    fps_window_frames: u32 = 0,
    fps_window_missed: u64 = 0,

    frame: c.wl_listener = undefined,
    present: c.wl_listener = undefined,
    request_state: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,

    fn lastImplicitSeq(self: *const Output, surf: *c.wlr_surface) ?u32 {
        for (0..self.implicit_count) |i| {
            if (self.implicit_ptrs[i] == surf) return self.implicit_seqs[i];
        }
        return null;
    }
};

const TearingController = struct {
    server: *Server,
    tearing_control: *c.wlr_tearing_control_v1,
    set_hint: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,

    fn deinit(self: *TearingController) void {
        c.wl_list_remove(&self.set_hint.link);
        c.wl_list_remove(&self.destroy.link);
        allocator.destroy(self);
    }
};

const PointerConstraint = struct {
    server: *Server,
    constraint: *c.wlr_pointer_constraint_v1,
    destroy: c.wl_listener = undefined,

    fn deinit(self: *PointerConstraint) void {
        if (self.server.active_constraint == self.constraint) {
            self.server.active_constraint = null;
        }
        c.wl_list_remove(&self.destroy.link);
        allocator.destroy(self);
    }
};

const XWaylandUnmanaged = struct {
    server: *Server,
    xsurface: *c.wlr_xwayland_surface,
    scene_tree: ?*c.wlr_scene_tree = null,
    associated: bool = false,
    mapped: bool = false,

    associate: c.wl_listener = undefined,
    dissociate: c.wl_listener = undefined,
    map: c.wl_listener = undefined,
    unmap: c.wl_listener = undefined,
    request_configure: c.wl_listener = undefined,
    set_geometry: c.wl_listener = undefined,
    set_override_redirect: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,

    fn detachSurface(self: *XWaylandUnmanaged) void {
        if (self.associated) {
            c.wl_list_remove(&self.map.link);
            c.wl_list_remove(&self.unmap.link);
            self.associated = false;
        }
        if (self.scene_tree) |st| {
            c.wlr_scene_node_destroy(&st.node);
            self.scene_tree = null;
        }
        self.mapped = false;
    }

    fn deinit(self: *XWaylandUnmanaged) void {
        self.detachSurface();
        c.wl_list_remove(&self.associate.link);
        c.wl_list_remove(&self.dissociate.link);
        c.wl_list_remove(&self.request_configure.link);
        c.wl_list_remove(&self.set_geometry.link);
        c.wl_list_remove(&self.set_override_redirect.link);
        c.wl_list_remove(&self.destroy.link);
        allocator.destroy(self);
    }
};

const ToplevelKind = union(enum) {
    xdg: *c.wlr_xdg_toplevel,
    xwayland: *c.wlr_xwayland_surface,
};

const Toplevel = struct {
    server: *Server,
    kind: ToplevelKind,
    container: *c.wlr_scene_tree,
    xdg_tree: *c.wlr_scene_tree,
    xwayland_surface_tree: ?*c.wlr_scene_tree = null,
    zoom_proxy_node: *c.wlr_scene_buffer,
    zoom_proxy: *c.pwm_window_proxy,
    popup_tree: *c.wlr_scene_tree,
    border_rect: *c.wlr_scene_rect,
    mapped: bool = false,
    was_scaled: bool = false,
    using_zoom_proxy: bool = false,
    xwayland_associated: bool = false,
    workspace: usize = 0,

    floating: bool = false,
    fullscreen: bool = false,
    tearing_hint: bool = false,
    has_geometry: bool = false,
    cur_x: i32 = 0,
    cur_y: i32 = 0,
    cur_w: i32 = 0,
    cur_h: i32 = 0,
    cur_bw: i32 = 0,
    vis_x: i32 = 0,
    vis_y: i32 = 0,
    vis_w: i32 = 0,
    vis_h: i32 = 0,
    start_x: i32 = 0,
    start_y: i32 = 0,
    start_w: i32 = 0,
    start_h: i32 = 0,
    float_x: i32 = 0,
    float_y: i32 = 0,
    float_w: i32 = 0,
    float_h: i32 = 0,
    canvas_x: i32 = 0,
    canvas_y: i32 = 0,
    canvas_w: i32 = 0,
    canvas_h: i32 = 0,
    has_canvas_geom: bool = false,

    opacity: f32 = 1.0,
    fade_in_active: bool = false,
    fade_start_ns: i64 = 0,
    geom_anim_active: bool = false,
    geom_anim_scale: bool = false,
    geom_anim_start_ns: i64 = 0,

    map: c.wl_listener = undefined,
    unmap: c.wl_listener = undefined,
    commit: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
    request_maximize: c.wl_listener = undefined,
    request_fullscreen: c.wl_listener = undefined,
    set_title: c.wl_listener = undefined,
    set_app_id: c.wl_listener = undefined,

    xwayland_associate: c.wl_listener = undefined,
    xwayland_dissociate: c.wl_listener = undefined,
    xwayland_request_configure: c.wl_listener = undefined,
    xwayland_request_activate: c.wl_listener = undefined,
    xwayland_set_override_redirect: c.wl_listener = undefined,

    foreign_handle: ?*c.wlr_foreign_toplevel_handle_v1 = null,
    foreign_activate: c.wl_listener = undefined,
    foreign_close: c.wl_listener = undefined,
    foreign_fullscreen: c.wl_listener = undefined,

    fn isXWayland(self: *const Toplevel) bool {
        return self.kind == .xwayland;
    }

    fn xdgBase(self: *const Toplevel) ?*c.wlr_xdg_surface {
        return switch (self.kind) {
            .xdg => |xt| xt.base,
            .xwayland => null,
        };
    }

    fn wlrSurface(self: *const Toplevel) ?*c.wlr_surface {
        return switch (self.kind) {
            .xdg => |xt| xt.base.*.surface,
            .xwayland => |xs| xs.surface,
        };
    }

    fn surfaceGeometry(self: *const Toplevel) c.wlr_box {
        return switch (self.kind) {
            .xdg => |xt| xt.base.*.geometry,
            .xwayland => |xs| .{
                .x = 0,
                .y = 0,
                .width = @intCast(xs.width),
                .height = @intCast(xs.height),
            },
        };
    }

    fn requestedFullscreen(self: *const Toplevel) bool {
        return switch (self.kind) {
            .xdg => |xt| xt.requested.fullscreen,
            .xwayland => |xs| xs.fullscreen,
        };
    }

    fn titlePtr(self: *const Toplevel) ?[*:0]const u8 {
        return switch (self.kind) {
            .xdg => |xt| if (xt.title != null) xt.title else null,
            .xwayland => |xs| if (xs.title != null) xs.title else null,
        };
    }

    fn appIdPtr(self: *const Toplevel) ?[*:0]const u8 {
        return switch (self.kind) {
            .xdg => |xt| if (xt.app_id != null) xt.app_id else null,
            .xwayland => |xs| if (xs.class != null) xs.class else null,
        };
    }

    fn setActivated(self: *Toplevel, active: bool) void {
        switch (self.kind) {
            .xdg => |xt| {
                if (xt.base.*.initialized) {
                    _ = c.wlr_xdg_toplevel_set_activated(xt, active);
                }
            },
            .xwayland => |xs| {
                c.wlr_xwayland_surface_activate(xs, active);
                if (active) {
                    c.wlr_xwayland_surface_restack(xs, null, c.XCB_STACK_MODE_ABOVE);
                }
            },
        }
    }

    fn setFullscreenState(self: *Toplevel, want_fs: bool) void {
        switch (self.kind) {
            .xdg => |xt| {
                if (xt.base.*.initialized) {
                    _ = c.wlr_xdg_toplevel_set_fullscreen(xt, want_fs);
                }
            },
            .xwayland => |xs| {
                c.wlr_xwayland_surface_set_fullscreen(xs, want_fs);
            },
        }
    }

    fn setTiledState(self: *Toplevel, edges: u32) void {
        switch (self.kind) {
            .xdg => |xt| {
                if (xt.base.*.initialized) {
                    _ = c.wlr_xdg_toplevel_set_tiled(xt, edges);
                }
            },
            .xwayland => {},
        }
    }

    fn configureGeometry(self: *Toplevel, x: i32, y: i32, cw: i32, ch: i32) void {
        switch (self.kind) {
            .xdg => |xt| {
                if (xt.base.*.initialized) {
                    _ = c.wlr_xdg_toplevel_set_size(xt, cw, ch);
                }
            },
            .xwayland => |xs| {
                const cx: i16 = @intCast(std.math.clamp(x, std.math.minInt(i16), std.math.maxInt(i16)));
                const cy: i16 = @intCast(std.math.clamp(y, std.math.minInt(i16), std.math.maxInt(i16)));
                const w: u16 = @intCast(std.math.clamp(cw, 1, std.math.maxInt(u16)));
                const h: u16 = @intCast(std.math.clamp(ch, 1, std.math.maxInt(u16)));
                c.wlr_xwayland_surface_configure(xs, cx, cy, w, h);
            },
        }
    }

    fn sendClose(self: *Toplevel) void {
        switch (self.kind) {
            .xdg => |xt| c.wlr_xdg_toplevel_send_close(xt),
            .xwayland => |xs| c.wlr_xwayland_surface_close(xs),
        }
    }

    fn surfaceAt(self: *const Toplevel, wx: f64, wy: f64, sub_x: *f64, sub_y: *f64) ?*c.wlr_surface {
        return switch (self.kind) {
            .xdg => |xt| c.wlr_xdg_surface_surface_at(xt.base, wx, wy, sub_x, sub_y),
            .xwayland => |xs| if (xs.surface) |s| c.wlr_surface_surface_at(s, wx, wy, sub_x, sub_y) else null,
        };
    }

    fn forEachSurface(self: *const Toplevel, cb: c.wlr_surface_iterator_func_t, data: ?*anyopaque) void {
        switch (self.kind) {
            .xdg => |xt| c.wlr_xdg_surface_for_each_surface(xt.base, cb, data),
            .xwayland => |xs| {
                if (xs.surface) |s| {
                    c.wlr_surface_for_each_surface(s, cb, data);
                }
            },
        }
    }

    fn attachForeignToplevel(self: *Toplevel) void {
        if (self.foreign_handle != null) return;
        const h = c.wlr_foreign_toplevel_handle_v1_create(self.server.foreign_toplevel_mgr) orelse return;
        self.foreign_handle = h;
        if (self.titlePtr()) |title| {
            c.wlr_foreign_toplevel_handle_v1_set_title(h, title);
        }
        if (self.appIdPtr()) |app_id| {
            c.wlr_foreign_toplevel_handle_v1_set_app_id(h, app_id);
        }
        c.wlr_foreign_toplevel_handle_v1_set_fullscreen(h, self.fullscreen);
        c.wlr_foreign_toplevel_handle_v1_set_activated(h, self.server.focused == self);
        for (self.server.outputs.items) |out| {
            c.wlr_foreign_toplevel_handle_v1_output_enter(h, out.wlr_output);
        }

        self.foreign_activate.notify = handleForeignActivate;
        c.wl_signal_add(&h.*.events.request_activate, &self.foreign_activate);

        self.foreign_close.notify = handleForeignClose;
        c.wl_signal_add(&h.*.events.request_close, &self.foreign_close);

        self.foreign_fullscreen.notify = handleForeignFullscreen;
        c.wl_signal_add(&h.*.events.request_fullscreen, &self.foreign_fullscreen);
    }

    fn detachForeignToplevel(self: *Toplevel) void {
        const h = self.foreign_handle orelse return;
        c.wl_list_remove(&self.foreign_activate.link);
        c.wl_list_remove(&self.foreign_close.link);
        c.wl_list_remove(&self.foreign_fullscreen.link);
        c.wlr_foreign_toplevel_handle_v1_destroy(h);
        self.foreign_handle = null;
    }

    fn canvasZoomScale(self: *const Toplevel) f64 {
        if (self.fullscreen) return 1.0;
        if (self.server.ws_mode[self.workspace] != .canvas) return 1.0;
        return self.server.ws_cam_zoom[self.workspace];
    }

    fn isCanvasZoomed(self: *const Toplevel) bool {
        return @abs(self.canvasZoomScale() - 1.0) > 0.001;
    }

    fn applyClip(self: *Toplevel) void {
        if (self.geom_anim_active and self.geom_anim_scale) return;
        const orig_bw = @max(0, if (self.fullscreen) 0 else self.server.config.border_width);
        const cw = if (self.isCanvasZoomed() and self.canvas_w > 0)
            @max(1, self.canvas_w - 2 * orig_bw)
        else
            @max(1, self.vis_w - 2 * @max(0, self.cur_bw));
        const ch = if (self.isCanvasZoomed() and self.canvas_h > 0)
            @max(1, self.canvas_h - 2 * orig_bw)
        else
            @max(1, self.vis_h - 2 * @max(0, self.cur_bw));
        const geo = self.surfaceGeometry();
        var clip = c.wlr_box{
            .x = geo.x,
            .y = geo.y,
            .width = cw,
            .height = ch,
        };
        c.wlr_scene_subsurface_tree_set_clip(&self.xdg_tree.node, &clip);
    }

    fn renderZoomProxy(self: *Toplevel) void {
        if (!self.using_zoom_proxy or !self.mapped) return;
        const clamped_bw = @max(0, self.cur_bw);
        const dst_w = @max(1, self.vis_w - 2 * clamped_bw);
        const dst_h = @max(1, self.vis_h - 2 * clamped_bw);
        const orig_bw = @max(0, self.server.config.border_width);
        const logical_w = @max(1, self.canvas_w - 2 * orig_bw);
        const logical_h = @max(1, self.canvas_h - 2 * orig_bw);
        const cz = self.canvasZoomScale();

        _ = c.pwm_window_proxy_render(
            self.server.canvas_shader,
            self.zoom_proxy,
            self.server.renderer,
            self.server.wlr_allocator,
            self.xdg_tree,
            self.zoom_proxy_node,
            logical_w,
            logical_h,
            dst_w,
            dst_h,
            @floatCast(cz),
            self.opacity,
        );
    }

    fn applyCornerRadius(self: *Toplevel) void {
        const clamped_bw = @max(0, self.cur_bw);
        const slot_w = @max(1, self.vis_w - 2 * clamped_bw);
        const slot_h = @max(1, self.vis_h - 2 * clamped_bw);
        const cz = self.canvasZoomScale();
        const raw_r: i32 = if (self.fullscreen)
            0
        else if (@abs(cz - 1.0) > 0.001)
            @intFromFloat(@round(@as(f64, @floatFromInt(self.server.config.corner_radius)) * cz))
        else
            self.server.config.corner_radius;

        if (self.using_zoom_proxy) {
            const max_r = @divTrunc(@min(slot_w, slot_h), 2);
            const r = std.math.clamp(raw_r, 0, max_r);
            setSceneBufCornerRadiiIfChanged(self.zoom_proxy_node, cornerRadiiAll(r));
            return;
        }

        var win_x: c_int = 0;
        var win_y: c_int = 0;
        if (!c.wlr_scene_node_coords(&self.xdg_tree.node, &win_x, &win_y)) {
            return;
        }
        const geo = self.surfaceGeometry();
        const is_scaling = (self.geom_anim_active and self.geom_anim_scale);
        const eff_w = if (!is_scaling and geo.width > 0) @min(slot_w, geo.width) else slot_w;
        const eff_h = if (!is_scaling and geo.height > 0) @min(slot_h, geo.height) else slot_h;
        const max_r = @divTrunc(@min(eff_w, eff_h), 2);
        var ctx = CornerCtx{
            .win_x = win_x,
            .win_y = win_y,
            .win_w = eff_w,
            .win_h = eff_h,
            .radius = std.math.clamp(raw_r, 0, max_r),
        };
        c.wlr_scene_node_for_each_buffer(&self.xdg_tree.node, setBufferCornerRadiusCb, &ctx);
    }

    fn applyVisualGeometry(self: *Toplevel, vx: i32, vy: i32, vw: i32, vh: i32, bw: i32, scale_content: bool) void {
        const clamped_bw = @max(0, bw);
        const cw = @max(1, vw - 2 * clamped_bw);
        const ch = @max(1, vh - 2 * clamped_bw);
        const cz = self.canvasZoomScale();
        const canvas_zoomed = @abs(cz - 1.0) > 0.001;
        const radius: i32 = if (self.fullscreen)
            0
        else if (canvas_zoomed)
            @intFromFloat(@round(@as(f64, @floatFromInt(self.server.config.corner_radius)) * cz))
        else
            self.server.config.corner_radius;

        self.vis_x = vx;
        self.vis_y = vy;
        self.vis_w = vw;
        self.vis_h = vh;

        c.wlr_scene_node_set_position(&self.container.node, vx, vy);
        c.wlr_scene_node_set_position(&self.xdg_tree.node, clamped_bw, clamped_bw);
        c.wlr_scene_node_set_position(&self.zoom_proxy_node.node, clamped_bw, clamped_bw);
        c.wlr_scene_node_set_position(&self.popup_tree.node, clamped_bw, clamped_bw);
        configureHollowBorder(self.border_rect, 0, 0, cw + 2 * clamped_bw, ch + 2 * clamped_bw, clamped_bw, radius);

        if (canvas_zoomed) {
            // Keep xdg_tree completely unmutated at 1:1 with its GTK/CSD clip intact,
            // and render a crisp supersampled GPU proxy buffer instead!
            if (self.was_scaled) {
                var rctx = ScaleCtx{ .scale_x = 1.0, .scale_y = 1.0, .restore = true };
                c.wlr_scene_node_for_each_buffer(&self.xdg_tree.node, scaleSurfaceBufferCb, &rctx);
                self.was_scaled = false;
            }
            self.applyClip();
            if (!self.using_zoom_proxy) {
                c.wlr_scene_node_set_enabled(&self.xdg_tree.node, false);
                c.wlr_scene_node_set_enabled(&self.zoom_proxy_node.node, true);
                self.using_zoom_proxy = true;
            }
            self.renderZoomProxy();
            self.applyCornerRadius();
            return;
        }

        if (self.using_zoom_proxy) {
            c.pwm_window_proxy_release(self.zoom_proxy, self.zoom_proxy_node);
            c.wlr_scene_node_set_enabled(&self.xdg_tree.node, true);
            self.using_zoom_proxy = false;
        }

        if (scale_content) {
            c.wlr_scene_subsurface_tree_set_clip(&self.xdg_tree.node, null);
            const geom = self.surfaceGeometry();
            const base_w = if (geom.width > 0) geom.width else @max(1, self.cur_w - 2 * clamped_bw);
            const base_h = if (geom.height > 0) geom.height else @max(1, self.cur_h - 2 * clamped_bw);
            var ctx = ScaleCtx{
                .scale_x = @as(f64, @floatFromInt(cw)) / @as(f64, @floatFromInt(base_w)),
                .scale_y = @as(f64, @floatFromInt(ch)) / @as(f64, @floatFromInt(base_h)),
                .restore = false,
            };
            c.wlr_scene_node_for_each_buffer(&self.xdg_tree.node, scaleSurfaceBufferCb, &ctx);
            self.was_scaled = true;
        } else {
            if (self.was_scaled) {
                var ctx = ScaleCtx{ .scale_x = 1.0, .scale_y = 1.0, .restore = true };
                c.wlr_scene_node_for_each_buffer(&self.xdg_tree.node, scaleSurfaceBufferCb, &ctx);
                self.was_scaled = false;
            }
            self.applyClip();
        }
        self.applyCornerRadius();
    }

    fn setGeometry(self: *Toplevel, x: i32, y: i32, slot_w: i32, slot_h: i32, bw: i32) void {
        const clamped_bw = @max(0, bw);
        const cw = @max(1, slot_w - 2 * clamped_bw);
        const ch = @max(1, slot_h - 2 * clamped_bw);

        const changed = self.cur_x != x or self.cur_y != y or self.cur_w != slot_w or self.cur_h != slot_h or self.cur_bw != clamped_bw;

        self.cur_x = x;
        self.cur_y = y;
        self.cur_w = slot_w;
        self.cur_h = slot_h;
        self.cur_bw = clamped_bw;

        self.configureGeometry(x + clamped_bw, y + clamped_bw, cw, ch);

        const allow_anim = self.mapped and
            self.has_geometry and
            !self.server.ws_anim_active and
            self.server.config.zoom_animation and
            self.server.config.zoom_duration_ms > 0 and
            self.server.grab.toplevel != self;

        if (allow_anim and changed) {
            self.start_x = self.vis_x;
            self.start_y = self.vis_y;
            self.start_w = self.vis_w;
            self.start_h = self.vis_h;
            self.geom_anim_active = true;
            // MangoWC-style: tile move/resize uses crisp 1:1 clip animation (no blurry scaling)
            self.geom_anim_scale = false;
            self.geom_anim_start_ns = 0; // Anchor in phase-lock with next VBlank
            self.server.scheduleAllOutputs();
        } else if (!self.geom_anim_active or !self.server.config.zoom_animation) {
            self.geom_anim_active = false;
            self.geom_anim_scale = false;
            self.applyVisualGeometry(x, y, slot_w, slot_h, clamped_bw, false);
        }
        self.has_geometry = true;
    }

    fn updateBorderColor(self: *Toplevel, active: bool) void {
        const base = if (active)
            self.server.config.border_color_active
        else
            self.server.config.border_color_inactive;
        const col = scaleColor(base, self.opacity);
        c.wlr_scene_rect_set_color(self.border_rect, &col);
    }

    fn applyOpacity(self: *Toplevel) void {
        if (self.using_zoom_proxy) {
            self.renderZoomProxy();
        } else {
            var op = self.opacity;
            c.wlr_scene_node_for_each_buffer(&self.xdg_tree.node, setBufferOpacityCb, &op);
        }
        self.updateBorderColor(self.server.focused == self);
    }
};

const Popup = struct {
    server: *Server,
    xdg_popup: *c.wlr_xdg_popup,
    commit: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

const LayerSurface = struct {
    server: *Server,
    layer_surface: *c.wlr_layer_surface_v1,
    scene_layer: *c.wlr_scene_layer_surface_v1,
    mapped: bool = false,
    current_layer: c.enum_zwlr_layer_shell_v1_layer,
    is_rofi: bool = false,
    opacity: f32 = 1.0,
    fade_in_active: bool = false,
    fade_start_ns: i64 = 0,

    map: c.wl_listener = undefined,
    unmap: c.wl_listener = undefined,
    commit: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
    new_popup: c.wl_listener = undefined,
};

const Decoration = struct {
    deco: *c.wlr_xdg_toplevel_decoration_v1,
    request_mode: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

const Keyboard = struct {
    server: *Server,
    wlr_keyboard: *c.wlr_keyboard,
    suppressed_keys: [16]u32 = @splat(0),
    suppressed_count: usize = 0,
    modifiers: c.wl_listener = undefined,
    key: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,

    fn suppressKey(self: *Keyboard, keycode: u32) void {
        for (self.suppressed_keys[0..self.suppressed_count]) |k| {
            if (k == keycode) return;
        }
        if (self.suppressed_count < self.suppressed_keys.len) {
            self.suppressed_keys[self.suppressed_count] = keycode;
            self.suppressed_count += 1;
        }
    }

    fn consumeSuppressedRelease(self: *Keyboard, keycode: u32) bool {
        for (self.suppressed_keys[0..self.suppressed_count], 0..) |k, i| {
            if (k == keycode) {
                self.suppressed_count -= 1;
                self.suppressed_keys[i] = self.suppressed_keys[self.suppressed_count];
                return true;
            }
        }
        return false;
    }
};

fn restoreXdgVar(name: [*:0]const u8, host_env: [*:0]const u8, home_suffix: []const u8) void {
    if (c.getenv(host_env)) |val| {
        if (val[0] != 0) {
            _ = c.setenv(name, val, 1);
            return;
        }
    }

    if (c.getenv("HOME")) |home_ptr| {
        var buf: [4096]u8 = undefined;
        const home = std.mem.span(home_ptr);
        const full = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}", .{ home, home_suffix }) catch return;
        buf[full.len] = 0;
        _ = c.setenv(name, @ptrCast(&buf), 1);
    }
}

fn spawnUserCommand(argv_in: []const [*:0]const u8) void {
    // Double-fork so spawned apps are adopted by PID 1 (zero zombies) without setting SIGCHLD=SIG_IGN,
    // which would break waitpid() inside Xwayland/xkbcomp and PAM!
    const pid = c.fork();
    if (pid < 0) return;
    if (pid > 0) {
        _ = c.waitpid(pid, null, 0);
        return;
    }
    if (c.fork() != 0) c._exit(0);

    _ = c.setsid();

    // Restore host user's XDG environment so user apps keep their own profiles
    restoreXdgVar("XDG_CONFIG_HOME", "PORTABLEWM_HOST_XDG_CONFIG_HOME", ".config");
    restoreXdgVar("XDG_DATA_HOME", "PORTABLEWM_HOST_XDG_DATA_HOME", ".local/share");
    restoreXdgVar("XDG_STATE_HOME", "PORTABLEWM_HOST_XDG_STATE_HOME", ".local/state");
    restoreXdgVar("XDG_CACHE_HOME", "PORTABLEWM_HOST_XDG_CACHE_HOME", ".cache");

    if (c.getenv("PORTABLEWM_HOST_XDG_DATA_DIRS")) |dirs| {
        if (dirs[0] != 0) {
            _ = c.setenv("XDG_DATA_DIRS", dirs, 1);
        } else {
            _ = c.unsetenv("XDG_DATA_DIRS");
        }
    }

    var argv: [16]?[*:0]u8 = @splat(null);
    const n = @min(argv_in.len, argv.len - 1);
    for (0..n) |i| {
        argv[i] = @constCast(argv_in[i]);
    }
    _ = c.execvp(argv_in[0], @ptrCast(&argv));
    c._exit(127);
}

fn spawnUserApp(program: [*:0]const u8) void {
    spawnUserCommand(&.{program});
}

// --- Output handlers ---

fn pickOutputMode(wlr_output: *c.wlr_output, target_hz: i32) ?*c.wlr_output_mode {
    const pref = c.wlr_output_preferred_mode(wlr_output) orelse return null;
    var best: *c.wlr_output_mode = pref;
    const target_mhz: i64 = @as(i64, target_hz) * 1000;
    var best_diff: i64 = if (target_hz > 0) @intCast(@abs(@as(i64, pref.*.refresh) - target_mhz)) else 0;

    var cur = wlr_output.modes.next;
    while (cur != &wlr_output.modes) : (cur = cur.*.next) {
        const mode: *c.wlr_output_mode = @fieldParentPtr("link", @as(*c.wl_list, @ptrCast(cur)));
        if (mode.width != pref.*.width or mode.height != pref.*.height) continue;

        if (target_hz <= 0) {
            // "max" mode: pick highest refresh rate at native resolution
            if (mode.refresh > best.refresh) {
                best = mode;
            }
        } else {
            const diff: i64 = @intCast(@abs(@as(i64, mode.refresh) - target_mhz));
            if (diff < best_diff) {
                best = mode;
                best_diff = diff;
            }
        }
    }
    return best;
}

fn applyOutputAccelSettings(server: *Server, output: *Output) void {
    const want_scanout_lock = !server.config.direct_scanout;
    if (want_scanout_lock != output.scanout_locked) {
        c.wlr_output_lock_attach_render(output.wlr_output, want_scanout_lock);
        output.scanout_locked = want_scanout_lock;
    }

    const want_sw_cursor_lock = !server.config.hardware_cursors;
    if (want_sw_cursor_lock != output.sw_cursor_locked) {
        c.wlr_output_lock_software_cursors(output.wlr_output, want_sw_cursor_lock);
        output.sw_cursor_locked = want_sw_cursor_lock;
    }
}

fn updateOutputVrr(server: *Server, output: *Output) void {
    const want_vrr = switch (server.config.adaptive_sync) {
        .off => false,
        .on => true,
        .fullscreen => server.hasActiveFullscreen(),
    };

    if (want_vrr == output.vrr_active) return;
    if (want_vrr and output.vrr_failed) return;

    const name = if (output.wlr_output.name != null) std.mem.span(output.wlr_output.name) else "unknown";
    if (want_vrr and !output.wlr_output.adaptive_sync_supported) {
        output.vrr_failed = true;
        output.vrr_active = false;
        output.frame_clock.setVrr(false);
        return;
    }

    var st: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&st);
    defer c.wlr_output_state_finish(&st);
    c.wlr_output_state_set_adaptive_sync_enabled(&st, want_vrr);

    if (!c.wlr_output_test_state(output.wlr_output, &st)) {
        if (want_vrr) {
            output.vrr_failed = true;
            std.log.info("output {s}: adaptive sync rejected by driver/display", .{name});
        }
        output.vrr_active = false;
        output.frame_clock.setVrr(false);
        return;
    }

    if (c.wlr_output_commit_state(output.wlr_output, &st)) {
        output.vrr_active = (output.wlr_output.adaptive_sync_status == c.WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED);
        output.frame_clock.setVrr(output.vrr_active);
        std.log.info("output {s}: adaptive sync -> {} (mode={s})", .{
            name,
            output.vrr_active,
            @tagName(server.config.adaptive_sync),
        });
    } else if (want_vrr) {
        output.vrr_failed = true;
        output.vrr_active = false;
        output.frame_clock.setVrr(false);
    }
}

fn applyOutputConfig(server: *Server, output: *Output) void {
    const wlr_output = output.wlr_output;
    const name = if (wlr_output.name != null) std.mem.span(wlr_output.name) else "unknown";
    const chosen_mode = pickOutputMode(wlr_output, server.config.refresh_rate_hz);
    const want_vrr = switch (server.config.adaptive_sync) {
        .off => false,
        .on => true,
        .fullscreen => server.hasActiveFullscreen(),
    };

    // Skip redundant modeset on live config reload (Mod+R) when mode & VRR are unchanged
    const cur_vrr = (wlr_output.adaptive_sync_status == c.WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED);
    if (wlr_output.enabled and chosen_mode == wlr_output.current_mode and cur_vrr == want_vrr) {
        if (chosen_mode) |mode| {
            output.frame_clock.setRefreshMhz(mode.refresh);
        } else {
            output.frame_clock.setRefreshMhz(wlr_output.refresh);
        }
        output.vrr_active = cur_vrr;
        output.frame_clock.setVrr(cur_vrr);
        return;
    }

    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    c.wlr_output_state_set_enabled(&state, true);
    if (chosen_mode) |mode| {
        c.wlr_output_state_set_mode(&state, mode);
        c.wlr_output_state_set_adaptive_sync_enabled(&state, want_vrr);
    }

    if (c.wlr_output_commit_state(wlr_output, &state)) {
        if (chosen_mode) |mode| {
            output.frame_clock.setRefreshMhz(mode.refresh);
            output.vrr_active = (wlr_output.adaptive_sync_status == c.WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED);
            output.frame_clock.setVrr(output.vrr_active);
            const hz_int: u32 = @intCast(@max(0, @divTrunc(mode.refresh, 1000)));
            const hz_frac: u32 = @intCast(@max(0, @divTrunc(@mod(mode.refresh, 1000), 10)));
            std.log.info("output {s}: mode {d}x{d} @ {d}.{d:0>2} Hz (vrr={}, direct_scanout={}, hw_cursors={})", .{
                name,
                mode.width,
                mode.height,
                hz_int,
                hz_frac,
                output.vrr_active,
                server.config.direct_scanout,
                server.config.hardware_cursors,
            });
        } else {
            output.frame_clock.setRefreshMhz(wlr_output.refresh);
        }
        c.wlr_output_state_finish(&state);
        return;
    }
    c.wlr_output_state_finish(&state);

    // Safe fallback: disable VRR and retry with monitor's preferred mode
    std.log.warn("output {s}: requested mode/vrr failed, falling back to preferred mode", .{name});
    if (want_vrr) output.vrr_failed = true;
    output.vrr_active = false;
    output.frame_clock.setVrr(false);
    var fb: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&fb);
    c.wlr_output_state_set_enabled(&fb, true);
    if (c.wlr_output_preferred_mode(wlr_output)) |pref| {
        c.wlr_output_state_set_mode(&fb, pref);
        output.frame_clock.setRefreshMhz(pref.*.refresh);
    }
    c.wlr_output_state_set_adaptive_sync_enabled(&fb, false);
    if (!c.wlr_output_commit_state(wlr_output, &fb)) {
        std.log.err("output {s}: fallback wlr_output_commit_state failed", .{name});
    }
    c.wlr_output_state_finish(&fb);
}

fn handleRepaintTimer(data: ?*anyopaque) callconv(.c) c_int {
    const output: *Output = @ptrCast(@alignCast(data.?));
    output.repaint_scheduled = false;
    commitOutputFrame(output);
    return 0;
}

fn handleOutputPresent(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const output: *Output = @fieldParentPtr("present", @as(*c.wl_listener, @ptrCast(listener)));
    const event: *c.wlr_output_event_present = @ptrCast(@alignCast(data.?));

    if (!event.presented) return;

    const when_ns = timespecToNs(event.when);
    const refresh_ns: i64 = @intCast(event.refresh);
    const prev_missed = output.frame_clock.missed_vblanks;
    _ = output.frame_clock.presented(when_ns, refresh_ns, event.seq, event.flags);

    const zero_copy = (event.flags & c.WLR_OUTPUT_PRESENT_ZERO_COPY) != 0;
    if (zero_copy != output.last_zero_copy) {
        output.last_zero_copy = zero_copy;
        if (c.getenv("PORTABLEWM_DEBUG") != null) {
            const name = if (output.wlr_output.name != null) std.mem.span(output.wlr_output.name) else "unknown";
            std.log.info("output {s}: hardware direct scanout -> {}", .{ name, zero_copy });
        }
    }

    if (c.getenv("PORTABLEWM_DEBUG") != null) {
        if (output.fps_window_start_ns == 0) {
            output.fps_window_start_ns = when_ns;
        }
        output.fps_window_frames += 1;
        output.fps_window_missed += (output.frame_clock.missed_vblanks - prev_missed);
        const dt_ns = when_ns - output.fps_window_start_ns;
        if (dt_ns >= 2_000_000_000) {
            const fps_x10: u64 = @intCast(@divTrunc(@as(i64, output.fps_window_frames) * 10_000_000_000, dt_ns));
            const name = if (output.wlr_output.name != null) std.mem.span(output.wlr_output.name) else "unknown";
            std.log.info("output {s}: {d}.{d} fps, missed_vblanks={d}, hw_cursor={}, scanout_allowed={}", .{
                name,
                fps_x10 / 10,
                fps_x10 % 10,
                output.fps_window_missed,
                output.wlr_output.hardware_cursor != null,
                c.wlr_output_is_direct_scanout_allowed(output.wlr_output),
            });
            output.fps_window_start_ns = when_ns;
            output.fps_window_frames = 0;
            output.fps_window_missed = 0;
        }
    }
}

fn handleNewOutput(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_output", @as(*c.wl_listener, @ptrCast(listener)));
    const wlr_output: *c.wlr_output = @ptrCast(@alignCast(data.?));

    const name = if (wlr_output.name != null) std.mem.span(wlr_output.name) else "unknown";
    std.log.info("new_output: {s} ({d}x{d})", .{ name, wlr_output.width, wlr_output.height });

    if (c.wlr_output_is_wl(wlr_output)) {
        c.wlr_wl_output_set_title(wlr_output, "PortableWM");
        c.wlr_wl_output_set_app_id(wlr_output, "portablewm");
    }

    if (!c.wlr_output_init_render(wlr_output, server.wlr_allocator, server.renderer)) {
        std.log.err("wlr_output_init_render failed for {s}", .{name});
        return;
    }

    const output = allocator.create(Output) catch @panic("OOM");
    output.* = .{
        .server = server,
        .wlr_output = wlr_output,
    };
    const event_loop = c.wl_display_get_event_loop(server.wl_display);
    output.repaint_timer = c.wl_event_loop_add_timer(event_loop, handleRepaintTimer, output);
    server.outputs.append(allocator, output) catch @panic("OOM");

    output.frame.notify = handleOutputFrame;
    c.wl_signal_add(&wlr_output.events.frame, &output.frame);

    output.present.notify = handleOutputPresent;
    c.wl_signal_add(&wlr_output.events.present, &output.present);

    output.request_state.notify = handleOutputRequestState;
    c.wl_signal_add(&wlr_output.events.request_state, &output.request_state);

    output.destroy.notify = handleOutputDestroy;
    c.wl_signal_add(&wlr_output.events.destroy, &output.destroy);

    const layout_output = c.wlr_output_layout_add_auto(server.output_layout, wlr_output);
    const scene_output = c.wlr_scene_output_create(server.scene, wlr_output);
    c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);

    applyOutputConfig(server, output);
    applyOutputAccelSettings(server, output);

    _ = c.wlr_xcursor_manager_load(server.cursor_mgr, wlr_output.scale);
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");

    var box: c.wlr_box = undefined;
    c.wlr_output_layout_get_box(server.output_layout, wlr_output, &box);
    if (box.width > 0 and box.height > 0) {
        c.wlr_cursor_warp_closest(
            server.cursor,
            null,
            @as(f64, @floatFromInt(box.x)) + @as(f64, @floatFromInt(box.width)) * 0.5,
            @as(f64, @floatFromInt(box.y)) + @as(f64, @floatFromInt(box.height)) * 0.5,
        );
    }

    c.wlr_ext_workspace_group_handle_v1_output_enter(server.ext_workspace_group, wlr_output);
    for (server.toplevels.items) |t| {
        if (t.foreign_handle) |fh| {
            c.wlr_foreign_toplevel_handle_v1_output_enter(fh, wlr_output);
        }
    }
    server.arrangeTiling();
}

const ImplicitDmabufEntry = struct {
    scene_buf: *c.wlr_scene_buffer,
    surface: *c.wlr_surface,
    dmabuf_fd: c_int,
    seq: u32,
    box: c.wlr_box,
};

const ImplicitDmabufCtx = struct {
    entries: [32]ImplicitDmabufEntry = undefined,
    count: usize = 0,
    out_x: i32 = 0,
    out_y: i32 = 0,
};

fn collectImplicitDmabufCb(scene_buf: [*c]c.wlr_scene_buffer, sx: c_int, sy: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *ImplicitDmabufCtx = @ptrCast(@alignCast(user_data.?));
    if (ctx.count >= ctx.entries.len) return;
    const buf = scene_buf.*.buffer orelse return;

    // Only synchronize client surfaces that do NOT already use explicit sync (wp_linux_drm_syncobj_v1)
    const scene_surf = c.wlr_scene_surface_try_from_buffer(scene_buf) orelse return;
    const surface = scene_surf.*.surface orelse return;
    if (c.wlr_linux_drm_syncobj_v1_get_surface_state(surface)) |st| {
        if (st.*.acquire_timeline != null) return;
    }

    var dmabuf: c.wlr_dmabuf_attributes = undefined;
    if (!c.wlr_buffer_get_dmabuf(buf, &dmabuf)) return;
    if (dmabuf.n_planes <= 0 or dmabuf.fd[0] < 0) return;

    const fd = dmabuf.fd[0];
    for (ctx.entries[0..ctx.count]) |existing| {
        if (existing.surface == surface) return;
    }

    var w: c_int = scene_buf.*.dst_width;
    var h: c_int = scene_buf.*.dst_height;
    if (w <= 0 or h <= 0) {
        w = surface.*.current.width;
        h = surface.*.current.height;
    }
    if (w <= 0 or h <= 0) {
        w = buf.*.width;
        h = buf.*.height;
    }

    ctx.entries[ctx.count] = .{
        .scene_buf = scene_buf,
        .surface = surface,
        .dmabuf_fd = fd,
        .seq = surface.*.current.seq,
        .box = .{
            .x = sx - ctx.out_x,
            .y = sy - ctx.out_y,
            .width = w,
            .height = h,
        },
    };
    ctx.count += 1;
}

fn sendSurfaceFrameDoneCb(surface: [*c]c.wlr_surface, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const now_ptr: *const c.struct_timespec = @ptrCast(@alignCast(user_data.?));
    c.wlr_surface_send_frame_done(surface, now_ptr);
}

fn commitOutputFrame(output: *Output) void {
    const server = output.server;

    const target_ns = output.frame_clock.nextPresentationTimeNs(nowNs());
    const anim_running = server.stepAnimations(target_ns, output.frame_clock.refresh_ns);
    const shader_animating = server.updateCanvasShader(target_ns);

    // Refresh supersampled GPU proxies for zoomed canvas windows (hash fast-path skips idle ones)
    // and keep outer corner radii synced for desynchronized subsurfaces at 1:1.
    for (server.toplevels.items) |t| {
        if (t.mapped and !t.fullscreen and !t.geom_anim_active and
            (t.workspace == server.active_ws or (server.ws_anim_active and t.workspace == server.ws_anim_from_ws)))
        {
            if (t.using_zoom_proxy) {
                t.renderZoomProxy();
            }
            if (server.config.corner_radius > 0) {
                t.applyCornerRadius();
            }
        }
    }

    const scene_output = c.wlr_scene_get_scene_output(server.scene, output.wlr_output) orelse return;

    var committed = true;
    const needs_frame = !server.config.vfr or c.wlr_scene_output_needs_frame(scene_output);
    if (needs_frame) {
        // Bridge implicit-sync DMA-BUFs (e.g. Vulkan clients on NVIDIA that disable linux-drm-syncobj-v1)
        // WITHOUT blocking the CPU or redrawing static areas: only sync & damage surfaces whose seq changed,
        // and offload pending Vulkan write waits to the GPU via drm_syncobj timeline import.
        var sync_ctx = ImplicitDmabufCtx{
            .out_x = scene_output.*.x,
            .out_y = scene_output.*.y,
        };
        c.wlr_scene_output_for_each_buffer(scene_output, collectImplicitDmabufCb, &sync_ctx);

        var dirty_flags: [32]bool = @splat(false);
        var dirty_count: usize = 0;
        var gpu_waits: usize = 0;
        var cpu_waits: usize = 0;

        for (sync_ctx.entries[0..sync_ctx.count], 0..) |entry, i| {
            const prev_seq = output.lastImplicitSeq(entry.surface);
            const is_dirty = (prev_seq == null or prev_seq.? != entry.seq);
            dirty_flags[i] = is_dirty;
            if (!is_dirty) continue;
            dirty_count += 1;

            // Damage only this surface's clipped bounding box (in output buffer coords),
            // falling back to full damage if the output is rotated/transformed.
            if (output.wlr_output.transform != c.WL_OUTPUT_TRANSFORM_NORMAL) {
                c.wlr_damage_ring_add_whole(&scene_output.*.damage_ring);
            } else if (entry.box.width > 0 and entry.box.height > 0) {
                const scale: f64 = output.wlr_output.scale;
                const x1_raw: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(entry.box.x)) * scale));
                const y1_raw: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(entry.box.y)) * scale));
                const x2_raw: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(entry.box.x + entry.box.width)) * scale));
                const y2_raw: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(entry.box.y + entry.box.height)) * scale));
                const x1 = std.math.clamp(x1_raw, 0, output.wlr_output.width);
                const y1 = std.math.clamp(y1_raw, 0, output.wlr_output.height);
                const x2 = std.math.clamp(x2_raw, 0, output.wlr_output.width);
                const y2 = std.math.clamp(y2_raw, 0, output.wlr_output.height);
                if (x2 > x1 and y2 > y1) {
                    var scaled_box = c.wlr_box{
                        .x = x1,
                        .y = y1,
                        .width = x2 - x1,
                        .height = y2 - y1,
                    };
                    c.wlr_damage_ring_add_box(&scene_output.*.damage_ring, &scaled_box);
                }
            }

            // Export pending Vulkan write fence non-blockingly; import into an isolated per-fence
            // drm_syncobj timeline so scenefx waits on the GPU (eglWaitSyncKHR) with zero CPU stall
            // and zero cross-window timeline point collisions.
            const fence_fd = c.pwm_dmabuf_export_read_sync_file(entry.dmabuf_fd);
            if (fence_fd > 0) {
                defer _ = c.close(fence_fd);
                var attached_gpu = false;
                if (server.drm_fd >= 0 and server.renderer.*.features.timeline) {
                    if (entry.scene_buf.*.buffer) |cur_buf| {
                        if (c.wlr_drm_syncobj_timeline_create(server.drm_fd)) |tl| {
                            defer c.wlr_drm_syncobj_timeline_unref(tl);
                            if (c.wlr_drm_syncobj_timeline_import_sync_file(tl, 1, fence_fd)) {
                                var empty_damage: c.pixman_region32_t = undefined;
                                c.pixman_region32_init(&empty_damage);
                                defer c.pixman_region32_fini(&empty_damage);
                                const buf_opts = c.wlr_scene_buffer_set_buffer_options{
                                    .damage = &empty_damage,
                                    .wait_timeline = tl,
                                    .wait_point = 1,
                                };
                                c.wlr_scene_buffer_set_buffer_with_options(entry.scene_buf, cur_buf, &buf_opts);
                                attached_gpu = true;
                                gpu_waits += 1;
                            }
                        }
                    }
                }
                if (!attached_gpu) {
                    _ = c.pwm_dmabuf_wait_read(entry.dmabuf_fd, 8);
                    cpu_waits += 1;
                }
            }
        }

        // Snapshot current implicit-sync surface sequence numbers for next frame
        output.implicit_count = sync_ctx.count;
        for (sync_ctx.entries[0..sync_ctx.count], 0..) |entry, i| {
            output.implicit_ptrs[i] = entry.surface;
            output.implicit_seqs[i] = entry.seq;
        }

        var out_state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&out_state);
        defer c.wlr_output_state_finish(&out_state);

        if (c.wlr_scene_output_build_state(scene_output, &out_state, null)) {
            const want_tearing = server.allowTearingForOutput(output);
            out_state.tearing_page_flip = want_tearing;
            if (out_state.tearing_page_flip) {
                if (!c.wlr_output_test_state(output.wlr_output, &out_state)) {
                    out_state.tearing_page_flip = false;
                }
            }

            committed = c.wlr_output_commit_state(output.wlr_output, &out_state);
            if (!committed and out_state.tearing_page_flip) {
                // Safe fallback if driver rejects async page flip on commit
                out_state.tearing_page_flip = false;
                committed = c.wlr_output_commit_state(output.wlr_output, &out_state);
            }

            if (committed and dirty_count > 0) {
                const rel_tl: ?*c.wlr_drm_syncobj_timeline = out_state.wait_timeline orelse out_state.signal_timeline;
                const rel_pt: u64 = if (out_state.wait_timeline != null) out_state.wait_point else out_state.signal_point;
                var imported: usize = 0;
                if (rel_tl) |tl| {
                    const sync_fd = c.wlr_drm_syncobj_timeline_export_sync_file(tl, rel_pt);
                    if (sync_fd >= 0) {
                        defer _ = c.close(sync_fd);
                        for (sync_ctx.entries[0..sync_ctx.count], 0..) |entry, i| {
                            if (dirty_flags[i] and c.pwm_dmabuf_import_read_sync(entry.dmabuf_fd, sync_fd)) {
                                imported += 1;
                            }
                        }
                    }
                }
                if (c.getenv("PORTABLEWM_DEBUG") != null) {
                    std.log.info("Implicit DMA-BUF sync: bufs={d}, dirty={d}, gpu_waits={d}, cpu_waits={d}, imported={d}", .{
                        sync_ctx.count,
                        dirty_count,
                        gpu_waits,
                        cpu_waits,
                        imported,
                    });
                }
            }
        } else {
            committed = false;
        }
    }

    if (!output.first_frame_logged) {
        output.first_frame_logged = true;
        std.log.info("first frame commit: ok={} ({d}x{d}, hw_cursor={}, scanout_allowed={})", .{
            committed,
            output.wlr_output.width,
            output.wlr_output.height,
            output.wlr_output.hardware_cursor != null,
            c.wlr_output_is_direct_scanout_allowed(output.wlr_output),
        });
    } else if (!committed) {
        std.log.err("wlr_scene_output_commit failed", .{});
    }

    var now: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &now);
    c.wlr_scene_output_send_frame_done(scene_output, &now);
    // Keep live video / terminal / GTK animations running in zoomed Canvas windows whose xdg_tree is proxied
    for (server.toplevels.items) |t| {
        if (t.mapped and t.using_zoom_proxy and t.workspace == server.active_ws) {
            t.forEachSurface(sendSurfaceFrameDoneCb, &now);
        }
    }

    if (anim_running or shader_animating or !server.config.vfr) {
        c.wlr_output_schedule_frame(output.wlr_output);
    }
}

fn handleOutputFrame(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const output: *Output = @fieldParentPtr("frame", @as(*c.wl_listener, @ptrCast(listener)));
    const server = output.server;

    if (output.repaint_scheduled) {
        if (output.repaint_timer) |timer| {
            _ = c.wl_event_source_timer_update(timer, 0);
        }
        output.repaint_scheduled = false;
    }

    // Optional manual frame pacing (only when user explicitly sets max_render_time = 1..16 ms)
    const mrt = server.config.max_render_time_ms;
    if (mrt > 0 and
        output.repaint_timer != null and
        output.frame_clock.has_hw_clock and
        output.frame_clock.refresh_ns > 0 and
        !server.hasActiveAnimations() and
        !server.allowTearingForOutput(output) and
        !output.last_zero_copy)
    {
        const now_ns = nowNs();
        const next_present_ns = output.frame_clock.nextPresentationTimeNs(now_ns);
        const budget_ns: i64 = @as(i64, mrt) * 1_000_000;
        const delay_ns = next_present_ns - budget_ns - now_ns;
        const delay_ms = @divTrunc(delay_ns, 1_000_000);
        if (delay_ms >= 2 and delay_ns < output.frame_clock.refresh_ns) {
            if (c.wl_event_source_timer_update(output.repaint_timer.?, @intCast(delay_ms)) == 0) {
                output.repaint_scheduled = true;
                return;
            }
        }
    }

    commitOutputFrame(output);
}

fn handleOutputRequestState(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const output: *Output = @fieldParentPtr("request_state", @as(*c.wl_listener, @ptrCast(listener)));
    const event: *c.wlr_output_event_request_state = @ptrCast(@alignCast(data.?));
    if (!c.wlr_output_commit_state(output.wlr_output, event.state)) {
        std.log.err("request_state wlr_output_commit_state failed", .{});
    }
    _ = c.wlr_xcursor_manager_load(output.server.cursor_mgr, output.wlr_output.scale);
    if (output.server.seat.pointer_state.focused_surface == null) {
        c.wlr_cursor_set_xcursor(output.server.cursor, output.server.cursor_mgr, "default");
    }
    output.server.arrangeTiling();
}

fn handleOutputDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const output: *Output = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    const server = output.server;
    output.implicit_count = 0;
    if (output.repaint_timer) |timer| {
        _ = c.wl_event_source_remove(timer);
        output.repaint_timer = null;
    }
    if (output.scanout_locked) {
        c.wlr_output_lock_attach_render(output.wlr_output, false);
        output.scanout_locked = false;
    }
    if (output.sw_cursor_locked) {
        c.wlr_output_lock_software_cursors(output.wlr_output, false);
        output.sw_cursor_locked = false;
    }
    // Safely detach layer surfaces bound to this monitor (prevents crashes on DPMS sleep / hotplug)
    if (!server.shutting_down) {
        var li: usize = server.layer_surfaces.items.len;
        while (li > 0) {
            li -= 1;
            const ls = server.layer_surfaces.items[li];
            if (ls.layer_surface.output == output.wlr_output) {
                if (server.focused_layer == ls.layer_surface) {
                    server.focused_layer = null;
                }
                c.wlr_layer_surface_v1_destroy(ls.layer_surface);
            }
        }
    }
    c.wlr_ext_workspace_group_handle_v1_output_leave(server.ext_workspace_group, output.wlr_output);
    for (server.toplevels.items) |t| {
        if (t.foreign_handle) |fh| {
            c.wlr_foreign_toplevel_handle_v1_output_leave(fh, output.wlr_output);
        }
    }
    for (server.outputs.items, 0..) |item, i| {
        if (item == output) {
            _ = server.outputs.swapRemove(i);
            break;
        }
    }
    c.wl_list_remove(&output.frame.link);
    c.wl_list_remove(&output.present.link);
    c.wl_list_remove(&output.request_state.link);
    c.wl_list_remove(&output.destroy.link);
    allocator.destroy(output);
}

// --- Tearing control & GPU reset handlers ---

fn handleRendererLost(_: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    std.log.err("GPU renderer lost (possible driver/GPU reset)", .{});
}

fn applySurfaceTearingHint(server: *Server, surface: *c.wlr_surface, hint: c.enum_wp_tearing_control_v1_presentation_hint) void {
    const is_async = (hint == c.WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC);
    for (server.toplevels.items) |t| {
        if (t.wlrSurface() == surface) {
            t.tearing_hint = is_async;
            return;
        }
    }
}

fn handleTearingSetHint(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ctrl: *TearingController = @fieldParentPtr("set_hint", @as(*c.wl_listener, @ptrCast(listener)));
    applySurfaceTearingHint(ctrl.server, ctrl.tearing_control.surface, ctrl.tearing_control.current);
}

fn handleTearingDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ctrl: *TearingController = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    const server = ctrl.server;
    applySurfaceTearingHint(server, ctrl.tearing_control.surface, c.WP_TEARING_CONTROL_V1_PRESENTATION_HINT_VSYNC);
    for (server.tearing_controllers.items, 0..) |item, i| {
        if (item == ctrl) {
            _ = server.tearing_controllers.swapRemove(i);
            break;
        }
    }
    ctrl.deinit();
}

fn handleTearingNewObject(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("tearing_new_object", @as(*c.wl_listener, @ptrCast(listener)));
    const tc: *c.wlr_tearing_control_v1 = @ptrCast(@alignCast(data.?));

    const ctrl = allocator.create(TearingController) catch return;
    ctrl.* = .{
        .server = server,
        .tearing_control = tc,
    };
    ctrl.set_hint.notify = handleTearingSetHint;
    c.wl_signal_add(&tc.events.set_hint, &ctrl.set_hint);
    ctrl.destroy.notify = handleTearingDestroy;
    c.wl_signal_add(&tc.events.destroy, &ctrl.destroy);

    server.tearing_controllers.append(allocator, ctrl) catch {
        ctrl.deinit();
        return;
    };

    const hint = c.wlr_tearing_control_manager_v1_surface_hint_from_surface(server.tearing_mgr, tc.surface);
    applySurfaceTearingHint(server, tc.surface, hint);
}

// --- Pointer constraints (FPS mouse lock / confine for TF2 & games) ---

fn handlePointerConstraintDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const pc: *PointerConstraint = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    const server = pc.server;
    for (server.pointer_constraint_items.items, 0..) |item, i| {
        if (item == pc) {
            _ = server.pointer_constraint_items.swapRemove(i);
            break;
        }
    }
    pc.deinit();
}

fn handleNewPointerConstraint(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_pointer_constraint", @as(*c.wl_listener, @ptrCast(listener)));
    const constraint: *c.wlr_pointer_constraint_v1 = @ptrCast(@alignCast(data.?));

    const pc = allocator.create(PointerConstraint) catch return;
    pc.* = .{
        .server = server,
        .constraint = constraint,
    };
    pc.destroy.notify = handlePointerConstraintDestroy;
    c.wl_signal_add(&constraint.events.destroy, &pc.destroy);
    server.pointer_constraint_items.append(allocator, pc) catch {
        pc.deinit();
        return;
    };

    server.updatePointerConstraint();
}

// --- XWayland handlers (Steam, TF2, Proton/Wine, and legacy X11 apps) ---

fn shouldXWaylandFloat(xsurf: *const c.wlr_xwayland_surface) bool {
    if (xsurf.modal or xsurf.parent != null) return true;
    if (c.wlr_xwayland_surface_has_window_type(xsurf, c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_DIALOG) or
        c.wlr_xwayland_surface_has_window_type(xsurf, c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_UTILITY) or
        c.wlr_xwayland_surface_has_window_type(xsurf, c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_TOOLBAR) or
        c.wlr_xwayland_surface_has_window_type(xsurf, c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_SPLASH) or
        c.wlr_xwayland_surface_has_window_type(xsurf, c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_MENU) or
        c.wlr_xwayland_surface_has_window_type(xsurf, c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_NOTIFICATION))
    {
        return true;
    }
    if (xsurf.size_hints) |sh| {
        if (sh.*.min_width > 0 and sh.*.min_width == sh.*.max_width and
            sh.*.min_height > 0 and sh.*.min_height == sh.*.max_height)
        {
            return true;
        }
    }
    return false;
}

fn handleXWaylandReady(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("xwayland_ready", @as(*c.wl_listener, @ptrCast(listener)));
    const xw = server.xwayland orelse return;
    c.wlr_xwayland_set_seat(xw, server.seat);

    const xcursor = c.wlr_xcursor_manager_get_xcursor(server.cursor_mgr, "default", 1.0) orelse
        c.wlr_xcursor_manager_get_xcursor(server.cursor_mgr, "left_ptr", 1.0);
    if (xcursor) |xc| {
        if (xc.*.image_count > 0 and xc.*.images != null) {
            if (xc.*.images[0]) |img| {
                const w: usize = @intCast(img.*.width);
                const h: usize = @intCast(img.*.height);
                const stride = w * 4;
                const total = stride * h;
                if (total > 0 and img.*.buffer != null) {
                    if (c.malloc(total)) |raw| {
                        const dst: [*]u8 = @ptrCast(raw);
                        @memcpy(dst[0..total], img.*.buffer[0..total]);
                        const pb = PixelBuffer.createWithFormat(dst, @intCast(w), @intCast(h), stride, c.DRM_FORMAT_ARGB8888);
                        c.wlr_xwayland_set_cursor(xw, &pb.base, @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
                        c.wlr_buffer_drop(&pb.base);
                    }
                }
            }
        }
    }

    server.syncXWaylandWorkareas();
    std.log.info("XWayland ready on DISPLAY={s}", .{std.mem.span(xw.display_name)});
}

fn handleUnmanagedMap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("map", @as(*c.wl_listener, @ptrCast(listener)));
    const server = u.server;
    u.mapped = true;
    if (u.scene_tree) |st| {
        c.wlr_scene_node_set_position(&st.node, u.xsurface.x, u.xsurface.y);
        c.wlr_scene_node_set_enabled(&st.node, true);
        c.wlr_scene_node_raise_to_top(&st.node);
    }
    if (!server.lock.locked and c.wlr_xwayland_surface_override_redirect_wants_focus(u.xsurface)) {
        if (u.xsurface.surface) |surf| {
            c.wlr_xwayland_surface_activate(u.xsurface, true);
            if (c.wlr_seat_get_keyboard(server.seat)) |kb| {
                c.wlr_seat_keyboard_notify_enter(server.seat, surf, &kb.*.keycodes, kb.*.num_keycodes, &kb.*.modifiers);
            }
        }
    }
    server.scheduleAllOutputs();
}

fn handleUnmanagedUnmap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("unmap", @as(*c.wl_listener, @ptrCast(listener)));
    const server = u.server;
    u.mapped = false;
    if (u.scene_tree) |st| {
        c.wlr_scene_node_set_enabled(&st.node, false);
    }
    if (!server.shutting_down and !server.lock.locked) {
        if (u.xsurface.surface != null and server.seat.keyboard_state.focused_surface == u.xsurface.surface) {
            if (server.focused) |f| {
                if (f.mapped) {
                    if (f.wlrSurface()) |surf| {
                        f.setActivated(true);
                        if (c.wlr_seat_get_keyboard(server.seat)) |kb| {
                            c.wlr_seat_keyboard_notify_enter(server.seat, surf, &kb.*.keycodes, kb.*.num_keycodes, &kb.*.modifiers);
                        }
                    }
                }
            }
        }
        server.scheduleAllOutputs();
    }
}

fn handleUnmanagedAssociate(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("associate", @as(*c.wl_listener, @ptrCast(listener)));
    const surf = u.xsurface.surface orelse return;
    if (u.associated) u.detachSurface();

    // Own a wrapper tree so wlr_scene_subsurface_tree auto-destroying on surface.destroy never causes UAF
    const wrapper = c.wlr_scene_tree_create(u.server.layer_overlay) orelse return;
    _ = c.wlr_scene_subsurface_tree_create(wrapper, surf) orelse {
        c.wlr_scene_node_destroy(&wrapper.*.node);
        return;
    };
    c.wlr_scene_node_set_position(&wrapper.*.node, u.xsurface.x, u.xsurface.y);
    c.wlr_scene_node_set_enabled(&wrapper.*.node, false);
    u.scene_tree = wrapper;
    u.associated = true;

    u.map.notify = handleUnmanagedMap;
    c.wl_signal_add(&surf.*.events.map, &u.map);
    u.unmap.notify = handleUnmanagedUnmap;
    c.wl_signal_add(&surf.*.events.unmap, &u.unmap);
}

fn handleUnmanagedDissociate(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("dissociate", @as(*c.wl_listener, @ptrCast(listener)));
    u.detachSurface();
}

fn handleUnmanagedRequestConfigure(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("request_configure", @as(*c.wl_listener, @ptrCast(listener)));
    const ev: *c.wlr_xwayland_surface_configure_event = @ptrCast(@alignCast(data.?));
    c.wlr_xwayland_surface_configure(u.xsurface, ev.x, ev.y, ev.width, ev.height);
    if (u.scene_tree) |st| {
        c.wlr_scene_node_set_position(&st.node, ev.x, ev.y);
    }
}

fn handleUnmanagedSetGeometry(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("set_geometry", @as(*c.wl_listener, @ptrCast(listener)));
    if (u.scene_tree) |st| {
        c.wlr_scene_node_set_position(&st.node, u.xsurface.x, u.xsurface.y);
    }
}

fn handleUnmanagedDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    const server = u.server;
    for (server.xwayland_unmanaged.items, 0..) |item, i| {
        if (item == u) {
            _ = server.xwayland_unmanaged.swapRemove(i);
            break;
        }
    }
    u.deinit();
}

fn handleUnmanagedSetOverrideRedirect(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const u: *XWaylandUnmanaged = @fieldParentPtr("set_override_redirect", @as(*c.wl_listener, @ptrCast(listener)));
    if (u.xsurface.override_redirect) return;
    const server = u.server;
    const xsurf = u.xsurface;
    const was_associated = u.associated;
    const was_mapped = u.mapped;
    for (server.xwayland_unmanaged.items, 0..) |item, i| {
        if (item == u) {
            _ = server.xwayland_unmanaged.swapRemove(i);
            break;
        }
    }
    u.deinit();
    createXWaylandManaged(server, xsurf, was_associated, was_mapped);
}

fn createXWaylandUnmanaged(server: *Server, xsurf: *c.wlr_xwayland_surface, already_associated: bool, already_mapped: bool) void {
    const u = allocator.create(XWaylandUnmanaged) catch @panic("OOM");
    u.* = .{
        .server = server,
        .xsurface = xsurf,
    };
    u.associate.notify = handleUnmanagedAssociate;
    c.wl_signal_add(&xsurf.events.associate, &u.associate);
    u.dissociate.notify = handleUnmanagedDissociate;
    c.wl_signal_add(&xsurf.events.dissociate, &u.dissociate);
    u.request_configure.notify = handleUnmanagedRequestConfigure;
    c.wl_signal_add(&xsurf.events.request_configure, &u.request_configure);
    u.set_geometry.notify = handleUnmanagedSetGeometry;
    c.wl_signal_add(&xsurf.events.set_geometry, &u.set_geometry);
    u.set_override_redirect.notify = handleUnmanagedSetOverrideRedirect;
    c.wl_signal_add(&xsurf.events.set_override_redirect, &u.set_override_redirect);
    u.destroy.notify = handleUnmanagedDestroy;
    c.wl_signal_add(&xsurf.events.destroy, &u.destroy);

    server.xwayland_unmanaged.append(allocator, u) catch {
        u.deinit();
        return;
    };

    if (already_associated and xsurf.surface != null) {
        handleUnmanagedAssociate(&u.associate, null);
        if (already_mapped) handleUnmanagedMap(&u.map, null);
    }
}

fn handleXWaylandAssociate(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("xwayland_associate", @as(*c.wl_listener, @ptrCast(listener)));
    const xsurf = toplevel.kind.xwayland;
    const surf = xsurf.surface orelse return;

    if (toplevel.xwayland_associated) {
        c.wl_list_remove(&toplevel.map.link);
        c.wl_list_remove(&toplevel.unmap.link);
        c.wl_list_remove(&toplevel.commit.link);
        toplevel.xwayland_associated = false;
    }
    if (toplevel.xwayland_surface_tree) |old_st| {
        c.wlr_scene_node_destroy(&old_st.node);
        toplevel.xwayland_surface_tree = null;
    }

    // Own a wrapper tree inside xdg_tree so wlr_scene_subsurface_tree auto-destroying on surface.destroy never causes UAF
    const wrapper = c.wlr_scene_tree_create(toplevel.xdg_tree) orelse return;
    _ = c.wlr_scene_subsurface_tree_create(wrapper, surf) orelse {
        c.wlr_scene_node_destroy(&wrapper.*.node);
        return;
    };
    toplevel.xwayland_surface_tree = wrapper;
    toplevel.xwayland_associated = true;

    toplevel.map.notify = handleToplevelMap;
    c.wl_signal_add(&surf.*.events.map, &toplevel.map);

    toplevel.unmap.notify = handleToplevelUnmap;
    c.wl_list_insert(&surf.*.events.unmap.listener_list, &toplevel.unmap.link);

    toplevel.commit.notify = handleToplevelCommit;
    c.wl_signal_add(&surf.*.events.commit, &toplevel.commit);
}

fn handleXWaylandDissociate(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("xwayland_dissociate", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.mapped) {
        handleToplevelUnmap(&toplevel.unmap, null);
    }
    if (toplevel.xwayland_associated) {
        c.wl_list_remove(&toplevel.map.link);
        c.wl_list_remove(&toplevel.unmap.link);
        c.wl_list_remove(&toplevel.commit.link);
        toplevel.xwayland_associated = false;
    }
    if (toplevel.xwayland_surface_tree) |old_st| {
        c.wlr_scene_node_destroy(&old_st.node);
        toplevel.xwayland_surface_tree = null;
    }
}

fn handleXWaylandRequestConfigure(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("xwayland_request_configure", @as(*c.wl_listener, @ptrCast(listener)));
    const ev: *c.wlr_xwayland_surface_configure_event = @ptrCast(@alignCast(data.?));
    const xsurf = toplevel.kind.xwayland;
    const server = toplevel.server;

    if (!toplevel.mapped) {
        c.wlr_xwayland_surface_configure(xsurf, ev.x, ev.y, ev.width, ev.height);
        return;
    }

    const ws_mode = server.ws_mode[toplevel.workspace];
    if (!toplevel.fullscreen and (toplevel.floating or ws_mode != .tiling)) {
        const bw = server.config.border_width;
        const w: i32 = @max(120, @as(i32, ev.width) + 2 * bw);
        const h: i32 = @max(80, @as(i32, ev.height) + 2 * bw);
        if (ws_mode == .canvas) {
            toplevel.canvas_w = w;
            toplevel.canvas_h = h;
            server.applyCanvasWindowVisual(toplevel, toplevel.workspace);
            c.wlr_xwayland_surface_configure(xsurf, @intCast(toplevel.cur_x + toplevel.cur_bw), @intCast(toplevel.cur_y + toplevel.cur_bw), ev.width, ev.height);
        } else {
            toplevel.float_x = @as(i32, ev.x) - bw;
            toplevel.float_y = @as(i32, ev.y) - bw;
            toplevel.float_w = w;
            toplevel.float_h = h;
            toplevel.setGeometry(toplevel.float_x, toplevel.float_y, w, h, bw);
        }
    } else {
        // Keep tiled/fullscreen XWayland windows strictly inside their assigned slot
        const cw = @max(1, toplevel.cur_w - 2 * toplevel.cur_bw);
        const ch = @max(1, toplevel.cur_h - 2 * toplevel.cur_bw);
        toplevel.configureGeometry(toplevel.cur_x + toplevel.cur_bw, toplevel.cur_y + toplevel.cur_bw, cw, ch);
    }
}

fn handleXWaylandRequestActivate(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("xwayland_request_activate", @as(*c.wl_listener, @ptrCast(listener)));
    const server = toplevel.server;
    if (server.lock.locked or !toplevel.mapped) return;
    if (toplevel.workspace != server.active_ws) {
        server.switchWorkspace(toplevel.workspace);
    }
    server.focusToplevel(toplevel);
}

fn handleXWaylandSetOverrideRedirect(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("xwayland_set_override_redirect", @as(*c.wl_listener, @ptrCast(listener)));
    const xsurf = toplevel.kind.xwayland;
    if (!xsurf.override_redirect) return;
    const server = toplevel.server;
    const was_associated = toplevel.xwayland_associated;
    const was_mapped = toplevel.mapped;
    if (was_mapped) {
        handleToplevelUnmap(&toplevel.unmap, null);
    }
    handleToplevelDestroy(&toplevel.destroy, null);
    createXWaylandUnmanaged(server, xsurf, was_associated, was_mapped);
}

fn createXWaylandManaged(server: *Server, xsurf: *c.wlr_xwayland_surface, already_associated: bool, already_mapped: bool) void {
    const toplevel = allocator.create(Toplevel) catch @panic("OOM");
    const container = c.wlr_scene_tree_create(server.layer_tiled) orelse @panic("OOM");
    c.wlr_scene_node_set_enabled(&container.*.node, false);
    const init_col = server.config.border_color_inactive;
    const border_rect = c.wlr_scene_rect_create(container, 0, 0, &init_col) orelse @panic("OOM");
    c.wlr_scene_node_set_enabled(&border_rect.*.node, false);
    const xdg_tree = c.wlr_scene_tree_create(container) orelse @panic("OOM");
    const zoom_proxy_node = c.wlr_scene_buffer_create(container, null) orelse @panic("OOM");
    c.wlr_scene_buffer_set_filter_mode(zoom_proxy_node, c.WLR_SCALE_FILTER_BILINEAR);
    zoom_proxy_node.*.point_accepts_input = zoomProxyPointAcceptsInput;
    c.wlr_scene_node_set_enabled(&zoom_proxy_node.*.node, false);
    const zoom_proxy = c.pwm_window_proxy_create() orelse @panic("OOM");
    const popup_tree = c.wlr_scene_tree_create(container) orelse @panic("OOM");

    toplevel.* = .{
        .server = server,
        .kind = .{ .xwayland = xsurf },
        .container = container,
        .xdg_tree = xdg_tree,
        .zoom_proxy_node = zoom_proxy_node,
        .zoom_proxy = zoom_proxy,
        .popup_tree = popup_tree,
        .border_rect = border_rect,
    };
    container.*.node.data = toplevel;

    toplevel.xwayland_associate.notify = handleXWaylandAssociate;
    c.wl_signal_add(&xsurf.events.associate, &toplevel.xwayland_associate);

    toplevel.xwayland_dissociate.notify = handleXWaylandDissociate;
    c.wl_signal_add(&xsurf.events.dissociate, &toplevel.xwayland_dissociate);

    toplevel.xwayland_request_configure.notify = handleXWaylandRequestConfigure;
    c.wl_signal_add(&xsurf.events.request_configure, &toplevel.xwayland_request_configure);

    toplevel.xwayland_request_activate.notify = handleXWaylandRequestActivate;
    c.wl_signal_add(&xsurf.events.request_activate, &toplevel.xwayland_request_activate);

    toplevel.xwayland_set_override_redirect.notify = handleXWaylandSetOverrideRedirect;
    c.wl_signal_add(&xsurf.events.set_override_redirect, &toplevel.xwayland_set_override_redirect);

    toplevel.destroy.notify = handleToplevelDestroy;
    c.wl_signal_add(&xsurf.events.destroy, &toplevel.destroy);

    toplevel.request_maximize.notify = handleToplevelRequestMaximize;
    c.wl_signal_add(&xsurf.events.request_maximize, &toplevel.request_maximize);

    toplevel.request_fullscreen.notify = handleToplevelRequestFullscreen;
    c.wl_signal_add(&xsurf.events.request_fullscreen, &toplevel.request_fullscreen);

    toplevel.set_title.notify = handleToplevelSetTitle;
    c.wl_signal_add(&xsurf.events.set_title, &toplevel.set_title);

    toplevel.set_app_id.notify = handleToplevelSetAppId;
    c.wl_signal_add(&xsurf.events.set_class, &toplevel.set_app_id);

    if (already_associated and xsurf.surface != null) {
        handleXWaylandAssociate(&toplevel.xwayland_associate, null);
        if (already_mapped) handleToplevelMap(&toplevel.map, null);
    }
}

fn handleNewXWaylandSurface(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("xwayland_new_surface", @as(*c.wl_listener, @ptrCast(listener)));
    const xsurf: *c.wlr_xwayland_surface = @ptrCast(@alignCast(data.?));
    if (xsurf.override_redirect) {
        createXWaylandUnmanaged(server, xsurf, xsurf.surface != null, false);
    } else {
        createXWaylandManaged(server, xsurf, xsurf.surface != null, false);
    }
}

// --- XDG shell handlers ---

fn zoomProxyPointAcceptsInput(scene_buf: [*c]c.wlr_scene_buffer, sx: [*c]f64, sy: [*c]f64) callconv(.c) bool {
    var tree = scene_buf.*.node.parent;
    while (tree != null) : (tree = tree.*.node.parent) {
        if (tree.*.node.data) |ptr| {
            const t: *Toplevel = @ptrCast(@alignCast(ptr));
            if (!t.using_zoom_proxy or !t.mapped) return false;
            const clamped_bw = @max(0, t.cur_bw);
            const dst_w: f64 = @floatFromInt(@max(1, t.vis_w - 2 * clamped_bw));
            const dst_h: f64 = @floatFromInt(@max(1, t.vis_h - 2 * clamped_bw));
            const orig_bw = @max(0, t.server.config.border_width);
            const logical_w: f64 = @floatFromInt(@max(1, t.canvas_w - 2 * orig_bw));
            const logical_h: f64 = @floatFromInt(@max(1, t.canvas_h - 2 * orig_bw));
            const geo = t.surfaceGeometry();
            const wx = sx.* * (logical_w / dst_w) + @as(f64, @floatFromInt(geo.x));
            const wy = sy.* * (logical_h / dst_h) + @as(f64, @floatFromInt(geo.y));
            var sub_x: f64 = 0;
            var sub_y: f64 = 0;
            return t.surfaceAt(wx, wy, &sub_x, &sub_y) != null;
        }
    }
    return false;
}

fn handleNewXdgToplevel(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_xdg_toplevel", @as(*c.wl_listener, @ptrCast(listener)));
    const xdg_toplevel: *c.wlr_xdg_toplevel = @ptrCast(@alignCast(data.?));

    const toplevel = allocator.create(Toplevel) catch @panic("OOM");
    const container = c.wlr_scene_tree_create(server.layer_tiled) orelse @panic("OOM");
    const init_col = server.config.border_color_inactive;
    const border_rect = c.wlr_scene_rect_create(container, 0, 0, &init_col) orelse @panic("OOM");
    c.wlr_scene_node_set_enabled(&border_rect.*.node, false);
    const xdg_tree = c.wlr_scene_xdg_surface_create(container, xdg_toplevel.base) orelse @panic("OOM");
    const zoom_proxy_node = c.wlr_scene_buffer_create(container, null) orelse @panic("OOM");
    c.wlr_scene_buffer_set_filter_mode(zoom_proxy_node, c.WLR_SCALE_FILTER_BILINEAR);
    zoom_proxy_node.*.point_accepts_input = zoomProxyPointAcceptsInput;
    c.wlr_scene_node_set_enabled(&zoom_proxy_node.*.node, false);
    const zoom_proxy = c.pwm_window_proxy_create() orelse @panic("OOM");
    const popup_tree = c.wlr_scene_tree_create(container) orelse @panic("OOM");

    toplevel.* = .{
        .server = server,
        .kind = .{ .xdg = xdg_toplevel },
        .container = container,
        .xdg_tree = xdg_tree,
        .zoom_proxy_node = zoom_proxy_node,
        .zoom_proxy = zoom_proxy,
        .popup_tree = popup_tree,
        .border_rect = border_rect,
    };

    container.*.node.data = toplevel;
    xdg_toplevel.base.*.data = popup_tree;

    toplevel.map.notify = handleToplevelMap;
    c.wl_signal_add(&xdg_toplevel.base.*.surface.*.events.map, &toplevel.map);

    toplevel.unmap.notify = handleToplevelUnmap;
    // Insert at HEAD so we snapshot live buffers BEFORE wlr_scene_xdg_surface disables xdg_tree on unmap
    c.wl_list_insert(&xdg_toplevel.base.*.surface.*.events.unmap.listener_list, &toplevel.unmap.link);

    toplevel.commit.notify = handleToplevelCommit;
    c.wl_signal_add(&xdg_toplevel.base.*.surface.*.events.commit, &toplevel.commit);

    toplevel.destroy.notify = handleToplevelDestroy;
    c.wl_signal_add(&xdg_toplevel.events.destroy, &toplevel.destroy);

    toplevel.request_maximize.notify = handleToplevelRequestMaximize;
    c.wl_signal_add(&xdg_toplevel.events.request_maximize, &toplevel.request_maximize);

    toplevel.request_fullscreen.notify = handleToplevelRequestFullscreen;
    c.wl_signal_add(&xdg_toplevel.events.request_fullscreen, &toplevel.request_fullscreen);

    toplevel.set_title.notify = handleToplevelSetTitle;
    c.wl_signal_add(&xdg_toplevel.events.set_title, &toplevel.set_title);

    toplevel.set_app_id.notify = handleToplevelSetAppId;
    c.wl_signal_add(&xdg_toplevel.events.set_app_id, &toplevel.set_app_id);
}

fn handleToplevelCommit(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("commit", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.kind == .xdg and toplevel.kind.xdg.base.*.initial_commit) {
        const xdg_toplevel = toplevel.kind.xdg;
        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(toplevel.server.output_layout, null, &box);
        if (box.width > 0 and box.height > 0) {
            _ = c.wlr_xdg_toplevel_set_bounds(xdg_toplevel, box.width, box.height);
        }

        if (toplevel.fullscreen or xdg_toplevel.requested.fullscreen) {
            toplevel.fullscreen = true;
            _ = c.wlr_xdg_toplevel_set_fullscreen(xdg_toplevel, true);
            _ = c.wlr_xdg_toplevel_set_tiled(xdg_toplevel, c.WLR_EDGE_NONE);
            if (box.width > 0 and box.height > 0) {
                _ = c.wlr_xdg_toplevel_set_size(xdg_toplevel, box.width, box.height);
            } else {
                _ = c.wlr_xdg_toplevel_set_size(xdg_toplevel, 0, 0);
            }
        } else if (toplevel.server.ws_mode[toplevel.server.active_ws] == .tiling) {
            const all_edges: u32 = c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT;
            _ = c.wlr_xdg_toplevel_set_tiled(xdg_toplevel, all_edges);
            // Pre-configure exact predicted tiled slot size BEFORE the client renders frame 1
            // (eliminates mid-animation resize stutter and GPU texture reallocation on window open)
            const pred = toplevel.server.predictNewTileSize();
            _ = c.wlr_xdg_toplevel_set_size(xdg_toplevel, pred.w, pred.h);
        } else {
            _ = c.wlr_xdg_toplevel_set_tiled(xdg_toplevel, c.WLR_EDGE_NONE);
            _ = c.wlr_xdg_toplevel_set_size(xdg_toplevel, 0, 0);
        }
    } else if (toplevel.mapped) {
        if (toplevel.using_zoom_proxy) {
            toplevel.applyClip();
            toplevel.server.scheduleAllOutputs();
        } else if (toplevel.geom_anim_active and toplevel.geom_anim_scale) {
            // wlr_scene_surface resets dst_size to 100% on client commit — re-apply active zoom scale immediately
            const clamped_bw = @max(0, toplevel.cur_bw);
            const cw = @max(1, toplevel.vis_w - 2 * clamped_bw);
            const ch = @max(1, toplevel.vis_h - 2 * clamped_bw);
            const geom = toplevel.surfaceGeometry();
            const base_w = if (geom.width > 0) geom.width else @max(1, toplevel.cur_w - 2 * clamped_bw);
            const base_h = if (geom.height > 0) geom.height else @max(1, toplevel.cur_h - 2 * clamped_bw);
            var ctx = ScaleCtx{
                .scale_x = @as(f64, @floatFromInt(cw)) / @as(f64, @floatFromInt(base_w)),
                .scale_y = @as(f64, @floatFromInt(ch)) / @as(f64, @floatFromInt(base_h)),
                .restore = false,
            };
            c.wlr_scene_node_for_each_buffer(&toplevel.xdg_tree.node, scaleSurfaceBufferCb, &ctx);
        } else {
            toplevel.applyClip();
        }
        toplevel.applyCornerRadius();
    }
}

fn handleToplevelMap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("map", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.mapped) return;
    const server = toplevel.server;

    toplevel.mapped = true;
    toplevel.workspace = server.active_ws;
    const ws_mode = server.ws_mode[server.active_ws];
    c.wlr_scene_node_set_enabled(&toplevel.container.node, true);
    server.toplevels.append(allocator, toplevel) catch @panic("OOM");
    if (toplevel.kind == .xwayland and shouldXWaylandFloat(toplevel.kind.xwayland)) {
        toplevel.floating = true;
    }

    if (ws_mode == .tiling and !toplevel.floating) {
        server.i3Insert(server.active_ws, toplevel);
        c.wlr_scene_node_reparent(&toplevel.container.node, server.layer_tiled);
    } else if (!toplevel.fullscreen) {
        c.wlr_scene_node_reparent(&toplevel.container.node, server.layer_floating);
        c.wlr_scene_node_raise_to_top(&toplevel.container.node);
    }

    if (toplevel.fullscreen or toplevel.requestedFullscreen()) {
        toplevel.fullscreen = true;
        c.wlr_scene_node_reparent(&toplevel.container.node, server.layer_fullscreen);
        c.wlr_scene_node_raise_to_top(&toplevel.container.node);
        toplevel.setFullscreenState(true);
        toplevel.setTiledState(c.WLR_EDGE_NONE);
    }

    server.arrangeTiling();
    server.focusToplevel(toplevel);
    if (ws_mode == .canvas and !toplevel.fullscreen) {
        server.panCanvasToCenter(server.active_ws, toplevel);
    }
    toplevel.attachForeignToplevel();
    server.syncExtWorkspaces();
    if (toplevel.fullscreen) {
        server.syncAllOutputsVrr();
    }

    var started_anim = false;

    if (server.config.fade_duration_ms > 0) {
        toplevel.fade_in_active = true;
        toplevel.fade_start_ns = 0; // Anchor on first rendered VBlank frame
        toplevel.opacity = 0.35;
        toplevel.applyOpacity();
        started_anim = true;
    } else {
        toplevel.opacity = 1.0;
    }

    if (!toplevel.fullscreen and !toplevel.isCanvasZoomed() and server.config.zoom_animation and server.config.zoom_duration_ms > 0 and toplevel.cur_w > 0 and toplevel.cur_h > 0) {
        const use_scale = canScaleContentCleanly(toplevel);
        const ratio: f64 = if (use_scale) server.config.zoom_ratio else 0.92;
        const sw: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(toplevel.cur_w)) * ratio))));
        const sh: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(toplevel.cur_h)) * ratio))));
        const sx = toplevel.cur_x + @divTrunc(toplevel.cur_w - sw, 2);
        const sy = toplevel.cur_y + @divTrunc(toplevel.cur_h - sh, 2) + (if (use_scale) @as(i32, 44) else @as(i32, 24));
        toplevel.start_x = sx;
        toplevel.start_y = sy;
        toplevel.start_w = sw;
        toplevel.start_h = sh;
        toplevel.geom_anim_active = true;
        toplevel.geom_anim_scale = use_scale;
        toplevel.geom_anim_start_ns = 0; // Anchor on first rendered VBlank frame
        toplevel.applyVisualGeometry(sx, sy, sw, sh, toplevel.cur_bw, use_scale);
        started_anim = true;
    }

    if (started_anim) {
        server.scheduleAllOutputs();
    }
}

const ScaleCheckCtx = struct {
    buf_count: usize = 0,
    has_viewport: bool = false,
};

fn checkScalableBufCb(scene_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *ScaleCheckCtx = @ptrCast(@alignCast(user_data.?));
    ctx.buf_count += 1;
    if (scene_buf.*.src_box.width > 0 and scene_buf.*.src_box.height > 0) {
        ctx.has_viewport = true;
    }
}

fn canScaleContentCleanly(t: *Toplevel) bool {
    const geo = t.surfaceGeometry();
    // GTK3/GTK4 CSD windows have non-zero shadow margins (geo.x/y > 0) that require clip intact
    if (geo.x != 0 or geo.y != 0) return false;
    var ctx = ScaleCheckCtx{};
    c.wlr_scene_node_for_each_buffer(&t.xdg_tree.node, checkScalableBufCb, &ctx);
    // Avoid scaling multi-subsurface or wp_viewport clients (Chromium/Helcanium/Electron)
    // so subsurfaces never tear apart and wp_viewport crops are never corrupted.
    return ctx.buf_count == 1 and !ctx.has_viewport;
}

fn handleToplevelUnmap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("unmap", @as(*c.wl_listener, @ptrCast(listener)));
    if (!toplevel.mapped) return;
    const server = toplevel.server;

    if (server.grab.toplevel == toplevel) server.grab = .{};
    if (server.lock.saved_focus == toplevel) server.lock.saved_focus = null;
    if (server.last_hover_toplevel == toplevel) server.last_hover_toplevel = null;
    server.i3Remove(toplevel.workspace, toplevel);
    for (&server.ws_focused) |*wf| {
        if (wf.* == toplevel) wf.* = null;
    }

    // Capture a close-swoop snapshot if closing on the visible workspace
    if (!server.shutting_down and toplevel.workspace == server.active_ws) {
        server.spawnGhostFade(toplevel);
    }

    if (server.active_constraint) |ac| {
        if (ac.surface == toplevel.wlrSurface()) {
            server.setActiveConstraint(null);
        }
    }
    if (toplevel.using_zoom_proxy) {
        c.pwm_window_proxy_release(toplevel.zoom_proxy, toplevel.zoom_proxy_node);
        c.wlr_scene_node_set_enabled(&toplevel.xdg_tree.node, true);
        toplevel.using_zoom_proxy = false;
    }
    toplevel.detachForeignToplevel();
    toplevel.mapped = false;
    toplevel.has_geometry = false;
    toplevel.fade_in_active = false;
    toplevel.geom_anim_active = false;
    toplevel.geom_anim_scale = false;
    c.wlr_scene_node_set_enabled(&toplevel.border_rect.node, false);
    c.wlr_scene_node_set_enabled(&toplevel.container.node, false);
    for (server.toplevels.items, 0..) |item, i| {
        if (item == toplevel) {
            _ = server.toplevels.orderedRemove(i);
            break;
        }
    }

    // Always clear server.focused BEFORE focusToplevel (which may return early if locked or rofi has exclusive focus)
    const was_focused = (server.focused == toplevel);
    if (was_focused) {
        server.focused = null;
        if (!server.shutting_down and !server.lock.locked) {
            server.focusToplevel(server.lastToplevelOnWorkspace(server.active_ws));
        }
    }
    if (!server.shutting_down) {
        server.arrangeTiling();
        server.syncExtWorkspaces();
        server.syncAllOutputsVrr();
    }
}

fn handleToplevelDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    const server = toplevel.server;
    if (server.grab.toplevel == toplevel) server.grab = .{};
    if (server.lock.saved_focus == toplevel) server.lock.saved_focus = null;
    if (server.last_hover_toplevel == toplevel) server.last_hover_toplevel = null;
    if (server.focused == toplevel) server.focused = null;
    server.i3Remove(toplevel.workspace, toplevel);
    for (&server.ws_focused) |*wf| {
        if (wf.* == toplevel) wf.* = null;
    }

    var removed_from_list = false;
    for (server.toplevels.items, 0..) |item, i| {
        if (item == toplevel) {
            _ = server.toplevels.orderedRemove(i);
            removed_from_list = true;
            break;
        }
    }
    if (removed_from_list or toplevel.mapped) {
        toplevel.mapped = false;
        if (!server.shutting_down) {
            server.arrangeTiling();
            server.syncExtWorkspaces();
            server.syncAllOutputsVrr();
        }
    }
    if (toplevel.using_zoom_proxy) {
        c.pwm_window_proxy_release(toplevel.zoom_proxy, toplevel.zoom_proxy_node);
        c.wlr_scene_node_set_enabled(&toplevel.xdg_tree.node, true);
        toplevel.using_zoom_proxy = false;
    }
    if (server.active_constraint) |ac| {
        if (ac.surface == toplevel.wlrSurface()) {
            server.setActiveConstraint(null);
        }
    }
    toplevel.detachForeignToplevel();
    if (toplevel.kind == .xdg) {
        c.wl_list_remove(&toplevel.map.link);
        c.wl_list_remove(&toplevel.unmap.link);
        c.wl_list_remove(&toplevel.commit.link);
    } else {
        if (toplevel.xwayland_associated) {
            c.wl_list_remove(&toplevel.map.link);
            c.wl_list_remove(&toplevel.unmap.link);
            c.wl_list_remove(&toplevel.commit.link);
            toplevel.xwayland_associated = false;
        }
        c.wl_list_remove(&toplevel.xwayland_associate.link);
        c.wl_list_remove(&toplevel.xwayland_dissociate.link);
        c.wl_list_remove(&toplevel.xwayland_request_configure.link);
        c.wl_list_remove(&toplevel.xwayland_request_activate.link);
        c.wl_list_remove(&toplevel.xwayland_set_override_redirect.link);
    }
    c.wl_list_remove(&toplevel.destroy.link);
    c.wl_list_remove(&toplevel.request_maximize.link);
    c.wl_list_remove(&toplevel.request_fullscreen.link);
    c.wl_list_remove(&toplevel.set_title.link);
    c.wl_list_remove(&toplevel.set_app_id.link);
    c.pwm_window_proxy_destroy(toplevel.zoom_proxy, toplevel.zoom_proxy_node);
    c.wlr_scene_node_destroy(&toplevel.container.node);
    allocator.destroy(toplevel);
}

fn handleToplevelRequestMaximize(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("request_maximize", @as(*c.wl_listener, @ptrCast(listener)));
    switch (toplevel.kind) {
        .xdg => |xt| {
            if (xt.base.*.initialized) {
                _ = c.wlr_xdg_surface_schedule_configure(xt.base);
            }
        },
        .xwayland => |xs| {
            c.wlr_xwayland_surface_set_maximized(xs, false, false);
        },
    }
}

fn handleToplevelRequestFullscreen(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("request_fullscreen", @as(*c.wl_listener, @ptrCast(listener)));
    toplevel.server.setFullscreen(toplevel, toplevel.requestedFullscreen());
}

fn handleToplevelSetTitle(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("set_title", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.foreign_handle) |fh| {
        if (toplevel.titlePtr()) |title| {
            c.wlr_foreign_toplevel_handle_v1_set_title(fh, title);
        }
    }
}

fn handleToplevelSetAppId(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("set_app_id", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.foreign_handle) |fh| {
        if (toplevel.appIdPtr()) |app_id| {
            c.wlr_foreign_toplevel_handle_v1_set_app_id(fh, app_id);
        }
    }
}

fn handleForeignActivate(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("foreign_activate", @as(*c.wl_listener, @ptrCast(listener)));
    const server = toplevel.server;
    if (server.lock.locked or !toplevel.mapped) return;
    if (toplevel.workspace != server.active_ws) {
        server.switchWorkspace(toplevel.workspace);
    }
    server.focusToplevel(toplevel);
}

fn handleForeignClose(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("foreign_close", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.server.lock.locked) return;
    toplevel.sendClose();
}

fn handleForeignFullscreen(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("foreign_fullscreen", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.server.lock.locked) return;
    const event: *c.wlr_foreign_toplevel_handle_v1_fullscreen_event = @ptrCast(@alignCast(data.?));
    toplevel.server.setFullscreen(toplevel, event.fullscreen);
}

fn handleNewXdgPopup(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_xdg_popup", @as(*c.wl_listener, @ptrCast(listener)));
    const xdg_popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data.?));
    // Layer-shell popups (e.g. waybar tooltips/sliders) start with parent == NULL
    // and are attached via handleLayerNewPopup instead.
    const parent_surf = xdg_popup.parent orelse return;
    const parent = c.wlr_xdg_surface_try_from_wlr_surface(parent_surf) orelse return;
    const parent_tree: *c.wlr_scene_tree = @ptrCast(@alignCast(parent.*.data orelse return));

    const popup_scene = c.wlr_scene_xdg_surface_create(parent_tree, xdg_popup.base) orelse return;
    xdg_popup.base.*.data = popup_scene;

    const popup = allocator.create(Popup) catch @panic("OOM");
    popup.* = .{
        .server = server,
        .xdg_popup = xdg_popup,
    };

    popup.commit.notify = handlePopupCommit;
    c.wl_signal_add(&xdg_popup.base.*.surface.*.events.commit, &popup.commit);

    popup.destroy.notify = handlePopupDestroy;
    c.wl_signal_add(&xdg_popup.events.destroy, &popup.destroy);
}

fn handlePopupCommit(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const popup: *Popup = @fieldParentPtr("commit", @as(*c.wl_listener, @ptrCast(listener)));
    if (popup.xdg_popup.base.*.initial_commit) {
        // Safely walk ancestor chain to a live validated Toplevel or LayerSurface
        // (eliminates type-confusion / dangling scene-tree crashes on nested Electron/Waybar popups)
        var cur_parent: ?*c.wlr_surface = popup.xdg_popup.parent;
        var depth: usize = 0;
        while (cur_parent != null and depth < 16) : (depth += 1) {
            const ps = cur_parent.?;
            if (c.wlr_xdg_surface_try_from_wlr_surface(ps)) |xdg_parent| {
                if (xdg_parent.*.role == c.WLR_XDG_SURFACE_ROLE_POPUP) {
                    if (xdg_parent.*.unnamed_0.popup) |pp| {
                        cur_parent = pp.*.parent;
                        continue;
                    }
                    break;
                }
                if (xdg_parent.*.role == c.WLR_XDG_SURFACE_ROLE_TOPLEVEL) {
                    for (popup.server.toplevels.items) |t| {
                        if (t.xdgBase() == xdg_parent) {
                            var out_box: c.wlr_box = undefined;
                            c.wlr_output_layout_get_box(popup.server.output_layout, null, &out_box);
                            if (out_box.width > 0 and out_box.height > 0) {
                                out_box.x -= t.container.node.x + t.xdg_tree.node.x;
                                out_box.y -= t.container.node.y + t.xdg_tree.node.y;
                                c.wlr_xdg_popup_unconstrain_from_box(popup.xdg_popup, &out_box);
                                return;
                            }
                            break;
                        }
                    }
                    break;
                }
            } else if (c.wlr_layer_surface_v1_try_from_wlr_surface(ps)) |layer_parent| {
                for (popup.server.layer_surfaces.items) |ls| {
                    if (ls.layer_surface == layer_parent) {
                        var out_box: c.wlr_box = undefined;
                        c.wlr_output_layout_get_box(popup.server.output_layout, null, &out_box);
                        if (out_box.width > 0 and out_box.height > 0) {
                            out_box.x -= ls.scene_layer.tree.*.node.x;
                            out_box.y -= ls.scene_layer.tree.*.node.y;
                            c.wlr_xdg_popup_unconstrain_from_box(popup.xdg_popup, &out_box);
                            return;
                        }
                        break;
                    }
                }
                break;
            }
            break;
        }
        _ = c.wlr_xdg_surface_schedule_configure(popup.xdg_popup.base);
    }
}

fn handlePopupDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const popup: *Popup = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    c.wl_list_remove(&popup.commit.link);
    c.wl_list_remove(&popup.destroy.link);
    allocator.destroy(popup);
}

// --- wlr-layer-shell handlers (waybar, rofi, wofi, notifications) ---

fn handleNewLayerSurface(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_layer_surface", @as(*c.wl_listener, @ptrCast(listener)));
    const layer_surface: *c.wlr_layer_surface_v1 = @ptrCast(@alignCast(data.?));

    if (layer_surface.output == null) {
        if (server.outputs.items.len > 0) {
            layer_surface.output = server.outputs.items[0].wlr_output;
        } else {
            c.wlr_layer_surface_v1_destroy(layer_surface);
            return;
        }
    }

    const parent_tree = server.layerTreeFor(layer_surface.pending.layer);
    const scene_layer = c.wlr_scene_layer_surface_v1_create(parent_tree, layer_surface) orelse {
        c.wlr_layer_surface_v1_destroy(layer_surface);
        return;
    };

    const ls = allocator.create(LayerSurface) catch @panic("OOM");
    ls.* = .{
        .server = server,
        .layer_surface = layer_surface,
        .scene_layer = scene_layer,
        .current_layer = layer_surface.pending.layer,
        .is_rofi = isRofiNamespace(layer_surface.namespace),
    };

    layer_surface.data = scene_layer.*.tree;
    server.layer_surfaces.append(allocator, ls) catch @panic("OOM");

    ls.map.notify = handleLayerMap;
    c.wl_signal_add(&layer_surface.surface.*.events.map, &ls.map);

    ls.unmap.notify = handleLayerUnmap;
    // Insert at HEAD so Rofi Alpha-Out snapshots buffers BEFORE wlr_scene disables them on unmap
    c.wl_list_insert(&layer_surface.surface.*.events.unmap.listener_list, &ls.unmap.link);

    ls.commit.notify = handleLayerCommit;
    c.wl_signal_add(&layer_surface.surface.*.events.commit, &ls.commit);

    ls.destroy.notify = handleLayerDestroy;
    c.wl_signal_add(&layer_surface.events.destroy, &ls.destroy);

    ls.new_popup.notify = handleLayerNewPopup;
    c.wl_signal_add(&layer_surface.events.new_popup, &ls.new_popup);
}

fn handleLayerCommit(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ls: *LayerSurface = @fieldParentPtr("commit", @as(*c.wl_listener, @ptrCast(listener)));
    const server = ls.server;

    if (ls.layer_surface.current.layer != ls.current_layer) {
        ls.current_layer = ls.layer_surface.current.layer;
        c.wlr_scene_node_reparent(&ls.scene_layer.tree.*.node, server.layerTreeFor(ls.current_layer));
    }

    if (ls.layer_surface.initial_commit or ls.layer_surface.current.committed != 0) {
        server.arrangeTiling();
        server.updateLayerFocus();
    }

    if (ls.is_rofi and ls.fade_in_active) {
        var op = ls.opacity;
        c.wlr_scene_node_for_each_buffer(&ls.scene_layer.tree.*.node, setBufferOpacityCb, &op);
    }
}

fn handleLayerMap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ls: *LayerSurface = @fieldParentPtr("map", @as(*c.wl_listener, @ptrCast(listener)));
    ls.mapped = true;
    ls.server.arrangeTiling();
    ls.server.updateLayerFocus();

    if (ls.is_rofi and ls.server.config.fade_duration_ms > 0) {
        ls.opacity = 0.0;
        ls.fade_in_active = true;
        ls.fade_start_ns = 0; // Anchor on first rendered VBlank frame
        var op: f32 = 0.0;
        c.wlr_scene_node_for_each_buffer(&ls.scene_layer.tree.*.node, setBufferOpacityCb, &op);
        ls.server.scheduleAllOutputs();
        if (c.getenv("PORTABLEWM_DEBUG") != null) {
            std.log.info("Rofi Alpha-In started ({d}ms)", .{ls.server.config.fade_duration_ms});
        }
    }
}

fn handleLayerUnmap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ls: *LayerSurface = @fieldParentPtr("unmap", @as(*c.wl_listener, @ptrCast(listener)));
    const server = ls.server;
    if (!server.shutting_down and ls.is_rofi and ls.mapped) {
        server.spawnLayerFadeOut(ls);
    }
    ls.mapped = false;
    ls.fade_in_active = false;
    if (server.focused_layer == ls.layer_surface) {
        server.focused_layer = null;
    }
    if (!server.shutting_down) {
        server.arrangeTiling();
        server.updateLayerFocus();
        if (server.focused_layer == null and !server.lock.locked) {
            const prev = server.focused;
            server.focused = null;
            const next_focus = blk: {
                if (prev) |p| {
                    if (p.mapped and p.workspace == server.active_ws) break :blk p;
                }
                break :blk server.lastToplevelOnWorkspace(server.active_ws);
            };
            server.focusToplevel(next_focus);
        }
    }
}

fn handleLayerNewPopup(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ls: *LayerSurface = @fieldParentPtr("new_popup", @as(*c.wl_listener, @ptrCast(listener)));
    const xdg_popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data.?));

    const popup_scene = c.wlr_scene_xdg_surface_create(ls.scene_layer.tree, xdg_popup.base) orelse return;
    xdg_popup.base.*.data = popup_scene;

    const popup = allocator.create(Popup) catch return;
    popup.* = .{
        .server = ls.server,
        .xdg_popup = xdg_popup,
    };

    popup.commit.notify = handlePopupCommit;
    c.wl_signal_add(&xdg_popup.base.*.surface.*.events.commit, &popup.commit);

    popup.destroy.notify = handlePopupDestroy;
    c.wl_signal_add(&xdg_popup.events.destroy, &popup.destroy);
}

fn handleLayerDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const ls: *LayerSurface = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    const server = ls.server;

    ls.mapped = false;
    ls.fade_in_active = false;
    for (server.layer_surfaces.items, 0..) |item, i| {
        if (item == ls) {
            _ = server.layer_surfaces.orderedRemove(i);
            break;
        }
    }
    if (server.focused_layer == ls.layer_surface) {
        server.focused_layer = null;
    }

    c.wl_list_remove(&ls.map.link);
    c.wl_list_remove(&ls.unmap.link);
    c.wl_list_remove(&ls.commit.link);
    c.wl_list_remove(&ls.destroy.link);
    c.wl_list_remove(&ls.new_popup.link);
    allocator.destroy(ls);

    if (!server.shutting_down) {
        server.arrangeTiling();
        server.updateLayerFocus();
    }
}

fn handleNewXdgDecoration(_: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const wlr_deco: *c.wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data.?));
    const deco = allocator.create(Decoration) catch return;
    deco.* = .{ .deco = wlr_deco };

    deco.request_mode.notify = handleDecorationRequestMode;
    c.wl_signal_add(&wlr_deco.events.request_mode, &deco.request_mode);

    deco.destroy.notify = handleDecorationDestroy;
    c.wl_signal_add(&wlr_deco.events.destroy, &deco.destroy);

    if (wlr_deco.toplevel != null and wlr_deco.toplevel.*.base != null and wlr_deco.toplevel.*.base.*.initialized) {
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(
            wlr_deco,
            c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE,
        );
    }
}

fn handleDecorationRequestMode(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const deco: *Decoration = @fieldParentPtr("request_mode", @as(*c.wl_listener, @ptrCast(listener)));
    if (deco.deco.toplevel != null and deco.deco.toplevel.*.base != null and deco.deco.toplevel.*.base.*.initialized) {
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(
            deco.deco,
            c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE,
        );
    }
}

fn handleDecorationDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const deco: *Decoration = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    c.wl_list_remove(&deco.request_mode.link);
    c.wl_list_remove(&deco.destroy.link);
    allocator.destroy(deco);
}

// --- Input handlers ---

fn applyKeyboardKeymap(cfg: *const Config, wlr_kb: *c.wlr_keyboard) void {
    const xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return;
    defer c.xkb_context_unref(xkb_ctx);

    var rules = c.struct_xkb_rule_names{
        .rules = null,
        .model = null,
        .layout = cfg.kbLayoutZ(),
        .variant = cfg.kbVariantZ(),
        .options = cfg.kbOptionsZ(),
    };
    const has_rules = rules.layout != null or rules.variant != null or rules.options != null;
    var keymap = c.xkb_keymap_new_from_names(
        xkb_ctx,
        if (has_rules) &rules else null,
        c.XKB_KEYMAP_COMPILE_NO_FLAGS,
    );
    if (keymap == null and has_rules) {
        std.log.warn("Invalid XKB config (layout='{s}', variant='{s}', options='{s}'); falling back to default keymap", .{
            cfg.kb_layout_buf[0..cfg.kb_layout_len],
            cfg.kb_variant_buf[0..cfg.kb_variant_len],
            cfg.kb_options_buf[0..cfg.kb_options_len],
        });
        keymap = c.xkb_keymap_new_from_names(xkb_ctx, null, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
    }
    if (keymap) |km| {
        _ = c.wlr_keyboard_set_keymap(wlr_kb, km);
        c.xkb_keymap_unref(km);
    }
}

fn handleNewInput(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_input", @as(*c.wl_listener, @ptrCast(listener)));
    const device: *c.wlr_input_device = @ptrCast(@alignCast(data.?));

    switch (device.type) {
        c.WLR_INPUT_DEVICE_KEYBOARD => {
            const wlr_kb = c.wlr_keyboard_from_input_device(device);
            const kb = allocator.create(Keyboard) catch @panic("OOM");
            kb.* = .{
                .server = server,
                .wlr_keyboard = wlr_kb,
            };

            applyKeyboardKeymap(&server.config, wlr_kb);
            c.wlr_keyboard_set_repeat_info(wlr_kb, 25, 600);

            kb.modifiers.notify = handleKeyboardModifiers;
            c.wl_signal_add(&wlr_kb.*.events.modifiers, &kb.modifiers);

            kb.key.notify = handleKeyboardKey;
            c.wl_signal_add(&wlr_kb.*.events.key, &kb.key);

            kb.destroy.notify = handleKeyboardDestroy;
            c.wl_signal_add(&device.events.destroy, &kb.destroy);

            c.wlr_seat_set_keyboard(server.seat, wlr_kb);
            server.keyboards.append(allocator, kb) catch @panic("OOM");
        },
        c.WLR_INPUT_DEVICE_POINTER => {
            c.wlr_cursor_attach_input_device(server.cursor, device);
            c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
        },
        else => {},
    }

    var caps: u32 = c.WL_SEAT_CAPABILITY_POINTER;
    if (server.keyboards.items.len > 0) {
        caps |= c.WL_SEAT_CAPABILITY_KEYBOARD;
    }
    c.wlr_seat_set_capabilities(server.seat, caps);
}

fn handleKeyboardModifiers(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const kb: *Keyboard = @fieldParentPtr("modifiers", @as(*c.wl_listener, @ptrCast(listener)));
    if (kb.server.lock.locked) return;
    c.wlr_seat_set_keyboard(kb.server.seat, kb.wlr_keyboard);
    c.wlr_seat_keyboard_notify_modifiers(kb.server.seat, &kb.wlr_keyboard.modifiers);
}

fn handleLockKey(server: *Server, sym: c.xkb_keysym_t, mods: u32) void {
    var box: c.wlr_box = undefined;
    c.wlr_output_layout_get_box(server.output_layout, null, &box);

    if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
        server.lock.pw_buf[server.lock.pw_len] = 0;
        const ok = c.pwm_verify_password(@ptrCast(&server.lock.pw_buf));
        @memset(&server.lock.pw_buf, 0);
        server.lock.pw_len = 0;
        if (ok) {
            server.exitLockscreen();
        } else {
            const now_ns = nowNs();
            server.lock.error_until_ns = now_ns + 700 * 1_000_000;
            if (box.width > 0 and box.height > 0) server.lock.layout(box);
            server.lock.applyColors(now_ns);
            server.scheduleAllOutputs();
        }
        return;
    }

    if (sym == c.XKB_KEY_Escape or ((mods & c.WLR_MODIFIER_CTRL) != 0 and (sym == c.XKB_KEY_u or sym == c.XKB_KEY_U))) {
        @memset(&server.lock.pw_buf, 0);
        server.lock.pw_len = 0;
        server.lock.error_until_ns = 0;
        if (box.width > 0 and box.height > 0) server.lock.layout(box);
        server.lock.applyColors(nowNs());
        return;
    }

    if (sym == c.XKB_KEY_BackSpace) {
        if (server.lock.pw_len > 0) {
            // Step back across UTF-8 continuation bytes (10xxxxxx)
            server.lock.pw_len -= 1;
            while (server.lock.pw_len > 0 and (server.lock.pw_buf[server.lock.pw_len] & 0xC0) == 0x80) {
                server.lock.pw_len -= 1;
            }
            server.lock.pw_buf[server.lock.pw_len] = 0;
            if (box.width > 0 and box.height > 0) server.lock.layout(box);
            server.lock.applyColors(nowNs());
        }
        return;
    }

    var utf8: [8]u8 = undefined;
    const n = c.xkb_keysym_to_utf8(sym, &utf8, utf8.len);
    if (n > 1) {
        const bytes_len: usize = @intCast(n - 1);
        if (utf8[0] >= 0x20 and server.lock.pw_len + bytes_len < server.lock.pw_buf.len - 1) {
            @memcpy(server.lock.pw_buf[server.lock.pw_len .. server.lock.pw_len + bytes_len], utf8[0..bytes_len]);
            server.lock.pw_len += bytes_len;
            server.lock.error_until_ns = 0;
            if (box.width > 0 and box.height > 0) server.lock.layout(box);
            server.lock.applyColors(nowNs());
        }
    }
}

fn executeBind(server: *Server, bind: *const Keybind) void {
    switch (bind.action) {
        .exec => {
            if (bind.arg_len > 0) {
                spawnUserCommand(&.{ "/bin/sh", "-c", bind.argZ() });
            }
        },
        .close => {
            if (server.focused) |t| {
                t.sendClose();
            }
        },
        .fullscreen => server.toggleFullscreen(),
        .floating => server.toggleFloating(),
        .cycle_mode => server.cycleWorkspaceMode(),
        .set_mode => server.setWorkspaceMode(server.active_ws, bind.target_mode),
        .canvas_center => server.centerCanvas(),
        .canvas_zoom_in => server.zoomCanvasStep(1.25),
        .canvas_zoom_out => server.zoomCanvasStep(0.80),
        .canvas_zoom_reset => server.resetCanvasZoom(),
        .canvas_overview => server.toggleCanvasOverview(),
        .canvas_shader_toggle => server.toggleCanvasShader(),
        .toggle_layout => server.toggleLayout(),
        .split_h => {
            server.i3_next_split = .horizontal;
            std.log.info("i3 next split: horizontal", .{});
        },
        .split_v => {
            server.i3_next_split = .vertical;
            std.log.info("i3 next split: vertical", .{});
        },
        .toggle_split => server.i3ToggleSplit(),
        .focus_next => server.cycleFocus(1),
        .focus_prev => server.cycleFocus(-1),
        .focus_left => server.focusDirection(.left),
        .focus_right => server.focusDirection(.right),
        .focus_up => server.focusDirection(.up),
        .focus_down => server.focusDirection(.down),
        .workspace => server.switchWorkspace(bind.ws_index),
        .move_to_workspace => server.moveFocusedToWorkspace(bind.ws_index),
        .next_layout => server.switchKeyboardLayout(),
        .lock => server.enterLockscreen(),
        .reload => server.reloadConfig(),
        .exit => c.wl_display_terminate(server.wl_display),
    }
}

fn matchKeybind(
    server: *Server,
    wlr_kb: *c.wlr_keyboard,
    keycode: c.xkb_keycode_t,
    state_syms: [*c]const c.xkb_keysym_t,
    state_nsyms: c_int,
    active_mods: u32,
    only_next_layout: bool,
) ?*const Keybind {
    // Collect layout-independent base keysyms (level 0 across all configured XKB groups)
    // plus active state keysyms (for media/shifted keys) so binds work on any language layout.
    var cand_buf: [16]c.xkb_keysym_t = undefined;
    var cand_len: usize = 0;

    if (wlr_kb.keymap) |km| {
        const num_layouts = c.xkb_keymap_num_layouts(km);
        var layout_idx: c.xkb_layout_index_t = 0;
        while (layout_idx < num_layouts) : (layout_idx += 1) {
            var level_syms: [*c]const c.xkb_keysym_t = undefined;
            const n = c.xkb_keymap_key_get_syms_by_level(km, keycode, layout_idx, 0, &level_syms);
            var si: usize = 0;
            while (si < @as(usize, @intCast(n))) : (si += 1) {
                if (cand_len < cand_buf.len) {
                    cand_buf[cand_len] = c.xkb_keysym_to_lower(level_syms[si]);
                    cand_len += 1;
                }
            }
        }
    }

    var si: usize = 0;
    while (si < @as(usize, @intCast(state_nsyms))) : (si += 1) {
        if (cand_len < cand_buf.len) {
            cand_buf[cand_len] = c.xkb_keysym_to_lower(state_syms[si]);
            cand_len += 1;
        }
    }

    const binds = server.config.binds[0..server.config.bind_count];
    for (binds) |*b| {
        if (only_next_layout and b.action != .next_layout) continue;
        if (active_mods != b.effectiveMods(server.mod_mask)) continue;
        for (cand_buf[0..cand_len]) |sym| {
            if (sym == b.sym) return b;
        }
    }
    return null;
}

fn handleKeyboardKey(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const kb: *Keyboard = @fieldParentPtr("key", @as(*c.wl_listener, @ptrCast(listener)));
    const event: *c.wlr_keyboard_key_event = @ptrCast(@alignCast(data.?));
    const server = kb.server;

    const keycode = event.keycode + 8;
    var syms: [*c]const c.xkb_keysym_t = undefined;
    const nsyms = c.xkb_state_key_get_syms(kb.wlr_keyboard.xkb_state, keycode, &syms);
    const mods = c.wlr_keyboard_get_modifiers(kb.wlr_keyboard);
    const bind_mod_mask: u32 = c.WLR_MODIFIER_SHIFT | c.WLR_MODIFIER_CTRL | c.WLR_MODIFIER_ALT | c.WLR_MODIFIER_LOGO;
    const active_mods = mods & bind_mod_mask;

    // Always allow Ctrl+Alt+F1..F12 VT switching on real DRM/KMS hardware
    if (event.state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        var vi: usize = 0;
        while (vi < @as(usize, @intCast(nsyms))) : (vi += 1) {
            const s = syms[vi];
            if (s >= c.XKB_KEY_XF86Switch_VT_1 and s <= c.XKB_KEY_XF86Switch_VT_12) {
                if (server.session) |sess| {
                    const vt: c_uint = @intCast(s - c.XKB_KEY_XF86Switch_VT_1 + 1);
                    _ = c.wlr_session_change_vt(sess, vt);
                }
                return;
            }
        }
    }

    // While locked, never forward any keys to client applications (allow next_layout bind for password entry)
    if (server.lock.locked) {
        if (event.state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            if (matchKeybind(server, kb.wlr_keyboard, keycode, syms, nsyms, active_mods, true)) |b| {
                executeBind(server, b);
                return;
            }
            var i: usize = 0;
            while (i < @as(usize, @intCast(nsyms))) : (i += 1) {
                handleLockKey(server, syms[i], mods);
            }
        }
        return;
    }

    var handled = false;
    if (event.state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        if (matchKeybind(server, kb.wlr_keyboard, keycode, syms, nsyms, active_mods, false)) |b| {
            executeBind(server, b);
            kb.suppressKey(event.keycode);
            handled = true;
        } else if (event.keycode >= c.KEY_1 and event.keycode <= c.KEY_9) {
            // Built-in workspace fallback if Mod+1..9 / Mod+Shift+1..9 wasn't overridden in config
            const ws: usize = @intCast(event.keycode - c.KEY_1);
            if (active_mods == server.mod_mask) {
                server.switchWorkspace(ws);
                kb.suppressKey(event.keycode);
                handled = true;
            } else if (active_mods == (server.mod_mask | c.WLR_MODIFIER_SHIFT)) {
                server.moveFocusedToWorkspace(ws);
                kb.suppressKey(event.keycode);
                handled = true;
            }
        }
    } else if (event.state == c.WL_KEYBOARD_KEY_STATE_RELEASED) {
        if (kb.consumeSuppressedRelease(event.keycode)) {
            handled = true;
        }
    }

    if (!handled) {
        c.wlr_seat_set_keyboard(server.seat, kb.wlr_keyboard);
        c.wlr_seat_keyboard_notify_key(server.seat, event.time_msec, event.keycode, event.state);
    }
}

fn handleKeyboardDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const kb: *Keyboard = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    for (kb.server.keyboards.items, 0..) |item, i| {
        if (item == kb) {
            _ = kb.server.keyboards.swapRemove(i);
            break;
        }
    }
    c.wl_list_remove(&kb.modifiers.link);
    c.wl_list_remove(&kb.key.link);
    c.wl_list_remove(&kb.destroy.link);
    allocator.destroy(kb);
}

// --- Cursor & Seat handlers ---

fn handleCursorMotion(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_motion", @as(*c.wl_listener, @ptrCast(listener)));
    const event: *c.wlr_pointer_motion_event = @ptrCast(@alignCast(data.?));

    // Always forward raw relative motion (essential for TF2 & 3D FPS games)
    c.wlr_relative_pointer_manager_v1_send_relative_motion(
        server.relative_pointer_mgr,
        server.seat,
        @as(u64, event.time_msec) * 1000,
        event.delta_x,
        event.delta_y,
        event.unaccel_dx,
        event.unaccel_dy,
    );

    var dx = event.delta_x;
    var dy = event.delta_y;

    if (server.active_constraint) |constraint| {
        if (!server.lock.locked and server.grab.mode == .none) {
            if (constraint.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED) {
                // Locked FPS camera: keep cursor stationary while game receives infinite relative deltas
                return;
            }
            // Confined pointer (menus/RTS/MOBA): keep cursor strictly inside constraint region
            for (server.toplevels.items) |t| {
                if (t.mapped and t.wlrSurface() == constraint.surface) {
                    const geo = t.surfaceGeometry();
                    const origin_x: f64 = @floatFromInt(t.vis_x + t.cur_bw - geo.x);
                    const origin_y: f64 = @floatFromInt(t.vis_y + t.cur_bw - geo.y);
                    const sx = server.cursor.x - origin_x;
                    const sy = server.cursor.y - origin_y;
                    var confined_x: f64 = 0;
                    var confined_y: f64 = 0;
                    if (c.wlr_region_confine(&constraint.region, sx, sy, sx + dx, sy + dy, &confined_x, &confined_y)) {
                        dx = confined_x - sx;
                        dy = confined_y - sy;
                    }
                    break;
                }
            }
        }
    }

    c.wlr_cursor_move(server.cursor, &event.pointer.*.base, dx, dy);
    server.processCursorMotion(event.time_msec);
}

fn handleCursorMotionAbsolute(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_motion_absolute", @as(*c.wl_listener, @ptrCast(listener)));
    const event: *c.wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data.?));
    c.wlr_cursor_warp_absolute(server.cursor, &event.pointer.*.base, event.x, event.y);
    server.processCursorMotion(event.time_msec);
}

fn handleExtWorkspaceCommit(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("ext_workspace_commit", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    const event: *c.wlr_ext_workspace_v1_commit_event = @ptrCast(@alignCast(data.?));
    const head = event.requests orelse return;

    var cur = head.*.next;
    while (cur != head) : (cur = cur.*.next) {
        const req: *c.wlr_ext_workspace_v1_request = @fieldParentPtr("link", @as(*c.wl_list, @ptrCast(cur)));
        if (req.type == c.WLR_EXT_WORKSPACE_V1_REQUEST_ACTIVATE) {
            if (req.unnamed_0.activate.workspace) |ws_handle| {
                const raw = @intFromPtr(ws_handle.*.data);
                if (raw >= 1 and raw <= num_workspaces) {
                    server.switchWorkspace(raw - 1);
                }
            }
        }
    }
}

fn handleRequestActivate(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("request_activate", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    const event: *c.wlr_xdg_activation_v1_request_activate_event = @ptrCast(@alignCast(data.?));
    const xdg_surface = c.wlr_xdg_surface_try_from_wlr_surface(event.surface) orelse return;
    if (xdg_surface.*.role != c.WLR_XDG_SURFACE_ROLE_TOPLEVEL) return;

    for (server.toplevels.items) |t| {
        if (t.mapped and t.xdgBase() == xdg_surface) {
            if (t.workspace != server.active_ws) {
                server.switchWorkspace(t.workspace);
            }
            server.focusToplevel(t);
            break;
        }
    }
}

fn handleCursorButton(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_button", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    const event: *c.wlr_pointer_button_event = @ptrCast(@alignCast(data.?));

    if (event.state == c.WL_POINTER_BUTTON_STATE_RELEASED and server.grab.mode != .none) {
        const was_pan = (server.grab.mode == .pan_canvas);
        server.grab = .{};
        if (was_pan) {
            c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
        }
        server.processCursorMotion(event.time_msec);
        return;
    }

    if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
        const mods: u32 = if (c.wlr_seat_get_keyboard(server.seat)) |kb| c.wlr_keyboard_get_modifiers(kb) else 0;
        const mod_held = (mods & server.mod_mask) != 0;
        const ws = server.active_ws;
        const ws_mode = server.ws_mode[ws];

        // Mod + Middle Drag anywhere in Canvas mode pans the infinite 2D canvas
        if (ws_mode == .canvas and mod_held and event.button == c.BTN_MIDDLE) {
            server.ws_cam_anim_active[ws] = false;
            server.grab = .{
                .mode = .pan_canvas,
                .start_cursor_x = server.cursor.x,
                .start_cursor_y = server.cursor.y,
                .start_cam_x = server.ws_cam_x[ws],
                .start_cam_y = server.ws_cam_y[ws],
            };
            c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "grabbing");
            return;
        }

        var surface: ?*c.wlr_surface = null;
        var sx: f64 = 0;
        var sy: f64 = 0;
        if (server.toplevelAt(server.cursor.x, server.cursor.y, &surface, &sx, &sy)) |t| {
            if (t.workspace == ws) {
                server.focusToplevel(t);

                // Mod + Left Drag moves, Mod + Right Drag resizes in floating/canvas mode (or floating windows in tiling)
                const draggable = !t.fullscreen and (ws_mode != .tiling or t.floating);
                if (draggable and mod_held) {
                    const start_x = if (ws_mode == .canvas) t.canvas_x else t.float_x;
                    const start_y = if (ws_mode == .canvas) t.canvas_y else t.float_y;
                    const start_w = if (ws_mode == .canvas) t.canvas_w else t.float_w;
                    const start_h = if (ws_mode == .canvas) t.canvas_h else t.float_h;
                    if (event.button == c.BTN_LEFT) {
                        server.grab = .{
                            .mode = .move,
                            .toplevel = t,
                            .start_cursor_x = server.cursor.x,
                            .start_cursor_y = server.cursor.y,
                            .start_x = start_x,
                            .start_y = start_y,
                            .start_w = start_w,
                            .start_h = start_h,
                        };
                        return;
                    } else if (event.button == c.BTN_RIGHT) {
                        server.grab = .{
                            .mode = .resize,
                            .toplevel = t,
                            .start_cursor_x = server.cursor.x,
                            .start_cursor_y = server.cursor.y,
                            .start_x = start_x,
                            .start_y = start_y,
                            .start_w = start_w,
                            .start_h = start_h,
                        };
                        return;
                    }
                }
            }
        } else if (surface) |s| {
            if (c.wlr_layer_surface_v1_try_from_wlr_surface(s)) |ls| {
                if (ls.*.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND) {
                    server.focusLayerSurface(ls);
                }
            }
        } else if (ws_mode == .canvas and mod_held and event.button == c.BTN_LEFT) {
            // Mod + Left Drag on empty canvas background also pans the infinite 2D canvas
            server.ws_cam_anim_active[ws] = false;
            server.grab = .{
                .mode = .pan_canvas,
                .start_cursor_x = server.cursor.x,
                .start_cursor_y = server.cursor.y,
                .start_cam_x = server.ws_cam_x[ws],
                .start_cam_y = server.ws_cam_y[ws],
            };
            c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "grabbing");
            return;
        }

        // Sync pointer enter/motion right before delivering click so stationary clicks after
        // canvas pan/zoom/raise always land on the exact widget under the cursor
        if (surface) |s| {
            c.wlr_seat_pointer_notify_enter(server.seat, s, sx, sy);
            c.wlr_seat_pointer_notify_motion(server.seat, event.time_msec, sx, sy);
        }
    }

    _ = c.wlr_seat_pointer_notify_button(server.seat, event.time_msec, event.button, event.state);
}

fn handleCursorAxis(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_axis", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    const event: *c.wlr_pointer_axis_event = @ptrCast(@alignCast(data.?));

    // Mod + Ctrl + Scroll zooms Canvas toward cursor; Mod + Scroll pans (Shift = horizontal)
    if (server.ws_mode[server.active_ws] == .canvas) {
        const mods: u32 = if (c.wlr_seat_get_keyboard(server.seat)) |kb| c.wlr_keyboard_get_modifiers(kb) else 0;
        if ((mods & server.mod_mask) != 0) {
            if ((mods & c.WLR_MODIFIER_CTRL) != 0) {
                const factor: f64 = if (event.delta < 0.0) 1.14 else (1.0 / 1.14);
                server.zoomCanvasAt(server.active_ws, factor, server.cursor.x, server.cursor.y, true);
                return;
            }
            const step = event.delta * 10.0;
            if (event.orientation == c.WL_POINTER_AXIS_HORIZONTAL_SCROLL or (mods & c.WLR_MODIFIER_SHIFT) != 0) {
                server.panCanvasBy(server.active_ws, step, 0.0);
            } else {
                server.panCanvasBy(server.active_ws, 0.0, step);
            }
            return;
        }
    }

    c.wlr_seat_pointer_notify_axis(
        server.seat,
        event.time_msec,
        event.orientation,
        event.delta,
        event.delta_discrete,
        event.source,
        event.relative_direction,
    );
}

fn handleCursorFrame(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_frame", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    c.wlr_seat_pointer_notify_frame(server.seat);
}

fn handleRequestCursor(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("request_cursor", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    const event: *c.wlr_seat_pointer_request_set_cursor_event = @ptrCast(@alignCast(data.?));
    if (server.seat.pointer_state.focused_client == event.seat_client) {
        c.wlr_cursor_set_surface(server.cursor, event.surface, event.hotspot_x, event.hotspot_y);
    }
}

fn handleRequestCursorShape(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("request_cursor_shape", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    const event: *c.wlr_cursor_shape_manager_v1_request_set_shape_event = @ptrCast(@alignCast(data.?));
    if (event.device_type != c.WLR_CURSOR_SHAPE_MANAGER_V1_DEVICE_TYPE_POINTER) return;
    if (server.seat.pointer_state.focused_client == event.seat_client) {
        c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, c.wlr_cursor_shape_v1_name(event.shape));
    }
}

fn handleRequestSetSelection(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("request_set_selection", @as(*c.wl_listener, @ptrCast(listener)));
    const event: *c.wlr_seat_request_set_selection_event = @ptrCast(@alignCast(data.?));
    c.wlr_seat_set_selection(server.seat, event.source, event.serial);
}

fn handleRequestSetPrimarySelection(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("request_set_primary_selection", @as(*c.wl_listener, @ptrCast(listener)));
    const event: *c.wlr_seat_request_set_primary_selection_event = @ptrCast(@alignCast(data.?));
    c.wlr_seat_set_primary_selection(server.seat, event.source, event.serial);
}

fn handleTermSignal(_: c_int, data: ?*anyopaque) callconv(.c) c_int {
    const wl_display: *c.wl_display = @ptrCast(@alignCast(data.?));
    c.wl_display_terminate(wl_display);
    return 0;
}

pub fn main() !void {
    defer if (build_options.leak_check) {
        const status = debug_gpa.deinit();
        std.log.info("DebugAllocator leak check: {s}", .{@tagName(status)});
    };

    const log_level: c.enum_wlr_log_importance = if (c.getenv("PORTABLEWM_DEBUG") != null)
        c.WLR_DEBUG
    else
        c.WLR_INFO;
    c.wlr_log_init(log_level, null);

    const is_nested = c.getenv("WAYLAND_DISPLAY") != null or c.getenv("DISPLAY") != null;
    if (c.getenv("WAYLAND_DISPLAY")) |host_wd| {
        std.log.info("Host WAYLAND_DISPLAY={s}", .{std.mem.span(host_wd)});
    } else {
        std.log.info("Host WAYLAND_DISPLAY is unset (bare-metal session)", .{});
    }

    // Keep SIGCHLD at SIG_DFL (required by Xwayland's xkbcomp waitpid); spawnUserCommand uses double-fork.

    const config = loadConfig();

    const wl_display = c.wl_display_create() orelse return error.DisplayCreateFailed;
    defer c.wl_display_destroy(wl_display);
    // 1 MB client socket buffer (prevents stalls under 1000Hz+ mouse & Vulkan frame bursts)
    c.wl_display_set_default_max_buffer_size(wl_display, 1024 * 1024);

    var session: ?*c.wlr_session = null;
    const backend = c.wlr_backend_autocreate(c.wl_display_get_event_loop(wl_display), &session) orelse
        return error.BackendCreateFailed;

    const renderer = c.fx_renderer_create(backend) orelse
        c.wlr_renderer_autocreate(backend) orelse
        return error.RendererCreateFailed;
    _ = c.wlr_renderer_init_wl_shm(renderer, wl_display);

    var linux_dmabuf: ?*c.wlr_linux_dmabuf_v1 = null;
    if (c.wlr_renderer_get_texture_formats(renderer, c.WLR_BUFFER_CAP_DMABUF) != null) {
        linux_dmabuf = c.wlr_linux_dmabuf_v1_create_with_renderer(wl_display, 4, renderer);
        if (c.wlr_renderer_get_drm_fd(renderer) >= 0) {
            _ = c.wlr_drm_create(wl_display, renderer);
        }
    }

    const wlr_alloc = c.wlr_allocator_autocreate(backend, renderer) orelse return error.AllocatorCreateFailed;

    const compositor = c.wlr_compositor_create(wl_display, 6, renderer) orelse return error.CompositorCreateFailed;
    _ = c.wlr_subcompositor_create(wl_display);
    _ = c.wlr_data_device_manager_create(wl_display);
    _ = c.wlr_primary_selection_v1_device_manager_create(wl_display);
    _ = c.wlr_data_control_manager_v1_create(wl_display);
    _ = c.wlr_ext_data_control_manager_v1_create(wl_display, 1);
    _ = c.wlr_screencopy_manager_v1_create(wl_display);
    _ = c.wlr_export_dmabuf_manager_v1_create(wl_display);
    _ = c.wlr_viewporter_create(wl_display);
    _ = c.wlr_fractional_scale_manager_v1_create(wl_display, 1);
    _ = c.wlr_single_pixel_buffer_manager_v1_create(wl_display);
    _ = c.wlr_alpha_modifier_v1_create(wl_display);
    _ = c.wlr_color_representation_manager_v1_create_with_renderer(wl_display, 1, renderer);
    _ = c.wlr_fixes_create(wl_display, 1);
    _ = c.wlr_presentation_create(wl_display, backend, 2);

    const drm_fd = c.wlr_renderer_get_drm_fd(renderer);
    if (config.explicit_sync and renderer.*.features.timeline and backend.*.features.timeline and drm_fd >= 0) {
        _ = c.wlr_linux_drm_syncobj_manager_v1_create(wl_display, 1, drm_fd);
        std.log.info("Explicit sync (linux-drm-syncobj-v1) enabled (drm_fd={d})", .{drm_fd});
    } else {
        std.log.info("Explicit sync disabled/unavailable (config={}, renderer_timeline={}, backend_timeline={}, drm_fd={d})", .{
            config.explicit_sync,
            renderer.*.features.timeline,
            backend.*.features.timeline,
            drm_fd,
        });
    }

    const tearing_mgr = c.wlr_tearing_control_manager_v1_create(wl_display, 1) orelse return error.TearingMgrFailed;
    const relative_pointer_mgr = c.wlr_relative_pointer_manager_v1_create(wl_display) orelse return error.RelativePointerFailed;
    const pointer_constraints = c.wlr_pointer_constraints_v1_create(wl_display) orelse return error.PointerConstraintsFailed;

    var xwayland: ?*c.wlr_xwayland = null;
    if (config.xwayland) {
        xwayland = c.wlr_xwayland_create(wl_display, compositor, true);
        if (xwayland == null) {
            std.log.warn("XWayland failed to initialize (is xorg-xwayland installed?)", .{});
        }
    }

    const output_layout = c.wlr_output_layout_create(wl_display) orelse return error.OutputLayoutCreateFailed;
    _ = c.wlr_xdg_output_manager_v1_create(wl_display, output_layout);
    const scene = c.wlr_scene_create() orelse return error.SceneCreateFailed;
    if (linux_dmabuf) |dmabuf| {
        c.wlr_scene_set_linux_dmabuf_v1(scene, dmabuf);
    }
    const scene_layout = c.wlr_scene_attach_output_layout(scene, output_layout) orelse return error.SceneLayoutCreateFailed;

    const bg_rect = c.wlr_scene_rect_create(&scene.*.tree, 1280, 720, &config.background_color) orelse return error.SceneRectFailed;
    const wallpaper_node = c.wlr_scene_buffer_create(&scene.*.tree, null) orelse return error.SceneBufferFailed;
    c.wlr_scene_buffer_set_filter_mode(wallpaper_node, c.WLR_SCALE_FILTER_BILINEAR);
    c.wlr_scene_node_place_above(&wallpaper_node.*.node, &bg_rect.*.node);
    c.wlr_scene_node_set_enabled(&wallpaper_node.*.node, false);

    const canvas_shader = c.pwm_canvas_shader_create() orelse return error.CanvasShaderFailed;
    const canvas_shader_node = c.wlr_scene_buffer_create(&scene.*.tree, null) orelse return error.SceneBufferFailed;
    c.wlr_scene_buffer_set_filter_mode(canvas_shader_node, c.WLR_SCALE_FILTER_BILINEAR);
    c.wlr_scene_node_place_above(&canvas_shader_node.*.node, &wallpaper_node.*.node);
    c.wlr_scene_node_set_enabled(&canvas_shader_node.*.node, false);

    // Ordered scene layers (bottom to top, matching wlr-layer-shell spec)
    const layer_bg = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_bottom = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_tiled = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_floating = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_fade = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_top = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_fullscreen = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_overlay = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;
    const layer_lock = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.SceneTreeFailed;

    const lock_state = try LockState.init(layer_lock);

    const xdg_shell = c.wlr_xdg_shell_create(wl_display, 6) orelse return error.XdgShellCreateFailed;
    const xdg_decoration_mgr = c.wlr_xdg_decoration_manager_v1_create(wl_display) orelse return error.XdgDecorationCreateFailed;
    const xdg_activation = c.wlr_xdg_activation_v1_create(wl_display) orelse return error.XdgActivationCreateFailed;
    const layer_shell = c.wlr_layer_shell_v1_create(wl_display, 4) orelse return error.LayerShellCreateFailed;

    const ext_workspace_mgr = c.wlr_ext_workspace_manager_v1_create(wl_display, 1) orelse return error.ExtWorkspaceMgrFailed;
    const foreign_toplevel_mgr = c.wlr_foreign_toplevel_manager_v1_create(wl_display) orelse return error.ForeignToplevelMgrFailed;
    const ext_workspace_group = c.wlr_ext_workspace_group_handle_v1_create(ext_workspace_mgr, 0) orelse return error.ExtWorkspaceGroupFailed;
    const ws_names = [num_workspaces][*:0]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9" };
    var ext_workspaces: [num_workspaces]*c.wlr_ext_workspace_handle_v1 = undefined;
    for (0..num_workspaces) |wi| {
        const h = c.wlr_ext_workspace_handle_v1_create(
            ext_workspace_mgr,
            ws_names[wi],
            c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ACTIVATE,
        ) orelse return error.ExtWorkspaceHandleFailed;
        c.wlr_ext_workspace_handle_v1_set_name(h, ws_names[wi]);
        c.wlr_ext_workspace_handle_v1_set_group(h, ext_workspace_group);
        var coord: u32 = @intCast(wi);
        c.wlr_ext_workspace_handle_v1_set_coordinates(h, &coord, 1);
        h.*.data = @ptrFromInt(wi + 1);
        ext_workspaces[wi] = h;
    }

    const cursor = c.wlr_cursor_create() orelse return error.CursorCreateFailed;
    c.wlr_cursor_attach_output_layout(cursor, output_layout);

    var cursor_size: u32 = 24;
    if (c.getenv("XCURSOR_SIZE")) |sz_ptr| {
        if (std.fmt.parseInt(u32, std.mem.span(sz_ptr), 10)) |sz| {
            if (sz >= 8 and sz <= 128) cursor_size = sz;
        } else |_| {}
    }

    var cursor_mgr = c.wlr_xcursor_manager_create(null, cursor_size) orelse return error.CursorMgrCreateFailed;
    _ = c.wlr_xcursor_manager_load(cursor_mgr, 1.0);
    if (c.wlr_xcursor_manager_get_xcursor(cursor_mgr, "default", 1.0) == null and
        c.wlr_xcursor_manager_get_xcursor(cursor_mgr, "left_ptr", 1.0) == null)
    {
        std.log.warn("Default xcursor theme not found, falling back to Adwaita", .{});
        c.wlr_xcursor_manager_destroy(cursor_mgr);
        cursor_mgr = c.wlr_xcursor_manager_create("Adwaita", cursor_size) orelse return error.CursorMgrCreateFailed;
        _ = c.wlr_xcursor_manager_load(cursor_mgr, 1.0);
    }
    const xcursor_ok = c.wlr_xcursor_manager_get_xcursor(cursor_mgr, "default", 1.0) != null;
    std.log.info("Cursor theme ready: ok={}, size={d}", .{ xcursor_ok, cursor_size });

    const cursor_shape_mgr = c.wlr_cursor_shape_manager_v1_create(wl_display, 1) orelse return error.CursorShapeMgrFailed;

    const seat = c.wlr_seat_create(wl_display, "seat0") orelse return error.SeatCreateFailed;

    var mod_mask: u32 = c.WLR_MODIFIER_LOGO;
    if (c.getenv("PORTABLEWM_MOD")) |mod_env| {
        if (std.mem.eql(u8, std.mem.span(mod_env), "alt")) {
            mod_mask = c.WLR_MODIFIER_ALT;
        }
    }

    var server = Server{
        .wl_display = wl_display,
        .backend = backend,
        .session = session,
        .renderer = renderer,
        .wlr_allocator = wlr_alloc,
        .scene = scene,
        .output_layout = output_layout,
        .scene_layout = scene_layout,
        .bg_rect = bg_rect,
        .wallpaper_node = wallpaper_node,
        .canvas_shader = canvas_shader,
        .canvas_shader_node = canvas_shader_node,
        .layer_bg = layer_bg,
        .layer_bottom = layer_bottom,
        .layer_tiled = layer_tiled,
        .layer_floating = layer_floating,
        .layer_top = layer_top,
        .layer_fullscreen = layer_fullscreen,
        .layer_fade = layer_fade,
        .layer_overlay = layer_overlay,
        .layer_lock = layer_lock,
        .xdg_shell = xdg_shell,
        .xdg_decoration_mgr = xdg_decoration_mgr,
        .xdg_activation = xdg_activation,
        .layer_shell = layer_shell,
        .ext_workspace_mgr = ext_workspace_mgr,
        .ext_workspace_group = ext_workspace_group,
        .ext_workspaces = ext_workspaces,
        .foreign_toplevel_mgr = foreign_toplevel_mgr,
        .tearing_mgr = tearing_mgr,
        .relative_pointer_mgr = relative_pointer_mgr,
        .pointer_constraints = pointer_constraints,
        .xwayland = xwayland,
        .drm_fd = drm_fd,
        .cursor = cursor,
        .cursor_mgr = cursor_mgr,
        .cursor_shape_mgr = cursor_shape_mgr,
        .seat = seat,
        .config = config,
        .layout_mode = config.layout,
        .ws_mode = @splat(config.window_mode),
        .ws_cam_zoom = @splat(config.canvas_zoom),
        .ws_cam_start_zoom = @splat(config.canvas_zoom),
        .ws_cam_target_zoom = @splat(config.canvas_zoom),
        .mod_mask = mod_mask,
        .lock = lock_state,
    };
    defer server.outputs.deinit(allocator);
    defer server.toplevels.deinit(allocator);
    defer server.layer_surfaces.deinit(allocator);
    defer server.keyboards.deinit(allocator);
    defer {
        for (server.i3_roots) |root| Server.i3FreeTree(root);
    }
    defer {
        for (server.ghosts.items) |g| g.deinit();
        server.ghosts.deinit(allocator);
    }
    defer {
        for (server.layer_fades.items) |lf| lf.deinit();
        server.layer_fades.deinit(allocator);
    }
    defer {
        for (server.tearing_controllers.items) |tc| tc.deinit();
        server.tearing_controllers.deinit(allocator);
    }
    defer {
        for (server.pointer_constraint_items.items) |pc| pc.deinit();
        server.pointer_constraint_items.deinit(allocator);
    }
    defer {
        for (server.xwayland_unmanaged.items) |u| u.deinit();
        server.xwayland_unmanaged.deinit(allocator);
    }

    server.applyWallpaper();
    server.applyCanvasShader();
    server.syncExtWorkspaces();

    server.new_output.notify = handleNewOutput;
    c.wl_signal_add(&backend.*.events.new_output, &server.new_output);

    server.new_input.notify = handleNewInput;
    c.wl_signal_add(&backend.*.events.new_input, &server.new_input);

    server.renderer_lost.notify = handleRendererLost;
    c.wl_signal_add(&renderer.*.events.lost, &server.renderer_lost);

    server.tearing_new_object.notify = handleTearingNewObject;
    c.wl_signal_add(&tearing_mgr.*.events.new_object, &server.tearing_new_object);

    server.new_pointer_constraint.notify = handleNewPointerConstraint;
    c.wl_signal_add(&pointer_constraints.*.events.new_constraint, &server.new_pointer_constraint);

    if (xwayland) |xw| {
        server.xwayland_ready.notify = handleXWaylandReady;
        c.wl_signal_add(&xw.events.ready, &server.xwayland_ready);
        server.xwayland_new_surface.notify = handleNewXWaylandSurface;
        c.wl_signal_add(&xw.events.new_surface, &server.xwayland_new_surface);
    }

    server.new_xdg_toplevel.notify = handleNewXdgToplevel;
    c.wl_signal_add(&xdg_shell.*.events.new_toplevel, &server.new_xdg_toplevel);

    server.new_xdg_popup.notify = handleNewXdgPopup;
    c.wl_signal_add(&xdg_shell.*.events.new_popup, &server.new_xdg_popup);

    server.new_xdg_decoration.notify = handleNewXdgDecoration;
    c.wl_signal_add(&xdg_decoration_mgr.*.events.new_toplevel_decoration, &server.new_xdg_decoration);

    server.new_layer_surface.notify = handleNewLayerSurface;
    c.wl_signal_add(&layer_shell.*.events.new_surface, &server.new_layer_surface);

    server.request_activate.notify = handleRequestActivate;
    c.wl_signal_add(&xdg_activation.*.events.request_activate, &server.request_activate);

    server.ext_workspace_commit.notify = handleExtWorkspaceCommit;
    c.wl_signal_add(&ext_workspace_mgr.*.events.commit, &server.ext_workspace_commit);

    server.cursor_motion.notify = handleCursorMotion;
    c.wl_signal_add(&cursor.*.events.motion, &server.cursor_motion);

    server.cursor_motion_absolute.notify = handleCursorMotionAbsolute;
    c.wl_signal_add(&cursor.*.events.motion_absolute, &server.cursor_motion_absolute);

    server.cursor_button.notify = handleCursorButton;
    c.wl_signal_add(&cursor.*.events.button, &server.cursor_button);

    server.cursor_axis.notify = handleCursorAxis;
    c.wl_signal_add(&cursor.*.events.axis, &server.cursor_axis);

    server.cursor_frame.notify = handleCursorFrame;
    c.wl_signal_add(&cursor.*.events.frame, &server.cursor_frame);

    server.request_cursor.notify = handleRequestCursor;
    c.wl_signal_add(&seat.*.events.request_set_cursor, &server.request_cursor);

    server.request_cursor_shape.notify = handleRequestCursorShape;
    c.wl_signal_add(&cursor_shape_mgr.*.events.request_set_shape, &server.request_cursor_shape);

    server.request_set_selection.notify = handleRequestSetSelection;
    c.wl_signal_add(&seat.*.events.request_set_selection, &server.request_set_selection);

    server.request_set_primary_selection.notify = handleRequestSetPrimarySelection;
    c.wl_signal_add(&seat.*.events.request_set_primary_selection, &server.request_set_primary_selection);

    defer {
        c.wl_list_remove(&server.new_output.link);
        c.wl_list_remove(&server.new_input.link);
        c.wl_list_remove(&server.renderer_lost.link);
        c.wl_list_remove(&server.tearing_new_object.link);
        c.wl_list_remove(&server.new_pointer_constraint.link);
        if (server.xwayland) |xw| {
            c.wl_list_remove(&server.xwayland_ready.link);
            c.wl_list_remove(&server.xwayland_new_surface.link);
            server.shutting_down = true;
            c.wlr_xwayland_destroy(xw);
            server.xwayland = null;
        }
        c.wl_list_remove(&server.new_xdg_toplevel.link);
        c.wl_list_remove(&server.new_xdg_popup.link);
        c.wl_list_remove(&server.new_xdg_decoration.link);
        c.wl_list_remove(&server.new_layer_surface.link);
        c.wl_list_remove(&server.request_activate.link);
        c.wl_list_remove(&server.ext_workspace_commit.link);
        c.wl_list_remove(&server.cursor_motion.link);
        c.wl_list_remove(&server.cursor_motion_absolute.link);
        c.wl_list_remove(&server.cursor_button.link);
        c.wl_list_remove(&server.cursor_axis.link);
        c.wl_list_remove(&server.cursor_frame.link);
        c.wl_list_remove(&server.request_cursor.link);
        c.wl_list_remove(&server.request_cursor_shape.link);
        c.wl_list_remove(&server.request_set_selection.link);
        c.wl_list_remove(&server.request_set_primary_selection.link);
        server.shutting_down = true;
        c.wl_display_destroy_clients(wl_display);
        for (server.ghosts.items) |g| g.deinit();
        server.ghosts.clearRetainingCapacity();
        for (server.layer_fades.items) |lf| lf.deinit();
        server.layer_fades.clearRetainingCapacity();
        c.wlr_scene_buffer_set_buffer(server.canvas_shader_node, null);
        c.pwm_canvas_shader_destroy(server.canvas_shader, renderer);
        c.wlr_scene_node_destroy(&scene.*.tree.node);
        c.wlr_xcursor_manager_destroy(cursor_mgr);
        c.wlr_cursor_destroy(cursor);
        c.wlr_allocator_destroy(wlr_alloc);
        c.wlr_renderer_destroy(renderer);
        c.wlr_backend_destroy(backend);
    }

    const socket = c.wl_display_add_socket_auto(wl_display) orelse return error.SocketCreateFailed;
    if (!c.wlr_backend_start(backend)) {
        return error.BackendStartFailed;
    }

    // Point clients spawned by PortableWM at our Wayland + XWayland sockets
    _ = c.setenv("WAYLAND_DISPLAY", socket, 1);
    if (xwayland) |xw| {
        _ = c.setenv("DISPLAY", xw.display_name, 1);
        _ = c.setenv("GDK_BACKEND", "wayland,x11,*", 1);
        _ = c.setenv("QT_QPA_PLATFORM", "wayland;xcb", 1);
        // Do NOT force SDL_VIDEODRIVER=wayland so Steam / TF2 / Source / Proton games work cleanly!
        _ = c.unsetenv("SDL_VIDEODRIVER");
        std.log.info("PortableWM running on WAYLAND_DISPLAY={s} (XWayland DISPLAY={s})", .{
            std.mem.span(socket),
            std.mem.span(xw.display_name),
        });
    } else {
        _ = c.unsetenv("DISPLAY");
        _ = c.setenv("GDK_BACKEND", "wayland", 1);
        _ = c.setenv("QT_QPA_PLATFORM", "wayland", 1);
        _ = c.setenv("SDL_VIDEODRIVER", "wayland", 1);
        std.log.info("PortableWM running on WAYLAND_DISPLAY={s} (XWayland disabled)", .{std.mem.span(socket)});
    }
    _ = c.setenv("MOZ_ENABLE_WAYLAND", "1", 1);
    _ = c.setenv("ELECTRON_OZONE_PLATFORM_HINT", "wayland", 1);
    _ = c.setenv("OZONE_PLATFORM", "wayland", 1);

    if (c.getenv("XDG_CONFIG_HOME")) |cfg_dir| {
        std.log.info("Compositor XDG_CONFIG_HOME={s}", .{std.mem.span(cfg_dir)});
    }

    // On a real bare-metal session (not nested), advertise WAYLAND_DISPLAY & DISPLAY to D-Bus/systemd
    if (!is_nested) {
        if (xwayland != null) {
            spawnUserCommand(&.{
                "dbus-update-activation-environment",
                "--systemd",
                "WAYLAND_DISPLAY",
                "DISPLAY",
                "XDG_CURRENT_DESKTOP",
            });
        } else {
            spawnUserCommand(&.{
                "dbus-update-activation-environment",
                "--systemd",
                "WAYLAND_DISPLAY",
                "XDG_CURRENT_DESKTOP",
            });
        }
    }

    // Run autostart commands from config (exec / exec-once); fall back to kitty if none defined
    if (c.getenv("PORTABLEWM_NO_AUTOSTART") == null) {
        if (server.config.autostart_count > 0) {
            for (0..server.config.autostart_count) |ai| {
                const cmd_slice = server.config.autostart_bufs[ai][0..server.config.autostart_lens[ai]];
                std.log.info("Autostart [{d}]: {s}", .{ ai + 1, cmd_slice });
                spawnUserCommand(&.{ "/bin/sh", "-c", server.config.autostartCmdZ(ai) });
            }
        } else {
            spawnUserApp("kitty");
        }
    }

    const event_loop = c.wl_display_get_event_loop(wl_display);
    const sigint_src = c.wl_event_loop_add_signal(event_loop, c.SIGINT, handleTermSignal, wl_display);
    const sigterm_src = c.wl_event_loop_add_signal(event_loop, c.SIGTERM, handleTermSignal, wl_display);

    c.wl_display_run(wl_display);

    if (sigint_src) |s| _ = c.wl_event_source_remove(s);
    if (sigterm_src) |s| _ = c.wl_event_source_remove(s);
}
