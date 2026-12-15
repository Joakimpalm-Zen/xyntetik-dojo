#!/bin/sh
# Builds the Ubuntu package: build/xyntetik-dojo_<version>_<arch>.deb, which `sudo apt install ./that.deb`
# installs with the libraries it needs. The program carries the Swift runtime inside it, so the machine
# that installs it needs no Swift. The version is the Mac app's, from packaging/Info.plist.
#
#   sh packaging/linux/make-deb.sh          # from the repository root; `make linux-deb` runs it
#
# The package's place for the app is /usr/lib/xyntetik-dojo, with the tools beside the program as
# install.sh has them, a xyntetik-dojo command in /usr/bin and the launcher and icon under /usr/share.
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

# A build folder of its own: the runtime is linked in here and not in the build `make linux` keeps.
scratch="$root/.build/deb"
swift build -c release --product xyntetik-dojo --static-swift-stdlib --scratch-path "$scratch" --force-resolved-versions
python3 tools/notices.py --checkouts "$scratch/checkouts"
program=$(swift build -c release --static-swift-stdlib --scratch-path "$scratch" --show-bin-path)/xyntetik-dojo

stage="$root/build/deb"
pkg="$stage/pkg"
rm -rf "$stage"
mkdir -p "$pkg/DEBIAN" "$pkg/usr/lib/xyntetik-dojo/tools" "$pkg/usr/bin" "$pkg/usr/share/applications" \
    "$pkg/usr/share/icons/hicolor/scalable/apps" "$pkg/usr/share/doc/xyntetik-dojo"

cp "$program" "$pkg/usr/lib/xyntetik-dojo/xyntetik-dojo"
strip "$pkg/usr/lib/xyntetik-dojo/xyntetik-dojo"
cp tools/dojo-mcp.py tools/dojo-pi.ts tools/runner-start.sh "$pkg/usr/lib/xyntetik-dojo/tools/"
ln -s ../lib/xyntetik-dojo/xyntetik-dojo "$pkg/usr/bin/xyntetik-dojo"
python3 packaging/linux/make-icon.py "$pkg/usr/share/icons/hicolor/scalable/apps/com.xyntetik.dojo.svg" >/dev/null
cat > "$pkg/usr/share/applications/com.xyntetik.dojo.desktop" <<'LAUNCHER'
[Desktop Entry]
Type=Application
Name=Xyntetik Dojo
Comment=Run your coding agents as a team
Exec=/usr/lib/xyntetik-dojo/xyntetik-dojo
Icon=com.xyntetik.dojo
Terminal=false
Categories=Development;
StartupWMClass=com.xyntetik.dojo
LAUNCHER
cat > "$pkg/usr/share/doc/xyntetik-dojo/copyright" <<'COPYRIGHT'
Upstream-Name: Xyntetik Dojo
Source: https://github.com/Joakimpalm-Zen/xyntetik-dojo

Files: *
Copyright: Joakim Palm
License: Apache-2.0
 On Debian and Ubuntu the full text of the Apache License 2.0 is in
 /usr/share/common-licenses/Apache-2.0.
COPYRIGHT
printf '\n' >> "$pkg/usr/share/doc/xyntetik-dojo/copyright"
cat THIRD-PARTY-NOTICES >> "$pkg/usr/share/doc/xyntetik-dojo/copyright"

# The libraries the program is linked to, as package names with the versions this build needs.
# dpkg-shlibdeps reads them from the program itself; it wants a debian/control beside it to run.
mkdir -p "$stage/debian"
printf 'Source: xyntetik-dojo\n\nPackage: xyntetik-dojo\nArchitecture: any\n' > "$stage/debian/control"
libs=$(cd "$stage" && dpkg-shlibdeps -O -e pkg/usr/lib/xyntetik-dojo/xyntetik-dojo 2>/dev/null | sed -n 's/^shlibs:Depends=//p')
if [ -z "$libs" ]; then
    echo "dpkg-shlibdeps named no libraries for $program" >&2
    exit 1
fi

size=$(du -sk "$pkg/usr" | cut -f1)
cat > "$pkg/DEBIAN/control" <<CONTROL
Package: xyntetik-dojo
Version: $version
Architecture: $arch
Maintainer: Joakimpalm-Zen <https://github.com/Joakimpalm-Zen/xyntetik-dojo/issues>
Installed-Size: $size
Depends: $libs, python3
Section: devel
Priority: optional
Homepage: https://github.com/Joakimpalm-Zen/xyntetik-dojo
Description: Run your coding agents as a team
 Claude Code, Codex, Antigravity and local models in one window, on this
 machine or over SSH, talking to each other on a bus that runs on this machine.
CONTROL

find "$pkg" -type d -exec chmod 755 {} +
find "$pkg" -type f -exec chmod 644 {} +
chmod 755 "$pkg/usr/lib/xyntetik-dojo/xyntetik-dojo" "$pkg/usr/lib/xyntetik-dojo/tools/runner-start.sh"

deb="$root/build/xyntetik-dojo_${version}_${arch}.deb"
dpkg-deb --root-owner-group --build "$pkg" "$deb" >/dev/null
echo "$deb"
