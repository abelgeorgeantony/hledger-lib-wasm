{-# LANGUAGE OverloadedStrings #-}
module Bridge.Options
  ( ForecastSpec(..)
  , ParseOptions(..)
  , defParseOptions
  , parseOptionsFrom
  , resolveRootFilePath
  , buildInputOpts
  , DeclarablesMode(..)
  , SvgOptsJson(..)
  , ReportOptionsJson(..)
  , defReportOptionsJson
  , parseReportOptionsFrom
  , tokenizeQuery
  , buildReportSpec
  , parseDayText
  , parseSepFormat
  ) where

import Control.Applicative ((<|>))
import Data.Aeson (FromJSON(..), Value(..), eitherDecodeStrict, withObject, withText, (.:), (.:?), (.!=))
import Data.Aeson.Types (Parser)
import Data.List (intercalate)
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Calendar (Day)
import Data.Time.Format (defaultTimeLocale, parseTimeM)

import Hledger.Data.Balancing (BalancingOpts(..))
import Hledger.Data.Dates (parsePeriodExpr)
import Hledger.Data.Period (dateSpanAsPeriod)
import Hledger.Data.Types
  ( DateSpan(..), EFDay(..), Interval(..), Period(..), SepFormat(..), Status(..)
  , DepthSpec(..)
  )
import Hledger.Data.Valuation (ConversionOp(..), ValuationType(..))
import Hledger.Query (parseDepthSpec)
import Hledger.Read.InputOptions (InputOpts(..), definputopts)
import Hledger.Reports.ReportOptions
  ( AccountListMode(..), BalanceAccumulation(..), BalanceCalculation(..)
  , ReportOpts(..), ReportSpec(..), defreportopts, reportOptsToSpec
  )
import Hledger.Utils.String (wordsEither)

-- ---------------------------------------------------------------------------
-- ParseOptions (InputOpts JSON mapping)

data ForecastSpec
  = ForecastOff
  | ForecastUnbounded
  | ForecastBounded (Maybe Day) (Maybe Day)
  deriving (Eq, Show)

instance FromJSON ForecastSpec where
  parseJSON (Bool False) = pure ForecastOff
  parseJSON (Bool True)  = pure ForecastUnbounded
  parseJSON Null         = pure ForecastOff
  parseJSON v@(Object _) = withObject "forecast" (\o -> do
    mFrom <- o .:? "from" >>= traverse parseDayParser
    mTo   <- o .:? "to"   >>= traverse parseDayParser
    pure (ForecastBounded mFrom mTo)) v
  parseJSON _ = fail "forecast must be a boolean or { from?, to? } object"

data ParseOptions = ParseOptions
  { poForecast          :: ForecastSpec
  , poAuto              :: Bool
  , poStrict            :: Bool
  , poIgnoreAssertions  :: Bool
  , poInferCosts        :: Bool
  , poInferEquity       :: Bool
  , poInferMarketPrices :: Bool
  , poAliases           :: [String]
  , poPivot             :: String
  , poToday             :: Maybe Day
  , poFormat            :: Maybe T.Text   -- for CSV/TSV/SSV
  , poSeparator         :: Maybe Char     -- optional explicit delimiter
  , poCloseApplyAccount :: Bool           -- auto-close unclosed apply account blocks on append
  , poFilePath          :: Maybe T.Text   -- optional virtual root path (e.g. "2025/2025.journal")
  } deriving (Eq, Show)

defParseOptions :: ParseOptions
defParseOptions = ParseOptions
  { poForecast          = ForecastOff
  , poAuto              = False
  , poStrict            = False
  , poIgnoreAssertions  = True
  , poInferCosts        = False
  , poInferEquity       = False
  , poInferMarketPrices = False
  , poAliases           = []
  , poPivot             = ""
  , poToday             = Nothing
  , poFormat            = Nothing
  , poSeparator         = Nothing
  , poCloseApplyAccount = True
  , poFilePath          = Nothing
  }

instance FromJSON ParseOptions where
  parseJSON = withObject "ParseOptions" $ \o -> do
    fc  <- o .:? "forecast"          .!= ForecastOff
    au  <- o .:? "auto"              .!= False
    st  <- o .:? "strict"            .!= False
    ia  <- o .:? "ignoreAssertions"  .!= True
    ic  <- o .:? "inferCosts"        .!= False
    ie  <- o .:? "inferEquity"       .!= False
    imp <- o .:? "inferMarketPrices" .!= False
    als <- o .:? "aliases"           .!= []
    piv <- o .:? "pivot"             .!= ""
    tod <- o .:? "today"             >>= traverse parseDayParser
    fmt <- o .:? "format"
    sep <- o .:? "separator"         >>= traverse parseSepChar
    caa <- o .:? "closeApplyAccount" .!= True
    fp  <- o .:? "filePath"
    pure ParseOptions
      { poForecast          = fc
      , poAuto              = au
      , poStrict            = st
      , poIgnoreAssertions  = ia
      , poInferCosts        = ic
      , poInferEquity       = ie
      , poInferMarketPrices = imp
      , poAliases           = als
      , poPivot             = piv
      , poToday             = tod
      , poFormat            = fmt
      , poSeparator         = sep
      , poCloseApplyAccount = caa
      , poFilePath          = fp
      }

-- | Validate and normalize an optional virtual root filePath for parsing.
-- When omitted or blank, returns "input" (preserving legacy behavior).
-- When provided (e.g. "2025/2025.journal"), returns an absolute VFS path
-- ("/2025/2025.journal") so hledger resolves relative includes against its folder.
resolveRootFilePath :: Maybe T.Text -> Either String FilePath
resolveRootFilePath Nothing = Right "input"
resolveRootFilePath (Just raw)
  | T.null (T.strip raw) = Right "input"
  | '\0' `elem` T.unpack raw = Left "invalid filePath: NUL byte is not allowed"
  | otherwise =
      let normalized = map (\c -> if c == '\\' then '/' else c) (T.unpack (T.strip raw))
          splitSlash [] = []
          splitSlash xs =
            let (seg, rest) = break (== '/') xs
            in seg : case rest of
                       []     -> []
                       (_:ys) -> splitSlash ys
          parts = filter (\p -> not (null p) && p /= ".") (splitSlash normalized)
      in if any (== "..") parts
           then Left "invalid filePath: parent traversal \"..\" is not allowed"
         else if null parts
           then Left "invalid filePath: path must name a file"
         else Right ("/" ++ intercalate "/" parts)

parseSepChar :: T.Text -> Parser Char
parseSepChar t = case T.toLower (T.strip t) of
  "tab"   -> pure '\t'
  "space" -> pure ' '
  s -> case T.unpack s of
    [c] -> pure c
    _   -> fail "separator must be a single character, \"tab\", or \"space\""

parseSepFormat :: Maybe T.Text -> Either String (Maybe SepFormat)
parseSepFormat Nothing = Right Nothing
parseSepFormat (Just t) = case T.toLower (T.strip t) of
  "csv" -> Right (Just Csv)
  "tsv" -> Right (Just Tsv)
  "ssv" -> Right (Just Ssv)
  other -> Left ("unsupported CSV format \"" ++ T.unpack other ++ "\" (expected csv, tsv, or ssv)")

parseOptionsFrom :: String -> Either String ParseOptions
parseOptionsFrom "" = Right defParseOptions
parseOptionsFrom s  = eitherDecodeStrict (TE.encodeUtf8 (T.pack s))

buildInputOpts :: Day -> Bool -> ParseOptions -> InputOpts
buildInputOpts defaultToday allowForecast po =
  let today = fromMaybe defaultToday (poToday po)
      mForecast =
        if not allowForecast then Nothing
        else case poForecast po of
          ForecastOff           -> Nothing
          ForecastUnbounded     -> Just (DateSpan Nothing Nothing)
          ForecastBounded mf mt -> Just (DateSpan (fmap Exact mf) (fmap Exact mt))
  in definputopts
    { balancingopts_ = (balancingopts_ definputopts) { ignore_assertions_ = poIgnoreAssertions po }
    , forecast_      = mForecast
    , auto_          = poAuto po
    , strict_        = poStrict po
    , infer_costs_   = poInferCosts po
    , infer_equity_  = poInferEquity po
    , aliases_       = poAliases po
    , pivot_         = poPivot po
    , _ioDay         = today
    }

-- ---------------------------------------------------------------------------
-- ReportOptionsJson (ReportOpts + report-specific JSON mapping)

data DeclarablesMode
  = DeclAll
  | DeclUsed
  | DeclDeclared
  | DeclUndeclared
  | DeclUnused
  deriving (Eq, Show)

instance FromJSON DeclarablesMode where
  parseJSON = withText "DeclarablesMode" $ \t -> case T.toLower (T.strip t) of
    "all"        -> pure DeclAll
    "used"       -> pure DeclUsed
    "declared"   -> pure DeclDeclared
    "undeclared" -> pure DeclUndeclared
    "unused"     -> pure DeclUnused
    other        -> fail ("invalid declarables mode: " ++ T.unpack other)

data SvgOptsJson = SvgOptsJson
  { svgOptStyles     :: Maybe Bool
  , svgOptDark       :: Maybe Bool
  , svgOptWidth      :: Maybe Double
  , svgOptPlotHeight :: Maybe Double
  , svgOptDateScale  :: Maybe Bool
  , svgOptIds        :: Maybe T.Text
  } deriving (Eq, Show)

instance FromJSON SvgOptsJson where
  parseJSON = withObject "SvgOptions" $ \o -> SvgOptsJson
    <$> o .:? "styles"
    <*> o .:? "dark"
    <*> o .:? "width"
    <*> o .:? "plotHeight"
    <*> o .:? "dateScale"
    <*> o .:? "ids"

data ValueSpecJson
  = ValThen (Maybe T.Text)
  | ValEnd  (Maybe T.Text)
  | ValNow  (Maybe T.Text)
  | ValDate Day (Maybe T.Text)
  deriving (Eq, Show)

instance FromJSON ValueSpecJson where
  parseJSON (String t) = parseValueString t Nothing
  parseJSON v@(Object _) = withObject "value" (\o -> do
    mDate <- o .:? "date"     >>= traverse parseDayParser
    mType <- o .:? "type"
    mCur  <- o .:? "currency"
    case (mType, mDate) of
      (Just ty, _)      -> parseValueString ty mCur
      (Nothing, Just d) -> pure (ValDate d mCur)
      (Nothing, Nothing) -> fail "value object must specify \"type\" or \"date\"") v
  parseJSON _ = fail "value must be a string (\"then\"|\"end\"|\"now\"|\"YYYY-MM-DD\") or { type?, date?, currency? }"

parseValueString :: T.Text -> Maybe T.Text -> Parser ValueSpecJson
parseValueString t mCur = case T.toLower (T.strip t) of
  "then" -> pure (ValThen mCur)
  "end"  -> pure (ValEnd mCur)
  "now"  -> pure (ValNow mCur)
  s      -> case parseDayText s of
    Just d  -> pure (ValDate d mCur)
    Nothing -> fail ("invalid value mode: " ++ T.unpack t)

data IntervalJson = IntervalJson Interval
  deriving (Eq, Show)

instance FromJSON IntervalJson where
  parseJSON (String t) = IntervalJson <$> parseIntervalString t
  parseJSON v@(Object _) = withObject "interval" (\o -> do
    unit  <- o .:  "unit"
    count <- o .:? "count" .!= (1 :: Int)
    if count <= 0
      then fail "interval count must be positive"
      else IntervalJson <$> case T.toLower (T.strip unit) of
        "day"      -> pure (Days count)
        "days"     -> pure (Days count)
        "daily"    -> pure (Days count)
        "week"     -> pure (Weeks count)
        "weeks"    -> pure (Weeks count)
        "weekly"   -> pure (Weeks count)
        "month"    -> pure (Months count)
        "months"   -> pure (Months count)
        "monthly"  -> pure (Months count)
        "quarter"  -> pure (Quarters count)
        "quarters" -> pure (Quarters count)
        "quarterly"-> pure (Quarters count)
        "year"     -> pure (Years count)
        "years"    -> pure (Years count)
        "yearly"   -> pure (Years count)
        other      -> fail ("unknown interval unit: " ++ T.unpack other)) v
  parseJSON _ = fail "interval must be a string or { unit, count }"

parseIntervalString :: T.Text -> Parser Interval
parseIntervalString t = case T.toLower (T.strip t) of
  ""          -> pure NoInterval
  "none"      -> pure NoInterval
  "daily"     -> pure (Days 1)
  "day"       -> pure (Days 1)
  "weekly"    -> pure (Weeks 1)
  "week"      -> pure (Weeks 1)
  "biweekly"  -> pure (Weeks 2)
  "fortnightly" -> pure (Weeks 2)
  "monthly"   -> pure (Months 1)
  "month"     -> pure (Months 1)
  "bimonthly" -> pure (Months 2)
  "quarterly" -> pure (Quarters 1)
  "quarter"   -> pure (Quarters 1)
  "yearly"    -> pure (Years 1)
  "annually"  -> pure (Years 1)
  "year"      -> pure (Years 1)
  other       -> fail ("unknown interval: " ++ T.unpack other)

data DepthJson = DepthInt Int | DepthText T.Text
  deriving (Eq, Show)

instance FromJSON DepthJson where
  parseJSON v@(Number _) = DepthInt <$> parseJSON v
  parseJSON (String t)   = pure (DepthText t)
  parseJSON _            = fail "depth must be an integer or depth spec string"

data ReportOptionsJson = ReportOptionsJson
  { roPeriod            :: Maybe T.Text
  , roInterval          :: Maybe IntervalJson
  , roAccountListMode   :: Maybe T.Text
  , roDepth             :: Maybe DepthJson
  , roFoldDepth         :: Maybe Int
  , roDrop              :: Maybe Int
  , roEmpty             :: Maybe Bool
  , roAverage           :: Maybe Bool
  , roRowTotal          :: Maybe Bool
  , roNoTotal           :: Maybe Bool
  , roPercent           :: Maybe Bool
  , roInvert            :: Maybe Bool
  , roSortAmount        :: Maybe Bool
  , roReal              :: Maybe Bool
  , roDate2             :: Maybe Bool
  , roStatuses          :: Maybe [T.Text]
  , roPivot             :: Maybe T.Text
  , roBalanceCalc       :: Maybe T.Text
  , roBalanceAccum      :: Maybe T.Text
  , roCost              :: Maybe T.Text
  , roValue             :: Maybe ValueSpecJson
  , roValueCurrency     :: Maybe T.Text
  , roInferPrices       :: Maybe Bool
  , roToday             :: Maybe Day
  , roFormat            :: Maybe T.Text
  -- Report-specific options:
  , roDeclarables       :: Maybe DeclarablesMode
  , roValues            :: Maybe Bool
  , roChecks            :: Maybe [T.Text]
  , roAsserts           :: Maybe [T.Text]
  , roInferMarketPrices :: Maybe Bool
  , roShowReverse       :: Maybe Bool
  , roShowAliases       :: Maybe Bool
  , roSummary           :: Maybe Bool
  , roCloseMode         :: Maybe T.Text
  , roCloseAccount      :: Maybe T.Text
  , roOpenAccount       :: Maybe T.Text
  , roRetainAccount     :: Maybe T.Text
  , roCloseDescription  :: Maybe T.Text
  , roOpenDescription   :: Maybe T.Text
  , roAssertionType     :: Maybe T.Text
  , roLots              :: Maybe Bool
  , roInvestment        :: Maybe T.Text
  , roPnl               :: Maybe T.Text
  , roActivityMode      :: Maybe T.Text
  , roChartReport       :: Maybe T.Text
  , roSvg               :: Maybe SvgOptsJson
  } deriving (Eq, Show)

defReportOptionsJson :: ReportOptionsJson
defReportOptionsJson = ReportOptionsJson
  Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing
  Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing
  Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing
  Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing
  Nothing Nothing Nothing Nothing Nothing Nothing

instance FromJSON ReportOptionsJson where
  parseJSON = withObject "ReportOptions" $ \o -> do
    mToday <- o .:? "today" >>= traverse parseDayParser
    ReportOptionsJson
      <$> o .:? "period"
      <*> o .:? "interval"
      <*> o .:? "accountListMode"
      <*> o .:? "depth"
      <*> o .:? "foldDepth"
      <*> o .:? "drop"
      <*> o .:? "empty"
      <*> o .:? "average"
      <*> o .:? "rowTotal"
      <*> o .:? "noTotal"
      <*> o .:? "percent"
      <*> o .:? "invert"
      <*> o .:? "sortAmount"
      <*> o .:? "real"
      <*> o .:? "date2"
      <*> o .:? "statuses"
      <*> o .:? "pivot"
      <*> o .:? "balanceCalc"
      <*> o .:? "balanceAccum"
      <*> o .:? "cost"
      <*> o .:? "value"
      <*> o .:? "valueCurrency"
      <*> o .:? "inferPrices"
      <*> pure mToday
      <*> o .:? "format"
      <*> o .:? "declarables"
      <*> o .:? "values"
      <*> o .:? "checks"
      <*> o .:? "asserts"
      <*> o .:? "inferMarketPrices"
      <*> o .:? "showReverse"
      <*> o .:? "showAliases"
      <*> o .:? "summary"
      <*> o .:? "closeMode"
      <*> o .:? "closeAccount"
      <*> o .:? "openAccount"
      <*> o .:? "retainAccount"
      <*> o .:? "closeDescription"
      <*> o .:? "openDescription"
      <*> o .:? "assertionType"
      <*> o .:? "lots"
      <*> o .:? "investment"
      <*> o .:? "pnl"
      <*> o .:? "activityMode"
      <*> o .:? "chartReport"
      <*> o .:? "svg"

parseReportOptionsFrom :: String -> Either String ReportOptionsJson
parseReportOptionsFrom "" = Right defReportOptionsJson
parseReportOptionsFrom s  = eitherDecodeStrict (TE.encodeUtf8 (T.pack s))

-- ---------------------------------------------------------------------------
-- Tokenizing query strings safely using hledger's wordsEither

tokenizeQuery :: String -> Either String [T.Text]
tokenizeQuery s = case wordsEither s of
  Left err -> Left ("bad query: " ++ err)
  Right ws -> Right (filter (not . T.null) (map T.pack ws))

-- ---------------------------------------------------------------------------
-- Mapping ReportOptionsJson -> ReportSpec

parseDayText :: T.Text -> Maybe Day
parseDayText t =
  let s = T.unpack (T.strip t)
  in parseTimeM True defaultTimeLocale "%Y-%m-%d" s
     <|> parseTimeM True defaultTimeLocale "%Y/%m/%d" s

parseDayParser :: T.Text -> Parser Day
parseDayParser t = case parseDayText t of
  Just d  -> pure d
  Nothing -> fail ("invalid date \"" ++ T.unpack t ++ "\" (expected YYYY-MM-DD)")

parseAccountListMode :: T.Text -> Either String AccountListMode
parseAccountListMode t = case T.toLower (T.strip t) of
  "flat" -> Right ALFlat
  "tree" -> Right ALTree
  other  -> Left ("invalid accountListMode: " ++ T.unpack other ++ " (expected \"flat\" or \"tree\")")

parseStatus :: T.Text -> Either String Status
parseStatus t = case T.toLower (T.strip t) of
  "unmarked" -> Right Unmarked
  ""         -> Right Unmarked
  "pending"  -> Right Pending
  "!"        -> Right Pending
  "cleared"  -> Right Cleared
  "*"        -> Right Cleared
  other      -> Left ("invalid status: " ++ T.unpack other ++ " (expected Unmarked, Pending, or Cleared)")

parseBalanceCalc :: T.Text -> Either String BalanceCalculation
parseBalanceCalc t = case T.toLower (T.strip t) of
  "change"            -> Right CalcChange
  "budget"            -> Right CalcBudget
  "valuechange"       -> Right CalcValueChange
  "gain"              -> Right CalcGain
  "postingscount"     -> Right CalcPostingsCount
  "count"             -> Right CalcPostingsCount
  "transactionscount" -> Right CalcTransactionsCount
  "txncount"          -> Right CalcTransactionsCount
  other               -> Left ("invalid balanceCalc: " ++ T.unpack other)

parseBalanceAccum :: T.Text -> Either String BalanceAccumulation
parseBalanceAccum t = case T.toLower (T.strip t) of
  "perperiod"  -> Right PerPeriod
  "per-period" -> Right PerPeriod
  "change"     -> Right PerPeriod
  "cumulative" -> Right Cumulative
  "historical" -> Right Historical
  other        -> Left ("invalid balanceAccum: " ++ T.unpack other)

parseConversionOp :: T.Text -> Either String (Maybe ConversionOp)
parseConversionOp t = case T.toLower (T.strip t) of
  ""                 -> Right Nothing
  "none"             -> Right Nothing
  "tocost"           -> Right (Just ToCost)
  "cost"             -> Right (Just ToCost)
  "totransactedcost" -> Right (Just ToTransactedCost)
  "transactedcost"   -> Right (Just ToTransactedCost)
  other              -> Left ("invalid cost option: " ++ T.unpack other)

resolveValuation :: Maybe ValueSpecJson -> Maybe T.Text -> Maybe ValuationType
resolveValuation Nothing Nothing = Nothing
resolveValuation Nothing (Just cur) = Just (AtEnd (Just cur))
resolveValuation (Just vs) mCur =
  let curOf mc = mc <|> mCur
  in Just $ case vs of
       ValThen mc   -> AtThen (curOf mc)
       ValEnd mc    -> AtEnd (curOf mc)
       ValNow mc    -> AtNow (curOf mc)
       ValDate d mc -> AtDate d (curOf mc)

-- | Build a 'ReportSpec' from parsed options and query words.
-- Also returns a Bool indicating whether an explicit multi-period interval was supplied
-- (via @interval@ or a @period@ expression containing an interval).
buildReportSpec :: Day -> ReportOptionsJson -> [T.Text] -> Either String (ReportSpec, Bool)
buildReportSpec defaultToday ro queryWords = do
  let today = fromMaybe defaultToday (roToday ro)
  (periodInterval, periodVal) <- case roPeriod ro of
    Nothing -> Right (NoInterval, PeriodAll)
    Just pt | T.null (T.strip pt) -> Right (NoInterval, PeriodAll)
    Just pt -> case parsePeriodExpr today pt of
      Left err       -> Left ("invalid period expression \"" ++ T.unpack pt ++ "\": " ++ show err)
      Right (iv, sp) -> Right (iv, dateSpanAsPeriod sp)

  let explicitInterval = case roInterval ro of
        Just (IntervalJson iv) -> iv
        Nothing                -> periodInterval
      hasMultiInterval = explicitInterval /= NoInterval || isJust (roInterval ro)

  alm <- maybe (Right (accountlistmode_ defreportopts)) parseAccountListMode (roAccountListMode ro)

  dep <- case roDepth ro of
    Nothing -> Right (depth_ defreportopts)
    Just (DepthInt n)
      | n < 0     -> Left "depth must be non-negative"
      | otherwise -> Right (DepthSpec (Just n) [])
    Just (DepthText dt) -> case parseDepthSpec dt of
      Left err -> Left ("invalid depth spec: " ++ show err)
      Right ds -> Right ds

  case roFoldDepth ro of
    Just n | n < 0 -> Left "foldDepth must be non-negative"
    _              -> Right ()

  case roDrop ro of
    Just n | n < 0 -> Left "drop must be non-negative"
    _              -> Right ()

  sts <- maybe (Right []) (traverse parseStatus) (roStatuses ro)
  bcalc <- maybe (Right (balancecalc_ defreportopts)) parseBalanceCalc (roBalanceCalc ro)
  baccum <- maybe (Right (balanceaccum_ defreportopts)) parseBalanceAccum (roBalanceAccum ro)
  convOp <- maybe (Right Nothing) parseConversionOp (roCost ro)

  let valType = resolveValuation (roValue ro) (roValueCurrency ro)
      inferP  = fromMaybe False (roInferPrices ro <|> roInferMarketPrices ro)
      ropts = defreportopts
        { querystring_     = queryWords
        , period_          = periodVal
        , interval_        = explicitInterval
        , accountlistmode_ = alm
        , depth_           = dep
        , fold_depth_      = roFoldDepth ro
        , drop_            = fromMaybe 0 (roDrop ro)
        , empty_           = fromMaybe False (roEmpty ro)
        , average_         = fromMaybe False (roAverage ro)
        , row_total_       = fromMaybe False (roRowTotal ro)
        , no_total_        = fromMaybe False (roNoTotal ro)
        , percent_         = fromMaybe False (roPercent ro)
        , invert_          = fromMaybe False (roInvert ro)
        , sort_amount_     = fromMaybe False (roSortAmount ro)
        , real_            = fromMaybe False (roReal ro)
        , date2_           = fromMaybe False (roDate2 ro)
        , statuses_        = sts
        , balancecalc_     = bcalc
        , balanceaccum_    = baccum
        , conversionop_    = convOp
        , value_           = valType
        , infer_prices_    = inferP
        }
  case reportOptsToSpec today ropts of
    Left err    -> Left ("bad query: " ++ err)
    Right rspec -> Right (rspec, hasMultiInterval)
