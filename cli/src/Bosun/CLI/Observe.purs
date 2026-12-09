-- | The observation edge (DESIGN §4, PRINCIPLES.md — Phase 5/6).
-- |
-- | `observe :: TargetMap -> Maybe Host -> Probe -> Effect Status` is the first genuinely
-- | effectful edge beyond the file read: a *synchronous* probe of running
-- | reality (the no-Aff seam holds — straight-line `execSync`, no callbacks).
-- | It is read-only; nothing here mutates the rig.
-- |
-- | A probe that cannot reach its target returns `Down`, and a probe kind we
-- | cannot yet observe returns `Unknown` with a reason — never silently coerced
-- | to `Down` (PRINCIPLES.md). `observeSnapshot` walks a reconciled deployment
-- | and produces the `Snapshot` that `plan` consumes, closing the
-- | observe → plan loop.
module Bosun.CLI.Observe
  ( observe
  , observeSnapshot
  , observeSupSnapshot
  , observeHoldings
  , observeHolding
  ) where

import Prelude

import Bosun.Atoms (Host, ServiceId, lockedHost, unAbsPath, unHost, unPort)
import Bosun.CLI.Exec as Exec
import Bosun.Executor (Executor(..))
import Bosun.CLI.Groups (hostsGroups, ownPid)
import Bosun.Holding (Holding(..), HoldingEvidence, Pid, holdingScript, judgeHolding, judgeHostedHolding, readHoldingEvidence, tcpPorts)
import Bosun.Target (TargetMap, isRemote, resolveTarget)
import Bosun.Substrate (pidPath)
import Bosun.Exposure (Exposure(..))
import Bosun.Reachability (classify)
import Bosun.Health (Probe(..))
import Bosun.Plan (Reason(..), Snapshot, Status(..))
import Bosun.Service (Deployment, LooseService, deploymentServices)
import Bosun.Supervisor (Observation)
import Data.Map (Map)
import Data.Map as Map
import Data.Array as A
import Data.Maybe (Maybe(..), isJust)
import Data.String.Common (joinWith)
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Uncurried (EffectFn1, EffectFn2, EffectFn3, runEffectFn1, runEffectFn2, runEffectFn3)

-- host → port → path → HTTP status code as a string ("000" if unreachable)
foreign import probeHttpImpl :: EffectFn3 String Int String String
-- host → port → reachable?
foreign import probeTcpImpl :: EffectFn2 String Int Boolean
-- pid-file path → is any process in the recorded process GROUP alive?
foreign import probePgidAliveImpl :: EffectFn1 String Boolean
-- socket path → does the socket file exist?
foreign import probeSocketImpl :: EffectFn1 String Boolean
-- host command line → did it exit 0? (the only "whoever started it" reading)
foreign import probeExecImpl :: EffectFn1 String Boolean

observe :: TargetMap -> Maybe Host -> Probe -> Effect Status
observe targets mh = case _ of
  HttpGet g -> do
    code <- runEffectFn3 probeHttpImpl (hostAddr targets mh) (unPort g.port) g.path
    pure (httpStatus g.expectStatus code)
  TcpConnect p -> do
    ok <- runEffectFn2 probeTcpImpl (hostAddr targets mh) (unPort p)
    pure (if ok then Running else Down)
  SocketReady path -> do
    ok <- runEffectFn1 probeSocketImpl (unAbsPath path)
    pure (if ok then Running else Down)
  -- The only probe that answers "is it up, WHOEVER started it". Everything
  -- else here reads either a port we expect this service to bind or a process
  -- group we ourselves recorded, and a singleton daemon started by hand — or
  -- by DeepStar — satisfies neither while being perfectly alive.
  HostExec argv -> do
    ok <- runEffectFn1 probeExecImpl (execLine argv)
    pure (if ok then Running else Down)
  NoProbe -> pure (Unknown (ProbeUnreachable "no readiness probe"))
  -- ProcessAlive is keyed by the recorded pid-file, which only `observeService`
  -- (with the ServiceId in scope) can locate.
  ProcessAlive -> pure (Unknown (ProbeUnreachable "process probe needs the service context"))
  _ -> pure (Unknown (ProbeUnreachable "probe kind not observable yet"))

observeSnapshot :: TargetMap -> Deployment -> Effect Snapshot
observeSnapshot targets dep = do
  entries <- traverse probeOne (deploymentServices dep)
  pure (Map.fromFoldable entries)
  where
  probeOne :: LooseService -> Effect (Tuple ServiceId Status)
  probeOne s = Tuple s.id <$> observeService targets s

-- | The supervisor's reading: for every service, BOTH its readiness probe and
-- | whether the process GROUP `apply` launched is still alive (`pidPath s.id`).
-- | The pgid signal is what lets `Bosun.Supervisor.refine` tell "launched, still
-- | booting" (group alive, port not yet bound ⇒ `Starting`) from "actually down"
-- | (group gone) — the relaunch-storm fix. Closes observe → refine → plan.
observeSupSnapshot :: TargetMap -> Deployment -> Effect (Map ServiceId Observation)
observeSupSnapshot targets dep = do
  entries <- traverse probeOne (deploymentServices dep)
  pure (Map.fromFoldable entries)
  where
  probeOne :: LooseService -> Effect (Tuple ServiceId Observation)
  probeOne s = do
    ready <- observeService targets s
    groupAlive <- runEffectFn1 probePgidAliveImpl (pidPath s.id)
    pure (Tuple s.id { ready, groupAlive })

-- Service-aware probe: `ProcessAlive` is checked against the process GROUP
-- `apply` recorded for this service (`pidPath s.id`) — the honest liveness signal
-- for a UDP/socket/no-network daemon (es9/link/fh2) a TCP probe would mis-read,
-- and the supervisor's keep-alive signal for them. Everything else delegates to
-- the host/network `observe`.
observeService :: TargetMap -> LooseService -> Effect Status
observeService targets s = case effectiveProbe s of
  ProcessAlive -> do
    alive <- runEffectFn1 probePgidAliveImpl (pidPath s.id)
    pure (if alive then Running else Down)
  p -> observe targets (lockedHost s.locality) p

-- A service with no declared readiness probe but a listening port is observable
-- by the port itself: a successful TCP connect is the implicit liveness signal.
-- (A docker `ExecCmd` healthcheck runs inside the container and is not
-- host-observable, so it is left to the explicit-probe path.)
effectiveProbe :: LooseService -> Probe
effectiveProbe s = case s.readiness of
  NoProbe -> case classify s.reachability of
    HostPort p -> TcpConnect p
    InternalPort p -> TcpConnect p
    _ -> NoProbe
  p -> p

-- Docker's `test:` convention names the FORM in the first token, not the
-- program: `CMD` is argv, `CMD-SHELL` is a shell line. Both are run here as a
-- shell line (the same space-joined convention `renderCommand` uses for a
-- service's own start command), so the leading token is dropped rather than
-- executed as if it were a binary called `CMD`.
execLine :: Array String -> String
execLine argv = joinWith " " case A.uncons argv of
  Just { head, tail } | head == "CMD" || head == "CMD-SHELL" -> tail
  _ -> argv

-- Where to dial a service's host: the address its target gives. On the MBP
-- the defaults say `mbp` is localhost and `macmini` is its tailnet name; on
-- the Mini, `fixtures/macmini-router/targets.json` says `macmini` is localhost.
--
-- This used to be a table written from the MBP's point of view ("the probing
-- machine is the mbp"), which the Mini's supervisor inherited: it dialled its
-- own services at `andrews-mac-mini`, the tailnet interface. Every service
-- there bound 0.0.0.0, so nobody saw it, until one bound 127.0.0.1 (the
-- Pythia example APIs, 2026-11-29) and was read as never ready and relaunched
-- on a backoff for as long as it ran.
--
-- A host with no target is dialled by its own name, as before.
hostAddr :: TargetMap -> Maybe Host -> String
hostAddr targets = case _ of
  Nothing -> "localhost"
  Just h -> case Map.lookup h targets of
    Just target -> target.address
    Nothing -> unHost h

httpStatus :: Int -> String -> Status
httpStatus expect code
  | code == "000" = Down            -- nothing answered the connection
  | code == show expect = Running   -- answered with the expected status
  | otherwise = Failed              -- answered, but the wrong status

-- | WHOSE process holds each service's port (Bosun.Holding) — the reading that
-- | tells an owned `running` from a stranger answering on our port. One
-- | evidence script covers every local service with a TCP port; a service on a
-- | remote host is reported unobservable rather than guessed at, since `lsof`
-- | here would be describing the wrong machine.
-- |
-- | Not part of the tick. Nothing acts on a stranger unasked, so this runs only
-- | where the answer is read: `/state`, and a `restart` about to act.
observeHoldings :: TargetMap -> Array LooseService -> Effect (Map ServiceId Holding)
observeHoldings targets svcs = do
  let
    ported = A.filter (\s -> isLocal s && tcpJudged s) svcs
    ports = A.nub (A.concatMap (\s -> tcpPorts s.reachability) ported)
  ev <-
    if A.null ported then pure (readHoldingEvidence { ran: false, output: "" })
    else do
      res <- Exec.execLine (holdingScript ports (map (\s -> { sid: s.id, cwd: serviceCwd s }) ported))
      pure (readHoldingEvidence { ran: res.ok, output: res.message })
  self <- ownPid
  pure (Map.fromFoldable (map (\s -> Tuple s.id (judgeOne self ev s)) svcs))
  where
  isLocal s = not (isRemote (resolveTarget targets (lockedHost s.locality)))

  judgeOne :: Pid -> HoldingEvidence -> LooseService -> Holding
  judgeOne self ev s =
    if not (tcpJudged s) then NoPort
    else if isLocal s then
      (if hostedHere s then judgeHostedHolding self else judgeHolding)
        ev { sid: s.id, ports: tcpPorts s.reachability, cwd: serviceCwd s }
    else Unobservable "the service runs on a remote host"

  -- A service whose group this supervisor runs inside itself
  -- (Bosun.CLI.Groups): the listener on its port is this very process.
  hostedHere s = hostsGroups && case s.launch.executor of
    Process p -> isJust p.group
    _ -> false

  -- Judged only when the service's STATUS is read through its TCP port — a
  -- connect or an HTTP GET. Those are exactly the services a stranger on the
  -- port can pass off as running, which is the failure this reading exists
  -- for. A service read by `probe: exec`, `process` or a socket (the UDP/OSC
  -- daemons: es9-daemon, link-spike, superdirt) would find nobody on a TCP
  -- lookup of its UDP port and report `none`, which is false; its status is
  -- not about who holds a TCP port, so it is not judged here.
  tcpJudged s = not (A.null (tcpPorts s.reachability)) && case effectiveProbe s of
    TcpConnect _ -> true
    HttpGet _ -> true
    _ -> false

-- | One service's holding (what `restart` reads just before it acts).
observeHolding :: TargetMap -> LooseService -> Effect Holding
observeHolding targets s = do
  m <- observeHoldings targets [ s ]
  pure (fromMaybe' m)
  where
  fromMaybe' m = case Map.lookup s.id m of
    Just h -> h
    Nothing -> Unobservable "no reading"

-- The directory a process service is launched from — what a claimable
-- stranger must share. Other executors have none, so nothing they hold is
-- claimable.
serviceCwd :: LooseService -> Maybe String
serviceCwd s = case s.launch.executor of
  Process p -> Just (unAbsPath p.cwd)
  _ -> Nothing
