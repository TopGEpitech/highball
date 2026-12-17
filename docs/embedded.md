# `highball embedded`: Steam games for a program that drives Highball

`highball embedded …` lets another program use Highball as a separate process: it installs the
engine, an environment named `Steam` with the Windows Steam client, lists and launches the games of
that client, and reports everything as JSON. The calling program never links Highball's code.

## Environment

| Variable | Meaning |
|---|---|
| `HIGHBALL_HOME` | Required. Highball's data: engines, the environment, downloads, logs. |
| `HIGHBALL_PACK` | The pack folder (below). Without it, the folder above `bin/highball` when it holds a pack. |
| `HIGHBALL_EMBEDDED=1` | Set by the caller; the embedded commands also set it for themselves. |

Embedded mode never runs osascript or `open` towards Highball.app, never reads an installed
Highball.app, Highball's own config file or Steam for Mac, and never installs, offers or accepts a
licence-gated renderer: Apple's D3DMetal is not part of it (its licence allows redistribution for
non-commercial purposes only).

## Pack

```
bin/highball
highball-db/db/{games,anticheat.json,derived,LICENSE,anticheat.LICENSE}
highball-db/recipes/{launchers,games,tweaks}
highball-db/LICENSE
manifest/engine-manifest.json      embedded/engine-manifest.json
third-party/metalsharp/            MetalSharp's game-to-route table (AGPL-3.0) and its licence
third-party/obelisk/               Obelisk's notes (GPL-3.0), the blocked list derived from them, its licence
THIRD_PARTY.md                     origin, commit and licence of each borrowed piece
tools/                             cabextract for winetricks, when built
LICENSE                            GPL-3.0
SOURCE.txt                         repository, commit, database commit
```

`embedded/make-pack.sh <folder>` builds it, and `<folder>.zip` with its SHA-256.

## Output

Standard output carries NDJSON: one JSON object per line, written and flushed line by line.
Everything else (Wine, Steam, diagnostics) goes to standard error. Every command ends with exactly
one result line, and exits 0 when it is `ok: true`, 1 otherwise.

```
{"event":"progress","step":"download","component":"wine","bytes":123,"total":456}
{"event":"state","state":"running","pids":[123],"renderer":"dxmt","log":"/…/logs/….log"}
{"event":"result","ok":true,"data":{…}}
{"event":"result","ok":false,"error":{"code":"steam-missing","message":"…"}}
```

`step` is one of `download`, `extract`, `prefix`, `steam-download`, `steam-install`,
`steam-update`, `launch`. `bytes` and `total` are absent when unknown.

Error codes: `rosetta-missing`, `macos-too-old`, `disk-full`, `network`, `checksum`,
`engine-missing`, `bottle-missing`, `steam-missing`, `steam-hung`, `steam-not-logged-in`,
`game-not-installed`, `game-blocked`, `game-exited-early`, `cancelled`, `internal`. The message is
for logs; the code is what a program acts on.

SIGTERM cancels a command: it ends with a `cancelled` result, and the next run picks up where it
stopped (downloads resume, a half-made environment is made again). `launch` never ends the game.

## Commands

| Command | Result `data` |
|---|---|
| `doctor` | `{"macos","arch","rosetta","freeBytes","engine":{"installed","id","complete","renderers"},"bottle","steam":{"installed","running","loggedIn"}}` |
| `setup` | Same as `doctor`. Checks Rosetta, macOS 14 and 4 GB free, then installs the engine, the `Steam` environment and the Steam client, and runs the client's first update (closed again at the end). Idempotent. |
| `steam-open [--install <appid>] [--store]` | `{"pid"}` as soon as the client runs. A client stuck after its first update is restarted. |
| `steam-status` | `{"installed","running","loggedIn","hung","updating"}`. The account's name is never read. |
| `games` | `{"games":[{"appid","name","sizeBytes","ready","updating","bytesDownloaded","bytesToDownload","lastPlayed","coverPath","compat"}]}`, most recently played first, app 228980 left out. |
| `compat <appid>…` | `{"items":[{"appid","verdict","renderer","reason","anticheat"}]}` |
| `launch <appid>` | Stays while the game runs: `progress launch`, then `state running` once the game's own process exists, then `{"seconds","exit"}` when it ends. `exit` is null: the game is Steam's child. |
| `stop <appid>` | `{"stopped":[pids]}`; Steam and other games stay. |
| `quit` | `{}`; Steam closes cleanly, then every process of the environment. |

Compatibility comes from several sources, in this order (details in `embedded/THIRD_PARTY.md`):
anything that blocks the game first (highball-db's rows and anti-cheat list, Obelisk's notes, Easy
Anti-Cheat found in the installed game unless a highball-db row says it plays), then the renderer
from highball-db, else from MetalSharp's table, else the default. Mullion (DirectX 12 without
Apple's D3DMetal) is an experimental, optional component of the manifest, never tried by this
project.

`verdict`: `verified` (checked by Highball's maintainers), `playable` (reported working),
`untested` (not in the database, or DirectX 12 through Mullion), `needs-newer` (known only through
DirectX 12 on Apple's D3DMetal, which this engine does not carry), `blocked` (anti-cheat or a
publisher stops it on a Mac). `reason`: `anticheat`, `publisher`, `d3d12`, or null.
