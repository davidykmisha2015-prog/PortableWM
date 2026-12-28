#!/usr/bin/env bash
set -euo pipefail

# Resolve PortableWM root dynamically so the folder works from any path
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

mkdir -p \
    "$ROOT/bin" \
    "$ROOT/config" \
    "$ROOT/assets" \
    "$ROOT/state/data" \
    "$ROOT/state/cache"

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
export XDG_DATA_DIRS="$ROOT/assets:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"

# Keep host and system cursor themes discoverable despite XDG_DATA_HOME isolation
export XCURSOR_PATH="${XCURSOR_PATH:-$ROOT/assets/icons:$PORTABLEWM_HOST_XDG_DATA_HOME/icons:$HOME/.icons:/usr/share/icons}"
export XDG_SESSION_TYPE="wayland"
export XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-PortableWM}"

BIN="$ROOT/bin/portablewm"
if [[ ! -x "$BIN" ]]; then
    echo "PortableWM binary not found at $BIN" >&2
    echo "Build it first with: zig build" >&2
    exit 1
fi

# When launched from a display manager (e.g. SDDM), record session logs in state/
if [[ ! -t 1 ]]; then
    exec >"$ROOT/state/portablewm.log" 2>&1
fi

exec "$BIN" "$@"
