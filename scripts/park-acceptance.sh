#!/usr/bin/env bash
# park-acceptance.sh: offline hardware, checked on real processes (2026-12-12).
#
# Three things a rig with a module unplugged needs from its supervisor:
#   a dependant waits while its dependency has given up, instead of looping
#     (fh2-drumkit was relaunched 1,842 times while fh2-daemon had given up);
#   a service can be parked, kept down until it is restarted, and `restart`
#     brings it back, with what depends on it, which waits until it is up:
#     relaunched still unplugged, it must not start its dependants;
#   a held group whose services are already running takes them over when its
#     supervisor restarts, instead of leaving them unwatched.
#
# A scratch group of three, each a small node program:
#   pk-dev:   the "hardware daemon": listens on 18831, but exits at once while
#             $WORK/unplugged exists. Retry cap 2.
#   pk-kit:   depends_on pk-dev; listens on 18832 only if pk-dev answers when
#             it starts, and exits otherwise (as the drumkit's SysEx apply does).
#   pk-other: a plain listener on 18833, independent of both.
#
# Needs `spago build` and beam/build.sh in THIS checkout. Ports 18830-18833.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOSUN="$(cd "$HERE/.." && pwd)"
cd "$BOSUN"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bosun-park.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
FAILED=0
pass() { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; FAILED=1; }

case "$(scutil --get LocalHostName 2>/dev/null | tr '[:upper:]' '[:lower:]')" in
  *mac-mini*) HOST=macmini; TARGETS="--targets $BOSUN/fixtures/macmini-router/targets.json" ;;
  *) HOST=mbp; TARGETS="" ;;
esac

cat > "$WORK/dev.js" <<'JS'
// dev.js <port> <unplugged-file>: the module's daemon. Exits 0 while unplugged.
const net = require('net'), fs = require('fs');
const [port, unplugged] = process.argv.slice(2);
if (fs.existsSync(unplugged)) process.exit(0);
net.createServer(s => s.end()).listen(Number(port), '127.0.0.1');
setInterval(() => {}, 1 << 30);
JS
cat > "$WORK/kit.js" <<'JS'
// kit.js <port> <dev-port>: listens only if the daemon answers when it starts.
const net = require('net');
const [port, devPort] = process.argv.slice(2);
const probe = net.connect(Number(devPort), '127.0.0.1');
probe.on('error', () => process.exit(1));
probe.on('connect', () => {
  probe.end();
  net.createServer(s => s.end()).listen(Number(port), '127.0.0.1');
  setInterval(() => {}, 1 << 30);
});
JS
cat > "$WORK/other.js" <<'JS'
const net = require('net');
net.createServer(s => s.end()).listen(Number(process.argv[2]), '127.0.0.1');
setInterval(() => {}, 1 << 30);
JS

mkdir -p "$WORK/group"
cat > "$WORK/group/compose.yml" <<YAML
services:
  pk-dev:
    restart: on-failure
    x-bosun:
      host: $HOST
      restart:
        minSec: 1
        maxRetries: 2
      process:
        cwd: $WORK
        command: node $WORK/dev.js 18831 $WORK/unplugged
      expose:
        - host: 18831
  pk-kit:
    depends_on:
      - pk-dev
    x-bosun:
      host: $HOST
      restart:
        minSec: 1
      process:
        cwd: $WORK
        command: node $WORK/kit.js 18832 18831
      expose:
        - host: 18832
  pk-other:
    x-bosun:
      host: $HOST
      process:
        cwd: $WORK
        command: node $WORK/other.js 18833
      expose:
        - host: 18833
YAML
echo '{ "servers": [], "count": 0 }' > "$WORK/group/registry.json"

state() { curl -s -m 3 "127.0.0.1:18830/state"; }
field() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
row() { state | field "d['supervision']['$1'].get('$2')"; }
status() { state | field "d['services']['$1']"; }
wait_for() { # seconds, command…  : until the command prints `yes`
  local n=$1; shift
  for _ in $(seq 1 "$n"); do [ "$("$@")" = yes ] && return 0; /bin/sleep 1; done; return 1
}
is() { [ "$("${@:2}")" = "$1" ] && echo yes; }
holder() { lsof -tiTCP:"$1" -sTCP:LISTEN 2>/dev/null | head -1; }
answers() { nc -z -G 1 127.0.0.1 "$1" 2>/dev/null && echo yes || echo no; }
control() { curl -s -m 60 -X POST "127.0.0.1:18830/control/$1"; }
start_group() { beam/bosun $TARGETS supervise --port 18830 "$@" "$WORK/group/compose.yml" "$WORK/group/registry.json" >> "$WORK/supervise.log" 2>&1 & }
sup_pid() { pgrep -f "supervise --port 18830 .*$WORK/" | head -1; }
cleanup() {
  control down >/dev/null 2>&1
  for p in $(pgrep -f "supervise --port 18830 .*$WORK/"); do kill -TERM "$p" 2>/dev/null; done
  # The services' titles are rewritten to `group:pk-*` (Bosun.ProcessTitle), so
  # a pattern on their command line misses them: stop them by the process
  # groups their pidfiles record, then by title.
  for f in /tmp/bosun-apply-pk-{dev,kit,other}.pid; do
    p=$(tr -dc 0-9 < "$f" 2>/dev/null); [ -n "$p" ] && kill -TERM -- -"$p" 2>/dev/null
  done
  pkill -TERM -f '^group:pk-(dev|kit|other)' 2>/dev/null
  rm -rf "$WORK" /tmp/bosun-apply-pk-{dev,kit,other}.{pid,log}
}
trap cleanup EXIT

echo "park acceptance ($HOST), work in $WORK"

echo "1. the module is unplugged: its daemon gives up, and what depends on it waits"
echo "   (each try is judged after the 60 s boot grace, so this takes a few minutes)"
touch "$WORK/unplugged"
start_group
wait_for 240 is True row pk-dev gaveUp && pass "pk-dev gave up after its retry cap" || fail "pk-dev never gave up: $(state | head -c 400)"
wait_for 20 is pk-dev row pk-kit waitingOn && pass "pk-kit waits on pk-dev" || fail "pk-kit is not waiting: $(row pk-kit waitingOn)"
[ "$(status pk-kit)" = down ] && pass "and reads down, not failed" || fail "a waiting pk-kit reads $(status pk-kit)"
before=$(row pk-kit restarts); /bin/sleep 75; after=$(row pk-kit restarts)  # longer than one try: 60 s boot grace plus backoff
[ "$before" = "$after" ] && pass "pk-kit is not relaunched while it waits (restarts $after)" || fail "pk-kit kept looping: restarts $before -> $after"
[ "$(answers 18833)" = yes ] && pass "pk-other runs regardless" || fail "pk-other is down"

echo "2. plugged in, restart brings back the daemon and its dependant"
rm -f "$WORK/unplugged"
control "restart?service=pk-dev" | grep -q '"ok":true' && pass "restart accepted" || fail "restart refused"
sleep 0.5
[ "$(row pk-dev fails)" = 0 ] && pass "the restart counts no failure" || fail "after the restart: pk-dev fails=$(row pk-dev fails)"
[ "$(row pk-kit waitingOn)" = pk-dev ] && pass "pk-kit waits until pk-dev, relaunched after giving up, is up" || fail "pk-kit is not waiting on the relaunched pk-dev: $(row pk-kit waitingOn)"
wait_for 30 answers 18831 && pass "pk-dev answers" || fail "pk-dev did not come back"
wait_for 120 answers 18832 && pass "pk-kit answers once pk-dev is up" || fail "pk-kit did not follow"
[ "$(row pk-kit waitingOn)" = None ] && pass "pk-kit no longer waits" || fail "pk-kit still says it waits: $(row pk-kit waitingOn)"

echo "3. park the daemon"
answer="$(control "park?service=pk-dev")"
echo "$answer" | grep -q '"ok":true' && pass "park accepted: $(echo "$answer" | field "d['message']")" || fail "park refused: $answer"
grep -q '^supervise: park$' "$WORK/supervise.log" && ! grep -q '^supervise: reload-stop$' "$WORK/supervise.log" && pass "the log calls the stop a park" || fail "the park's stop is not logged as park"
wait_for 10 is no answers 18831 && pass "pk-dev is stopped" || fail "pk-dev still answers"
[ "$(row pk-dev parked)" = True ] && [ "$(status pk-dev)" = down ] && pass "/state says parked, and down" || fail "/state: parked=$(row pk-dev parked) status=$(status pk-dev)"
/bin/sleep 8
[ "$(answers 18831)" = no ] && pass "the keep-alive leaves it down" || fail "pk-dev was relaunched while parked"
[ "$(answers 18832)" = yes ] && pass "pk-kit, already running, is left running" || fail "pk-kit was stopped"
kit_restarts=$(row pk-kit restarts)
kill -TERM "$(holder 18832)" 2>/dev/null
wait_for 15 is pk-dev row pk-kit waitingOn && pass "pk-kit, killed, waits on parked pk-dev" || fail "pk-kit is not waiting: $(row pk-kit waitingOn)"
/bin/sleep 8
[ "$(answers 18832)" = no ] && [ "$(row pk-kit restarts)" = "$kit_restarts" ] && pass "and is not relaunched" || fail "pk-kit was relaunched while pk-dev is parked"

echo "4. a park outlives lowering and raising the group"
control down >/dev/null; control up >/dev/null; /bin/sleep 5
[ "$(answers 18831)" = no ] && [ "$(row pk-dev parked)" = True ] && pass "pk-dev stays parked and down after down/up" || fail "pk-dev came back: answers=$(answers 18831) parked=$(row pk-dev parked)"
[ "$(answers 18833)" = yes ] && pass "pk-other came back up" || fail "pk-other is down after up"
grep -q 'pk-dev — NOT STOPPED' "$WORK/supervise.log" && fail "lowering reported the parked pk-dev as not stopped" || pass "lowering reads the parked pk-dev as already down"

echo "5. restart unparks; still unplugged, the dependant keeps waiting"
echo "   (the brief of 2026-12-12: fh2-drumkit ran 70 s against an fh2-daemon relaunched unplugged)"
touch "$WORK/unplugged"
kit_restarts=$(row pk-kit restarts)
answer="$(control "restart?service=pk-dev")"
echo "$answer" | grep -q 'no longer parked' && pass "the restart says it unparked pk-dev" || fail "restart answer: $answer"
/bin/sleep 1
[ "$(row pk-kit waitingOn)" = pk-dev ] && pass "pk-kit waits on the relaunched pk-dev" || fail "pk-kit stopped waiting: $(row pk-kit waitingOn)"
/bin/sleep 20
[ "$(answers 18832)" = no ] && [ "$(row pk-kit restarts)" = "$kit_restarts" ] && [ "$(row pk-kit waitingOn)" = pk-dev ] \
  && pass "pk-kit is not launched while pk-dev's first try is under way" || fail "pk-kit was launched: restarts $kit_restarts -> $(row pk-kit restarts), waitingOn=$(row pk-kit waitingOn)"
rm -f "$WORK/unplugged"
control "restart?service=pk-dev" | grep -q '"ok":true' && pass "plugged in, restarted again" || fail "second restart refused"
wait_for 30 answers 18831 && pass "pk-dev answers" || fail "pk-dev did not come back"
wait_for 120 answers 18832 && pass "pk-kit follows" || fail "pk-kit did not follow"

echo "6. a held group restarted over running services takes them over"
dev_pid=$(holder 18831); kit_pid=$(holder 18832); other_pid=$(holder 18833)
kill -TERM "$(sup_pid)"; /bin/sleep 2
[ -z "$(sup_pid)" ] && pass "the supervisor is gone; its services keep running" || fail "the supervisor is still running"
start_group --held
wait_for 40 is raised sh -c "curl -s -m 3 127.0.0.1:18830/state | python3 -c \"import json,sys; print(json.load(sys.stdin)['phase'])\" 2>/dev/null" \
  && pass "held, but it found its services running and raised itself" || fail "phase: $(state | field "d['phase']")"
grep -q 'already running — raising' "$WORK/supervise.log" && grep -q 'adopting' "$WORK/supervise.log" && pass "the log says so, and adopts" || fail "no raise/adopt in the log"
[ "$(holder 18831) $(holder 18832) $(holder 18833)" = "$dev_pid $kit_pid $other_pid" ] && pass "every pid kept" || fail "pids changed: $dev_pid $kit_pid $other_pid -> $(holder 18831) $(holder 18832) $(holder 18833)"

echo "7. held with nothing running stays held, and refuses a park"
control down >/dev/null
kill -TERM "$(sup_pid)"; /bin/sleep 2
start_group --held
wait_for 20 is held sh -c "curl -s -m 3 127.0.0.1:18830/state | python3 -c \"import json,sys; print(json.load(sys.stdin)['phase'])\" 2>/dev/null" \
  && pass "held, nothing launched" || fail "phase: $(state | field "d['phase']")"
[ "$(answers 18833)" = no ] && pass "pk-other was not started" || fail "a held group started pk-other"
control "park?service=pk-dev" | grep -q 'held down' && pass "park is refused while held" || fail "park was not refused while held"

[ "$FAILED" = 0 ] && echo "park acceptance: ALL PASS" || { echo "park acceptance: FAILED"; echo "--- supervise.log"; tail -40 "$WORK/supervise.log" | cut -c1-300; }
exit "$FAILED"
