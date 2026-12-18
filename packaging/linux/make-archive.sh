#!/bin/sh
# Builds the archive of the suite's commands without the window, for a machine that has no desktop:
# build/xyntetik-dojo-cli_linux_<machine>.tar.gz. Unpacked it is one folder,
#
#   xyntetik-dojo-cli-<version>/
#     bin/dojo          -> ../lib/dojo/dojo-mcp.py
#     bin/bocka
#     bin/bocka-relay   -> bocka
#     bin/deshi
#     bin/dojo-runner
#     lib/dojo/         dojo-mcp.py, dojo-pi.ts, runner-start.sh
#     share/doc/        LICENSE, THIRD-PARTY-NOTICES, README.md
#     VERSION
#
# whose bin folder goes on the PATH. The file's name carries no version, so the address of the latest
# release's file stays the same; the folder and VERSION carry it. bocka has the Swift runtime inside
# it and deshi and dojo-runner are Rust programs: the machine needs neither Swift nor Rust, nor GTK. dojo needs
# python3, and a Dojo to talk to.
#
#   sh packaging/linux/make-archive.sh      # from the repository root; `make linux-archive` runs it
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"

version=$(python3 tools/version.py --check | sed -n 's/^version: \([0-9.]*\) in .*/\1/p')
if [ -z "$version" ]; then
    python3 tools/version.py --check >&2 || true
    echo "the suite's version is not one number; the archive is not built" >&2
    exit 1
fi
machine=$(uname -m)

# The same builds the package is made from: nothing is built twice when both are made.
plan_scratch="$root/.build/deb-bocka"
swift build -c release --package-path bocka --product bocka --static-swift-stdlib --scratch-path "$plan_scratch" --force-resolved-versions
plan_bin=$(swift build -c release --package-path bocka --static-swift-stdlib --scratch-path "$plan_scratch" --show-bin-path)
cargo build --release --locked --manifest-path deshi/Cargo.toml
cargo build --release --locked --manifest-path dojo-runner/Cargo.toml
python3 tools/notices.py

stage="$root/build/archive"
name="xyntetik-dojo-cli-$version"
top="$stage/$name"
rm -rf "$stage"
mkdir -p "$top/bin" "$top/lib/dojo" "$top/share/doc"

cp tools/dojo-mcp.py tools/dojo-pi.ts tools/runner-start.sh "$top/lib/dojo/"
ln -s ../lib/dojo/dojo-mcp.py "$top/bin/dojo"
cp "$plan_bin/bocka" "$top/bin/bocka"
ln -s bocka "$top/bin/bocka-relay"
cp "$root/deshi/target/release/deshi" "$top/bin/deshi"
cp "$root/dojo-runner/target/release/dojo-runner" "$top/bin/dojo-runner"
strip "$top/bin/dojo-runner" "$top/bin/bocka" "$top/bin/deshi"
cp LICENSE THIRD-PARTY-NOTICES README.md "$top/share/doc/"
printf '%s\n' "$version" > "$top/VERSION"

find "$top" -type d -exec chmod 755 {} +
find "$top" -type f -exec chmod 644 {} +
chmod 755 "$top/bin/dojo-runner" "$top/bin/bocka" "$top/bin/deshi" "$top/lib/dojo/dojo-mcp.py" "$top/lib/dojo/runner-start.sh"

# The same bytes from the same files: names in order, no owner, no time of making.
archive="$root/build/xyntetik-dojo-cli_linux_${machine}.tar.gz"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2000-01-01 00:00:00 UTC' -C "$stage" -cf - "$name" | gzip -n -9 > "$archive"
echo "$archive"
