-- | The supervisor's pure tick-transition — the `recorded` state DESIGN D-7
-- | always reserved, made concrete for the live `bosun supervise` daemon.
-- |
-- | `bosun supervise` is "`plan` on a loop", but a stateless loop storms: a
-- | slow-boot service (a BEAM, a `spago run`) is observed `Down` on its
-- | readiness probe for several ticks while it binds, so the planner re-`Start`s
-- | it every tick — `beam.smp`×4, `spago`×6, the port never bound (the bug the
-- | Chair session hit, HANDOFF-ENGINE.md). The fix is launch *memory*: once we
-- | launch a service its process GROUP is alive (we hold its pgid) long before
-- | its port binds, and "group alive but not ready" is `Starting`, which the
-- | planner already turns into `NoOp`. This module threads that memory across
-- | ticks and folds it back into the `Snapshot` the planner sees.
-- |
-- | It is PURE and time is a *parameter* (`Millis` passed in at the seam), so the
-- | whole transition is deterministic and rides go-conformance byte-identically
-- | — exactly like `plan` / `applyScript`. The effectful loop (clock, timer,
-- | HTTP) stays in the CLI shim.
-- |
-- | Two states drive two behaviours:
-- |   * boot-grace — a launched service whose group is alive but isn't ready is
-- |     `Starting` until `bootGraceMs` elapses (then `Failed`: wedged, relaunch).
-- |   * backoff — after a crash relaunch we arm `suspendedUntil`; while suspended
-- |     the service reads `InBackoff` (the planner `NoOp`s it), so a fast-crash
-- |     loop is throttled exponentially rather than piled on.
-- |
-- | `restarts` (cumulative) and `since` (last transition) are the same
-- | bookkeeping ADR D-S1 wants for the Chair's `↻ N` badge — built once, used
-- | twice. `SupConfig` is deliberately the seed of a future per-service typed
-- | policy: it mirrors `Bosun.Health.RestartPolicy` (`backoff { minSec,
-- | maxRetries }`), so when the validated `Service` carries its own
-- | `RestartPolicy` the knobs resolve per service instead of one for the group.
module Bosun.Supervisor
  ( Millis
  , Observation
  , SvcState
  , SupState
  , SupConfig
  , Policies
  , Launch
  , defaultConfig
  , uniform
  , cfgFor
  , policyConfig
  , policies
  , emptySupState
  , initialSvc
  , lookupSvc
  , backoffMs
  , refine
  , recordLaunches
  , SuperviseDiff
  , superviseDiff
  , forgetLaunches
  , clearFails
  , markUnproven
  , AddressMiss(..)
  , addressService
  , gaveUp
  , Holdback(..)
  , holdbacks
  , holdBack
  ) where

import Prelude

import Bosun.Atoms (ServiceId, unServiceId)
import Bosun.Edge (Requirement(..))
import Bosun.Plan (Snapshot, Status(..))
import Bosun.Health (BaseRestart(..), RestartPolicy)
import Bosun.Service (Service, unServiceRef)
import Data.Array as A
import Data.Either (Either(..))
import Data.Foldable (foldr)
import Data.Generic.Rep (class Generic)
import Data.Int as Int
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.Show.Generic (genericShow)
import Data.String (Pattern(..))
import Data.String as String
import Data.Tuple (Tuple(..))

-- | Milliseconds since some fixed epoch — supplied by the caller's clock at the
-- | seam, never read here, so the transition stays pure/deterministic.
type Millis = Number

-- | One service's live-edge reading this tick: its readiness probe result, plus
-- | whether the process GROUP `apply` launched is still alive (the pgid signal,
-- | `kill(-pgid, 0)`). A service we launched whose group is alive but whose
-- | readiness hasn't passed is BOOTING, not Down — the distinction the
-- | relaunch-storm fix turns on.
type Observation =
  { ready :: Status
  , groupAlive :: Boolean
  }

-- | Per-service bookkeeping threaded across ticks. `restarts` is the cumulative
-- | badge the Chair renders (ADR D-S1); `fails` is the consecutive-failure count
-- | that drives exponential backoff and resets the moment the service is healthy
-- | again. `since` is the last-transition timestamp (the badge's "Xs ago").
-- | `unproven` marks a service relaunched by an operator after it had failed
-- | or been parked: its `fails` were given back, but nothing yet shows the
-- | cause is gone. It holds dependants back until the service is up.
type SvcState =
  { restarts       :: Int
  , fails          :: Int
  , unproven       :: Boolean
  , launchedAt     :: Maybe Millis
  , suspendedUntil :: Maybe Millis
  , status         :: Status
  , since          :: Millis
  }

type SupState = Map ServiceId SvcState

-- | The supervisor's knobs — a deliberate seed for a future per-service typed
-- | `Bosun.Health.RestartPolicy` (`base :: BaseRestart`, `backoff { minSec,
-- | maxRetries }`). Today one policy for the whole group; later, resolve one of
-- | these per service from its `RestartPolicy` at validate.
type SupConfig =
  { bootGraceMs   :: Millis    -- a launched-but-not-ready process is Starting this long
  , backoffBaseMs :: Millis    -- first backoff window after a crash
  , backoffMaxMs  :: Millis    -- exponential cap
  , maxRetries    :: Maybe Int -- give up (stop relaunching) past this; Nothing = forever
  }

-- | Conservative defaults: a 60s boot grace fits a `spago run` / BEAM cold start;
-- | 5s→60s exponential backoff; retry forever (a daemon should come back).
defaultConfig :: SupConfig
defaultConfig =
  { bootGraceMs: 60000.0
  , backoffBaseMs: 5000.0
  , backoffMaxMs: 60000.0
  , maxRetries: Nothing
  }

-- | The group's knobs plus the per-service overrides resolved from each
-- | service's declared `Bosun.Health.RestartPolicy` — the "later" the
-- | `SupConfig` comment promised, arrived.
-- |
-- | One policy for the whole group was wrong in a way that cost real money:
-- | with the FH-2 powered off, `fh2-daemon` was relaunched 2,912 times in
-- | seven days, and `es9-daemon` 1,335 — because "retry forever" was the only
-- | sentence the supervisor could say, and a rig has services for which it is
-- | the wrong one. A daemon whose HARDWARE went away is not a daemon that
-- | crashed; no number of relaunches will plug the module back in.
type Policies =
  { dflt      :: SupConfig
  , byService :: Map ServiceId SupConfig
  }

-- | Every service on the group's defaults — the old behaviour, and what a
-- | caller with no spec in hand (or a test) wants.
uniform :: SupConfig -> Policies
uniform dflt = { dflt, byService: Map.empty }

-- | The knobs in force for one service: its own if it declared a policy, the
-- | group's otherwise. A service absent from `byService` is not an error — it
-- | is the overwhelmingly common case.
cfgFor :: Policies -> ServiceId -> SupConfig
cfgFor ps sid = fromMaybe ps.dflt (Map.lookup sid ps.byService)

-- | Resolve one declared `RestartPolicy` against the group defaults.
-- |
-- | `Never` becomes `maxRetries: Just 0` — start it once, never relaunch it —
-- | which is why `decide`'s `exhausted` must not fire before the first launch.
-- |
-- | HONEST LOSS: `OnFailure` and `Always` are resolved IDENTICALLY, because the
-- | observation edge reads a process GROUP's existence, never an exit status,
-- | so Bosun cannot today tell a clean exit from a crash. Pretending otherwise
-- | would be the silent-lossy translation D-E11 forbids. It also would not have
-- | helped the case that prompted this: `fh2-daemon` exits **0** when the FH-2
-- | is absent, so every exit-code policy would have kept relaunching it. The
-- | RETRY CAP is what actually stops a hardware-absence storm, and the cap is
-- | expressible in both modes.
policyConfig :: SupConfig -> RestartPolicy -> SupConfig
policyConfig dflt p = dflt
  { backoffBaseMs = 1000.0 * Int.toNumber (max 1 p.backoff.minSec)
  , maxRetries = case p.base of
      Never -> Just 0
      _ -> p.backoff.maxRetries
  }

-- | Build the resolved table from the group defaults and each service's
-- | declared policy — what `bosun supervise` calls once per tick against the
-- | CURRENT deployment (so a `/control/reload` that changes a policy takes
-- | effect without restarting the supervisor).
policies :: SupConfig -> Array (Tuple ServiceId RestartPolicy) -> Policies
policies dflt xs =
  { dflt
  , byService: Map.fromFoldable (map (\(Tuple sid p) -> Tuple sid (policyConfig dflt p)) xs)
  }

emptySupState :: SupState
emptySupState = Map.empty

initialSvc :: Millis -> SvcState
initialSvc now =
  { restarts: 0
  , fails: 0
  , unproven: false
  , launchedAt: Nothing
  , suspendedUntil: Nothing
  , status: Down
  , since: now
  }

lookupSvc :: Millis -> ServiceId -> SupState -> SvcState
lookupSvc now sid = fromMaybe (initialSvc now) <<< Map.lookup sid

-- | Exponential backoff window for the `n`th consecutive failure (1-based),
-- | capped at `backoffMaxMs`: base · 2^(n-1).
-- |
-- | DO NOT "simplify" this by dropping the `min maxExp` on the EXPONENT. It
-- | looks redundant beside the `min cfg.backoffMaxMs` on the result, and it is
-- | not: that outer `min` caps the VALUE, and PureScript is strict, so it
-- | cannot cap the WORK. `pow2` is not tail-recursive — `2.0 * pow2 (n-1)`
-- | leaves a multiply pending — so without the clamp the doubling costs ONE
-- | STACK FRAME PER CONSECUTIVE FAILURE, to compute a number the outer `min`
-- | was always going to throw away.
-- |
-- | That is not theoretical. On 2026-08-31 the MBP was unplugged from the ES-9
-- | overnight; `es9-daemon`, `fh2-daemon` and `link-spike` failed continuously
-- | for ten hours, `fails` reached ~8,200, and `pow2` overflowed the stack.
-- | `Resident.js` catches the throw and re-fires the timer, so the tick never
-- | completed, group state never converged, and every reconcile relaunched all
-- | eleven services — 6,309 SuperCollider boots and a 33 MB log before anyone
-- | noticed. `fails` resets when a service goes healthy, which is why this is
-- | unreachable in normal operation and inevitable for a daemon whose hardware
-- | went away.
-- |
-- | Clamping the exponent is the honest fix rather than making `pow2`
-- | stack-safe: past n ≈ 1024 the doubling is `Infinity` anyway, so every frame
-- | beyond `maxExp` was buying nothing even when the stack held.
backoffMs :: SupConfig -> Int -> Millis
backoffMs cfg fails = min cfg.backoffMaxMs (cfg.backoffBaseMs * pow2 (min maxExp (fails - 1)))
  where
  -- Enough doublings to blow past any cap expressible in milliseconds; beyond
  -- this the outer `min` decides the answer, so further doubling is dead work.
  maxExp = 64
  pow2 n = if n <= 0 then 1.0 else 2.0 * pow2 (n - 1)

-- | The pure tick-transition. Given the live observations and the prior state,
-- | decide the `Status` the planner should see for each service — folding launch
-- | memory in (boot-grace → `Starting`, active backoff → `InBackoff`) — and carry
-- | each service's bookkeeping forward (`status`/`since` for the badge; `fails`
-- | and `suspendedUntil` reset on a healthy reading). Restart *counting* and
-- | arming the next backoff happen AFTER the plan, in `recordLaunches` — only the
-- | planner knows what it actually relaunched (incl. D-E5 coupled co-restart).
refine
  :: Policies
  -> Millis
  -> SupState
  -> Map ServiceId Observation
  -> { snapshot :: Snapshot, state :: SupState }
refine ps now prev obs =
  { snapshot: Map.fromFoldable (map (\(Tuple sid r) -> Tuple sid r.refined) stepped)
  , state: Map.fromFoldable (map (\(Tuple sid r) -> Tuple sid r.svc) stepped)
  }
  where
  stepped :: Array (Tuple ServiceId { refined :: Status, svc :: SvcState })
  stepped =
    (Map.toUnfoldable obs :: Array (Tuple ServiceId Observation))
      # map \(Tuple sid o) ->
          let
            s = lookupSvc now sid prev
            refined = decide (cfgFor ps sid) now s o
          in
            Tuple sid { refined, svc: transition now s refined }

-- | The refined status one service reports to the planner this tick.
decide :: SupConfig -> Millis -> SvcState -> Observation -> Status
decide cfg now s o = case o.ready of
  Running -> Running
  CompletedOk -> CompletedOk
  -- No probe could read it, but its group is alive — best signal we have is
  -- "process exists" (the launchd KeepAlive philosophy). Treat as up.
  Unknown _ | o.groupAlive -> Running
  _
    | suspended -> InBackoff
    | o.groupAlive -> if wedged then Failed else Starting
    -- Launched inside the grace, no group visible yet, and NEVER SEEN UP. The
    -- clause below used to collect this together with a genuine crash, but they
    -- are different facts and `s.status` is what tells them apart:
    --
    --   seen Running, group now gone  ⇒ it died. Failed, at once.
    --   never seen up, group not there yet ⇒ it may still be spawning.
    --
    -- Boot grace is the period in which we agreed not to judge, so for the
    -- second case it has to start at the LAUNCH rather than at the moment the
    -- group becomes observable — otherwise the grace is granted only to
    -- services that have already stopped needing it. Nothing noticed while
    -- nothing observed a rig in the same instant it was launched; `reconcile`
    -- on entry to `raised` does exactly that, and read every specimen as
    -- crashed.
    | booting -> Starting
    | exhausted -> InBackoff
    | isJust s.launchedAt -> Failed   -- launched, grace spent, group gone ⇒ crashed
    -- Seen up and now gone, though this supervisor never launched it: a
    -- service it ADOPTED at bring-up (Supervise.purs, `bringUp`). It died, so
    -- it is a crash like any other: counted, backed off, and subject to its
    -- restart policy. Read as `Down` it would be relaunched as a first start,
    -- with no count, no backoff and no regard for `restart: never`.
    | wasUp -> Failed
    | otherwise -> Down               -- never launched ⇒ bring it up
  where
  suspended = case s.suspendedUntil of
    Just t -> now < t
    Nothing -> false
  wedged = case s.launchedAt of
    Just l -> now - l >= cfg.bootGraceMs
    Nothing -> false
  -- Seen up since its launch, so a vanished group is a death, not a slow start.
  wasUp = case s.status of
    Running -> true
    CompletedOk -> true
    _ -> false
  booting = isJust s.launchedAt && not wedged && not wasUp
  -- A retry cap bounds RELAUNCHES, never the first bring-up: `isJust
  -- s.launchedAt` is what keeps the two apart. Without it `maxRetries: Just 0`
  -- — which is how `BaseRestart.Never` resolves — reads `0 >= 0` on a service
  -- that has never run and answers `InBackoff`, so the planner NoOps it and
  -- the service never starts at all. "Never restart" would silently have meant
  -- "never start", and the spec that asked for it would look ignored.
  exhausted = isJust s.launchedAt && case cfg.maxRetries of
    Just m -> s.fails >= m
    Nothing -> false

-- | Carry bookkeeping forward: stamp the new refined status (and `since` if it
-- | changed), and reset the backoff/consecutive-fail counters once healthy.
transition :: Millis -> SvcState -> Status -> SvcState
transition now s refined =
  let
    reset = case refined of
      Running -> s { fails = 0, unproven = false, suspendedUntil = Nothing }
      CompletedOk -> s { fails = 0, unproven = false, suspendedUntil = Nothing }
      _ -> s
  in
    reset
      { status = refined
      , since = if s.status == refined then s.since else now
      }

-- | A service the planner decided to launch this tick. `isRestart` distinguishes
-- | a crash relaunch (a `Restart` change — bumps the badge + arms backoff) from a
-- | first bring-up (a `Start` of a `Down` service — sets `launchedAt`, no backoff).
type Launch = { id :: ServiceId, isRestart :: Boolean }

-- | After the plan enacts, stamp launch memory: every launch sets `launchedAt`
-- | (so boot-grace starts ticking) and marks the service `Starting`. A `Restart`
-- | also bumps the cumulative `restarts` badge and the consecutive `fails`, and
-- | arms the next exponential backoff window.
recordLaunches :: Policies -> Millis -> Array Launch -> SupState -> SupState
recordLaunches ps now launches st = foldr stamp st launches
  where
  stamp l acc =
    let
      cfg = cfgFor ps l.id
      s = lookupSvc now l.id acc
      since' = if s.status == Starting then s.since else now
      s' =
        if l.isRestart then
          let f = s.fails + 1
          in s
            { restarts = s.restarts + 1
            , fails = f
            , launchedAt = Just now
            , suspendedUntil = Just (now + backoffMs cfg f)
            , status = Starting
            , since = since'
            }
        else
          s
            { launchedAt = Just now
            , suspendedUntil = Nothing
            , status = Starting
            , since = since'
            }
    in
      Map.insert l.id s' acc

-- ── hot-reload: what a resident `supervise` must do when its spec is re-read ──

-- | What a hot-reload must do to the RUNNING group when `supervise` re-reads the
-- | compose/registry while resident — the supervise analogue of
-- | `Bosun.Serve.serveDiff`. Keyed by `ServiceId` (stable across a reload), it
-- | partitions the union of old+new services by their RESTART SIGNATURE — the
-- | launch spec + host that determine the actual running process. A change to a
-- | service's deps / routes / probe alone does NOT appear here: those change what
-- | the planner *observes* or *orders*, not the process that is running, so they
-- | need no kill.
-- |
-- |   * `removed`   — in old, gone from new ⇒ stop it, forget its launch memory.
-- |   * `changed`   — in both, signature differs ⇒ stop the old generation and
-- |                   forget its memory, so the next keep-alive tick relaunches it
-- |                   with the new spec (a native Process has no cheaper restart;
-- |                   `Substrate.daemonize` reaps-before-launch regardless).
-- |   * `added`     — new only ⇒ nothing to stop; the next tick brings it up
-- |                   (no launch memory ⇒ observed `Down` ⇒ `Start`).
-- |   * `unchanged` — in both, identical signature ⇒ LEAVE IT RUNNING and, above
-- |                   all, KEEP its launch memory. This is the double-launch
-- |                   guard (note #397 part b): a reload that forgot memory would
-- |                   re-read a live UDP/socket daemon (es9-daemon on OSC 57130,
-- |                   link-spike) — which a TCP probe cannot see — as "never
-- |                   launched" and `Start` a SECOND copy, colliding on the
-- |                   CoreAudio device / OSC port. The pgid the supervisor holds
-- |                   is the honest liveness signal; preserving it across the
-- |                   reload is precisely what makes re-observe safe.
-- |
-- | Pure and order-deterministic (ids walked in sorted-Set order), so it rides
-- | node≡Go conformance like `serveDiff` / `refine`.
type SuperviseDiff =
  { removed   :: Array ServiceId
  , added     :: Array ServiceId
  , changed   :: Array ServiceId
  , unchanged :: Array ServiceId
  }

superviseDiff :: Map ServiceId Service -> Map ServiceId Service -> SuperviseDiff
superviseDiff old new =
  foldr bucket { removed: [], added: [], changed: [], unchanged: [] } allIds
  where
  allIds :: Array ServiceId
  allIds = Set.toUnfoldable (Set.union (Map.keys old) (Map.keys new))

  bucket sid acc = case Map.lookup sid old, Map.lookup sid new of
    Just o, Just n
      | sameProcess o n -> acc { unchanged = A.cons sid acc.unchanged }
      | otherwise -> acc { changed = A.cons sid acc.changed }
    Just _, Nothing -> acc { removed = A.cons sid acc.removed }
    Nothing, Just _ -> acc { added = A.cons sid acc.added }
    Nothing, Nothing -> acc   -- unreachable: sid came from old∪new

  -- The restart signature: everything that determines the actual launched
  -- process. `launch` (executor cwd/command/env for a Process, or the container
  -- spec) and `locality` (which machine / ssh target). All `Eq`, so this is a plain
  -- structural comparison — no bespoke Show/serialisation to drift.
  sameProcess o n =
    { locality: o.locality, launch: o.launch } == { locality: n.locality, launch: n.launch }

-- | Drop launch memory for a set of services — the counterpart to
-- | `recordLaunches`, used on hot-reload for the `removed`/`changed` services so
-- | the next tick sees them as un-launched (a `changed` service then relaunches
-- | with its new spec; a `removed` one, absent from the new deployment, simply
-- | stops being observed). Services NOT in the list keep their memory — the
-- | double-launch guard that `superviseDiff.unchanged` relies on.
-- | Zero the consecutive-failure count for named services, keeping the rest of
-- | their launch memory (the cumulative `restarts` badge especially).
-- |
-- | What an OPERATOR's restart means, as against a supervisor's. A retry cap
-- | parks a service that has failed too often — the right answer for a daemon
-- | whose hardware is unplugged — but "parked" has to be recoverable by the
-- | obvious gesture, or the cap is a trap. Plug the module back in and press
-- | restart: the launch fires either way (the control path forces the status),
-- | but with `fails` still over the line that one attempt is ALL the service
-- | gets, and if it needs a second it is parked again in silence. The person
-- | pressing the button asserts the cause is fixed; `fails` is precisely the
-- | accumulated belief that it is not, so it is what has to go.
-- |
-- | `restarts` deliberately survives — it is the historical badge, and a
-- | service that needed rescuing eleven times should still say so.
clearFails :: Array ServiceId -> SupState -> SupState
clearFails ids st = foldr (Map.update (\s -> Just s { fails = 0, suspendedUntil = Nothing })) st ids

-- | Mark a service relaunched by an operator after it had failed (or been
-- | parked) as `unproven`: its dependants wait until it is up. `clearFails`
-- | gives its retry budget back, which erased the only sign that it was not
-- | working, so its first try read as a first boot and launched what depends
-- | on it: on 2026-12-12 `fh2-drumkit` ran for 70 s, launched twice, against
-- | an `fh2-daemon` relaunched with the FH-2 still unplugged.
-- | A parked service has no record (parking forgets its launches), so one is
-- | made for it.
markUnproven :: Millis -> Array ServiceId -> SupState -> SupState
markUnproven now ids st = foldr (\sid acc -> Map.insert sid ((lookupSvc now sid acc) { unproven = true }) acc) st ids

forgetLaunches :: Array ServiceId -> SupState -> SupState
forgetLaunches ids st = foldr Map.delete st ids

-- ── holding a service back: parked, or waiting on one that is ────────────────

-- | Has this service spent its retry cap? Nothing further happens to it until
-- | someone restarts it. The same reading `/state` reports as `gaveUp`.
gaveUp :: Policies -> ServiceId -> SvcState -> Boolean
gaveUp ps sid s = case (cfgFor ps sid).maxRetries of
  Just m -> s.fails >= m
  Nothing -> false

-- | Why the supervisor keeps a service from being launched this tick.
-- |
-- |   * `Parked` — someone parked it (`POST /control/park?service=`): stopped,
-- |     and kept down until it is restarted.
-- |   * `WaitingOn d` — it depends on `d`, and `d` is not up and is parked,
-- |     waiting itself, or has failed since it last ran (retrying, or given
-- |     up). Launching it would only watch it fail: on 2026-12-12
-- |     `fh2-drumkit` was relaunched 1,842 times while `fh2-daemon`, its
-- |     dependency, had given up because the FH-2 was unplugged, and 8 more
-- |     while the daemon spent its retries. `depends_on` ordered the boot and
-- |     said nothing more. A dependency relaunched by an operator after
-- |     failing or being parked (`unproven`) holds them back until it is up.
-- |     A dependency on its FIRST boot (no fails yet) holds nothing back, so
-- |     the order of a bring-up is unchanged.
data Holdback = Parked | WaitingOn ServiceId
derive instance Eq Holdback
derive instance Generic Holdback _
instance Show Holdback where show = genericShow

-- | Every service held back this tick, and why.
-- |
-- | A dependency holds its dependant back unless it is only wanted (`Wants`,
-- | best-effort by definition) or only `PartOf` (reverse-only). Compose's
-- | list form of `depends_on`, the rig's spelling, is `Requires OnStarted`
-- | and holds; so does an edge with no requirement. Waiting is transitive, through services
-- | that are themselves waiting and not up. A dependant that is already
-- | RUNNING is not held back from anything: this decides launches only, and
-- | stopping what runs is `BindsTo`'s business, not this.
-- |
-- | Pure and order-free: a fixpoint over the services, which the validated
-- | graph's acyclicity bounds at one pass per service.
holdbacks :: Policies -> Set ServiceId -> Map ServiceId Service -> SupState -> Map ServiceId Holdback
holdbacks ps parked svcs st = settle (A.length ids + 1) start
  where
  ids :: Array ServiceId
  ids = Set.toUnfoldable (Map.keys svcs)

  start = Map.fromFoldable (map (\sid -> Tuple sid Parked) (A.filter (\sid -> Map.member sid svcs) (Set.toUnfoldable parked)))

  settle :: Int -> Map ServiceId Holdback -> Map ServiceId Holdback
  settle n m
    | n <= 0 = m
    | otherwise =
        let m' = foldr (addWaiting m) m ids
        in if Map.size m' == Map.size m then m else settle (n - 1) m'

  addWaiting m sid acc
    | Map.member sid acc = acc
    | up sid = acc
    | otherwise = case A.find (blocking m) (holdingDeps sid) of
        Just d -> Map.insert sid (WaitingOn d) acc
        Nothing -> acc

  blocking m d = not (up d) && (Map.member d m || failing d)

  -- Failed since it last ran: `fails` is cleared whenever it runs. `gaveUp`
  -- too, for a cap of 0, under which a service gives up with no fail counted.
  -- And `unproven`: relaunched after failing, with its fails given back.
  failing d = case Map.lookup d st of
    Just s -> s.fails > 0 || s.unproven || gaveUp ps d s
    Nothing -> false

  up d = case Map.lookup d st of
    Just s -> s.status == Running || s.status == CompletedOk
    Nothing -> false

  holdingDeps sid = case Map.lookup sid svcs of
    Nothing -> []
    Just svc -> map (unServiceRef <<< _.to) (A.filter (holds <<< _.requirement) svc.deps)

  holds = case _ of
    Just Wants -> false
    Just PartOf -> false
    _ -> true

-- | What the planner sees for a held-back service: `InBackoff`, which it
-- | leaves alone, in place of the `Down` or `Failed` that would launch it. A
-- | held-back service that is running is left as it is.
holdBack :: Map ServiceId Holdback -> Snapshot -> Snapshot
holdBack hb snap = foldr keep snap (Map.keys hb)
  where
  keep sid acc = case Map.lookup sid acc of
    Just Running -> acc
    Just CompletedOk -> acc
    Just Starting -> acc
    _ -> Map.insert sid InBackoff acc

-- ── addressing a service on the control surface ──────────────────────────────

-- | Why a `?service=<name>` on a group's control surface named nothing the
-- | group holds.
-- |
-- | The trap this exists for (FINDINGS-supervision-blind-spots.md §4): `bosun
-- | serve` addresses routes by PORT and `bosun supervise` addresses services by
-- | ID, and asking the wrong one answered `no service `X` in this group` — true,
-- | and it reads as "that daemon is not running" about a daemon that is running
-- | fine, because it is lazy-spawned by the router and therefore in no group at
-- | all. The operator goes looking for a registry problem. The router's half of
-- | this was fixed in bd28adc, where its 404 learned to distinguish nothing-at
-- | -all from brokered from a 421 to another host; this is the other half.
-- |
-- | Five findings were sharing one sentence, and two of them were already known
-- | to be in there: `LooksLikePort` is the trap itself, and `Unnamed` is the
-- | missing query parameter the old code commented on as landing in the same
-- | message. `NearMiss` and `Ambiguous` are the ones nobody had named — ids here
-- | are usually `<project>:<role>`, so asking for `itajara` is overwhelmingly a
-- | spelling rather than an absence, and whether the group can tell WHICH
-- | service was meant is a different answer again.
-- |
-- | Note what is deliberately NOT a case: "the router has this one". A group
-- | cannot know that without asking the router, and putting a synchronous HTTP
-- | call to another daemon on a control verb's refusal path buys a maybe-answer
-- | at the cost of a new failure mode (the router being down would make this
-- | refusal slow, or fail). The remedy is structural instead — say that
-- | lazy-spawned services live in no group and name where they do live, which
-- | is true whether or not the router happens to hold this one.
data AddressMiss
  = Unnamed                     -- ^ no `?service=` at all
  | LooksLikePort Int           -- ^ a port: the router's key, never a group's
  | NearMiss ServiceId          -- ^ exactly one id here could be what was meant
  | Ambiguous (Array ServiceId) -- ^ several could, and guessing is not this surface's job
  | NotInGroup                  -- ^ nothing here answers to it under any spelling
derive instance Eq AddressMiss
derive instance Generic AddressMiss _
instance Show AddressMiss where show = genericShow

-- | Read a control verb's `?service=` argument against the ids a group actually
-- | holds. `Right` ⇒ act on it; `Left` ⇒ refuse, and the constructor says which
-- | mistake to explain.
-- |
-- | A `NearMiss` is REPORTED, never acted on. Restarting `itajara:worker`
-- | because someone typed `itajara` would be a control surface guessing which
-- | process to signal, and the whole point of these refusals is that a surface
-- | which acts on something other than what it was asked teaches you to distrust
-- | it. Naming the id costs the operator one retry and no ambiguity.
addressService :: Array ServiceId -> String -> Either AddressMiss ServiceId
addressService ids asked = case A.find (\sid -> unServiceId sid == asked) ids of
  Just sid -> Right sid
  Nothing -> Left miss
  where
  miss
    | asked == "" = Unnamed
    -- Spellings before ports, since 2026-09-13 — and it used to be the other
    -- way round, on the reasoning that "a port-shaped string can never BE a
    -- service id". Project slugs retired in favour of Marginalia's numeric
    -- project ids, so ids are now `35:frontend`, the bare-project spelling an
    -- operator reaches for is `35`, and that sentence stopped being true: the
    -- near-miss path this function exists to serve was answering `that is a
    -- port` to the single most likely thing anyone would type.
    --
    -- The two readings genuinely overlap (`80` is both a port and Marginalia
    -- project 80), so the tie is broken on evidence rather than on shape: if
    -- this group actually holds a service under that project, the operator
    -- meant the project. Nothing in the group answers to it ⇒ the number can
    -- only have been a port, and that is the more useful thing to be told.
    | otherwise = case near of
        [ sid ] -> NearMiss sid
        [] -> portOrNothing
        several -> Ambiguous several

  portOrNothing = case Int.fromString asked of
    Just p -> LooksLikePort p
    Nothing -> NotInGroup

  -- Case-insensitive, and matching either way across the `<project>:<role>`
  -- colon: the two spellings an operator actually produces are the bare project
  -- of a `<project>:<role>` id, and a `<project>:<role>` for a group whose ids
  -- are bare (a compose-only group keys by the compose service name).
  key = String.toLower asked
  projectOf = String.toLower <<< fromMaybe "" <<< A.head <<< String.split (Pattern ":")
  near = A.filter candidate ids
  candidate sid =
    let full = String.toLower (unServiceId sid)
    in full == key || projectOf (unServiceId sid) == key || full == projectOf asked
