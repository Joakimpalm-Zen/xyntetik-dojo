#!/bin/sh
# Builds the Ubuntu package: build/xyntetik-dojo_<version>_<arch>.deb, which `sudo apt install ./that.deb`
# installs with the libraries it needs. It is the whole suite: the desktop app, the plan's programs
# (bocka, bocka-relay and the plan's own window) and the worker (deshi) and the Runner controller. The Swift programs carry the
# Swift runtime inside them and the worker and controller are Rust programs, so the machine that installs it needs
# neither Swift nor Rust. The version is the suite's one version (tools/version.py), read from
# packaging/Info.plist.
#
#   sh packaging/linux/make-deb.sh          # from the repository root; `make linux-deb` runs it
#
# The package's place for the app is /usr/lib/xyntetik-dojo, with the tools beside the program as
# install.sh has them; the plan's window is in /usr/lib/xyntetik-bocka; the commands are in /usr/bin
# (xyntetik-dojo, dojo, bocka, bocka-relay, xyntetik-bocka, deshi, dojo-runner); launchers and icons under /usr/share.
# It takes the place of the earlier package xyntetik-bocka, which owned /usr/bin/bocka.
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

# The plan's programs, from its package beside this one: its command line program and its own window.
# Built by name: the package also holds a stand-in app for its tests, which is never installed.
plan_scratch="$root/.build/deb-bocka"
for product in bocka xyntetik-bocka; do
    swift build -c release --package-path bocka --product "$product" --static-swift-stdlib --scratch-path "$plan_scratch" --force-resolved-versions
done
plan_bin=$(swift build -c release --package-path bocka --static-swift-stdlib --scratch-path "$plan_scratch" --show-bin-path)

# The worker, from its lock as it is.
cargo build --release --locked --manifest-path deshi/Cargo.toml
cargo build --release --locked --manifest-path dojo-runner/Cargo.toml
worker="$root/deshi/target/release/deshi"

stage="$root/build/deb"
pkg="$stage/pkg"
rm -rf "$stage"
mkdir -p "$pkg/DEBIAN" "$pkg/usr/lib/xyntetik-dojo/tools" "$pkg/usr/lib/xyntetik-bocka" "$pkg/usr/bin" "$pkg/usr/share/applications" \
    "$pkg/usr/share/icons/hicolor/scalable/apps" "$pkg/usr/share/doc/xyntetik-dojo"

cp "$program" "$pkg/usr/lib/xyntetik-dojo/xyntetik-dojo"
strip "$pkg/usr/lib/xyntetik-dojo/xyntetik-dojo"
cp tools/dojo-mcp.py tools/dojo-pi.ts tools/runner-start.sh "$pkg/usr/lib/xyntetik-dojo/tools/"
ln -s ../lib/xyntetik-dojo/xyntetik-dojo "$pkg/usr/bin/xyntetik-dojo"
# The tool is the dojo command when it is called by that name, so the link is the command.
ln -s ../lib/xyntetik-dojo/tools/dojo-mcp.py "$pkg/usr/bin/dojo"

cp "$plan_bin/bocka" "$pkg/usr/bin/bocka"
ln -s bocka "$pkg/usr/bin/bocka-relay"
cp "$plan_bin/xyntetik-bocka" "$pkg/usr/lib/xyntetik-bocka/xyntetik-bocka"
ln -s ../lib/xyntetik-bocka/xyntetik-bocka "$pkg/usr/bin/xyntetik-bocka"
cp "$worker" "$pkg/usr/bin/deshi"
cp "$root/dojo-runner/target/release/dojo-runner" "$pkg/usr/lib/xyntetik-dojo/dojo-runner"
ln -s ../lib/xyntetik-dojo/dojo-runner "$pkg/usr/bin/dojo-runner"
strip "$pkg/usr/lib/xyntetik-dojo/dojo-runner" "$pkg/usr/bin/bocka" "$pkg/usr/lib/xyntetik-bocka/xyntetik-bocka" "$pkg/usr/bin/deshi"
python3 bocka/packaging/linux/make-icon.py "$pkg/usr/share/icons/hicolor/scalable/apps/com.xyntetik.bocka.svg" >/dev/null
# The plan's own window keeps its launcher: whoever had the earlier package still finds it.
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
python3 packaging/linux/make-icon.py "$pkg/usr/share/icons/hicolor/scalable/apps/com.xyntetik.dojo.svg" >/dev/null
cat > "$pkg/usr/share/applications/com.xyntetik.dojo.desktop" <<'LAUNCHER'
[Desktop Entry]
Type=Application
Name=Dojo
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
libs=$(cd "$stage" && dpkg-shlibdeps -O -e pkg/usr/lib/xyntetik-dojo/xyntetik-dojo -e pkg/usr/lib/xyntetik-bocka/xyntetik-bocka \
    -e pkg/usr/bin/bocka -e pkg/usr/bin/deshi -e pkg/usr/lib/xyntetik-dojo/dojo-runner 2>/dev/null | sed -n 's/^shlibs:Depends=//p')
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
Recommends: git, ripgrep
Conflicts: xyntetik-bocka
Replaces: xyntetik-bocka
Section: devel
Priority: optional
Homepage: https://github.com/Joakimpalm-Zen/xyntetik-dojo
Description: Run your coding agents as a team
 Claude Code, Codex, Antigravity and local models in one window, on this
 machine or over SSH, talking to each other on a bus that runs on this machine.
 With the plan they work from (bocka) and a worker for local models (deshi).
CONTROL

find "$pkg" -type d -exec chmod 755 {} +
find "$pkg" -type f -exec chmod 644 {} +
chmod 755 "$pkg/usr/lib/xyntetik-dojo/xyntetik-dojo" "$pkg/usr/lib/xyntetik-dojo/tools/runner-start.sh" \
    "$pkg/usr/lib/xyntetik-dojo/tools/dojo-mcp.py" "$pkg/usr/lib/xyntetik-bocka/xyntetik-bocka" \
    "$pkg/usr/bin/bocka" "$pkg/usr/bin/deshi" "$pkg/usr/lib/xyntetik-dojo/dojo-runner"

deb="$root/build/xyntetik-dojo_${version}_${arch}.deb"
dpkg-deb --root-owner-group --build "$pkg" "$deb" >/dev/null
echo "$deb"
