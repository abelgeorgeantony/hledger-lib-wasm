{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Main where

import GHC.Wasm.Prim
import Control.Exception (finally, try, SomeException)
import Control.Monad.Except (liftEither, runExceptT, withExceptT)
import Data.Aeson (object, (.=))
import Data.Aeson.Types (Pair)
import Data.IORef
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Data.Time.LocalTime (TimeZone(..))
import System.Directory (doesDirectoryExist, removeFile)
import System.FilePath (takeDirectory, (</>))
import System.IO.Unsafe (unsafePerformIO)

import Hledger.Data.Journal (journalApplyAliases, journalPivot)
import Hledger.Data.JournalChecks (journalStrictChecks)
import Hledger.Data.Types (Journal(..), SepFormat(..))
import Hledger.Read (journalFinalise, parseAndFinaliseJournal)
import Hledger.Read.Common (aliasesFromOpts)
import Hledger.Read.JournalReader (journalp)
import Hledger.Read.RulesReader (readJournalFromCsv, readRules)
import Hledger.Read.TimeclockReader (timeclockfilep)
import Hledger.Read.TimedotReader (timedotfilep)

import Bridge.Journal
  ( formatTransactionImpl, getDirectivesImpl, getJournalJSONImpl
  , parseCsvPreviewImpl
  )
import Bridge.Mutations
  ( balanceTransactionImpl, deleteTransactionImpl, deleteTransactionsImpl
  , deleteTransactionsInFileImpl, previewTransactionImpl
  , updateTransactionImpl, updateTransactionInFileImpl
  )
import Bridge.Options
  ( ForecastSpec(..), ParseOptions(..), buildInputOpts, defParseOptions
  , parseOptionsFrom, parseSepFormat, resolveRootFilePath
  )
import Bridge.Reports (runReportImpl)
import Bridge.TimeInspect (inspectTimeclockImpl, inspectTimedotImpl)
import Bridge.Types
  ( InputFormat(..), activeHandleCount, cleanSourceName, currentLocal
  , currentLocalDay, formatClock, freeJournalHandle, inputFormatName, jsonError
  , registerJournal, rootSourceName, safeJsonIO, setTimeZoneIO
  )

{-# NOINLINE csvTmpSeq #-}
csvTmpSeq :: IORef Int
csvTmpSeq = unsafePerformIO (newIORef 0)

nextTmpRulesPathIn :: FilePath -> IO FilePath
nextTmpRulesPathIn dir = do
  n <- atomicModifyIORef' csvTmpSeq (\i -> let i' = i + 1 in (i', i'))
  let fname = "__hledger_wasm_tmp_rules_" ++ show n ++ ".rules"
  pure (if null dir || dir == "/" || dir == "." then "/" ++ fname else dir </> fname)

-- ---------------------------------------------------------------------------
-- Parsing entry points

parseTextFormatFromName :: String -> Maybe InputFormat
parseTextFormatFromName "journal"   = Just FormatJournal
parseTextFormatFromName "timeclock" = Just FormatTimeclock
parseTextFormatFromName "timedot"   = Just FormatTimedot
parseTextFormatFromName _           = Nothing

hs_parseFile :: JSString -> JSString -> JSString -> IO JSString
hs_parseFile jsFormat jsText jsOptions = safeJsonIO $
  let fmtStr = fromJSString jsFormat
      optStr = fromJSString jsOptions
  in case parseTextFormatFromName fmtStr of
       Nothing -> pure (jsonError ("unsupported input format \"" <> T.pack fmtStr <> "\" (expected journal, timeclock or timedot)"))
       Just fmt -> case parseOptionsFrom optStr of
         Left err -> pure (jsonError ("bad options: " <> T.pack err))
         Right po -> loadTextClean fmt po (T.pack optStr) (T.pack (fromJSString jsText))

loadTextClean :: InputFormat -> ParseOptions -> T.Text -> T.Text -> IO [Pair]
loadTextClean fmt po rawOptsTxt text =
  case resolveRootFilePath (poFilePath po) of
    Left err -> pure (jsonError (T.pack err))
    Right rootPath -> do
      t0 <- getCurrentTime
      (clock, tz) <- currentLocal
      today0 <- currentLocalDay
      let allowForecast = fmt == FormatJournal
          parseOpts = buildInputOpts today0 allowForecast po
          parser = case fmt of
            FormatJournal   -> parseAndFinaliseJournal (journalp parseOpts)       parseOpts rootPath text
            FormatTimeclock -> parseAndFinaliseJournal (timeclockfilep parseOpts) parseOpts rootPath text
            FormatTimedot   -> parseAndFinaliseJournal (timedotfilep parseOpts)   parseOpts rootPath text
            FormatCsv       -> parseAndFinaliseJournal (journalp parseOpts)       parseOpts rootPath text
      result <- runExceptT $ do
        j0 <- parser
        j1 <- liftEither (journalApplyAliases (aliasesFromOpts parseOpts) j0)
        let j2 = if null (poPivot po) then j1 else journalPivot (T.pack (poPivot po)) j1
        pure j2
      t1 <- getCurrentTime
      let parseMs = realToFrac (diffUTCTime t1 t0) * (1000.0 :: Double)
      case result of
        Left err -> pure (jsonError (T.pack err))
        Right j ->
          case (if poStrict po then journalStrictChecks j else Right ()) of
            Left strictErr -> pure (jsonError (T.pack strictErr))
            Right () -> do
              handle <- registerJournal fmt rootPath rawOptsTxt j
              pure $
                [ "ok"        .= True
                , "handle"    .= handle
                , "format"    .= inputFormatName fmt
                , "parseMs"   .= (fromIntegral (round (parseMs * 100) :: Integer) / (100.0 :: Double))
                , "txnCount"  .= length (jtxns j)
                , "fileCount" .= length (jfiles j)
                ]
                ++ (if rootPath /= rootSourceName
                      then [ "filePath" .= cleanSourceName rootPath ]
                      else [])
                ++ (if fmt == FormatTimeclock
                      then [ "asOf" .= formatClock clock, "utcOffsetMinutes" .= timeZoneMinutes tz ]
                      else [])

hs_parseJournal :: JSString -> JSString -> IO JSString
hs_parseJournal jstext jsForecast = safeJsonIO $
  let fc = not (null (fromJSString jsForecast))
      po = defParseOptions { poForecast = if fc then ForecastUnbounded else ForecastOff }
      optTxt = if fc then "{\"forecast\":true}" else ""
  in loadTextClean FormatJournal po optTxt (T.pack (fromJSString jstext))

parseCsvCore :: T.Text -> FilePath -> ParseOptions -> T.Text -> IO [Pair]
parseCsvCore csvText rulesPath po rawOptsTxt = do
  t0 <- getCurrentTime
  today0 <- currentLocalDay
  case parseSepFormat (poFormat po) of
    Left err -> pure (jsonError (T.pack err))
    Right mSepFmt -> do
      let parseOpts = buildInputOpts today0 False po
          defaultInputName = case mSepFmt of
            Just Tsv -> "input.tsv"
            Just Ssv -> "input.ssv"
            _        -> "input.csv"
          inputName = case resolveRootFilePath (poFilePath po) of
            Right fp | fp /= rootSourceName -> fp
            _                               -> defaultInputName
      result <- runExceptT $ do
        (rules, _)           <- readRules rulesPath
        (jRaw, addErrCtx)    <- readJournalFromCsv rulesPath rules inputName csvText mSepFmt
        j1                   <- liftEither (journalApplyAliases (aliasesFromOpts parseOpts) jRaw)
        j2                   <- withExceptT addErrCtx $ journalFinalise parseOpts inputName csvText j1
        pure (if null (poPivot po) then j2 else journalPivot (T.pack (poPivot po)) j2)
      t1 <- getCurrentTime
      let parseMs = realToFrac (diffUTCTime t1 t0) * (1000.0 :: Double)
      case result of
        Left err -> pure (jsonError (T.pack err))
        Right j ->
          case (if poStrict po then journalStrictChecks j else Right ()) of
            Left strictErr -> pure (jsonError (T.pack strictErr))
            Right () -> do
              -- Register as FormatCsv so mutations are cleanly refused upfront and getJournalJSON
              -- reports an accurate read-only CSV blockedReason, while preserving the legacy
              -- "format": "journal" load response field for backward compatibility.
              handle <- registerJournal FormatCsv inputName rawOptsTxt j
              pure
                [ "ok"        .= True
                , "handle"    .= handle
                , "format"    .= ("journal" :: T.Text)
                , "parseMs"   .= (fromIntegral (round (parseMs * 100) :: Integer) / (100.0 :: Double))
                , "txnCount"  .= length (jtxns j)
                , "fileCount" .= length (jfiles j)
                ]

hs_parseCsv :: JSString -> JSString -> IO JSString
hs_parseCsv jsCsvText jsRulesPath = safeJsonIO $
  parseCsvCore (T.pack (fromJSString jsCsvText)) (fromJSString jsRulesPath) defParseOptions ""

hs_parseCsvText :: JSString -> JSString -> JSString -> IO JSString
hs_parseCsvText jsCsvText jsRulesText jsOptions = safeJsonIO $
  let optStr = fromJSString jsOptions
  in case parseOptionsFrom optStr of
       Left err -> pure (jsonError ("bad options: " <> T.pack err))
       Right po -> case resolveRootFilePath (poFilePath po) of
         Left err -> pure (jsonError (T.pack err))
         Right rootPath -> do
           let rulesText0 = T.pack (fromJSString jsRulesText)
               rulesText  = case poSeparator po of
                 Nothing -> rulesText0
                 Just '\t' -> "separator TAB\n" <> rulesText0
                 Just ' '  -> "separator SPACE\n" <> rulesText0
                 Just c    -> "separator " <> T.singleton c <> "\n" <> rulesText0
               targetDir = if rootPath == rootSourceName then "/" else takeDirectory rootPath
           dirExists <- doesDirectoryExist targetDir
           let effectiveDir = if dirExists then targetDir else "/"
           tmpPath <- nextTmpRulesPathIn effectiveDir
           TIO.writeFile tmpPath rulesText
           parseCsvCore (T.pack (fromJSString jsCsvText)) tmpPath po (T.pack optStr)
             `finally` (try (removeFile tmpPath) :: IO (Either SomeException ()))

hs_parseCsvPreview :: JSString -> JSString -> IO JSString
hs_parseCsvPreview jsCsvText jsSep = safeJsonIO $
  parseCsvPreviewImpl (fromJSString jsCsvText) (fromJSString jsSep)

-- ---------------------------------------------------------------------------
-- Reports, JSON, Directives, Time inspection, Mutations, Metadata

hs_runReport :: Int -> JSString -> JSString -> IO JSString
hs_runReport handle jsReportName jsQuery = safeJsonIO $
  runReportImpl handle (fromJSString jsReportName) (fromJSString jsQuery) ""

hs_runReportWithOptions :: Int -> JSString -> JSString -> JSString -> IO JSString
hs_runReportWithOptions handle jsReportName jsQuery jsOptions = safeJsonIO $
  runReportImpl handle (fromJSString jsReportName) (fromJSString jsQuery) (fromJSString jsOptions)

hs_getJournalJSON :: Int -> IO JSString
hs_getJournalJSON handle = safeJsonIO (getJournalJSONImpl handle)

hs_getDirectives :: Int -> IO JSString
hs_getDirectives handle = safeJsonIO (getDirectivesImpl handle)

hs_inspectTimeclock :: JSString -> JSString -> IO JSString
hs_inspectTimeclock jsText jsOpts = safeJsonIO $
  inspectTimeclockImpl (fromJSString jsText) (fromJSString jsOpts)

hs_inspectTimedot :: JSString -> IO JSString
hs_inspectTimedot jsText = safeJsonIO $
  inspectTimedotImpl (fromJSString jsText)

hs_balanceTransaction :: Int -> JSString -> JSString -> IO JSString
hs_balanceTransaction handle jsTxn jsForecast = safeJsonIO $
  balanceTransactionImpl handle (fromJSString jsTxn) (fromJSString jsForecast)

hs_previewTransaction :: Int -> JSString -> JSString -> IO JSString
hs_previewTransaction handle jsTxn jsForecast = safeJsonIO $
  previewTransactionImpl handle (fromJSString jsTxn) (fromJSString jsForecast)

hs_formatTransaction :: JSString -> IO JSString
hs_formatTransaction jsTxnJson = safeJsonIO $
  formatTransactionImpl (fromJSString jsTxnJson)

hs_updateTransaction :: Int -> Int -> JSString -> JSString -> IO JSString
hs_updateTransaction handle idx jsTxn jsForecast = safeJsonIO $
  updateTransactionImpl handle idx (fromJSString jsTxn) (fromJSString jsForecast)

hs_updateTransactionInFile :: Int -> Int -> JSString -> JSString -> IO JSString
hs_updateTransactionInFile handle idx jsTxn jsForecast = safeJsonIO $
  updateTransactionInFileImpl handle idx (fromJSString jsTxn) (fromJSString jsForecast)

hs_deleteTransaction :: Int -> Int -> JSString -> IO JSString
hs_deleteTransaction handle idx jsForecast = safeJsonIO $
  deleteTransactionImpl handle idx (fromJSString jsForecast)

hs_deleteTransactions :: Int -> JSString -> JSString -> IO JSString
hs_deleteTransactions handle jsIndices jsForecast = safeJsonIO $
  deleteTransactionsImpl handle (fromJSString jsIndices) (fromJSString jsForecast)

hs_deleteTransactionsInFile :: Int -> JSString -> JSString -> IO JSString
hs_deleteTransactionsInFile handle jsIndices jsForecast = safeJsonIO $
  deleteTransactionsInFileImpl handle (fromJSString jsIndices) (fromJSString jsForecast)

hs_setTimeZone :: JSString -> IO JSString
hs_setTimeZone jsTz = safeJsonIO $ do
  setTimeZoneIO (fromJSString jsTz)
  (clock, tz) <- currentLocal
  pure
    [ "ok" .= True
    , "clock" .= object [ "asOf" .= formatClock clock, "utcOffsetMinutes" .= timeZoneMinutes tz ]
    ]

hs_engineStats :: IO JSString
hs_engineStats = safeJsonIO $ do
  cnt <- activeHandleCount
  pure
    [ "ok" .= True
    , "activeHandles" .= cnt
    ]

hs_engineInfo :: IO JSString
hs_engineInfo = safeJsonIO $ do
  (clock, tz) <- currentLocal
  cnt <- activeHandleCount
  pure
    [ "ok" .= True
    , "bridgeVersion" .= (4 :: Int)
    , "hledgerLib" .= ("2.0" :: String)
    , "formats" .= ([ "journal", "timeclock", "timedot" ] :: [String])
    , "clock" .= object [ "asOf" .= formatClock clock, "utcOffsetMinutes" .= timeZoneMinutes tz ]
    , "activeHandles" .= cnt
    , "features" .= ([ "statements-cli-semantics"
                     , "account-types"
                     , "batch-delete"
                     , "mutation-source-guard"
                     , "transaction-source-info"
                     , "parse-file"
                     , "timeclock-reader"
                     , "timedot-reader"
                     , "format-aware-handles"
                     , "engine-clock"
                     , "lots"
                     , "asserts"
                     -- Bridge v4 additions:
                     , "report-options"
                     , "multi-period-reports"
                     , "balancesheetequity"
                     , "valuation-and-cost"
                     , "holdings-and-lots"
                     , "roi"
                     , "aregister"
                     , "stats"
                     , "activity"
                     , "close"
                     , "selective-check"
                     , "adhoc-assert"
                     , "charts-and-svg"
                     , "output-formats"
                     , "rich-transaction-json"
                     , "directives-api"
                     , "time-inspect"
                     , "multi-file-mutations"
                     , "preview-transaction"
                     , "format-transaction"
                     , "rich-input-opts"
                     , "csv-text-and-preview"
                     , "warnings-channel"
                     , "dynamic-timezone"
                     , "engine-stats"
                     , "vfs-paths"
                     , "root-filepath"
                     ] :: [String])
    ]

hs_freeJournal :: Int -> IO ()
hs_freeJournal = freeJournalHandle

-- ---------------------------------------------------------------------------
-- JSFFI exports

foreign export javascript "parseFile"               hs_parseFile               :: JSString -> JSString -> JSString -> IO JSString
foreign export javascript "parseJournal"            hs_parseJournal            :: JSString -> JSString -> IO JSString
foreign export javascript "parseCsv"                hs_parseCsv                :: JSString -> JSString -> IO JSString
foreign export javascript "parseCsvText"            hs_parseCsvText            :: JSString -> JSString -> JSString -> IO JSString
foreign export javascript "parseCsvPreview"         hs_parseCsvPreview         :: JSString -> JSString -> IO JSString
foreign export javascript "runReport"               hs_runReport               :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "runReportWithOptions"    hs_runReportWithOptions    :: Int -> JSString -> JSString -> JSString -> IO JSString
foreign export javascript "getJournalJSON"          hs_getJournalJSON          :: Int -> IO JSString
foreign export javascript "getDirectives"           hs_getDirectives           :: Int -> IO JSString
foreign export javascript "inspectTimeclock"        hs_inspectTimeclock        :: JSString -> JSString -> IO JSString
foreign export javascript "inspectTimedot"          hs_inspectTimedot          :: JSString -> IO JSString
foreign export javascript "balanceTransaction"      hs_balanceTransaction      :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "previewTransaction"      hs_previewTransaction      :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "formatTransaction"       hs_formatTransaction       :: JSString -> IO JSString
foreign export javascript "updateTransaction"       hs_updateTransaction       :: Int -> Int -> JSString -> JSString -> IO JSString
foreign export javascript "updateTransactionInFile" hs_updateTransactionInFile :: Int -> Int -> JSString -> JSString -> IO JSString
foreign export javascript "deleteTransaction"       hs_deleteTransaction       :: Int -> Int -> JSString -> IO JSString
foreign export javascript "deleteTransactions"      hs_deleteTransactions      :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "deleteTransactionsInFile" hs_deleteTransactionsInFile :: Int -> JSString -> JSString -> IO JSString
foreign export javascript "setTimeZone"             hs_setTimeZone             :: JSString -> IO JSString
foreign export javascript "engineInfo"              hs_engineInfo              :: IO JSString
foreign export javascript "engineStats"             hs_engineStats             :: IO JSString
foreign export javascript "freeJournal"             hs_freeJournal             :: Int -> IO ()

main :: IO ()
main = pure ()
