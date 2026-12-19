-- | Every document under `vectors/`, read by the description alone.
-- |
-- | `vectors/state/` holds group documents. Each is read and printed again;
-- | what comes back must be the `.expected` file beside it where there is
-- | one, and otherwise the document itself, byte for byte. A `refused-*`
-- | document must not read (its `.expected` says `UNREADABLE`).
-- |
-- | `vectors/serve-state/` holds router documents. A `refused-*` one must
-- | not read. Any other must read, and what it prints must read again and
-- | print the same (the JavaScript router writes `null` where the
-- | description leaves a field out, so the first print is not the input);
-- | where an `.expected` file sits beside it, the print must be that file.
-- |
-- | This is the same check `beam/conformance.sh` makes of the group
-- | documents in Bosun's own repository, without the BEAM.
module Test.Bosun.State.Main (main) where

import Prelude

import Bosun.Protocol.ServeState (printServeState, readServeState)
import Bosun.Protocol.State (printState, readState)
import Data.Argonaut.Parser (jsonParser)
import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (for_)
import Data.Maybe (Maybe(..), isJust, maybe)
import Data.String (Pattern(..))
import Data.String as String
import Data.Traversable (for)
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception (throw)
import Node.Encoding (Encoding(..))
import Node.FS.Sync (exists, readTextFile, readdir)

-- | Run from this package's directory the vectors are `vectors/`; run from
-- | the workspace that holds it they are one directory down.
vectorsDir :: Effect String
vectorsDir = do
  here <- exists "vectors"
  pure (if here then "vectors" else "state/vectors")

main :: Effect Unit
main = do
  root <- vectorsDir
  groupFails <- checkDir (root <> "/state") groupCase
  routerFails <- checkDir (root <> "/serve-state") routerCase
  let fails = groupFails <> routerFails
  unless (Array.null fails) do
    for_ fails \why -> log ("  ✗ " <> why)
    throw (show (Array.length fails) <> " vector(s) failed")
  log "bosun-state: every vector holds"

type Case = { name :: String, text :: String, expected :: Maybe String } -> Maybe String

checkDir :: String -> Case -> Effect (Array String)
checkDir dir check = do
  entries <- readdir dir
  let names = Array.sort (Array.mapMaybe (String.stripSuffix (Pattern ".json")) entries)
  when (Array.null names) (throw ("no vectors under " <> dir))
  results <- for names \name -> do
    text <- readTextFile UTF8 (dir <> "/" <> name <> ".json")
    let expectedPath = dir <> "/" <> name <> ".expected"
    hasExpected <- exists expectedPath
    expected <- if hasExpected then Just <$> readTextFile UTF8 expectedPath else pure Nothing
    let outcome = check { name, text, expected }
    log ((maybe "  ✓ " (const "  ✗ ") outcome) <> dir <> "/" <> name)
    pure (map (\why -> dir <> "/" <> name <> ": " <> why) outcome)
  pure (Array.catMaybes results)

groupCase :: Case
groupCase { name, text, expected } =
  case readState text of
    Nothing
      | isRefused name -> matches "UNREADABLE"
      | otherwise -> Just "did not read"
    Just doc
      | isRefused name -> Just "read, but it should be refused"
      | otherwise -> matches (printState doc)
  where
  want = case expected of
    Just e -> e
    Nothing -> text
  matches got = if got == want then Nothing else Just ("printed\n    " <> got <> "\n  wanted\n    " <> want)

routerCase :: Case
routerCase { name, text, expected } =
  case jsonParser text >>= readServeState of
    Left why
      | isRefused name -> Nothing
      | otherwise -> Just ("did not read: " <> why)
    Right state
      | isRefused name -> Just "read, but it should be refused"
      | otherwise ->
          let printed = printServeState state
          in case jsonParser printed >>= readServeState of
            Left why -> Just ("its own print did not read: " <> why)
            Right again
              | printServeState again /= printed -> Just "printing what it printed changed it"
              | Just e <- expected, e /= printed -> Just "printed something other than its .expected"
              | otherwise -> Nothing

isRefused :: String -> Boolean
isRefused = isJust <<< String.stripPrefix (Pattern "refused-")
