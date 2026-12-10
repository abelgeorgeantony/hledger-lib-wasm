{-# LANGUAGE OverloadedStrings #-}
module Bridge.Charts
  ( renderChartSvg
  , chartPayload
  , balanceReportToChart
  , multiBalanceReportToChart
  , compoundReportToChart
  , budgetReportToChart
  , formatTableOutput
  ) where

import Data.Aeson (Value, object, toJSON, (.=))
import Data.List (nub)
import Data.Maybe (fromMaybe)
import qualified Data.Map.Strict as Map
import qualified Data.Text as T
import qualified Data.Text.Lazy as TL
import Data.Time.Calendar (Day)
import Text.Blaze.Html5 (toHtml)
import Text.Blaze.Svg.Renderer.Text (renderSvg)

import Hledger.Data.Amount (amounts, mixedAmountStripCosts, nullamt)
import Hledger.Data.Journal (journalAccountType, journalCommodityStylesWith)
import Hledger.Data.Types
  ( Amount(..), CommoditySymbol, DateSpan(..), Journal, MixedAmount, Rounding(..)
  , Quantity
  )
import Hledger.Reports.BalanceReport (BalanceReport)
import Hledger.Reports.BudgetReport (BudgetReport, BudgetCell)
import Hledger.Reports.MultiBalanceReport (MultiBalanceReport)
import Hledger.Reports.ReportOptions (ReportOpts(..), reportPeriodName)
import Hledger.Reports.ReportTypes
  ( CompoundPeriodicReport(..), DisplayName(..), PeriodicReport(..), PeriodicReportRow(..)
  )
import Hledger.Write.Chart
  ( BarLayout(..), Chart(..), ChartLabel(..), Mark(..), Panel(..), Series(..)
  , SeriesRole(..), Summary(..), SummaryKind(..), XAxis(..), chartAsCsv
  )
import Hledger.Write.Chart.Svg (SvgOptions(..), chartSvgMarkupWith, defaultSvgOptions)
import Hledger.Write.Csv (CSV, printCSV, printTSV)
import Hledger.Write.Html (Html, htmlAsText, titledTableHtml)
import Hledger.Write.Spreadsheet (Cell(..), Emphasis(..), NumLines(..), Style(..), defaultCell, headerCell)

import Bridge.Options (SvgOptsJson(..))

-- ---------------------------------------------------------------------------
-- Chart rendering

buildSvgOptions :: Maybe SvgOptsJson -> Maybe Day -> SvgOptions
buildSvgOptions Nothing mToday = defaultSvgOptions { svgToday = mToday }
buildSvgOptions (Just s) mToday = defaultSvgOptions
  { svgStyles     = fromMaybe (svgStyles defaultSvgOptions)     (svgOptStyles s)
  , svgDark       = fromMaybe (svgDark defaultSvgOptions)       (svgOptDark s)
  , svgWidth      = fromMaybe (svgWidth defaultSvgOptions)      (svgOptWidth s)
  , svgPlotHeight = fromMaybe (svgPlotHeight defaultSvgOptions) (svgOptPlotHeight s)
  , svgDateScale  = fromMaybe (svgDateScale defaultSvgOptions)  (svgOptDateScale s)
  , svgToday      = mToday
  , svgIds        = fromMaybe (svgIds defaultSvgOptions)        (svgOptIds s)
  }

renderChartSvg :: Maybe SvgOptsJson -> Maybe Day -> Chart -> T.Text
renderChartSvg mOpts mToday chart =
  TL.toStrict . (<> "\n") . TL.replace "><" ">\n<" . renderSvg $
    chartSvgMarkupWith (buildSvgOptions mOpts mToday) chart

chartPayload :: Maybe SvgOptsJson -> Maybe Day -> Chart -> Value
chartPayload mOpts mToday chart = object
  [ "chart" .= toJSON chart
  , "svg"   .= renderChartSvg mOpts mToday chart
  , "csv"   .= TL.toStrict (printCSV (chartAsCsv chart))
  ]

-- ---------------------------------------------------------------------------
-- Chart builders from hledger reports

unitForCommodity :: Journal -> CommoditySymbol -> Amount
unitForCommodity j c =
  let styles = journalCommodityStylesWith HardRounding j
      st = Map.findWithDefault (astyle nullamt) c styles
  in nullamt { acommodity = c, aquantity = 1, astyle = st }

qtyForCommodity :: CommoditySymbol -> MixedAmount -> Maybe Quantity
qtyForCommodity c ma =
  let matching = [ aquantity a | a <- amounts (mixedAmountStripCosts ma), acommodity a == c ]
  in case matching of
       [] -> Nothing
       xs -> let s = sum xs in if s == 0 then Nothing else Just s

allCommoditiesIn :: [MixedAmount] -> [CommoditySymbol]
allCommoditiesIn mas =
  let cs = nub [ acommodity a | ma <- mas, a <- amounts (mixedAmountStripCosts ma), aquantity a /= 0 ]
  in if null cs then [""] else cs

mkAccountLabel :: Journal -> T.Text -> T.Text -> Int -> ChartLabel
mkAccountLabel j fullName shortName indent = ChartLabel
  { lbFull     = fullName
  , lbShort    = shortName
  , lbIndent   = indent
  , lbType     = journalAccountType j fullName
  , lbAccount  = True
  , lbTipLines = []
  }

mkPlainLabel :: T.Text -> ChartLabel
mkPlainLabel name = ChartLabel
  { lbFull     = name
  , lbShort    = name
  , lbIndent   = 0
  , lbType     = Nothing
  , lbAccount  = False
  , lbTipLines = []
  }

balanceReportToChart :: T.Text -> Journal -> BalanceReport -> Chart
balanceReportToChart title j (rows, total) =
  let labels = [ mkAccountLabel j full disp indent | (full, disp, indent, _) <- rows ]
      rowAmts = [ ma | (_, _, _, ma) <- rows ]
      comms = allCommoditiesIn (total : rowAmts)
      panels =
        [ let vals = map (qtyForCommodity c) rowAmts
              totAmt = case qtyForCommodity c total of
                         Just q  -> (unitForCommodity j c) { aquantity = q }
                         Nothing -> (unitForCommodity j c) { aquantity = 0 }
              s = Series
                    { seLabel  = mkPlainLabel title
                    , seRole   = SeriesItem
                    , seMark   = MarkBar
                    , seValues = vals
                    , seGroup  = 0
                    , seSign   = 1
                    }
          in Panel
               { pnUnit        = unitForCommodity j c
               , pnSeries      = [s]
               , pnGroupNames  = []
               , pnScale       = Nothing
               , pnLayout      = Diverging
               , pnCounts      = False
               , pnSummary     = [Summary SummaryTotal "Total" totAmt]
               , pnValueLabels = []
               }
        | c <- comms
        ]
  in Chart
       { chTitle  = title
       , chXAxis  = XCategories labels
       , chPanels = panels
       , chNotes  = []
       }

multiBalanceReportToChart :: T.Text -> ReportOpts -> Journal -> MultiBalanceReport -> Chart
multiBalanceReportToChart title ropts j (PeriodicReport spans rows totals) =
  let xPeriods = [ (sp, reportPeriodName ropts spans sp) | sp <- spans ]
      allMas = prrAmounts totals ++ concatMap prrAmounts rows
      comms = allCommoditiesIn allMas
      isSingleCol = length spans <= 1
      panels =
        [ let itemSeries =
                [ Series
                    { seLabel  = mkAccountLabel j (displayFull (prrName r)) (displayName (prrName r)) (displayIndent (prrName r))
                    , seRole   = SeriesItem
                    , seMark   = MarkBar
                    , seValues = map (qtyForCommodity c) (prrAmounts r)
                    , seGroup  = 0
                    , seSign   = 1
                    }
                | r <- rows
                , any (/= Nothing) (map (qtyForCommodity c) (prrAmounts r))
                ]
              totalSeries =
                if length itemSeries > 1 && not isSingleCol
                  then [ Series
                           { seLabel  = mkPlainLabel "Total"
                           , seRole   = SeriesTotal
                           , seMark   = MarkLine
                           , seValues = map (qtyForCommodity c) (prrAmounts totals)
                           , seGroup  = 0
                           , seSign   = 1
                           }
                       ]
                  else []
              totSum = case qtyForCommodity c (prrTotal totals) of
                         Just q  -> [Summary SummaryTotal "Total" ((unitForCommodity j c) { aquantity = q })]
                         Nothing -> []
          in Panel
               { pnUnit        = unitForCommodity j c
               , pnSeries      = itemSeries ++ totalSeries
               , pnGroupNames  = []
               , pnScale       = Nothing
               , pnLayout      = Diverging
               , pnCounts      = False
               , pnSummary     = totSum
               , pnValueLabels = []
               }
        | c <- comms
        ]
  in Chart
       { chTitle  = title
       , chXAxis  = XPeriods xPeriods
       , chPanels = panels
       , chNotes  = []
       }

compoundReportToChart :: T.Text -> ReportOpts -> Journal -> CompoundPeriodicReport DisplayName MixedAmount -> Chart
compoundReportToChart title ropts j (CompoundPeriodicReport _ spans subreports totals) =
  let xPeriods = [ (sp, reportPeriodName ropts spans sp) | sp <- spans ]
      allMas = prrAmounts totals ++ concat [ prrAmounts (prTotals sub) | (_, sub, _) <- subreports ]
      comms = allCommoditiesIn allMas
      panels =
        [ let secSeries =
                [ Series
                    { seLabel  = mkPlainLabel secTitle
                    , seRole   = SeriesItem
                    , seMark   = MarkBar
                    , seValues = map (qtyForCommodity c) (prrAmounts (prTotals sub))
                    , seGroup  = idx
                    , seSign   = if incTotal then 1 else -1
                    }
                | (idx, (secTitle, sub, incTotal)) <- zip [0 :: Int ..] subreports
                ]
              netSeries =
                [ Series
                    { seLabel  = mkPlainLabel "Net"
                    , seRole   = SeriesTotal
                    , seMark   = MarkLine
                    , seValues = map (qtyForCommodity c) (prrAmounts totals)
                    , seGroup  = 0
                    , seSign   = 1
                    }
                | length subreports > 1
                ]
          in Panel
               { pnUnit        = unitForCommodity j c
               , pnSeries      = secSeries ++ netSeries
               , pnGroupNames  = [ t | (t, _, _) <- subreports ]
               , pnScale       = Nothing
               , pnLayout      = Grouped
               , pnCounts      = False
               , pnSummary     = []
               , pnValueLabels = []
               }
        | c <- comms
        ]
  in Chart
       { chTitle  = title
       , chXAxis  = XPeriods xPeriods
       , chPanels = panels
       , chNotes  = []
       }

budgetReportToChart :: T.Text -> ReportOpts -> Journal -> BudgetReport -> Chart
budgetReportToChart title ropts j (PeriodicReport spans rows totals) =
  let xPeriods = [ (sp, reportPeriodName ropts spans sp) | sp <- spans ]
      cellActual :: BudgetCell -> MixedAmount
      cellActual (mAct, _) = fromMaybe mempty mAct
      cellGoal :: BudgetCell -> MixedAmount
      cellGoal (_, mGoal) = fromMaybe mempty mGoal
      allMas = concatMap (\c -> [cellActual c, cellGoal c]) (prrAmounts totals ++ concatMap prrAmounts rows)
      comms = allCommoditiesIn allMas
      panels =
        [ let actualSeries = Series
                { seLabel  = mkPlainLabel "Actual"
                , seRole   = SeriesItem
                , seMark   = MarkBar
                , seValues = map (qtyForCommodity c . cellActual) (prrAmounts totals)
                , seGroup  = 0
                , seSign   = 1
                }
              budgetSeries = Series
                { seLabel  = mkPlainLabel "Budget"
                , seRole   = SeriesTotal
                , seMark   = MarkMarker
                , seValues = map (qtyForCommodity c . cellGoal) (prrAmounts totals)
                , seGroup  = 1
                , seSign   = 1
                }
          in Panel
               { pnUnit        = unitForCommodity j c
               , pnSeries      = [actualSeries, budgetSeries]
               , pnGroupNames  = ["Actual", "Budget"]
               , pnScale       = Nothing
               , pnLayout      = Grouped
               , pnCounts      = False
               , pnSummary     = []
               , pnValueLabels = []
               }
        | c <- comms
        ]
  in Chart
       { chTitle  = title
       , chXAxis  = XPeriods xPeriods
       , chPanels = panels
       , chNotes  = []
       }

-- ---------------------------------------------------------------------------
-- Native table output formats (CSV, TSV, HTML, TXT)

formatTableOutput
  :: T.Text          -- ^ output format ("csv", "tsv", "html", "txt")
  -> T.Text          -- ^ table title (used by html/txt)
  -> [T.Text]        -- ^ header row
  -> [[T.Text]]      -- ^ data rows
  -> Maybe [T.Text]  -- ^ optional total row
  -> Either String T.Text
formatTableOutput fmt title headers rows mTotal =
  let allCsv :: CSV
      allCsv = headers : rows ++ maybe [] (:[]) mTotal
  in case T.toLower (T.strip fmt) of
       "csv" -> Right (TL.toStrict (printCSV allCsv))
       "tsv" -> Right (TL.toStrict (printTSV allCsv))
       "html" ->
         let hdrCells  = map (fmap toHtml . headerCell) headers
             bodyRows  = map (map (\t -> defaultCell (toHtml t))) rows
             totalRows = case mTotal of
               Nothing -> []
               Just ts -> [map (\t -> (defaultCell (toHtml t)) { cellStyle = Body Total }) ts]
             table :: [[Cell NumLines Html]]
             table = hdrCells : bodyRows ++ totalRows
         in Right (htmlAsText (titledTableHtml title table))
       "txt" -> Right (renderPlainTextTable title headers rows mTotal)
       other -> Left ("unsupported output format: " ++ T.unpack other)

renderPlainTextTable :: T.Text -> [T.Text] -> [[T.Text]] -> Maybe [T.Text] -> T.Text
renderPlainTextTable title headers rows mTotal =
  let allRows = headers : rows ++ maybe [] (:[]) mTotal
      numCols = maximum (0 : map length allRows)
      padRow r = r ++ replicate (numCols - length r) ""
      padded = map padRow allRows
      widths = [ maximum (0 : [ T.length (r !! i) | r <- padded ]) | i <- [0 .. numCols - 1] ]
      fmtLine r = T.intercalate "  " [ T.justifyLeft w ' ' c | (w, c) <- zip widths (padRow r) ]
      sepLine = T.intercalate "  " [ T.replicate w "-" | w <- widths ]
      titleLines = if T.null title then [] else [title, ""]
      bodyLines = map fmtLine rows
      totalLines = case mTotal of
        Nothing -> []
        Just tr -> [sepLine, fmtLine tr]
  in T.unlines (titleLines ++ [fmtLine headers, sepLine] ++ bodyLines ++ totalLines)
