#!/bin/sh
# Puts the Linux app in your home folder: the program and its tools in ~/.local/lib/xyntetik-dojo, a
# xyntetik-dojo command in ~/.local/bin, and a launcher with its icon for the applications menu.
# Nothing here needs root. Run it from the repository root with Cargo after `make linux`, or let `make linux-install`.
#
#   sh packaging/linux/install.sh            # install
#   sh packaging/linux/install.sh uninstall  # remove what it put there (~/.dojo stays)
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
lib="$HOME/.local/lib/xyntetik-dojo"
bin="$HOME/.local/bin"
data="${XDG_DATA_HOME:-$HOME/.local/share}"
launcher="$data/applications/com.xyntetik.dojo.desktop"
icon="$data/icons/hicolor/scalable/apps/com.xyntetik.dojo.svg"

if [ "${1:-}" = "uninstall" ]; then
    rm -rf "$lib"
    rm -f "$bin/xyntetik-dojo" "$launcher" "$icon"
    echo "removed the app, its command, its launcher and its icon; ~/.dojo is as it was"
    exit 0
fi

program=$(cd "$root" && swift build -c release --show-bin-path)/xyntetik-dojo
if [ ! -x "$program" ]; then
    echo "no program at $program: run 'make linux' first" >&2
    exit 1
fi

cargo build --release --locked --manifest-path "$root/dojo-runner/Cargo.toml"
mkdir -p "$lib/tools" "$bin" "$(dirname "$launcher")" "$(dirname "$icon")"
# Beside its place first, then renamed over it: a copy that is running keeps the file it has open.
install -m 755 "$root/dojo-runner/target/release/dojo-runner" "$lib/.dojo-runner.installing"
mv -f "$lib/.dojo-runner.installing" "$lib/dojo-runner"
cp "$program" "$lib/.xyntetik-dojo.installing"
mv -f "$lib/.xyntetik-dojo.installing" "$lib/xyntetik-dojo"
cp "$root/tools/dojo-mcp.py" "$root/tools/dojo-pi.ts" "$root/tools/runner-start.sh" "$lib/tools/"
ln -sf "$lib/xyntetik-dojo" "$bin/xyntetik-dojo"
python3 "$root/packaging/linux/make-icon.py" "$icon" >/dev/null
cat > "$launcher" <<LAUNCHER
[Desktop Entry]
Type=Application
Name=Dojo
Comment=Run your coding agents as a team
Exec=$lib/xyntetik-dojo
Icon=com.xyntetik.dojo
Terminal=false
Categories=Development;
StartupWMClass=com.xyntetik.dojo
LAUNCHER
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$data/applications" >/dev/null 2>&1 || true
command -v gtk4-update-icon-cache >/dev/null 2>&1 && gtk4-update-icon-cache -q -t "$data/icons/hicolor" >/dev/null 2>&1 || true
echo "installed $lib/xyntetik-dojo"
echo "open Dojo from the applications menu, or run: xyntetik-dojo"
