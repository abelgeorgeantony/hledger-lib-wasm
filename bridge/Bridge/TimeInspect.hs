{-# LANGUAGE OverloadedStrings #-}
module Bridge.TimeInspect
  ( inspectTimeclockImpl
  , inspectTimedotImpl
  ) where

import Control.Applicative ((<|>))
import Data.Aeson (FromJSON(..), Value(..), eitherDecodeStrict, object, toJSON, withObject, (.:?), (.=))
import Data.Aeson.Types (Pair)
import Data.Char (isAlpha, isDigit, isSpace)
import Data.List (group, sort)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isNothing)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Calendar (Day)
import Data.Time.Format (defaultTimeLocale, formatTime, parseTimeM)
import Data.Time.LocalTime (LocalTime(..), TimeZone(..), diffLocalTime)

import Hledger.Data.Errors ()
import Hledger.Read.Common (transactioncommentp)
import qualified Text.Megaparsec as MP
import Bridge.Types
  ( currentLocal, formatClock, jsonError, splitLinesClean
  )

commentTags :: T.Text -> [(T.Text, T.Text)]
commentTags cmt
  | T.null (T.strip cmt) = []
  | otherwise = case MP.parse transactioncommentp "" ("; " <> cmt <> "\n") of
      Right (_, tags) -> tags
      Left _          -> []

-- ---------------------------------------------------------------------------
-- Diagnostics

data Diagnostic = Diagnostic
  { diagLine     :: !Int
  , diagSeverity :: !T.Text
  , diagCode     :: !T.Text
  , diagMessage  :: !T.Text
  }

diagJson :: Diagnostic -> Value
diagJson d = object
  [ "line"     .= diagLine d
  , "severity" .= diagSeverity d
  , "code"     .= diagCode d
  , "message"  .= diagMessage d
  ]

-- ---------------------------------------------------------------------------
-- Timeclock source-level inspection

data InspectTimeclockOpts = InspectTimeclockOpts
  { itoNow :: Maybe T.Text
  }

instance FromJSON InspectTimeclockOpts where
  parseJSON = withObject "InspectTimeclockOpts" $ \o ->
    InspectTimeclockOpts <$> o .:? "now"

data RawTcEntry = RawTcEntry
  { rteCode        :: !T.Text
  , rteTimestamp   :: !LocalTime
  , rteAccount     :: !T.Text
  , rteDescription :: !T.Text
  , rteComment     :: !T.Text
  , rteTags        :: ![(T.Text, T.Text)]
  , rteLine        :: !Int
  , rteRaw         :: !T.Text
  }

rawTcEntryJson :: RawTcEntry -> Value
rawTcEntryJson e = object
  [ "code"        .= rteCode e
  , "timestamp"   .= formatClock (rteTimestamp e)
  , "date"        .= T.pack (formatTime defaultTimeLocale "%Y-%m-%d" (localDay (rteTimestamp e)))
  , "time"        .= T.pack (formatTime defaultTimeLocale "%H:%M:%S" (localTimeOfDay (rteTimestamp e)))
  , "account"     .= rteAccount e
  , "description" .= rteDescription e
  , "comment"     .= rteComment e
  , "tags"        .= rteTags e
  , "sourceLine"  .= rteLine e
  , "rawLine"     .= rteRaw e
  ]

data TcSession = TcSession
  { tcsAccount         :: !T.Text
  , tcsDescription     :: !T.Text
  , tcsComment         :: !T.Text
  , tcsTags            :: ![(T.Text, T.Text)]
  , tcsStart           :: !LocalTime
  , tcsEnd             :: !LocalTime
  , tcsIsOpen          :: !Bool
  , tcsCrossesMidnight :: !Bool
  , tcsDurationSecs    :: !Double
  , tcsStartLine       :: !Int
  , tcsEndLine         :: !(Maybe Int)
  }

tcSessionJson :: TcSession -> Value
tcSessionJson s = object
  [ "account"         .= tcsAccount s
  , "description"     .= tcsDescription s
  , "comment"         .= tcsComment s
  , "tags"            .= tcsTags s
  , "startTime"       .= formatClock (tcsStart s)
  , "endTime"         .= formatClock (tcsEnd s)
  , "startDate"       .= T.pack (formatTime defaultTimeLocale "%Y-%m-%d" (localDay (tcsStart s)))
  , "endDate"         .= T.pack (formatTime defaultTimeLocale "%Y-%m-%d" (localDay (tcsEnd s)))
  , "isOpen"          .= tcsIsOpen s
  , "crossesMidnight" .= tcsCrossesMidnight s
  , "durationSeconds" .= tcsDurationSecs s
  , "durationHours"   .= (tcsDurationSecs s / 3600.0)
  , "startLine"       .= tcsStartLine s
  , "endLine"         .= tcsEndLine s
  ]

parseLocalTimeText :: T.Text -> Maybe LocalTime
parseLocalTimeText raw =
  let s = T.unpack (T.strip raw)
      fmts =
        [ "%Y-%m-%d %H:%M:%S"
        , "%Y/%m/%d %H:%M:%S"
        , "%Y.%m.%d %H:%M:%S"
        , "%Y-%m-%d %H:%M"
        , "%Y/%m/%d %H:%M"
        , "%Y.%m.%d %H:%M"
        ]
  in foldr (\f acc -> parseTimeM True defaultTimeLocale f s <|> acc) Nothing fmts

splitComment :: T.Text -> (T.Text, T.Text)
splitComment txt =
  let (before, after) = T.breakOn ";" txt
  in case T.uncons after of
       Just (';', rest) -> (T.stripEnd before, T.strip rest)
       _                -> (T.stripEnd txt, "")

isHorizSpace :: Char -> Bool
isHorizSpace c = c == ' ' || c == '\t'

-- | Split "account  optional description/quantity" on 2+ consecutive horizontal whitespace
-- characters (spaces or tabs), matching hledger's 'singlespacednoncommenttext1p'
-- (where a single space or single tab is part of the account name, not a separator).
splitAccountDesc :: T.Text -> (T.Text, T.Text)
splitAccountDesc txt0 =
  let txt = T.strip txt0
      len = T.length txt
      go i
        | i >= len = (T.unwords (T.words txt), "")
        | isHorizSpace (T.index txt i) && i + 1 < len && isHorizSpace (T.index txt (i + 1)) =
            (T.unwords (T.words (T.take i txt)), T.strip (T.drop (i + 2) txt))
        | otherwise = go (i + 1)
  in go 0

parseTcLine :: Int -> T.Text -> Either (Maybe Diagnostic) RawTcEntry
parseTcLine lineNo raw =
  let trimmed = T.strip raw
  in if T.null trimmed || T.head trimmed `elem` (";#*" :: String)
       then Left Nothing
       else
         let (codeTok, rest0) = T.break isSpace trimmed
             rest1 = T.stripStart rest0
         in if codeTok `notElem` ["i", "o", "O", "b", "h"]
              then Left (Just (Diagnostic lineNo "error" "invalid-code"
                     ("Unrecognized timeclock entry code \"" <> codeTok <> "\"")))
              else
                let (dateTok, rest2) = T.break isSpace rest1
                    rest3 = T.stripStart rest2
                    (timeTok, rest4) = T.break isSpace rest3
                    tsText = dateTok <> " " <> timeTok
                in case parseLocalTimeText tsText of
                     Nothing -> Left (Just (Diagnostic lineNo "error" "invalid-timestamp"
                                  ("Could not parse timestamp \"" <> tsText <> "\"")))
                     Just lt ->
                       let (body, comment) = splitComment (T.stripStart rest4)
                           (acct, desc) = if codeTok == "i"
                                            then splitAccountDesc body
                                            else (T.strip body, "")
                           tags = commentTags comment
                       in if codeTok == "i" && T.null acct
                            then Left (Just (Diagnostic lineNo "error" "missing-account"
                                   "Clock-in entry is missing an account name"))
                            else Right RawTcEntry
                              { rteCode        = codeTok
                              , rteTimestamp   = lt
                              , rteAccount     = acct
                              , rteDescription = desc
                              , rteComment     = comment
                              , rteTags        = tags
                              , rteLine        = lineNo
                              , rteRaw         = raw
                              }

pairTimeclockEntries :: LocalTime -> [RawTcEntry] -> ([TcSession], [Diagnostic])
pairTimeclockEntries now entries =
  let (openStack, closedRev, diagsRev) = foldl step ([], [], []) entries
      openSessions =
        [ let dur = max 0 (realToFrac (diffLocalTime now (rteTimestamp e)) :: Double)
          in TcSession
               { tcsAccount         = rteAccount e
               , tcsDescription     = rteDescription e
               , tcsComment         = rteComment e
               , tcsTags            = rteTags e
               , tcsStart           = rteTimestamp e
               , tcsEnd             = now
               , tcsIsOpen          = True
               , tcsCrossesMidnight = localDay (rteTimestamp e) /= localDay now
               , tcsDurationSecs    = dur
               , tcsStartLine       = rteLine e
               , tcsEndLine         = Nothing
               }
        | e <- reverse openStack ]
  in (reverse closedRev ++ openSessions, reverse diagsRev)
  where
    step (stack, closed, diags) e
      | rteCode e == "i" =
          let overlapDiag =
                if any (\o -> rteAccount o == rteAccount e) stack
                  then [Diagnostic (rteLine e) "warning" "overlapping-session"
                         ("Overlapping clock-in for account \"" <> rteAccount e <> "\"")]
                  else []
          in (e : stack, closed, overlapDiag ++ diags)
      | rteCode e `elem` ["o", "O"] =
          let acct = rteAccount e
              matched =
                if T.null acct
                  then case stack of
                         (top : rest) -> Just (top, rest)
                         []           -> Nothing
                  else extractFirst (\x -> rteAccount x == acct) stack
          in case matched of
               Nothing ->
                 let d = Diagnostic (rteLine e) "error" "orphan-clockout"
                           (if T.null acct
                              then "Clock-out has no matching open clock-in"
                              else "Clock-out for \"" <> acct <> "\" has no matching open clock-in")
                 in (stack, closed, d : diags)
               Just (inE, restStack) ->
                 let diffSecs = realToFrac (diffLocalTime (rteTimestamp e) (rteTimestamp inE)) :: Double
                 in if diffSecs < 0
                      then
                        let d = Diagnostic (rteLine e) "error" "clockout-before-clockin"
                                  ("Clock-out at " <> formatClock (rteTimestamp e)
                                   <> " is earlier than clock-in at " <> formatClock (rteTimestamp inE))
                        in (stack, closed, d : diags)
                      else
                        let mergedComment =
                              if T.null (rteComment e) then rteComment inE
                              else if T.null (rteComment inE) then rteComment e
                              else rteComment inE <> " " <> rteComment e
                            sess = TcSession
                              { tcsAccount         = rteAccount inE
                              , tcsDescription     = rteDescription inE
                              , tcsComment         = mergedComment
                              , tcsTags            = rteTags inE ++ rteTags e
                              , tcsStart           = rteTimestamp inE
                              , tcsEnd             = rteTimestamp e
                              , tcsIsOpen          = False
                              , tcsCrossesMidnight = localDay (rteTimestamp inE) /= localDay (rteTimestamp e)
                              , tcsDurationSecs    = diffSecs
                              , tcsStartLine       = rteLine inE
                              , tcsEndLine         = Just (rteLine e)
                              }
                        in (restStack, sess : closed, diags)
      | otherwise = (stack, closed, diags)

    extractFirst _ [] = Nothing
    extractFirst p (x:xs)
      | p x       = Just (x, xs)
      | otherwise = fmap (\(y, ys) -> (y, x : ys)) (extractFirst p xs)

inspectTimeclockImpl :: String -> String -> IO [Pair]
inspectTimeclockImpl textStr optsStr = do
  (defaultNow, tz) <- currentLocal
  let eNow = if null optsStr
               then Right defaultNow
               else case eitherDecodeStrict (TE.encodeUtf8 (T.pack optsStr)) :: Either String InspectTimeclockOpts of
                      Left err -> Left ("bad options: " ++ err)
                      Right o  -> case itoNow o of
                        Nothing -> Right defaultNow
                        Just s  -> maybe (Left ("invalid now timestamp: " ++ T.unpack s)) Right (parseLocalTimeText s)
  case eNow of
    Left err -> pure (jsonError (T.pack err))
    Right now ->
      let ls = zip [1 :: Int ..] (splitLinesClean (T.pack textStr))
          parsed = map (uncurry parseTcLine) ls
          entries = [ e | Right e <- parsed ]
          syntaxDiags = [ d | Left (Just d) <- parsed ]
          (sessions, pairDiags) = pairTimeclockEntries now entries
          allDiags = syntaxDiags ++ pairDiags
      in pure
           [ "ok" .= True
           , "data" .= object
               [ "asOf"             .= formatClock now
               , "utcOffsetMinutes" .= timeZoneMinutes tz
               , "entries"          .= map rawTcEntryJson entries
               , "sessions"         .= map tcSessionJson sessions
               , "diagnostics"      .= map diagJson allDiags
               ]
           ]

-- ---------------------------------------------------------------------------
-- Timedot source-level inspection

data TdEntry = TdEntry
  { tdeDate         :: !Day
  , tdeAccount      :: !T.Text
  , tdeRawNotation  :: !T.Text
  , tdeHours        :: !Double
  , tdeLetterGroups :: ![(T.Text, Double)]
  , tdeTags         :: ![(T.Text, T.Text)]
  , tdeComment      :: !T.Text
  , tdeLine         :: !Int
  }

tdEntryJson :: TdEntry -> Value
tdEntryJson e = object
  [ "date"         .= tdeDate e
  , "account"      .= tdeAccount e
  , "rawNotation"  .= tdeRawNotation e
  , "hours"        .= tdeHours e
  , "letterGroups" .= [ object ["letter" .= l, "hours" .= h] | (l, h) <- tdeLetterGroups e ]
  , "tags"         .= tdeTags e
  , "comment"      .= tdeComment e
  , "sourceLine"   .= tdeLine e
  ]

data TdDay = TdDay
  { tddDate        :: !Day
  , tddDescription :: !T.Text
  , tddComment     :: !T.Text
  , tddTags        :: ![(T.Text, T.Text)]
  , tddStartLine   :: !Int
  , tddEndLine     :: !Int
  , tddEntries     :: ![TdEntry]
  }

tdDayJson :: TdDay -> Value
tdDayJson d = object
  [ "date"        .= tddDate d
  , "description" .= tddDescription d
  , "comment"     .= tddComment d
  , "tags"        .= tddTags d
  , "sourceLine"  .= tddStartLine d
  , "endLine"     .= tddEndLine d
  , "totalHours"  .= sum (map tdeHours (tddEntries d))
  , "entries"     .= map tdEntryJson (tddEntries d)
  ]

stripOrgPrefix :: T.Text -> T.Text
stripOrgPrefix t =
  let (stars, rest) = T.span (== '*') t
  in if not (T.null stars) && maybe False (isSpace . fst) (T.uncons rest)
       then T.stripStart rest
       else t

parseTimedotDate :: T.Text -> Maybe Day
parseTimedotDate tok =
  let s = T.unpack tok
      fmts = ["%Y-%m-%d", "%Y/%m/%d", "%Y.%m.%d", "%Y-%-m-%-d", "%Y/%-m/%-d", "%Y.%-m.%-d"]
  in foldr (\f acc -> parseTimeM True defaultTimeLocale f s <|> acc) Nothing fmts

looksLikeDateToken :: T.Text -> Bool
looksLikeDateToken tok =
  let parts = T.split (\c -> c == '-' || c == '/' || c == '.') tok
  in length parts == 3 && all (\p -> not (T.null p) && T.all isDigit p) parts

parseNumericDuration :: T.Text -> Either T.Text Double
parseNumericDuration q =
  let (numPart0, unitPart0) = T.span (\c -> isDigit c || c == '.') q
      -- Support leading-dot numbers like ".5" or ".5h" (matching TimedotReader.numericquantityp)
      numPart = case T.uncons numPart0 of
        Just ('.', rest) | not (T.null rest) && T.all (\c -> isDigit c || c == '.') rest -> "0" <> numPart0
        _ -> numPart0
      unitPart = T.strip unitPart0
  in case reads (T.unpack numPart) :: [(Double, String)] of
       [(val, "")] -> case unitPart of
         ""   -> Right val
         "h"  -> Right val
         "m"  -> Right (val / 60.0)
         "s"  -> Right (val / 3600.0)
         "d"  -> Right (val * 24.0)
         "w"  -> Right (val * 168.0)
         "mo" -> Right (val * 720.0)
         "y"  -> Right (val * 8760.0)
         u    -> Left ("Unknown timedot duration unit \"" <> u <> "\"")
       _ -> Left ("Could not parse timedot quantity \"" <> q <> "\"")

-- | Detect when a single-spaced entry ends with a token that looks unambiguously like a
-- timedot quantity (dots like "." / "...." or numeric duration like "1.5" / "2h" / "30m").
-- Plain alphabetic words are excluded so multi-word account names don't emit false warnings.
detectSingleSpaceQtyTail :: T.Text -> Maybe T.Text
detectSingleSpaceQtyTail acct =
  case T.words acct of
    ws | length ws >= 2 ->
      let lastTok = last ws
          isDots = not (T.null lastTok) && T.all (== '.') lastTok
          isNumDur = case parseNumericDuration lastTok of
            Right _ -> T.any isDigit lastTok
            Left _  -> False
      in if isDots || isNumDur then Just lastTok else Nothing
    _ -> Nothing

parseTimedotQuantity :: T.Text -> Either T.Text (Double, [(T.Text, Double)])
parseTimedotQuantity raw =
  let q = T.strip raw
  in if T.null q
       then Right (0.0, [])
       else if T.all (\c -> c == '.' || isSpace c) q && T.any (== '.') q
         then
           let dots = T.length (T.filter (== '.') q)
           in Right (fromIntegral dots * 0.25, [])
       else if T.all (\c -> isAlpha c || isSpace c) q && T.any isAlpha q
         then
           let letters = T.unpack (T.filter isAlpha q)
               groups = [ (T.singleton c, fromIntegral (length g) * 0.25) | g@(c:_) <- group (sort letters) ]
               tot = sum (map snd groups)
           in Right (tot, groups)
       else
         -- Try numeric quantity with optional unit (s, m, h, d, w, mo, y)
         fmap (\v -> (v, [])) (parseNumericDuration q)

inspectTimedotImpl :: String -> IO [Pair]
inspectTimedotImpl textStr =
  let ls = zip [1 :: Int ..] (splitLinesClean (T.pack textStr))
      (daysRev, curDayM, diagsRev) = foldl step ([], Nothing, []) ls
      finalDays = reverse $ maybe daysRev (\d -> d { tddEntries = reverse (tddEntries d) } : daysRev) curDayM
      allEntries = concatMap tddEntries finalDays
      allDiags = reverse diagsRev
  in pure
       [ "ok" .= True
       , "data" .= object
           [ "days"        .= map tdDayJson finalDays
           , "entries"     .= map tdEntryJson allEntries
           , "diagnostics" .= map diagJson allDiags
           ]
       ]
  where
    step (daysAcc, curDay, diags) (lineNo, raw) =
      let trimmed = T.strip raw
      in if T.null trimmed || T.head trimmed `elem` (";#" :: String)
           then (daysAcc, curDay, diags)
           else
             let body0 = stripOrgPrefix trimmed
                 (firstTok, restAfterTok) = T.break isSpace body0
             in case parseTimedotDate firstTok of
                  Just day ->
                    let (descPart, comment) = splitComment (T.stripStart restAfterTok)
                        tags = commentTags comment
                        flushed = maybe daysAcc (\d -> d { tddEntries = reverse (tddEntries d) } : daysAcc) curDay
                        newDay = TdDay
                          { tddDate        = day
                          , tddDescription = T.strip descPart
                          , tddComment     = comment
                          , tddTags        = tags
                          , tddStartLine   = lineNo
                          , tddEndLine     = lineNo
                          , tddEntries     = []
                          }
                    in (flushed, Just newDay, diags)
                  Nothing
                    | looksLikeDateToken firstTok ->
                        let d = Diagnostic lineNo "error" "invalid-date"
                                  ("Malformed date \"" <> firstTok <> "\"")
                        in (daysAcc, curDay, d : diags)
                    | T.head trimmed == '*' && isNothing curDay ->
                        -- Org heading in preamble is ignored by hledger's timedot reader
                        (daysAcc, curDay, diags)
                    | otherwise ->
                        case curDay of
                          Nothing ->
                            let d = Diagnostic lineNo "error" "entry-before-date"
                                      "Timedot entry appears before any date heading"
                            in (daysAcc, Nothing, d : diags)
                          Just dayRec ->
                            let (entryBody, comment) = splitComment body0
                                (acct, qtyRaw) = splitAccountDesc entryBody
                            in if T.null acct
                                 then
                                   let d = Diagnostic lineNo "error" "missing-account"
                                             "Timedot entry is missing an account name"
                                   in (daysAcc, Just dayRec, d : diags)
                                 else
                                   case parseTimedotQuantity qtyRaw of
                                     Left err ->
                                       let d = Diagnostic lineNo "error" "invalid-quantity" err
                                       in (daysAcc, Just dayRec { tddEndLine = lineNo }, d : diags)
                                     Right (hrs, lgroups) ->
                                       let baseTags = commentTags comment
                                           letterTags = [ ("t", l) | (l, _) <- lgroups ]
                                           sepWarn =
                                             if T.null qtyRaw
                                               then case detectSingleSpaceQtyTail acct of
                                                 Just tok ->
                                                   [ Diagnostic lineNo "warning" "single-space-separator"
                                                       ("Single space before \"" <> tok <> "\"; hledger requires 2+ spaces between account name and timedot quantity, so this parses as 0 hours on account \"" <> acct <> "\".")
                                                   ]
                                                 Nothing -> []
                                               else []
                                           ent = TdEntry
                                             { tdeDate         = tddDate dayRec
                                             , tdeAccount      = acct
                                             , tdeRawNotation  = T.strip qtyRaw
                                             , tdeHours        = hrs
                                             , tdeLetterGroups = lgroups
                                             , tdeTags         = baseTags ++ letterTags
                                             , tdeComment      = comment
                                             , tdeLine         = lineNo
                                             }
                                           dayRec' = dayRec
                                             { tddEndLine = lineNo
                                             , tddEntries = ent : tddEntries dayRec
                                             }
                                       in (daysAcc, Just dayRec', sepWarn ++ diags)
