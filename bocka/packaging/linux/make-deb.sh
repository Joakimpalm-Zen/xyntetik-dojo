#!/bin/sh
# Builds the Ubuntu package: build/xyntetik-bocka_<version>_<arch>.deb, which `sudo apt install ./that.deb`
# installs with the libraries it needs. Both xyntetik-bocka (the GTK 4 window) and bocka (the CLI, plus
# bocka-relay) are included, with the Swift runtime linked in.
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"

version=$(python3 - <<'PY'
import plistlib
with open("packaging/Info.plist", "rb") as f:
    print(plistlib.load(f)["CFBundleShortVersionString"])
PY
)
arch=$(dpkg --print-architecture)

scratch="$root/.build/deb"
swift build -c release --static-swift-stdlib --scratch-path "$scratch"
binpath=$(swift build -c release --static-swift-stdlib --scratch-path "$scratch" --show-bin-path)
program="$binpath/xyntetik-bocka"
cli="$binpath/bocka"

stage="$root/build/deb"
pkg="$stage/pkg"
rm -rf "$stage"
mkdir -p "$pkg/DEBIAN" "$pkg/usr/lib/xyntetik-bocka" "$pkg/usr/bin" "$pkg/usr/share/applications" \
    "$pkg/usr/share/icons/hicolor/scalable/apps" "$pkg/usr/share/doc/xyntetik-bocka"

cp "$program" "$pkg/usr/lib/xyntetik-bocka/xyntetik-bocka"
strip "$pkg/usr/lib/xyntetik-bocka/xyntetik-bocka"
cp "$cli" "$pkg/usr/bin/bocka"
strip "$pkg/usr/bin/bocka"
ln -s bocka "$pkg/usr/bin/bocka-relay"
ln -s ../lib/xyntetik-bocka/xyntetik-bocka "$pkg/usr/bin/xyntetik-bocka"
python3 packaging/linux/make-icon.py "$pkg/usr/share/icons/hicolor/scalable/apps/com.xyntetik.bocka.svg" >/dev/null
cat > "$pkg/usr/share/applications/com.xyntetik.bocka.desktop" <<'LAUNCHER'
[Desktop Entry]
Type=Application
Name=Xyntetik Bocka
Comment=One plan that you and your coding agents both work from
Exec=/usr/lib/xyntetik-bocka/xyntetik-bocka
Icon=com.xyntetik.bocka
Terminal=false
Categories=Development;
StartupWMClass=com.xyntetik.bocka
LAUNCHER
cat > "$pkg/usr/share/doc/xyntetik-bocka/copyright" <<'COPYRIGHT'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: Xyntetik Bocka
Source: https://github.com/Joakimpalm-Zen/xyntetik-bocka

Files: *
Copyright: Joakim Palm
License: Apache-2.0
 On Debian and Ubuntu the full text of the Apache License 2.0 is in
 /usr/share/common-licenses/Apache-2.0.
COPYRIGHT

mkdir -p "$stage/debian"
printf 'Source: xyntetik-bocka\n\nPackage: xyntetik-bocka\nArchitecture: any\n' > "$stage/debian/control"
libs=$(cd "$stage" && dpkg-shlibdeps -O -e pkg/usr/lib/xyntetik-bocka/xyntetik-bocka -e pkg/usr/bin/bocka 2>/dev/null | sed -n 's/^shlibs:Depends=//p')
if [ -z "$libs" ]; then
    echo "dpkg-shlibdeps named no libraries" >&2
    exit 1
fi

size=$(du -sk "$pkg/usr" | cut -f1)
cat > "$pkg/DEBIAN/control" <<CONTROL
Package: xyntetik-bocka
Version: $version
Architecture: $arch
Maintainer: Joakimpalm-Zen <https://github.com/Joakimpalm-Zen/xyntetik-bocka/issues>
Installed-Size: $size
Depends: $libs
Section: devel
Priority: optional
Homepage: https://github.com/Joakimpalm-Zen/xyntetik-bocka
Description: One plan that you and your coding agents both work from
 Plain text files in a folder you choose, a native GTK 4 window for you and a
 bocka command for your coding agents, both reading and writing the same items.
CONTROL

find "$pkg" -type d -exec chmod 755 {} +
find "$pkg" -type f -exec chmod 644 {} +
chmod 755 "$pkg/usr/lib/xyntetik-bocka/xyntetik-bocka" "$pkg/usr/bin/bocka"

deb="$root/build/xyntetik-bocka_${version}_${arch}.deb"
dpkg-deb --root-owner-group --build "$pkg" "$deb" >/dev/null
echo "$deb"
