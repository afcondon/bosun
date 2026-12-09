#!/usr/bin/env bash
# groups-acceptance.sh: groups hosted inside the supervisor that launches them
# (`process.group`, Bosun.Executor.HostedGroup; cli/src/Bosun/CLI/Groups.*),
# checked on real processes.
#
# A scratch root group has three services, each the supervisor of another
# group: alpha and beta (up) and gamma (held). Each sub-group is one small TCP
# listener. What is asserted:
#   1. NODE cannot host: it launches each supervisor as the plain process its
#      `command` names (one VM each), and everything comes up;
#   2. UPGRADE: the BEAM root, started over those leftover supervisor
#      processes, reaps them and hosts all three groups in its own VM. One VM;
#   3. the root's /state still lists the three supervisors, running, and reads
#      the listener on each one's port as OURS (it is the root itself);
#   4. alpha's /state is what alpha alone in a VM of its own reports
#      (times and pids aside);
#   5. killing alpha's group process: the ROOT restarts it by its restart
#      policy and counts the restart; beta's service, its pid and its restart
#      count are as they were; the VM is the same VM;
#   6. `restart beta-supervisor` through the root restarts beta's group and
#      does NOT stop the root (the listener on beta's port is the root's own
#      process, from the service's own directory: a claimable stranger, if it
#      were judged as any other);
#   7. gamma, held, launched nothing; `down` on the root drops the groups and
#      the root stays up.
#
# Needs `spago build` and beam/build.sh to have been run in THIS checkout. Do
# not run it where a live supervisor runs from beam/ebin; use a worktree.
# Ports 18801-18813 and 18810.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOSUN="$(cd "$HERE/.." && pwd)"
cd "$BOSUN"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bosun-groups.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
FAILED=0
pass() { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; FAILED=1; }

# The host the scratch services are placed on must be this machine's own.
case "$(scutil --get LocalHostName 2>/dev/null | tr '[:upper:]' '[:lower:]')" in
  *mac-mini*) HOST=macmini; TARGETS="--targets $BOSUN/fixtures/macmini-router/targets.json" ;;
  *) HOST=mbp; TARGETS="" ;;
esac

subgroup() { # name service-port
  mkdir -p "$WORK/$1"
  cat > "$WORK/$1/compose.yml" <<YAML
services:
  grp-$1-svc:
    x-bosun:
      host: $HOST
      process:
        cwd: /tmp
        command: node -e "require('net').createServer(s=>s.end()).listen($2,'127.0.0.1')"
      expose:
        - host: $2
YAML
  echo '{ "servers": [], "count": 0 }' > "$WORK/$1/registry.json"
}
subgroup alpha 18801; subgroup beta 18802; subgroup gamma 18803

supervisor() { # name port extra-flag declared-extra
  cat <<YAML
  grp-$1-supervisor:
    x-bosun:
      host: $HOST
      process:
        cwd: $BOSUN
        command: beam/bosun $TARGETS supervise $3 --port $2 $WORK/$1/compose.yml $WORK/$1/registry.json
        group:
          compose: $WORK/$1/compose.yml
          registry: $WORK/$1/registry.json$4
      expose:
        - host: $2
YAML
}
mkdir -p "$WORK/root"
{ echo "services:"; supervisor alpha 18811 "" ""; supervisor beta 18812 "" ""
  supervisor gamma 18813 "--held" $'\n          held: true'; } > "$WORK/root/compose.yml"
echo '{ "servers": [], "count": 0 }' > "$WORK/root/registry.json"

# A hook loaded into the VM under test: it kills the group process named in
# $BOSUN_TEST_KILL_FILE when that file appears. Nothing else can reach inside
# a VM that runs without distribution.
mkdir -p "$WORK/hook"
cat > "$WORK/hook/bosun_groups_test_hook.erl" <<'ERL'
-module(bosun_groups_test_hook).
-export([start/0]).
start() -> spawn(fun() -> loop(os:getenv("BOSUN_TEST_KILL_FILE")) end).
loop(File) ->
    case file:read_file(File) of
        {ok, Name} ->
            file:delete(File),
            Group = binary_to_atom(<<"bosun_group:", (string:trim(Name))/binary>>),
            exit(whereis(Group), kill);
        _ -> ok
    end,
    timer:sleep(200),
    loop(File).
ERL
erlc -o "$WORK/hook" "$WORK/hook/bosun_groups_test_hook.erl" || { echo "cannot compile the test hook"; exit 1; }

state() { curl -s -m 3 "127.0.0.1:$1/state"; }
field() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
wait_for() { # seconds, command…  : until the command prints `yes`
  local n=$1; shift
  for _ in $(seq 1 "$n"); do [ "$("$@")" = yes ] && return 0; /bin/sleep 1; done; return 1
}
running() { state "$1" | field "'yes' if d['services']['$2']=='running' else 'no'"; }
all_up() { [ "$(running 18811 grp-alpha-svc)$(running 18812 grp-beta-svc)$(running 18810 grp-alpha-supervisor)$(running 18810 grp-beta-supervisor)$(running 18810 grp-gamma-supervisor)" = yesyesyesyesyes ] && echo yes; }
comparable() { python3 -c "
import json,sys
def scrub(v):
    if isinstance(v, dict): return {k: ('…' if k in ('lastTransitionAt','pids','at') else scrub(x)) for k,x in v.items()}
    if isinstance(v, list): return [scrub(x) for x in v]
    return v
print(json.dumps(scrub(json.load(sys.stdin)), sort_keys=True))"; }
# Every supervisor of this run, whichever runtime: its command line names $WORK.
supervisors() { pgrep -f "supervise .*$WORK/" | tr '\n' ' '; }
count() { echo $# ; }
stop_supervisors() { for p in $(supervisors); do kill -TERM "$p" 2>/dev/null; done; /bin/sleep 1; }
cleanup() {
  for port in 18811 18812 18813 18810; do curl -s -m 20 -X POST "127.0.0.1:$port/control/down" >/dev/null 2>&1; done
  stop_supervisors
  rm -rf "$WORK" /tmp/bosun-apply-grp-{alpha,beta,gamma}-{svc,supervisor}.{pid,log}
}
trap cleanup EXIT

echo "groups acceptance ($HOST), work in $WORK"

echo "4a. alpha alone, in a VM of its own"
beam/bosun $TARGETS supervise --port 18811 "$WORK/alpha/compose.yml" "$WORK/alpha/registry.json" > "$WORK/alone.log" 2>&1 &
if wait_for 40 running 18811 grp-alpha-svc; then state 18811 | comparable > "$WORK/alone.state"; pass "captured"
else fail "alpha alone never reached running"; fi
curl -s -m 20 -X POST 127.0.0.1:18811/control/down >/dev/null; stop_supervisors

echo "1. the root on node: nothing can be hosted"
node cli/run.js $TARGETS supervise --port 18810 "$WORK/root/compose.yml" "$WORK/root/registry.json" > "$WORK/node-root.log" 2>&1 &
wait_for 90 all_up && pass "all three supervisors and both services up" || fail "the node root did not bring everything up"
n=$(count $(supervisors))
[ "$n" = 4 ] && pass "four supervisor processes: the node root and one VM per group" || fail "expected 4 supervisor processes, found $n"
# Stop only the root, as an upgrade does: the three supervisors are left running.
kill -TERM "$(pgrep -f "cli/run.js .*supervise --port 18810")" 2>/dev/null; /bin/sleep 2

echo "2. upgrade: the BEAM root over the leftover supervisor processes"
BOSUN_TEST_KILL_FILE="$WORK/kill" ERL_AFLAGS="-pa $WORK/hook -s bosun_groups_test_hook start" \
  beam/bosun $TARGETS supervise --port 18810 "$WORK/root/compose.yml" "$WORK/root/registry.json" > "$WORK/root.log" 2>&1 &
wait_for 90 all_up && pass "all three supervisors and both services up" || fail "the BEAM root did not bring everything up"
vm="$(supervisors)"
[ "$(count $vm)" = 1 ] && pass "one VM hosts the root and all three groups (pid $vm)" || fail "expected one supervisor process, found: $vm"
[ "$(state 18813 | field "d['phase']")" = held ] && pass "gamma answers, held" || fail "gamma is not held"
# The supervisors step 1 launched as processes were reaped when the groups
# moved into the VM; their records go with them, or a later stop would
# signal whatever group inherits the number (the MBP, 2026-12-09).
left="$(ls /tmp/bosun-apply-grp-{alpha,beta,gamma}-supervisor.pid 2>/dev/null)"
[ -z "$left" ] && pass "the reaped supervisors' pidfiles are gone" || fail "pidfiles left behind: $left"

echo "3. the root's view of the supervisors it hosts"
verdicts="$(state 18810 | field "sorted((k, v['verdict'], v.get('pids')) for k, v in d['holders'].items())")"
expected="[('grp-alpha-supervisor', 'ours', [${vm% }]), ('grp-beta-supervisor', 'ours', [${vm% }]), ('grp-gamma-supervisor', 'ours', [${vm% }])]"
[ "$verdicts" = "$expected" ] && pass "each port's listener is read as ours: the root itself" || fail "holders: $verdicts"

echo "4b. alpha hosted reports what alpha alone did"
state 18811 | comparable > "$WORK/hosted.state"
if [ -s "$WORK/alone.state" ] && cmp -s "$WORK/alone.state" "$WORK/hosted.state"; then pass "/state identical (times and pids aside)"
else fail "/state differs:"; diff "$WORK/alone.state" "$WORK/hosted.state" | head -5; fi

echo "5. kill alpha's group process"
snapshot_beta() { state 18812 | field "(d['holders']['grp-beta-svc']['pids'], d['supervision']['grp-beta-svc']['restarts'])"; }
restarts() { state 18810 | field "d['supervision']['$1']['restarts']"; }
beta_before="$(snapshot_beta)"; alpha_restarts="$(restarts grp-alpha-supervisor)"
echo alpha > "$WORK/kill"
wait_for 10 sh -c "curl -s -m 1 127.0.0.1:18811/state >/dev/null || echo yes" && pass "alpha's port stopped answering" || fail "alpha was not killed"
wait_for 60 running 18811 grp-alpha-svc && pass "the root started alpha again; it answers on :18811" || fail "alpha did not come back"
[ "$(restarts grp-alpha-supervisor)" -gt "$alpha_restarts" ] && pass "the root counted the restart ($alpha_restarts -> $(restarts grp-alpha-supervisor))" || fail "the root did not count a restart"
[ -n "$beta_before" ] && [ "$beta_before" = "$(snapshot_beta)" ] && pass "beta untouched: pids and restarts $beta_before" || fail "beta changed: $beta_before -> $(snapshot_beta)"
[ "$(supervisors)" = "$vm" ] && pass "the same VM throughout" || fail "the VM changed: $(supervisors)"

echo "6. restart beta-supervisor through the root"
answer="$(curl -s -m 60 -X POST "127.0.0.1:18810/control/restart?service=grp-beta-supervisor")"
echo "$answer" | grep -q '"ok":true' && pass "the root accepted the restart" || fail "restart refused: $answer"
/bin/sleep 2
[ "$(supervisors)" = "$vm" ] && pass "the root did not stop itself" || fail "the root is gone: '$(supervisors)'"
wait_for 60 running 18812 grp-beta-svc && pass "beta is back" || fail "beta did not come back"

echo "7. held, and down"
nc -z 127.0.0.1 18803 2>/dev/null && fail "gamma's service is listening though held" || pass "gamma launched nothing"
curl -s -m 20 -X POST 127.0.0.1:18811/control/down >/dev/null; curl -s -m 20 -X POST 127.0.0.1:18812/control/down >/dev/null
curl -s -m 60 -X POST 127.0.0.1:18810/control/down >/dev/null; /bin/sleep 1
if nc -z 127.0.0.1 18811 2>/dev/null || nc -z 127.0.0.1 18812 2>/dev/null || nc -z 127.0.0.1 18813 2>/dev/null; then fail "a hosted group still answers after the root's down"
else pass "the root's down dropped all three groups"; fi
[ "$(state 18810 | field "d['desired']")" = down ] && [ "$(supervisors)" = "$vm" ] && pass "the root is still up, and down" || fail "the root did not survive its own down"
if nc -z 127.0.0.1 18801 2>/dev/null || nc -z 127.0.0.1 18802 2>/dev/null; then fail "a service survived"; else pass "no service left running"; fi
left="$(ls /tmp/bosun-apply-grp-{alpha,beta}-svc.pid 2>/dev/null)"
[ -z "$left" ] && pass "the stopped services' pidfiles are gone" || fail "pidfiles left behind: $left"
drops="$(grep -c 'dropped the group hosted in this VM' "$WORK/root.log")"
[ "$drops" = 3 ] && pass "the log says each group was dropped (3)" || fail "the log names $drops hosted drops, expected 3"
grep -q 'supervisor — stopped: signalled' "$WORK/root.log" && fail "the log says a hosted group was signalled" || pass "no hosted drop is reported as a signal"

[ "$FAILED" = 0 ] && echo "groups acceptance: ALL PASS" || { echo "groups acceptance: FAILED"; echo "--- root.log"; tail -40 "$WORK/root.log" | cut -c1-300; }
exit "$FAILED"
