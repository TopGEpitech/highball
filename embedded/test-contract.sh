#!/bin/bash
# Runs every `highball embedded` command against a made-up home: an engine, a Steam environment
# and a Steam library made of placeholder files, and a made-up game process. No Wine, no Steam
# client and no game ever starts: the commands are taken down the paths that read files and
# processes, and the ones that would start Wine are stopped by their checks first (not signed in,
# blocked, not installed). Each line of standard output must be JSON and the last one the result.
#
# Usage: embedded/test-contract.sh [path to highball]     (default .build/debug/highball)
#   PACK   a pack folder (default dist/pack) for its manifest, databases and third-party data
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HB="${1:-$ROOT/.build/debug/highball}"
PACK="${PACK:-$ROOT/dist/pack}"
[ -x "$HB" ] || { echo "no binary at $HB" >&2; exit 2; }
[ -f "$PACK/manifest/engine-manifest.json" ] || { echo "no pack at $PACK" >&2; exit 2; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/embedded-contract.XXXXXX")"
FAKE_PID=""
cleanup() { [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
H="$WORK/home"
ID="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['id'])" "$PACK/manifest/engine-manifest.json")"
FAILS=0

pe() { python3 - "$1" <<'PY'
import sys
d = bytearray(0x200); d[0:2] = b"MZ"; d[0x3c:0x40] = (0x80).to_bytes(4, "little"); d[0x80:0x84] = b"PE\0\0"
open(sys.argv[1], "wb").write(bytes(d))
PY
}

# The engine: the files an engine cannot run without, as placeholders, and two renderer overlays.
E="$H/engines/$ID"
mkdir -p "$E/engine/bin" "$E/engine/lib/wine/x86_64-windows" "$E/engine/lib/wine/i386-windows" "$E/engine/lib/wine/x86_64-unix" \
         "$E/renderers/dxmt/wine" "$E/frameworks/renderer/dxvk/wine" "$E/frameworks/renderer/d9vk/wine"
cp "$PACK/manifest/engine-manifest.json" "$E/manifest.json"
touch "$E/engine/bin/wine" "$E/engine/bin/wineserver" "$E/engine/lib/wine/x86_64-windows/kernel32.dll" \
      "$E/engine/lib/wine/x86_64-windows/ntdll.dll" "$E/engine/lib/wine/i386-windows/kernel32.dll" "$E/engine/lib/wine/x86_64-unix/ntdll.so"
# The environment, booted (its 32-bit kernel is there), with Steam's client unpacked.
B="$H/bottles/Steam"
S="$B/drive_c/Program Files (x86)/Steam"
mkdir -p "$B/drive_c/windows/syswow64" "$S/package" "$S/steamapps/common" "$S/logs" "$S/appcache/librarycache/620"
touch "$B/drive_c/windows/syswow64/kernel32.dll" "$S/SteamUI.dll" "$S/package/steam_client_win64.installed" "$S/appcache/librarycache/620/library_600x900.jpg"
printf '{"name":"Steam","engineID":"%s","renderer":"dxmt"}\n' "$ID" > "$B/bottle.json"
pe "$S/steam.exe"
acf() { mkdir -p "$S/steamapps/common/$3"
  printf '"AppState"\n{\n\t"appid"\t\t"%s"\n\t"name"\t\t"%s"\n\t"installdir"\t\t"%s"\n\t"StateFlags"\t\t"%s"\n\t"LastPlayed"\t\t"%s"\n\t"SizeOnDisk"\t\t"1000"\n}\n' \
    "$1" "$2" "$3" "$4" "$5" > "$S/steamapps/appmanifest_$1.acf"; }
acf 620 "Portal 2" "Portal 2" 4 1765000000          # highball-db: verified, DXVK
acf 105600 "Terraria" "Terraria" 4 1766000000       # MetalSharp only: DXMT
acf 578080 "PUBG BATTLEGROUNDS" "PUBG" 4 0          # blocked by its anti-cheat
acf 999001 "Made-up EAC Game" "EAC Game" 4 0        # Easy Anti-Cheat on disk
acf 999002 "Made-up Update" "Updating" 1026 0       # Steam is updating it
acf 228980 "Steamworks Common Redistributables" "Steamworks Shared" 4 1767000000
G="$S/steamapps/common/EAC Game"
mkdir -p "$G/EasyAntiCheat"
printf '{"executable":"Game.exe"}' > "$G/EasyAntiCheat/Settings.json"
python3 - "$G/start_protected_game.exe" <<'PY'
import sys
open(sys.argv[1], "wb").write(b"MZ" + bytes(200) + "Easy Anti-Cheat Bootstrapper".encode("utf-16-le") + bytes(8))
PY

export HIGHBALL_HOME="$H" HIGHBALL_PACK="$PACK" HIGHBALL_EMBEDDED=1

# run <name> <expected: ok|error code> <python check on the result's data, or ""> <args...>
run() {
  local name="$1" want="$2" check="$3"; shift 3
  "$HB" embedded "$@" > "$WORK/out" 2> "$WORK/err"; local status=$?
  if python3 - "$WORK/out" "$want" "$check" "$status" <<'PY'
import json, sys
lines = open(sys.argv[1]).read().splitlines()
want, check, status = sys.argv[2], sys.argv[3], int(sys.argv[4])
objs = [json.loads(l) for l in lines]            # every line is one JSON object
assert objs, "no output"
assert all(o["event"] in ("progress", "state", "result") for o in objs), "unknown event"
assert [o["event"] for o in objs].count("result") == 1 and objs[-1]["event"] == "result", "one result, last"
r = objs[-1]
if want == "ok":
    assert r["ok"] is True and status == 0, f"expected ok, got {r} (exit {status})"
    data = r["data"]
    if check: assert eval(check), f"check failed: {check} on {json.dumps(data)}"
else:
    assert r["ok"] is False and status == 1, f"expected {want}, got {r} (exit {status})"
    assert r["error"]["code"] == want, f"expected {want}, got {r['error']}"
PY
  then echo "ok    $name"; else echo "FAIL  $name"; sed 's/^/      /' "$WORK/out" | head -5; tail -3 "$WORK/err" | sed 's/^/      err: /'; FAILS=$((FAILS+1)); fi
}

run "doctor" ok 'data["engine"]["installed"] and data["engine"]["id"]=="'"$ID"'" and data["engine"]["complete"] and data["bottle"] and data["steam"]=={"installed":True,"running":False,"loggedIn":False} and "dxmt" in data["engine"]["renderers"] and "dxvk" in data["engine"]["renderers"] and isinstance(data["freeBytes"], int)' doctor
run "steam-status" ok 'data=={"installed":True,"running":False,"loggedIn":False,"hung":False,"updating":False,"runningAppids":[]}' steam-status
run "games: sorted, 228980 left out" ok '[g["appid"] for g in data["games"]]==[105600,620,999001,999002,578080] and data["games"][1]["coverPath"].endswith("620/library_600x900.jpg") and data["games"][3]["updating"] and not data["games"][3]["ready"] and data["games"][0]["coverPath"] is None' games
run "games: compat inside" ok 'data["games"][2]["compat"]["verdict"]=="blocked" and data["games"][2]["compat"]["anticheat"]=="Easy Anti-Cheat" and data["games"][1]["compat"]["verdict"]=="verified"' games
run "compat: priorities" ok '[(i["appid"],i["verdict"],i["renderer"],i["reason"]) for i in data["items"]]==[(620,"verified","dxvk",None),(105600,"untested","dxmt",None),(578080,"blocked","dxmt","anticheat"),(999001,"blocked","dxmt","anticheat"),(1,"untested","dxmt",None)]' compat 620 105600 578080 999001 1
run "compat: honest verdicts" ok '[(i["appid"],i["verdict"],i["reason"]) for i in data["items"]]==[(271590,"needs-newer","engine"),(1174180,"needs-newer","engine"),(1222670,"needs-newer","engine"),(21090,"needs-newer","reports"),(730,"verified",None),(3527290,"playable",None)]' compat 271590 1174180 1222670 21090 730 3527290
run "launch: not installed" game-not-installed "" launch 424242
run "launch: still updating" game-not-installed "" launch 999002
run "launch: blocked" game-blocked "" launch 578080
run "launch: Easy Anti-Cheat on disk" game-blocked "" launch 999001
run "launch: nobody signed in" steam-not-logged-in "" launch 620
run "stop: not installed" game-not-installed "" stop 424242

# A made-up game process: its command line names the game's folder, it works in the environment.
( cd "$S/steamapps/common/Portal 2" && WINEPREFIX="$B" exec -a "$S/steamapps/common/Portal 2/portal2.exe" /bin/sleep 60 ) &
FAKE_PID=$!
sleep 1
run "stop: ends the game alone" ok 'data["stopped"]=='"[$FAKE_PID]" stop 620
sleep 0.5
kill -0 "$FAKE_PID" 2>/dev/null && { echo "FAIL  stop left the game running"; FAILS=$((FAILS+1)); } || echo "ok    the made-up game is gone"
FAKE_PID=""
run "quit" ok 'data=={}' quit

# launch with a made-up engine whose `wine` is a script: Wine's own steps (registry writes) end at
# once, and Steam's command line `-applaunch 620` starts a made-up game in a session of its own.
# The caller then closes its end of the pipe and sends SIGTERM: launch must end quickly with
# `cancelled` and leave the game running, and steam-status must still see it.
mkdir -p "$S/config"; : > "$S/config/loginusers.vdf"       # someone has signed in once (only its presence is read)
GAME_EXE="$S/steamapps/common/Portal 2/portal2.exe"
cat > "$E/engine/bin/wine" <<EOF
#!/bin/bash
for a in "\$@"; do
  if [ "\$a" = "-applaunch" ]; then cd "$S/steamapps/common/Portal 2" && exec -a "$GAME_EXE" /bin/sleep 120; fi
done
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$E/engine/bin/wineserver"
chmod +x "$E/engine/bin/wine" "$E/engine/bin/wineserver"
FIFO="$WORK/launch.out"; mkfifo "$FIFO"
"$HB" embedded launch 620 > "$FIFO" 2> "$WORK/launch.err" &
LAUNCH=$!
exec 3< "$FIFO"
RUNNING=""
for _ in $(seq 1 120); do
  IFS= read -r -t 1 line <&3 || continue
  echo "      launch: $line"
  case "$line" in *'"state":"running"'*) RUNNING=1; break ;; *'"event":"result"'*) break ;; esac
done
exec 3<&-                                            # the caller goes away: nobody reads any more
if [ -z "$RUNNING" ]; then echo "FAIL  launch never saw the made-up game"; tail -5 "$WORK/launch.err" | sed 's/^/      err: /'; FAILS=$((FAILS+1)); kill "$LAUNCH" 2>/dev/null
else
  sleep 1
  T0=$(date +%s); kill -TERM "$LAUNCH"; wait "$LAUNCH"; CODE=$?; T1=$(date +%s)
  [ "$CODE" = 1 ] && [ $((T1 - T0)) -le 6 ] && echo "ok    SIGTERM after the pipe closed: launch ended in $((T1 - T0)) s, exit $CODE" \
    || { echo "FAIL  launch after SIGTERM: exit $CODE in $((T1 - T0)) s"; FAILS=$((FAILS+1)); }
  grep -q "cancelling" "$WORK/launch.err" && echo "ok    launch logged the cancellation" || { echo "FAIL  no cancellation in launch's log"; FAILS=$((FAILS+1)); }
  GAME_PID=$(pgrep -f "steamapps/common/Portal 2/portal2.exe" | head -1)
  [ -n "$GAME_PID" ] && echo "ok    the made-up game still runs (pid $GAME_PID, process group $(ps -o pgid= -p "$GAME_PID" | tr -d ' '), its own)" \
    || { echo "FAIL  the made-up game died with launch"; FAILS=$((FAILS+1)); }
  run "steam-status sees the game" ok 'data["runningAppids"]==[620] and data["running"] is False' steam-status
  run "stop ends it" ok 'len(data["stopped"])==1' stop 620
  run "steam-status: nothing runs" ok 'data["runningAppids"]==[]' steam-status
fi

# Games that are not this environment's, from a folder of the same name: one as Steam for Mac
# would run it (no WINEPREFIX), one from another Wine prefix (a small program of our own, whose
# environment the kernel shows, unlike Apple's /bin/sleep). Neither may count as ours.
MACGAME="$WORK/mac/Library/Application Support/Steam/steamapps/common/Portal 2"
mkdir -p "$MACGAME" "$WORK/otherprefix/drive_c"
( cd "$MACGAME" && exec -a "$MACGAME/portal2_osx" /bin/sleep 60 ) &
MAC_PID=$!
printf '#include <unistd.h>\nint main(void){sleep(60);return 0;}\n' > "$WORK/sleeper.c"
cc -o "$WORK/sleeper" "$WORK/sleeper.c" 2>/dev/null
( cd "$MACGAME" && WINEPREFIX="$WORK/otherprefix" exec -a "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Portal 2\\portal2.exe" "$WORK/sleeper" ) &
WINE_PID=$!
sleep 1
run "steam-status ignores another Steam's game" ok 'data["runningAppids"]==[]' steam-status
run "stop leaves other Steams' games alone" ok 'data["stopped"]==[]' stop 620
kill -0 "$MAC_PID" 2>/dev/null && kill -0 "$WINE_PID" 2>/dev/null && echo "ok    both foreign games still run" || { echo "FAIL  a foreign game was stopped"; FAILS=$((FAILS+1)); }
kill "$MAC_PID" "$WINE_PID" 2>/dev/null; wait "$MAC_PID" "$WINE_PID" 2>/dev/null

# Command lines the parser refuses still end with one result line and exit status 1.
run "launch abc" internal "" launch abc
run "compat without app id" internal "" compat
run "stop without app id" internal "" stop
run "unknown option" internal "" games --bogus
run "unknown subcommand" internal "" frobnicate
"$HB" embedded --help > "$WORK/help" 2>&1 && grep -q "steam-open" "$WORK/help" && echo "ok    --help prints the help" || { echo "FAIL  --help"; FAILS=$((FAILS+1)); }

# A SIGTERM as soon as the process starts (held 2 s before any work) ends in `cancelled`.
HIGHBALL_EMBEDDED_TEST_DELAY=2 "$HB" embedded doctor > "$WORK/early" 2>/dev/null &
EARLY=$!
sleep 0.5; kill -TERM "$EARLY"; wait "$EARLY"; CODE=$?
[ "$CODE" = 1 ] && grep -q '"code":"cancelled"' "$WORK/early" && [ "$(wc -l < "$WORK/early" | tr -d ' ')" = 1 ] \
  && echo "ok    SIGTERM at start: cancelled, exit 1" || { echo "FAIL  SIGTERM at start: exit $CODE, $(cat "$WORK/early")"; FAILS=$((FAILS+1)); }

# Without a pack's engine, or without a home at all.
rm -rf "$H/engines"
run "launch: no engine" engine-missing "" launch 620
run "steam-open: no engine" engine-missing "" steam-open
env -u HIGHBALL_HOME "$HB" embedded doctor > "$WORK/out" 2>/dev/null
grep -q '"code":"internal"' "$WORK/out" && echo "ok    no HIGHBALL_HOME" || { echo "FAIL  no HIGHBALL_HOME"; FAILS=$((FAILS+1)); }
rm -rf "$H/bottles"
run "games: no environment" bottle-missing "" games

echo
[ "$FAILS" -eq 0 ] && echo "all contract checks passed" || echo "$FAILS contract check(s) failed"
exit $(( FAILS > 0 ))
