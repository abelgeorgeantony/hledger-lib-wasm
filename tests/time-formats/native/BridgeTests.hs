{-# LANGUAGE OverloadedStrings #-}
-- Native tests for the bridge's format-aware parsing, run against the REAL hledger-lib 1.52.1
-- readers (journalp / timeclockfilep / timedotfilep) through the bridge's own entry points.
-- bridge/Main.hs is compiled unchanged (see run.sh); only the JS string type is stubbed.
--
-- They check returned DATA (hours, accounts, tags, dates), not just "ok": true.
module Main (main) where

import Bridge hiding (main)
import GHC.Wasm.Prim
import Control.Monad (forM_, unless, when)
import Data.IORef
import Data.List (isInfixOf)
import Data.Scientific (Scientific)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString.Lazy.Char8 as BL
import qualified Data.Text as T
import qualified Data.Vector as V
import Data.Time
import System.Exit (exitFailure)

type V = A.Value

js :: String -> JSString
js = toJSString

decode :: JSString -> V
decode (JSString s) = maybe A.Null id (A.decode (BL.pack s))

at :: T.Text -> V -> V
at k (A.Object o) = maybe A.Null id (KM.lookup (K.fromText k) o)
at _ _ = A.Null

idx :: Int -> V -> V
idx i (A.Array xs) = maybe A.Null id (xs V.!? i)
idx _ _ = A.Null

arr :: V -> [V]
arr (A.Array xs) = V.toList xs
arr _ = []

str :: V -> String
str (A.String t) = T.unpack t
str _ = ""

num :: V -> Maybe Scientific
num (A.Number n) = Just n
num _ = Nothing

isOk :: V -> Bool
isOk v = at "ok" v == A.Bool True

-- | An hledger JSON amount -> (commodity, exact value)
amount :: V -> (String, Rational)
amount a =
  let q = at "aquantity" a
      m = maybe 0 toRational (num (at "decimalMantissa" q))
      p = maybe 0 round (num (at "decimalPlaces" q)) :: Int
  in (str (at "acommodity" a), m / (10 ^^ p))

amounts :: V -> [(String, Rational)]
amounts = map amount . arr

-- ------------------------------------------------------------------ plumbing
parseAs :: String -> String -> IO V
parseAs fmt txt = decode <$> hs_parseFile (js fmt) (js txt) (js "")

handleOf :: V -> Int
handleOf r = maybe (-1) round (num (at "handle" r))

report :: Int -> String -> String -> IO V
report h name query = decode <$> hs_runReport h (js name) (js query)

-- | parse, run the body with the handle, free it
withFile' :: String -> String -> (Int -> IO ()) -> IO ()
withFile' fmt txt body = do
  r <- parseAs fmt txt
  unless (isOk r) $ failure ("parse failed: " ++ show (at "error" r))
  when (isOk r) $ do
    let h = handleOf r
    body h
    hs_freeJournal h

-- | The transactions the bridge exposes: (date, description, [(account, amount text, tags)])
txns :: Int -> IO [(String, String, [(String, String, [(String, String)])])]
txns h = do
  j <- decode <$> hs_getJournalJSON h
  pure [ ( str (at "date" t), str (at "description" t)
         , [ (str (at "account" p), str (at "amount" p), [ (str (idx 0 g), str (idx 1 g)) | g <- arr (at "tags" p) ]) | p <- arr (at "postings" t) ] )
       | t <- arr (at "data" j) ]

-- | Register rows: (date, description, account, hours, running total)
regRows :: V -> [(String, String, String, Rational)]
regRows r = go "" "" (arr (at "data" r))
  where
    go _ _ [] = []
    go d s (row : rest) =
      let d' = if null (str (idx 0 row)) then d else str (idx 0 row)
          s' = if null (str (idx 2 row)) then s else str (idx 2 row)
          p  = idx 3 row
      in (d', s', str (at "paccount" p), sum (map snd (amounts (at "pamount" p)))) : go d' s' rest

balanceRows :: V -> [(String, Rational)]
balanceRows r = [ (str (idx 0 row), sum (map snd (amounts (idx 3 row)))) | row <- arr (idx 0 (at "data" r)) ]

balanceTotal :: V -> [(String, Rational)]
balanceTotal r = amounts (idx 1 (at "data" r))

-- ----------------------------------------------------------------- mini harness
failure :: String -> IO ()
failure msg = putStrLn ("  FAIL: " ++ msg)

main :: IO ()
main = do
  ref <- newIORef (0 :: Int, [] :: [String])
  let check name ok detail = do
        modifyIORef ref (\(n, bad) -> (n + 1, if ok then bad else (name ++ ": " ++ detail) : bad))
        putStrLn ((if ok then "ok    " else "FAIL  ") ++ name ++ (if ok then "" else "  -- " ++ detail))
      eq name actual expected = check name (actual == expected) ("expected " ++ show expected ++ ", got " ++ show actual)
      has name hay needle = check name (needle `isInfixOf` hay) ("expected to contain " ++ show needle ++ ", got " ++ show hay)
      isH x = ("h", x)

  ----------------------------------------------------------------- engineInfo
  info <- decode <$> hs_engineInfo
  eq "engineInfo.bridgeVersion is 3" (num (at "bridgeVersion" info)) (Just 3)
  eq "engineInfo.hledgerLib" (str (at "hledgerLib" info)) "1.52.1"
  eq "engineInfo.formats" (map str (arr (at "formats" info))) ["journal", "timeclock", "timedot"]
  let feats = map str (arr (at "features" info))
  forM_ ["parse-file", "timeclock-reader", "timedot-reader", "format-aware-handles", "engine-clock",
         "statements-cli-semantics", "account-types", "batch-delete", "mutation-source-guard", "transaction-source-info"] $ \f ->
    check ("engineInfo advertises " ++ f) (f `elem` feats) (show feats)
  check "engineInfo.clock has a UTC offset" (num (at "utcOffsetMinutes" (at "clock" info)) /= Nothing) (show info)

  ------------------------------------------------------------ parseFile contract
  bad <- parseAs "csv" "x"
  check "unknown format is refused" (not (isOk bad)) (show bad)
  has "unknown format message names the formats" (str (at "error" bad)) "expected journal, timeclock or timedot"
  empty <- parseAs "" "x"
  check "empty format is refused (never guessed)" (not (isOk empty)) (show empty)
  badOpts <- decode <$> hs_parseFile (js "timedot") (js "") (js "{not json")
  check "malformed options are refused" (not (isOk badOpts)) (show badOpts)
  noOpts <- decode <$> hs_parseFile (js "journal") (js "2026-01-01 x\n    a  1\n    b\n") (js "")
  eq "empty options string is fine" (isOk noOpts) True
  eq "parse response names the format" (str (at "format" noOpts)) "journal"

  --------------------------------------------------------------- journal intact
  let journalText = "2026-11-02 coffee\n    expenses:food  $4.50\n    assets:cash\n"
  withFile' "journal" journalText $ \h -> do
    t <- txns h
    eq "journal: one transaction" (length t) 1
    eq "journal: description" [ d | (_, d, _) <- t ] ["coffee"]
    b <- report h "balance" ""
    eq "journal: balance rows" (balanceRows b) [("assets:cash", -4.5), ("expenses:food", 4.5)]
    eq "journal: commodity is $" (map fst (concatMap (amounts . idx 3) (arr (idx 0 (at "data" b))))) ["$", "$"]
    upd <- decode <$> hs_balanceTransaction h (js "2026-11-03 tea\n    expenses:food  $2\n    assets:cash\n") (js "")
    eq "journal: balanceTransaction still works" (isOk upd) True
  old <- decode <$> hs_parseJournal (js journalText) (js "")
  eq "parseJournal compatibility wrapper still works" (isOk old) True
  eq "parseJournal handle is a journal" (str (at "format" old)) "journal"
  hs_freeJournal (handleOf old)
  -- forecast keeps working for journals
  let periodic = "~ monthly from 2026-01-01\n    expenses:rent  $10\n    assets:bank\n\n2026-01-01 x\n    a  $1\n    b\n"
  r0 <- decode <$> hs_parseJournal (js periodic) (js "")
  r1 <- decode <$> hs_parseJournal (js periodic) (js "1")
  n0 <- length <$> txns (handleOf r0)
  n1 <- length <$> txns (handleOf r1)
  eq "journal without forecast: only the real transaction" n0 1
  check "journal with forecast: forecast transactions are added" (n1 > 1) ("got " ++ show n1)
  hs_freeJournal (handleOf r0) >> hs_freeJournal (handleOf r1)

  ------------------------------------------------- format isolation / handle state
  let tcText = "i 2026/11/02 09:00:00 work:a\no 2026/11/02 10:00:00\n"
  asJournal <- parseAs "journal" tcText
  check "timeclock text is NOT readable as a journal" (not (isOk asJournal)) (show asJournal)
  asTimedot <- parseAs "timedot" tcText
  check "timeclock text is NOT readable as timedot" (not (isOk asTimedot)) (show asTimedot)
  tcAsTc <- parseAs "timeclock" tcText
  eq "the same text parses as timeclock" (isOk tcAsTc) True
  jAsTc <- parseAs "timeclock" journalText
  check "journal text is NOT readable as timeclock" (not (isOk jAsTc)) (show jAsTc)
  tcAgain <- parseAs "timeclock" tcText
  check "every load gets its own handle" (handleOf tcAsTc /= handleOf tcAgain) (show (handleOf tcAsTc, handleOf tcAgain))
  jj <- parseAs "journal" journalText
  g1 <- decode <$> hs_getJournalJSON (handleOf tcAsTc)
  g2 <- decode <$> hs_getJournalJSON (handleOf jj)
  eq "getJournalJSON reports the timeclock format" (str (at "format" g1)) "timeclock"
  eq "getJournalJSON reports the journal format" (str (at "format" g2)) "journal"
  eq "time transactions are not editable" (map (at "editable") (arr (at "data" g1))) [A.Bool False]
  eq "journal transactions stay editable" (map (at "editable") (arr (at "data" g2))) [A.Bool True]
  forM_ [ ("balanceTransaction", hs_balanceTransaction (handleOf tcAsTc) (js "2026-11-03 x\n    a  1h\n    b\n") (js ""))
        , ("updateTransaction", hs_updateTransaction (handleOf tcAsTc) 0 (js "2026-11-03 x\n    a  1h\n    b\n") (js ""))
        , ("deleteTransaction", hs_deleteTransaction (handleOf tcAsTc) 0 (js ""))
        , ("deleteTransactions", hs_deleteTransactions (handleOf tcAsTc) (js "[0]") (js "")) ] $ \(nm, act) -> do
    r <- decode <$> act
    check ("timeclock handle refuses " ++ nm) (not (isOk r)) (show r)
    has ("refusal of " ++ nm ++ " says why") (str (at "error" r)) "timeclock"
  tdH <- parseAs "timedot" "2026-11-02\na  ..\n"
  rd <- decode <$> hs_deleteTransaction (handleOf tdH) 0 (js "")
  check "timedot handle refuses deleteTransaction" (not (isOk rd)) (show rd)
  tcAfter <- txns (handleOf tcAsTc)
  eq "refused edits left the timeclock handle untouched" (length tcAfter) 1
  mapM_ (hs_freeJournal . handleOf) [tcAsTc, tcAgain, jj, tdH]
  gone <- decode <$> hs_getJournalJSON (handleOf tcAsTc)
  check "a freed handle is invalid (and its format forgotten)" (not (isOk gone)) (show gone)

  ------------------------------------------------------------------- TIMECLOCK
  -- a complete pair; comments; tags
  withFile' "timeclock" (unlines
      [ "; a comment line", "i 2026/11/02 09:00:00 work:coding  fix the bug ; project:wedger"
      , "o 2026/11/02 10:30:00 ; closing comment", "" ]) $ \h -> do
    t <- txns h
    eq "timeclock pair: one transaction" (length t) 1
    eq "timeclock pair: date and description" [ (d, s) | (d, s, _) <- t ] [("2026-11-02", "fix the bug")]
    b <- report h "balance" ""
    eq "timeclock pair: 1.5 hours on work:coding" (balanceRows b) [("work:coding", 1.5)]
    eq "timeclock amounts are hours, not money" (map fst (concatMap (amounts . idx 3) (arr (idx 0 (at "data" b))))) ["h"]
    pt <- report h "printtext" ""
    has "timeclock comment tag survives into print" (str (at "data" pt)) "project:wedger"
    tg <- report h "tags" ""
    eq "tags report lists the clock-in tag" (map str (arr (at "data" tg))) ["project"]

  -- no description: hledger describes the session by its times
  withFile' "timeclock" "i 2026/11/02 09:00:00 a\no 2026/11/02 10:00:00 a\n" $ \h -> do
    t <- txns h
    eq "timeclock without description: described by its times" [ d | (_, d, _) <- t ] ["09:00-10:00"]

  -- multiple simultaneous sessions, matched by account; an unnamed clock-out closes the latest
  let concurrent = unlines
        [ "i 2026/11/05 08:00:00 a", "i 2026/11/05 08:10:00 b", "i 2026/11/05 08:20:00 c"
        , "o 2026/11/05 09:00:00 a", "o 2026/11/05 10:00:00 c", "o 2026/11/05 11:00:00" ]
  withFile' "timeclock" concurrent $ \h -> do
    b <- report h "balance" ""
    -- a: 08:00-09:00 (named clock-out). c: 08:20-10:00 (named). unnamed 11:00 closes the remaining one, b: 08:10-11:00
    eq "concurrent sessions are matched by account" (balanceRows b) [("a", 1), ("b", 2.83), ("c", 1.67)]
    eq "concurrent sessions: total" (balanceTotal b) [isH 5.5]
    t <- txns h
    eq "concurrent sessions: three transactions" (length t) 3
  withFile' "timeclock" "i 2026/11/05 08:00:00 a\ni 2026/11/05 08:10:00 b\no 2026/11/05 09:00:00 a\no 2026/11/05 10:00:00\n" $ \h -> do
    b <- report h "balance" ""
    eq "an unnamed clock-out closes the most recent clock-in" (balanceRows b) [("a", 1), ("b", 1.83)]

  -- sessions crossing midnight are split; the first part ends at 23:59:59 (hledger 1.52.1)
  withFile' "timeclock" "i 2026/11/02 22:21:45 another:account\no 2026/11/03 02:00:34\n" $ \h -> do
    t <- txns h
    eq "midnight: two daily transactions" [ (d, s) | (d, s, _) <- t ] [("2026-11-02", "22:21-23:59"), ("2026-11-03", "00:00-02:00")]
    r <- report h "register" ""
    eq "midnight: per-day hours as hledger 1.52.1 rounds them" [ (d, h') | (d, _, _, h') <- regRows r ] [("2026-11-02", 1.64), ("2026-11-03", 2.01)]
    day <- report h "register" "date:2026-11-03"
    eq "midnight: a date query selects the second day only" (map (\(d, _, _, h') -> (d, h')) (regRows day)) [("2026-11-03", 2.01)]
  withFile' "timeclock" "i 2026/11/02 22:00:00 a\no 2026/11/05 01:00:00\n" $ \h -> do
    r <- report h "register" ""
    eq "midnight: a session over several days is split per day" [ (d, h') | (d, _, _, h') <- regRows r ]
      [("2026-11-02", 2), ("2026-11-03", 24), ("2026-11-04", 24), ("2026-11-05", 1)]

  -- POLICY (documented, not hidden): hledger 1.52.1 rounds every session to 0.01 h and ends the
  -- pre-midnight part at 23:59:59. These pin that behaviour so any change in the engine is noticed.
  withFile' "timeclock" "i 2026/11/02 09:00:00 a\no 2026/11/02 09:00:20\ni 2026/11/02 09:01:00 b\no 2026/11/02 09:01:05\n" $ \h -> do
    t <- txns h
    eq "policy: a 20 s session is 0.01 h and a 5 s session is 0 h (each session is rounded to 0.01 h)"
      [ s | (_, _, ps) <- t, (_, s, _) <- ps ] ["0.01h", "0"]
    b <- report h "balance" ""
    eq "policy: hledger's balance report leaves out an account whose time rounds to zero" (balanceRows b) [("a", 0.01)]
  withFile' "timeclock" "i 2026/11/02 09:00:00 a\no 2026/11/02 09:20:00\ni 2026/11/02 10:00:00 a\no 2026/11/02 10:20:00\ni 2026/11/02 11:00:00 a\no 2026/11/02 11:20:00\n" $ \h -> do
    b <- report h "balance" ""
    eq "policy: three 20-minute sessions are reported as 0.99 h (each rounds to 0.33), not 1.00" (balanceRows b) [("a", 0.99)]

  -- open sessions are closed at the engine's current local time
  now <- zonedTimeToLocalTime <$> getZonedTime
  let today = formatTime defaultTimeLocale "%Y/%m/%d" (localDay now)
  withFile' "timeclock" ("i " ++ today ++ " 00:00:00 running:now\n") $ \h -> do
    pr <- decode <$> hs_parseFile (js "timeclock") (js ("i " ++ today ++ " 00:00:00 running:now\n")) (js "")
    check "open session: the parse response carries asOf" (not (null (str (at "asOf" pr)))) (show pr)
    check "open session: the parse response carries the UTC offset" (num (at "utcOffsetMinutes" pr) /= Nothing) (show pr)
    hs_freeJournal (handleOf pr)
    b <- report h "balance" ""
    let [(_, hrs)] = balanceRows b
        expected = realToFrac (timeOfDayToTime (localTimeOfDay now)) / 3600 :: Double
    check "open session: closed at the engine's current local time (hours since midnight)"
      (abs (fromRational hrs - expected) < 0.03) ("expected about " ++ show expected ++ " h, got " ++ show hrs)
  withFile' "timeclock" "i 2999/01/01 00:00:00 future\n" $ \h -> do
    t <- txns h
    eq "open session started in the future counts as zero time, never negative" [ s | (_, _, ps) <- t, (_, s, _) <- ps ] ["0"]

  -- invalid input: errors, never exceptions, and the engine keeps working afterwards
  let invalid =
        [ ("orphan clock-out", "o 2026/11/02 10:00:00\n", "Could not find previous clockin")
        , ("overlapping same-account sessions", "i 2026/11/02 10:00:00 a\ni 2026/11/02 10:30:00 a\n", "Overlapping sessions")
        , ("clock-out before clock-in", "i 2026/11/02 10:00:00 a\no 2026/11/02 09:00:00 a\n", "earlier than the clockin")
        , ("garbage line", "i 2026/11/02 10:00:00 a\nbogus line\n", "unexpected") ]
  forM_ invalid $ \(nm, txt, needle) -> do
    r <- parseAs "timeclock" txt
    check ("invalid timeclock (" ++ nm ++ ") is an error response") (not (isOk r)) (show r)
    has ("invalid timeclock (" ++ nm ++ ") explains itself") (str (at "error" r)) needle
  okAfter <- parseAs "timeclock" tcText
  eq "the engine still parses after invalid input" (isOk okAfter) True
  hs_freeJournal (handleOf okAfter)

  -- reports over timeclock data
  withFile' "timeclock" concurrent $ \h -> do
    ac <- report h "accounts" ""
    eq "accounts report" (map str (arr (at "data" ac))) ["a", "b", "c"]
    q <- report h "balance" "acct:a"
    eq "balance query restricts the accounts" (balanceRows q) [("a", 1)]
    p <- report h "print" ""
    eq "print report returns the transactions" (length (arr (at "data" p))) 3
    pt <- report h "printtext" ""
    has "print text shows hours with the h commodity" (str (at "data" pt)) "1.00h"
    rg <- report h "register" "acct:b"
    eq "register query restricts the postings" [ (a, h') | (_, _, a, h') <- regRows rg ] [("b", 2.83)]

  --------------------------------------------------------------------- TIMEDOT
  let dotText = unlines
        [ "2026-11-02 Monday's work ; daytag:1"
        , "; a comment line"
        , "work:a  .... .."
        , "work:b  1.5"
        , "home:c  2h"
        , "# another comment style"
        , ""
        , "2026-11-03"
        , "work:a  ."
        , "x:y  AAB"
        , "x:y  C" ]
  withFile' "timedot" dotText $ \h -> do
    t <- txns h
    eq "timedot: one transaction per day" [ (d, s) | (d, s, _) <- t ] [("2026-11-02", "Monday's work"), ("2026-11-03", "")]
    b <- report h "balance" ""
    eq "timedot: dots are quarter hours, numbers are hours" (balanceRows b)
      [("home:c", 2), ("work:a", 1.75), ("work:b", 1.5), ("x:y", 1.0)]
    eq "timedot: amounts are plain numbers of hours (no money, no commodity)"
      (concatMap (map fst . amounts . idx 3) (arr (idx 0 (at "data" b)))) ["", "", "", ""]
    ac <- report h "accounts" ""
    eq "timedot: accounts" (map str (arr (at "data" ac))) ["home", "home:c", "work", "work:a", "work:b", "x", "x:y"]
  withFile' "timedot" "2026-11-02\nwork:a  .... ..\nwork:a  .\n" $ \h -> do
    b <- report h "balance" ""
    eq "timedot dots: 6 dots + 1 dot = 1.75 h" (balanceRows b) [("work:a", 1.75)]
  withFile' "timedot" "2026-11-02\nx  1h\ny  90m\nz  2d\nw  1w\nv  0.5\n" $ \h -> do
    b <- report h "balance" ""
    eq "timedot units: h, m, d, w and bare numbers" (balanceRows b) [("v", 0.5), ("w", 168), ("x", 1), ("y", 1.5), ("z", 48)]

  -- POLICY: units below an hour are rounded to 0.01 h by hledger's timedot reader.
  withFile' "timedot" "2026-11-02\na  1s\nb  30s\nc  5m\nd  20m\ne  20m\nf  20m\n" $ \h -> do
    t <- txns h
    eq "policy: units are rounded to 0.01 h (1s -> 0, 30s -> 0.01, 5m -> 0.08, 20m -> 0.33)"
      [ s | (_, _, ps) <- t, (_, s, _) <- ps ] ["0", "0.01", "0.08", "0.33", "0.33", "0.33"]
    b <- report h "balance" ""
    eq "policy: the total is the sum of the rounded entries (1.08), not of the exact ones" (balanceTotal b) [("", 1.08)]

  -- letter quantities: quarter-hour groups, each with a t: tag (hledger's own letterquantitiesp)
  withFile' "timedot" "2026-11-03\nx:y  AAB\nx:y  C\nz  .\n" $ \h -> do
    t <- txns h
    let ps = concat [ p | (_, _, p) <- t ]
    eq "letters: AAB becomes A=0.50 and B=0.25 postings with t: tags"
      [ (a, s, g) | (a, s, g) <- ps, a == "x:y" ]
      [ ("x:y", "0.50", [("t", "A")]), ("x:y", "0.25", [("t", "B")]), ("x:y", "0.25", [("t", "C")]) ]
    eq "letters: a plain dot posting has no type tag" [ g | (a, _, g) <- ps, a == "z" ] [[]]
    tg <- report h "tags" ""
    eq "letters: the t tag is visible to the tags report" (map str (arr (at "data" tg))) ["t"]
    rb <- report h "register" "tag:t=B"
    eq "letters: a tag query selects one letter type" [ (a, h') | (_, _, a, h') <- regRows rb ] [("x:y", 0.25)]
    ra <- report h "register" "tag:t=A"
    eq "letters: tag:t=A selects the AA group" [ (a, h') | (_, _, a, h') <- regRows ra ] [("x:y", 0.5)]
    bal <- report h "balance" "tag:t=."
    eq "letters: every letter-typed posting matches tag:t=." (balanceRows bal) [("x:y", 1.0)]

  -- day descriptions, multiple days, date queries
  withFile' "timedot" "2026-11-03 Day desc\na  .\n\n2026-11-04\na  ..\nb  CC\n" $ \h -> do
    t <- txns h
    eq "timedot: day descriptions and several days" [ (d, s) | (d, s, _) <- t ] [("2026-11-03", "Day desc"), ("2026-11-04", "")]
    r <- report h "register" "date:2026-11-04"
    eq "timedot: date query selects one day" [ (d, a, h') | (d, _, a, h') <- regRows r ] [("2026-11-04", "a", 0.5), ("2026-11-04", "b", 0.5)]
    r2 <- report h "balance" "date:2026-11-03"
    eq "timedot: date query on balance" (balanceRows r2) [("a", 0.25)]
    pt <- report h "printtext" ""
    has "timedot: print text keeps the day description" (str (at "data" pt)) "Day desc"
  withFile' "timedot" "2026-11-02\na  \n" $ \h -> do
    t <- txns h
    eq "timedot: an account with no quantity is accepted (zero time)" (length t) 1
  badDot <- parseAs "timedot" "2026-11-02\nw  3 x 1\n"
  check "invalid timedot is an error response" (not (isOk badDot)) (show badDot)
  has "invalid timedot explains itself" (str (at "error" badDot)) "unexpected"
  dotAsJournal <- parseAs "journal" "2026-11-02\nwork:a  ....\n"
  check "timedot text is NOT readable as a journal" (not (isOk dotAsJournal)) (show dotAsJournal)

  -- forecast is a journal-only feature: asking for it must not change time files
  fc <- decode <$> hs_parseFile (js "timeclock") (js tcText) (js "{\"forecast\": true}")
  eq "timeclock accepts the forecast option and ignores it" (isOk fc, str (at "format" fc)) (True, "timeclock")
  nfc <- length <$> txns (handleOf fc)
  eq "forecast option adds nothing to a time file" nfc 1
  fd <- decode <$> hs_parseFile (js "timedot") (js "2026-11-02\na  ..\n") (js "{\"forecast\": true}")
  nfd <- length <$> txns (handleOf fd)
  eq "forecast option adds nothing to a timedot file" nfd 1
  mapM_ (hs_freeJournal . handleOf) [fc, fd]

  -------------------------------------------------------------------- summary
  (n, failed) <- readIORef ref
  putStrLn ""
  putStrLn (show (n - length failed) ++ " of " ++ show n ++ " checks passed")
  unless (null failed) $ do
    mapM_ (putStrLn . ("  failed: " ++)) (reverse failed)
    exitFailure
