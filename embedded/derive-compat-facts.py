#!/usr/bin/env python3
"""Derives the facts `highball embedded compat` judges a game by, from a highball-db checkout.

    embedded/derive-compat-facts.py <highball-db checkout> <output json>

Run by embedded/make-pack.sh, which writes the output into the pack as
highball-db/derived-embedded/compat-facts.json. highball-db is CC0-1.0 (db/LICENSE), so the
derived file is too; its header names the source commit.

For each game with a Steam app id:
- reports: one [rating, engine family, renderer] per player report in db/reports/<id>.jsonl.
  The rating is 1 to 5. The family is the engine id without its revision, normalized from what
  the report says ("x64-sikarugir10.0_6-r28" and "Wine 10 Sikarugir r30" are both
  "x64-sikarugir10.0_6"); null when the report names none or nothing recognizable ("r28",
  "No idea"). The renderer is the report's, null when it gave none.
- verifiedEngine: the family the maintainer's own verification (`verified.engine`) ran on.
- recipeEngine: the family the game's recipe (recipes/games/<id>.json, `engine`) asks for.
- launcherEngine: the family the recipe of the launcher the game requires
  (`requiresLauncher.id`, recipes/launchers/<id>.json, `engine`) asks for.

Limits: a report's engine is free text typed by a player and is read by the rules below, never
guessed further; the rating is the player's, taken as given; a report for a game without a Steam
app id is not used. Nothing here decides a verdict: the CLI does, against the engine its manifest
ships, so a pack shipping another engine gets other verdicts from the same file.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

# The same rule as EngineFamily.of in Sources/HighballKit/EmbeddedVerdicts.swift.
FAMILY = re.compile(r"^(x64|arm64)-(?:kk-)?([a-z]+[0-9]+(?:\.[0-9]+)*(?:_[0-9]+)?)")


def family(text):
    if not text:
        return None
    t = str(text).strip().lower()
    # Spellings players typed, all of the one Sikarugir build Highball ships.
    t = t.replace("sikagurir", "sikarugir").replace("10.0.6", "10.0_6").replace("x86-sikarugir", "x64-sikarugir")
    for word in t.replace("·", " ").split():
        m = FAMILY.match(word)
        if m:
            return f"{m.group(1)}-{m.group(2)}"
    if "sikarugir" in t:
        return "x64-sikarugir10.0_6"
    if "crossover26.3" in t or "crossover 26.3" in t:
        return "x64-crossover26.3"
    if "wine11.18" in t:
        return "arm64-wine11.18"
    return None


def main():
    db, out = Path(sys.argv[1]), Path(sys.argv[2])
    try:
        commit = subprocess.run(["git", "-C", str(db), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        commit = None
    launchers = {}
    for f in sorted((db / "recipes/launchers").glob("*.json")):
        launchers[f.stem] = family(json.loads(f.read_text()).get("engine"))
    games = []
    for f in sorted((db / "db/games").glob("*.json")):
        g = json.loads(f.read_text())
        appid = g.get("steam_appid")
        if not appid:
            continue
        reports = []
        rf = db / "db/reports" / f"{g['id']}.jsonl"
        if rf.exists():
            for line in rf.read_text().splitlines():
                if not line.strip():
                    continue
                r = json.loads(line)
                try:
                    rating = int(r.get("rating"))
                except (TypeError, ValueError):
                    continue
                if not 1 <= rating <= 5:
                    continue
                renderer = r.get("renderer") or None
                reports.append([rating, family(r.get("engine")), renderer])
        recipe = db / "recipes/games" / f"{g['id']}.json"
        recipe_engine = family(json.loads(recipe.read_text()).get("engine")) if recipe.exists() else None
        launcher = (g.get("requiresLauncher") or {}).get("id")
        entry = {"appid": appid, "id": g["id"]}
        if reports:
            entry["reports"] = reports
        verified = family((g.get("verified") or {}).get("engine"))
        if verified:
            entry["verifiedEngine"] = verified
        if recipe_engine:
            entry["recipeEngine"] = recipe_engine
        if launcher and launchers.get(launcher):
            entry["launcherEngine"] = launchers[launcher]
        if len(entry) > 2:
            games.append(entry)
    doc = {
        "source": "https://github.com/gauthierpiarrette/highball-db",
        "commit": commit,
        "license": "CC0-1.0, as highball-db's db/ (derived by embedded/derive-compat-facts.py)",
        "games": games,
    }
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(doc, indent=1, ensure_ascii=False) + "\n")
    print(f"{len(games)} games, {sum(len(g.get('reports', [])) for g in games)} reports -> {out}")


if __name__ == "__main__":
    main()
