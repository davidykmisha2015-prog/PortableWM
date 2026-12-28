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
  - `dwindle` (default) — aspect-ratio BSP spiral tiling
  - `i3` — binary split tree with manual horizontal/vertical splits (`Mod+H`, `Mod+S`) and split flipping (`Mod+E`)
  - Live layout switching (`Mod+L`), floating windows (`Mod+V`, `Mod+LMB` drag, `Mod+RMB` resize), and fullscreen (`Mod+F`)
- **Visuals & Animations (`scenefx 0.5`):**
  - GPU anti-aliased rounded window corners and hollow rounded borders (transparent terminals stay clean)
  - Cubic Bézier zoom-in, zoom-out, tile glide, and fade animations with configurable durations
- **Built-in Essentials:**
  - In-process wallpaper renderer (PNG, JPEG, WebP via `libpng`, `libjpeg`, `libwebp`) with GPU aspect-fill (`cover`) scaling
  - Built-in **PAM lockscreen** (`Mod+X`) with full input isolation
- **Wayland Ecosystem:**
  - `wlr-layer-shell-v1` (exclusive zones + keyboard focus for **Waybar**, **Rofi**, **Wofi**, **Dunst**)
  - `xdg-shell` v6, `xdg-decoration-v1` (SSD), `xdg-activation-v1`, `xdg-output-v1`, `wp-cursor-shape-v1`, `wp-viewporter`, `wp-fractional-scale-v1`, `primary-selection-v1`
  - Auto-selects maximum monitor refresh rate (`refresh_rate = max`) + optional VRR (`adaptive_sync`) on bare metal
  - Live config hot-reload (`Mod+R`) and bare-metal VT switching (`Ctrl+Alt+F1..F12`)

---

## Installation Guide (Arch Linux)

> **Tested stack:** Zig `0.17.x`, wlroots `0.20.x`, scenefx `0.5.x`, Arch Linux.

### 1. Install Dependencies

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

Optional tools used by default keybinds / desktop bar:
```bash
sudo pacman -S --needed rofi wofi waybar dunst
```

Verify your toolchain versions:
```bash
zig version && pkg-config --modversion wlroots-0.20 scenefx-0.5
```

### 2. Clone the Repository

```bash
git clone https://github.com/<your-username>/PortableWM.git
cd PortableWM
```

### 3. Build

```bash
zig build -Doptimize=ReleaseSafe
```

This generates protocol headers via `wayland-scanner`, compiles the compositor, and places the executable directly at `bin/portablewm`.

### 4. Run PortableWM

Choose whichever launch mode fits you best:

#### Option A: Nested inside an existing Wayland desktop (recommended for first test)

Use `PORTABLEWM_MOD=alt` so keybindings don't clash with your host compositor's `Super` key:

```bash
PORTABLEWM_MOD=alt ./run.sh
```

#### Option B: Bare metal directly from a TTY (100% portable, zero system files)

1. Switch to a free TTY (e.g. `Ctrl+Alt+F3`) and log in.
2. Run:
   ```bash
   cd /path/to/PortableWM
   ./run.sh
   ```
   *(Default modifier on bare metal is `Super`.)*

#### Option C: Add as an SDDM / Display Manager Session

Run this inside your `PortableWM` directory to register it with SDDM (substituting the real path automatically):

```bash
sed "s|/path/to/PortableWM|$PWD|g" portablewm.desktop | sudo tee /usr/share/wayland-sessions/portablewm.desktop > /dev/null
```

Then log out and select **PortableWM** in your display manager.  
Session logs are automatically written to `state/portablewm.log`.

To remove the SDDM session later:
```bash
sudo rm /usr/share/wayland-sessions/portablewm.desktop
```

### 5. Verify XDG Isolation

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
├── assets/          # Bundled assets (default gradient wallpaper.png, optional icons/)
├── bin/             # Compiled portablewm binary
├── config/          # Isolated XDG_CONFIG_HOME (portablewm.conf)
├── src/             # Zig compositor + C helpers (wallpaper decoder, PAM lock)
├── state/           # Isolated XDG_STATE_HOME, cache, and session log
├── build.zig        # Zig 0.17 build configuration
├── run.sh           # Portable launcher with XDG isolation
└── portablewm.desktop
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
| `Mod + V` | Toggle floating mode |
| `Mod + Left Drag` | Move floating window |
| `Mod + Right Drag` | Resize floating window |
| `Mod + F` | Toggle fullscreen |
| `Mod + L` | Switch layout (`dwindle` ↔ `i3`) |
| `Mod + H` / `Mod + S` | (`i3`) Set next split horizontal / vertical |
| `Mod + E` | (`i3`) Flip split direction of active container |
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

# Animation durations in ms (0 to disable)
fade_duration_ms = 200
zoom_animation = on
zoom_duration_ms = 280
zoom_ratio = 0.85

# Monitor refresh rate on real hardware: "max" or target Hz (e.g. 165, 120, 60)
refresh_rate = max
adaptive_sync = off
```

---

## Roadmap

- Configurable `terminal` / `launcher` / custom keybinds in `portablewm.conf`
- Workspaces (`Mod+1..9` and `Mod+Shift+1..9`)
- Optional `wlr_xwayland` support for legacy X11 applications (e.g. Steam)
- Optional self-contained `lib/` bundling for cross-distro USB portability
