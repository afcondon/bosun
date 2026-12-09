#!/usr/bin/env bash
# restart-acceptance.sh: a supervisor that restarts adopts what is already
# running instead of relaunching it (Supervise.purs, `bringUp`), checked on
# real processes.
#
# A scratch group has two services, each a small TCP listener:
#   steady: a plain listener;
#   hung:   a listener that closes its port, but stays alive, when the file
#           $WORK/hang appears.
# What is asserted:
#   1. the first supervisor brings both up;
#   2. it is stopped (SIGTERM, as launchctl kickstart -k does); both services
#      keep running, then `hung` is made to stop answering;
#   3. a second supervisor, on the same compose: `steady` keeps its pid (it
#      was adopted, and the log says so); `hung` (alive, not answering) is
#      relaunched and answers again;
#   4. the adopted service is still supervised: killed, it is restarted, and
#      the restart is counted.
#
# Needs `spago build` and beam/build.sh to have been run in THIS checkout. Do
# not run it where a live supervisor runs from beam/ebin; use a worktree.
# Ports 18820-18822.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOSUN="$(cd "$HERE/.." && pwd)"
cd "$BOSUN"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bosun-restart.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
FAILED=0
pass() { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; FAILED=1; }

case "$(scutil --get LocalHostName 2>/dev/null | tr '[:upper:]' '[:lower:]')" in
  *mac-mini*) HOST=macmini; TARGETS="--targets $BOSUN/fixtures/macmini-router/targets.json" ;;
  *) HOST=mbp; TARGETS="" ;;
esac

cat > "$WORK/listener.js" <<'JS'
// listener.js <port> [hang-file]: answer on <port>; if hang-file is given,
// close the port when that file appears, and stay alive.
const net = require('net'), fs = require('fs');
const [port, hang] = process.argv.slice(2);
const server = net.createServer(s => s.end()).listen(Number(port), '127.0.0.1');
if (hang) setInterval(() => { if (fs.existsSync(hang)) server.close(); }, 200);
setInterval(() => {}, 1 << 30);
JS

mkdir -p "$WORK/group"
cat > "$WORK/group/compose.yml" <<YAML
services:
  rst-steady:
    x-bosun:
      host: $HOST
      process:
        cwd: $WORK
        command: node $WORK/listener.js 18821
      expose:
        - host: 18821
  rst-hung:
    x-bosun:
      host: $HOST
      process:
        cwd: $WORK
        command: node $WORK/listener.js 18822 $WORK/hang
      expose:
        - host: 18822
YAML
echo '{ "servers": [], "count": 0 }' > "$WORK/group/registry.json"

state() { curl -s -m 3 "127.0.0.1:18820/state"; }
field() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
wait_for() { # seconds, command…  : until the command prints `yes`
  local n=$1; shift
  for _ in $(seq 1 "$n"); do [ "$("$@")" = yes ] && return 0; /bin/sleep 1; done; return 1
}
running() { state | field "'yes' if d['services']['$1']=='running' else 'no'"; }
both_up() { [ "$(running rst-steady)$(running rst-hung)" = yesyes ] && echo yes; }
holder() { lsof -tiTCP:"$1" -sTCP:LISTEN 2>/dev/null | head -1; }
answers() { nc -z -G 1 127.0.0.1 "$1" 2>/dev/null && echo yes || echo no; }
restarts() { state | field "d['supervision']['$1']['restarts']"; }
start_root() { beam/bosun $TARGETS supervise --port 18820 "$WORK/group/compose.yml" "$WORK/group/registry.json" > "$WORK/$1.log" 2>&1 & }
root_pid() { pgrep -f "supervise --port 18820 $WORK/" | head -1; }
cleanup() {
  curl -s -m 20 -X POST 127.0.0.1:18820/control/down >/dev/null 2>&1
  for p in $(pgrep -f "supervise --port 18820 $WORK/"); do kill -TERM "$p" 2>/dev/null; done
  for p in $(pgrep -f "$WORK/listener.js"); do kill -TERM "$p" 2>/dev/null; done
  rm -rf "$WORK" /tmp/bosun-apply-rst-{steady,hung}.{pid,log}
}
trap cleanup EXIT

echo "restart acceptance ($HOST), work in $WORK"

echo "1. the first supervisor"
start_root first
wait_for 40 both_up && pass "both services up" || fail "the first supervisor did not bring both up"
steady_pid=$(holder 18821); hung_pid=$(holder 18822)

echo "2. stop the supervisor, as launchctl kickstart -k does"
kill -TERM "$(root_pid)"; /bin/sleep 2
[ -z "$(root_pid)" ] && pass "the supervisor is gone" || fail "the supervisor is still running"
[ "$(holder 18821)" = "$steady_pid" ] && [ "$(holder 18822)" = "$hung_pid" ] \
  && pass "both services kept running without it" || fail "a service died with its supervisor"
touch "$WORK/hang"
wait_for 5 bash -c "nc -z -G 1 127.0.0.1 18822 2>/dev/null && echo no || echo yes" \
  && pass "hung stopped answering" || fail "hung still answers"
kill -0 "$hung_pid" 2>/dev/null && pass "hung is still alive (pid $hung_pid)" || fail "hung exited"
rm -f "$WORK/hang"

echo "3. a second supervisor on the same compose"
start_root second
wait_for 40 both_up && pass "both services running" || fail "the second supervisor did not reach both running"
[ "$(holder 18821)" = "$steady_pid" ] && pass "steady kept its pid ($steady_pid): adopted, not relaunched" \
  || fail "steady was relaunched (pid $steady_pid -> $(holder 18821))"
grep -q "adopting rst-steady" "$WORK/second.log" && pass "the log says it adopted steady" || fail "no 'adopting rst-steady' in the log"
grep -q "adopting.*rst-hung" "$WORK/second.log" && fail "it adopted hung, which did not answer" || pass "hung was not adopted"
new_hung=$(holder 18822)
[ -n "$new_hung" ] && [ "$new_hung" != "$hung_pid" ] && pass "hung was relaunched (pid $hung_pid -> $new_hung)" \
  || fail "hung was not relaunched (holder: '${new_hung}')"
kill -0 "$hung_pid" 2>/dev/null && fail "the old hung process is still alive" || pass "the old hung process was stopped"
[ "$(restarts rst-steady)" = 0 ] && pass "no restart counted for steady" || fail "steady restarts: $(restarts rst-steady)"

echo "4. the adopted service is still supervised"
kill -TERM "$steady_pid"
wait_for 30 bash -c "p=\$(lsof -tiTCP:18821 -sTCP:LISTEN | head -1); [ -n \"\$p\" ] && [ \"\$p\" != $steady_pid ] && echo yes" \
  && pass "steady was restarted after it died (pid $(holder 18821))" || fail "steady was not restarted"
wait_for 10 bash -c "[ \"\$(curl -s -m 3 127.0.0.1:18820/state | python3 -c \"import json,sys; print(json.load(sys.stdin)['supervision']['rst-steady']['restarts'])\")\" = 1 ] && echo yes" \
  && pass "the restart was counted (0 -> 1)" || fail "restarts for steady: $(restarts rst-steady)"

if [ "$FAILED" = 0 ]; then echo "restart acceptance: ALL PASS"; else echo "restart acceptance: FAILED (logs in $WORK, removed on exit)"; cat "$WORK/second.log" | grep -v "^  " | head -20; exit 1; fi
