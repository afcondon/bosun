-- | Hosting a group inside this supervisor: the exec edge for
-- | `Bosun.Apply.HostGroup` and `DropGroup`.
-- |
-- | A service of one group can be the supervisor of another (the root group's
-- | `atlantis-supervisor`). Until 2026-12 that was always a process: a whole
-- | BEAM, 66 MB before it did anything, to hold one small loop, and a machine
-- | with four groups ran four. A service that declares its group
-- | (`process.group`, `Bosun.Executor.HostedGroup`) is instead run INSIDE the
-- | supervisor that launches it, where the supervisor can do that. Four held
-- | groups in one VM measured 75 MB.
-- |
-- | Nothing else about the service changes. It is still a row in its parent's
-- | `/state`, read by a TCP probe of its port and restarted by its parent's
-- | restart policy; the hosted group still answers `/state` and `/control` on
-- | that port, and a reader of either cannot tell where it runs.
-- |
-- | On the BEAM a hosted group is an Erlang process of its own, with its
-- | resident's processes linked to it, so it lives and dies as one and takes
-- | nothing else with it. node hosts nothing: `hostsGroups` is false there,
-- | and the exec edge runs the service's plain command.
module Bosun.CLI.Groups
  ( hostsGroups
  , hostGroup
  , dropGroup
  , ownPid
  ) where

import Prelude

import Bosun.Atoms (Port, unPort)
import Bosun.Holding (Pid, mkPid)
import Bosun.ProcessTitle (GroupName, unGroupName)
import Effect (Effect)
import Effect.Uncurried (EffectFn1, EffectFn3, runEffectFn1, runEffectFn3)

-- | Can this runtime host a group inside itself?
foreign import hostsGroups :: Boolean

-- | Start the group in this VM: `start` brings it up and opens its resident
-- | on `port` (it is `runSupervise`). A group of the same name already hosted
-- | here is stopped first, as a process launch first reaps the generation
-- | before it. False, and nothing started, if something else holds the port:
-- | a group brings its services up before it opens its resident, so one
-- | started onto a taken port would relaunch them and then answer nothing.
hostGroup :: GroupName -> Port -> Effect Unit -> Effect Boolean
hostGroup name port start = runEffectFn3 hostGroupImpl (unGroupName name) (unPort port) start

-- | Stop the group hosted here under that name. True if there was one. Its
-- | services are left running, as they are when a supervisor process is
-- | stopped: `down` on the group itself is what stops them.
dropGroup :: GroupName -> Effect Boolean
dropGroup name = runEffectFn1 dropGroupImpl (unGroupName name)

-- | This supervisor's own process: who holds the port of a group it hosts.
ownPid :: Effect Pid
ownPid = map mkPid ownPidImpl

foreign import hostGroupImpl :: EffectFn3 String Int (Effect Unit) Boolean
foreign import dropGroupImpl :: EffectFn1 String Boolean
foreign import ownPidImpl :: Effect Int
