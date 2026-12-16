#!/bin/sh
# Puts what a release publishes for Ubuntu into build/release, under the names it is published by, and
# writes SHA256SUMS over exactly those files. `make linux-release` builds the two files and runs this.
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"

version=$(python3 tools/version.py --check | sed -n 's/^version: \([0-9.]*\) in .*/\1/p')
test -n "$version" || { echo "the suite's version is not one number" >&2; exit 1; }
arch=$(dpkg --print-architecture)
machine=$(uname -m)
deb="build/xyntetik-dojo_${version}_${arch}.deb"
archive="build/xyntetik-dojo-cli_linux_${machine}.tar.gz"
for file in "$deb" "$archive"; do
    test -f "$file" || { echo "$file is not built; make linux-deb and make linux-archive build them" >&2; exit 1; }
done

out="$root/build/release"
mkdir -p "$out"
# only this folder's own three kinds of file are replaced
for old in "$out"/xyntetik-dojo_*.deb "$out"/xyntetik-dojo-cli_linux_*.tar.gz "$out/SHA256SUMS"; do
    if [ -f "$old" ]; then unlink "$old"; fi
done
cp "$deb" "$out/xyntetik-dojo_${arch}.deb"
cp "$archive" "$out/"
(cd "$out" && sha256sum "xyntetik-dojo_${arch}.deb" "xyntetik-dojo-cli_linux_${machine}.tar.gz" > SHA256SUMS && cat SHA256SUMS)
