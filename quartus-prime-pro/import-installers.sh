#!/usr/bin/env bash
# Import hand-downloaded Quartus Prime Pro installers into the Nix store.
#
# Altera put the download CDN behind Akamai bot protection in 2026-09, so
# fetchurl gets a 403 for every file and quartus.nix now uses requireFile
# instead. Grab the "Individual Files" from
#   https://www.altera.com/downloads/fpga-development-tools/quartus-prime-pro-edition-design-software-version-26-1-linux
# in a browser, then point this script at wherever they landed:
#
#   ./quartus-prime-pro/import-installers.sh ~/Downloads
#
# Each file is added to the store with the same flat sha256 hash requireFile
# expects, and pinned with a GC root — without the root, nix-collect-garbage
# happily deletes ~18 GB that can no longer be re-downloaded.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
srcdir="${1:-$PWD}"
gcroot=/nix/var/nix/gcroots/quartus-prime-pro

# Single source of truth: whatever version quartus.nix asks for.
version="$(sed -n 's/^  version = "\(.*\)";$/\1/p' "$here/quartus.nix")"
[ -n "$version" ] || { echo "could not read version from $here/quartus.nix" >&2; exit 1; }

shopt -s nullglob
files=( "$srcdir"/*"$version"*.run "$srcdir"/*"$version"*.qdz )
if [ ${#files[@]} -eq 0 ]; then
  echo "no *${version}*.{run,qdz} found in $srcdir" >&2
  exit 1
fi

sudo mkdir -p "$gcroot"
for f in "${files[@]}"; do
  name="$(basename "$f")"
  path="$(nix-store --add-fixed sha256 "$f")"
  sudo ln -sfn "$path" "$gcroot/$name"
  printf '%-48s %s\n' "$name" "$(nix-hash --type sha256 --flat --sri "$f")"
done

echo
echo "Imported ${#files[@]} file(s), GC-rooted under $gcroot."
echo "If a hash above differs from the one in quartus.nix, update quartus.nix to match."
