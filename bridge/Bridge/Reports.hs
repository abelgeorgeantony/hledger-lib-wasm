{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Bridge.Reports
  ( runReportImpl
  , styleReport
  ) where

import Control.Applicative ((<|>))
import Data.Aeson (Value(..), object, toJSON, (.=))
import Data.Aeson.Types (Pair)
import Data.Decimal (roundTo)
import Data.List (find, minimumBy, nub, sortOn, (\\))
import Data.List.Extra (nubSort)
import qualified Data.Map.Strict as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, mapMaybe)
import Data.Ord (comparing)
import qualified Data.Set as Set
import qualified Data.Text as T
import Data.Time.Calendar (Day, addDays, diffDays, fromGregorian, toGregorian)
import Text.Megaparsec.Pos (SourcePos(..), mkPos)

import Hledger.Data.Account (sortAccountNamesByDeclaration)
import Hledger.Data.AccountName
  ( accountNameDrop, accountNameLevel, accountNameToAccountRegex
  , clipAccountName, expandAccountNames
  )
import Hledger.Data.AccountType (accountTypeName)
import Hledger.Data.Amount
  ( amountCost, amountCostBasis, amountIsZero, amountSetFullPrecisionUpTo, amounts
  , amountsRaw, defaultMaxDisplayPrecision, invertAmount, maCommodities, maIsNonZero
  , maMinus, maNegate, maPlus, mixed, mixedAmountStripCosts, nullamt, nullmixedamt
  , showAmount, showMixedAmountOneLine, showPriceDirective
  )
import Hledger.Data.Balancing (BalancingOpts(..), defbalancingopts)
import Hledger.Data.Dates (fromEFDay, showDate)
import Hledger.Data.DayPartition (dayPartitionToDateSpans)
import Hledger.Data.Journal
  ( filterJournalPostings, filterJournalTransactions, journalAccountNames
  , journalAccountNamesDeclaredOrImplied, journalAccountNamesUsed
  , journalAccountTags, journalAccountType, journalBaseCurrency
  , journalCommoditiesFromPriceDirectives, journalCommoditiesFromTransactions
  , journalCommodityStylesWith, journalCommodityTags, journalDateSpan
  , journalInheritedAccountTags, journalPayeesDeclared, journalPivot
  , journalPostings, journalPostingsKeepAccountTagsOnly, journalTagsDeclared
  )
import Hledger.Data.JournalChecks
  ( journalCheckAccounts, journalCheckAsserts, journalCheckBalanceAssertions
  , journalCheckCommodities, journalCheckLots, journalCheckOrdereddates
  , journalCheckPairedConversionPostings, journalCheckPayees
  , journalCheckRecentAssertions, journalCheckTags, journalCheckUniqueleafnames
  )
import Hledger.Data.Lots
  ( isDisposePosting, isGainPosting, journalAveragePoolCosts, lotBaseAccount
  , lotSubaccountName, parseLotName
  )
import Hledger.Data.Posting
  ( nullposting, postingDateOrDate2, postingPriceDirectivesFromCost
  , sumPostings, transactionAllTags
  )
import Hledger.Data.Transaction
  ( nulltransaction, realPostings, showTransaction, transactionNote
  , transactionPayee
  )
import Hledger.Data.Types
  ( AccountName, AccountType(..), Amount(..), BalanceAssertion(..)
  , CommoditySymbol, CostBasis(..), DateSpan(..), DepthSpec(..), EFDay(..)
  , HasAmounts(..), Interval(..), Journal(..), JournalFile(..), MixedAmount
  , NormalSign(..), Period(..), Posting(..), PostingRealness(..), PriceDirective(..)
  , Quantity, Rounding(..), Status(..), Transaction(..)
  , ptinterval
  )
import Hledger.Data.Valuation
  ( ConversionOp(..), PriceOracle, ValuationType(..), amountPriceDirectiveFromCost
  , journalAliasPriceDirectives, journalPriceOracle, mixedAmountApplyValuation
  , mixedAmountToCost, valuationTypeValuationCommodity
  )
import Hledger.Query
  ( Query(..), filterQuery, matchesAccountExtra, matchesCommodityExtra
  , matchesPayee, matchesPosting, matchesPriceDirective, matchesTag
  , matchesTransaction, parseQuery, parseQueryList, queryDateSpan', queryDepth
  , queryIsAcct, queryIsDate, queryIsDepth, queryIsNull, queryIsTransactionRelated
  , simplifyQuery
  )
import Hledger.Read.JournalReader (parseAssertDirective)
import Hledger.Read.RulesReader (parseBalanceAssertionType)
import Hledger.Reports.AccountTransactionsReport (accountTransactionsReportWithStart)
import Hledger.Reports.BalanceReport (BalanceReport, balanceReport)
import Hledger.Reports.BudgetReport (BudgetReport, BudgetCell)
import qualified Hledger.Reports.BudgetReport as Lib
import Hledger.Reports.EntriesReport (entriesReport)
import Hledger.Reports.MultiBalanceReport
  ( MultiBalanceReport, compoundBalanceReport, multiBalanceReport
  )
import Hledger.Reports.PostingsReport (PostingsReport, postingsReport)
import Hledger.Reports.ReportOptions
  ( AccountListMode(..), BalanceAccumulation(..), BalanceCalculation(..)
  , ReportOpts(..), ReportSpec(..), journalApplyValuationFromOpts, queryFromFlags
  , reportOptsToSpec, reportPeriodName, reportSpan, whichDate
  )
import Hledger.Reports.ReportTypes
  ( CBCSubreportSpec(..), CompoundPeriodicReport(..), DisplayName(..)
  , PeriodicReport(..), PeriodicReportRow(..)
  )
import Hledger.Utils.Regex (regexMatchText, toRegexCI)
import Hledger.Write.Ledger (showTransactionLedger)

import Bridge.Charts
  ( balanceReportToChart, budgetReportToChart, chartPayload
  , compoundReportToChart, formatTableOutput, multiBalanceReportToChart
  )
import Bridge.Options
  ( DeclarablesMode(..), ReportOptionsJson(..), buildReportSpec
  , parseReportOptionsFrom, tokenizeQuery
  )
import Bridge.Types
  ( HandleEntry(..), cleanSourceName, currentLocalDay, invalidHandleError
  , jsonError, lookupHandle
  )

-- ---------------------------------------------------------------------------
-- Shared styling & statement helpers

styleReport :: HasAmounts a => Journal -> a -> a
styleReport j = styleAmounts (journalCommodityStylesWith HardRounding j)

stylePriceDirective :: Journal -> PriceDirective -> PriceDirective
stylePriceDirective j pd =
  pd { pdamount = styleAmounts (journalCommodityStylesWith HardRounding j) (pdamount pd) }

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

withDefaultAccumulation :: Maybe T.Text -> BalanceAccumulation -> ReportSpec -> ReportSpec
withDefaultAccumulation (Just _) _ rspec = rspec
withDefaultAccumulation Nothing acc rspec =
  rspec { _rsReportOpts = (_rsReportOpts rspec) { balanceaccum_ = acc } }

balanceSheetReport :: Maybe T.Text -> ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount
balanceSheetReport mExplicitAccum rspec j = styleReport j $
  compoundBalanceReport (withDefaultAccumulation mExplicitAccum Historical rspec) j
    [ mkSubreport "Assets"      [Asset]     NormallyPositive True
    , mkSubreport "Liabilities" [Liability] NormallyNegative False
    ]

balanceSheetEquityReport :: Maybe T.Text -> ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount
balanceSheetEquityReport mExplicitAccum rspec j = styleReport j $
  compoundBalanceReport (withDefaultAccumulation mExplicitAccum Historical rspec) j
    [ mkSubreport "Assets"      [Asset]     NormallyPositive True
    , mkSubreport "Liabilities" [Liability] NormallyNegative False
    , mkSubreport "Equity"      [Equity]    NormallyNegative False
    ]

incomeStatementReport :: Maybe T.Text -> ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount
incomeStatementReport mExplicitAccum rspec j = styleReport j $
  compoundBalanceReport (withDefaultAccumulation mExplicitAccum PerPeriod rspec) j
    [ mkSubreport "Revenues" [Revenue] NormallyNegative True
    , mkSubreport "Expenses" [Expense] NormallyPositive False
    ]

cashflowReport :: Maybe T.Text -> ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount
cashflowReport mExplicitAccum rspec j = styleReport j $
  compoundBalanceReport (withDefaultAccumulation mExplicitAccum PerPeriod rspec) j
    [ mkSubreport "Cash flows" [Cash] NormallyPositive True ]

-- ---------------------------------------------------------------------------
-- Output formatting helpers

outFormat :: ReportOptionsJson -> T.Text
outFormat ro = T.toLower (T.strip (fromMaybe "json" (roFormat ro)))

showMa :: MixedAmount -> T.Text
showMa = T.pack . showMixedAmountOneLine

showAmtT :: Amount -> T.Text
showAmtT = T.pack . showAmount

balanceTableRows :: BalanceReport -> ([T.Text], [[T.Text]], Maybe [T.Text])
balanceTableRows (rows, total) =
  ( ["Account", "Balance"]
  , [ [ T.replicate (indent * 2) " " <> disp, showMa ma ] | (_, disp, indent, ma) <- rows ]
  , Just ["Total", showMa total]
  )

multiBalanceTableRows :: ReportOpts -> MultiBalanceReport -> ([T.Text], [[T.Text]], Maybe [T.Text])
multiBalanceTableRows ropts (PeriodicReport spans rows totals) =
  let colHdrs = [ reportPeriodName ropts spans sp | sp <- spans ]
      extraHdrs = [ "Total" | row_total_ ropts ] ++ [ "Average" | average_ ropts ]
      hdrs = "Account" : colHdrs ++ extraHdrs
      fmtRow name amts tot avg =
        name : map showMa amts ++ [ showMa tot | row_total_ ropts ] ++ [ showMa avg | average_ ropts ]
      body = [ fmtRow (T.replicate (displayIndent (prrName r) * 2) " " <> displayName (prrName r))
                      (prrAmounts r) (prrTotal r) (prrAverage r)
             | r <- rows ]
      totRow = if no_total_ ropts
               then Nothing
               else Just (fmtRow "Total" (prrAmounts totals) (prrTotal totals) (prrAverage totals))
  in (hdrs, body, totRow)

compoundTableRows :: ReportOpts -> CompoundPeriodicReport DisplayName MixedAmount -> ([T.Text], [[T.Text]], Maybe [T.Text])
compoundTableRows ropts (CompoundPeriodicReport _ spans subreports totals) =
  let colHdrs = [ reportPeriodName ropts spans sp | sp <- spans ]
      extraHdrs = [ "Total" | row_total_ ropts ] ++ [ "Average" | average_ ropts ]
      hdrs = "Section" : "Account" : colHdrs ++ extraHdrs
      fmtSub (secTitle, PeriodicReport _ rows subTot, _) =
        [ secTitle : (T.replicate (displayIndent (prrName r) * 2) " " <> displayName (prrName r))
          : map showMa (prrAmounts r)
          ++ [ showMa (prrTotal r) | row_total_ ropts ]
          ++ [ showMa (prrAverage r) | average_ ropts ]
        | r <- rows ]
        ++ [ secTitle : (secTitle <> " Total")
             : map showMa (prrAmounts subTot)
             ++ [ showMa (prrTotal subTot) | row_total_ ropts ]
             ++ [ showMa (prrAverage subTot) | average_ ropts ] ]
      body = concatMap fmtSub subreports
      totRow = if no_total_ ropts
               then Nothing
               else Just ("Net" : "Net"
                          : map showMa (prrAmounts totals)
                          ++ [ showMa (prrTotal totals) | row_total_ ropts ]
                          ++ [ showMa (prrAverage totals) | average_ ropts ])
  in (hdrs, body, totRow)

budgetTableRows :: ReportOpts -> BudgetReport -> ([T.Text], [[T.Text]], Maybe [T.Text])
budgetTableRows ropts (PeriodicReport spans rows totals) =
  let colHdrs = [ reportPeriodName ropts spans sp | sp <- spans ]
      hdrs = "Account" : colHdrs
      fmtCell :: BudgetCell -> T.Text
      fmtCell (mAct, Nothing)   = showMa (fromMaybe nullmixedamt mAct)
      fmtCell (mAct, Just goal) = showMa (fromMaybe nullmixedamt mAct) <> " / " <> showMa goal
      body = [ (T.replicate (displayIndent (prrName r) * 2) " " <> displayName (prrName r))
               : map fmtCell (prrAmounts r)
             | r <- rows ]
      totRow = Just ("Total" : map fmtCell (prrAmounts totals))
  in (hdrs, body, totRow)

renderBalanceOutput :: T.Text -> ReportOptionsJson -> Day -> ReportSpec -> Journal -> BalanceReport -> [Pair]
renderBalanceOutput title ro today _rspec j rep = case outFormat ro of
  "json"  -> ["ok" .= True, "data" .= toJSON rep]
  "chart" -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (balanceReportToChart title j rep)]
  "svg"   -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (balanceReportToChart title j rep)]
  fmt     ->
    let (h, rs, mt) = balanceTableRows rep
    in case formatTableOutput fmt title h rs mt of
         Left err  -> jsonError (T.pack err)
         Right txt -> ["ok" .= True, "data" .= txt]

renderMultiBalanceOutput :: T.Text -> ReportOptionsJson -> Day -> ReportSpec -> Journal -> MultiBalanceReport -> [Pair]
renderMultiBalanceOutput title ro today rspec j rep = case outFormat ro of
  "json"  -> ["ok" .= True, "data" .= toJSON rep]
  "chart" -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (multiBalanceReportToChart title (_rsReportOpts rspec) j rep)]
  "svg"   -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (multiBalanceReportToChart title (_rsReportOpts rspec) j rep)]
  fmt     ->
    let (h, rs, mt) = multiBalanceTableRows (_rsReportOpts rspec) rep
    in case formatTableOutput fmt title h rs mt of
         Left err  -> jsonError (T.pack err)
         Right txt -> ["ok" .= True, "data" .= txt]

renderCompoundOutput :: T.Text -> ReportOptionsJson -> Day -> ReportSpec -> Journal -> CompoundPeriodicReport DisplayName MixedAmount -> [Pair]
renderCompoundOutput title ro today rspec j rep = case outFormat ro of
  "json"  -> ["ok" .= True, "data" .= toJSON rep]
  "chart" -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (compoundReportToChart title (_rsReportOpts rspec) j rep)]
  "svg"   -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (compoundReportToChart title (_rsReportOpts rspec) j rep)]
  fmt     ->
    let (h, rs, mt) = compoundTableRows (_rsReportOpts rspec) rep
    in case formatTableOutput fmt title h rs mt of
         Left err  -> jsonError (T.pack err)
         Right txt -> ["ok" .= True, "data" .= txt]

-- ---------------------------------------------------------------------------
-- Budget helpers

efDayToDay :: EFDay -> Day
efDayToDay (Exact d) = d
efDayToDay (Flex d)  = d

widenToYears :: DateSpan -> DateSpan
widenToYears (DateSpan (Just s) (Just e)) =
  let (sy, _, _) = toGregorian (efDayToDay s)
      (ey, _, _) = toGregorian (efDayToDay e)
  in DateSpan (Just (Exact (fromGregorian sy 1 1))) (Just (Exact (fromGregorian (ey + 1) 1 1)))
widenToYears _ = DateSpan Nothing Nothing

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
    [] -> NoInterval
    is -> minimumBy (comparing intervalRank) is

resolveBudgetSpan :: Day -> DateSpan -> Journal -> (Period, DateSpan)
resolveBudgetSpan today qspan0 journal =
  let (thisYear, _, _) = toGregorian today
      thisYearSpan = DateSpan (Just (Exact (fromGregorian thisYear 1 1)))
                              (Just (Exact (fromGregorian (thisYear + 1) 1 1)))
      jWide = case journalDateSpan False journal of
        DateSpan Nothing Nothing -> thisYearSpan
        sp                       -> widenToYears sp
      (jStart, jEnd) = case jWide of
        DateSpan (Just s) (Just e) -> (s, e)
        _                          -> (Exact (fromGregorian thisYear 1 1), Exact (fromGregorian (thisYear + 1) 1 1))
  in case (qspan0, journalDateSpan False journal) of
       (DateSpan Nothing Nothing, DateSpan Nothing Nothing) ->
         (YearPeriod thisYear, thisYearSpan)
       (DateSpan Nothing Nothing, _) ->
         (PeriodAll, jWide)
       (DateSpan (Just s) Nothing, _) ->
         let e' = max jEnd (Exact (fromGregorian (let (y,_,_) = toGregorian (efDayToDay s) in y + 1) 1 1))
         in (PeriodBetween (efDayToDay s) (efDayToDay e'), DateSpan (Just s) (Just e'))
       (DateSpan Nothing (Just e), _) ->
         let s' = min jStart (Exact (fromGregorian (let (y,_,_) = toGregorian (efDayToDay e) in y) 1 1))
         in (PeriodBetween (efDayToDay s') (efDayToDay e), DateSpan (Just s') (Just e))
       (qs@(DateSpan (Just _) (Just _)), _) ->
         (PeriodAll, qs)

-- ---------------------------------------------------------------------------
-- CLI-accurate Accounts / Commodities / Payees / Tags / Prices

runAccountsReport :: ReportOptionsJson -> ReportSpec -> [T.Text] -> Journal -> [Pair]
runAccountsReport ro rspec queryWords j =
  let ropts = _rsReportOpts rspec
      q = _rsQuery rspec
      declMode = fromMaybe DeclAll (roDeclarables ro)
      isPlainDefault =
        null queryWords
        && declMode == DeclAll
        && isNothing (roAccountListMode ro)
        && isNothing (roDepth ro)
        && isNothing (roPeriod ro)
        && fromMaybe 0 (roDrop ro) == 0
        && not (real_ ropts)
        && null (statuses_ ropts)
  in if isPlainDefault
       then ["ok" .= True, "data" .= journalAccountNames j]
       else
         let tree = accountlistmode_ ropts == ALTree
             nodepthq = filterQuery (not . queryIsDepth) q
             acctq    = filterQuery queryIsAcct q
             dep      = queryDepth (filterQuery queryIsDepth q)
             matchedused = nub $ map paccount $ journalPostings $
               filterJournalPostings nodepthq $ journalPostingsKeepAccountTagsOnly j
             matcheddeclared = nub $
               filter (matchesAccountExtra (journalAccountType j) (journalInheritedAccountTags j) nodepthq) $
               map fst $ jdeclaredaccounts j
             allused = map paccount (journalPostings j)
             alldeclared = map fst (jdeclaredaccounts j)
             accts = case declMode of
               DeclAll        -> matcheddeclared ++ matchedused
               DeclUsed       -> matchedused
               DeclDeclared   -> matcheddeclared
               DeclUndeclared -> nub (matchedused \\ alldeclared)
               DeclUnused     -> nub (matcheddeclared \\ allused)
             sorted = sortAccountNamesByDeclaration j tree accts
             withParents = if tree
               then sortAccountNamesByDeclaration j tree (expandAccountNames sorted)
               else sorted
             clipped =
               (if tree then id else filter (matchesAccountExtra (journalAccountType j) (journalInheritedAccountTags j) acctq)) $
               nub $
               filter (not . T.null) $
               map (clipAccountName dep) withParents
             dropped = filter (not . T.null) $ map (accountNameDrop (drop_ ropts)) clipped
         in ["ok" .= True, "data" .= dropped]

runCommoditiesReport :: ReportOptionsJson -> ReportSpec -> Journal -> [Pair]
runCommoditiesReport ro rspec j =
  let q = _rsQuery rspec
      dateq = filterQuery queryIsDate q
      nondateq = filterQuery (not . queryIsDate) q
      hasdateq = not (queryIsNull dateq)
      jmatched = j
        { jtxns = filter (matchesTransaction dateq) (jtxns j)
        , jpricedirectives = filter (matchesPriceDirective dateq) (jpricedirectives j)
        }
      filt = filter (matchesCommodityExtra (journalCommodityTags j) nondateq)
      txused = Set.toList (journalCommoditiesFromTransactions jmatched)
      priced = Set.toList (journalCommoditiesFromPriceDirectives jmatched)
      refdmatched = nubSort (txused ++ priced)
      refdall = Set.toList (journalCommoditiesFromTransactions j <> journalCommoditiesFromPriceDirectives j)
      declared' = Map.keys (jdeclaredcommodities j)
      raw = case fromMaybe DeclAll (roDeclarables ro) of
        DeclAll        -> if hasdateq then refdmatched else nubSort (declared' ++ refdall)
        DeclUsed       -> refdmatched
        DeclDeclared   -> declared'
        DeclUndeclared -> refdmatched \\ declared'
        DeclUnused     -> declared' \\ refdall
  in ["ok" .= True, "data" .= filt raw]

runPayeesReport :: ReportOptionsJson -> ReportSpec -> Journal -> [Pair]
runPayeesReport ro rspec j =
  let q = _rsQuery rspec
      matchedused = nubSort $ map transactionPayee $ filter (matchesTransaction q) (jtxns j)
      matcheddeclared = nubSort $ filter (matchesPayee q) (journalPayeesDeclared j)
      allused = map transactionPayee (jtxns j)
      alldeclared = journalPayeesDeclared j
      res = case fromMaybe DeclAll (roDeclarables ro) of
        DeclAll        -> nubSort (matcheddeclared ++ matchedused)
        DeclUsed       -> matchedused
        DeclDeclared   -> matcheddeclared
        DeclUndeclared -> nubSort (matchedused \\ alldeclared)
        DeclUnused     -> nubSort (matcheddeclared \\ allused)
  in ["ok" .= True, "data" .= res]

runTagsReport :: ReportOptionsJson -> ReportSpec -> Journal -> [Pair]
runTagsReport ro rspec j =
  let q = _rsQuery rspec
      j' = journalApplyValuationFromOpts rspec j
      txns = filter (matchesTransaction q) (jtxns j')
      accts =
        if queryIsTransactionRelated q
          then []
          else filter (matchesAccountExtra (journalAccountType j) (journalInheritedAccountTags j) q)
                      (map fst (jdeclaredaccounts j))
      usedAll = concatMap (journalAccountTags j) accts ++ concatMap transactionAllTags txns
      -- Filter tags directly when tag: terms exist in query so co-occurring unrelated tags don't leak.
      tagQuery = filterQuery isTagQuery q
      isTagQuery (Tag _ _) = True
      isTagQuery _         = False
      used = if queryIsNull tagQuery then usedAll else filter (matchesTag tagQuery) usedAll
      declared' = map (\t -> (t, "")) (journalTagsDeclared j)
      filtereddeclared = filter (matchesTag q) declared'
      usedNames = map fst used
      declNames = map fst filtereddeclared
      unused = filter (not . (`elem` usedNames) . fst) filtereddeclared
      undeclared = filter (not . (`elem` declNames) . fst) used
      all' = filtereddeclared ++ used
      selected = case fromMaybe DeclAll (roDeclarables ro) of
        DeclAll        -> all'
        DeclUsed       -> used
        DeclDeclared   -> declared'
        DeclUndeclared -> undeclared
        DeclUnused     -> unused
      wantValues = fromMaybe False (roValues ro)
      emptyOk = fromMaybe False (roEmpty ro)
  in if wantValues
       then
         let grouped = Map.fromListWith (\a b -> nubSort (a ++ b))
               [ (t, [ v | not (T.null v) || emptyOk ]) | (t, v) <- selected ]
         in ["ok" .= True, "data" .= toJSON grouped]
       else
         ["ok" .= True, "data" .= nubSort (map fst selected)]

mergePriceDirectivesFast :: [PriceDirective] -> [PriceDirective] -> [PriceDirective]
mergePriceDirectivesFast pds1 pds2 =
  let pdid PriceDirective{pddate=d, pdcommodity=c, pdamount=a} = (d, c, acommodity a)
      seen = Set.fromList (map pdid pds1)
  in pds1 ++ [ pd | pd <- pds2, not (Set.member (pdid pd) seen) ]

reversePriceDirective :: PriceDirective -> Maybe PriceDirective
reversePriceDirective pd@PriceDirective{pdcommodity=c, pdamount=a}
  | amountIsZero a = Nothing
  | otherwise =
      let a' = amountSetFullPrecisionUpTo (Just defaultMaxDisplayPrecision) (invertAmount a { acommodity = c })
      in Just pd { pdcommodity = acommodity a, pdamount = a' }

runPricesReport :: ReportOptionsJson -> ReportSpec -> Journal -> [Pair]
runPricesReport ro rspec j =
  let q = _rsQuery rspec
      declared = jpricedirectives j
      fromCosts = concatMap postingPriceDirectivesFromCost (journalPostings j)
      inferP = fromMaybe False (roInferMarketPrices ro <|> roInferPrices ro)
      market = if inferP then mergePriceDirectivesFast declared fromCosts else declared
      pricePair pd = (pdcommodity pd, acommodity (pdamount pd))
      marketPairs = Set.fromList (map pricePair market)
      aliases =
        if fromMaybe False (roShowAliases ro)
          then [ pd | pd <- journalAliasPriceDirectives j
                    , let (f, t) = pricePair pd
                    , not (Set.member (f, t) marketPairs)
                    , not (Set.member (t, f) marketPairs) ]
          else []
      forward = market ++ aliases
      allPds =
        if fromMaybe False (roShowReverse ro)
          then mergePriceDirectivesFast forward (mapMaybe reversePriceDirective forward)
          else forward
      filtered = sortOn pddate (map (stylePriceDirective j) (filter (matchesPriceDirective q) allPds))
  in if fromMaybe False (roSummary ro)
       then
         let byComm = Map.fromListWith (++) [ (pdcommodity pd, [pd]) | pd <- filtered ]
             summaryRows =
               [ let dates = nubSort (map pddate pds)
                     earliest = case dates of { (d:_) -> Just d; [] -> Nothing }
                     latest   = if null dates then Nothing else Just (last dates)
                     spanDays = case (earliest, latest) of
                       (Just d1, Just d2) -> diffDays d2 d1 + 1
                       _                  -> 0
                 in object
                      [ "commodity" .= c
                      , "count"     .= length pds
                      , "earliest"  .= earliest
                      , "latest"    .= latest
                      , "distinctDays" .= length dates
                      , "spanDays"  .= spanDays
                      ]
               | (c, pds) <- Map.toAscList byComm ]
         in ["ok" .= True, "data" .= summaryRows]
       else case outFormat ro of
         "txt" -> ["ok" .= True, "data" .= T.unlines (map showPriceDirective filtered)]
         "csv" ->
           let rs = [ [showDate (pddate pd), pdcommodity pd, showAmtT (pdamount pd)] | pd <- filtered ]
           in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t]) (formatTableOutput "csv" "Prices" ["Date", "Commodity", "Price"] rs Nothing)
         "tsv" ->
           let rs = [ [showDate (pddate pd), pdcommodity pd, showAmtT (pdamount pd)] | pd <- filtered ]
           in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t]) (formatTableOutput "tsv" "Prices" ["Date", "Commodity", "Price"] rs Nothing)
         "html" ->
           let rs = [ [showDate (pddate pd), pdcommodity pd, showAmtT (pdamount pd)] | pd <- filtered ]
           in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t]) (formatTableOutput "html" "Prices" ["Date", "Commodity", "Price"] rs Nothing)
         _ -> ["ok" .= True, "data" .= toJSON filtered]

-- ---------------------------------------------------------------------------
-- Selective check & ad-hoc assert

allNamedChecks :: Day -> [(T.Text, Journal -> Either String ())]
allNamedChecks today =
  [ ("balanceassertions", journalCheckBalanceAssertions)
  , ("asserts",           journalCheckAsserts today)
  , ("ordereddates",      journalCheckOrdereddates)
  , ("commodities",       journalCheckCommodities)
  , ("accounts",          journalCheckAccounts)
  , ("payees",            journalCheckPayees)
  , ("tags",              journalCheckTags)
  , ("recentassertions",  journalCheckRecentAssertions)
  , ("pairedconversion",  journalCheckPairedConversionPostings)
  , ("uniqueleafnames",   journalCheckUniqueleafnames)
  , ("lots",              journalCheckLots)
  ]

defaultCheckNames :: [T.Text]
defaultCheckNames = ["balanceassertions", "asserts"]

strictCheckNames :: [T.Text]
strictCheckNames =
  [ "balanceassertions", "asserts", "ordereddates", "commodities", "accounts"
  , "payees", "tags", "recentassertions", "pairedconversion", "uniqueleafnames"
  ]

runCheckReport :: Bool -> Day -> ReportOptionsJson -> [T.Text] -> Journal -> [Pair]
runCheckReport isStrict today ro queryWords journal =
  let checkMap = Map.fromList (allNamedChecks today)
      requestedNames = case roChecks ro of
        Just cs | not (null cs) -> map (T.toLower . T.strip) cs
        _ | not (null queryWords) -> map (T.toLower . T.strip) queryWords
        _ -> if isStrict then strictCheckNames else defaultCheckNames
      unknowns = filter (\n -> not (Map.member n checkMap)) requestedNames
      adhocAsserts = fromMaybe [] (roAsserts ro)
  in if not (null unknowns)
       then jsonError ("unknown check(s): " <> T.intercalate ", " unknowns
                       <> " (available: " <> T.intercalate ", " (map fst (allNamedChecks today)) <> ")")
       else
         let checkResults =
               [ case Map.lookup nm checkMap of
                   Just fn -> case fn journal of
                     Left err -> object ["name" .= nm, "valid" .= False, "error" .= err]
                     Right () -> object ["name" .= nm, "valid" .= True]
                   Nothing -> object ["name" .= nm, "valid" .= False, "error" .= ("unknown check" :: T.Text)]
               | nm <- requestedNames
               ]
             adhocResults =
               [ let ruleLine =
                       let s = T.strip rawRule
                       in if "assert " `T.isPrefixOf` T.toLower s then s else "assert " <> s
                 in case parseAssertDirective today "adhoc" ruleLine of
                   Left err -> object
                     [ "name"  .= ("assert:" <> rawRule)
                     , "rule"  .= rawRule
                     , "valid" .= False
                     , "error" .= err
                     ]
                   Right ad ->
                     let jAdhoc = journal { jasserts = [ad] }
                     in case journalCheckAsserts today jAdhoc of
                          Left err -> object
                            [ "name"  .= ("assert:" <> rawRule)
                            , "rule"  .= rawRule
                            , "valid" .= False
                            , "error" .= err
                            ]
                          Right () -> object
                            [ "name"  .= ("assert:" <> rawRule)
                            , "rule"  .= rawRule
                            , "valid" .= True
                            ]
               | rawRule <- adhocAsserts
               ]
         in ["ok" .= True, "data" .= (checkResults ++ adhocResults)]

-- ---------------------------------------------------------------------------
-- Aregister (Account Transactions Report)

runAregisterReport :: ReportOptionsJson -> Day -> [T.Text] -> Journal -> [Pair]
runAregisterReport ro today queryWords j =
  case queryWords of
    [] -> jsonError "aregister requires an account name or pattern as the first query argument"
    (rawPat : restWords) ->
      let pat = fromMaybe rawPat (T.stripPrefix "acct:" rawPat)
          mMatch = case toRegexCI pat of
            Right re -> find (regexMatchText re) (journalAccountNamesDeclaredOrImplied j)
            Left _   -> Nothing
      in case mMatch of
           Nothing -> jsonError ("aregister: account pattern \"" <> pat <> "\" did not match any account")
           Just acct ->
             case buildReportSpec today ro restWords of
               Left err -> jsonError (T.pack err)
               Right (rspec0, _) ->
                 let ropts0 = _rsReportOpts rspec0
                     ropts1 = ropts0
                       { depth_ = DepthSpec Nothing []
                       , balanceaccum_ = case roBalanceAccum ro of
                           Just _  -> balanceaccum_ ropts0
                           Nothing -> if average_ ropts0 then Cumulative else Historical
                       }
                 in case reportOptsToSpec today ropts1 of
                      Left err -> jsonError (T.pack err)
                      Right rspec1 ->
                        let thisacctq = Acct (accountNameToAccountRegex acct)
                            (startBal0, items0) = accountTransactionsReportWithStart rspec1 j thisacctq
                            startBal = styleReport j startBal0
                            items = map (\(ot, ft, isSplit, others, amt, bal) ->
                                           (ot, ft, isSplit, others, styleReport j amt, styleReport j bal)) items0
                        in case outFormat ro of
                             "json" ->
                               ["ok" .= True, "data" .= object
                                 [ "account"      .= acct
                                 , "startBalance" .= toJSON startBal
                                 , "items"        .=
                                     [ object
                                         [ "date"          .= tdate ft
                                         , "code"          .= tcode ot
                                         , "status"        .= show (tstatus ot)
                                         , "description"   .= tdescription ot
                                         , "otherAccounts" .= others
                                         , "isSplit"       .= isSplit
                                         , "change"        .= toJSON amt
                                         , "balance"       .= toJSON bal
                                         , "transaction"   .= toJSON ot
                                         ]
                                     | (ot, ft, isSplit, others, amt, bal) <- items
                                     ]
                                 ]]
                             fmt ->
                               let hdrs = ["Date", "Description", "Other Accounts", "Change", "Balance"]
                                   rows =
                                     [ [ showDate (tdate ft)
                                       , tdescription ot
                                       , T.intercalate ", " others
                                       , showMa amt
                                       , showMa bal
                                       ]
                                     | (ot, ft, _, others, amt, bal) <- items ]
                               in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t])
                                         (formatTableOutput fmt ("Account Register: " <> acct) hdrs rows Nothing)

-- ---------------------------------------------------------------------------
-- Stats Report

runStatsReport :: ReportOptionsJson -> Day -> ReportSpec -> Journal -> [Pair]
runStatsReport ro today rspec j =
  let q = _rsQuery rspec
      fq = filterJournalTransactions q j
      txns = jtxns fq
      tnum = length txns
      sp = journalDateSpan False fq
      (mStart, mEnd, spanDays) = case sp of
        DateSpan (Just s) (Just e) ->
          let sd = fromEFDay s
              ed = addDays (-1) (fromEFDay e)
          in (Just sd, Just ed, max 0 (diffDays (fromEFDay e) sd))
        _ -> (Nothing, Nothing, 0)
      lastTxnDate = if null txns then Nothing else Just (maximum (map tdate txns))
      t30 = length [ t | t <- txns, tdate t >= addDays (-30) today, tdate t <= today ]
      t7  = length [ t | t <- txns, tdate t >= addDays (-7) today,  tdate t <= today ]
      postCount = sum (map (length . tpostings) txns)
      accts = journalAccountNamesUsed fq
      maxDepth = maximum (0 : map accountNameLevel accts)
      payees = nubSort (map transactionPayee txns)
      descs = nubSort (map tdescription txns)
      comms = Set.toList (journalCommoditiesFromTransactions fq)
      tags = nubSort (map fst (concatMap transactionAllTags txns))
      mktPrices = jpricedirectives j
      mktComms = nubSort (map pdcommodity mktPrices)
      baseCur = case journalBaseCurrency j of
        Nothing       -> Null
        Just (sym, c) -> object ["symbol" .= sym, "code" .= c]
      lastAssertions = Map.fromListWith max
        [ (paccount p, tdate t)
        | t <- txns, p <- tpostings t, isJust (pbalanceassertion p) ]
      filesList = [ object ["path" .= cleanSourceName (jfpath jf), "depth" .= jfdepth jf] | jf <- jfiles j ]
      auxList   = [ object ["path" .= cleanSourceName f, "includes" .= map cleanSourceName inc] | (f, inc) <- jauxfiles j ]
  in case outFormat ro of
       "json" ->
         ["ok" .= True, "data" .= object
           [ "mainFile"              .= maybe "" (cleanSourceName . jfpath) (case jfiles j of { (x:_) -> Just x; [] -> Nothing })
           , "files"                 .= filesList
           , "auxFiles"              .= auxList
           , "fileCount"             .= length (jfiles j)
           , "startDate"             .= mStart
           , "endDate"               .= mEnd
           , "daysSpanned"           .= spanDays
           , "lastTransactionDate"   .= lastTxnDate
           , "transactionCount"      .= tnum
           , "transactionsLast30Days" .= t30
           , "transactionsLast7Days" .= t7
           , "postingCount"          .= postCount
           , "uniquePayees"          .= length payees
           , "uniqueDescriptions"    .= length descs
           , "accountCount"          .= length accts
           , "accountMaxDepth"       .= maxDepth
           , "commodities"           .= comms
           , "baseCurrency"          .= baseCur
           , "tagCount"              .= length tags
           , "marketPriceCount"      .= length mktPrices
           , "marketPriceCommodities" .= mktComms
           , "lastAssertions"        .= lastAssertions
           ]]
       fmt ->
         let rows =
               [ ["Files", T.pack (show (length (jfiles j)))]
               , ["Date span", maybe "-" showDate mStart <> " to " <> maybe "-" showDate mEnd <> " (" <> T.pack (show spanDays) <> " days)"]
               , ["Last txn", maybe "none" showDate lastTxnDate]
               , ["Transactions", T.pack (show tnum)]
               , ["Postings", T.pack (show postCount)]
               , ["Accounts", T.pack (show (length accts)) <> " (depth " <> T.pack (show maxDepth) <> ")"]
               , ["Payees", T.pack (show (length payees))]
               , ["Commodities", T.intercalate ", " comms]
               , ["Market prices", T.pack (show (length mktPrices))]
               ]
         in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t])
                   (formatTableOutput fmt "Journal Statistics" ["Metric", "Value"] rows Nothing)

-- ---------------------------------------------------------------------------
-- Activity Report

runActivityReport :: ReportOptionsJson -> Day -> ReportSpec -> Journal -> [Pair]
runActivityReport ro today rspec j =
  let ropts0 = _rsReportOpts rspec
      isPostings = maybe False (\m -> T.toLower (T.strip m) == "postings") (roActivityMode ro)
      calc = if isPostings then CalcPostingsCount else CalcTransactionsCount
      iv = if interval_ ropts0 == NoInterval then Weeks 1 else interval_ ropts0
      dep = if isPostings then depth_ ropts0 else DepthSpec (Just 0) []
      ropts1 = ropts0 { balancecalc_ = calc, interval_ = iv, depth_ = dep }
  in case reportOptsToSpec today ropts1 of
       Left err -> jsonError (T.pack err)
       Right rspec1 ->
         let rep = multiBalanceReport rspec1 j
             title = if isPostings then "Posting Activity" else "Transaction Activity"
         in case outFormat ro of
              "json" ->
                let spans = prDates rep
                    counts =
                      [ let amt = prrAmounts (prTotals rep) !! i
                            cnt = case amounts amt of
                              (a:_) -> round (aquantity a) :: Int
                              []    -> 0
                        in object
                             [ "period" .= reportPeriodName ropts1 spans sp
                             , "span"   .= toJSON sp
                             , "count"  .= cnt
                             ]
                      | (i, sp) <- zip [0..] spans ]
                in ["ok" .= True, "data" .= object
                     [ "mode"    .= (if isPostings then ("postings" :: T.Text) else "transactions")
                     , "periods" .= counts
                     , "report"  .= toJSON rep
                     ]]
              _ -> renderMultiBalanceOutput title ro today rspec1 j rep

-- ---------------------------------------------------------------------------
-- Self-contained Ridders XIRR (matches Hledger.Cli.Xirr with zero extra deps)

data IrrError
  = IrrNothingPutIn
  | IrrAllOnOneDay Day
  | IrrNotBracketed
  | IrrSearchFailed
  deriving (Eq, Show)

xirr :: Day -> [(Day, Quantity)] -> Either IrrError Double
xirr referenceDay cf0 = case cf of
  [] -> Right 0
  _ | all ((< 0) . snd) cf -> Right (-100)
    | all ((> 0) . snd) cf -> Left IrrNothingPutIn
  (d, _) : _ | all ((== d) . fst) cf ->
    let qs = map snd cf
    in if abs (sum qs) <= maximum (map abs qs) / (10 ^ (10 :: Int))
         then Right 0
         else Left (IrrAllOnOneDay d)
  _ ->
    let lo = 1e-12
        hi = 10000.0
        flo = npv lo
        fhi = npv hi
    in if isNaN flo || isNaN fhi || (flo > 0 && fhi > 0) || (flo < 0 && fhi < 0)
         then Left IrrNotBracketed
         else case riddersSearch 100 1e-5 lo flo hi fhi of
                Just r  -> Right ((r - 1.0) * 100.0)
                Nothing -> Left IrrSearchFailed
  where
    cf = filter ((/= 0) . snd) cf0
    cfyears :: [(Double, Double)]
    cfyears = [ (fromIntegral (diffDays referenceDay t) / 365.25, realToFrac q) | (t, q) <- cf ]
    npv :: Double -> Double
    npv rate = sum [ q * (rate ** yrs) | (yrs, q) <- cfyears ]

    riddersSearch :: Int -> Double -> Double -> Double -> Double -> Double -> Maybe Double
    riddersSearch 0 _ a _ b _ = Just ((a + b) / 2.0)
    riddersSearch n tol a fa b fb
      | abs (b - a) <= tol = Just ((a + b) / 2.0)
      | abs fa <= 1e-12    = Just a
      | abs fb <= 1e-12    = Just b
      | otherwise =
          let m  = 0.5 * (a + b)
              fm = npv m
              s  = sqrt (fm * fm - fa * fb)
          in if s == 0 || isNaN s
               then Just m
               else
                 let sign = if fa < fb then -1.0 else 1.0
                     x  = m + (m - a) * sign * fm / s
                     fx = npv x
                 in if abs fx <= 1e-12 || abs (x - m) <= tol
                      then Just x
                      else
                        -- Pick tightest bracketing interval among (a, m, x, b)
                        let (a', fa', b', fb')
                              | fm * fx < 0 = if m < x then (m, fm, x, fx) else (x, fx, m, fm)
                              | fa * fx < 0 = (a, fa, x, fx)
                              | fx * fb < 0 = (x, fx, b, fb)
                              | fa * fm < 0 = (a, fa, m, fm)
                              | otherwise   = (m, fm, b, fb)
                        in riddersSearch (n - 1) tol a' fa' b' fb'

-- | Strip costs and drop zero-valued amounts (including spurious empty-commodity zeros),
-- returning 'nullmixedamt' when nothing non-zero remains.
cleanMixedAmount :: MixedAmount -> MixedAmount
cleanMixedAmount ma =
  let nonZero = filter (not . amountIsZero) (amountsRaw (mixedAmountStripCosts ma))
  in if null nonZero then nullmixedamt else mixed nonZero

roundPct2 :: Double -> Maybe Double
roundPct2 x
  | isNaN x || isInfinite x = Nothing
  | otherwise = Just (fromIntegral (round (x * 100) :: Integer) / (100.0 :: Double))

-- ---------------------------------------------------------------------------
-- Holdings / Lots Report (leverages Hledger.Data.Lots & Hledger.Data.Valuation)

runHoldingsReport :: ReportOptionsJson -> Day -> ReportSpec -> Journal -> [Pair]
runHoldingsReport ro today rspec j =
  let ropts = _rsReportOpts rspec
      q = _rsQuery rspec
      showLots = fromMaybe False (roLots ro)
      styles = journalCommodityStylesWith HardRounding j
      oracle = journalPriceOracle (infer_prices_ ropts) j
      valDate = case queryDateSpan' q of
        DateSpan _ (Just e) -> addDays (-1) (fromEFDay e)
        _                   -> today
      mValComm = value_ ropts >>= valuationTypeValuationCommodity
      valType = fromMaybe (AtDate valDate mValComm) (value_ ropts)
      wd = whichDate ropts

      -- Filter real postings matching query on lot-tracked or asset/investment accounts
      matchedTxns = filter (matchesTransaction q) (jtxns j)
      -- Collect lot positions grouped by (displayedAccount, commodity)
      -- Each posting contributes: units, cost basis, acquisition dates, cashflows
      acctKey p = if showLots then paccount p else lotBaseAccount (paccount p)

      -- Gather postings belonging to non-gain, non-equity/revenue/expense asset/liability positions
      posPostings =
        [ (t, p, acctKey p, a)
        | t <- matchedTxns
        , p <- realPostings t
        , matchesPosting q p
        , not (isGainPosting p)
        , let mType = journalAccountType j (lotBaseAccount (paccount p))
        , mType `elem` [Just Asset, Just Cash, Just Liability, Nothing]
        , a <- amounts (pamount p)
        , isJust (acost a) || isJust (lotSubaccountName (paccount p)) || mType == Just Asset
        ]

      -- Group by (acctKey, commodity)
      grouped :: Map.Map (AccountName, CommoditySymbol) [(Transaction, Posting, Amount)]
      grouped = Map.fromListWith (flip (++))
        [ ((ak, acommodity a), [(t, p, a)]) | (t, p, ak, a) <- posPostings ]

      -- Compute realized gain per (acctKey, commodity), matching Hledger.Cli.Commands.Holdings:
      -- 1) For lot-tracked disposals (isDisposePosting with transacted cost & cost basis),
      --    compute basis - transacted directly on each disposal posting so multi-commodity
      --    brokerage accounts and per-lot views attribute gains to the exact (account, commodity).
      -- 2) Fallback for manual non-lot gain postings when the transaction disposes a single
      --    unambiguous (account, commodity).
      realizedByKey :: Map.Map (AccountName, CommoditySymbol) MixedAmount
      realizedByKey =
        let lotGains = Map.fromListWith maPlus
              [ ((acctKey p, acommodity a), mixed [basis] `maMinus` mixed [transacted])
              | t <- matchedTxns
              , p <- realPostings t
              , isDisposePosting p
              , matchesPosting q p
              , a <- amountsRaw (pamount p)
              , isJust (acost a)
              , isJust (cbCost =<< acostbasis a)
              , let basis = amountCostBasis a
                    transacted = amountCost a
              , acommodity basis == acommodity transacted
              ]
            manualGains = Map.fromListWith maPlus
              [ (k, maNegate (pamount gP))
              | t <- matchedTxns
              , let ps = realPostings t
                    gains = filter isGainPosting ps
                    hasLotDispose = any
                      (\p -> isDisposePosting p && any (\a -> isJust (acost a) && isJust (cbCost =<< acostbasis a)) (amountsRaw (pamount p)))
                      ps
              , not (null gains)
              , not hasLotDispose
              , let dispKeys = nub
                      [ (acctKey p, acommodity a)
                      | p <- ps
                      , not (isGainPosting p)
                      , isDisposePosting p || any (isJust . acost) (amountsRaw (pamount p))
                      , a <- amountsRaw (pamount p)
                      ]
              , [k] <- [dispKeys]
              , gP <- gains
              ]
        in Map.unionWith maPlus lotGains manualGains

      -- Average pool costs from Hledger.Data.Lots for fallback
      avgPoolCosts = journalAveragePoolCosts j (Just valDate)

      buildRow ((acct, comm), entries) =
        let unitsQty = sum [ aquantity a | (_, _, a) <- entries ]
            unitsAmt = styleAmounts styles (nullamt { acommodity = comm, aquantity = unitsQty })
            -- Skip cash-only zero-cost rows unless they have explicit lots or costs
            hasCostOrLot = any (\(_, p, a) -> isJust (acost a) || isJust (lotSubaccountName (paccount p))) entries
            -- Compute net cost basis across open units
            costMa0 = foldl maPlus nullmixedamt
              [ mixedAmountToCost styles ToCost (mixed [a]) | (_, _, a) <- entries ]
            costMa = if unitsQty == 0
                       then nullmixedamt
                       else case amounts costMa0 of
                              [] -> case Map.lookup (lotBaseAccount acct, comm) avgPoolCosts of
                                      Just uc -> styleAmounts styles (mixed [uc { aquantity = aquantity uc * unitsQty }])
                                      Nothing -> nullmixedamt
                              _  -> styleAmounts styles (mixedAmountStripCosts costMa0)
            unitCostAmt = case (unitsQty /= 0, amounts costMa) of
              (True, [ca]) -> Just (styleAmounts styles (ca { aquantity = aquantity ca / unitsQty }))
              _            -> Nothing
            -- Market valuation of open units
            valMa0 = if unitsQty == 0
                       then nullmixedamt
                       else mixedAmountApplyValuation oracle styles valDate today valDate valType (mixed [unitsAmt])
            valMa = styleAmounts styles (mixedAmountStripCosts valMa0)
            -- Check if actually priced (commodity changed or already in valuation currency)
            isPriced = unitsQty == 0 || any (\a -> acommodity a /= comm) (amounts valMa)
            marketPriceAmt = case (unitsQty /= 0 && isPriced, amounts valMa) of
              (True, [va]) -> Just (styleAmounts styles (va { aquantity = aquantity va / unitsQty }))
              _            -> Nothing
            ugainMa = if isPriced && maIsNonZero costMa && unitsQty /= 0
                        then styleAmounts styles (valMa `maMinus` costMa)
                        else nullmixedamt
            ugainPct :: Maybe Double
            ugainPct = case (amounts ugainMa, amounts costMa) of
              ([ug], [c]) | acommodity ug == acommodity c && aquantity c /= 0 ->
                Just (realToFrac (roundTo 2 (aquantity ug / abs (aquantity c) * 100)))
              _ -> Nothing
            -- Lot metadata from subaccount name or earliest acquisition posting
            mLotMeta = lotSubaccountName acct >>= \ln -> either (const Nothing) Just (parseLotName (const Nothing) ln)
            acqDates = [ postingDateOrDate2 wd p | (_, p, a) <- entries, aquantity a > 0 ]
            mAcqDate = (mLotMeta >>= cbDate) <|> (if null acqDates then Nothing else Just (minimum acqDates))
            mAge = fmap (diffDays valDate) mAcqDate
            mLabel = mLotMeta >>= cbLabel
            rgainMa = styleAmounts styles (cleanMixedAmount (Map.findWithDefault nullmixedamt (acct, comm) realizedByKey))
            -- Dated cash flows for XIRR (only when single cost/val commodity)
            mXirr = case (amounts costMa, amounts valMa) of
              ([c], [v]) | acommodity c == acommodity v && isPriced ->
                let flows =
                      [ (postingDateOrDate2 wd p, negate (aquantity ca))
                      | (_, p, a) <- entries
                      , ca <- amounts (mixedAmountToCost styles ToCost (mixed [a]))
                      , acommodity ca == acommodity c
                      ] ++ [ (valDate, aquantity v) | aquantity v /= 0 ]
                in either (const Nothing) Just (xirr valDate flows)
              _ -> Nothing
        in if not hasCostOrLot && not (fromMaybe False (roEmpty ro))
             then Nothing
             else if unitsQty == 0 && not (maIsNonZero rgainMa) && not (fromMaybe False (roEmpty ro))
             then Nothing
             else Just (acct, comm, mAcqDate, mAge, mLabel, unitsAmt, unitCostAmt, marketPriceAmt, costMa, valMa, ugainMa, ugainPct, rgainMa, mXirr, isPriced)

      builtRows = mapMaybe buildRow (Map.toAscList grouped)
      totalCost  = styleReport j (cleanMixedAmount (foldl maPlus nullmixedamt [ c | (_,_,_,_,_,_,_,_,c,_,_,_,_,_,_) <- builtRows ]))
      totalVal   = styleReport j (cleanMixedAmount (foldl maPlus nullmixedamt [ v | (_,_,_,_,_,_,_,_,_,v,_,_,_,_,p) <- builtRows, p ]))
      totalUgain = styleReport j (cleanMixedAmount (foldl maPlus nullmixedamt [ ug | (_,_,_,_,_,_,_,_,_,_,ug,_,_,_,_) <- builtRows ]))
      totalRgain = styleReport j (cleanMixedAmount (foldl maPlus nullmixedamt [ rg | (_,_,_,_,_,_,_,_,_,_,_,_,rg,_,_) <- builtRows ]))

      rowToJson (acct, comm, mDate, mAge, mLabel, units, mUC, mMP, cost, val, ug, mUgPct, rg, mIrr, isPriced) =
        let mWeight :: Maybe Double
            mWeight = case (amounts val, amounts totalVal) of
              ([v], [tv]) | isPriced && acommodity v == acommodity tv && aquantity tv /= 0 ->
                Just (realToFrac (roundTo 2 (aquantity v / aquantity tv * 100)))
              _ -> Nothing
        in object
             [ "account"           .= acct
             , "baseAccount"       .= lotBaseAccount acct
             , "commodity"         .= comm
             , "date"              .= mDate
             , "ageDays"           .= mAge
             , "lotLabel"          .= mLabel
             , "units"             .= toJSON units
             , "unitCost"          .= toJSON mUC
             , "marketPrice"       .= toJSON mMP
             , "costBasis"         .= toJSON cost
             , "marketValue"       .= (if isPriced then toJSON val else Null)
             , "weightPct"         .= mWeight
             , "unrealisedGain"    .= toJSON ug
             , "unrealisedGainPct" .= mUgPct
             , "realisedGain"      .= toJSON rg
             , "xirrPct"           .= fmap (\x -> fromIntegral (round (x * 100) :: Integer) / (100.0 :: Double)) mIrr
             ]
  in case outFormat ro of
       "json" ->
         ["ok" .= True, "data" .= object
           [ "asOf"   .= valDate
           , "lots"   .= showLots
           , "rows"   .= map rowToJson builtRows
           , "totals" .= object
               [ "costBasis"      .= toJSON totalCost
               , "marketValue"    .= toJSON totalVal
               , "unrealisedGain" .= toJSON totalUgain
               , "realisedGain"   .= toJSON totalRgain
               ]
           ]]
       fmt ->
         let hdrs = ["Account", "Commodity", "Date", "Units", "Cost Basis", "Market Value", "Unrealised Gain"]
             rows =
               [ [ acct, comm, maybe "" showDate mDate, showAmtT units
                 , showMa cost, if isPriced then showMa val else "", showMa ug ]
               | (acct, comm, mDate, _, _, units, _, _, cost, val, ug, _, _, _, isPriced) <- builtRows ]
             totRow = Just ["Total", "", "", "", showMa totalCost, showMa totalVal, showMa totalUgain]
         in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t])
                   (formatTableOutput fmt "Holdings" hdrs rows totRow)

-- ---------------------------------------------------------------------------
-- ROI Report (IRR & TWR, matching Hledger.Cli.Commands.Roi)

runRoiReport :: ReportOptionsJson -> Day -> ReportSpec -> Journal -> [Pair]
runRoiReport ro today rspec j =
  let ropts = _rsReportOpts rspec
      invPat = fromMaybe "" (roInvestment ro)
      pnlPat = fromMaybe "" (roPnl ro)
  in if T.null (T.strip invPat)
       then jsonError "roi requires options.investment (e.g. \"acct:assets:investments\")"
       else
         case (parseQuery today invPat, if T.null (T.strip pnlPat) then Right (None, []) else parseQuery today pnlPat) of
           (Left err, _) -> jsonError ("bad investment query: " <> T.pack err)
           (_, Left err) -> jsonError ("bad pnl query: " <> T.pack err)
           (Right (invQ0, _), Right (pnlQ0, _)) ->
             let invQ = simplifyQuery (And [queryFromFlags ropts { period_ = PeriodAll }, invQ0])
                 pnlQ = if pnlQ0 == None then None else simplifyQuery (And [queryFromFlags ropts { period_ = PeriodAll }, pnlQ0])
                 filteredj = filterJournalTransactions invQ j
                 trans = jtxns filteredj
             in if null trans
                  then jsonError "No relevant transactions found for investment query"
                  else
                    let styles = journalCommodityStylesWith HardRounding j
                        oracle = journalPriceOracle (infer_prices_ ropts) j
                        wd = whichDate ropts
                        isInv = matchesPosting invQ
                        isPnl p = not (isInv p) && matchesPosting pnlQ p
                        convOp = conversionop_ ropts
                        valType = value_ ropts <|> Just (AtEnd Nothing)

                        holdingsByDay =
                          Map.fromAscList . drop 1 . scanl (\(_, acc) (d, a) -> (d, acc `maPlus` a)) (fromGregorian 1900 1 1, nullmixedamt) . Map.toAscList $
                          Map.fromListWith maPlus
                            [ (postingDateOrDate2 wd p, maybe id (mixedAmountToCost styles) convOp (pamount p))
                            | t <- trans, p <- realPostings t, isInv p ]
                        holdingsAt d = maybe nullmixedamt snd (Map.lookupLE d holdingsByDay)

                        tradePrices = Map.fromListWith Map.union
                          [ (pdcommodity pd, Map.singleton (postingDateOrDate2 wd p) (pdamount pd))
                          | t <- trans, p <- realPostings t, isInv p, a <- amounts (pamount p)
                          , Just pd <- [amountPriceDirectiveFromCost (postingDateOrDate2 wd p) a] ]
                        latestTradePrice c d = Map.lookup c tradePrices >>= fmap snd . Map.lookupLE d

                        valueOn periodLast d amt0 =
                          let amt1 = cleanMixedAmount amt0
                              val0 = case valType of
                                Just vt -> mixedAmountApplyValuation oracle styles periodLast today d vt amt1
                                Nothing -> amt1
                              -- Fallback to latest trade price for unpriced commodities
                              fallback = mixed
                                [ case latestTradePrice (acommodity a) d of
                                    Just pr | acommodity a /= acommodity pr -> pr { aquantity = aquantity pr * aquantity a }
                                    _ -> a
                                | a <- amountsRaw (mixedAmountStripCosts val0)
                                , not (amountIsZero a)
                                ]
                          in styleAmounts styles (cleanMixedAmount fallback)

                        extractSingleQty ma = case amountsRaw (mixedAmountStripCosts ma) of
                          []  -> Right (0 :: Quantity)
                          [a] -> Right (aquantity a)
                          as  -> let nonZero = filter (not . amountIsZero) as
                                 in case nonZero of
                                      []  -> Right 0
                                      [a] -> Right (aquantity a)
                                      _   -> Left ("mixed currencies in ROI calculation: " ++ T.unpack (showMa ma))

                        (fullSpan, mPart) = reportSpan filteredj rspec
                        subSpans = case mPart of
                          Nothing -> [fullSpan]
                          Just dp ->
                            let ds = dayPartitionToDateSpans dp
                            in if null ds then [fullSpan] else ds

                        computePeriodData (DateSpan (Just bEF) (Just eEF)) =
                          let b = fromEFDay bEF
                              e = fromEFDay eEF
                              lastDay = addDays (-1) e
                              valBefore = valueOn lastDay (addDays (-1) b) (holdingsAt (addDays (-1) b))
                              valAfter  = valueOn lastDay lastDay (holdingsAt lastDay)
                              flows =
                                [ (d, netFlow)
                                | t <- trans
                                , let ps = realPostings t
                                      byDay = Map.fromListWith (flip (++)) [ (postingDateOrDate2 wd p, [p]) | p <- ps, isInv p ]
                                      pnlAmt = sumPostings (filter isPnl ps)
                                , (i, (d, invps)) <- zip [0 :: Int ..] (Map.toAscList byDay)
                                , d >= b, d <= lastDay
                                , let cost = valueOn lastDay d (mixedAmountToCost styles ToCost (sumPostings invps))
                                      gain = if i == 0 then maNegate (valueOn lastDay d pnlAmt) else nullmixedamt
                                      netFlow = styleAmounts styles (cleanMixedAmount (maNegate (cost `maMinus` gain)))
                                , maIsNonZero netFlow
                                ]
                              totalCf  = styleAmounts styles (cleanMixedAmount (foldl maPlus nullmixedamt (map snd flows)))
                              totalPnl = styleAmounts styles (cleanMixedAmount ((valAfter `maMinus` valBefore) `maPlus` totalCf))
                              -- Compute XIRR
                              eIrr = do
                                vb <- extractSingleQty valBefore
                                va <- extractSingleQty valAfter
                                cfs <- traverse (\(d, ma) -> (\q' -> (d, q')) <$> extractSingleQty ma) flows
                                let allFlows = [ (b, negate vb) | vb /= 0 ] ++ cfs ++ [ (e, va) | va /= 0 ]
                                case xirr e allFlows of
                                  Left err -> Left (show err)
                                  Right r  -> Right r
                              -- Compute TWR across sub-intervals split by cash flow dates
                              eTwr = do
                                vb <- extractSingleQty valBefore
                                va <- extractSingleQty valAfter
                                let cfDates = nubSort (map fst flows)
                                    cfMap = Map.fromListWith maPlus flows
                                    step prevVal [] = Right (if prevVal == 0 then 1.0 else realToFrac va / realToFrac prevVal)
                                    step prevVal (d : ds) = do
                                      vBeforeCf <- extractSingleQty (valueOn lastDay (addDays (-1) d) (holdingsAt (addDays (-1) d)))
                                      cfAmt     <- extractSingleQty (Map.findWithDefault nullmixedamt d cfMap)
                                      let subRet = if prevVal == 0 then 1.0 else realToFrac vBeforeCf / realToFrac prevVal
                                          nextStart = vBeforeCf - cfAmt
                                      rest <- step nextStart ds
                                      pure (subRet * rest)
                                prod <- step vb cfDates
                                let days = fromIntegral (max 1 (diffDays e b)) :: Double
                                    totalTwr = (prod - 1.0) * 100.0
                                    annTwr   = if prod <= 0 then -100.0 else ((prod ** (365.25 / days)) - 1.0) * 100.0
                                Right (totalTwr, annTwr)
                              mIrrVal = either (const Nothing) roundPct2 eIrr
                              mTwrTot = either (const Nothing) (roundPct2 . fst) eTwr
                              mTwrAnn = either (const Nothing) (roundPct2 . snd) eTwr
                              pairs =
                                [ "begin"         .= b
                                , "end"           .= lastDay
                                , "valueBefore"   .= toJSON valBefore
                                , "valueAfter"    .= toJSON valAfter
                                , "cashflow"      .= toJSON totalCf
                                , "pnl"           .= toJSON totalPnl
                                , "irrPct"        .= toJSON mIrrVal
                                , "irrError"      .= either (toJSON . T.pack) (const Null) eIrr
                                , "twrTotalPct"   .= toJSON mTwrTot
                                , "twrAnnualPct"  .= toJSON mTwrAnn
                                , "twrError"      .= either (toJSON . T.pack) (const Null) eTwr
                                , "cashflows"     .= [ object ["date" .= d, "amount" .= toJSON ma] | (d, ma) <- flows ]
                                ]
                              rowCells =
                                [ showDate b
                                , showDate lastDay
                                , showMa valBefore
                                , showMa totalCf
                                , showMa valAfter
                                , showMa totalPnl
                                , maybe "" (\x -> T.pack (show x) <> "%") mIrrVal
                                , maybe "" (\x -> T.pack (show x) <> "%") mTwrTot
                                , maybe "" (\x -> T.pack (show x) <> "%") mTwrAnn
                                ]
                          in (pairs, rowCells)
                        computePeriodData _ =
                          ( ["error" .= ("undefined date span" :: T.Text)]
                          , ["", "", "", "", "", "", "", "", ""]
                          )

                        (fullPairs, fullRow) = computePeriodData fullSpan
                        periodResults = map computePeriodData subSpans
                        periodObjs = map (object . fst) periodResults
                    in case outFormat ro of
                         "json" ->
                           ["ok" .= True, "data" .= object (fullPairs ++ ["periods" .= periodObjs])]
                         fmt ->
                           let hdrs = ["Begin", "End", "Value Before", "Cashflow", "Value After", "PnL", "IRR", "TWR Total", "TWR Annual"]
                               rows = map snd periodResults
                               totRow = if length periodResults > 1 then Just fullRow else Nothing
                           in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t])
                                     (formatTableOutput fmt "Return on Investment" hdrs rows totRow)

-- ---------------------------------------------------------------------------
-- Close Report (closing / opening / retain / assign / assert generator)

runCloseReport :: ReportOptionsJson -> Day -> ReportSpec -> Journal -> [Pair]
runCloseReport ro today rspec j =
  let mode = T.toLower (T.strip (fromMaybe "clopen" (roCloseMode ro)))
      ropts = _rsReportOpts rspec
      (sp, _) = reportSpan j rspec
      closeDate = case sp of
        DateSpan _ (Just e) -> addDays (-1) (fromEFDay e)
        _ -> case journalDateSpan False j of
               DateSpan _ (Just e) -> addDays (-1) (fromEFDay e)
               _                   -> today
      openDate = addDays 1 closeDate
      balRspec = rspec { _rsReportOpts = ropts { accountlistmode_ = ALFlat, empty_ = False } }
      (rows, total) = styleReport j (balanceReport balRspec j)
      nonZeroRows = [ (acct, ma) | (acct, _, _, ma) <- rows, maIsNonZero ma ]

      closeAcct  = fromMaybe "equity:opening/closing balances" (roCloseAccount ro)
      openAcct   = fromMaybe closeAcct (roOpenAccount ro)
      retainAcct = fromMaybe "equity:retained earnings" (roRetainAccount ro)
      closeDesc  = fromMaybe "closing balances" (roCloseDescription ro)
      openDesc   = fromMaybe "opening balances" (roOpenDescription ro)
      assertType = fromMaybe "=" (roAssertionType ro)
      (isTotal, isIncl) = fromMaybe (False, False) (parseBalanceAssertionType (T.unpack assertType))

      mkPost acct ma mAssert = nullposting
        { paccount = acct
        , pamount = ma
        , pbalanceassertion = mAssert
        }
      mkAssert amt = BalanceAssertion
        { baamount = amt
        , batotal = isTotal
        , bainclusive = isIncl
        , baposition = SourcePos "" (mkPos 1) (mkPos 1)
        }

      buildCloseTxn desc targetAcct =
        let ps = [ mkPost acct (maNegate ma) Nothing | (acct, ma) <- nonZeroRows ]
                 ++ [ mkPost targetAcct total Nothing | maIsNonZero total ]
        in nulltransaction { tdate = closeDate, tdescription = desc, tpostings = ps }

      buildOpenTxn desc targetAcct =
        let ps = [ mkPost acct ma Nothing | (acct, ma) <- nonZeroRows ]
                 ++ [ mkPost targetAcct (maNegate total) Nothing | maIsNonZero total ]
        in nulltransaction { tdate = openDate, tdescription = desc, tpostings = ps }

      buildAssertTxn desc =
        let ps = [ mkPost acct nullmixedamt (Just (mkAssert a))
                 | (acct, ma) <- nonZeroRows
                 , a <- amounts (mixedAmountStripCosts ma) ]
        in nulltransaction { tdate = closeDate, tdescription = desc, tpostings = ps }

      buildAssignTxn desc =
        let ps = [ mkPost acct ma (Just (mkAssert a))
                 | (acct, ma) <- nonZeroRows
                 , a <- amounts (mixedAmountStripCosts ma) ]
                 ++ [ mkPost openAcct (maNegate total) Nothing | maIsNonZero total ]
        in nulltransaction { tdate = openDate, tdescription = desc, tpostings = ps }

      eTxns = case mode of
        "clopen" -> Right [ buildCloseTxn closeDesc closeAcct, buildOpenTxn openDesc openAcct ]
        "close"  -> Right [ buildCloseTxn closeDesc closeAcct ]
        "open"   -> Right [ buildOpenTxn openDesc openAcct ]
        "retain" -> Right [ buildCloseTxn (fromMaybe "retain earnings" (roCloseDescription ro)) retainAcct ]
        "assert" -> Right [ buildAssertTxn (fromMaybe "balance assertions" (roCloseDescription ro)) ]
        "assign" -> Right [ buildAssignTxn (fromMaybe "opening balances" (roOpenDescription ro)) ]
        other    -> Left ("unknown closeMode \"" ++ T.unpack other ++ "\" (expected clopen, close, open, retain, assert, or assign)")
  in case eTxns of
       Left err -> jsonError (T.pack err)
       Right txns ->
         let rendered = T.concat (map showTransaction txns)
         in case outFormat ro of
              "txt"    -> ["ok" .= True, "data" .= rendered]
              "ledger" -> ["ok" .= True, "data" .= T.concat (map showTransactionLedger txns)]
              _        -> ["ok" .= True, "data" .= object
                            [ "mode"         .= mode
                            , "closeDate"    .= closeDate
                            , "openDate"     .= openDate
                            , "transactions" .= toJSON txns
                            , "text"         .= rendered
                            ]]

-- ---------------------------------------------------------------------------
-- Main report dispatcher

runReportImpl :: Int -> String -> String -> String -> IO [Pair]
runReportImpl handle reportName queryStr optionsStr = do
  mEntry <- lookupHandle handle
  case mEntry of
    Nothing -> pure invalidHandleError
    Just (HandleEntry journal0 _ _ _) ->
      case parseReportOptionsFrom optionsStr of
        Left err -> pure (jsonError ("bad report options: " <> T.pack err))
        Right ro ->
          case tokenizeQuery queryStr of
            Left err -> pure (jsonError (T.pack err))
            Right queryWords -> do
              defaultToday <- currentLocalDay
              let today = fromMaybe defaultToday (roToday ro)
                  journal = case roPivot ro of
                    Just piv | not (T.null (T.strip piv)) -> journalPivot (T.strip piv) journal0
                    _                                     -> journal0
              -- Reports that handle query words specially before reportOptsToSpec:
              case reportName of
                "check"       -> pure (runCheckReport False today ro queryWords journal)
                "checkstrict" -> pure (runCheckReport True  today ro queryWords journal)
                "aregister"   -> pure (runAregisterReport ro today queryWords journal)
                _ ->
                  case buildReportSpec today ro queryWords of
                    Left err -> pure (jsonError (T.pack err))
                    Right (rspec, hasMultiInterval) ->
                      pure (dispatchReport reportName ro today rspec hasMultiInterval queryWords journal)

dispatchReport
  :: String
  -> ReportOptionsJson
  -> Day
  -> ReportSpec
  -> Bool
  -> [T.Text]
  -> Journal
  -> [Pair]
dispatchReport reportName ro today rspec hasMultiInterval queryWords journal =
  let ropts = _rsReportOpts rspec
  in case reportName of
    "accounts" -> runAccountsReport ro rspec queryWords journal
    "balance" ->
      if hasMultiInterval
        then renderMultiBalanceOutput "Balance" ro today rspec journal (styleReport journal (multiBalanceReport rspec journal))
        else renderBalanceOutput "Balance" ro today rspec journal (styleReport journal (balanceReport rspec journal))
    "multibalance" ->
      renderMultiBalanceOutput "Multi-Period Balance" ro today rspec journal (styleReport journal (multiBalanceReport rspec journal))
    "balancesheet" ->
      renderCompoundOutput "Balance Sheet" ro today rspec journal (balanceSheetReport (roBalanceAccum ro) rspec journal)
    "balancesheetequity" ->
      renderCompoundOutput "Balance Sheet with Equity" ro today rspec journal (balanceSheetEquityReport (roBalanceAccum ro) rspec journal)
    "bse" ->
      renderCompoundOutput "Balance Sheet with Equity" ro today rspec journal (balanceSheetEquityReport (roBalanceAccum ro) rspec journal)
    "incomestatement" ->
      renderCompoundOutput "Income Statement" ro today rspec journal (incomeStatementReport (roBalanceAccum ro) rspec journal)
    "cashflow" ->
      renderCompoundOutput "Cashflow Statement" ro today rspec journal (cashflowReport (roBalanceAccum ro) rspec journal)
    "register" ->
      let rep :: PostingsReport
          rep = styleReport journal (postingsReport rspec journal)
      in case outFormat ro of
           "json" -> ["ok" .= True, "data" .= toJSON rep]
           fmt ->
             let hdrs = ["Date", "Description", "Account", "Amount", "Total"]
                 rows =
                   [ [ maybe "" showDate md, fromMaybe "" mdesc, paccount p, showMa (pamount p), showMa tot ]
                   | (md, _, mdesc, p, tot) <- rep ]
             in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t])
                       (formatTableOutput fmt "Register" hdrs rows Nothing)
    "print" ->
      let txns = entriesReport rspec (journalApplyValuationFromOpts rspec journal)
      in case outFormat ro of
           "json"   -> ["ok" .= True, "data" .= toJSON txns]
           "txt"    -> ["ok" .= True, "data" .= T.concat (map showTransaction txns)]
           "ledger" -> ["ok" .= True, "data" .= T.concat (map showTransactionLedger txns)]
           fmt ->
             let hdrs = ["Date", "Status", "Code", "Description", "Account", "Amount", "Comment"]
                 rows =
                   [ [ showDate (tdate t), T.pack (show (tstatus t)), tcode t, tdescription t
                     , paccount p, showMa (pamount p), pcomment p ]
                   | t <- txns, p <- tpostings t ]
             in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t])
                       (formatTableOutput fmt "Transactions" hdrs rows Nothing)
    "printtext" ->
      let txns = entriesReport rspec (journalApplyValuationFromOpts rspec journal)
          rendered = case outFormat ro of
            "ledger" -> T.concat (map showTransactionLedger txns)
            _        -> T.concat (map showTransaction txns)
      in ["ok" .= True, "data" .= rendered]
    "prices"      -> runPricesReport ro rspec journal
    "payees"      -> runPayeesReport ro rspec journal
    "commodities" -> runCommoditiesReport ro rspec journal
    "tags"        -> runTagsReport ro rspec journal
    "descriptions" ->
      let txns = entriesReport rspec journal
      in ["ok" .= True, "data" .= nubSort (map tdescription txns)]
    "codes" ->
      let txns = entriesReport rspec journal
          cs = map tcode txns
          res = if fromMaybe False (roEmpty ro) then nubSort cs else nubSort (filter (not . T.null) cs)
      in ["ok" .= True, "data" .= res]
    "notes" ->
      let txns = entriesReport rspec journal
          ns = map transactionNote txns
          res = if fromMaybe False (roEmpty ro) then nubSort ns else nubSort (filter (not . T.null) ns)
      in ["ok" .= True, "data" .= res]
    "files" ->
      let filesList =
            [ object
                [ "path"  .= cleanSourceName (jfpath jf)
                , "depth" .= jfdepth jf
                , "lines" .= length (T.lines (jftext jf))
                ]
            | jf <- jfiles journal ]
          auxList =
            [ object
                [ "path"     .= cleanSourceName f
                , "includes" .= map cleanSourceName incs
                ]
            | (f, incs) <- jauxfiles journal ]
      in ["ok" .= True, "data" .= object ["files" .= filesList, "auxFiles" .= auxList]]
    "accounttypes" ->
      ["ok" .= True, "data" .=
        [ object [ "account" .= a, "type" .= fmap accountTypeName (journalAccountType journal a) ]
        | a <- journalAccountNamesUsed journal ]]
    "stats"    -> runStatsReport ro today rspec journal
    "activity" -> runActivityReport ro today rspec journal
    "holdings" -> runHoldingsReport ro today rspec journal
    "lots"     -> runHoldingsReport ro { roLots = Just (fromMaybe True (roLots ro)) } today rspec journal
    "roi"      -> runRoiReport ro today rspec journal
    "close"    -> runCloseReport ro today rspec journal
    "budget" ->
      let qspan0 = queryDateSpan' (_rsQuery rspec)
          (budgetPeriod, reportspan) = resolveBudgetSpan today qspan0 journal
          iv = if interval_ ropts /= NoInterval then interval_ ropts else inferBudgetInterval journal
          ropts' = ropts
            { interval_ = iv
            , period_   = if period_ ropts == PeriodAll then budgetPeriod else period_ ropts
            }
          bopts = defbalancingopts { ignore_assertions_ = True }
      in case reportOptsToSpec today ropts' of
           Left err -> jsonError ("bad query: " <> T.pack err)
           Right budgetRspec ->
             let rep = styleReport journal (Lib.budgetReport budgetRspec bopts reportspan journal)
             in case outFormat ro of
                  "json"  -> ["ok" .= True, "data" .= toJSON rep]
                  "chart" -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (budgetReportToChart "Budget" (_rsReportOpts budgetRspec) journal rep)]
                  "svg"   -> ["ok" .= True, "data" .= chartPayload (roSvg ro) (Just today) (budgetReportToChart "Budget" (_rsReportOpts budgetRspec) journal rep)]
                  fmt ->
                    let (h, rs, mt) = budgetTableRows (_rsReportOpts budgetRspec) rep
                    in either (jsonError . T.pack) (\t -> ["ok" .= True, "data" .= t])
                              (formatTableOutput fmt "Budget" h rs mt)
    "chart" ->
      let target = T.unpack (T.toLower (T.strip (fromMaybe "balance" (roChartReport ro))))
          roChart = ro { roFormat = Just "chart" }
      in if target == "chart"
           then jsonError "chartReport cannot be \"chart\""
           else dispatchReport target roChart today rspec hasMultiInterval queryWords journal
    other -> jsonError ("unknown report: " <> T.pack other)
