#!/usr/bin/env bash
# Usage: scripts/dist.sh <wormhole> <version> [outdir]
# Writes <wormhole>_<version>_linux_{amd64,arm64}.tar.gz and SHA256SUMS to outdir (default dist).
set -euo pipefail

name=${1:?usage: dist.sh <wormhole> <version> [outdir]}
version=${2:?usage: dist.sh <wormhole> <version> [outdir]}
version=${version#v}
root=$(cd "$(dirname "$0")/.." && pwd)
out=$(mkdir -p "${3:-$root/dist}" && cd "${3:-$root/dist}" && pwd)

[ -f "$root/$name/go.mod" ] || { echo "unknown wormhole '$name'" >&2; exit 1; }

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

for arch in amd64 arm64; do
  dir="$stage/$arch"
  mkdir -p "$dir"
  (cd "$root/$name" && CGO_ENABLED=0 GOOS=linux GOARCH=$arch \
    go build -trimpath -ldflags "-X main.version=$version" -o "$dir/$name" .)
  cp "$root/LICENSE" "$dir/LICENSE"
  tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2000-01-01 UTC' \
    -C "$dir" -czf "$out/${name}_${version}_linux_${arch}.tar.gz" "$name" LICENSE
done

(cd "$out" && sha256sum "${name}_${version}_linux_"*.tar.gz > SHA256SUMS)
