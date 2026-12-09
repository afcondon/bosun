-- | BUILD-PLAN Phase 6B — `applyScript` as example tests.
-- |
-- | The command generator is pure, so we assert on the *rendered* command
-- | strings (Command is entry-73 — no `Show`; `renderCommand` is its display).
-- | Process facets become local `cd … && cmd`; macmini container facets become
-- | ssh-wrapped `docker compose up -d`; a `NoOp` contributes nothing.
module Test.Bosun.ApplySpec where

import Prelude

import Bosun.Apply (Command(..), applyScript, downScript)
import Bosun.ProcessTitle (mkGroupName)
import Bosun.Artifact (Artifact(..), mkRef)
import Bosun.Atoms (Locality(..), lockedHost, AbsPath, EnvVar, Port, mkAbsPath, mkDomain, mkEnvVar, mkHost, mkPort, mkServiceId)
import Bosun.Reachability (Address(..), BindScope(..), Reachability(..), hostPort)
import Bosun.Target (defaultTargets)
import Bosun.Executor (ContainerSpec(..), Executor(..), ImageRef(..))
import Bosun.Plan (Snapshot, Status(..), plan)
import Bosun.Report (renderCommand)
import Bosun.Service (Deployment, LooseService, mkDeployment)
import Bosun.Validate (validate)
import Data.Array as A
import Data.Either (Either(..))
import Data.Map as Map
import Data.String (Pattern(..))
import Data.String as String
import Data.Maybe (Maybe(..), fromJust)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Data.Validation.Semigroup (toEither)
import Effect.Aff (Aff)
import Partial.Unsafe (unsafePartial)
import Test.Bosun.ValidateSpec (leaf)
import Test.Spec (Spec, describe, it)
import Test.Spec.Assertions (fail, shouldEqual)

absPath :: String -> AbsPath
absPath s = unsafePartial (fromJust (mkAbsPath s))

procLeaf :: String -> String -> String -> LooseService
procLeaf name cwd cmd =
  (leaf name) { launch = { executor: Process { cwd: absPath cwd, command: cmd, env: [], group: Nothing }, localName: name, artifact: Nothing } }

procLeafEnv :: String -> String -> String -> Array (Tuple EnvVar String) -> LooseService
procLeafEnv name cwd cmd env =
  (leaf name) { launch = { executor: Process { cwd: absPath cwd, command: cmd, env, group: Nothing }, localName: name, artifact: Nothing } }

-- a container from a PREBUILT image (build-once-ship): apply should pull, not
-- build, this artifact.
containerLeaf :: String -> String -> LooseService
containerLeaf name host =
  (leaf name)
    { locality = OnHost (mkHost host)
    , launch =
        { executor: Container (ContainerSpec { source: Left (ImageRef name), internalPort: Nothing, publish: Nothing })
        , localName: name
        , artifact: Just (Image (mkRef name))
        }
    }

-- a container built from a local SOURCE dir (the build-per-host anti-pattern):
-- apply should run it but flag a build-once-ship advisory.
sourceBuildLeaf :: String -> String -> String -> LooseService
sourceBuildLeaf name host ctx =
  (leaf name)
    { locality = OnHost (mkHost host)
    , launch =
        { executor: Container (ContainerSpec { source: Left (ImageRef name), internalPort: Nothing, publish: Nothing })
        , localName: name
        , artifact: Just (SourceBuild (mkRef ctx))
        }
    }

-- a container on `host` that ALSO declares a Published (public-domain) address
-- alongside its host:80 listener — the edge/Funnel shape.
publishedLeaf :: String -> String -> LooseService
publishedLeaf name host =
  (containerLeaf name host)
    { reachability = Reachability (Set.fromFoldable
        [ Listening { bind: AllIfaces, port: port_ 80 }
        , Published (mkDomain "andrews-mac-mini.vaquita-paradise.ts.net")
        ]) }

port_ :: Int -> Port
port_ n = unsafePartial (fromJust (mkPort n))

snap :: Array (Tuple String Status) -> Snapshot
snap = Map.fromFoldable <<< map (\(Tuple n st) -> Tuple (mkServiceId n) st)

-- assert on the rendered command lines, in plan order
withScript :: Deployment -> Snapshot -> (Array String -> Aff Unit) -> Aff Unit
withScript d obs f = case toEither (validate d) of
  Left _ -> fail "fixture was expected to validate"
  Right vd ->
    f (map (renderCommand <<< _.command) (applyScript (mkGroupName "rig") defaultTargets vd (plan vd { desired: vd, recorded: Nothing, observed: obs })))

-- assert on the rendered teardown (down) command lines, in reverse boot order
withDownScript :: Deployment -> (Array String -> Aff Unit) -> Aff Unit
withDownScript d f = case toEither (validate d) of
  Left _ -> fail "fixture was expected to validate"
  Right vd -> f (map (renderCommand <<< _.command) (downScript defaultTargets vd))

spec :: Spec Unit
spec = describe "Bosun.Apply" do

  -- A Process Start REAPS any prior recorded generation before launching fresh
  -- (Bosun.Substrate.daemonize) — the `down`-orphan fix. So a Start renders the
  -- same reap-then-launch as a Restart; on a clean first Start the reap finds no
  -- pidfile and `|| true` no-ops.
  it "Process Start -> local, reap-then-daemonize, recording its process group (not ssh-wrapped)" $
    withScript (mkDeployment [ procLeaf "a" "/srv/a" "run-a" ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "NODE_OPTIONS=--title=rig:a run-a" ]

  -- A startCommand may carry a leading env-var assignment (e.g. the julia atlas:
  -- `ATLAS_PORT=3210 julia …`). Bare `nohup VAR=val prog` makes nohup exec the
  -- string `VAR=val` — the `env` prefix lets the shell-style assignment through.
  it "Process Start with an env-var prefix is launched via `env` (not eaten by nohup)" $
    withScript (mkDeployment [ procLeaf "a" "/srv/a" "ATLAS_PORT=3210 run-a" ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "NODE_OPTIONS=--title=rig:a ATLAS_PORT=3210 run-a" ]

  -- The typed `x-bosun.process.env` (e.g. purerl-tidal's rebar3
  -- `ERL_LIBS=_build/default/lib`) renders as a leading `KEY=VAL ` assignment
  -- that the `nohup env <cmd>` wrapper applies — typed data, same effect as the
  -- inline-prefix path above, but inspectable instead of buried in the command.
  it "Process Start with a typed env renders leading KEY=VAL assignments" $
    withScript (mkDeployment [ procLeafEnv "a" "/srv/a" "erl -pa ebin" [ Tuple (mkEnvVar "ERL_LIBS") "_build/default/lib" ] ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "ERL_LIBS=_build/default/lib NODE_OPTIONS=--title=rig:a erl -pa ebin" ]

  -- REGRESSION (note #398): a typed env VALUE with a space (the CoreAudio
  -- device name `BlackHole 2ch` on SuperDirt) must be single-quoted, or `env`
  -- reads `SUPERDIRT_DEVICE=BlackHole` as the assignment and `2ch` as the
  -- COMMAND (`env: 2ch: No such file or directory`). Space-free values
  -- (ERL_LIBS above) stay unquoted; only this one gets quotes.
  it "Process Start with a spaced env value single-quotes it (the BlackHole 2ch bug)" $
    withScript (mkDeployment [ procLeafEnv "a" "/srv/a" "./boot-superdirt.sh" [ Tuple (mkEnvVar "SUPERDIRT_DEVICE") "BlackHole 2ch" ] ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "SUPERDIRT_DEVICE='BlackHole 2ch' NODE_OPTIONS=--title=rig:a ./boot-superdirt.sh" ]

  -- A launch is titled `<group>:<service>` (Bosun.ProcessTitle). Every case
  -- above shows the half that rides in the environment. A command that runs
  -- `node` directly also gets the title as an option, because node cuts a
  -- title from the environment to the length of its own argument vector.
  it "a Process that runs node carries its title in the command too" $
    withScript (mkDeployment [ procLeaf "a" "/srv/a" "PORT=3100 node server/run.js" ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "NODE_OPTIONS=--title=rig:a PORT=3100 node --title=rig:a server/run.js" ]

  it "a service's own NODE_OPTIONS is kept, with the title after it" $
    withScript (mkDeployment [ procLeafEnv "a" "/srv/a" "node run.js" [ Tuple (mkEnvVar "NODE_OPTIONS") "--max-old-space-size=4096" ] ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "NODE_OPTIONS='--max-old-space-size=4096 --title=rig:a' node --title=rig:a run.js" ]

  -- REGRESSION (teardown fidelity): a command carrying its own trailing `&` used
  -- to be passed through verbatim — no reap, no barrier, and no pidfile — so its
  -- Stop had nothing to kill and said so to nobody. It now renders EXACTLY what
  -- the same command without the `&` renders, which is the whole claim: a
  -- trailing ampersand is a typing habit, not an opt-out of supervision.
  it "a Process command that backgrounds itself is tracked like any other (the & is dropped)" $
    withScript (mkDeployment [ procLeaf "a" "/srv/a" "run-a &" ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "NODE_OPTIONS=--title=rig:a run-a" ]

  -- The redirection-terminated shape the fixtures actually carry: stripping the
  -- `&` must leave `2>&1` intact (it ends in an ampersand too, one character
  -- earlier), and the launch's own redirect then wins because it comes last.
  it "dropping the trailing & does not eat the 2>&1 in front of it" $
    withScript (mkDeployment [ procLeaf "a" "/srv/a" "python3 -m http.server 8771 >greeter.log 2>&1 &" ]) (snap []) \lines ->
      lines `shouldEqual` [ launched "NODE_OPTIONS=--title=rig:a python3 -m http.server 8771 >greeter.log 2>&1" ]

  -- Stop kills the process GROUP Bosun recorded at launch (reaping the whole
  -- nohup→server tree) — its own processes, not whatever holds the port — and
  -- REPORTS which `TeardownVerdict` that established. The `|| true` this
  -- replaced turned "no pidfile, nothing signalled" into a green tick.
  it "down: a Process Stop kills the recorded process group AND reports what that did" $
    withDownScript (mkDeployment [ procLeaf "a" "/srv/a" "run-a" ]) \lines ->
      lines `shouldEqual` [ "p=$(cat /tmp/bosun-apply-a.pid 2>/dev/null | tr -dc 0-9); if [ -z \"$p\" ]; then echo bosun-stop:no-record; elif ! kill -0 -\"$p\" 2>/dev/null; then rm -f /tmp/bosun-apply-a.pid; echo bosun-stop:already-gone; elif ! kill -- -\"$p\" 2>/dev/null; then if kill -0 -\"$p\" 2>/dev/null; then echo bosun-stop:refused; else rm -f /tmp/bosun-apply-a.pid; echo bosun-stop:already-gone; fi; else i=0; while kill -0 -\"$p\" 2>/dev/null && [ \"$i\" -lt 50 ]; do sleep 0.1; i=$((i+1)); done; if ! kill -0 -\"$p\" 2>/dev/null; then rm -f /tmp/bosun-apply-a.pid; echo bosun-stop:reaped; else kill -KILL -- -\"$p\" 2>/dev/null; i=0; while kill -0 -\"$p\" 2>/dev/null && [ \"$i\" -lt 20 ]; do sleep 0.1; i=$((i+1)); done; if kill -0 -\"$p\" 2>/dev/null; then echo bosun-stop:survived; else rm -f /tmp/bosun-apply-a.pid; echo bosun-stop:killed; fi; fi; fi" ]

  -- The stop script is ssh-wrapped in SINGLE QUOTES for a remote host, so it may
  -- never contain an apostrophe of its own — one would close that quote and hand
  -- the remainder to the LOCAL shell. Asserted here rather than left to review.
  it "down: the Process Stop script carries no single quote (it is ssh-wrapped in them)" $
    withDownScript (mkDeployment [ procLeaf "a" "/srv/a" "run-a" ]) \lines ->
      A.any (String.contains (Pattern "'")) lines `shouldEqual` false

  -- A process that declares its group (Bosun.Executor.HostedGroup): the root
  -- group's `atlantis-supervisor`. Its launch is `HostGroup` and its stop
  -- `DropGroup`, which an edge that can host a group carries out in its own VM.
  -- Each RENDERS as the plain process command, which is what every other edge
  -- runs, so a script printed or run where no group can be hosted is exactly
  -- the script of a service that declared none.
  describe "a process that declares its group" do
    let
      declared = { compose: "/fx/atlantis/compose.yml", registry: "/fx/atlantis/registry.json", held: true, tailnetRead: false }
      plainLeaf = (procLeaf "a" "/srv/a" "run-a") { reachability = hostPort (port_ 3994) }
      groupLeaf = plainLeaf { launch = { executor: Process { cwd: absPath "/srv/a", command: "run-a", env: [], group: Just declared }, localName: "a", artifact: Nothing } }
      commandsOf d = case toEither (validate d) of
        Left _ -> []
        Right vd -> map _.command (applyScript (mkGroupName "rig") defaultTargets vd (plan vd { desired: vd, recorded: Nothing, observed: snap [] }))
      stopsOf d = case toEither (validate d) of
        Left _ -> []
        Right vd -> map _.command (downScript defaultTargets vd)

    it "launches as HostGroup, on the service's own port, carrying the plain launch and the plain stop" do
      case commandsOf (mkDeployment [ plainLeaf ]), stopsOf (mkDeployment [ plainLeaf ]), commandsOf (mkDeployment [ groupLeaf ]) of
        [ plainLaunch ], [ plainStop ], [ HostGroup hosting ] -> do
          hosting.group `shouldEqual` declared
          hosting.port `shouldEqual` port_ 3994
          (hosting.otherwise == plainLaunch) `shouldEqual` true
          (hosting.reap == plainStop) `shouldEqual` true
        _, _, _ -> fail "expected one plain launch, one plain stop and one HostGroup"

    it "stops as DropGroup, carrying the plain stop, and still reports its teardown" do
      case stopsOf (mkDeployment [ plainLeaf ]), stopsOf (mkDeployment [ groupLeaf ]) of
        [ plainStop ], [ DropGroup dropping ] -> do
          dropping.group `shouldEqual` declared
          (dropping.otherwise == plainStop) `shouldEqual` true
        _, _ -> fail "expected one plain stop and one DropGroup"

    it "renders, launch and stop, exactly as the same service with no group declared" do
      map renderCommand (commandsOf (mkDeployment [ groupLeaf ])) `shouldEqual` map renderCommand (commandsOf (mkDeployment [ plainLeaf ]))
      map renderCommand (stopsOf (mkDeployment [ groupLeaf ])) `shouldEqual` map renderCommand (stopsOf (mkDeployment [ plainLeaf ]))

    it "with no port to answer on it cannot be hosted: a plain launch" do
      case commandsOf (mkDeployment [ groupLeaf { reachability = (procLeaf "a" "/srv/a" "run-a").reachability } ]) of
        [ Shell _ ] -> pure unit
        _ -> fail "expected a plain Shell launch"

    it "on another machine it is the plain process over ssh, never hosted here" do
      case commandsOf (mkDeployment [ groupLeaf { locality = OnHost (mkHost "macmini") } ]) of
        [ Ssh _ (Shell _) ] -> pure unit
        _ -> fail "expected the plain launch, ssh-wrapped"

  it "Process Restart -> kill the recorded group, then relaunch (recording the new one)" $
    withScript (mkDeployment [ procLeaf "a" "/srv/a" "run-a" ]) (snap [ Tuple "a" Failed ]) \lines ->
      lines `shouldEqual`
        [ launched "NODE_OPTIONS=--title=rig:a run-a" ]

  -- A macmini container resolves to the macmini Target: ssh login, the remote
  -- compose workdir (so the file is found) and Docker Desktop's PATH (so a
  -- non-interactive ssh shell finds `docker`) — all from the target table, no
  -- host string in the planner. Its artifact is a PREBUILT image, so the launch
  -- is pull-not-build (docs/ARTIFACTS.md): `pull` then `up -d --no-build`.
  it "macmini Container Start (prebuilt image) -> ssh-wrapped pull-not-build" $
    withScript (mkDeployment [ containerLeaf "web" "macmini" ]) (snap []) \lines ->
      lines `shouldEqual`
        [ "ssh andrew@andrews-mac-mini 'cd /Users/andrew/psd3/polyglot-deploy && export PATH=/usr/local/bin:/opt/homebrew/bin:/Applications/Tailscale.app/Contents/MacOS:$PATH && export DOCKER_CONFIG=/Users/andrew/.docker-nocreds && docker compose pull web && docker compose up -d --no-build web'" ]

  -- A SourceBuild artifact (built per host) still launches via `up -d` (we can't
  -- do better without a shipped image), but the script carries a build-once-ship
  -- advisory `# MANUAL:` note — the drift made visible at apply time.
  it "macmini Container Start (source build) -> up -d PLUS a build-once-ship advisory" $
    withScript (mkDeployment [ sourceBuildLeaf "web" "macmini" "../site/web" ]) (snap []) \lines ->
      lines `shouldEqual`
        [ "ssh andrew@andrews-mac-mini 'cd /Users/andrew/psd3/polyglot-deploy && export PATH=/usr/local/bin:/opt/homebrew/bin:/Applications/Tailscale.app/Contents/MacOS:$PATH && export DOCKER_CONFIG=/Users/andrew/.docker-nocreds && docker compose up -d web'"
        , "# MANUAL: build-once-ship: web builds from source (../site/web) on the host — run `quartermaster build` to ship a prebuilt image instead (docs/PROVISIONING-SEAM.md)"
        ]

  -- A service with a Published address gets a SECOND command after its launch:
  -- `tailscale funnel` enabling its listening port on the public internet.
  it "a Published macmini service (prebuilt) ALSO emits a tailscale funnel publish step" $
    withScript (mkDeployment [ publishedLeaf "edge" "macmini" ]) (snap []) \lines ->
      lines `shouldEqual`
        [ "ssh andrew@andrews-mac-mini 'cd /Users/andrew/psd3/polyglot-deploy && export PATH=/usr/local/bin:/opt/homebrew/bin:/Applications/Tailscale.app/Contents/MacOS:$PATH && export DOCKER_CONFIG=/Users/andrew/.docker-nocreds && docker compose pull edge && docker compose up -d --no-build edge'"
        , "ssh andrew@andrews-mac-mini 'export PATH=/usr/local/bin:/opt/homebrew/bin:/Applications/Tailscale.app/Contents/MacOS:$PATH && export DOCKER_CONFIG=/Users/andrew/.docker-nocreds && tailscale funnel --bg 80'"
        ]

  it "a running service contributes no command (NoOp omitted)" $
    withScript (mkDeployment [ procLeaf "a" "/srv/a" "run-a" ]) (snap [ Tuple "a" Running ]) \lines ->
      lines `shouldEqual` []

-- | The whole launch line for service `a` in `/srv/a`, spelled out once: stop
-- | the recorded group (TERM, up to 5 s, then KILL, up to 2 s), refuse to
-- | launch over a group that is somehow still alive, and otherwise launch,
-- | recording the new group.
launched :: String -> String
launched command =
  "cd /srv/a && p=$(cat /tmp/bosun-apply-a.pid 2>/dev/null | tr -dc 0-9); "
    <> "if [ -n \"$p\" ]; then kill -- -\"$p\" 2>/dev/null; "
    <> "i=0; while kill -0 -\"$p\" 2>/dev/null && [ \"$i\" -lt 50 ]; do sleep 0.1; i=$((i+1)); done; "
    <> "if kill -0 -\"$p\" 2>/dev/null; then kill -KILL -- -\"$p\" 2>/dev/null; "
    <> "i=0; while kill -0 -\"$p\" 2>/dev/null && [ \"$i\" -lt 20 ]; do sleep 0.1; i=$((i+1)); done; fi; fi; "
    <> "{ [ -n \"$p\" ] && kill -0 -\"$p\" 2>/dev/null && echo \"bosun: not launched: the previous process group $p is still alive after TERM and KILL\" >>/tmp/bosun-apply-a.log; } || "
    <> "( nohup env " <> command <> " >/tmp/bosun-apply-a.log 2>&1 & ps -o pgid= -p $! | tr -d ' ' > /tmp/bosun-apply-a.pid ) &"
