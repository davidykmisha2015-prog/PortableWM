# PortableWM

**PortableWM** is an experimental, self-contained Wayland tiling compositor written in **Zig** on top of **wlroots 0.20** and **scenefx 0.5**.

---

## Why PortableWM? (Project Goal)

Most Linux window managers scatter configs, themes, wallpapers, scripts, and helper daemons across `~/.config`, `~/.local/share`, and `/etc`. Moving your desktop to another machine — or testing a compositor without polluting your main setup — quickly turns into dotfiles gymnastics.

PortableWM is built around three simple ideas:

1. **Everything in one portable folder**  
   The binary (`bin/`), configuration (`config/`), wallpapers & assets (`assets/`), and runtime state/logs (`state/`) all live inside a single self-locating directory. You can move or rename the folder anywhere and run `./run.sh` without editing hardcoded paths.
2. **Strict XDG isolation without breaking your apps**  
   `run.sh` redirects `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, and `XDG_CACHE_HOME` into PortableWM's own subdirectories for the compositor itself. Whenever PortableWM launches a user application (`kitty`, browser, editor, etc.), it restores the host user's original `XDG_*` paths so your personal profiles remain untouched.
3. **Batteries-included base (FreeBSD-style)**  
   Core desktop essentials — a native PNG/JPEG/WebP wallpaper engine, a PAM lockscreen, smooth animations, GPU rounded corners, and `dwindle`/`i3` tiling — are built directly into the compositor instead of relying on external background daemons like `hyprpaper` or `swaylock`.

---

## Features

- **Tiling & Window Management:**
  - `dwindle` (default) — cursor-aware aspect-ratio BSP spiral tiling
  - `i3` — cursor-aware binary split tree with manual horizontal/vertical splits (`Mod+H`, `Mod+S`) and split flipping (`Mod+E`)
  - Focus-follows-mouse + directional focus (`Mod+Left/Right/Up/Down`) with cursor warp
  - 9 independent workspaces (`Mod+1..9` to switch, `Mod+Shift+1..9` to move windows)
  - Live layout switching (`Mod+L`), floating windows (`Mod+V`, `Mod+LMB` drag, `Mod+RMB` resize), and fullscreen (`Mod+F`)
- **Input & Configuration:**
  - Configurable XKB keyboard layouts (`kb_layout`, `kb_variant`, `kb_options`, `next_layout`) with live hot-reload (`Mod+R`)
  - Fully customizable, layout-independent keybindings (`bind = MODS+KEY, ACTION [, ARG]`)
- **Visuals & Animations (`scenefx 0.5`):**
  - GPU anti-aliased rounded window corners and hollow rounded borders (transparent terminals stay clean)
  - Cubic Bézier zoom-in, zoom-out, tile glide, fade animations, and Rofi Alpha-In / Alpha-Out layer fades
- **Built-in Essentials:**
  - In-process wallpaper renderer (PNG, JPEG, WebP via `libpng`, `libjpeg`, `libwebp`) with GPU aspect-fill (`cover`) scaling
  - Built-in **PAM lockscreen** (`Mod+X`) with full input isolation
- **Wayland Ecosystem & Rendering:**
  - Explicit Sync (`wp-linux-drm-syncobj-v1`) + implicit DMA-BUF sync bridge for flicker-free NVIDIA & Vulkan browser rendering
  - Screenshots & clipboard protocols: `wlr-screencopy-v1`, `wlr-export-dmabuf-v1`, `wlr-data-control-v1`, `ext-data-control-v1` (`grim`, `slurp`, `wl-copy`, `cliphist`)
  - `wlr-layer-shell-v1`, `ext-workspace-v1`, and `wlr-foreign-toplevel-management-v1` (exclusive zones, clickable workspaces, and open-window taskbar for **Waybar**, **Rofi**, **Wofi**, **Dunst**)
  - `xdg-shell` v6, `xdg-decoration-v1` (SSD), `xdg-activation-v1`, `xdg-output-v1`, `wp-cursor-shape-v1`, `wp-viewporter`, `wp-fractional-scale-v1`, `wp-alpha-modifier-v1`, `primary-selection-v1`
  - Auto-selects maximum monitor refresh rate (`refresh_rate = max`) + optional VRR (`adaptive_sync`) on bare metal
  - Live config hot-reload (`Mod+R`) and bare-metal VT switching (`Ctrl+Alt+F1..F12`)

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

When installed system-wide (`/opt/portablewm`), PortableWM automatically creates an isolated single-folder home at `~/PortableWM/` (`config/`, `assets/`, `state/` — overrideable via `PORTABLEWM_HOME`), keeping your `~/.config` and `~/.local` untouched.

To uninstall later:
```bash
sudo pacman -Rns portablewm
```

---

### Method 2: Manual Build (100% Portable Single-Folder Mode)

Use this mode if you want everything — binary, config, assets, and logs — inside one movable folder (e.g. `~/PortableWM` or a USB drive) with zero system files.

#### 1. Install Dependencies

```bash
sudo pacman -S --needed \
  zig \
  wlroots0.20 \
  scenefx \
  wayland \
  wayland-protocols \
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
├── config/               # Isolated XDG_CONFIG_HOME (portablewm.conf)
├── packaging/
│   └── arch/
│       └── PKGBUILD      # Official Arch Linux package build script
├── src/                  # Zig compositor + C helpers (wallpaper decoder, PAM lock, DMA-BUF sync)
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
| `Mod + D` | Open launcher (`rofi -show drun`) |
| `Mod + Space` | Open launcher (`wofi --show drun`) |
| `Mod + Q` | Close focused window |
| `Mod + J` / `Mod + K` / `Mod + Tab` | Cycle window focus |
| `Mod + Left / Right / Up / Down` | Focus nearest window in direction |
| `Mod + 1..9` | Switch to workspace 1–9 |
| `Mod + Shift + 1..9` | Move focused window to workspace 1–9 |
| `Mod + V` | Toggle floating mode |
| `Mod + Left Drag` | Move floating window |
| `Mod + Right Drag` | Resize floating window |
| `Mod + F` | Toggle fullscreen |
| `Mod + L` | Switch layout (`dwindle` ↔ `i3`) |
| `Mod + H` / `Mod + S` | (`i3`) Set next split horizontal / vertical |
| `Mod + E` | (`i3`) Flip split direction of active container |
| `Mod + Shift + S` | Area screenshot to clipboard (`grim` + `slurp` + `wl-copy`) |
| `Mod + R` | Hot-reload `config/portablewm.conf` |
| `Mod + X` | Lock screen (unlock with your Linux password via PAM) |
| `Mod + Escape` | Exit PortableWM |
| `Ctrl + Alt + F1..F12` | Switch TTY (bare metal) |

---

## Configuration (`config/portablewm.conf`)

Edit `config/portablewm.conf` and press **`Mod+R`** to apply changes live without restarting:

```ini
# Tiling layout: dwindle (default) or i3 (switch live with Mod+L)
layout = dwindle

gap = 12
border_width = 2
corner_radius = 12
border_color_active = #9ca3af
border_color_inactive = #3f4451

# Built-in wallpaper (PNG/JPG/WebP; relative paths resolve from PortableWM root)
wallpaper = assets/wallpaper.png
background_color = #1c1f26

# Animations (durations in ms; 0 to disable)
fade_duration_ms = 180
zoom_animation = on
zoom_duration_ms = 340
zoom_ratio = 0.72

# Monitor refresh rate on bare metal: "max" or target Hz (e.g. 165, 120, 60)
refresh_rate = max
adaptive_sync = off

# Keyboard layouts (XKB) — reload live with Mod+R
kb_layout = us
# kb_layout = us,ua
# kb_options = grp:alt_shift_toggle
# kb_variant =

# Keybindings: bind = MODS+KEY, ACTION [, ARG]
bind = Mod+Return, exec, kitty
bind = Mod+D, exec, rofi -show drun
bind = Mod+Shift+S, exec, grim -g "$(slurp)" - | wl-copy
# bind = Mod+Shift+Space, next_layout

# Autostart programs on startup (supports "exec = ..." or "exec-once = ...")
exec = kitty
# exec = waybar
# exec = dunst
# exec = wl-paste --watch cliphist store
```

---

## Roadmap

- Optional `wlr_xwayland` support for legacy X11 applications (e.g. Steam)
- Multi-monitor workspace management and per-output configuration
- Optional self-contained `lib/` bundling for cross-distro USB portability
