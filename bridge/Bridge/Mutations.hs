{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Bridge.Mutations
  ( validateSingleTxnSnippet
  , balanceTransactionImpl
  , previewTransactionImpl
  , updateTransactionImpl
  , updateTransactionInFileImpl
  , deleteTransactionImpl
  , deleteTransactionsImpl
  , deleteTransactionsInFileImpl
  ) where

import Control.Exception (SomeException, try)
import Control.Monad.Except (runExceptT)
import Data.Aeson (eitherDecodeStrict, (.=))
import Data.Aeson.Types (Pair)
import Data.Char (isDigit)
import qualified Data.IntSet as IntSet
import Data.List (nub, sortBy)
import qualified Data.Map.Strict as Map
import Data.Maybe (isNothing)
import Data.Ord (comparing)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Calendar (Day)
import System.Directory (canonicalizePath)
import Text.Megaparsec.Pos (SourcePos(..))

import Hledger.Data.Transaction (showTransaction)
import Hledger.Data.Types (Journal(..), JournalFile(..), JournalItem(..), Transaction(..))
import Hledger.Read (InputOpts(..), parseAndFinaliseJournal)
import Hledger.Read.JournalReader (journalp)
import Hledger.Utils.IO (warnIO)

import Bridge.Journal
  ( formatRichTxn, isGeneratedTxn, mutationBlocker, txnLineSpan
  )
import Bridge.Options
  ( ForecastSpec(..), ParseOptions(..), buildInputOpts, defParseOptions
  , parseOptionsFrom
  )
import Bridge.Types
  ( HandleEntry(..), InputFormat(..), cleanSourceName, currentLocalDay
  , detectLineEnding, ensureTrailingNewlineWith, inputFormatName
  , invalidHandleError, journalFileText, journalRawTextFor, jsonError
  , lookupHandle, splitLinesClean, updateJournalHandle
  )

realTxns :: Journal -> [Transaction]
realTxns = filter (not . isGeneratedTxn) . jtxns

-- ---------------------------------------------------------------------------
-- Pure snippet validation (blocks directive injection)

-- | Validate that an isolated transaction text parses cleanly as a single transaction
-- without injecting any directives, includes, periodic rules, modifiers, or asserts.
validateSingleTxnSnippet :: Day -> T.Text -> IO (Either T.Text ())
validateSingleTxnSnippet today rawTxn = do
  if T.null (T.strip rawTxn)
    then pure (Left "No valid transaction found in the input text.")
    else do
      let opts = buildInputOpts today False defParseOptions
      res <- runExceptT $ parseAndFinaliseJournal (journalp opts) opts "snippet" (rawTxn <> "\n")
      case res of
        Left err -> pure (Left (T.pack err))
        Right j ->
          let hasDirective =
                not (null (jdeclaredaccounts j))
                || not (Map.null (jdeclaredcommodities j))
                || not (null (jdeclaredpayees j))
                || not (null (jdeclaredtags j))
                || not (null (jpricedirectives j))
                || not (null (jperiodictxns j))
                || not (null (jtxnmodifiers j))
                || not (null (jasserts j))
                || not (null (jparsealiases j))
                || any isDirectiveItem (jitems j)
              isDirectiveItem (JIDirective _)            = True
              isDirectiveItem (JINonExportedDirective _) = True
              isDirectiveItem (JIInclude _)              = True
              isDirectiveItem _                          = False
          in if hasDirective
               then pure (Left "Transaction input may not contain journal directives or includes.")
               else if length (jtxns j) /= 1
                 then pure (Left "Expected exactly one transaction.")
                 else pure (Right ())

-- ---------------------------------------------------------------------------
-- EOL-preserving splicing helpers

spliceTransaction :: T.Text -> Int -> Int -> T.Text -> Either String T.Text
spliceTransaction rawText startLine endLine newTxnText =
  let eol      = detectLineEnding rawText
      allLines = splitLinesClean rawText
      n        = length allLines
  in if startLine < 0 || startLine >= endLine || endLine > n
       then Left "transaction source lines are out of range"
       else
         let before   = take startLine allLines
             after    = drop endLine allLines
             newLines = splitLinesClean (T.stripEnd newTxnText)
         in Right (ensureTrailingNewlineWith eol (T.intercalate eol (before ++ newLines ++ after)))

deleteTxnsSpliced :: T.Text -> [(Int, Int)] -> Either String T.Text
deleteTxnsSpliced rawText spans =
  let eol      = detectLineEnding rawText
      allLines = splitLinesClean rawText
      n        = length allLines
      blankSet = IntSet.fromList [ i | (i, l) <- zip [0 ..] allLines, T.null (T.strip l) ]
      isHeader i = case drop i allLines of
                     (l:_) -> maybe False (isDigit . fst) (T.uncons l)
                     []    -> False
      ordered  = sortBy (comparing fst) spans
      overlaps = or (zipWith (\(_, e1) (s2, _) -> s2 < e1) ordered (drop 1 ordered))
      inRange (st, en) = st >= 0 && st < en && en <= n
      swallow (st, en) = (st, if IntSet.member en blankSet then en + 1 else en)
      dead     = IntSet.fromList (concat [ [st .. en' - 1] | sp <- ordered, let (st, en') = swallow sp ])
  in if not (all inRange ordered)              then Left "a transaction's source lines are out of range"
     else if overlaps                          then Left "selected transactions' source lines overlap"
     else if not (all (isHeader . fst) ordered) then Left "a transaction's source position doesn't match the file text"
     else Right (ensureTrailingNewlineWith eol (T.intercalate eol [ l | (i, l) <- zip [0 ..] allLines, not (IntSet.member i dead) ]))

appendTransaction :: Int -> T.Text -> T.Text -> T.Text
appendTransaction closeApplyCount rawText newTxnText =
  let eol = detectLineEnding rawText
      cleanNew = T.intercalate eol (splitLinesClean (T.stripEnd newTxnText))
      closeBlock =
        if closeApplyCount > 0
          then T.intercalate eol (replicate closeApplyCount "end apply account") <> eol <> eol
          else ""
  in if T.null (T.strip rawText)
       then ensureTrailingNewlineWith eol cleanNew
       else ensureTrailingNewlineWith eol (T.stripEnd rawText <> eol <> eol <> closeBlock <> cleanNew)

-- ---------------------------------------------------------------------------
-- In-memory included-file override map (keeps chained multi-file edits intact)

safeCanonicalize :: FilePath -> IO FilePath
safeCanonicalize fp = do
  res <- try (canonicalizePath fp) :: IO (Either SomeException FilePath)
  pure (either (const fp) id res)

-- | Build a @_fileoverrides@ map carrying every non-root file currently in @jfiles@,
-- optionally replacing one target file with updated text. This guarantees that sequential
-- edits across multiple included files (and subsequent root edits) preserve prior in-memory
-- edits even before the caller persists them back to the virtual filesystem.
buildFileOverrides :: FilePath -> Journal -> Maybe (FilePath, T.Text) -> IO (Map.Map FilePath T.Text)
buildFileOverrides rootPath journal mReplacement = do
  let rootClean   = cleanSourceName rootPath
      mNormTarget = fmap (cleanSourceName . fst) mReplacement
      nonRootFiles =
        [ (jfpath jf, jftext jf)
        | jf <- jfiles journal
        , cleanSourceName (jfpath jf) /= rootClean
        ]
      entries =
        [ (fp, case mReplacement of
                 Just (_, newTxt) | Just (cleanSourceName fp) == mNormTarget -> newTxt
                 _ -> txt)
        | (fp, txt) <- nonRootFiles
        ]
        ++ case mReplacement of
             Just (origPath, newTxt) -> [(origPath, newTxt)]
             Nothing                 -> []
  pairs <- concat <$> mapM (\(fp, txt) -> do
    canon <- safeCanonicalize fp
    let cleaned = cleanSourceName fp
    pure [(canon, txt), (fp, txt), ("/" ++ cleaned, txt), (cleaned, txt)]) entries
  pure (Map.fromList pairs)

-- ---------------------------------------------------------------------------
-- Option resolution for mutation calls

-- | Mutations preserve the handle's original ParseOptions (auto, aliases, ignoreAssertions, etc.)
-- while honoring the explicit legacy forecast flag ("1" / non-empty) or JSON options string.
resolveMutationOpts :: Day -> T.Text -> String -> Either String (ParseOptions, InputOpts)
resolveMutationOpts today storedOptsTxt callFlagOrJson = do
  base <- parseOptionsFrom (T.unpack storedOptsTxt)
  let trimmed = T.strip (T.pack callFlagOrJson)
  po <- if T.null trimmed
          then Right base
          else if T.head trimmed == '{'
            then parseOptionsFrom (T.unpack trimmed)
            else Right (base { poForecast = ForecastUnbounded })
  Right (po, buildInputOpts today True po)

onlyForJournals :: Int -> (HandleEntry -> IO [Pair]) -> IO [Pair]
onlyForJournals handle act = do
  mEntry <- lookupHandle handle
  case mEntry of
    Nothing -> pure invalidHandleError
    Just entry -> case heFormat entry of
      FormatJournal -> act entry
      FormatCsv ->
        pure (jsonError "This handle was imported from a CSV/delimited file, which is read-only. Export it as journal text and load as a journal to edit.")
      other ->
        pure (jsonError ("This is a " <> inputFormatName other
                         <> " file. Transaction edits only apply to journals; time files are edited as text."))

-- ---------------------------------------------------------------------------
-- balanceTransaction (append + validate + commit)

balanceTransactionImpl :: Int -> String -> String -> IO [Pair]
balanceTransactionImpl handle txnStr forecastOrOpts =
  onlyForJournals handle $ \(HandleEntry journal _ rootPath storedOpts) -> do
    let txnText = T.pack txnStr
    today <- currentLocalDay
    vRes <- validateSingleTxnSnippet today txnText
    case vRes of
      Left err -> pure (jsonError err)
      Right () ->
        case resolveMutationOpts today storedOpts forecastOrOpts of
          Left err -> pure (jsonError ("bad options: " <> T.pack err))
          Right (po, parseOpts0) -> do
            let openApplyDepth = length (jparseparentaccounts journal)
                closeCount = if poCloseApplyAccount po then openApplyDepth else 0
            if openApplyDepth > 0
              then warnIO $
                if closeCount > 0
                  then "Root journal had an unclosed 'apply account' directive; inserted 'end apply account' before appending transaction."
                  else "Root journal has an unclosed 'apply account' directive; appended transaction inherits that prefix."
              else pure ()
            overrides <- buildFileOverrides rootPath journal Nothing
            let parseOpts  = parseOpts0 { _fileoverrides = overrides }
                newRawText = appendTransaction closeCount (journalRawTextFor rootPath journal) txnText
            reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootPath newRawText
            case reparsed of
              Left err -> pure (jsonError (T.pack err))
              Right finalJ ->
                let beforeCount = length (realTxns journal)
                    afterReal   = realTxns finalJ
                in if length afterReal /= beforeCount + 1
                     then pure (jsonError "Expected exactly one transaction.")
                     else do
                       updateJournalHandle handle finalJ
                       pure ["ok" .= True, "data" .= showTransaction (last afterReal), "rawText" .= newRawText]

-- ---------------------------------------------------------------------------
-- previewTransaction (dry-run balance & format WITHOUT mutating handle)

previewTransactionImpl :: Int -> String -> String -> IO [Pair]
previewTransactionImpl handle txnStr forecastOrOpts =
  onlyForJournals handle $ \(HandleEntry journal _ rootPath storedOpts) -> do
    let txnText = T.pack txnStr
    today <- currentLocalDay
    vRes <- validateSingleTxnSnippet today txnText
    case vRes of
      Left err -> pure (jsonError err)
      Right () ->
        case resolveMutationOpts today storedOpts forecastOrOpts of
          Left err -> pure (jsonError ("bad options: " <> T.pack err))
          Right (po, parseOpts0) -> do
            let openApplyDepth = length (jparseparentaccounts journal)
                closeCount = if poCloseApplyAccount po then openApplyDepth else 0
            if openApplyDepth > 0
              then warnIO $
                if closeCount > 0
                  then "Root journal had an unclosed 'apply account' directive; inserted 'end apply account' before appending transaction."
                  else "Root journal has an unclosed 'apply account' directive; appended transaction inherits that prefix."
              else pure ()
            overrides <- buildFileOverrides rootPath journal Nothing
            let parseOpts  = parseOpts0 { _fileoverrides = overrides }
                newRawText = appendTransaction closeCount (journalRawTextFor rootPath journal) txnText
            reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootPath newRawText
            case reparsed of
              Left err -> pure (jsonError (T.pack err))
              Right finalJ ->
                let beforeCount = length (realTxns journal)
                    afterReal   = realTxns finalJ
                in if length afterReal /= beforeCount + 1
                     then pure (jsonError "Expected exactly one transaction.")
                     else
                       let balanced = last afterReal
                           rootClean = cleanSourceName rootPath
                           fileLinesMap = Map.singleton rootClean (splitLinesClean newRawText)
                       in pure
                            [ "ok"          .= True
                            , "data"        .= showTransaction balanced
                            , "transaction" .= formatRichTxn rootPath FormatJournal fileLinesMap (length (jtxns finalJ) - 1) balanced
                            ]

-- ---------------------------------------------------------------------------
-- updateTransaction (root file only) & updateTransactionInFile (root or included)

updateTransactionImpl :: Int -> Int -> String -> String -> IO [Pair]
updateTransactionImpl handle idx txnStr forecastOrOpts =
  onlyForJournals handle $ \(HandleEntry journal _ rootPath storedOpts) -> do
    let txns = jtxns journal
    if idx < 0 || idx >= length txns
      then pure (jsonError "Transaction index out of bounds")
      else do
        let oldTxn = txns !! idx
            rawTxnText = T.pack txnStr
        case mutationBlocker rootPath oldTxn of
          Just why -> pure (jsonError ("Can't edit this transaction: " <> why))
          Nothing -> do
            today <- currentLocalDay
            vRes <- validateSingleTxnSnippet today rawTxnText
            case vRes of
              Left err -> pure (jsonError err)
              Right () ->
                case resolveMutationOpts today storedOpts forecastOrOpts of
                  Left err -> pure (jsonError ("bad options: " <> T.pack err))
                  Right (_, parseOpts0) -> do
                    let (startLine, endLine) = txnLineSpan oldTxn
                    case spliceTransaction (journalRawTextFor rootPath journal) startLine endLine rawTxnText of
                      Left err -> pure (jsonError (T.pack err))
                      Right newRawText -> do
                        overrides <- buildFileOverrides rootPath journal Nothing
                        let parseOpts = parseOpts0 { _fileoverrides = overrides }
                        reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootPath newRawText
                        case reparsed of
                          Left err -> pure (jsonError (T.pack err))
                          Right finalJ ->
                            if length (realTxns finalJ) /= length (realTxns journal)
                              then pure (jsonError "Expected exactly one transaction.")
                              else do
                                updateJournalHandle handle finalJ
                                pure ["ok" .= True, "rawText" .= newRawText]

updateTransactionInFileImpl :: Int -> Int -> String -> String -> IO [Pair]
updateTransactionInFileImpl handle idx txnStr forecastOrOpts =
  onlyForJournals handle $ \(HandleEntry journal _ rootPath storedOpts) -> do
    let txns = jtxns journal
        rootClean = cleanSourceName rootPath
    if idx < 0 || idx >= length txns
      then pure (jsonError "Transaction index out of bounds")
      else do
        let oldTxn = txns !! idx
            rawTxnText = T.pack txnStr
            src = cleanSourceName (sourceName (fst (tsourcepos oldTxn)))
        if isGeneratedTxn oldTxn
          then pure (jsonError "Can't edit this transaction: it is a forecast transaction generated from a periodic rule, not stored in the file")
          else if src == rootClean
            then do
              res <- updateTransactionImpl handle idx txnStr forecastOrOpts
              pure (if any ((== "ok") . fst) res then res ++ ["file" .= T.pack rootClean] else res)
            else case journalFileText src journal of
              Nothing -> pure (jsonError ("Could not locate source text for included file \"" <> T.pack src <> "\""))
              Just (origPath, targetText) -> do
                today <- currentLocalDay
                vRes <- validateSingleTxnSnippet today rawTxnText
                case vRes of
                  Left err -> pure (jsonError err)
                  Right () ->
                    case resolveMutationOpts today storedOpts forecastOrOpts of
                      Left err -> pure (jsonError ("bad options: " <> T.pack err))
                      Right (_, parseOpts0) -> do
                        let (startLine, endLine) = txnLineSpan oldTxn
                        case spliceTransaction targetText startLine endLine rawTxnText of
                          Left err -> pure (jsonError (T.pack err))
                          Right newFileText -> do
                            overrides <- buildFileOverrides rootPath journal (Just (origPath, newFileText))
                            let parseOpts = parseOpts0 { _fileoverrides = overrides }
                            reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootPath (journalRawTextFor rootPath journal)
                            case reparsed of
                              Left err -> pure (jsonError (T.pack err))
                              Right finalJ ->
                                if length (realTxns finalJ) /= length (realTxns journal)
                                  then pure (jsonError "Expected exactly one transaction.")
                                  else do
                                    updateJournalHandle handle finalJ
                                    pure ["ok" .= True, "file" .= T.pack src, "rawText" .= newFileText]

-- ---------------------------------------------------------------------------
-- deleteTransaction (delegates to validated deleteTxnsSpliced) & batch delete

deleteTransactionImpl :: Int -> Int -> String -> IO [Pair]
deleteTransactionImpl handle idx forecastOrOpts =
  onlyForJournals handle $ \(HandleEntry journal _ rootPath storedOpts) -> do
    let txns = jtxns journal
    if idx < 0 || idx >= length txns
      then pure (jsonError "Transaction index out of bounds")
      else case mutationBlocker rootPath (txns !! idx) of
        Just why -> pure (jsonError ("Can't delete this transaction: " <> why))
        Nothing -> do
          let oldTxn = txns !! idx
              (startLine, endLine) = txnLineSpan oldTxn
          case deleteTxnsSpliced (journalRawTextFor rootPath journal) [(startLine, endLine)] of
            Left err -> pure (jsonError ("Couldn't delete transaction (nothing was saved): " <> T.pack err))
            Right newRawText -> do
              today <- currentLocalDay
              case resolveMutationOpts today storedOpts forecastOrOpts of
                Left err -> pure (jsonError ("bad options: " <> T.pack err))
                Right (_, parseOpts0) -> do
                  overrides <- buildFileOverrides rootPath journal Nothing
                  let parseOpts = parseOpts0 { _fileoverrides = overrides }
                  reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootPath newRawText
                  case reparsed of
                    Left err -> pure (jsonError ("Couldn't delete transaction (nothing was saved): " <> T.pack err))
                    Right finalJ ->
                      if length (realTxns finalJ) /= length (realTxns journal) - 1
                        then pure (jsonError "Unexpected transaction count after delete (nothing was saved).")
                        else do
                          updateJournalHandle handle finalJ
                          pure ["ok" .= True, "rawText" .= newRawText]

deleteTransactionsImpl :: Int -> String -> String -> IO [Pair]
deleteTransactionsImpl handle indicesJson forecastOrOpts =
  onlyForJournals handle $ \(HandleEntry journal _ rootPath storedOpts) ->
    case eitherDecodeStrict (TE.encodeUtf8 (T.pack indicesJson)) :: Either String [Int] of
      Left e -> pure (jsonError ("Bad transaction list: " <> T.pack e))
      Right requested -> do
        let idxs   = nub requested
            txnMap = Map.fromList (zip [0 :: Int ..] (jtxns journal))
            found  = [ (i, Map.lookup i txnMap) | i <- idxs ]
        if null idxs then pure (jsonError "No transactions were selected.")
        else if any (isNothing . snd) found then pure (jsonError "Transaction index out of bounds")
        else case [ (i, why) | (i, Just t) <- found, Just why <- [mutationBlocker rootPath t] ] of
          ((i, why) : _) -> pure (jsonError ("Can't delete transaction " <> T.pack (show (i + 1)) <> ": " <> why))
          [] -> do
            let spans = [ txnLineSpan t | (_, Just t) <- found ]
            case deleteTxnsSpliced (journalRawTextFor rootPath journal) spans of
              Left e -> pure (jsonError (T.pack e))
              Right newRawText -> do
                today <- currentLocalDay
                case resolveMutationOpts today storedOpts forecastOrOpts of
                  Left err -> pure (jsonError ("bad options: " <> T.pack err))
                  Right (_, parseOpts0) -> do
                    overrides <- buildFileOverrides rootPath journal Nothing
                    let parseOpts = parseOpts0 { _fileoverrides = overrides }
                    reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootPath newRawText
                    case reparsed of
                      Left err -> pure (jsonError ("The journal would not re-parse after deleting (nothing was saved): " <> T.pack err))
                      Right finalJ ->
                        if length (realTxns finalJ) /= length (realTxns journal) - length idxs
                          then pure (jsonError "Unexpected transaction count after delete (nothing was saved).")
                          else do
                            updateJournalHandle handle finalJ
                            pure ["ok" .= True, "rawText" .= newRawText, "deleted" .= length idxs]

deleteTransactionsInFileImpl :: Int -> String -> String -> IO [Pair]
deleteTransactionsInFileImpl handle indicesJson forecastOrOpts =
  onlyForJournals handle $ \(HandleEntry journal _ rootPath storedOpts) ->
    case eitherDecodeStrict (TE.encodeUtf8 (T.pack indicesJson)) :: Either String [Int] of
      Left e -> pure (jsonError ("Bad transaction list: " <> T.pack e))
      Right requested -> do
        let idxs   = nub requested
            rootClean = cleanSourceName rootPath
            txnMap = Map.fromList (zip [0 :: Int ..] (jtxns journal))
            found  = [ (i, Map.lookup i txnMap) | i <- idxs ]
        if null idxs then pure (jsonError "No transactions were selected.")
        else if any (isNothing . snd) found then pure (jsonError "Transaction index out of bounds")
        else if any (\(_, Just t) -> isGeneratedTxn t) found
          then pure (jsonError "Can't delete forecast transactions generated from periodic rules")
        else do
          let srcs = nub [ cleanSourceName (sourceName (fst (tsourcepos t))) | (_, Just t) <- found ]
          case srcs of
            [src] | src == rootClean -> do
              res <- deleteTransactionsImpl handle indicesJson forecastOrOpts
              pure (if any ((== "ok") . fst) res then res ++ ["file" .= T.pack rootClean] else res)
            [src] ->
              case journalFileText src journal of
                Nothing -> pure (jsonError ("Could not locate source text for included file \"" <> T.pack src <> "\""))
                Just (origPath, targetText) -> do
                  let spans = [ txnLineSpan t | (_, Just t) <- found ]
                  case deleteTxnsSpliced targetText spans of
                    Left e -> pure (jsonError (T.pack e))
                    Right newFileText -> do
                      today <- currentLocalDay
                      case resolveMutationOpts today storedOpts forecastOrOpts of
                        Left err -> pure (jsonError ("bad options: " <> T.pack err))
                        Right (_, parseOpts0) -> do
                          overrides <- buildFileOverrides rootPath journal (Just (origPath, newFileText))
                          let parseOpts = parseOpts0 { _fileoverrides = overrides }
                          reparsed <- runExceptT $ parseAndFinaliseJournal (journalp parseOpts) parseOpts rootPath (journalRawTextFor rootPath journal)
                          case reparsed of
                            Left err -> pure (jsonError ("The journal would not re-parse after deleting (nothing was saved): " <> T.pack err))
                            Right finalJ ->
                              if length (realTxns finalJ) /= length (realTxns journal) - length idxs
                                then pure (jsonError "Unexpected transaction count after delete (nothing was saved).")
                                else do
                                  updateJournalHandle handle finalJ
                                  pure ["ok" .= True, "file" .= T.pack src, "rawText" .= newFileText, "deleted" .= length idxs]
            _ -> pure (jsonError "All selected transactions in deleteTransactionsInFile must belong to the same source file")
