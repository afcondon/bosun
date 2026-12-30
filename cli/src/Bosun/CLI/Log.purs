-- | The supervisor's log line: the text, with the local time in front.
-- |
-- | A supervisor writes to a file that launchd (or systemd) holds open for
-- | months. Until 2026-12-30 no line in it carried a time, so a fault that
-- | wrote 394,000 lines to the Mini's log could be placed only by a directory
-- | name that had since changed. `log` here is `Effect.Console.log` with
-- | `stamp` before each line; a resident imports it in place of the console's.
-- |
-- | The one-shot commands (`plan`, `apply`, `check`) print for a person at a
-- | terminal and keep the plain console.
module Bosun.CLI.Log
  ( log
  , stamped
  , stamp
  ) where

import Prelude

import Data.String (Pattern(..), joinWith, split)
import Effect (Effect)
import Effect.Console as Console

-- | The local time, to the second: `2026-12-30 10:19:05`.
foreign import stamp :: Effect String

-- | Each line of `text` with `time` before it. An empty line stays empty, so
-- | a blank separator is still one.
stamped :: String -> String -> String
stamped time text = joinWith "\n" (map line (split (Pattern "\n") text))
  where
  line = case _ of
    "" -> ""
    l -> time <> " " <> l

log :: String -> Effect Unit
log text = do
  time <- stamp
  Console.log (stamped time text)
