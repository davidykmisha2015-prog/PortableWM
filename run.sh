#!/usr/bin/env bash
set -euo pipefail

# Resolve real installation directory (works through /usr/bin/portablewm symlink too)
SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
INSTALL_ROOT="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"

# Portable mode when folder is writable (e.g. ~/PortableWM or USB drive);
# System-package mode (/opt/portablewm) keeps user config/assets/state in ~/PortableWM
if [[ -w "$INSTALL_ROOT" ]]; then
    ROOT="$INSTALL_ROOT"
else
    ROOT="${PORTABLEWM_HOME:-$HOME/PortableWM}"
fi

mkdir -p \
    "$ROOT/config" \
    "$ROOT/assets" \
    "$ROOT/state/data" \
    "$ROOT/state/cache"

# Seed default config and wallpaper on first run in system-installed mode
if [[ "$ROOT" != "$INSTALL_ROOT" ]]; then
    if [[ ! -f "$ROOT/config/portablewm.conf" && -f "$INSTALL_ROOT/config/portablewm.conf" ]]; then
        cp "$INSTALL_ROOT/config/portablewm.conf" "$ROOT/config/portablewm.conf"
    fi
    if [[ ! -f "$ROOT/assets/wallpaper.png" && -f "$INSTALL_ROOT/assets/wallpaper.png" ]]; then
        cp "$INSTALL_ROOT/assets/wallpaper.png" "$ROOT/assets/wallpaper.png"
    fi
    if [[ -d "$INSTALL_ROOT/config/shaders" ]]; then
        mkdir -p "$ROOT/config/shaders"
        for sh in "$INSTALL_ROOT"/config/shaders/*.glsl; do
            [[ -f "$sh" ]] || continue
            local_sh="$ROOT/config/shaders/$(basename -- "$sh")"
            if [[ ! -f "$local_sh" ]]; then
                cp "$sh" "$local_sh"
            fi
        done
    fi
fi

# Save original host XDG paths so user apps (e.g. kitty) keep their real profiles
export PORTABLEWM_ROOT="$ROOT"
export PORTABLEWM_HOST_XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
export PORTABLEWM_HOST_XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
export PORTABLEWM_HOST_XDG_STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
export PORTABLEWM_HOST_XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
export PORTABLEWM_HOST_XDG_DATA_DIRS="${XDG_DATA_DIRS:-}"

# Isolate XDG directories for PortableWM and its future shell components
export XDG_CONFIG_HOME="$ROOT/config"
export XDG_DATA_HOME="$ROOT/state/data"
export XDG_STATE_HOME="$ROOT/state"
export XDG_CACHE_HOME="$ROOT/state/cache"
export XDG_DATA_DIRS="$ROOT/assets:$INSTALL_ROOT/assets:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"

# Keep host and system cursor themes discoverable despite XDG_DATA_HOME isolation
export XCURSOR_PATH="${XCURSOR_PATH:-$ROOT/assets/icons:$INSTALL_ROOT/assets/icons:$PORTABLEWM_HOST_XDG_DATA_HOME/icons:$HOME/.icons:/usr/share/icons}"
export XDG_SESSION_TYPE="wayland"
export XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-PortableWM}"

BIN="$INSTALL_ROOT/bin/portablewm"
if [[ ! -x "$BIN" ]]; then
    echo "PortableWM binary not found at $BIN" >&2
    echo "Build it first with: zig build -Doptimize=ReleaseSafe" >&2
    exit 1
fi

# When launched from a display manager (e.g. SDDM), record session logs in state/
if [[ ! -t 1 ]]; then
    exec >"$ROOT/state/portablewm.log" 2>&1
fi

exec "$BIN" "$@"
