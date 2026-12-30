# PortableWM

**PortableWM** is an experimental, self-contained Wayland compositor written in **Zig** on top of **wlroots 0.20** and **scenefx 0.5**, featuring three live-switchable per-workspace window modes (**Tiling**, **Floating**, and **Infinite 2D Canvas** with custom GLSL shaders) and full **XWayland + FPS gaming** support.

---

## Why PortableWM? (Project Goal)

Most Linux window managers scatter configs, themes, wallpapers, scripts, and helper daemons across `~/.config`, `~/.local/share`, and `/etc`. Moving your desktop to another machine — or testing a compositor without polluting your main setup — quickly turns into dotfiles gymnastics.

PortableWM is built around three simple ideas:

1. **Everything in one portable folder**  
   The binary (`bin/`), configuration & GLSL shaders (`config/`), wallpapers & assets (`assets/`), and runtime state/logs (`state/`) all live inside a single self-locating directory. You can move or rename the folder anywhere and run `./run.sh` without editing hardcoded paths.
2. **Strict XDG isolation without breaking your apps**  
   `run.sh` redirects `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, and `XDG_CACHE_HOME` into PortableWM's own subdirectories for the compositor itself. Whenever PortableWM launches a user application (`kitty`, browser, editor, Steam, etc.), it restores the host user's original `XDG_*` paths so your personal profiles remain untouched.
3. **Batteries-included base (FreeBSD-style)**  
   Core desktop essentials — a native PNG/JPEG/WebP wallpaper engine, a PAM lockscreen, smooth animations, GPU rounded corners, custom Canvas GLSL shaders, and `tiling`/`floating`/`canvas` modes — are built directly into the compositor instead of relying on external background daemons like `hyprpaper` or `swaylock`.

---

## Features

- **Three Per-Workspace Window Modes (`Mod+M` to cycle live):**
  - **Tiling** (default): cursor-aware `dwindle` BSP spiral tiling and `i3` manual split tree (`Mod+L` toggle, `Mod+H` / `Mod+S` / `Mod+E` splits)
  - **Floating**: free cascading windows with `Mod+LMB` drag and `Mod+RMB` resize
  - **Infinite 2D Canvas**:
    - Smooth camera panning (`Mod+Middle Drag`, `Mod+Left Drag` on background, `Mod+Scroll`, `Mod+Shift+Scroll`), focus auto-centering (`Mod+Arrows`, `Mod+Tab`, `Mod+C`)
    - Smooth zero-drift **Canvas Zoom (`0.20x`–`1.50x`)** toward cursor (`Mod+Ctrl+Scroll`, `Mod+-` / `Mod+=` / `Mod+0`) and **Fit-All Overview (`Mod+Z`)**
    - **GPU supersampled + CAS-sharpened window proxy** for crisp downscaled text and glitch-free GTK3/GTK4 CSD & multi-subsurface rendering/clicking while zoomed
    - **Custom Canvas GLSL fragment shaders** (`config/shaders/*.glsl`) with live hot-reload (`Mod+R`), live toggle (`Mod+G`), automatic VFR idle detection, and 3 built-in presets (`canvas_grid.glsl`, `canvas_aurora.glsl`, `canvas_synthwave.glsl`)
- **XWayland & Gaming Support:**
  - Lazy on-demand **XWayland** (`xwayland = on`) with managed windows, override-redirect popups/menus (Steam, Proton, Wine, legacy X11), and auto-floating dialogs
  - **FPS mouse capture** (`wp-relative-pointer-v1` + `wp-pointer-constraints-v1` `LOCKED` & `CONFINED`) for 360° raw camera look in TF2 and 3D games
  - Zero-copy **Direct Scanout**, on-demand **VRR** (`adaptive_sync = fullscreen`), and async page-flips (`wp-tearing-control-v1`, `allow_tearing = fullscreen`)
- **Hardware Acceleration & Rendering (`scenefx 0.5`):**
  - Nanosecond VBlank `FrameClock` (`wlr_output.events.present`), VFR (`vfr = on`), optional manual frame pacing (`max_render_time`), 1 MiB client socket buffers
  - Explicit Sync (`wp-linux-drm-syncobj-v1`) + GPU-side implicit DMA-BUF sync bridge (`drm_syncobj` timeline import) for flicker-free NVIDIA & Vulkan browser rendering
  - GPU anti-aliased rounded window corners, hollow rounded borders, spring animations, solid close swoop, and Rofi Alpha-In / Alpha-Out layer fades
- **Input, Shell & Built-in Essentials:**
  - 9 independent workspaces (`Mod+1..9`, `Mod+Shift+1..9`), fullscreen (`Mod+F`), live config hot-reload (`Mod+R`)
  - Configurable XKB keyboard layouts (`kb_layout`, `kb_variant`, `kb_options`, `next_layout`) and layout-independent custom keybindings
  - Built-in wallpaper renderer (PNG, JPEG, WebP) and **PAM lockscreen** (`Mod+X`)
  - Full Wayland shell integration: `wlr-layer-shell-v1`, `ext-workspace-v1`, `wlr-foreign-toplevel-management-v1` (Waybar, Rofi, Wofi, Dunst), screenshots & clipboard (`grim`, `slurp`, `wl-copy`, `cliphist`), `xdg-shell` v6, `xdg-decoration-v1`, `xdg-activation-v1`, `wp-cursor-shape-v1`, `wp-viewporter`, `wp-fractional-scale-v1`, `wp-alpha-modifier-v1`, `wp-color-representation-v1`, `wp-fixes`

---

## Installation Guide (Arch Linux)

> **Tested stack:** Zig `0.17.x`, wlroots `0.20.x`, scenefx `0.5.x`, Arch Linux.

### Method 1: Arch Package via `PKGBUILD` (Recommended)

`makepkg` automatically installs build/runtime dependencies, compiles an optimized `ReleaseSafe` binary, registers the `/usr/bin/portablewm` command, and installs the SDDM/GDM Wayland session entry:

```bash
git clone https://github.com/davidykmisha2015-prog/PortableWM
cd PortableWM/packaging/arch
makepkg -si
```

Optional apps used by default shortcuts / status bar / screenshots:
```bash
sudo pacman -S --needed kitty rofi wofi waybar dunst grim slurp wl-clipboard
```

**Running after `PKGBUILD` install:**
- **Display Manager (SDDM / GDM):** log out and pick **PortableWM** from the session list.
- **Nested inside Hyprland / Sway / GNOME:** `PORTABLEWM_MOD=alt portablewm`
- **From a TTY:** `portablewm`

When installed system-wide (`/opt/portablewm`), PortableWM automatically creates an isolated single-folder home at `~/PortableWM/` (`config/`, `config/shaders/`, `assets/`, `state/` — overrideable via `PORTABLEWM_HOME`), keeping your `~/.config` and `~/.local` untouched.

To uninstall later:
```bash
sudo pacman -Rns portablewm
```

---

### Method 2: Manual Build (100% Portable Single-Folder Mode)

Use this mode if you want everything — binary, config, shaders, assets, and logs — inside one movable folder (e.g. `~/PortableWM` or a USB drive) with zero system files.

#### 1. Install Dependencies

```bash
sudo pacman -S --needed \
  zig \
  wlroots0.20 \
  scenefx \
  wayland \
  wayland-protocols \
  xorg-xwayland \
  libxkbcommon \
  pixman \
  libpng \
  libjpeg-turbo \
  libwebp \
  pam \
  kitty
```

Verify toolchain versions:
```bash
zig version && pkg-config --modversion wlroots-0.20 scenefx-0.5
```

#### 2. Clone & Build

```bash
git clone https://github.com/davidykmisha2015-prog/PortableWM.git
cd PortableWM
zig build -Doptimize=ReleaseSafe
```

This generates protocol headers via `wayland-scanner`, compiles the compositor, and writes the executable to `bin/portablewm`.

#### 3. Run

- **Nested inside an existing Wayland desktop** (`Alt` as `Mod` to avoid host `Super` conflicts):
  ```bash
  PORTABLEWM_MOD=alt ./run.sh
  ```
- **Bare metal from a TTY** (`Ctrl+Alt+F3`, log in, uses `Super` as `Mod`):
  ```bash
  ./run.sh
  ```
- **Optional manual SDDM session registration:**
  ```bash
  sed "s|/path/to/PortableWM|$PWD|g" portablewm.desktop | sudo tee /usr/share/wayland-sessions/portablewm.desktop > /dev/null
  ```

---

### Verify XDG Isolation

Inside a `kitty` terminal opened within PortableWM:

```bash
# User apps receive your real host profile ($HOME/.config)
env | grep -E '^XDG_(CONFIG|DATA|STATE|CACHE)_HOME='

# PortableWM itself stays isolated inside its own directory
tr '\0' '\n' < /proc/$(pgrep -n portablewm)/environ | grep -E '^XDG_(CONFIG|DATA|STATE|CACHE)_HOME='
```

---

## Directory Layout

```text
PortableWM/
├── assets/               # Bundled assets (default gradient wallpaper.png, optional icons/)
├── bin/                  # Compiled portablewm binary (manual build)
├── config/               # Isolated XDG_CONFIG_HOME (portablewm.conf + shaders/*.glsl)
│   └── shaders/          # Built-in Canvas GLSL shaders (grid, aurora, synthwave)
├── packaging/
│   └── arch/
│       └── PKGBUILD      # Official Arch Linux package build script
├── src/                  # Zig compositor + C helpers (wallpaper, PAM lock, DMA-BUF sync, Canvas GLSL)
├── state/                # Isolated XDG_STATE_HOME, cache, and session log
├── build.zig             # Zig 0.17 build configuration
├── run.sh                # Launcher (auto-detects portable folder vs /opt/portablewm install)
└── portablewm.desktop    # Wayland session template
```

---

## Keybindings

Default `Mod` is **`Super`** (or **`Alt`** when started with `PORTABLEWM_MOD=alt`).

| Shortcut | Action |
| :--- | :--- |
| `Mod + Enter` | Open terminal (`kitty`) |
| `Mod + D` / `Mod + Space` | Open launcher (`rofi` / `wofi`) |
| `Mod + Q` | Close focused window |
| `Mod + M` | Cycle workspace mode (`tiling` → `floating` → `canvas`) |
| `Mod + C` | (`canvas`) Center camera on active window |
| `Mod + Z` | (`canvas`) Toggle fit-all Canvas Overview |
| `Mod + Ctrl + Scroll` / `Mod + -` / `Mod + =` / `Mod + 0` | (`canvas`) Zoom toward cursor / step out / step in / reset `1.0x` |
| `Mod + Middle Drag` / `Mod + Left Drag` (on bg) / `Mod + Scroll` | (`canvas`) Pan infinite 2D canvas (`Mod+Shift+Scroll` horizontal) |
| `Mod + G` | (`canvas`) Toggle custom GLSL shader on/off |
| `Mod + J` / `Mod + K` / `Mod + Tab` | Cycle window focus |
| `Mod + Left / Right / Up / Down` | Focus nearest window in direction |
| `Mod + 1..9` / `Mod + Shift + 1..9` | Switch workspace / move window to workspace 1–9 |
| `Mod + V` | Toggle floating window (or return workspace to tiling) |
| `Mod + Left Drag` / `Mod + Right Drag` | Move / resize floating or canvas window |
| `Mod + F` | Toggle fullscreen |
| `Mod + L` | Switch tiling layout (`dwindle` ↔ `i3`) |
| `Mod + H` / `Mod + S` / `Mod + E` | (`i3`) Horizontal split / vertical split / flip split |
| `Mod + Shift + S` | Area screenshot to clipboard (`grim` + `slurp` + `wl-copy`) |
| `Mod + R` | Hot-reload `config/portablewm.conf` & Canvas GLSL shader |
| `Mod + X` | Lock screen (unlock with your Linux password via PAM) |
| `Mod + Escape` | Exit PortableWM |
| `Ctrl + Alt + F1..F12` | Switch TTY (bare metal) |

---

## Canvas GLSL Shaders (`config/shaders/`)

In **Canvas** mode, PortableWM renders your chosen GLSL ES fragment shader behind the windows (pausing automatically at `0%` GPU in `tiling`/`floating`/fullscreen). Edit any `.glsl` file and press **`Mod+R`** to hot-reload live.

Available uniforms:
- `varying vec2 v_uv;` — `0..1` screen UV (`(0,0)` top-left)
- `uniform vec2 u_resolution;` — viewport size in pixels
- `uniform vec2 u_camera;` — world top-left coordinate `(cam_x, cam_y)`
- `uniform float u_zoom;` — current canvas zoom (`0.20..1.50`)
- `uniform float u_time;` — elapsed seconds (shaders without `u_time` skip idle frames automatically)
- `uniform vec2 u_mouse;` — cursor position in screen pixels
- `uniform vec4 u_bg_color;` / `uniform vec4 u_accent_color;` — theme colors from `portablewm.conf`
- `uniform sampler2D u_wallpaper;` / `uniform vec2 u_wallpaper_size;` / `uniform float u_has_wallpaper;`

---

## Roadmap

- Multi-monitor independent workspaces and per-output configuration
- Window rules (auto-float, workspace assignment, opacity, tearing per `app_id` / `class`)
- Built-in IPC socket for external scripts and status bar integrations
