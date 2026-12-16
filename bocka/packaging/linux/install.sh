#!/bin/sh
# Puts the Linux app in your home folder: the program in ~/.local/lib/xyntetik-bocka, a
# xyntetik-bocka command in ~/.local/bin, and a launcher with its icon for the applications menu.
# Nothing here needs root. Run it from the repository root after `make linux`, or let `make linux-install`.
#
#   sh packaging/linux/install.sh            # install
#   sh packaging/linux/install.sh uninstall  # remove what it put there (~/.config/bocka stays)
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
lib="$HOME/.local/lib/xyntetik-bocka"
bin="$HOME/.local/bin"
data="${XDG_DATA_HOME:-$HOME/.local/share}"
launcher="$data/applications/com.xyntetik.bocka.desktop"
icon="$data/icons/hicolor/scalable/apps/com.xyntetik.bocka.svg"

if [ "${1:-}" = "uninstall" ]; then
    rm -rf "$lib"
    rm -f "$bin/xyntetik-bocka" "$launcher" "$icon"
    command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$data/applications" >/dev/null 2>&1 || true
    command -v gtk4-update-icon-cache >/dev/null 2>&1 && gtk4-update-icon-cache -f -q -t "$data/icons/hicolor" >/dev/null 2>&1 || true
    echo "removed the app, its command, its launcher and its icon; ~/.config/bocka is as it was"
    exit 0
fi

program=$(cd "$root" && swift build -c release --show-bin-path)/xyntetik-bocka
if [ ! -x "$program" ]; then
    echo "no program at $program: run 'make linux' first" >&2
    exit 1
fi

mkdir -p "$lib" "$bin" "$(dirname "$launcher")" "$(dirname "$icon")"
# Beside its place first, then renamed over it: a copy that is running keeps the file it has open.
cp "$program" "$lib/.xyntetik-bocka.installing"
mv -f "$lib/.xyntetik-bocka.installing" "$lib/xyntetik-bocka"
ln -sf "$lib/xyntetik-bocka" "$bin/xyntetik-bocka"
python3 "$root/packaging/linux/make-icon.py" "$icon" >/dev/null
cat > "$launcher" <<LAUNCHER
[Desktop Entry]
Type=Application
Name=Xyntetik Bocka
Comment=One plan that you and your coding agents both work from
Exec=$lib/xyntetik-bocka
Icon=com.xyntetik.bocka
Terminal=false
Categories=Development;
StartupWMClass=com.xyntetik.bocka
LAUNCHER
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$data/applications" >/dev/null 2>&1 || true
command -v gtk4-update-icon-cache >/dev/null 2>&1 && gtk4-update-icon-cache -q -t "$data/icons/hicolor" >/dev/null 2>&1 || true
echo "installed $lib/xyntetik-bocka"
echo "open Xyntetik Bocka from the applications menu, or run: xyntetik-bocka"
