{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Bridge.Types
  ( InputFormat(..)
  , inputFormatFromName
  , inputFormatName
  , HandleEntry(..)
  , EngineState(..)
  , engineState
  , withWarnings
  , safeJsonIO
  , jsonResponse
  , jsonError
  , invalidHandleError
  , currentLocal
  , currentLocalDay
  , formatClock
  , setTimeZoneIO
  , cleanSourceName
  , forceJournal
  , registerJournal
  , updateJournalHandle
  , lookupHandle
  , freeJournalHandle
  , activeHandleCount
  , rootSourceName
  , journalRawText
  , journalRawTextFor
  , journalFileText
  , normalizeLineEndings
  , detectLineEnding
  , splitLinesClean
  , ensureTrailingNewlineWith
  ) where

import GHC.Wasm.Prim
import Control.Exception (SomeException, displayException, evaluate, try, finally)
import Data.Aeson (encode, object, (.=))
import Data.Aeson.Types (Pair)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.IORef
import Data.List (find)
import qualified Data.Map.Strict as Map
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Calendar (Day)
import Data.Time.Clock (getCurrentTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Time.LocalTime (LocalTime(..), TimeZone(..), getCurrentTimeZone, utcToLocalTime)
import System.Environment (setEnv)
import System.IO.Unsafe (unsafePerformIO)

import Hledger.Data.Types (Journal(..), JournalFile(..))
import Hledger.Data.Transaction (showTransaction)
import Hledger.Utils.IO (setWarningHandler)

foreign import ccall unsafe "tzset" c_tzset :: IO ()

data InputFormat
  = FormatJournal
  | FormatTimeclock
  | FormatTimedot
  | FormatCsv
  deriving (Eq, Show)

inputFormatFromName :: String -> Maybe InputFormat
inputFormatFromName "journal"   = Just FormatJournal
inputFormatFromName "timeclock" = Just FormatTimeclock
inputFormatFromName "timedot"   = Just FormatTimedot
inputFormatFromName "csv"       = Just FormatCsv
inputFormatFromName _           = Nothing

inputFormatName :: InputFormat -> T.Text
inputFormatName FormatJournal   = "journal"
inputFormatName FormatTimeclock = "timeclock"
inputFormatName FormatTimedot   = "timedot"
inputFormatName FormatCsv       = "csv"

data HandleEntry = HandleEntry
  { heJournal  :: !Journal
  , heFormat   :: !InputFormat
  , heRootPath :: !FilePath
  , heOptions  :: !T.Text
  }

data EngineState = EngineState
  { esHandles :: !(Map.Map Int HandleEntry)
  , esNextId  :: !Int
  }

{-# NOINLINE engineState #-}
engineState :: IORef EngineState
engineState = unsafePerformIO (newIORef (EngineState Map.empty 0))

-- | Capture hledger 'warnIO' warnings emitted during an IO action.
withWarnings :: IO a -> IO (a, [T.Text])
withWarnings action = do
  ref <- newIORef ([] :: [T.Text])
  setWarningHandler (\msg -> atomicModifyIORef' ref (\xs -> (T.pack msg : xs, ())))
  res <- action `finally` setWarningHandler (\_ -> pure ())
  warns <- reverse <$> readIORef ref
  pure (res, warns)

encodeStrictText :: [Pair] -> IO T.Text
encodeStrictText pairs = do
  let !bs = BL.toStrict (encode (object pairs))
  !txt <- evaluate (TE.decodeUtf8 bs)
  pure txt

jsonResponse :: [Pair] -> IO JSString
jsonResponse pairs = toJSString . T.unpack <$> encodeStrictText pairs

jsonError :: T.Text -> [Pair]
jsonError msg = ["ok" .= False, "error" .= msg]

invalidHandleError :: [Pair]
invalidHandleError = jsonError "Invalid or expired session handle"

-- | Top-level exception & warning boundary for every WASM bridge export.
-- Forces JSON encoding strictly inside 'try @SomeException' so no lazy thunk or
-- hledger 'error' can ever escape as an uncaught WebAssembly.RuntimeError.
safeJsonIO :: IO [Pair] -> IO JSString
safeJsonIO act = do
  outcome <- try $ do
    (pairs, warns) <- withWarnings act
    let pairsWithWarns =
          if any ((== "warnings") . fst) pairs
            then pairs
            else pairs ++ ["warnings" .= warns]
    encodeStrictText pairsWithWarns
  case outcome of
    Left (e :: SomeException) ->
      jsonResponse ["ok" .= False, "error" .= T.pack (displayException e), "warnings" .= ([] :: [T.Text])]
    Right txt ->
      pure (toJSString (T.unpack txt))

-- | The engine's current local time and time zone.
currentLocal :: IO (LocalTime, TimeZone)
currentLocal = do
  now <- getCurrentTime
  tz  <- getCurrentTimeZone
  pure (utcToLocalTime tz now, tz)

currentLocalDay :: IO Day
currentLocalDay = localDay . fst <$> currentLocal

formatClock :: LocalTime -> T.Text
formatClock = T.pack . formatTime defaultTimeLocale "%Y-%m-%d %H:%M:%S"

-- | Update process TZ at runtime and refresh libc timezone state.
setTimeZoneIO :: String -> IO ()
setTimeZoneIO tz = do
  setEnv "TZ" tz
  c_tzset

-- | Normalize WASI preopen root paths ("/inc.journal", "./inc.journal",
-- "/2025/../accounts.journal", "///inc.journal") into clean workspace-relative
-- POSIX paths while preserving "input" as-is.
cleanSourceName :: FilePath -> FilePath
cleanSourceName s =
  let normalized = map (\c -> if c == '\\' then '/' else c) s
      rawSegs = filter (not . null) (splitSlash normalized)
      collapse []       acc = reverse acc
      collapse (".":xs) acc = collapse xs acc
      collapse ("..":xs) acc = case acc of
        (_:rest) -> collapse xs rest
        []       -> collapse xs []
      collapse (x:xs)   acc = collapse xs (x : acc)
  in intercalateSlash (collapse rawSegs [])
  where
    splitSlash [] = []
    splitSlash xs =
      let (seg, rest) = break (== '/') xs
      in seg : case rest of
                 []     -> []
                 (_:ys) -> splitSlash ys
    intercalateSlash []     = ""
    intercalateSlash [x]    = x
    intercalateSlash (x:xs) = x ++ "/" ++ intercalateSlash xs

-- | Force transactions and postings so pure hledger errors surface before entering 'engineState'.
forceJournal :: Journal -> IO Journal
forceJournal j = do
  let !_ = sum [ T.length (showTransaction t) | t <- jtxns j ]
  evaluate j

registerJournal :: InputFormat -> FilePath -> T.Text -> Journal -> IO Int
registerJournal fmt rootPath optsTxt j0 = do
  !j <- forceJournal j0
  let !entry = HandleEntry j fmt rootPath optsTxt
  atomicModifyIORef' engineState $ \(EngineState tbl nextId) ->
    let !tbl'    = Map.insert nextId entry tbl
        !nextId' = nextId + 1
    in (EngineState tbl' nextId', nextId)

updateJournalHandle :: Int -> Journal -> IO ()
updateJournalHandle handle j0 = do
  !j <- forceJournal j0
  atomicModifyIORef' engineState $ \(EngineState tbl nextId) ->
    let !tbl' = Map.adjust (\e -> e { heJournal = j }) handle tbl
    in (EngineState tbl' nextId, ())

lookupHandle :: Int -> IO (Maybe HandleEntry)
lookupHandle handle = Map.lookup handle . esHandles <$> readIORef engineState

freeJournalHandle :: Int -> IO ()
freeJournalHandle handle =
  atomicModifyIORef' engineState $ \(EngineState tbl nextId) ->
    let !tbl' = Map.delete handle tbl
    in (EngineState tbl' nextId, ())

activeHandleCount :: IO Int
activeHandleCount = Map.size . esHandles <$> readIORef engineState

rootSourceName :: FilePath
rootSourceName = "input"

journalRawTextFor :: FilePath -> Journal -> T.Text
journalRawTextFor rootPath j =
  let rootClean = cleanSourceName rootPath
  in case find ((== rootClean) . cleanSourceName . jfpath) (jfiles j) of
       Just jf -> jftext jf
       Nothing -> case jfiles j of
         (jf:_) -> jftext jf
         []     -> ""

journalRawText :: Journal -> T.Text
journalRawText = journalRawTextFor rootSourceName

journalFileText :: FilePath -> Journal -> Maybe (FilePath, T.Text)
journalFileText target j =
  let normTarget = cleanSourceName target
  in case find ((== normTarget) . cleanSourceName . jfpath) (jfiles j) of
       Just jf -> Just (jfpath jf, jftext jf)
       Nothing -> Nothing

-- | Detect whether text uses CRLF or LF line endings.
detectLineEnding :: T.Text -> T.Text
detectLineEnding txt
  | "\r\n" `T.isInfixOf` txt = "\r\n"
  | otherwise                = "\n"

-- | Normalize CRLF/CR to LF.
normalizeLineEndings :: T.Text -> T.Text
normalizeLineEndings = T.replace "\r\n" "\n" . T.replace "\r" "\n"

-- | Split text into lines stripping any trailing '\r' from each line.
splitLinesClean :: T.Text -> [T.Text]
splitLinesClean = map (T.dropWhileEnd (== '\r')) . T.lines

-- | Ensure text ends with the given line ending (unless empty).
ensureTrailingNewlineWith :: T.Text -> T.Text -> T.Text
ensureTrailingNewlineWith eol txt
  | T.null txt             = ""
  | eol `T.isSuffixOf` txt = txt
  | otherwise              = txt <> eol
