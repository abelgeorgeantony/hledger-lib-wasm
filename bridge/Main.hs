{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Main where

import GHC.Wasm.Prim
import qualified Data.Text as T
import qualified Data.Map.Strict as Map
import Data.IORef
import System.IO.Unsafe (unsafePerformIO)
import Control.Monad.Except (runExceptT)
import Control.Exception (SomeException, try, evaluate)
import Data.Aeson (FromJSON(..), encode, object, (.=), (.:?), (.!=), toJSON, Value, eitherDecodeStrict, withObject)
import qualified Data.ByteString.Lazy.Char8 as BLC
import Data.Aeson.Types (Pair)
import Data.Time.Clock (getCurrentTime)
import Data.Time.Calendar (toGregorian, fromGregorian, Day)
import Data.Time.LocalTime (LocalTime(..), TimeZone(..), getCurrentTimeZone, utcToLocalTime)
import Data.Time.Format (formatTime, defaultTimeLocale)
import Data.List (nub, minimumBy, sortBy)
import Data.Ord (comparing)
import Data.Maybe (isNothing)
import qualified Data.IntSet as IntSet
import Data.Char (isDigit)

import Hledger.Read (parseAndFinaliseJournal, forecast_, _ioDay, definputopts, InputOpts, balancingopts_)
import Hledger.Data.Balancing (BalancingOpts(..), defbalancingopts)
import Hledger.Read.JournalReader (journalp)
import Hledger.Read.TimeclockReader (timeclockfilep)
import Hledger.Read.TimedotReader (timedotfilep)
import Hledger.Read.RulesReader (readRules, readJournalFromCsv)
import Hledger.Data.Types 
  ( Journal, jpricedirectives, AccountType(..)
  , MixedAmount, DateSpan(..), EFDay(..), Interval(..), Period(..)
  , jperiodictxns, ptinterval, jtxns, jfiles
  , Transaction(..), Posting(..)
  , NormalSign(..), Rounding(..), HasAmounts(..)
  )
import Hledger.Data.Amount (showMixedAmount, maNegate)
import Hledger.Data.Posting (generatedTransactionTagName)
import Hledger.Data.Journal
  ( journalAccountNames
  , journalPayeesDeclaredOrUsed
  , journalPayeesUsed
  , journalCommoditiesUsed
  , journalTagsDeclaredOrUsed
  , journalTagsUsed
  , journalDateSpan
  , journalAccountType
  , journalAccountNamesUsed
  , journalCommodityStylesWith
  , filterJournalTransactions
  , filterJournalPostings
  )
import Hledger.Data.Transaction (showTransaction)
import Hledger.Reports.BalanceReport (balanceReport)
import Hledger.Reports.PostingsReport (postingsReport)
import Hledger.Reports.EntriesReport (entriesReport)
import Hledger.Reports.BudgetReport (BudgetReport)
import qualified Hledger.Reports.BudgetReport as Lib
import Hledger.Reports.ReportOptions
  (defreportopts, ReportSpec(..), ReportOpts(..), reportOptsToSpec, BalanceAccumulation(..))
import Hledger.Data.JournalChecks
  ( journalCheckBalanceAssertions
  , journalCheckOrdereddates
  , journalCheckAccounts
  , journalCheckCommodities
  , journalCheckPayees
  , journalCheckTags
  , journalCheckPairedConversionPostings
  , journalCheckRecentAssertions
  , journalCheckUniqueleafnames
  )

import Hledger.Query (Query(..), queryDateSpan', matchesPriceDirective)
import Hledger.Reports.MultiBalanceReport (compoundBalanceReport)
import Hledger.Reports.ReportTypes (CBCSubreportSpec(..), DisplayName, CompoundPeriodicReport)

import qualified Data.ByteString.Lazy as BL
import qualified Data.Text.Encoding as TE

import Text.Megaparsec.Pos (SourcePos(..), unPos)

{-# NOINLINE journalTable #-}
journalTable :: IORef (Map.Map Int Journal, Int)
journalTable = unsafePerformIO (newIORef (Map.empty, 0))

-- | The input format each handle in 'journalTable' was parsed from. A handle with no entry
-- is a journal (that is what every handle was before the time formats existed).
{-# NOINLINE handleFormats #-}
handleFormats :: IORef (Map.Map Int InputFormat)
handleFormats = unsafePerformIO (newIORef Map.empty)

-- | The text formats this bridge can read, each with hledger's own reader.
-- The caller always names the format; it is never guessed from the text.
data InputFormat = FormatJournal | FormatTimeclock | FormatTimedot
  deriving (Eq, Show)

inputFormatFromName :: String -> Maybe InputFormat
inputFormatFromName "journal"   = Just FormatJournal
inputFormatFromName "timeclock" = Just FormatTimeclock
inputFormatFromName "timedot"   = Just FormatTimedot
inputFormatFromName _           = Nothing

inputFormatName :: InputFormat -> T.Text
inputFormatName FormatJournal   = "journal"
inputFormatName FormatTimeclock = "timeclock"
inputFormatName FormatTimedot   = "timedot"

newtype ParseOptions = ParseOptions { poForecast :: Bool }

instance FromJSON ParseOptions where
  parseJSON = withObject "options" $ \o -> ParseOptions <$> o .:? "forecast" .!= False

parseOptionsFrom :: String -> Either String ParseOptions
parseOptionsFrom ""  = Right (ParseOptions False)
parseOptionsFrom str = eitherDecodeStrict (TE.encodeUtf8 (T.pack str))


efDayToDay :: EFDay -> Day
efDayToDay (Exact d) = d
efDayToDay (Flex d)  = d

widenToYears :: DateSpan -> DateSpan
widenToYears (DateSpan (Just s) (Just e)) =
  let (sy, _, _) = toGregorian (efDayToDay s)
      (ey, _, _) = toGregorian (efDayToDay e)
  in DateSpan (Just (Exact (fromGregorian sy 1 1))) (Just (Exact (fromGregorian (ey + 1) 1 1)))
widenToYears _ = DateSpan Nothing Nothing  -- no real transactions at all; nothing to bracket

intervalRank :: Interval -> Int
intervalRank NoInterval              = maxBound
intervalRank (Days n)                = n
intervalRank (Weeks n)               = n * 7
intervalRank (Months n)              = n * 30
intervalRank (Quarters n)            = n * 91
intervalRank (Years n)               = n * 365
intervalRank (NthWeekdayOfMonth _ _) = 30
intervalRank (MonthDay _)            = 30
intervalRank (MonthAndDay _ _)       = 365
intervalRank (DaysOfWeek _)          = 7

inferBudgetInterval :: Journal -> Interval
inferBudgetInterval journal =
  case nub [ ptinterval pt | pt <- jperiodictxns journal, ptinterval pt /= NoInterval ] of
    []  -> NoInterval
    is  -> minimumBy (comparing intervalRank) is


foreign export javascript "parseFile" hs_parseFile :: JSString -> JSString -> JSString -> IO JSString
foreign export javascript "parseJournal" hs_parseJournal :: JSString -> JSString -> IO JSString
foreign export javascript "parseCsv" hs_parseCsv :: JSString -> JSString -> IO JSString
foreign export javascript "runReport" hs_runReport :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "balanceTransaction" hs_balanceTransaction :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "updateTransaction" hs_updateTransaction :: Int -> Int -> JSString -> JSString -> IO JSString
foreign export javascript "deleteTransaction" hs_deleteTransaction :: Int -> Int -> JSString -> IO JSString
foreign export javascript "deleteTransactions" hs_deleteTransactions :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "engineInfo" hs_engineInfo :: IO JSString
foreign export javascript "freeJournal" hs_freeJournal :: Int -> IO ()

foreign export javascript "getJournalJSON" hs_getJournalJSON :: Int -> IO JSString


-- | The three statement reports, configured exactly like the hledger CLI's
-- compound balance commands (hledger 1.52.1: Hledger/Cli/Commands/Balancesheet.hs,
-- Incomestatement.hs, Cashflow.hs, and Hledger/Cli/CompoundBalanceCommand.hs).
--
-- 'compoundBalanceReport' alone is NOT equivalent to those commands. The CLI layer adds:
--
--   * a per-report accumulation mode (the library default, PerPeriod, shows the CHANGE
--     over the report span; a balance sheet needs Historical = ending balances);
--   * a sign convention per subreport: 'normalbalance_' only affects SORTING in the
--     library, the actual sign flip is 'cbcsubreporttransform' (negate liabilities and
--     revenues so they read as positive amounts);
--   * 'cbcsubreportincreasestotal', which the library then uses to combine the
--     (already transformed) subreport totals into the overall Net line;
--   * commodity display styles applied to the finished report (HardRounding).
--
-- Callers cannot override any of this: the frontend only supplies a query string
-- (e.g. "date:2026-11-01..2026-11-17"), which never touches accumulation or signs.
mkSubreport :: T.Text -> [AccountType] -> NormalSign -> Bool -> CBCSubreportSpec DisplayName
mkSubreport title types sign increasesTotal = CBCSubreportSpec
  { cbcsubreporttitle          = title
  , cbcsubreportquery          = Type types
  , cbcsubreportoptions        = \ropts -> ropts { normalbalance_ = Just sign }
  , cbcsubreporttransform      = case sign of
                                   NormallyNegative -> fmap maNegate
                                   NormallyPositive -> id
  , cbcsubreportincreasestotal = increasesTotal
  }

-- | Set the accumulation mode the way the CLI does (after the spec is built).
withAccumulation :: BalanceAccumulation -> ReportSpec -> ReportSpec
withAccumulation acc rspec = rspec { _rsReportOpts = (_rsReportOpts rspec) { balanceaccum_ = acc } }

-- | Apply the journal's commodity display styles to a finished report, like the CLI does.
styleReport :: HasAmounts a => Journal -> a -> a
styleReport j = styleAmounts (journalCommodityStylesWith HardRounding j)

-- | Balance Sheet: HISTORICAL ending balances. Assets (+), Liabilities (shown positive, subtracted in Net).
balanceSheetReport :: ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount
balanceSheetReport rspec j = styleReport j $
  compoundBalanceReport (withAccumulation Historical rspec) j
    [ mkSubreport "Assets"      [Asset]     NormallyPositive True
    , mkSubreport "Liabilities" [Liability] NormallyNegative False
    ]

-- | Income Statement: PER-PERIOD changes. Revenues (shown positive), Expenses (+), Net = Revenues - Expenses.
incomeStatementReport :: ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount
incomeStatementReport rspec j = styleReport j $
  compoundBalanceReport (withAccumulation PerPeriod rspec) j
    [ mkSubreport "Revenues" [Revenue] NormallyNegative True
    , mkSubreport "Expenses" [Expense] NormallyPositive False
    ]

-- | Cashflow Statement: PER-PERIOD changes of Cash-type accounts.
cashflowReport :: ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount
cashflowReport rspec j = styleReport j $
  compoundBalanceReport (withAccumulation PerPeriod rspec) j
    [ mkSubreport "Cash flows" [Cash] NormallyPositive True ]


-- | Diagnostic: the account type hledger resolved for every account that has postings
-- (null = unclassified: such accounts appear in none of the statements).
accountTypeDiagnostics :: Journal -> Value
accountTypeDiagnostics j = toJSON
  [ object [ "account" .= a, "type" .= fmap accountTypeName (journalAccountType j a) ]
  | a <- journalAccountNamesUsed j ]

accountTypeName :: AccountType -> T.Text
accountTypeName t = case t of
  Asset       -> "Asset"
  Liability   -> "Liability"
  Equity      -> "Equity"
  Revenue     -> "Revenue"
  Expense     -> "Expense"
  Cash        -> "Cash"
  Conversion  -> "Conversion"
  Gain        -> "Gain"
  _           -> T.pack (show t)


defaultChecks :: [(T.Text, Journal -> Either String ())]
defaultChecks =
  [ ("balanceassertions", journalCheckBalanceAssertions)
  ]

strictChecks :: [(T.Text, Journal -> Either String ())]
strictChecks = defaultChecks ++
  [ ("ordereddates", journalCheckOrdereddates)
  , ("commodities", journalCheckCommodities)
  , ("accounts", journalCheckAccounts)
  , ("payees", journalCheckPayees)
  , ("tags", journalCheckTags)
  , ("recentassertions", journalCheckRecentAssertions)
  , ("pairedconversion", journalCheckPairedConversionPostings)
  , ("uniqueleafnames", journalCheckUniqueleafnames)
  ]

runChecks :: [(T.Text, Journal -> Either String ())] -> Journal -> Value
runChecks checks journal = toJSON
  [ case fn journal of
      Left err -> object ["name" .= name, "valid" .= False, "error" .= err]
      Right () -> object ["name" .= name, "valid" .= True]
  | (name, fn) <- checks
  ]


-- | The engine's current local time and time zone.
-- 'timeclockfilep' closes unfinished sessions at exactly this clock (hledger's getCurrentLocalTime),
-- so the same clock is reported back to the caller as "asOf". In the WASM build the zone comes from
-- the TZ the page hands to WASI (js/storage.js); with no TZ it is UTC.
currentLocal :: IO (LocalTime, TimeZone)
currentLocal = do
  now <- getCurrentTime
  tz  <- getCurrentTimeZone
  pure (utcToLocalTime tz now, tz)

-- | "Today" for date queries (date:today, date:thismonth ...) and for forecasts: the local day.
currentLocalDay :: IO Day
currentLocalDay = localDay . fst <$> currentLocal

formatClock :: LocalTime -> T.Text
formatClock = T.pack . formatTime defaultTimeLocale "%Y-%m-%d %H:%M:%S"

-- | Parse text in the given format with hledger's reader for it and the normal finalisation
-- pipeline ('parseAndFinaliseJournal'), exactly as the journal path always did.
--
--   * Forecast transactions only exist for journals; the flag is ignored for the time formats.
--   * hledger's timeclock reader reports pairing problems with 'error' from pure code. Those are
--     caught here (after forcing the transactions, which is where they surface) and returned as
--     an ordinary failure, instead of escaping as an exception out of the WASM export.
-- | Shared InputOpts for both loading and mutating journals: ignore balance assertions
-- during load/edit so journals with broken assertions stay editable (assertions are
-- still checked explicitly by Reports -> Check / Strict check).
journalParseOpts :: Day -> Bool -> InputOpts
journalParseOpts today forecastEnabled = definputopts
  { balancingopts_ = (balancingopts_ definputopts) { ignore_assertions_ = True }
  , forecast_ = if forecastEnabled then Just (DateSpan Nothing Nothing) else Nothing
  , _ioDay = today
  }

parseInputText :: InputFormat -> Bool -> T.Text -> IO (Either String Journal)
parseInputText fmt forecastRequested text = do
  today <- currentLocalDay
  let forecastEnabled = forecastRequested && fmt == FormatJournal
      parseOpts = journalParseOpts today forecastEnabled
      parse = case fmt of
        FormatJournal   -> parseAndFinaliseJournal (journalp parseOpts)       parseOpts rootSourceName text
        FormatTimeclock -> parseAndFinaliseJournal (timeclockfilep parseOpts) parseOpts rootSourceName text
        FormatTimedot   -> parseAndFinaliseJournal (timedotfilep parseOpts)   parseOpts rootSourceName text
  outcome <- try $ do
    result <- runExceptT parse
    case result of
      Right j | fmt /= FormatJournal -> evaluate (forceTransactions j) >> pure result
      _                              -> pure result
  pure $ case outcome of
    Left (e :: SomeException) -> Left (show e)
    Right result              -> result
  where
    forceTransactions j = sum [ T.length (showTransaction t) | t <- jtxns j ]

registerJournal :: InputFormat -> Journal -> IO Int
registerJournal fmt j = do
  handle <- atomicModifyIORef' journalTable $ \(tbl, nextId) ->
    ((Map.insert nextId j tbl, nextId + 1), nextId)
  atomicModifyIORef' handleFormats $ \m -> (Map.insert handle fmt m, ())
  pure handle

loadText :: InputFormat -> Bool -> T.Text -> IO JSString
loadText fmt forecast text = do
  (clock, tz) <- currentLocal
  result <- parseInputText fmt forecast text
  case result of
    Left err -> jsonResponse ["ok" .= False, "error" .= err]
    Right j -> do
      handle <- registerJournal fmt j
      jsonResponse $
        [ "ok" .= True, "handle" .= handle, "format" .= inputFormatName fmt ]
        ++ (if fmt == FormatTimeclock
              then [ "asOf" .= formatClock clock, "utcOffsetMinutes" .= timeZoneMinutes tz ]
              else [])

-- | parseFile(format, text, options): format is "journal", "timeclock" or "timedot";
-- options is a JSON object ({"forecast": true}) or "".
hs_parseFile :: JSString -> JSString -> JSString -> IO JSString
hs_parseFile jsFormat jsText jsOptions =
  case inputFormatFromName (fromJSString jsFormat) of
    Nothing -> jsonResponse
      [ "ok" .= False
      , "error" .= ("unsupported input format \"" ++ fromJSString jsFormat ++ "\" (expected journal, timeclock or timedot)") ]
    Just fmt -> case parseOptionsFrom (fromJSString jsOptions) of
      Left err   -> jsonResponse ["ok" .= False, "error" .= ("bad options: " ++ err)]
      Right opts -> loadText fmt (poForecast opts) (T.pack (fromJSString jsText))

-- | The original entry point, kept for existing callers: it is parseFile "journal".
hs_parseJournal :: JSString -> JSString -> IO JSString
hs_parseJournal jstext jsForecast =
  loadText FormatJournal (not (null (fromJSString jsForecast))) (T.pack (fromJSString jstext))


hs_parseCsv :: JSString -> JSString -> IO JSString
hs_parseCsv jsCsvText jsRulesPath = do
  let csvText = T.pack (fromJSString jsCsvText)
  let rulesPath = fromJSString jsRulesPath
  result <- runExceptT $ do
    rules <- readRules rulesPath
    readJournalFromCsv rules "input.csv" csvText Nothing
  case result of
    Left err -> jsonResponse ["ok" .= False, "error" .= err]
    Right j -> do
      handle <- registerJournal FormatJournal j
      jsonResponse ["ok" .= True, "handle" .= handle]


-- | Split a query string on whitespace while preserving single- or double-quoted spans
-- (matching shell tokenization for hledger's querystring_).
splitQueryWords :: T.Text -> [T.Text]
splitQueryWords = filter (not . T.null) . go Nothing [] [] . T.unpack
  where
    flush cur acc = if null cur then acc else T.pack (reverse cur) : acc
    go _ cur acc [] = reverse (flush cur acc)
    go Nothing cur acc (c:cs)
      | c == '"' || c == '\'' = go (Just c) cur acc cs
      | c == '\\', (x:xs) <- cs = go Nothing (x:cur) acc xs
      | c == ' ' || c == '\t' || c == '\n' || c == '\r' = go Nothing [] (flush cur acc) cs
      | otherwise = go Nothing (c:cur) acc cs
    go (Just q) cur acc (c:cs)
      | c == q = go Nothing cur acc cs
      | c == '\\', q == '"', (x:xs) <- cs = go (Just q) (x:cur) acc xs
      | otherwise = go (Just q) (c:cur) acc cs

jsonResponse :: [Pair] -> IO JSString
jsonResponse = pure . toJSString . T.unpack . TE.decodeUtf8 . BL.toStrict . encode . object
hs_runReport :: Int -> JSString -> JSString -> IO JSString
hs_runReport handle jsReportName jsQuery = do
  (tbl, _) <- readIORef journalTable
  case Map.lookup handle tbl of
    Nothing -> jsonResponse ["ok" .= False, "error" .= ("invalid handle" :: String)]
    Just journal -> do
      today <- currentLocalDay
      let queryWords = splitQueryWords (T.pack (fromJSString jsQuery))
      let ropts = defreportopts { querystring_ = queryWords }
      case reportOptsToSpec today ropts of
        Left err -> jsonResponse ["ok" .= False, "error" .= ("bad query: " ++ err)]
        Right rspec ->
          let q  = _rsQuery rspec
              fq = filterJournalTransactions q journal
              fp = filterJournalPostings q fq
          in case fromJSString jsReportName of
            "accounts" -> jsonResponse
              ["ok" .= True, "data" .= if null queryWords then journalAccountNames journal else journalAccountNamesUsed fp]
            "balance" -> jsonResponse
              ["ok" .= True, "data" .= toJSON (styleReport journal (balanceReport rspec journal))]
            "check" -> jsonResponse
              ["ok" .= True, "data" .= runChecks defaultChecks journal]
            "checkstrict" -> jsonResponse
              ["ok" .= True, "data" .= runChecks strictChecks journal]
            "register" -> jsonResponse
              ["ok" .= True, "data" .= toJSON (styleReport journal (postingsReport rspec journal))]
            "print" -> jsonResponse
              ["ok" .= True, "data" .= toJSON (entriesReport rspec journal)]
            "printtext" -> jsonResponse
              ["ok" .= True, "data" .= T.intercalate "\n" (map showTransaction (entriesReport rspec journal))]
            "prices" -> jsonResponse
              ["ok" .= True, "data" .= toJSON (if null queryWords then jpricedirectives journal else filter (matchesPriceDirective q) (jpricedirectives journal))]
            "payees" -> jsonResponse
              ["ok" .= True, "data" .= if null queryWords then journalPayeesDeclaredOrUsed journal else journalPayeesUsed fq]
            "accounttypes" -> jsonResponse
              ["ok" .= True, "data" .= accountTypeDiagnostics journal]
            "commodities" -> jsonResponse
              ["ok" .= True, "data" .= if null queryWords then journalCommoditiesUsed journal else journalCommoditiesUsed fp]
            "tags" -> jsonResponse
              ["ok" .= True, "data" .= if null queryWords then journalTagsDeclaredOrUsed journal else journalTagsUsed fq]
            "balancesheet" -> jsonResponse
              ["ok" .= True, "data" .= toJSON (balanceSheetReport rspec journal)]
            "incomestatement" -> jsonResponse
              ["ok" .= True, "data" .= toJSON (incomeStatementReport rspec journal)]
            "cashflow" -> jsonResponse
              ["ok" .= True, "data" .= toJSON (cashflowReport rspec journal)]
            "budget" -> do
              let qspan0 = queryDateSpan' (_rsQuery rspec)
                  (thisYear, _, _) = toGregorian today
                  (budgetPeriod, reportspan) = case (qspan0, journalDateSpan False journal) of
                    (DateSpan Nothing Nothing, DateSpan Nothing Nothing) ->
                      ( YearPeriod thisYear
                      , DateSpan (Just (Exact (fromGregorian thisYear 1 1))) (Just (Exact (fromGregorian (thisYear + 1) 1 1)))
                      )
                    (DateSpan Nothing Nothing, sp) ->
                      (period_ (_rsReportOpts rspec), widenToYears sp)
                    (qs, _) ->
                      (period_ (_rsReportOpts rspec), qs)
                  ropts' = (_rsReportOpts rspec) { interval_ = inferBudgetInterval journal, period_ = budgetPeriod }
              case reportOptsToSpec today ropts' of
                Left err -> jsonResponse ["ok" .= False, "error" .= ("bad query: " ++ err)]
                Right budgetRspec ->
                  jsonResponse
                    ["ok" .= True, "data" .= toJSON (Lib.budgetReport budgetRspec defbalancingopts reportspan journal)]
            other -> jsonResponse
              ["ok" .= False, "error" .= ("unknown report: " ++ other)]


-- HELPER FUNCTIONS
-- The name the root journal text is parsed under (see hs_parseJournal). Transactions
-- parsed from the root text carry this as the 'sourceName' of their 'tsourcepos';
-- transactions pulled in by an `include` directive carry the included file's path.
rootSourceName :: FilePath
rootSourceName = "input"

-- The verbatim text of the ROOT file — the ground truth we splice against.
journalRawText :: Journal -> T.Text
journalRawText j = case lookup rootSourceName (jfiles j) of
  Just txt -> txt
  Nothing  -> case jfiles j of
    ((_, txt):_) -> txt
    []           -> ""

-- | Why this transaction can NOT be safely spliced into the root text (Nothing = it can).
--
-- Line numbers in 'tsourcepos' are relative to the transaction's OWN source file, but
-- every mutation below splices the ROOT file's text. For a transaction that came from an
-- included file that would silently delete or rewrite unrelated lines of the root file,
-- so such transactions are refused. Forecast transactions (generated from periodic rules)
-- have no text in any file at all.
-- | Normalize WASI preopen root paths ("/inc.journal" -> "inc.journal") while leaving "input" as-is.
cleanSourceName :: FilePath -> FilePath
cleanSourceName ('/':rest@(_:_)) = rest
cleanSourceName s                = s

mutationBlocker :: Transaction -> Maybe T.Text
mutationBlocker t
  | src /= rootSourceName =
      Just ("it comes from the included file \"" <> T.pack src <> "\" - edit that file instead")
  | any ((== generatedTransactionTagName) . fst) (ttags t) =
      Just "it is a forecast transaction generated from a periodic rule, not stored in the file"
  | otherwise = Nothing
  where src = cleanSourceName (sourceName (fst (tsourcepos t)))

-- 0-based [startLine, endLine) span a transaction occupies in its source text.
-- When the last posting ends at EOF without a trailing newline, endPos stays on that line
-- (sourceColumn endPos > 1) instead of advancing to column 1 of the next line.
txnLineSpan :: Transaction -> (Int, Int)
txnLineSpan t =
  let (startPos, endPos) = tsourcepos t
      startL = unPos (sourceLine startPos) - 1
      endL   = if unPos (sourceColumn endPos) > 1
               then unPos (sourceLine endPos)
               else unPos (sourceLine endPos) - 1
  in (startL, endL)

ensureTrailingNewline :: T.Text -> T.Text
ensureTrailingNewline txt
  | T.null txt         = ""
  | T.last txt == '\n' = txt
  | otherwise          = txt <> "\n"

-- Replace exactly the lines [startLine, endLine) with the new transaction text.
spliceTransaction :: T.Text -> Int -> Int -> T.Text -> T.Text
spliceTransaction rawText startLine endLine newTxnText =
  let allLines = T.lines rawText
      before   = take startLine allLines
      after    = drop endLine allLines
      newLines = T.lines (T.stripEnd newTxnText)
  in ensureTrailingNewline (T.intercalate "\n" (before ++ newLines ++ after))

-- Remove exactly the lines [startLine, endLine), swallowing one trailing
-- blank line so repeated add/delete doesn't leave gaps behind.
deleteTxnSpliced :: T.Text -> Int -> Int -> T.Text
deleteTxnSpliced rawText startLine endLine =
  let allLines = T.lines rawText
      endLine' = if endLine < length allLines && T.null (T.strip (allLines !! endLine))
                 then endLine + 1
                 else endLine
      before = take startLine allLines
      after  = drop endLine' allLines
  in ensureTrailingNewline (T.intercalate "\n" (before ++ after))

-- Remove SEVERAL transactions in one pass. Every span refers to the ORIGINAL text, so
-- removing one can never shift another (no index/line drift). Same blank-line rule as
-- 'deleteTxnSpliced': one trailing blank line is swallowed with its transaction.
-- Left (error) if a span is out of range, overlaps another, or doesn't start where a
-- transaction header (a date in column 0) should - nothing is ever guessed.
deleteTxnsSpliced :: T.Text -> [(Int, Int)] -> Either String T.Text
deleteTxnsSpliced rawText spans =
  let allLines  = T.lines rawText
      n         = length allLines
      blankSet  = IntSet.fromList [ i | (i, l) <- zip [0 ..] allLines, T.null (T.strip l) ]
      isHeader i = case drop i allLines of
                     (l:_) -> maybe False (isDigit . fst) (T.uncons l)
                     []    -> False
      ordered   = sortBy (comparing fst) spans
      overlaps  = or (zipWith (\(_, e1) (s2, _) -> s2 < e1) ordered (drop 1 ordered))
      inRange (st, en) = st >= 0 && st < en && en <= n
      swallow (st, en) = (st, if IntSet.member en blankSet then en + 1 else en)
      dead      = IntSet.fromList (concat [ [st .. en' - 1] | sp <- ordered, let (st, en') = swallow sp ])
  in if not (all inRange ordered)          then Left "a transaction's source lines are out of range"
     else if overlaps                      then Left "selected transactions' source lines overlap"
     else if not (all (isHeader . fst) ordered) then Left "a transaction's source position doesn't match the file text"
     else Right (ensureTrailingNewline (T.intercalate "\n" [ l | (i, l) <- zip [0 ..] allLines, not (IntSet.member i dead) ]))

-- Append a new transaction to the end of the file, blank-line separated.
appendTransaction :: T.Text -> T.Text -> T.Text
appendTransaction rawText newTxnText
  | T.null (T.strip rawText) = ensureTrailingNewline (T.stripEnd newTxnText)
  | otherwise                = ensureTrailingNewline (T.stripEnd rawText <> "\n\n" <> T.stripEnd newTxnText)

isGeneratedTxn :: Transaction -> Bool
isGeneratedTxn t = any ((== generatedTransactionTagName) . fst) (ttags t)

realTxns :: Journal -> [Transaction]
realTxns = filter (not . isGeneratedTxn) . jtxns

-- | Extract a transaction's verbatim source lines from the root file when available,
-- falling back to 'showTransaction' for generated/included/non-journal transactions.
txnSourceText :: InputFormat -> [T.Text] -> Transaction -> T.Text
txnSourceText fmt rootLines t
  | fmt == FormatJournal
  , isNothing (mutationBlocker t)
  , let (st, en) = txnLineSpan t
  , st >= 0 && st < en && en <= length rootLines
  = T.intercalate "\n" (take (en - st) (drop st rootLines))
  | otherwise
  = showTransaction t

balanceTransactionImpl :: Int -> JSString -> JSString -> IO JSString
balanceTransactionImpl handle jsTxnText jsForecast = do
  (tbl, _) <- readIORef journalTable
  case Map.lookup handle tbl of
    Nothing -> jsonResponse ["ok" .= False, "error" .= ("invalid handle" :: String)]
    Just journal -> do
      let txnText = T.pack (fromJSString jsTxnText)
      if T.null (T.strip txnText)
        then jsonResponse ["ok" .= False, "error" .= ("No valid transaction found in the input text." :: String)]
        else do
          today <- currentLocalDay
          let newRawText      = appendTransaction (journalRawText journal) txnText
              forecastEnabled = not (null (fromJSString jsForecast))
              parseOpts       = journalParseOpts today forecastEnabled
          reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootSourceName newRawText
          case reparsed of
            Left err -> jsonResponse ["ok" .= False, "error" .= err]
            Right finalJ ->
              let beforeCount = length (realTxns journal)
                  afterReal   = realTxns finalJ
              in if length afterReal /= beforeCount + 1
                then jsonResponse ["ok" .= False, "error" .= ("Expected exactly one transaction." :: String)]
                else do
                  atomicModifyIORef' journalTable $ \(t, nextId) -> ((Map.insert handle finalJ t, nextId), ())
                  jsonResponse ["ok" .= True, "data" .= showTransaction (last afterReal), "rawText" .= newRawText]

updateTransactionImpl :: Int -> Int -> JSString -> JSString -> IO JSString
updateTransactionImpl handle idx jsTxnText jsForecast = do
  (tbl, _) <- readIORef journalTable
  case Map.lookup handle tbl of
    Nothing -> jsonResponse ["ok" .= False, "error" .= ("Invalid or expired session handle" :: String)]
    Just journal -> do
      let txns = jtxns journal
      if idx < 0 || idx >= length txns
        then jsonResponse ["ok" .= False, "error" .= ("Transaction index out of bounds" :: String)]
        else do
          let oldTxn     = txns !! idx
              rawTxnText = T.pack (fromJSString jsTxnText)
          case mutationBlocker oldTxn of
            Just why -> jsonResponse ["ok" .= False, "error" .= ("Can't edit this transaction: " <> why)]
            Nothing | T.null (T.strip rawTxnText) ->
              jsonResponse ["ok" .= False, "error" .= ("No valid transaction found in the input text." :: String)]
            Nothing -> do
              today <- currentLocalDay
              let (startLine, endLine) = txnLineSpan oldTxn
                  newRawText           = spliceTransaction (journalRawText journal) startLine endLine rawTxnText
                  forecastEnabled      = not (null (fromJSString jsForecast))
                  parseOpts            = journalParseOpts today forecastEnabled
              reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootSourceName newRawText
              case reparsed of
                Left err -> jsonResponse ["ok" .= False, "error" .= err]
                Right finalJ ->
                  if length (realTxns finalJ) /= length (realTxns journal)
                    then jsonResponse ["ok" .= False, "error" .= ("Expected exactly one transaction." :: String)]
                    else do
                      atomicModifyIORef' journalTable $ \(t, nextId) -> ((Map.insert handle finalJ t, nextId), ())
                      jsonResponse ["ok" .= True, "rawText" .= newRawText]

deleteTransactionImpl :: Int -> Int -> JSString -> IO JSString
deleteTransactionImpl handle idx jsForecast = do
  (tbl, _) <- readIORef journalTable
  case Map.lookup handle tbl of
    Nothing -> jsonResponse ["ok" .= False, "error" .= ("Invalid or expired session handle" :: String)]
    Just journal -> do
      let txns = jtxns journal
      if idx < 0 || idx >= length txns
        then jsonResponse ["ok" .= False, "error" .= ("Transaction index out of bounds" :: String)]
        else case mutationBlocker (txns !! idx) of
          Just why -> jsonResponse ["ok" .= False, "error" .= ("Can't delete this transaction: " <> why)]
          Nothing -> do
            let oldTxn               = txns !! idx
                (startLine, endLine) = txnLineSpan oldTxn
                newRawText           = deleteTxnSpliced (journalRawText journal) startLine endLine
            today <- currentLocalDay
            let forecastEnabled = not (null (fromJSString jsForecast))
                parseOpts       = journalParseOpts today forecastEnabled
            reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootSourceName newRawText
            case reparsed of
              Left err -> jsonResponse ["ok" .= False, "error" .= ("Couldn't delete transaction (nothing was saved): " ++ err)]
              Right finalJ -> do
                atomicModifyIORef' journalTable $ \(t, nextId) -> ((Map.insert handle finalJ t, nextId), ())
                jsonResponse ["ok" .= True, "rawText" .= newRawText]

-- | Delete several transactions ATOMICALLY. `jsIndices` is a JSON array of transaction
-- ids (the zero-based indices getJournalJSON hands out), all relative to the journal as
-- it is loaded NOW. Either every transaction is removed and the resulting text re-parses,
-- or nothing changes: the loaded journal handle is only replaced on full success.
deleteTransactionsImpl :: Int -> JSString -> JSString -> IO JSString
deleteTransactionsImpl handle jsIndices jsForecast = do
  (tbl, _) <- readIORef journalTable
  let failWith :: T.Text -> IO JSString
      failWith msg = jsonResponse ["ok" .= False, "error" .= msg]
  case Map.lookup handle tbl of
    Nothing -> failWith "Invalid or expired session handle"
    Just journal ->
      case eitherDecodeStrict (TE.encodeUtf8 (T.pack (fromJSString jsIndices))) :: Either String [Int] of
        Left e -> failWith ("Bad transaction list: " <> T.pack e)
        Right requested -> do
          let idxs   = nub requested
              txnMap = Map.fromList (zip [0 :: Int ..] (jtxns journal))
              found  = [ (i, Map.lookup i txnMap) | i <- idxs ]
          if null idxs then failWith "No transactions were selected."
          else if any (isNothing . snd) found then failWith "Transaction index out of bounds"
          else case [ (i, why) | (i, Just t) <- found, Just why <- [mutationBlocker t] ] of
            ((i, why) : _) -> failWith ("Can't delete transaction " <> T.pack (show (i + 1)) <> ": " <> why)
            [] -> do
              let spans = [ txnLineSpan t | (_, Just t) <- found ]
              case deleteTxnsSpliced (journalRawText journal) spans of
                Left e -> failWith (T.pack e)
                Right newRawText -> do
                  today <- currentLocalDay
                  let forecastEnabled = not (null (fromJSString jsForecast))
                      parseOpts       = journalParseOpts today forecastEnabled
                  reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootSourceName newRawText
                  case reparsed of
                    Left err -> failWith ("The journal would not re-parse after deleting (nothing was saved): " <> T.pack err)
                    Right finalJ -> do
                      atomicModifyIORef' journalTable $ \(t, nextId) -> ((Map.insert handle finalJ t, nextId), ())
                      jsonResponse ["ok" .= True, "rawText" .= newRawText, "deleted" .= length idxs]

-- | Transaction edits rewrite JOURNAL text. A handle parsed from a timeclock or timedot file is a
-- read-only reporting projection of that file: its source text is edited by the application, line
-- by line, never regenerated from these transactions. So every mutation refuses such a handle.
onlyForJournals :: Int -> IO JSString -> IO JSString
onlyForJournals handle act = do
  fmt <- formatOfHandle handle
  if fmt == FormatJournal
    then act
    else jsonResponse
      [ "ok" .= False
      , "error" .= ("This is a " <> inputFormatName fmt <> " file. Transaction edits only apply to journals; time files are edited as text." :: T.Text) ]

formatOfHandle :: Int -> IO InputFormat
formatOfHandle handle = Map.findWithDefault FormatJournal handle <$> readIORef handleFormats

hs_balanceTransaction :: Int -> JSString -> JSString -> IO JSString
hs_balanceTransaction handle txn forecast = onlyForJournals handle (balanceTransactionImpl handle txn forecast)

hs_updateTransaction :: Int -> Int -> JSString -> JSString -> IO JSString
hs_updateTransaction handle idx txn forecast = onlyForJournals handle (updateTransactionImpl handle idx txn forecast)

hs_deleteTransaction :: Int -> Int -> JSString -> IO JSString
hs_deleteTransaction handle idx forecast = onlyForJournals handle (deleteTransactionImpl handle idx forecast)

hs_deleteTransactions :: Int -> JSString -> JSString -> IO JSString
hs_deleteTransactions handle idxs forecast = onlyForJournals handle (deleteTransactionsImpl handle idxs forecast)

-- | What this build can do, so the frontend can refuse to show numbers an older build
-- would get wrong instead of guessing. Bump 'bridgeVersion' when a contract changes.
hs_engineInfo :: IO JSString
hs_engineInfo = do
  (clock, tz) <- currentLocal
  jsonResponse
    [ "ok" .= True
    , "bridgeVersion" .= (3 :: Int)
    , "hledgerLib" .= ("1.52.1" :: String)
    , "formats" .= ([ "journal", "timeclock", "timedot" ] :: [String])
    , "clock" .= object [ "asOf" .= formatClock clock, "utcOffsetMinutes" .= timeZoneMinutes tz ]
    , "features" .= ([ "statements-cli-semantics"   -- balancesheet/incomestatement/cashflow match the hledger CLI
                     , "account-types"              -- runReport "accounttypes"
                     , "batch-delete"               -- deleteTransactions
                     , "mutation-source-guard"      -- edit/delete refuse included-file & forecast transactions
                     , "transaction-source-info"    -- getJournalJSON: source / editable / blockedReason
                     , "parse-file"                 -- parseFile(format, text, options): the format is always named
                     , "timeclock-reader"           -- parseFile "timeclock" (hledger's timeclockfilep)
                     , "timedot-reader"             -- parseFile "timedot" (hledger's timedotfilep)
                     , "format-aware-handles"       -- time-file handles refuse journal transaction edits
                     , "engine-clock"               -- clock.utcOffsetMinutes / parse asOf: the clock open timeclock sessions close at
                     ] :: [String])
    ]

hs_freeJournal :: Int -> IO ()
hs_freeJournal handle = do
  atomicModifyIORef' journalTable $ \(tbl, nextId) -> ((Map.delete handle tbl, nextId), ())
  atomicModifyIORef' handleFormats $ \m -> (Map.delete handle m, ())


hs_getJournalJSON :: Int -> IO JSString
hs_getJournalJSON handle = do
  (tbl, _) <- readIORef journalTable
  fmt <- formatOfHandle handle
  case Map.lookup handle tbl of
    Nothing -> jsonResponse ["ok" .= False, "error" .= ("invalid handle" :: String)]
    Just journal -> do
      -- Zip the transactions with an index to give the UI a stable ID
      let rootLines = T.lines (journalRawText journal)
          uiTxns    = zipWith (formatTxn fmt rootLines) [0..] (jtxns journal)
      jsonResponse ["ok" .= True, "format" .= inputFormatName fmt, "data" .= uiTxns]
  where
    formatTxn fmt rootLines idx t = object
      [ "id" .= (idx :: Int)
      , "date" .= tdate t
      , "description" .= tdescription t
      , "postings" .= map formatPosting (tpostings t)
      , "rawText" .= txnSourceText fmt rootLines t
      , "source" .= cleanSourceName (sourceName (fst (tsourcepos t)))
      , "editable" .= (fmt == FormatJournal && isNothing (mutationBlocker t))
      , "blockedReason" .= (if fmt == FormatJournal
                              then mutationBlocker t
                              else Just ("it comes from a " <> inputFormatName fmt <> " file, which is edited as text"))
      ]
    formatPosting p = object
      [ "account" .= paccount p
      , "amount" .= showMixedAmount (pamount p)
      , "tags" .= ptags p
      ]


main :: IO ()
main = pure ()