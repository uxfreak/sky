#!/bin/sh
# Install sky onto your PATH (default ~/.local/bin) without any agent: builds via bin/sky, then copies.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd -P)
dest="${1:-$HOME/.local/bin}"
"$here/bin/sky" --version >/dev/null
key=$(cd "$here" && find Package.swift Sources -type f -name '*.swift' | LC_ALL=C sort | xargs cat | shasum | cut -c1-16)
mkdir -p "$dest" && install -m 0755 "${SKY_PLUGIN_CACHE:-$HOME/Library/Caches/sky-plugin}/$key/release/sky" "$dest/sky"
echo "Installed $dest/sky ($("$dest/sky" --version)). Next: sky setup  (grants Accessibility once)"
case ":$PATH:" in *":$dest:"*) ;; *) echo "Note: $dest is not on your PATH." ;; esac
