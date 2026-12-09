-- | DESIGN §3.2 — `Executor`, the polymorphic launch mechanism as a sum.
-- |
-- | Mutual exclusion by construction: a service is launched *exactly one
-- | way*. This is the heart of "parse the `startCommand`" — once a string
-- | becomes an `Executor`, a service cannot be both compose-managed and
-- | launchd-managed, because that state has no representation.
module Bosun.Executor where

import Prelude

import Bosun.Atoms (AbsPath, EnvVar, Host, Port, Url)
import Bosun.Publish (PublishChannel)
import Data.Either (Either)
import Data.Generic.Rep (class Generic)
import Data.Maybe (Maybe)
import Data.Show.Generic (genericShow)
import Data.Tuple (Tuple)

-- | A `Process` that is a `bosun supervise` of another group can say so, by
-- | declaring that group. A supervisor that can host groups inside itself (the
-- | BEAM one) then runs the group in its own VM and never runs `command`; one
-- | that cannot (node, a one-shot `apply`, a remote host) runs `command`, as
-- | for any other process. Either way the service is the same service: one
-- | row in `/state`, one port, the same restart policy. The group answers on
-- | the service's own exposed port, so the port is not said twice.
type HostedGroup =
  { compose :: String
  , registry :: String
  , held :: Boolean         -- as `supervise --held`
  , tailnetRead :: Boolean  -- as `supervise --tailnet-read`
  }

data Executor
  = Process     { cwd :: AbsPath, command :: String, env :: Array (Tuple EnvVar String), group :: Maybe HostedGroup }
  | Container   ContainerSpec
  | SystemdUnit { unit :: String, scope :: SystemdScope }
  | LaunchdJob  { label :: String, keepAlive :: KeepAlive, throttleSec :: Maybe Int }
  -- | A static-site deployment: the `publish` channel encodes the platform +
  -- | delivery mechanism (CF Pages git-watched, CF Pages wrangler, GitHub
  -- | Pages), and `url` is the live URL Bosun probes for reachability. See
  -- | `Bosun.Publish` for the channel sum and why this shape replaces the
  -- | earlier anaemic `{ provider :: CDNProvider, domain :: Domain }`.
  | StaticCDN   { publish :: PublishChannel, url :: Url }
  | Remote      { via :: RemoteVia, inner :: Executor }   -- ssh wrapper; recursive
  | Unmanaged   String   -- prose-only registry rows: documentation, not instructions

derive instance Eq Executor

-- | `image` XOR `build` — both-at-once is unrepresentable (forbids
-- | docker-compose's `image:`+`build:` footgun at the type level).
newtype ContainerSpec = ContainerSpec
  { source       :: Either ImageRef BuildContext
  , internalPort :: Maybe Port
  , publish      :: Maybe Port   -- host:container; Nothing = internal only
  }

derive newtype instance Eq ContainerSpec
derive newtype instance Show ContainerSpec

newtype ImageRef = ImageRef String
derive newtype instance Eq ImageRef
derive newtype instance Ord ImageRef
derive newtype instance Show ImageRef

-- | `context` is a String, not an AbsPath: compose build contexts are
-- | normally *relative* to the compose file (e.g. `../foo/bar`).
newtype BuildContext = BuildContext { context :: String, dockerfile :: Maybe String }
derive newtype instance Eq BuildContext
derive newtype instance Show BuildContext

data SystemdScope = SystemScope | UserScope   -- DESIGN: System | User
derive instance Eq SystemdScope
derive instance Ord SystemdScope
derive instance Generic SystemdScope _
instance Show SystemdScope where show = genericShow

-- | launchd: `True` = relaunch always. Richer KeepAlive *conditions* live in
-- | `RestartPolicy` (D-E11); unmodeled KeepAlive keys ride in `extra`.
newtype KeepAlive = KeepAlive Boolean
derive newtype instance Eq KeepAlive
derive newtype instance Show KeepAlive

-- | The `ssh andrew@andrews-mac-mini …` wrapper, parsed rather than collapsed
-- | to an opaque string.
data RemoteVia = Ssh { user :: Maybe String, host :: Host }
derive instance Eq RemoteVia

-- | The mechanism tag, abstracting away an `Executor`'s payload. Half of a
-- | facet key `(Host, ExecutorMechanism)` (DECISIONS D-E3): "the two ways we
-- | deploy this" differ legitimately on host AND mechanism.
data ExecutorMechanism
  = MechProcess | MechContainer | MechSystemd | MechLaunchd | MechCDN | MechRemote | MechUnmanaged
derive instance Eq ExecutorMechanism
derive instance Ord ExecutorMechanism
derive instance Generic ExecutorMechanism _
instance Show ExecutorMechanism where show = genericShow

mechanism :: Executor -> ExecutorMechanism
mechanism = case _ of
  Process _ -> MechProcess
  Container _ -> MechContainer
  SystemdUnit _ -> MechSystemd
  LaunchdJob _ -> MechLaunchd
  StaticCDN _ -> MechCDN
  Remote _ -> MechRemote
  Unmanaged _ -> MechUnmanaged
