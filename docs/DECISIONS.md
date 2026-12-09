# Bosun — Decisions

Resolutions to the open questions raised in `SCENARIOS.md §E`. ADR-style:
each records the context, the decision, the concrete type change, and the
consequences. Type deltas are folded into `DESIGN.md`.

---

## D-E3 — Facet key vs must-agree fields

**Context.** One logical service can have several *deployment facets*
(`psd3-tilted-radio` runs both mbp-native @3013 and macmini-container behind
the edge). Reconciliation groups source instances by identity, then must
decide which fields are *allowed* to differ across facets and which
disagreements are *bugs*.

**Decision.** Three tiers:

| Tier | Fields | Rule |
|---|---|---|
| **Identity** (the grouping key) | `(ProjectId, Role)` | cannot differ — it's how instances are grouped into one `ServiceId` |
| **Facet key** (defines a facet) | `(Host, ExecutorMechanism)` | *legitimately* differs across facets — "the two ways we deploy this" |
| **Facet-local** | exposure/port, restart, env, exact probe wiring | may differ freely *between* facets; must agree *within* a facet |
| **Must-agree across facets** | the **dependency shape** (the set of `(target, requirement-kind)` edges) + the service contract | disagreement = `CrossSourceDrift` (a real conflict) |

This splits the loose word "drift" into two outcomes:
- **Facet divergence** — two facets differing on facet-local fields (port,
  name, exposure). *Expected; reported informationally,* not an error.
- **Conflict** — two sources describing the *same* facet that disagree on a
  facet-local field, **or** any cross-facet disagreement on the dependency
  shape. *An error* (`CrossSourceDrift`).

**Type.** `reconcile` partitions each `ServiceId`'s instances by facet key,
unifies (D-3 lattice meet) *within* each facet (conflicts there = errors),
and meets the must-agree projection *across* facets.

**Consequences.** `DESIGN.md §7`'s description of the registry↔compose
divergence as "drift" is sharpened: it is **facet divergence** (two facets),
surfaced to the human as "this service has two deployments, here's how they
differ" — *not* an error. The reconciler's real error-hunting is for
within-facet conflicts and contradictory dependency shapes.

---

## D-E2 — Single-facet is not drift

**Context.** A service present in only one source (mbp-only dev service, no
compose counterpart). Is "missing from the other source" drift?

**Decision.** **No.** Absence of a facet is never an error by default — a
single-facet service simply has one facet and nothing to conflict with.
Reconciliation never requires a service to appear in N sources.

Optionally, a deployment may declare an **`expectedFacets`** policy per
service (e.g. "this must have a `(macmini, container)` facet"); *then* a
missing expected facet is a reported error. Opt-in, not default.

**Type.** `expectedFacets :: Maybe (Set FacetKey)` on a service; `Nothing`
(the default) ⇒ never complain about absence.

**Consequences.** Follows directly from D-E3's facet model. Keeps the common
case quiet; lets the careful case assert coverage.

---

## D-E5 — Stop/restart propagation along `BindsTo` / `PartOf`

**Context.** `plan` must compute `Stop`/`Restart` changes, not just `Start`.
`BindsTo` (crash-coupling) and `PartOf` (reverse lifecycle) propagate
*backwards* along dependency edges; the algorithm and its termination need
pinning.

**Decision.** Dependency edges point `A → B` ("A depends on B"). **Start**
propagates *forward* (B before A, the boot order). **Stop/restart** propagates
*backward* — from the depended-upon to its dependents — over exactly two edge
kinds:

- For each `Stop(X)` or observed `X = Failed`: every `Y` with `Y BindsTo X`
  gets `Stop(Y)`.
- For each `Stop(X)`: every `Y` with `Y PartOf X` gets `Stop(Y)`; for each
  `Restart(X)`: every `Y` with `Y PartOf X` gets `Restart(Y)`.

Take the **transitive closure** over reverse `BindsTo`/`PartOf` edges. The
dependency graph is proven acyclic (the `BootOrder` certificate), so the
closure **terminates**. `Requires`/`Wants` do **not** propagate stop (only
`BindsTo`/`PartOf` couple lifecycle backwards — systemd's exact semantics).

**Ordering of stops** = the *reverse* of `BootOrder` stages: stop dependents
before the things they depend on.

**Type.** A pure closure step in plan construction:
`propagateStop :: ValidatedDeployment -> Set ServiceRef -> Set (ServiceRef × Change)`,
folded into `plan` before the staged `Plan` is emitted.

**Consequences.** `Stop` is a first-class part of `Plan`, computed
deterministically; killing a service correctly tears down what was bound to
it, and only that.

---

## D-E7 — Probe ports are the service's own listening port

**Context.** A compose service behind the edge has **no host port** but a
healthcheck hitting `http://localhost:<internalPort>/` inside the container
(`SCENARIOS.md C1`). May a `Probe`'s port be a non-host-exposed port?

**Decision.** **Yes.** A `Probe` addresses the service's *own listening
port* — host-published or internal — because health checks run from a vantage
that can reach it (inside the container, or on the host). The type does **not**
constrain `Probe` ports against `Exposure`. (Health *is* nested inside
port/socket-bearing exposure variants, so a `NoNetwork` service can't carry an
HTTP probe — that part stays a Tier-1 constraint.)

**Type.** No new constraint; documented invariant. `Probe.port` is free of
`Exposure`'s host-publication.

**Consequences.** Closes C1; avoids an over-constraint that would have made
the (very common) internal-service-with-healthcheck pattern unrepresentable.

---

## D-E8 — `ConfigSource` with supplier tracking

**Context.** `${VAR:-default}` (compose) resolves to bound / defaulted /
unbound. Only *unbound with no default and no supplier* should be
`UnboundReference`. Requires modelling who supplies a binding.

**Decision.** Separate a config *reference* from a config *supplier*; resolve
references against suppliers in scope at `validate`.

**Type.**
```purescript
data ConfigRef = ConfigRef EnvVar (Maybe String)   -- referenced var + optional inline default
data ConfigSupplier
  = InlineEnv (Array (Tuple EnvVar String))         -- compose environment: ; systemd Environment=
  | EnvFile AbsPath                                  -- compose env_file ; systemd EnvironmentFile=
  | ConfigMapRef String                              -- k8s
  | SecretRef String                                 -- k8s / Vault — PRESENCE tracked, value never read
```
`validate`: a `ConfigRef var mDefault` is satisfied iff some in-scope supplier
binds `var`, or `mDefault` is `Just`. Otherwise → `UnboundReference`. We track
the *name binding* and the *presence* of secrets; we never read secret values
(consistent with FOR-DEVOPS "ignore: secrets backends").

**Consequences.** Resolves C6. Also subsumes the SDI rule as a special case:
the public port must appear literally in the `startCommand` so SDI's rewrite
can land — i.e. the port is "supplied" by the command text, and its absence is
the same shape of error (`SdiContractViolation`).

---

## D-E11 — Conditional launchd `KeepAlive` vs `RestartPolicy`

**Context.** launchd `KeepAlive` can be a dict (`SuccessfulExit`,
`NetworkState`, `PathState`, `OtherJobEnabled`, `Crashed`) — strictly richer
than a `Never|OnFailure|Always|UnlessStopped` enum. Enrich, or accept loss?

**Decision.** **Enrich with the portable subset; report the rest as lossy.**
A restart policy is a base mode plus a set of additional conditions:

**Type.**
```purescript
type RestartPolicy =
  { base       :: BaseRestart            -- Never | OnFailure | Always | UnlessStopped
  , conditions :: Array RestartCondition  -- empty = unconditional
  }
data RestartCondition
  = WhilePathExists AbsPath   -- launchd PathState (RUNTIME keep-alive while path exists)
  | WhileNetworkUp            -- launchd NetworkState
  | OnlyIfCrashed             -- launchd Crashed ; ≈ systemd Restart=on-abnormal
  -- unmodeled KeepAlive dict keys ride in `extra` (D-4) and are reported on lossy emit
```

**Caution (honest cross-tool detail).** `WhilePathExists` is launchd's
*runtime* semantics (keep alive *while* the path exists); systemd's nearest is
`ConditionPathExists`, a *start-time* gate — **not the same thing**. So
`WhilePathExists` maps cleanly only to launchd; emitting it to systemd is a
*reported* lossy translation, not a silent one (E10's fidelity matrix). This
is exactly the kind of cross-tool semantic mismatch the lingua-franca claim
must handle by *reporting*, never by pretending.

**Consequences.** Resolves D3/E11 for the common, portable conditions; anything
exotic survives round-trip via `extra` and is never silently dropped.

---

## D-R1 — Retiring `Exposure`: opportunistic per-consumer pruning, not a big-bang pass

**Context.** `ADDRESS-TYPE.md` (adopted 2026-06-16) introduced
`Reachability` (a `Set Address` with explicit `BindScope`) as the stored
reachability model and kept the old `Exposure` sum alive as the derived
projection `classify :: Reachability -> Exposure`. That was deliberate: it let
every existing consumer keep compiling by reading `classify s.reachability`,
and kept the Detect golden + the backend-go differential byte-identical. The
open question (`ADDRESS-TYPE.md §10.3`): should we *finish the job* and delete
`Exposure`, leaving only the richer type?

**Decision.** **Yes — `Exposure` is a migration scaffold, not a permanent part
of the model — but retire it the way it was introduced: opportunistically,
per-consumer, never as a dedicated "rip out Exposure" pass.** Pruning a consumer
is justified only when `classify` is *in its way* (it needs structure `classify`
threw away), not for purity. The end state is not "`Reachability` replaces
`Exposure` 1:1": `Exposure` always conflated *where* (host vs internal) with
*what kind* (port vs socket vs proxy). The clean decomposition is
**`Reachability` = the data, `Openness` = the ordered security/ramp spine** —
once consumers read those two directly, the `Exposure` sum has no job left.

**Sequencing (cheapest- and safest-first):**

| Step | Consumer(s) | Cost | When |
|---|---|---|---|
| 1 | `Serve.admit`, `Observe.effectiveProbe` | **golden-neutral** — neither feeds the Detect conformance (`admit` is under `ServeMain`; `effectiveProbe` is CLI-only) | any time; strictly better (admit can choose among listeners + reject a loopback-bound port as unpublishable; observe probes the most-exposed port of a composite) |
| 2 | `exposureLabel` / the report → set-aware (`reachabilityLabel`) | **changes the Detect golden + conformance expectation** — must be a deliberate, reviewed golden regen; may surface *new* within-facet drift (two facets that `classify` collapsed to one label may now legitimately differ) | gate on "first real composite fixture exists" — until then `classify`'s collapse is a harmless lie (no fixture has a composite) |
| 3 | `View` wire (`exposure :: String`) | coordinate — the wire growing a `reachability` field is the **Pillar-3 / Chair session's** call (`ADDRESS-TYPE.md §8`); flipping `View` off `classify` unilaterally risks colliding with their work | whenever the badge needs the full `Address` |
| 4 | delete the `Exposure` type | one-line removal once no live consumer matches its constructors (optionally keep as a test/convenience export) | after 1–3 |

**Type.** No change lands with this ADR — it records the *plan*. End state:
`classify`/`Exposure` removed from the live path; `Openness` (already derived)
becomes the explicit spine for security checks and the viz colour-ramp;
`reachabilityLabel :: Reachability -> String` replaces `exposureLabel` and is
composite-aware.

**Consequences.** The migration stays low-risk *mechanically* — backend-go
already transpiles the richer type byte-identically (proven: 34 Go files,
`Set` + derived `Ord` over record-carrying constructors), so the type system
and the Go column will not fight the prune. The **only** step that touches an
irreversible contract is step 2's golden regen — that is the real decision point
and it is small. A standing follow-up rides along: the collision check currently
treats `Loopback`/`Internal` binds as non-contending (preserving the old
`InternalPort` behaviour), which is technically imprecise on a single host; the
richer type makes a future `bind-scope-overlap` refinement possible (see
`ADDRESS-TYPE.md §11`).

---

## D-S1 — The `/state` contract evolves additive-only; never a required field

**Context.** Bosun's `/state` endpoint is consumed by Bosun's Chair, which polls
it and decodes with an argonaut record decoder. Stage 2 (`supervise`,
`ROADMAP.md`) adds per-route runtime fields (`supervised`, `restarts`,
`lastTransitionAt`, `desired`) so self-healing restarts are observable across the
Chair's 1.5 s poll. Question raised in the engine↔Chair round 2
(`HANDOFF-CHAIR.md`): should any new field be *required* in the shared decoder?

**Decision.** **No — `/state` fields are added additive/optional, never
required.** The consumer set spans versions and modes: plain `serve` (no
supervisor) emits none of the Stage 2 fields, and older `serve`/`supervise`
binaries emit a subset. A required field would fail decode against exactly those
producers — re-breaking the `serve`↔`supervise` contract *parity* from the
opposite direction (the guarantee in `ROADMAP.md` Stage 2 / `HANDOFF-CHAIR.md`
round 2 is that the Chair lights up against either mode unchanged). So the Chair adds each field as `Maybe`
with graceful-absence rendering; the producer emits it only when meaningful. The
floor of the contract stays `{routes,redirects,rejected}` with
`RouteStatus{serviceId,publicPort,internalPort,up,pid}`.

**Consequences.** `/state` can grow indefinitely without a flag-day: any field
that some producer can't supply is simply absent, and every consumer must
tolerate absence. The cost is that the decoder can never *enforce* a field's
presence — semantic "is this a supervised producer?" must be inferred from a
value (e.g. `supervised == true`) rather than from the field's existence. Cheap
and correct given heterogeneous producers. (Failover's future `role`/`active`
fields ride the same rule.)

---

## D-G1 — `fleet.json` commit ownership: the write-owner (chair-server) commits

**Context.** `registry/fleet.json` is git-tracked, and the git history is
declared to be its audit trail — `.gitignore` ignores the atomic-write `.bak`
copies precisely because "the git history is the real long-tail audit." But
chair-server *rewrites* `fleet.json` at runtime on every `POST`/`DELETE`
(register/remove a server), and nothing commits it. So runtime writes pile up
as an uncommitted working-tree diff and only ever get committed ad hoc, bundled
into unrelated feature commits. Concrete trigger: a hand-registered row (the
liquid-purescript docs site) sat uncommitted overnight 2026-07-04→05 — exactly
the drift the audit-trail claim is supposed to prevent.

**Decision.** The owner of the write owns the commit. Immediately after its
atomic `writeFleet` + router reload, **chair-server git-adds and commits
`registry/fleet.json`** with a one-line message:

```
registry: <verb> <role> <projectId> @<port>
# e.g.  registry: add frontend juliet-whiskey-papa-juliet @3021
#       registry: rm  frontend juliet-whiskey-papa-juliet @3021
```

One registry mutation = one commit. Local only, **no push** (audit, not
distribution). Rejected alternatives: *author-commits-by-hand* (relies on
discipline; the overnight drift is the proof it fails) and *untrack-with-seed*
(contradicts the "git history is the audit" philosophy already encoded in
`.gitignore`, and loses the per-change ledger).

**Concrete change.** A best-effort `commitFleet` step in `chair-server`'s IO,
called after `writeFleet` in both `handleCreateServer` and `handleDeleteServer`
(`ChairServer/Main.purs`), running `git -C <repo> add registry/fleet.json &&
git -C <repo> commit -m …`. It **must be non-fatal**: a commit failure (dirty
tree, detached HEAD, no git identity) logs and continues — it must never fail
the registration, whose real success is the write + reload.

**Consequences.** `fleet.json`'s history becomes a clean per-change ledger of
registry mutations, authored by the daemon, matching the ephemeral-`.bak`
philosophy. Commit noise is bounded — registrations are rare events, not a hot
path. A daemon authoring commits means **no human review gate** on registry
changes; acceptable because the rows are machine-generated from a validated
POST and Andrew reviews via normal `git log`, not a pre-commit hook. **Interim,
until implemented:** whoever registers commits by hand with the same message
format (stated in `REGISTER-A-SERVICE.md`). Status 2026-07-05: decided;
implementation pending (the one code follow-up from the doc-only session).

---

## D-G2 — Quartermaster owns CDN publish; Bosun `apply` advises across the seam

**Context.** A `StaticCDN` service (a site declared with `x-bosun.static`) has to
reach its CDN somehow. Bosun's `apply` rendered it a dead-end `Manual "static-CDN
publish (not automated)"` — it knows WHERE the artifact lives and the channel, but
publishing is *provisioning*, not supervision. Meanwhile Quartermaster already
owns the sibling case: `build` ships source-built container images (build-once-
ship), and `Bosun.Publish`'s own header anticipated "the future `quartermaster
ship` verb". So the home for CDN publish was already implied; it just wasn't built.

**Decision.** **Quartermaster owns CDN publish**, as a new `quartermaster publish`
verb (chosen over folding it into `build`, which stays docker-only — `build`
overloads onto a static site badly, and `verify`/`publish` pair cleanly for the
StaticCDN lifecycle). Bosun does NOT publish; its `apply` advisory for a StaticCDN
service now **names the Quartermaster command**:

```
# MANUAL: static-CDN publish — run `quartermaster publish <compose> <registry>` …
```

exactly mirroring the SourceBuild → `quartermaster build` build-once-ship
advisory (`advisoryCommands`). Trigger is *advise-then-enact*, not auto-invoke:
`bosun apply` prints the command; you run `quartermaster publish` (one command —
"seamless" = one, not zero — keeps the advise/enact seam intact and Bosun
decoupled from QM).

**Concrete change.** `Bosun.Apply.manual` StaticCDN case → the QM-pointing
advisory. New Quartermaster `Publish` (pure plan, mirrors `Build`), `CLI.Publish`
(effectful edge), `publish` verb in `CLI.Main`, `Report.renderPublish`, and
`Runtime.runtimeOfExecutor` StaticCDN → the publish tool (`Wrangler`/`git`) so
`verify` asks "can this host publish?" instead of the old bogus `Unknown
"static-cdn"` → "install the runtime". MVP channel: `cloudflare-pages-wrangler`.
Procedure + host-prep in `PUBLISH-A-SITE.md`.

**Consequences.** The static-CDN half now matches the container half: Bosun
declares + advises, Quartermaster ships. `publish` is idempotent and one-shot
(ensure-project, clean-stage, deploy, ensure-domain — ~4 CF API calls, no retry
loops). Two credentials stay separate by necessity: wrangler OAuth (deploy +
domain attach) and a dedicated `QM_CF_DNS_TOKEN` (Zone:DNS:Edit, the CNAME) —
NOT `CLOUDFLARE_API_TOKEN`, which wrangler would hijack. The DNS-token
requirement is host-prep, the CF peer of `docker login` for build-once-ship
(cf #238's near-term "richer host checks"). Proven live 2026-07-05:
liquid-purescript.hylograph.net published end-to-end through `quartermaster
publish`. Deferred: the git-push channels; a `build:`-for-static hook; wiring
publish into the node≡backend-go conformance.

---

## D-B1 — Two runtimes, node and the BEAM; the Go column is removed

**Date.** 2026-11-17.

**Context.** Bosun was built as the showcase for the PureScript→Go backend
(Gnomon), and until November 2026 its documents called Go the primary runtime
and node the development shell. In practice no Go build of Bosun was ever the
one in service, and its build was red for stretches without anyone noticing.
The BEAM build (purerl), started 2026-11-11, went into service within a week:
the Mini's root, Minard and Atlantis are supervised by it. On 2026-11-16 Andrew
demoted Go as a runtime for the ecosystem: where Go was meant, use the BEAM or
Rust. The same day the Go build of Bosun stopped compiling, because `/state`
is now described with Hawser, whose byte functions have no Go twin.

**Decision.** Remove the Go column: the ten `.go` foreign files, the `go-*.sh`
scripts, `gnomon-bosun.sh`, `race-fix.py`, and the conformance programs that
existed only to be compiled to Go (`ApplyMain`, `ApplyCliMain`, `DockerMain`,
`MenagerieMain`, `ServeMain`, `RaceSpike`). `control-parity.sh` goes with
them, since it compared the node router to its Go twin and the router has no
other twin.

**Consequences.** Conformance is node against the BEAM (`beam/conformance.sh`,
and the Menagerie's two columns). Three things the Go column checked are no
longer checked by anything: the `apply` script from real files on a second
runtime, the docker executor on a second runtime, and the router under a race
detector. The router (`serve`) is the one part still on node only; when it
gets a BEAM twin, the parity check comes back against it. The documents that
record the Go work are kept, each with a note at the top.

---

## D-B2 — A group can be hosted inside the supervisor that launches it

**Date.** 2026-12-09.

**Context.** Each group was one `bosun supervise`, and so one VM. On the MBP
that is four: the root and the three groups it launches (Minard, Brunel,
Atlantis). Measured on the Mini, one held group of one service: the BEAM 66 MB
of physical footprint, node 32 MB, a hand-written minimal Go resident 5 MB;
idle CPU under 0.1 s per five minutes on all three. So four groups cost about
265 MB to hold four small loops. (The 170 to 290 MB each that prompted this
was a leak in the purerl `st` port, fixed in `purerl-ports` `36a69b8`; the
66 MB is what was left.) Going to Go was set aside: Bosun's old Go column no
longer compiles (the Go compiler took 40 GB on the generated code and did not
finish), and Andrew expects to drop Gnomon for one of two Go backends being
written elsewhere, which will be measured when they exist.

**Decision.** A process that is the supervisor of another group may declare
that group: `process.group: { compose, registry, held?, tailnet-read? }`
(`Bosun.Executor.HostedGroup`). Its launch is then `HostGroup` and its stop
`DropGroup` (`Bosun.Apply`). A supervisor that can host groups, the BEAM one,
runs the group as an Erlang process in its own VM, on the service's own port.
One that cannot (node, a one-shot `apply`, a service on another machine) runs
the service's `command`, as before: both commands render as the plain process
command, so no other exec edge changed.

The declaration sits on the root group's existing service, beside the
`command` it replaces at run time, for three reasons. The root's `/state`
keeps its row for each supervisor. The Chair builds its tree by reading
`supervise --port N <compose> <registry>` out of those services' commands
(`parseSupervise`, chair-server), and still can. And the root's own restart
policy keeps the group alive, so there is one supervision mechanism and not a
second keeper beside it. A separate groups file was built first and dropped
for exactly these.

**Consequences.**
- Four held groups in one VM measured 75 MB, about 3 MB for each group after
  the first.
- A hosted group and its host share a VM. They are isolated as Erlang
  processes: killing one group's process leaves the others' services, pids
  and restart counts untouched (`scripts/groups-acceptance.sh`). They are not
  isolated from the VM: a VM fault, or a restart to pick up a new Bosun
  build, restarts every hosted group at once, where before one group's
  supervisor could be bounced alone. Hot code loading is the BEAM's answer
  and is not built.
- The listener on a hosted group's port is the host itself, running from the
  service's own directory. Judged as any other service that is a claimable
  stranger, and `restart` stops claimable strangers; `judgeHostedHolding`
  reads it as ours.
- Upgrading needs no step of its own: a host started over supervisors that an
  earlier build launched as processes reaps each one before hosting its group.
- A group restarted in its host leaves the dozen `Effect.Ref` processes of its
  previous run behind (purerl's `Ref` is an unlinked `gen_server`). Small, and
  bounded by how often a group restarts; not fixed.
- Lines printed by hosted groups share the host's log, unlabelled.

---

## D-B3 — Where a service runs is a declared locality: one machine, or every machine

**Date.** 2026-12-09.

**Context.** A service's host was `Maybe Host`, and a registry row could only
say one thing about it: `host: <name>`. Brunel runs on every machine (it
watches its own machine's Nix store), and its row (216) said `host: macmini`.
So the MBP's `bosun serve` bound :3082 to answer it with a 421 to the Mini,
and took the port the MBP's own Brunel needs. Andrew: some services are per
machine, some are locked to one machine, and later some will be in service
groups or cluster-provisioned; every likely combination should be
expressible, but they need not all be built at once.

**Decision.** `Bosun.Atoms.Locality = OnHost Host | OnEveryMachine` replaces
`host :: Maybe Host` on `ServiceInstance`, `LooseService` and `Service`.
- A registry row says `"locality": "every-machine"` and names no `host`; a row
  with a `host` is locked to it, as every row was before. A row saying both,
  neither, or an unknown locality is not read.
- `bosun serve` never redirects a service on every machine: its copy here is
  this machine's own (`classifyHost`). With an empty `startCommand` it is a
  reservation, because a supervisor runs it.
- A service on every machine claims its ports on every machine the deployment
  names, so `validate` reports it colliding with anything locked to one of
  them on the same port.
- Wherever a single target is needed (apply, observe, docker), `lockedHost`
  gives `Nothing` for every machine, which those sites already read as "here".
- The view projects a locality as the host's name or `every-machine`.

The type is deliberately open: service groups, pools and cluster placement are
expected cases that are not built. Adding one is a new constructor, and the
compiler lists every site that must learn it. It is called locality, not
placement, because `docs/PLACEMENT-TYPE.md` proposes `Placement` for the
failure-domain path of an instance, which says where an instance is; locality
says where a service is meant to be.

**Consequences.**
- Row 216 is Brunel on every machine. The MBP's serve plan changes in that one
  row: :3082 goes from a 421 to a reservation.
- Compose services are always `OnHost`: a group's compose file is already
  per machine. Saying `every-machine` in compose is not built.
- Not yet done: Brunel has two shapes (a group of its own on the MBP, a
  root-group service on the Mini). The registry ids, merge and permissions
  work from `bosun-registry-known-issues` is separate and still open.

---

## Still open (deferred, not blocking)

- **E10** — the full EdgeKind × tool *fidelity matrix* (which requirement
  kinds survive/collapse/drop per target). The richer `Requirement` gradient
  (D-2) means we now know *what* to tabulate; building the table is a
  per-adapter task at implementation time.
- The reconciliation **identity fallback** when no `ProjectId` exists
  (`DESIGN.md §10`): a hand-maintained alias map vs interactive
  propose-merge. Leaning alias-map for MVP; revisit if it gets unwieldy.
