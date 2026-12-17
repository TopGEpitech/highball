#!/bin/bash
# Builds the Sikarugir runtime archive without Apple's D3DMetal, for hosting in place of the
# upstream Template-1.0.11.tar.xz that embedded/engine-manifest.json's runtime component names.
#
# D3DMetal's licence (spike/d3dmetal-license.txt) allows redistribution solely for
# non-commercial purposes, so the archive carries none of its files: renderer/d3dmetal and the
# renderer/apple_gptk link are never unpacked, and the script fails if a file named after
# d3dmetal, apple_gptk or libd3dshared is left. Only Contents/Frameworks is kept, the part the
# manifest installs (extract.subpath stays Template-1.0.11.app/Contents/Frameworks).
#
# Reproducible: the same input gives the same bytes. Entries are sorted, owners, groups and
# dates are fixed, no extended attributes or AppleDouble files are written, and xz runs
# single-threaded at a fixed level.
#
# Usage: embedded/make-clean-template.sh [output folder]   (default: dist/template)
#   TEMPLATE_ARCHIVE   use this local copy of the upstream archive instead of downloading it
# Prints the archive's size and SHA-256, the two values the manifest's runtime component takes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-$ROOT/dist/template}"
URL="https://github.com/gauthierpiarrette/highball-engine/releases/download/inputs-sikarugir-v1.0/Template-1.0.11.tar.xz"
SHA="9fa15479e7ff6abd99c1d07be285fb95f41fc6991586502427152b1f7d6ccb8a"
TOP="Template-1.0.11.app"
KEEP="$TOP/Contents/Frameworks"
NAME="Template-1.0.11-nod3dmetal.tar.xz"
STAMP="202001010000.00"   # every entry's date, any fixed value works

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/clean-template.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

SRC="${TEMPLATE_ARCHIVE:-$WORK/Template-1.0.11.tar.xz}"
if [ -z "${TEMPLATE_ARCHIVE:-}" ]; then
  curl -fL --retry 3 -o "$SRC" "$URL"
fi
GOT="$(shasum -a 256 "$SRC" | cut -d' ' -f1)"
[ "$GOT" = "$SHA" ] || { echo "error: $SRC has SHA-256 $GOT, expected $SHA" >&2; exit 1; }

mkdir "$WORK/root"
tar -xpf "$SRC" -C "$WORK/root" \
  --exclude "$KEEP/renderer/d3dmetal" --exclude "$KEEP/renderer/apple_gptk" \
  "$KEEP"

LEFT="$(find "$WORK/root" \( -iname '*d3dmetal*' -o -iname '*apple_gptk*' -o -iname '*libd3dshared*' \) -print)"
[ -z "$LEFT" ] || { echo "error: D3DMetal files left in the archive:" >&2; echo "$LEFT" >&2; exit 1; }
# A link that still points into the removed folder would dangle: report it rather than ship it.
DANGLING="$(cd "$WORK/root" && find . -type l ! -exec test -e {} \; -print)"
[ -z "$DANGLING" ] || echo "note: links left dangling after the removal: $DANGLING" >&2

find "$WORK/root" -exec touch -h -t "$STAMP" {} +
( cd "$WORK/root" && find "$TOP" -print | LC_ALL=C sort > "$WORK/list" )
( cd "$WORK/root" && COPYFILE_DISABLE=1 tar -c -n -T "$WORK/list" \
    --no-xattrs --no-acls --no-fflags --no-mac-metadata \
    --uid 0 --gid 0 --uname root --gname wheel \
    --format pax --options 'xz:compression-level=9,xz:threads=1' -J -f "$WORK/$NAME" )

mv "$WORK/$NAME" "$OUT_DIR/$NAME"
( cd "$OUT_DIR" && shasum -a 256 "$NAME" > "$NAME.sha256" )
SIZE="$(stat -f %z "$OUT_DIR/$NAME")"
SUM="$(cut -d' ' -f1 "$OUT_DIR/$NAME.sha256")"
echo "archive: $OUT_DIR/$NAME"
echo "size: $SIZE"
echo "sha256: $SUM"
echo "manifest runtime component once hosted: \"url\": \"<host>/$NAME\", \"sha256\": \"$SUM\", \"size\": $SIZE"
