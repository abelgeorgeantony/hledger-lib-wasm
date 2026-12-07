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
import Hledger.Data.Balancing (BalancingOpts(..), defbalancingopts, journalBalanceTransactions)
import Hledger.Read.JournalReader (journalp)
import Hledger.Read.TimeclockReader (timeclockfilep)
import Hledger.Read.TimedotReader (timedotfilep)
import Hledger.Read.RulesReader (readRules, readJournalFromCsv)
import Hledger.Data.Types 
  ( Journal, jpricedirectives, AccountType(..)
  , MixedAmount, DateSpan(..), EFDay(..), Interval(..)
  , jperiodictxns, ptinterval, jtxns, jfiles
  , Transaction(..), Posting(..)
  , NormalSign(..), Rounding(..), HasAmounts(..)
  )
import Hledger.Data.Amount (showMixedAmount, maNegate)
import Hledger.Data.Posting (generatedTransactionTagName)
import Hledger.Data.Journal
  ( journalAccountNames
  , journalPayeesDeclaredOrUsed
  , journalCommoditiesUsed
  , journalTagsDeclaredOrUsed
  , journalDateSpan
  , journalAccountType
  , journalAccountNamesUsed
  , journalCommodityStylesWith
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

import Hledger.Query (Query(..), queryDateSpan')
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
  [ ("ordereddates", journalCheckOrdereddates)
  , ("balanceassertions", journalCheckBalanceAssertions)
  ]

strictChecks :: [(T.Text, Journal -> Either String ())]
strictChecks = defaultChecks ++
  [ ("commodities", journalCheckCommodities)
  , ("accounts", journalCheckAccounts)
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
parseInputText :: InputFormat -> Bool -> T.Text -> IO (Either String Journal)
parseInputText fmt forecastRequested text = do
  today <- currentLocalDay
  let forecastEnabled = forecastRequested && fmt == FormatJournal
      parseOpts = definputopts
        { balancingopts_ = (balancingopts_ definputopts) { ignore_assertions_ = True }
        , forecast_ = if forecastEnabled then Just (DateSpan Nothing Nothing) else Nothing
        , _ioDay = today
        }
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
    readJournalFromCsv rules rulesPath csvText Nothing
  case result of
    Left err -> jsonResponse ["ok" .= False, "error" .= err]
    Right j -> do
      handle <- registerJournal FormatJournal j
      jsonResponse ["ok" .= True, "handle" .= handle]


jsonResponse :: [Pair] -> IO JSString
jsonResponse = pure . toJSString . T.unpack . TE.decodeUtf8 . BL.toStrict . encode . object
hs_runReport :: Int -> JSString -> JSString -> IO JSString
hs_runReport handle jsReportName jsQuery = do
  (tbl, _) <- readIORef journalTable
  case Map.lookup handle tbl of
    Nothing -> jsonResponse ["ok" .= False, "error" .= ("invalid handle" :: String)]
    Just journal -> do
      today <- currentLocalDay
      let queryWords = T.words (T.pack (fromJSString jsQuery))
      let ropts = defreportopts { querystring_ = queryWords }
      case reportOptsToSpec today ropts of
        Left err -> jsonResponse ["ok" .= False, "error" .= ("bad query: " ++ err)]
        Right rspec -> case fromJSString jsReportName of
          "accounts" -> jsonResponse
            ["ok" .= True, "data" .= journalAccountNames journal]
          "balance" -> jsonResponse
            ["ok" .= True, "data" .= toJSON (balanceReport rspec journal)]
          "check" -> jsonResponse
            ["ok" .= True, "data" .= runChecks defaultChecks journal]
          "checkstrict" -> jsonResponse
            ["ok" .= True, "data" .= runChecks strictChecks journal]
          "register" -> jsonResponse
            ["ok" .= True, "data" .= toJSON (postingsReport rspec journal)]
          "print" -> jsonResponse
            ["ok" .= True, "data" .= toJSON (entriesReport rspec journal)]
          "printtext" -> jsonResponse
            ["ok" .= True, "data" .= T.intercalate "\n" (map showTransaction (entriesReport rspec journal))]
          "prices" -> jsonResponse
            ["ok" .= True, "data" .= toJSON (jpricedirectives journal)]
          "payees" -> jsonResponse
            ["ok" .= True, "data" .= journalPayeesDeclaredOrUsed journal]
          "accounttypes" -> jsonResponse
            ["ok" .= True, "data" .= accountTypeDiagnostics journal]
          "commodities" -> jsonResponse
            ["ok" .= True, "data" .= journalCommoditiesUsed journal]
          "tags" -> jsonResponse
            ["ok" .= True, "data" .= journalTagsDeclaredOrUsed journal]
          "balancesheet" -> jsonResponse
            ["ok" .= True, "data" .= toJSON (balanceSheetReport rspec journal)]
          "incomestatement" -> jsonResponse
            ["ok" .= True, "data" .= toJSON (incomeStatementReport rspec journal)]
          "cashflow" -> jsonResponse
            ["ok" .= True, "data" .= toJSON (cashflowReport rspec journal)]
          "budget" -> do
            let ropts' = (_rsReportOpts rspec) { interval_ = inferBudgetInterval journal }
            case reportOptsToSpec today ropts' of
              Left err -> jsonResponse ["ok" .= False, "error" .= ("bad query: " ++ err)]
              Right budgetRspec -> do
                let qspan = queryDateSpan' (_rsQuery budgetRspec)
                let reportspan = if qspan == DateSpan Nothing Nothing
                                  then widenToYears (journalDateSpan False journal)
                                  else qspan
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
mutationBlocker :: Transaction -> Maybe T.Text
mutationBlocker t
  | src /= rootSourceName =
      Just ("it comes from the included file \"" <> T.pack src <> "\" - edit that file instead")
  | any ((== generatedTransactionTagName) . fst) (ttags t) =
      Just "it is a forecast transaction generated from a periodic rule, not stored in the file"
  | otherwise = Nothing
  where src = sourceName (fst (tsourcepos t))

-- 0-based [startLine, endLine) span a transaction occupies in its source text.
txnLineSpan :: Transaction -> (Int, Int)
txnLineSpan t =
  let (startPos, endPos) = tsourcepos t
  in (unPos (sourceLine startPos) - 1, unPos (sourceLine endPos) - 1)

-- Replace exactly the lines [startLine, endLine) with a freshly rendered transaction.
spliceTransaction :: T.Text -> Int -> Int -> T.Text -> T.Text
spliceTransaction rawText startLine endLine newTxnText =
  let allLines = T.lines rawText
      before   = take startLine allLines
      after    = drop endLine allLines
      newLines = T.lines (T.stripEnd newTxnText)
  in T.intercalate "\n" (before ++ newLines ++ after)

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
  in T.intercalate "\n" (before ++ after)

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
     else Right (T.intercalate "\n" [ l | (i, l) <- zip [0 ..] allLines, not (IntSet.member i dead) ])

-- Append a new transaction to the end of the file, blank-line separated.
appendTransaction :: T.Text -> T.Text -> T.Text
appendTransaction rawText newTxnText
  | T.null (T.strip rawText) = T.stripEnd newTxnText
  | otherwise                = T.stripEnd rawText <> "\n\n" <> T.stripEnd newTxnText

-- Parses a raw single transaction string into a Transaction AST node (Requires IO for ExceptT)
parseTxnIO :: T.Text -> IO (Either String Transaction)
parseTxnIO txt = do
  today <- currentLocalDay
  let parseOpts = definputopts { _ioDay = today }
  result <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts "input" txt
  pure $ case result of
    Left err -> Left err
    Right j  -> case jtxns j of
      [t] -> Right t
      []  -> Left "No valid transaction found in the input text."
      _   -> Left "Expected exactly 1 transaction."

-- Replace transaction at index i and validate balances
replaceTxnAtIndex :: Int -> Transaction -> Journal -> Either String Journal
replaceTxnAtIndex idx newTxn j =
  let txns = jtxns j
  in if idx < 0 || idx >= length txns
     then Left "Transaction index out of bounds"
     else 
       let (before, _:after) = splitAt idx txns
           updatedTxns       = before ++ [newTxn] ++ after
           modifiedJournal   = j { jtxns = updatedTxns }
       in journalBalanceTransactions defbalancingopts modifiedJournal

-- Delete transaction at index i and validate balances
deleteTxnAtIndex :: Int -> Journal -> Either String Journal
deleteTxnAtIndex idx j =
  let txns = jtxns j
  in if idx < 0 || idx >= length txns
     then Left "Transaction index out of bounds"
     else 
       let (before, _:after) = splitAt idx txns
           updatedTxns       = before ++ after
           modifiedJournal   = j { jtxns = updatedTxns }
       in journalBalanceTransactions defbalancingopts modifiedJournal


balanceTransactionImpl :: Int -> JSString -> JSString -> IO JSString
balanceTransactionImpl handle jsTxnText jsForecast = do
  (tbl, nextId) <- readIORef journalTable
  case Map.lookup handle tbl of
    Nothing -> jsonResponse ["ok" .= False, "error" .= ("invalid handle" :: String)]
    Just journal -> do
      today <- currentLocalDay
      let miniParseOpts = definputopts { _ioDay = today }
      let txnText = T.pack (fromJSString jsTxnText)

      result <- runExceptT $ parseAndFinaliseJournal (journalp miniParseOpts) miniParseOpts "input" txnText
      case result of
        Left err -> jsonResponse ["ok" .= False, "error" .= err]
        Right miniJournal -> case jtxns miniJournal of
          [t] -> do
            let j' = journal { jtxns = jtxns journal ++ [t] }
            case journalBalanceTransactions defbalancingopts j' of
              Left err -> jsonResponse ["ok" .= False, "error" .= err]
              Right balancedJ -> case reverse (jtxns balancedJ) of
                [] -> jsonResponse ["ok" .= False, "error" .= ("unexpected empty journal" :: String)]
                (balancedT:_) -> do
                  let newRawText = appendTransaction (journalRawText journal) (showTransaction balancedT)
                      forecastEnabled = not (null (fromJSString jsForecast))
                      fullParseOpts = miniParseOpts
                        { forecast_ = if forecastEnabled then Just (DateSpan Nothing Nothing) else Nothing }
                  reparsed <- runExceptT $ parseAndFinaliseJournal (journalp fullParseOpts) fullParseOpts "input" newRawText
                  case reparsed of
                    Left err -> jsonResponse ["ok" .= False, "error" .= ("saved, but failed to re-parse the merged journal: " ++ err)]
                    Right finalJ -> do
                      writeIORef journalTable (Map.insert handle finalJ tbl, nextId)
                      jsonResponse ["ok" .= True, "data" .= showTransaction balancedT, "rawText" .= newRawText]
          _ -> jsonResponse ["ok" .= False, "error" .= ("expected exactly one transaction" :: String)]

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
          let oldTxn = txns !! idx
              rawTxnText = T.pack (fromJSString jsTxnText)
          parsed <- parseTxnIO rawTxnText
          case parsed of
            _ | Just why <- mutationBlocker oldTxn ->
                  jsonResponse ["ok" .= False, "error" .= ("Can't edit this transaction: " <> why)]
            Left parseErr -> jsonResponse ["ok" .= False, "error" .= parseErr]
            Right newTxn -> case replaceTxnAtIndex idx newTxn journal of
              Left err -> jsonResponse ["ok" .= False, "error" .= err]
              Right updatedJournal -> do
                let balancedTxn          = jtxns updatedJournal !! idx
                    (startLine, endLine) = txnLineSpan oldTxn
                    newRawText           = spliceTransaction (journalRawText journal) startLine endLine (showTransaction balancedTxn)
                today <- currentLocalDay
                let forecastEnabled = not (null (fromJSString jsForecast))
                    parseOpts = definputopts
                      { _ioDay = today
                      , forecast_ = if forecastEnabled then Just (DateSpan Nothing Nothing) else Nothing
                      }
                reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts "input" newRawText
                case reparsed of
                  Left err -> jsonResponse ["ok" .= False, "error" .= ("updated, but failed to re-parse the journal: " ++ err)]
                  Right finalJ -> do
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
        else case deleteTxnAtIndex idx journal of  -- validates the index/balances; result discarded, we rebuild from spliced text
          _ | Just why <- mutationBlocker (txns !! idx) ->
                jsonResponse ["ok" .= False, "error" .= ("Can't delete this transaction: " <> why)]
          Left err -> jsonResponse ["ok" .= False, "error" .= err]
          Right _ -> do
            let oldTxn               = txns !! idx
                (startLine, endLine) = txnLineSpan oldTxn
                newRawText           = deleteTxnSpliced (journalRawText journal) startLine endLine
            today <- currentLocalDay
            let forecastEnabled = not (null (fromJSString jsForecast))
                parseOpts = definputopts
                  { _ioDay = today
                  , forecast_ = if forecastEnabled then Just (DateSpan Nothing Nothing) else Nothing
                  }
            reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts "input" newRawText
            case reparsed of
              Left err -> jsonResponse ["ok" .= False, "error" .= ("deleted, but failed to re-parse the remaining journal: " ++ err)]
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
                      parseOpts = definputopts
                        { _ioDay = today
                        , forecast_ = if forecastEnabled then Just (DateSpan Nothing Nothing) else Nothing
                        }
                  reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts "input" newRawText
                  case reparsed of
                    Left err -> failWith ("The journal would not re-parse after deleting: " <> T.pack err)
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
      let uiTxns = zipWith (formatTxn fmt) [0..] (jtxns journal)
      jsonResponse ["ok" .= True, "format" .= inputFormatName fmt, "data" .= uiTxns]
  where
    formatTxn fmt idx t = object
      [ "id" .= (idx :: Int)
      , "date" .= tdate t
      , "description" .= tdescription t
      , "postings" .= map formatPosting (tpostings t)
      , "rawText" .= showTransaction t
      , "source" .= sourceName (fst (tsourcepos t))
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