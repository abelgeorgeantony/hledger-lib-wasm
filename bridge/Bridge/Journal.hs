{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Bridge.Journal
  ( isGeneratedTxn
  , isModifiedTxn
  , isGeneratedPosting
  , txnLineSpan
  , mutationBlocker
  , txnSourceText
  , formatRichTxn
  , formatRichPosting
  , getJournalJSONImpl
  , getDirectivesImpl
  , parseCsvPreviewImpl
  , formatTransactionImpl
  ) where

import Control.Monad.State.Strict (evalStateT)
import Data.Aeson (FromJSON(..), Value(..), eitherDecodeStrict, object, toJSON, withObject, (.:), (.:?), (.!=), (.=))
import Data.Aeson.Types (Pair)
import qualified Data.ByteString.Lazy as BL
import Data.Char (isDigit, ord, toLower)
import qualified Data.Csv as Csv
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isNothing)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Calendar (Day)
import qualified Data.Vector as V
import System.FilePath (takeExtension)
import Text.Megaparsec.Pos (SourcePos(..), mkPos, unPos)

import Hledger.Data.AccountType (accountTypeName)
import Hledger.Data.Amount
  ( amounts, mixed, nullmixedamt, showMixedAmount
  )
import Hledger.Data.Journal (journalAccountType, nulljournal)
import Hledger.Data.Errors ()
import Hledger.Data.Posting
  ( generatedPostingTagName, generatedTransactionTagName
  , modifiedTransactionTagName, nullposting, postingHasTag
  )
import Hledger.Data.Transaction
  ( nulltransaction, showTransaction, transactionNote, transactionPayee
  )
import Hledger.Data.Types
  ( AccountAlias(..), AccountDeclarationInfo(..), Amount, AssertDirective(..)
  , AssertQuantifier(..), BalanceAssertion(..), Commodity(..), Journal(..)
  , JournalFile(..), JournalItem(..), PayeeDeclarationInfo(..)
  , PeriodicTransaction(..), Posting(..), PostingRealness(..), Status(..)
  , TMPostingRule(..), TagDeclarationInfo(..), Transaction(..)
  , TransactionModifier(..)
  )
import Hledger.Read.Common (amountp)
import Hledger.Read.RulesReader (parseBalanceAssertionType)
import Hledger.Utils.Regex (reString)
import Hledger.Write.Ledger (showTransactionLedger)
import qualified Text.Megaparsec as MP

import Bridge.Options (parseDayText)
import Bridge.Types
  ( HandleEntry(..), InputFormat(..), cleanSourceName, inputFormatName
  , invalidHandleError, journalRawTextFor, jsonError, lookupHandle
  , splitLinesClean
  )

-- ---------------------------------------------------------------------------
-- Transaction classification & source spans

isGeneratedTxn :: Transaction -> Bool
isGeneratedTxn t = any ((== generatedTransactionTagName) . fst) (ttags t)

isModifiedTxn :: Transaction -> Bool
isModifiedTxn t = any ((== modifiedTransactionTagName) . fst) (ttags t)

isGeneratedPosting :: Posting -> Bool
isGeneratedPosting = postingHasTag generatedPostingTagName

-- | 0-based [startLine, endLine) span a transaction occupies in its source text.
txnLineSpan :: Transaction -> (Int, Int)
txnLineSpan t =
  let (startPos, endPos) = tsourcepos t
      startL = unPos (sourceLine startPos) - 1
      endL   = if unPos (sourceColumn endPos) > 1
                 then unPos (sourceLine endPos)
                 else unPos (sourceLine endPos) - 1
  in (startL, endL)

-- | 1-based inclusive sourceSpan JSON object (or Nothing for generated txns).
txnSourceSpanJson :: Transaction -> Value
txnSourceSpanJson t
  | isGeneratedTxn t = Null
  | otherwise =
      let (st0, en0) = txnLineSpan t
      in if st0 < 0 || en0 <= st0
           then Null
           else object ["startLine" .= (st0 + 1), "endLine" .= en0]

sourcePosJson :: SourcePos -> Value
sourcePosJson (SourcePos fp l c)
  | null fp   = Null
  | otherwise = object
      [ "file"   .= cleanSourceName fp
      , "line"   .= unPos l
      , "column" .= unPos c
      ]

sourcePosSpanJson :: (SourcePos, SourcePos) -> Value
sourcePosSpanJson (sp, ep)
  | null (sourceName sp) = Null
  | otherwise =
      let st = unPos (sourceLine sp)
          en = if unPos (sourceColumn ep) > 1
                 then unPos (sourceLine ep)
                 else max st (unPos (sourceLine ep) - 1)
      in object
           [ "file"      .= cleanSourceName (sourceName sp)
           , "startLine" .= st
           , "endLine"   .= en
           ]

statusName :: Status -> T.Text
statusName Unmarked = "Unmarked"
statusName Pending  = "Pending"
statusName Cleared  = "Cleared"

realnessName :: PostingRealness -> T.Text
realnessName RealPosting            = "RealPosting"
realnessName VirtualPosting         = "VirtualPosting"
realnessName BalancedVirtualPosting = "BalancedVirtualPosting"

-- | Why this transaction cannot be spliced into the root text directly.
mutationBlocker :: FilePath -> Transaction -> Maybe T.Text
mutationBlocker rootPath t
  | isGeneratedTxn t =
      Just "it is a forecast transaction generated from a periodic rule, not stored in the file"
  | src /= rootClean =
      Just ("it comes from the included file \"" <> T.pack src <> "\" - edit that file instead")
  | otherwise = Nothing
  where
    rootClean = cleanSourceName rootPath
    src = cleanSourceName (sourceName (fst (tsourcepos t)))

isJournalLikePath :: FilePath -> Bool
isJournalLikePath fp =
  map toLower (takeExtension fp) `elem` ["", ".journal", ".hledger", ".ledger", ".j"]

-- | Extract a transaction's verbatim source lines from its source file (clean LF, no stray '\r'),
-- falling back to 'showTransaction' for generated/CSV/non-journal transactions.
txnSourceText :: FilePath -> InputFormat -> Map.Map FilePath [T.Text] -> Transaction -> T.Text
txnSourceText rootPath fmt fileLinesMap t
  | fmt == FormatJournal
  , not (isGeneratedTxn t)
  , let rootClean = cleanSourceName rootPath
        src = cleanSourceName (sourceName (fst (tsourcepos t)))
        (st, en) = txnLineSpan t
  , src == rootClean || isJournalLikePath src
  , Just srcLines <- Map.lookup src fileLinesMap
  , st >= 0 && st < en && en <= length srcLines
  , let slice = take (en - st) (drop st srcLines)
  , src == rootClean || case slice of { (l:_) -> maybe False (isDigit . fst) (T.uncons l); [] -> False }
  = T.intercalate "\n" slice
  | otherwise
  = showTransaction t

-- ---------------------------------------------------------------------------
-- Rich transaction & posting JSON

formatRichPosting :: Posting -> Value
formatRichPosting p = object
  [ "account"          .= paccount p
  , "amount"           .= showMixedAmount (pamount p)
  , "amounts"          .= toJSON (amounts (pamount p))
  , "tags"             .= ptags p
  , "status"           .= statusName (pstatus p)
  , "date"             .= pdate p
  , "date2"            .= pdate2 p
  , "realness"         .= realnessName (preal p)
  , "comment"          .= pcomment p
  , "balanceAssertion" .= fmap formatAssertion (pbalanceassertion p)
  , "isGenerated"      .= isGeneratedPosting p
  ]
  where
    formatAssertion ba = object
      [ "amount"    .= toJSON (baamount ba)
      , "inclusive" .= bainclusive ba
      , "total"     .= batotal ba
      , "line"      .= unPos (sourceLine (baposition ba))
      ]

formatRichTxn :: FilePath -> InputFormat -> Map.Map FilePath [T.Text] -> Int -> Transaction -> Value
formatRichTxn rootPath fmt fileLinesMap idx t = object
  [ "id"            .= idx
  , "date"          .= tdate t
  , "date2"         .= tdate2 t
  , "status"        .= statusName (tstatus t)
  , "code"          .= tcode t
  , "description"   .= tdescription t
  , "payee"         .= transactionPayee t
  , "note"          .= transactionNote t
  , "comment"       .= tcomment t
  , "tags"          .= ttags t
  , "isGenerated"   .= isGeneratedTxn t
  , "isModified"    .= isModifiedTxn t
  , "sourceSpan"    .= txnSourceSpanJson t
  , "postings"      .= map formatRichPosting (tpostings t)
  , "rawText"       .= txnSourceText rootPath fmt fileLinesMap t
  , "source"        .= cleanSourceName (sourceName (fst (tsourcepos t)))
  , "editable"      .= (fmt == FormatJournal && isNothing (mutationBlocker rootPath t))
  , "blockedReason" .= (case fmt of
                          FormatJournal -> mutationBlocker rootPath t
                          FormatCsv     -> Just "it was imported from a CSV/delimited file, which is read-only; export it as journal text to edit"
                          _             -> Just ("it comes from a " <> inputFormatName fmt <> " file, which is edited as text"))
  ]

getJournalJSONImpl :: Int -> IO [Pair]
getJournalJSONImpl handle = do
  mEntry <- lookupHandle handle
  case mEntry of
    Nothing -> pure invalidHandleError
    Just (HandleEntry journal fmt rootPath _) -> do
      let rootClean = cleanSourceName rootPath
          fileLinesMap =
            Map.insertWith (\_ old -> old) rootClean (splitLinesClean (journalRawTextFor rootPath journal))
              (Map.fromList [ (cleanSourceName (jfpath jf), splitLinesClean (jftext jf)) | jf <- jfiles journal ])
          uiTxns    = zipWith (formatRichTxn rootPath fmt fileLinesMap) [0..] (jtxns journal)
      pure ["ok" .= True, "format" .= inputFormatName fmt, "data" .= uiTxns]

-- ---------------------------------------------------------------------------
-- Directives & Top-Level Journal Structure (jitems)

getDirectivesImpl :: Int -> IO [Pair]
getDirectivesImpl handle = do
  mEntry <- lookupHandle handle
  case mEntry of
    Nothing -> pure invalidHandleError
    Just (HandleEntry j _ _ _) ->
      let accts =
            [ object
                [ "account"          .= acct
                , "type"             .= fmap accountTypeName (journalAccountType j acct)
                , "tags"             .= aditags info
                , "comment"          .= adicomment info
                , "declarationOrder" .= adideclarationorder info
                , "sourcePos"        .= sourcePosJson (adisourcepos info)
                ]
            | (acct, info) <- jdeclaredaccounts j
            ]
          comms =
            [ object
                [ "symbol"    .= csymbol c
                , "format"    .= toJSON (cformat c)
                , "comment"   .= ccomment c
                , "tags"      .= ctags c
                , "aliases"   .= [ object ["amount" .= toJSON amt, "sourcePos" .= sourcePosJson pos]
                                 | (amt, pos) <- caliases c ]
                , "sourcePos" .= sourcePosJson (csourcepos c)
                ]
            | (_, c) <- Map.toAscList (jdeclaredcommodities j)
            ]
          payees =
            [ object
                [ "payee"   .= p
                , "comment" .= pdicomment info
                , "tags"    .= pditags info
                ]
            | (p, info) <- jdeclaredpayees j
            ]
          tags =
            [ object
                [ "tag"     .= t
                , "comment" .= tdicomment info
                ]
            | (t, info) <- jdeclaredtags j
            ]
          periodicTxns =
            [ object
                [ "periodExpr"  .= ptperiodexpr pt
                , "interval"    .= toJSON (ptinterval pt)
                , "span"        .= toJSON (ptspan pt)
                , "status"      .= statusName (ptstatus pt)
                , "code"        .= ptcode pt
                , "description" .= ptdescription pt
                , "comment"     .= ptcomment pt
                , "tags"        .= pttags pt
                , "postings"    .= map formatRichPosting (ptpostings pt)
                , "sourceSpan"  .= sourcePosSpanJson (ptsourcepos pt)
                ]
            | pt <- jperiodictxns j
            ]
          modifiers =
            [ object
                [ "query"        .= tmquerytxt tm
                , "postingRules" .=
                    [ object
                        [ "posting"      .= formatRichPosting (tmprPosting r)
                        , "isMultiplier" .= tmprIsMultiplier r
                        ]
                    | r <- tmpostingrules tm ]
                ]
            | tm <- jtxnmodifiers j
            ]
          asserts =
            [ object
                [ "quantifier" .= case adQuantifier ad of { AssertNone -> ("none" :: T.Text); AssertSome -> "some" }
                , "periodText" .= adPeriodText ad
                , "queryText"  .= adQueryText ad
                , "sourceText" .= adSourceText ad
                , "sourcePos"  .= sourcePosJson (adSourcePos ad)
                ]
            | ad <- jasserts j
            ]
          aliases =
            [ case al of
                BasicAlias old new -> object ["kind" .= ("basic" :: T.Text), "from" .= old, "to" .= new]
                RegexAlias re repl -> object ["kind" .= ("regex" :: T.Text), "pattern" .= reString re, "replacement" .= repl]
            | al <- jparsealiases j ++ jparseoptaliases j
            ]
          includes = [ txt | JIInclude txt <- jitems j ]
          files =
            [ object
                [ "path"  .= cleanSourceName (jfpath jf)
                , "depth" .= jfdepth jf
                ]
            | jf <- jfiles j
            ]
          auxFiles =
            [ object
                [ "path"     .= cleanSourceName f
                , "includes" .= map cleanSourceName incs
                ]
            | (f, incs) <- jauxfiles j
            ]
          items = map formatItem (jitems j)
          formatItem (JITransaction pos)         = object ["kind" .= ("transaction" :: T.Text), "sourcePos" .= sourcePosJson pos]
          formatItem (JIComment txt)             = object ["kind" .= ("comment" :: T.Text), "text" .= txt]
          formatItem (JICommentBlock txt)        = object ["kind" .= ("commentBlock" :: T.Text), "text" .= txt]
          formatItem (JIDirective txt)           = object ["kind" .= ("directive" :: T.Text), "text" .= txt]
          formatItem (JINonExportedDirective tx) = object ["kind" .= ("nonExportedDirective" :: T.Text), "text" .= tx]
          formatItem (JIInclude txt)             = object ["kind" .= ("include" :: T.Text), "text" .= txt]
          formatItem JIBlank                     = object ["kind" .= ("blank" :: T.Text)]
      in pure
           [ "ok" .= True
           , "data" .= object
               [ "accounts"             .= accts
               , "commodities"          .= comms
               , "payees"               .= payees
               , "tags"                 .= tags
               , "periodicTransactions" .= periodicTxns
               , "transactionModifiers" .= modifiers
               , "asserts"              .= asserts
               , "aliases"              .= aliases
               , "includes"             .= includes
               , "files"                .= files
               , "auxFiles"             .= auxFiles
               , "items"                .= items
               ]
           ]

-- ---------------------------------------------------------------------------
-- Cassava CSV/TSV/SSV Preview

parseCsvPreviewImpl :: String -> String -> IO [Pair]
parseCsvPreviewImpl csvStr sepStr =
  let sepChar = case T.toLower (T.strip (T.pack sepStr)) of
        ""      -> Right ','
        "csv"   -> Right ','
        "tsv"   -> Right '\t'
        "tab"   -> Right '\t'
        "ssv"   -> Right ';'
        "space" -> Right ' '
        s -> case T.unpack s of
               [c] -> Right c
               _   -> Left "separator must be a single character, \"csv\", \"tsv\", \"ssv\", \"tab\", or \"space\""
  in case sepChar of
       Left err -> pure (jsonError (T.pack err))
       Right c ->
         let decOpts = Csv.defaultDecodeOptions { Csv.decDelimiter = fromIntegral (ord c) }
             bs = BL.fromStrict (TE.encodeUtf8 (T.pack csvStr))
         in case Csv.decodeWith decOpts Csv.NoHeader bs :: Either String (V.Vector (V.Vector T.Text)) of
              Left err -> pure (jsonError (T.pack err))
              Right vec ->
                let allRows = map V.toList (V.toList vec)
                    hdrs = case allRows of { (r:_) -> r; [] -> [] }
                    maxCols = maximum (0 : map length allRows)
                in pure
                     [ "ok"   .= True
                     , "data" .= object
                         [ "separator"   .= T.singleton c
                         , "headers"     .= hdrs
                         , "rows"        .= allRows
                         , "rowCount"    .= length allRows
                         , "columnCount" .= maxCols
                         ]
                     ]

-- ---------------------------------------------------------------------------
-- Structured Transaction Formatter (formatTransaction)

data PostingInput = PostingInput
  { piAccount   :: T.Text
  , piAmount    :: Maybe T.Text
  , piStatus    :: Maybe T.Text
  , piComment   :: Maybe T.Text
  , piRealness  :: Maybe T.Text
  , piAssertion :: Maybe AssertionInput
  }

data AssertionInput = AssertionInput
  { aiAmount    :: T.Text
  , aiType      :: Maybe T.Text   -- "=", "==", "=*", "==*"
  , aiInclusive :: Maybe Bool
  , aiTotal     :: Maybe Bool
  }

instance FromJSON AssertionInput where
  parseJSON = withObject "AssertionInput" $ \o -> AssertionInput
    <$> o .:  "amount"
    <*> o .:? "type"
    <*> o .:? "inclusive"
    <*> o .:? "total"

instance FromJSON PostingInput where
  parseJSON = withObject "PostingInput" $ \o -> PostingInput
    <$> o .:  "account"
    <*> o .:? "amount"
    <*> o .:? "status"
    <*> o .:? "comment"
    <*> o .:? "realness"
    <*> o .:? "balanceAssertion"

data TxnInput = TxnInput
  { tiDate        :: T.Text
  , tiDate2       :: Maybe T.Text
  , tiStatus      :: Maybe T.Text
  , tiCode        :: Maybe T.Text
  , tiDescription :: Maybe T.Text
  , tiPayee       :: Maybe T.Text
  , tiNote        :: Maybe T.Text
  , tiComment     :: Maybe T.Text
  , tiPostings    :: [PostingInput]
  , tiFormat      :: Maybe T.Text   -- "journal" (default) | "ledger"
  }

instance FromJSON TxnInput where
  parseJSON = withObject "TxnInput" $ \o -> TxnInput
    <$> o .:  "date"
    <*> o .:? "date2"
    <*> o .:? "status"
    <*> o .:? "code"
    <*> o .:? "description"
    <*> o .:? "payee"
    <*> o .:? "note"
    <*> o .:? "comment"
    <*> o .:? "postings" .!= []
    <*> o .:? "format"

parseStatusInput :: Maybe T.Text -> Either String Status
parseStatusInput Nothing = Right Unmarked
parseStatusInput (Just t) = case T.toLower (T.strip t) of
  ""         -> Right Unmarked
  "unmarked" -> Right Unmarked
  "pending"  -> Right Pending
  "!"        -> Right Pending
  "cleared"  -> Right Cleared
  "*"        -> Right Cleared
  other      -> Left ("invalid status: " ++ T.unpack other)

parseRealnessInput :: Maybe T.Text -> Either String PostingRealness
parseRealnessInput Nothing = Right RealPosting
parseRealnessInput (Just t) = case T.toLower (T.strip t) of
  ""                       -> Right RealPosting
  "real"                   -> Right RealPosting
  "realposting"            -> Right RealPosting
  "virtual"                -> Right VirtualPosting
  "virtualposting"         -> Right VirtualPosting
  "balancedvirtual"        -> Right BalancedVirtualPosting
  "balancedvirtualposting" -> Right BalancedVirtualPosting
  other                    -> Left ("invalid realness: " ++ T.unpack other)

parseSingleAmount :: T.Text -> Either String Amount
parseSingleAmount raw =
  case MP.parse (evalStateT (amountp <* MP.eof) nulljournal) "amount" (T.strip raw) of
    Left err -> Left ("invalid amount \"" ++ T.unpack raw ++ "\": " ++ MP.errorBundlePretty err)
    Right a  -> Right a

formatTransactionImpl :: String -> IO [Pair]
formatTransactionImpl txnJsonStr =
  case eitherDecodeStrict (TE.encodeUtf8 (T.pack txnJsonStr)) :: Either String TxnInput of
    Left err -> pure (jsonError ("invalid transaction JSON: " <> T.pack err))
    Right ti ->
      case buildTxn ti of
        Left err -> pure (jsonError (T.pack err))
        Right txn ->
          let fmt = T.toLower (T.strip (fromMaybe "journal" (tiFormat ti)))
              rendered = case fmt of
                "ledger" -> showTransactionLedger txn
                _        -> showTransaction txn
          in pure ["ok" .= True, "data" .= rendered]
  where
    buildTxn ti = do
      d1 <- maybe (Left ("invalid date: " ++ T.unpack (tiDate ti))) Right (parseDayText (tiDate ti))
      d2 <- case tiDate2 ti of
        Nothing -> Right Nothing
        Just s | T.null (T.strip s) -> Right Nothing
        Just s  -> maybe (Left ("invalid date2: " ++ T.unpack s)) (Right . Just) (parseDayText s)
      st <- parseStatusInput (tiStatus ti)
      let desc = case tiDescription ti of
            Just d  -> d
            Nothing -> case (tiPayee ti, tiNote ti) of
              (Just p, Just n) | not (T.null n) -> p <> " | " <> n
              (Just p, _)                       -> p
              (Nothing, Just n)                 -> n
              _                                 -> ""
      ps <- traverse buildPosting (tiPostings ti)
      pure nulltransaction
        { tdate        = d1
        , tdate2       = d2
        , tstatus      = st
        , tcode        = fromMaybe "" (tiCode ti)
        , tdescription = desc
        , tcomment     = fromMaybe "" (tiComment ti)
        , tpostings    = ps
        }

    buildPosting pi' = do
      st <- parseStatusInput (piStatus pi')
      rl <- parseRealnessInput (piRealness pi')
      ma <- case piAmount pi' of
        Nothing -> Right nullmixedamt
        Just s | T.null (T.strip s) -> Right nullmixedamt
        Just s -> (\a -> mixed [a]) <$> parseSingleAmount s
      mBa <- case piAssertion pi' of
        Nothing -> Right Nothing
        Just ai -> do
          amt <- parseSingleAmount (aiAmount ai)
          let (tot0, incl0) = case aiType ai >>= parseBalanceAssertionType . T.unpack of
                Just pair -> pair
                Nothing   -> (fromMaybe False (aiTotal ai), fromMaybe False (aiInclusive ai))
          pure $ Just BalanceAssertion
            { baamount    = amt
            , batotal     = tot0
            , bainclusive = incl0
            , baposition  = SourcePos "" (mkPos 1) (mkPos 1)
            }
      pure nullposting
        { paccount          = T.strip (piAccount pi')
        , pamount           = ma
        , pstatus           = st
        , pcomment          = fromMaybe "" (piComment pi')
        , preal             = rl
        , pbalanceassertion = mBa
        }
