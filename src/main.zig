const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");

var debug_gpa: if (build_options.leak_check) std.heap.DebugAllocator(.{}) else void =
    if (build_options.leak_check) .init else {};
const allocator: std.mem.Allocator = if (build_options.leak_check) debug_gpa.allocator() else std.heap.c_allocator;
const num_workspaces: usize = 9;

const LayoutMode = enum { dwindle, i3 };
const SplitDir = enum { horizontal, vertical };
const FocusDir = enum { left, right, up, down };

const BindAction = enum {
    exec,
    close,
    fullscreen,
    floating,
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
    adaptive_sync: bool = false,
    kb_layout_buf: [128]u8 = @splat(0),
    kb_layout_len: usize = 0,
    kb_variant_buf: [128]u8 = @splat(0),
    kb_variant_len: usize = 0,
    kb_options_buf: [256]u8 = @splat(0),
    kb_options_len: usize = 0,
    wallpaper_buf: [1024]u8 = undefined,
    wallpaper_len: usize = 0,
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

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, @intCast(ts.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.tv_nsec)), 1_000_000);
}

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
    else if (std.ascii.eqlIgnoreCase(trimmed, "equals"))
        "equal"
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
        if (c.getenv("HOME")) |home_ptr| {
            const home = std.mem.span(home_ptr);
            const s = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/.config/portablewm.conf", .{home}) catch {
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
        } else if (std.mem.eql(u8, key, "adaptive_sync")) {
            cfg.adaptive_sync = std.mem.eql(u8, val, "on") or
                std.mem.eql(u8, val, "true") or
                std.mem.eql(u8, val, "1");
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

    std.log.info("Loaded config {s}: layout={s}, gap={d}, border_width={d}, radius={d}, fade={d}ms, zoom={} ({d}ms), refresh_hz={d}, vrr={}, kb_layout='{s}', kb_options='{s}', binds={d}, autostart={d}", .{
        path_buf[0..path_len],
        @tagName(cfg.layout),
        cfg.gap,
        cfg.border_width,
        cfg.corner_radius,
        cfg.fade_duration_ms,
        cfg.zoom_animation,
        cfg.zoom_duration_ms,
        cfg.refresh_rate_hz,
        cfg.adaptive_sync,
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

    const impl = c.wlr_buffer_impl{
        .destroy = handleDestroy,
        .get_dmabuf = null,
        .get_shm = null,
        .begin_data_ptr_access = handleBeginDataPtrAccess,
        .end_data_ptr_access = handleEndDataPtrAccess,
    };

    fn create(data: [*]u8, width: i32, height: i32, stride: usize) *PixelBuffer {
        const pb = allocator.create(PixelBuffer) catch @panic("OOM");
        pb.* = .{
            .data = data,
            .stride = stride,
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
        format.* = c.DRM_FORMAT_XRGB8888;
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

fn setBufferCornerRadiusCb(scene_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *const CornerCtx = @ptrCast(@alignCast(user_data.?));
    if (ctx.radius <= 0 or ctx.win_w <= 0 or ctx.win_h <= 0) {
        c.wlr_scene_buffer_set_corner_radii(scene_buf, cornerRadiiAll(0));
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
        c.wlr_scene_buffer_set_corner_radii(scene_buf, cornerRadiiAll(0));
        return;
    }

    const max_r = @divTrunc(@min(buf_w, buf_h), 2);
    const r_i32 = @min(ctx.radius, max_r);
    if (r_i32 <= 0) {
        c.wlr_scene_buffer_set_corner_radii(scene_buf, cornerRadiiAll(0));
        return;
    }
    const r: u16 = @intCast(std.math.clamp(r_i32, 0, 65535));

    const tol: i32 = 2;
    const touches_left = bx <= ctx.win_x + tol;
    const touches_top = by <= ctx.win_y + tol;
    const touches_right = bx + buf_w >= ctx.win_x + ctx.win_w - tol;
    const touches_bottom = by + buf_h >= ctx.win_y + ctx.win_h - tol;

    c.wlr_scene_buffer_set_corner_radii(scene_buf, .{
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

    if (ctx.restore) {
        c.wlr_scene_buffer_set_dest_size(scene_buf, nat_w, nat_h);
    } else {
        const dw: c_int = @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(nat_w)) * ctx.scale_x))));
        const dh: c_int = @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(nat_h)) * ctx.scale_y))));
        c.wlr_scene_buffer_set_dest_size(scene_buf, dw, dh);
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
    start_ms: i64,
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
    if (src_buf.*.buffer == null) return;
    const ghost: *GhostFade = @ptrCast(@alignCast(user_data.?));
    var lx: c_int = 0;
    var ly: c_int = 0;
    if (!c.wlr_scene_node_coords(&src_buf.*.node, &lx, &ly)) return;
    const dst_buf: *c.wlr_scene_buffer = c.wlr_scene_buffer_create(ghost.tree, src_buf.*.buffer) orelse return;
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
    start_ms: i64,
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

const GrabMode = enum { none, move, resize };

const GrabState = struct {
    mode: GrabMode = .none,
    toplevel: ?*Toplevel = null,
    start_cursor_x: f64 = 0,
    start_cursor_y: f64 = 0,
    start_x: i32 = 0,
    start_y: i32 = 0,
    start_w: i32 = 0,
    start_h: i32 = 0,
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
    anim_start_ms: i64 = 0,
    anim_from: f32 = 0.0,
    anim_to: f32 = 0.0,
    opacity: f32 = 0.0,

    backdrop: *c.wlr_scene_rect,
    card_bg: *c.wlr_scene_rect,
    card_border: *c.wlr_scene_rect,
    dots: [max_dots]*c.wlr_scene_rect,

    pw_buf: [128]u8 = @splat(0),
    pw_len: usize = 0,
    error_until_ms: i64 = 0,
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

    fn applyColors(self: *LockState, now: i64) void {
        const a = self.opacity;
        const bg_c = scaleColor(backdrop_color, a);
        const card_c = scaleColor(card_color, a);
        const dot_c = scaleColor(dot_color, a);
        const border_base = if (now < self.error_until_ms)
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

    cursor: *c.wlr_cursor,
    cursor_mgr: *c.wlr_xcursor_manager,
    cursor_shape_mgr: *c.wlr_cursor_shape_manager_v1,
    seat: *c.wlr_seat,

    config: Config,
    layout_mode: LayoutMode = .dwindle,
    active_ws: usize = 0,
    ws_anim_active: bool = false,
    ws_anim_start_ms: i64 = 0,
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
    focused: ?*Toplevel = null,
    last_hover_toplevel: ?*Toplevel = null,
    focused_layer: ?*c.wlr_layer_surface_v1 = null,
    keyboards: std.ArrayList(*Keyboard) = .empty,
    mod_mask: u32 = c.WLR_MODIFIER_LOGO,

    grab: GrabState = .{},
    lock: LockState,

    new_output: c.wl_listener = undefined,
    new_input: c.wl_listener = undefined,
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
    }

    fn applyWallpaper(self: *Server) void {
        c.wlr_scene_rect_set_color(self.bg_rect, &self.config.background_color);

        const raw_path = self.config.wallpaperPath() orelse {
            self.wallpaper_w = 0;
            self.wallpaper_h = 0;
            c.wlr_scene_buffer_set_buffer(self.wallpaper_node, null);
            c.wlr_scene_node_set_enabled(&self.wallpaper_node.node, false);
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

        var pixels: [*c]u8 = null;
        var w: c_int = 0;
        var h: c_int = 0;
        var stride: usize = 0;

        if (!c.pwm_load_image(@ptrCast(&path_buf), &pixels, &w, &h, &stride) or pixels == null) {
            std.log.warn("Wallpaper not loaded: {s}", .{resolved});
            self.wallpaper_w = 0;
            self.wallpaper_h = 0;
            c.wlr_scene_buffer_set_buffer(self.wallpaper_node, null);
            c.wlr_scene_node_set_enabled(&self.wallpaper_node.node, false);
            return;
        }

        const pb = PixelBuffer.create(@ptrCast(pixels), w, h, stride);
        c.wlr_scene_buffer_set_buffer(self.wallpaper_node, &pb.base);
        c.wlr_buffer_drop(&pb.base);
        c.wlr_scene_node_set_enabled(&self.wallpaper_node.node, true);

        self.wallpaper_w = w;
        self.wallpaper_h = h;
        std.log.info("Loaded wallpaper {s} ({d}x{d})", .{ resolved, w, h });

        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, null, &box);
        if (box.width > 0 and box.height > 0) {
            self.layoutWallpaper(box);
        }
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
            self.ws_anim_start_ms = nowMs();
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

        self.syncExtWorkspaces();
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
        if (!t.floating) {
            self.i3Insert(target_ws, t);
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

        const gap = self.config.gap;
        const bw = self.config.border_width;

        // Lay out tiled windows on active workspace using cursor-anchored BSP tree
        // (dwindle auto-splits along longer edge; i3 additionally honors Mod+H/S/E split overrides)
        if (self.i3_roots[self.active_ws]) |root| {
            const ix = box.x + gap;
            const iy = box.y + gap;
            const iw = @max(1, box.width - 2 * gap);
            const ih = @max(1, box.height - 2 * gap);
            i3LayoutNode(root, ix, iy, iw, ih, gap, bw);
        }

        // Apply fullscreen & floating geometries on active workspace
        for (self.toplevels.items) |t| {
            if (t.workspace != self.active_ws) continue;
            if (t.fullscreen) {
                t.setGeometry(full_box.x, full_box.y, full_box.width, full_box.height, 0);
            } else if (t.floating) {
                if (t.float_w > 0 and t.float_h > 0) {
                    t.setGeometry(t.float_x, t.float_y, t.float_w, t.float_h, bw);
                }
            }
        }
    }

    fn setFullscreen(self: *Server, t: *Toplevel, want_fs: bool) void {
        if (t.fullscreen == want_fs) {
            if (t.xdg_toplevel.base.*.initialized) {
                _ = c.wlr_xdg_surface_schedule_configure(t.xdg_toplevel.base);
            }
            return;
        }

        if (self.grab.toplevel == t) self.grab = .{};
        t.fullscreen = want_fs;
        t.geom_anim_active = false;

        if (t.xdg_toplevel.base.*.initialized) {
            _ = c.wlr_xdg_toplevel_set_fullscreen(t.xdg_toplevel, want_fs);
            if (want_fs) {
                _ = c.wlr_xdg_toplevel_set_tiled(t.xdg_toplevel, c.WLR_EDGE_NONE);
            } else if (!t.floating) {
                const all_edges: u32 = c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT;
                _ = c.wlr_xdg_toplevel_set_tiled(t.xdg_toplevel, all_edges);
            }
        }

        if (want_fs) {
            c.wlr_scene_node_reparent(&t.container.node, self.layer_fullscreen);
            c.wlr_scene_node_raise_to_top(&t.container.node);
        } else {
            c.wlr_scene_node_reparent(&t.container.node, if (t.floating) self.layer_floating else self.layer_tiled);
        }

        if (t.foreign_handle) |fh| {
            c.wlr_foreign_toplevel_handle_v1_set_fullscreen(fh, want_fs);
        }

        if (t.mapped) {
            c.wlr_scene_node_set_enabled(&t.container.node, t.workspace == self.active_ws);
            self.arrangeTiling();
            t.applyCornerRadius();
            self.scheduleAllOutputs();
        }
    }

    fn toggleFullscreen(self: *Server) void {
        const t = self.focused orelse return;
        self.setFullscreen(t, !t.fullscreen);
    }

    fn toggleFloating(self: *Server) void {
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
            _ = c.wlr_xdg_toplevel_set_tiled(t.xdg_toplevel, c.WLR_EDGE_NONE);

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
            _ = c.wlr_xdg_toplevel_set_tiled(t.xdg_toplevel, all_edges);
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
            .start_ms = nowMs(),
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

        c.wlr_scene_node_for_each_buffer(&t.xdg_tree.node, snapshotBufferCb, ghost);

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
            .start_ms = nowMs(),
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
        self.lock.error_until_ms = 0;

        c.wlr_seat_keyboard_notify_clear_focus(self.seat);
        c.wlr_seat_pointer_clear_focus(self.seat);
        c.wlr_cursor_set_xcursor(self.cursor, self.cursor_mgr, "default");

        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, null, &box);
        if (box.width > 0 and box.height > 0) {
            self.lock.layout(box);
        }

        c.wlr_scene_node_set_enabled(&self.layer_lock.node, true);
        if (self.config.fade_duration_ms > 0) {
            self.lock.anim_active = true;
            self.lock.anim_start_ms = nowMs();
            self.lock.anim_from = self.lock.opacity;
            self.lock.anim_to = 1.0;
        } else {
            self.lock.anim_active = false;
            self.lock.opacity = 1.0;
        }
        self.lock.applyColors(nowMs());
        self.scheduleAllOutputs();
        std.log.info("Session locked", .{});
    }

    fn exitLockscreen(self: *Server) void {
        if (!self.lock.locked) return;
        self.lock.locked = false;
        @memset(&self.lock.pw_buf, 0);
        self.lock.pw_len = 0;
        self.lock.error_until_ms = 0;

        if (self.config.fade_duration_ms > 0) {
            self.lock.anim_active = true;
            self.lock.anim_start_ms = nowMs();
            self.lock.anim_from = self.lock.opacity;
            self.lock.anim_to = 0.0;
        } else {
            self.lock.anim_active = false;
            self.lock.opacity = 0.0;
            c.wlr_scene_node_set_enabled(&self.layer_lock.node, false);
        }
        self.lock.applyColors(nowMs());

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

    fn stepAnimations(self: *Server) bool {
        const now = nowMs();
        var any_active = false;

        // 1. Fade-in + smooth zoom/glide animations for mapped windows
        for (self.toplevels.items) |t| {
            if (t.fade_in_active) {
                const dur: f32 = @floatFromInt(@max(1, self.config.fade_duration_ms));
                const elapsed: f32 = @floatFromInt(@max(0, now - t.fade_start_ms));
                const raw_t = elapsed / dur;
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
                const dur: f32 = @floatFromInt(@max(1, self.config.zoom_duration_ms));
                const elapsed: f32 = @floatFromInt(@max(0, now - t.geom_anim_start_ms));
                const raw_t = elapsed / dur;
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
                    t.applyVisualGeometry(vx, vy, vw, vh, t.cur_bw, t.geom_anim_scale);
                    any_active = true;
                }
            }
        }

        // 1b. Horizontal workspace slide (1:1 crisp pixels with subtle spring settle)
        if (self.ws_anim_active) {
            var box: c.wlr_box = undefined;
            const cursor_out = c.wlr_output_layout_output_at(self.output_layout, self.cursor.x, self.cursor.y);
            c.wlr_output_layout_get_box(self.output_layout, cursor_out, &box);
            if (box.width <= 0 or box.height <= 0) {
                c.wlr_output_layout_get_box(self.output_layout, null, &box);
            }
            const dur: f32 = @floatFromInt(@max(1, self.config.zoom_duration_ms));
            const elapsed: f32 = @floatFromInt(@max(0, now - self.ws_anim_start_ms));
            const raw_t = elapsed / dur;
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

        // 2. Smooth close (solid swoop-shrink + drop — no FadeOut ghosting)
        var gi: usize = 0;
        while (gi < self.ghosts.items.len) {
            const g = self.ghosts.items[gi];
            const total_dur = @max(1, @divTrunc(g.zoom_duration_ms * 75, 100));
            const elapsed_i = @max(0, now - g.start_ms);
            if (g.zoom_duration_ms <= 0 or elapsed_i >= total_dur or g.origin_w <= 0 or g.origin_h <= 0) {
                g.deinit();
                _ = self.ghosts.swapRemove(gi);
                continue;
            }
            const elapsed: f32 = @floatFromInt(elapsed_i);
            const zt = @min(1.0, elapsed / @as(f32, @floatFromInt(total_dur)));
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
                const dur: f32 = @floatFromInt(@max(1, self.config.fade_duration_ms));
                const elapsed: f32 = @floatFromInt(@max(0, now - ls.fade_start_ms));
                const raw_t = elapsed / dur;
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
            const dur: f32 = @floatFromInt(@max(1, lf.duration_ms));
            const elapsed: f32 = @floatFromInt(@max(0, now - lf.start_ms));
            const raw_t = elapsed / dur;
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
            const dur: f32 = @floatFromInt(@max(1, self.config.fade_duration_ms));
            const elapsed: f32 = @floatFromInt(@max(0, now - self.lock.anim_start_ms));
            const raw_t = elapsed / dur;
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
            self.lock.applyColors(now);
        } else if (self.lock.locked and self.lock.error_until_ms > 0) {
            if (now >= self.lock.error_until_ms) {
                self.lock.error_until_ms = 0;
                self.lock.applyColors(now);
            } else {
                any_active = true;
            }
        }

        return any_active;
    }

    fn reloadConfig(self: *Server) void {
        self.config = loadConfig();
        self.layout_mode = self.config.layout;
        self.applyWallpaper();
        for (self.keyboards.items) |kb| {
            applyKeyboardKeymap(&self.config, kb.wlr_keyboard);
            c.wlr_seat_set_keyboard(self.seat, kb.wlr_keyboard);
            c.wlr_seat_keyboard_notify_modifiers(self.seat, &kb.wlr_keyboard.modifiers);
        }
        for (self.outputs.items) |out| {
            applyOutputConfig(self, out.wlr_output);
        }
        for (self.toplevels.items) |t| {
            t.updateBorderColor(self.focused == t);
            t.applyCornerRadius();
        }
        self.arrangeTiling();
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
            if (prev.xdg_toplevel.base.*.initialized) {
                _ = c.wlr_xdg_toplevel_set_activated(prev.xdg_toplevel, false);
            }
            if (prev.foreign_handle) |fh| {
                c.wlr_foreign_toplevel_handle_v1_set_activated(fh, false);
            }
            prev.updateBorderColor(false);
        }

        self.focused = toplevel;

        if (toplevel) |t| {
            if (t.xdg_toplevel.base.*.initialized) {
                _ = c.wlr_xdg_toplevel_set_activated(t.xdg_toplevel, true);
            }
            if (t.foreign_handle) |fh| {
                c.wlr_foreign_toplevel_handle_v1_set_activated(fh, true);
            }
            t.updateBorderColor(true);
            c.wlr_scene_node_raise_to_top(&t.container.node);

            if (c.wlr_seat_get_keyboard(self.seat)) |kb| {
                c.wlr_seat_keyboard_notify_enter(
                    self.seat,
                    t.xdg_toplevel.base.*.surface,
                    &kb.*.keycodes,
                    kb.*.num_keycodes,
                    &kb.*.modifiers,
                );
            }
        } else {
            c.wlr_seat_keyboard_notify_clear_focus(self.seat);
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

        const cx = @as(f64, @floatFromInt(cur.cur_x)) + @as(f64, @floatFromInt(cur.cur_w)) * 0.5;
        const cy = @as(f64, @floatFromInt(cur.cur_y)) + @as(f64, @floatFromInt(cur.cur_h)) * 0.5;
        const cur_r = cur.cur_x + cur.cur_w;
        const cur_b = cur.cur_y + cur.cur_h;

        var best_overlap: ?*Toplevel = null;
        var best_overlap_score: f64 = std.math.inf(f64);
        var best_any: ?*Toplevel = null;
        var best_any_score: f64 = std.math.inf(f64);

        for (self.toplevels.items) |cand| {
            if (!cand.mapped or cand == cur or cand.workspace != self.active_ws) continue;

            const tx = @as(f64, @floatFromInt(cand.cur_x)) + @as(f64, @floatFromInt(cand.cur_w)) * 0.5;
            const ty = @as(f64, @floatFromInt(cand.cur_y)) + @as(f64, @floatFromInt(cand.cur_h)) * 0.5;
            const cand_r = cand.cur_x + cand.cur_w;
            const cand_b = cand.cur_y + cand.cur_h;

            var primary_dist: f64 = 0;
            var secondary_dist: f64 = 0;
            var overlaps: bool = false;

            switch (dir) {
                .left => {
                    if (tx >= cx - 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cur.cur_x - cand_r)));
                    secondary_dist = @abs(ty - cy);
                    overlaps = (cand.cur_y < cur_b) and (cand_b > cur.cur_y);
                },
                .right => {
                    if (tx <= cx + 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cand.cur_x - cur_r)));
                    secondary_dist = @abs(ty - cy);
                    overlaps = (cand.cur_y < cur_b) and (cand_b > cur.cur_y);
                },
                .up => {
                    if (ty >= cy - 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cur.cur_y - cand_b)));
                    secondary_dist = @abs(tx - cx);
                    overlaps = (cand.cur_x < cur_r) and (cand_r > cur.cur_x);
                },
                .down => {
                    if (ty <= cy + 1.0) continue;
                    primary_dist = @max(0.0, @as(f64, @floatFromInt(cand.cur_y - cur_b)));
                    secondary_dist = @abs(tx - cx);
                    overlaps = (cand.cur_x < cur_r) and (cand_r > cur.cur_x);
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
            self.warpCursorToToplevel(target);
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
        self.focusToplevel(ws_list[next_idx]);
    }

    fn toplevelAt(self: *Server, lx: f64, ly: f64, surface_out: *?*c.wlr_surface, sx: *f64, sy: *f64) ?*Toplevel {
        const node = c.wlr_scene_node_at(&self.scene.tree.node, lx, ly, sx, sy) orelse return null;
        if (node.*.type != c.WLR_SCENE_NODE_BUFFER) return null;

        const scene_buf = c.wlr_scene_buffer_from_node(node);
        const scene_surface = c.wlr_scene_surface_try_from_buffer(scene_buf) orelse return null;
        surface_out.* = scene_surface.*.surface;

        var tree = node.*.parent;
        while (tree != null) : (tree = tree.*.node.parent) {
            if (tree.*.node.data) |ptr| {
                return @ptrCast(@alignCast(ptr));
            }
        }
        return null;
    }

    fn processCursorMotion(self: *Server, time_msec: u32) void {
        if (self.lock.locked) {
            c.wlr_cursor_set_xcursor(self.cursor, self.cursor_mgr, "default");
            return;
        }

        if (self.grab.mode != .none) {
            if (self.grab.toplevel) |t| {
                const dx: i32 = @intFromFloat(self.cursor.x - self.grab.start_cursor_x);
                const dy: i32 = @intFromFloat(self.cursor.y - self.grab.start_cursor_y);
                const bw = self.config.border_width;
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
            return;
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
        } else {
            self.last_hover_toplevel = null;
            c.wlr_cursor_set_xcursor(self.cursor, self.cursor_mgr, "default");
            c.wlr_seat_pointer_clear_focus(self.seat);
        }
    }
};

const Output = struct {
    server: *Server,
    wlr_output: *c.wlr_output,
    first_frame_logged: bool = false,
    frame: c.wl_listener = undefined,
    request_state: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

const Toplevel = struct {
    server: *Server,
    xdg_toplevel: *c.wlr_xdg_toplevel,
    container: *c.wlr_scene_tree,
    xdg_tree: *c.wlr_scene_tree,
    popup_tree: *c.wlr_scene_tree,
    border_rect: *c.wlr_scene_rect,
    mapped: bool = false,
    was_scaled: bool = false,
    workspace: usize = 0,

    floating: bool = false,
    fullscreen: bool = false,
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

    opacity: f32 = 1.0,
    fade_in_active: bool = false,
    fade_start_ms: i64 = 0,
    geom_anim_active: bool = false,
    geom_anim_scale: bool = false,
    geom_anim_start_ms: i64 = 0,

    map: c.wl_listener = undefined,
    unmap: c.wl_listener = undefined,
    commit: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
    request_maximize: c.wl_listener = undefined,
    request_fullscreen: c.wl_listener = undefined,
    set_title: c.wl_listener = undefined,
    set_app_id: c.wl_listener = undefined,

    foreign_handle: ?*c.wlr_foreign_toplevel_handle_v1 = null,
    foreign_activate: c.wl_listener = undefined,
    foreign_close: c.wl_listener = undefined,
    foreign_fullscreen: c.wl_listener = undefined,

    fn attachForeignToplevel(self: *Toplevel) void {
        if (self.foreign_handle != null) return;
        const h = c.wlr_foreign_toplevel_handle_v1_create(self.server.foreign_toplevel_mgr) orelse return;
        self.foreign_handle = h;
        if (self.xdg_toplevel.title) |title| {
            c.wlr_foreign_toplevel_handle_v1_set_title(h, title);
        }
        if (self.xdg_toplevel.app_id) |app_id| {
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

    fn applyClip(self: *Toplevel) void {
        if (self.geom_anim_active and self.geom_anim_scale) return;
        const clamped_bw = @max(0, self.cur_bw);
        const cw = @max(1, self.vis_w - 2 * clamped_bw);
        const ch = @max(1, self.vis_h - 2 * clamped_bw);
        const geo = self.xdg_toplevel.base.*.geometry;
        var clip = c.wlr_box{
            .x = geo.x,
            .y = geo.y,
            .width = cw,
            .height = ch,
        };
        c.wlr_scene_subsurface_tree_set_clip(&self.xdg_tree.node, &clip);
    }

    fn applyCornerRadius(self: *Toplevel) void {
        var win_x: c_int = 0;
        var win_y: c_int = 0;
        if (!c.wlr_scene_node_coords(&self.xdg_tree.node, &win_x, &win_y)) {
            return;
        }
        const clamped_bw = @max(0, self.cur_bw);
        const slot_w = @max(1, self.vis_w - 2 * clamped_bw);
        const slot_h = @max(1, self.vis_h - 2 * clamped_bw);
        const geo = self.xdg_toplevel.base.*.geometry;
        const is_scaling = self.geom_anim_active and self.geom_anim_scale;
        const eff_w = if (!is_scaling and geo.width > 0) @min(slot_w, geo.width) else slot_w;
        const eff_h = if (!is_scaling and geo.height > 0) @min(slot_h, geo.height) else slot_h;
        const max_r = @divTrunc(@min(eff_w, eff_h), 2);
        const raw_r = if (self.fullscreen) 0 else self.server.config.corner_radius;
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
        const radius = if (self.fullscreen) 0 else self.server.config.corner_radius;

        self.vis_x = vx;
        self.vis_y = vy;
        self.vis_w = vw;
        self.vis_h = vh;

        c.wlr_scene_node_set_position(&self.container.node, vx, vy);
        c.wlr_scene_node_set_position(&self.xdg_tree.node, clamped_bw, clamped_bw);
        c.wlr_scene_node_set_position(&self.popup_tree.node, clamped_bw, clamped_bw);
        configureHollowBorder(self.border_rect, 0, 0, cw + 2 * clamped_bw, ch + 2 * clamped_bw, clamped_bw, radius);

        if (scale_content) {
            c.wlr_scene_subsurface_tree_set_clip(&self.xdg_tree.node, null);
            const geom = self.xdg_toplevel.base.*.geometry;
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

        if (self.xdg_toplevel.base.*.initialized) {
            _ = c.wlr_xdg_toplevel_set_size(self.xdg_toplevel, cw, ch);
        }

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
            self.geom_anim_start_ms = nowMs();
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
        var op = self.opacity;
        c.wlr_scene_node_for_each_buffer(&self.xdg_tree.node, setBufferOpacityCb, &op);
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
    fade_start_ms: i64 = 0,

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
    const pid = c.fork();
    if (pid != 0) return;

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

fn applyOutputConfig(server: *Server, wlr_output: *c.wlr_output) void {
    const name = if (wlr_output.name != null) std.mem.span(wlr_output.name) else "unknown";
    const chosen_mode = pickOutputMode(wlr_output, server.config.refresh_rate_hz);

    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    c.wlr_output_state_set_enabled(&state, true);
    if (chosen_mode) |mode| {
        c.wlr_output_state_set_mode(&state, mode);
        c.wlr_output_state_set_adaptive_sync_enabled(&state, server.config.adaptive_sync);
    }

    if (c.wlr_output_commit_state(wlr_output, &state)) {
        if (chosen_mode) |mode| {
            const hz_int: u32 = @intCast(@max(0, @divTrunc(mode.refresh, 1000)));
            const hz_frac: u32 = @intCast(@max(0, @divTrunc(@mod(mode.refresh, 1000), 10)));
            std.log.info("output {s}: mode {d}x{d} @ {d}.{d:0>2} Hz (vrr={})", .{
                name,
                mode.width,
                mode.height,
                hz_int,
                hz_frac,
                server.config.adaptive_sync,
            });
        }
        c.wlr_output_state_finish(&state);
        return;
    }
    c.wlr_output_state_finish(&state);

    // Safe fallback: disable VRR and retry with monitor's preferred mode
    std.log.warn("output {s}: requested mode/vrr failed, falling back to preferred mode", .{name});
    var fb: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&fb);
    c.wlr_output_state_set_enabled(&fb, true);
    if (c.wlr_output_preferred_mode(wlr_output)) |pref| {
        c.wlr_output_state_set_mode(&fb, pref);
    }
    c.wlr_output_state_set_adaptive_sync_enabled(&fb, false);
    if (!c.wlr_output_commit_state(wlr_output, &fb)) {
        std.log.err("output {s}: fallback wlr_output_commit_state failed", .{name});
    }
    c.wlr_output_state_finish(&fb);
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
    server.outputs.append(allocator, output) catch @panic("OOM");

    output.frame.notify = handleOutputFrame;
    c.wl_signal_add(&wlr_output.events.frame, &output.frame);

    output.request_state.notify = handleOutputRequestState;
    c.wl_signal_add(&wlr_output.events.request_state, &output.request_state);

    output.destroy.notify = handleOutputDestroy;
    c.wl_signal_add(&wlr_output.events.destroy, &output.destroy);

    const layout_output = c.wlr_output_layout_add_auto(server.output_layout, wlr_output);
    const scene_output = c.wlr_scene_output_create(server.scene, wlr_output);
    c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);

    applyOutputConfig(server, wlr_output);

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

const ImplicitDmabufCtx = struct {
    fds: [32]c_int = @splat(-1),
    count: usize = 0,
};

fn collectImplicitDmabufCb(scene_buf: [*c]c.wlr_scene_buffer, _: c_int, _: c_int, user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *ImplicitDmabufCtx = @ptrCast(@alignCast(user_data.?));
    if (ctx.count >= ctx.fds.len) return;
    const buf = scene_buf.*.buffer orelse return;

    // Only synchronize client surfaces that do NOT already use explicit sync (wp_linux_drm_syncobj_v1)
    const scene_surf = c.wlr_scene_surface_try_from_buffer(scene_buf) orelse return;
    if (c.wlr_linux_drm_syncobj_v1_get_surface_state(scene_surf.*.surface)) |st| {
        if (st.*.acquire_timeline != null) return;
    }

    var dmabuf: c.wlr_dmabuf_attributes = undefined;
    if (!c.wlr_buffer_get_dmabuf(buf, &dmabuf)) return;
    if (dmabuf.n_planes <= 0 or dmabuf.fd[0] < 0) return;

    const fd = dmabuf.fd[0];
    for (ctx.fds[0..ctx.count]) |existing| {
        if (existing == fd) return;
    }
    ctx.fds[ctx.count] = fd;
    ctx.count += 1;
}

fn handleOutputFrame(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const output: *Output = @fieldParentPtr("frame", @as(*c.wl_listener, @ptrCast(listener)));
    const server = output.server;

    const anim_running = server.stepAnimations();

    // Ensure desynchronized subsurfaces (Chromium, Electron, video players) get exact outer corner radii
    for (server.toplevels.items) |t| {
        if (t.mapped and (t.workspace == server.active_ws or (server.ws_anim_active and t.workspace == server.ws_anim_from_ws))) {
            t.applyCornerRadius();
        }
    }

    const scene_output = c.wlr_scene_get_scene_output(server.scene, output.wlr_output) orelse return;

    var committed = true;
    if (c.wlr_scene_output_needs_frame(scene_output)) {
        // Bridge implicit-sync DMA-BUFs (e.g. Vulkan clients on NVIDIA that disable linux-drm-syncobj-v1)
        // with scenefx/NVIDIA EGL so writes finish before sampling and reads finish before buffer reuse.
        var sync_ctx = ImplicitDmabufCtx{};
        c.wlr_scene_output_for_each_buffer(scene_output, collectImplicitDmabufCb, &sync_ctx);

        var active_waits: usize = 0;
        var wait_ok: usize = 0;
        var wait_err: usize = 0;
        if (sync_ctx.count > 0) {
            // Also invalidate partial damage ring when compositing implicit-sync DMA-BUFs
            // (e.g. Vulkan browsers rotating swapchain buffers with partial damage on NVIDIA).
            c.wlr_damage_ring_add_whole(&scene_output.*.damage_ring);
        }
        for (sync_ctx.fds[0..sync_ctx.count]) |dmabuf_fd| {
            const rc = c.pwm_dmabuf_wait_read(dmabuf_fd, 16);
            if (rc == 1) {
                active_waits += 1;
                wait_ok += 1;
            } else if (rc == 0) {
                wait_ok += 1;
            } else {
                wait_err += 1;
            }
        }

        var out_state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&out_state);
        defer c.wlr_output_state_finish(&out_state);

        if (c.wlr_scene_output_build_state(scene_output, &out_state, null)) {
            committed = c.wlr_output_commit_state(output.wlr_output, &out_state);
            if (committed and sync_ctx.count > 0) {
                const rel_tl: ?*c.wlr_drm_syncobj_timeline = out_state.wait_timeline orelse out_state.signal_timeline;
                const rel_pt: u64 = if (out_state.wait_timeline != null) out_state.wait_point else out_state.signal_point;
                var imported: usize = 0;
                if (rel_tl) |tl| {
                    const sync_fd = c.wlr_drm_syncobj_timeline_export_sync_file(tl, rel_pt);
                    if (sync_fd >= 0) {
                        defer _ = c.close(sync_fd);
                        for (sync_ctx.fds[0..sync_ctx.count]) |dmabuf_fd| {
                            if (c.pwm_dmabuf_import_read_sync(dmabuf_fd, sync_fd)) {
                                imported += 1;
                            }
                        }
                    }
                }
                if (c.getenv("PORTABLEWM_DEBUG") != null) {
                    std.log.info("Implicit DMA-BUF sync: bufs={d}, ok={d}, waits={d}, err={d}, rel_tl={}, imported={d}", .{
                        sync_ctx.count,
                        wait_ok,
                        active_waits,
                        wait_err,
                        rel_tl != null,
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
        std.log.info("first frame commit: ok={} ({d}x{d})", .{
            committed,
            output.wlr_output.width,
            output.wlr_output.height,
        });
    } else if (!committed) {
        std.log.err("wlr_scene_output_commit failed", .{});
    }

    var now: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &now);
    c.wlr_scene_output_send_frame_done(scene_output, &now);

    if (anim_running) {
        c.wlr_output_schedule_frame(output.wlr_output);
    }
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
    c.wl_list_remove(&output.request_state.link);
    c.wl_list_remove(&output.destroy.link);
    allocator.destroy(output);
}

// --- XDG shell handlers ---

fn handleNewXdgToplevel(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_xdg_toplevel", @as(*c.wl_listener, @ptrCast(listener)));
    const xdg_toplevel: *c.wlr_xdg_toplevel = @ptrCast(@alignCast(data.?));

    const toplevel = allocator.create(Toplevel) catch @panic("OOM");
    const container = c.wlr_scene_tree_create(server.layer_tiled) orelse @panic("OOM");
    const init_col = server.config.border_color_inactive;
    const border_rect = c.wlr_scene_rect_create(container, 0, 0, &init_col) orelse @panic("OOM");
    c.wlr_scene_node_set_enabled(&border_rect.*.node, false);
    const xdg_tree = c.wlr_scene_xdg_surface_create(container, xdg_toplevel.base) orelse @panic("OOM");
    const popup_tree = c.wlr_scene_tree_create(container) orelse @panic("OOM");

    toplevel.* = .{
        .server = server,
        .xdg_toplevel = xdg_toplevel,
        .container = container,
        .xdg_tree = xdg_tree,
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
    if (toplevel.xdg_toplevel.base.*.initial_commit) {
        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(toplevel.server.output_layout, null, &box);
        if (box.width > 0 and box.height > 0) {
            _ = c.wlr_xdg_toplevel_set_bounds(toplevel.xdg_toplevel, box.width, box.height);
        }

        if (toplevel.fullscreen or toplevel.xdg_toplevel.requested.fullscreen) {
            toplevel.fullscreen = true;
            _ = c.wlr_xdg_toplevel_set_fullscreen(toplevel.xdg_toplevel, true);
            _ = c.wlr_xdg_toplevel_set_tiled(toplevel.xdg_toplevel, c.WLR_EDGE_NONE);
            if (box.width > 0 and box.height > 0) {
                _ = c.wlr_xdg_toplevel_set_size(toplevel.xdg_toplevel, box.width, box.height);
            } else {
                _ = c.wlr_xdg_toplevel_set_size(toplevel.xdg_toplevel, 0, 0);
            }
        } else {
            const all_edges: u32 = c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT;
            _ = c.wlr_xdg_toplevel_set_tiled(toplevel.xdg_toplevel, all_edges);
            _ = c.wlr_xdg_toplevel_set_size(toplevel.xdg_toplevel, 0, 0);
        }
    } else if (toplevel.mapped) {
        if (!toplevel.geom_anim_active or !toplevel.geom_anim_scale) {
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
    c.wlr_scene_node_set_enabled(&toplevel.container.node, true);
    server.toplevels.append(allocator, toplevel) catch @panic("OOM");
    if (!toplevel.floating) {
        server.i3Insert(server.active_ws, toplevel);
    }

    if (toplevel.fullscreen or toplevel.xdg_toplevel.requested.fullscreen) {
        toplevel.fullscreen = true;
        c.wlr_scene_node_reparent(&toplevel.container.node, server.layer_fullscreen);
        c.wlr_scene_node_raise_to_top(&toplevel.container.node);
        if (toplevel.xdg_toplevel.base.*.initialized) {
            _ = c.wlr_xdg_toplevel_set_fullscreen(toplevel.xdg_toplevel, true);
            _ = c.wlr_xdg_toplevel_set_tiled(toplevel.xdg_toplevel, c.WLR_EDGE_NONE);
        }
    }

    server.arrangeTiling();
    server.focusToplevel(toplevel);
    toplevel.attachForeignToplevel();
    server.syncExtWorkspaces();

    const now = nowMs();
    var started_anim = false;

    if (server.config.fade_duration_ms > 0) {
        toplevel.fade_in_active = true;
        toplevel.fade_start_ms = now;
        toplevel.opacity = 0.35;
        toplevel.applyOpacity();
        started_anim = true;
    } else {
        toplevel.opacity = 1.0;
    }

    if (!toplevel.fullscreen and server.config.zoom_animation and server.config.zoom_duration_ms > 0 and toplevel.cur_w > 0 and toplevel.cur_h > 0) {
        const ratio: f64 = server.config.zoom_ratio;
        const sw: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(toplevel.cur_w)) * ratio))));
        const sh: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(toplevel.cur_h)) * ratio))));
        const sx = toplevel.cur_x + @divTrunc(toplevel.cur_w - sw, 2);
        const sy = toplevel.cur_y + @divTrunc(toplevel.cur_h - sh, 2) + 44;
        toplevel.start_x = sx;
        toplevel.start_y = sy;
        toplevel.start_w = sw;
        toplevel.start_h = sh;
        toplevel.geom_anim_active = true;
        toplevel.geom_anim_scale = true;
        toplevel.geom_anim_start_ms = now;
        toplevel.applyVisualGeometry(sx, sy, sw, sh, toplevel.cur_bw, true);
        started_anim = true;
    }

    if (started_anim) {
        server.scheduleAllOutputs();
    }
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
    if (toplevel.workspace == server.active_ws) {
        server.spawnGhostFade(toplevel);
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
        if (!server.lock.locked) {
            server.focusToplevel(server.lastToplevelOnWorkspace(server.active_ws));
        }
    }
    server.arrangeTiling();
    server.syncExtWorkspaces();
}

fn handleToplevelDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("destroy", @as(*c.wl_listener, @ptrCast(listener)));
    const server = toplevel.server;
    if (server.grab.toplevel == toplevel) server.grab = .{};
    if (server.lock.saved_focus == toplevel) server.lock.saved_focus = null;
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
        server.arrangeTiling();
        server.syncExtWorkspaces();
    }
    toplevel.detachForeignToplevel();
    c.wl_list_remove(&toplevel.map.link);
    c.wl_list_remove(&toplevel.unmap.link);
    c.wl_list_remove(&toplevel.commit.link);
    c.wl_list_remove(&toplevel.destroy.link);
    c.wl_list_remove(&toplevel.request_maximize.link);
    c.wl_list_remove(&toplevel.request_fullscreen.link);
    c.wl_list_remove(&toplevel.set_title.link);
    c.wl_list_remove(&toplevel.set_app_id.link);
    c.wlr_scene_node_destroy(&toplevel.container.node);
    allocator.destroy(toplevel);
}

fn handleToplevelRequestMaximize(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("request_maximize", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.xdg_toplevel.base.*.initialized) {
        _ = c.wlr_xdg_surface_schedule_configure(toplevel.xdg_toplevel.base);
    }
}

fn handleToplevelRequestFullscreen(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("request_fullscreen", @as(*c.wl_listener, @ptrCast(listener)));
    toplevel.server.setFullscreen(toplevel, toplevel.xdg_toplevel.requested.fullscreen);
}

fn handleToplevelSetTitle(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("set_title", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.foreign_handle) |fh| {
        if (toplevel.xdg_toplevel.title) |title| {
            c.wlr_foreign_toplevel_handle_v1_set_title(fh, title);
        }
    }
}

fn handleToplevelSetAppId(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const toplevel: *Toplevel = @fieldParentPtr("set_app_id", @as(*c.wl_listener, @ptrCast(listener)));
    if (toplevel.foreign_handle) |fh| {
        if (toplevel.xdg_toplevel.app_id) |app_id| {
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
    c.wlr_xdg_toplevel_send_close(toplevel.xdg_toplevel);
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
        // Safe to unconstrain now: surface->initialized is guaranteed true on initial_commit
        if (popup.xdg_popup.parent) |parent_surf| {
            if (c.wlr_xdg_surface_try_from_wlr_surface(parent_surf)) |parent| {
                if (parent.*.data) |pt_ptr| {
                    var tree: ?*c.wlr_scene_tree = @ptrCast(@alignCast(pt_ptr));
                    while (tree) |tr| : (tree = tr.node.parent) {
                        if (tr.node.data) |ptr| {
                            const toplevel: *Toplevel = @ptrCast(@alignCast(ptr));
                            var out_box: c.wlr_box = undefined;
                            c.wlr_output_layout_get_box(popup.server.output_layout, null, &out_box);
                            if (out_box.width > 0 and out_box.height > 0) {
                                out_box.x -= toplevel.container.node.x + toplevel.xdg_tree.node.x;
                                out_box.y -= toplevel.container.node.y + toplevel.xdg_tree.node.y;
                                c.wlr_xdg_popup_unconstrain_from_box(popup.xdg_popup, &out_box);
                                return;
                            }
                            break;
                        }
                    }
                }
            } else if (c.wlr_layer_surface_v1_try_from_wlr_surface(parent_surf)) |layer_parent| {
                if (layer_parent.*.data) |pt_ptr| {
                    const layer_tree: *c.wlr_scene_tree = @ptrCast(@alignCast(pt_ptr));
                    var out_box: c.wlr_box = undefined;
                    c.wlr_output_layout_get_box(popup.server.output_layout, null, &out_box);
                    if (out_box.width > 0 and out_box.height > 0) {
                        out_box.x -= layer_tree.node.x;
                        out_box.y -= layer_tree.node.y;
                        c.wlr_xdg_popup_unconstrain_from_box(popup.xdg_popup, &out_box);
                        return;
                    }
                }
            }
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
        ls.fade_start_ms = nowMs();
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
    if (ls.is_rofi and ls.mapped) {
        ls.server.spawnLayerFadeOut(ls);
    }
    ls.mapped = false;
    ls.fade_in_active = false;
    if (ls.server.lock.locked and ls.server.focused_layer == ls.layer_surface) {
        ls.server.focused_layer = null;
    }
    ls.server.arrangeTiling();
    ls.server.updateLayerFocus();
}

fn handleLayerNewPopup(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ls: *LayerSurface = @fieldParentPtr("new_popup", @as(*c.wl_listener, @ptrCast(listener)));
    const xdg_popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data.?));

    const popup_scene = c.wlr_scene_xdg_surface_create(ls.scene_layer.tree, xdg_popup.base) orelse return;
    xdg_popup.base.*.data = popup_scene;

    const popup = allocator.create(Popup) catch @panic("OOM");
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
    if (server.lock.locked and server.focused_layer == ls.layer_surface) {
        server.focused_layer = null;
    }

    c.wl_list_remove(&ls.map.link);
    c.wl_list_remove(&ls.unmap.link);
    c.wl_list_remove(&ls.commit.link);
    c.wl_list_remove(&ls.destroy.link);
    c.wl_list_remove(&ls.new_popup.link);
    allocator.destroy(ls);

    server.arrangeTiling();
    server.updateLayerFocus();
}

fn handleNewXdgDecoration(_: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const wlr_deco: *c.wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data.?));
    const deco = allocator.create(Decoration) catch @panic("OOM");
    deco.* = .{ .deco = wlr_deco };

    deco.request_mode.notify = handleDecorationRequestMode;
    c.wl_signal_add(&wlr_deco.events.request_mode, &deco.request_mode);

    deco.destroy.notify = handleDecorationDestroy;
    c.wl_signal_add(&wlr_deco.events.destroy, &deco.destroy);

    if (wlr_deco.toplevel.*.base.*.initialized) {
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(
            wlr_deco,
            c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE,
        );
    }
}

fn handleDecorationRequestMode(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const deco: *Decoration = @fieldParentPtr("request_mode", @as(*c.wl_listener, @ptrCast(listener)));
    if (deco.deco.toplevel.*.base.*.initialized) {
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
            server.lock.error_until_ms = nowMs() + 700;
            if (box.width > 0 and box.height > 0) server.lock.layout(box);
            server.lock.applyColors(nowMs());
            server.scheduleAllOutputs();
        }
        return;
    }

    if (sym == c.XKB_KEY_Escape or ((mods & c.WLR_MODIFIER_CTRL) != 0 and (sym == c.XKB_KEY_u or sym == c.XKB_KEY_U))) {
        @memset(&server.lock.pw_buf, 0);
        server.lock.pw_len = 0;
        server.lock.error_until_ms = 0;
        if (box.width > 0 and box.height > 0) server.lock.layout(box);
        server.lock.applyColors(nowMs());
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
            server.lock.applyColors(nowMs());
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
            server.lock.error_until_ms = 0;
            if (box.width > 0 and box.height > 0) server.lock.layout(box);
            server.lock.applyColors(nowMs());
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
                c.wlr_xdg_toplevel_send_close(t.xdg_toplevel);
            }
        },
        .fullscreen => server.toggleFullscreen(),
        .floating => server.toggleFloating(),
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
    c.wlr_cursor_move(server.cursor, &event.pointer.*.base, event.delta_x, event.delta_y);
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
        if (t.xdg_toplevel.base == xdg_surface) {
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
        server.grab = .{};
        return;
    }

    if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
        var surface: ?*c.wlr_surface = null;
        var sx: f64 = 0;
        var sy: f64 = 0;
        if (server.toplevelAt(server.cursor.x, server.cursor.y, &surface, &sx, &sy)) |t| {
            if (t.workspace == server.active_ws) {
                server.focusToplevel(t);

                // Mod + Left Drag moves a floating window; Mod + Right Drag resizes it
                if (t.floating) {
                    if (c.wlr_seat_get_keyboard(server.seat)) |kb| {
                        const mods = c.wlr_keyboard_get_modifiers(kb);
                        if ((mods & server.mod_mask) != 0) {
                            if (event.button == c.BTN_LEFT) {
                                server.grab = .{
                                    .mode = .move,
                                    .toplevel = t,
                                    .start_cursor_x = server.cursor.x,
                                    .start_cursor_y = server.cursor.y,
                                    .start_x = t.float_x,
                                    .start_y = t.float_y,
                                    .start_w = t.float_w,
                                    .start_h = t.float_h,
                                };
                                return;
                            } else if (event.button == c.BTN_RIGHT) {
                                server.grab = .{
                                    .mode = .resize,
                                    .toplevel = t,
                                    .start_cursor_x = server.cursor.x,
                                    .start_cursor_y = server.cursor.y,
                                    .start_x = t.float_x,
                                    .start_y = t.float_y,
                                    .start_w = t.float_w,
                                    .start_h = t.float_h,
                                };
                                return;
                            }
                        }
                    }
                }
            }
        } else if (surface) |s| {
            if (c.wlr_layer_surface_v1_try_from_wlr_surface(s)) |ls| {
                if (ls.*.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND) {
                    server.focusLayerSurface(ls);
                }
            }
        }
    }

    _ = c.wlr_seat_pointer_notify_button(server.seat, event.time_msec, event.button, event.state);
}

fn handleCursorAxis(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("cursor_axis", @as(*c.wl_listener, @ptrCast(listener)));
    if (server.lock.locked) return;
    const event: *c.wlr_pointer_axis_event = @ptrCast(@alignCast(data.?));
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

    // Avoid zombie child processes when spawned apps close
    var sa = std.mem.zeroes(std.os.linux.Sigaction);
    sa.handler = .{ .handler = std.os.linux.SIG.IGN };
    _ = std.os.linux.sigaction(std.os.linux.SIG.CHLD, &sa, null);

    const config = loadConfig();

    const wl_display = c.wl_display_create() orelse return error.DisplayCreateFailed;
    defer c.wl_display_destroy(wl_display);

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

    _ = c.wlr_compositor_create(wl_display, 6, renderer);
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
    _ = c.wlr_presentation_create(wl_display, backend, 2);

    const drm_fd = c.wlr_renderer_get_drm_fd(renderer);
    if (renderer.*.features.timeline and backend.*.features.timeline and drm_fd >= 0) {
        _ = c.wlr_linux_drm_syncobj_manager_v1_create(wl_display, 1, drm_fd);
        std.log.info("Explicit sync (linux-drm-syncobj-v1) enabled (drm_fd={d})", .{drm_fd});
    } else {
        std.log.info("Explicit sync unavailable on this backend (renderer_timeline={}, backend_timeline={}, drm_fd={d})", .{
            renderer.*.features.timeline,
            backend.*.features.timeline,
            drm_fd,
        });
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
    c.wlr_scene_node_place_above(&wallpaper_node.*.node, &bg_rect.*.node);
    c.wlr_scene_node_set_enabled(&wallpaper_node.*.node, false);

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
        .cursor = cursor,
        .cursor_mgr = cursor_mgr,
        .cursor_shape_mgr = cursor_shape_mgr,
        .seat = seat,
        .config = config,
        .layout_mode = config.layout,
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

    server.applyWallpaper();
    server.syncExtWorkspaces();

    server.new_output.notify = handleNewOutput;
    c.wl_signal_add(&backend.*.events.new_output, &server.new_output);

    server.new_input.notify = handleNewInput;
    c.wl_signal_add(&backend.*.events.new_input, &server.new_input);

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

    const socket = c.wl_display_add_socket_auto(wl_display) orelse return error.SocketCreateFailed;
    if (!c.wlr_backend_start(backend)) {
        c.wlr_backend_destroy(backend);
        return error.BackendStartFailed;
    }

    // Point clients spawned by PortableWM at our own Wayland socket and native Wayland backends
    _ = c.setenv("WAYLAND_DISPLAY", socket, 1);
    _ = c.unsetenv("DISPLAY");
    _ = c.setenv("GDK_BACKEND", "wayland", 1);
    _ = c.setenv("QT_QPA_PLATFORM", "wayland", 1);
    _ = c.setenv("SDL_VIDEODRIVER", "wayland", 1);
    _ = c.setenv("MOZ_ENABLE_WAYLAND", "1", 1);
    _ = c.setenv("ELECTRON_OZONE_PLATFORM_HINT", "wayland", 1);
    _ = c.setenv("OZONE_PLATFORM", "wayland", 1);

    std.log.info("PortableWM running on WAYLAND_DISPLAY={s}", .{std.mem.span(socket)});
    if (c.getenv("XDG_CONFIG_HOME")) |cfg_dir| {
        std.log.info("Compositor XDG_CONFIG_HOME={s}", .{std.mem.span(cfg_dir)});
    }

    // On a real bare-metal session (not nested), advertise WAYLAND_DISPLAY to D-Bus/systemd
    if (!is_nested) {
        spawnUserCommand(&.{
            "dbus-update-activation-environment",
            "--systemd",
            "WAYLAND_DISPLAY",
            "XDG_CURRENT_DESKTOP",
        });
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

    c.wl_list_remove(&server.new_output.link);
    c.wl_list_remove(&server.new_input.link);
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

    c.wl_display_destroy_clients(wl_display);
    for (server.ghosts.items) |g| g.deinit();
    server.ghosts.clearRetainingCapacity();
    for (server.layer_fades.items) |lf| lf.deinit();
    server.layer_fades.clearRetainingCapacity();
    c.wlr_scene_node_destroy(&scene.*.tree.node);
    c.wlr_xcursor_manager_destroy(cursor_mgr);
    c.wlr_cursor_destroy(cursor);
    c.wlr_allocator_destroy(wlr_alloc);
    c.wlr_renderer_destroy(renderer);
    c.wlr_backend_destroy(backend);
}
