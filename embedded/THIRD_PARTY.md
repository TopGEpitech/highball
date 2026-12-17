# Third-party material in the embedded engine

Everything below is open source and kept with its licence. Nothing here comes from Apple's
D3DMetal, a Steam emulator (Goldberg) or an anti-cheat launcher replacement: none of those is
taken.

| What | From | Commit or release | Licence | Where |
|---|---|---|---|---|
| Game to graphics-route table, `configs/mtsp-rules.toml` (717 Steam games), unmodified | MetalSharp, https://github.com/metalsharp/MetalSharp | 65aae739437d783c672cc5def381b4ec265f3e97 | AGPL-3.0 (`third-party/metalsharp/LICENSE`) | `embedded/third-party/metalsharp/mtsp-rules.toml`, read as data by `MetalSharpRules` |
| Notes on games that cannot run on a Mac, `crates/game-runtime/notes.json`, unmodified, and the list derived from it | Obelisk, https://github.com/Zagrios/Obelisk | b1b6442ade227836d8082d03894bd480a5d23d15 | GPL-3.0 (`third-party/obelisk/LICENSE`) | `embedded/third-party/obelisk/notes.json`, `blocked.json` (derivation stated inside), read by `ObeliskBlocked` |
| How Easy Anti-Cheat is found in an installed game, `crates/game-runtime/src/easy_anti_cheat.rs`, rewritten in Swift | Obelisk | b1b6442ade227836d8082d03894bd480a5d23d15 | GPL-3.0 | `Sources/HighballKit/EmbeddedSources.swift` (`EasyAntiCheatScan`) |
| Mullion v0.5.1, Direct3D 10/11/12 to Metal, downloaded at setup, experimental | https://github.com/dttdrv/mullion | release v0.5.1, sha256 7837bc7ce9780131cd66c3d22f87cc1c01d13629ffea3f3772e58cc073fb6f2d | LGPL-2.1-or-later | `embedded/engine-manifest.json`, component `mullion` |
| Compatibility database and recipes | highball-db, https://github.com/gauthierpiarrette/highball-db | pinned in `embedded/make-pack.sh` | CC0-1.0; MIT for the anti-cheat list; ODbL-1.0 for `db/derived` | pack `highball-db/` |

The engine's own components (Wine, the Sikarugir runtime without D3DMetal, DXMT under LGPL-2.1,
DXVK, MoltenVK, winetricks) are listed with their licences in `embedded/engine-manifest.json`.

## How the sources combine in `highball embedded compat`

1. Blocked: a highball-db row marked blocked, highball-db's anti-cheat list (`blocked`), Obelisk's
   list, or Easy Anti-Cheat found in the installed game unless a highball-db row says the game plays.
2. Renderer: highball-db's row, else MetalSharp's route (`dxmt`, `dxmt_32` to DXMT; `d3d9` to DXVK's
   Direct3D 9; `wine_bare` to Wine's own; `d3dmetal`, `vkd3d` to Mullion when installed, else the
   verdict `needs-newer`), else the default.
3. Verdict: what was seen on the shipped engine's family (docs/embedded.md lists the rules);
   players' ratings come from highball-db's reports through `embedded/derive-compat-facts.py`. A
   game known only to MetalSharp is `untested`.

MetalSharp's table is AGPL-3.0. It is shipped as a separate data file with its licence; this
project is GPL-3.0, and GPL-3.0 section 13 allows conveying it together with AGPL-3.0 material.
