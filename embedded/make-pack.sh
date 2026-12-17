#!/bin/bash
# Assembles the folder a program driving Highball downloads and runs (`highball embedded …`),
# and the zip of it with its SHA-256:
#
#   <folder>/bin/highball                    the CLI, built here (release)
#   <folder>/highball-db/{db,recipes}        the compatibility database, pinned to one commit,
#                                            with its licences (CC0, MIT for the anti-cheat list,
#                                            ODbL for db/derived)
#   <folder>/manifest/engine-manifest.json   embedded/engine-manifest.json (no D3DMetal)
#   <folder>/tools/                          tools winetricks shells out to (cabextract, when built)
#   <folder>/third-party/                    MetalSharp's route table (AGPL-3.0), Obelisk's notes
#                                            (GPL-3.0), each with its licence; THIRD_PARTY.md
#   <folder>/LICENSE                         GPL-3.0, Highball's licence
#   <folder>/SOURCE.txt                      where the source of this exact build is
#
# Usage: embedded/make-pack.sh <folder>
#   HIGHBALL_DB_COMMIT   highball-db commit to pin (default below)
#   HIGHBALL_BIN         use this already built binary instead of building one
#   PACK_SOURCE_URL      the public repository this build comes from (default: the fork)
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: $0 <folder>" >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$(dirname "$1")"
OUT="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
DB_REPO="https://github.com/gauthierpiarrette/highball-db.git"
DB_COMMIT="${HIGHBALL_DB_COMMIT:-f224eb465bd09e966343715e84edc2fb2f8ebe49}"
SOURCE_URL="${PACK_SOURCE_URL:-https://github.com/TopGEpitech/highball}"

# The binary. A build of its own unless one is given; the caller serialises builds if it must.
if [ -n "${HIGHBALL_BIN:-}" ]; then
  BIN="$HIGHBALL_BIN"
else
  swift build --package-path "$ROOT" -c release --product highball >&2
  BIN="$ROOT/.build/release/highball"
fi
[ -x "$BIN" ] || { echo "error: no highball binary at $BIN" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/highball-pack.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The database at its pinned commit. A shallow fetch of one commit; GitHub serves any reachable sha.
git -C "$WORK" init -q db
git -C "$WORK/db" remote add origin "$DB_REPO"
git -C "$WORK/db" fetch -q --depth 1 origin "$DB_COMMIT"
git -C "$WORK/db" checkout -q FETCH_HEAD
DB_SHA="$(git -C "$WORK/db" rev-parse HEAD)"

rm -rf "$OUT"
mkdir -p "$OUT/bin" "$OUT/highball-db/db" "$OUT/manifest" "$OUT/tools"
cp "$BIN" "$OUT/bin/highball"
chmod 755 "$OUT/bin/highball"
# The rows, the anti-cheat list and the ProtonDB-derived layer, each with its licence, and the recipes.
cp -R "$WORK/db/db/games" "$OUT/highball-db/db/games"
cp "$WORK/db/db/anticheat.json" "$WORK/db/db/anticheat.LICENSE" "$WORK/db/db/LICENSE" "$OUT/highball-db/db/"
cp -R "$WORK/db/db/derived" "$OUT/highball-db/db/derived"
cp -R "$WORK/db/recipes" "$OUT/highball-db/recipes"
cp "$WORK/db/LICENSE" "$OUT/highball-db/LICENSE"
# Players' ratings, engines and renderers, and the engines recipes name, read once here rather than
# from free text at every run (CC0, like the rows they come from).
python3 "$ROOT/embedded/derive-compat-facts.py" "$WORK/db" "$OUT/highball-db/derived-embedded/compat-facts.json" >&2
cp "$ROOT/embedded/engine-manifest.json" "$OUT/manifest/engine-manifest.json"
# MetalSharp's route table (AGPL-3.0) and Obelisk's notes (GPL-3.0), each with its licence.
cp -R "$ROOT/embedded/third-party" "$OUT/third-party"
cp "$ROOT/embedded/THIRD_PARTY.md" "$OUT/THIRD_PARTY.md"
cp "$ROOT/LICENSE" "$OUT/LICENSE"
if [ -x "$ROOT/spike/tools/cabextract" ] && [ -f "$ROOT/spike/tools/cabextract.LICENSE" ]; then
  cp "$ROOT/spike/tools/cabextract" "$ROOT/spike/tools/cabextract.LICENSE" "$OUT/tools/"
fi

COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
DIRTY=""
git -C "$ROOT" diff --quiet HEAD -- Sources Package.swift Package.resolved embedded 2>/dev/null || DIRTY=" (built with uncommitted changes)"
cat > "$OUT/SOURCE.txt" <<EOF
Highball (GPL-3.0), embedded engine pack.

Source of this build: $SOURCE_URL
Commit: $COMMIT$DIRTY
Upstream project: https://github.com/gauthierpiarrette/highball

Compatibility database: $DB_REPO
Commit: $DB_SHA
highball-db/derived-embedded/compat-facts.json is derived from it by embedded/derive-compat-facts.py.
Licences: CC0-1.0 (highball-db/LICENSE, highball-db/db/LICENSE, and the derived file), MIT for the anti-cheat
list derived from Are We Anti-Cheat Yet? (highball-db/db/anticheat.LICENSE), ODbL-1.0 for
highball-db/db/derived (highball-db/db/derived/LICENSE).

Other sources, each with its licence in third-party/ (see THIRD_PARTY.md):
MetalSharp https://github.com/metalsharp/MetalSharp at 65aae739437d783c672cc5def381b4ec265f3e97
(configs/mtsp-rules.toml, AGPL-3.0); Obelisk https://github.com/Zagrios/Obelisk at
b1b6442ade227836d8082d03894bd480a5d23d15 (notes.json and the Easy Anti-Cheat detection, GPL-3.0);
Mullion v0.5.1 https://github.com/dttdrv/mullion (LGPL-2.1+, downloaded at setup, experimental).

Engine manifest: manifest/engine-manifest.json. Its components are downloaded at setup from
the URLs it names, each checked against its SHA-256. Apple's D3DMetal is never installed.
EOF

# The zip beside the folder, reproducible in content order, and its checksum.
ZIP="$OUT.zip"
rm -f "$ZIP" "$ZIP.sha256"
( cd "$(dirname "$OUT")" && find "$(basename "$OUT")" -print | LC_ALL=C sort | zip -q -X -@ "$ZIP" )
( cd "$(dirname "$ZIP")" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256" )
echo "pack: $OUT"
echo "zip:  $ZIP ($(stat -f %z "$ZIP") bytes)"
echo "sha256: $(cut -d' ' -f1 "$ZIP.sha256")"
