{-# LANGUAGE OverloadedStrings #-}

{- | Fidelity check (AGENTS.md § Statistical ground rules; design-history.md D18):
how faithfully a plan reproduces its shape table and its timing spec.

* __Columns.__ For each shape column, the two-sample Kolmogorov–Smirnov (KS)
  statistic — the largest gap between cumulative distributions — between the
  weighted table and (a) the /sampled/ rows (what the planner intended) and (b) the
  /realized/ values (what the plan emits, or what txflow built when a manifest is
  given). A realized column is graded 'Exact' when its KS is within the
  sampling-noise bound @c(α) √((n + m) / (n m))@ (α = 0.01 → c = 1.628; n planned
  transactions, m table rows), 'Approximate' when within 'fcApproxKs', and 'Off'
  otherwise. Columns the current phase does not generate are 'NotRealized'; their
  gap (KS as if realized as 0) is still reported. @size_bytes@ is compared in
  64-byte bins, txflow's padding granularity (Brian, 2026-11-23).
* __Joint structure.__ Pearson correlations of @log(1 + x)@ between pairs of
  realized columns, weighted table vs realized; graded by absolute difference.
* __Timing.__ Haar wavelet variance of arrival counts at dyadic time scales (the
  Abry–Veitch logscale diagram), for the planned arrivals and for
  'fcTimingPaths' independent simulations of the same timing spec with the same
  count and duration. The plan passes when at most 'fcTimingMaxOutside' of the
  scales fall outside the simulations' range. A Poisson reference (variance =
  expected count per bin) is shown for contrast.
* __Built sizes__ (with a txflow manifest): padded transactions reaching their
  target, overshoot, and excess of unpadded transactions over their mainnet size.

The check passes when no realized column or correlation is 'Off', the timing
passes, and (with a manifest) every padded transaction reaches its target.
-}
module Leios.TxGen.Fidelity (
    FidelityConfig (..),
    defaultFidelityConfig,
    Grade (..),
    ColumnResult (..),
    CorrelationResult (..),
    TimingScale (..),
    TimingResult (..),
    BuiltResult (..),
    Fidelity (..),
    assessFidelity,
    fidelityPasses,
    renderFidelity,
    ksStatistic,
    haarWaveletVariance,
) where

import Data.Array.Unboxed (UArray, accumArray, elems)
import Data.ByteString.Builder (Builder, int64Dec, intDec, string7)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IM
import Data.List (intersperse, sort, unfoldr)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Leios.TxGen.Manifest (BuiltTx (..))
import Leios.TxGen.Plan
import Leios.TxGen.Random (Gen, split)
import Leios.TxGen.Shape
import Leios.TxGen.Timing (Timing, arrivalTimes)
import Numeric (showFFloat)

data FidelityConfig = FidelityConfig
    { fcKsCoefficient :: !Double
    -- ^ c(α) of the two-sample KS bound; 1.628 for α = 0.01
    , fcApproxKs :: !Double
    -- ^ largest KS still graded 'Approximate'
    , fcExactCorr :: !Double
    -- ^ largest correlation difference graded 'Exact'
    , fcApproxCorr :: !Double
    -- ^ largest correlation difference graded 'Approximate'
    , fcTimingPaths :: !Int
    -- ^ simulated timing paths forming the reference band
    , fcTimingBaseMs :: !Int64
    -- ^ finest bin width for the wavelet variance
    , fcTimingMaxOutside :: !Double
    -- ^ fraction of scales allowed outside the band (at least one)
    }
    deriving (Eq, Show)

defaultFidelityConfig :: FidelityConfig
defaultFidelityConfig = FidelityConfig 1.628 0.10 0.05 0.10 39 1000 0.10

{- | 'Limited': a column realized only as far as txflow allows (one burner run
per transaction, so @n_script_inputs@ is 0 or 1), whose KS would be 'Off'. It
is reported but does not fail the check, and it is left out of the
correlations.
-}
data Grade = Exact | Approximate | Off | Limited | NotRealized
    deriving (Eq, Show)

data ColumnResult = ColumnResult
    { crName :: !String
    , crGrade :: !Grade
    , crKsSampled :: !Double
    , crKsRealized :: !Double
    , crBound :: !Double
    , crResolution :: !Int64
    , crTableMean :: !Double
    , crRealizedMean :: !Double
    }
    deriving (Eq, Show)

data CorrelationResult = CorrelationResult
    { corrPair :: !String
    , corrTable :: !Double
    , corrRealized :: !Double
    , corrGrade :: !Grade
    }
    deriving (Eq, Show)

data TimingScale = TimingScale
    { tsWidthMs :: !Int64
    , tsPlanned :: !Double
    , tsLow :: !Double
    , tsHigh :: !Double
    , tsPoisson :: !Double
    }
    deriving (Eq, Show)

data TimingResult = TimingResult
    { trScales :: ![TimingScale]
    , trOutside :: !Int
    , trAllowed :: !Int
    , trPass :: !Bool
    }
    deriving (Eq, Show)

data BuiltResult = BuiltResult
    { brMatched :: !Int
    , brPadded :: !Int
    , brPaddedReached :: !Int
    , brMaxOvershoot :: !Int64
    , brMeanAttribution :: !Double
    -- ^ mean bytes of txflow's attribution per transaction (excluded from sizes)
    , brPaddedExcess :: ![Int64]
    {- ^ padded transactions: built size without attribution minus the row's
    mainnet size, at percentiles 0, 5, 25, 50, 75, 95, 100
    -}
    , brUnpadded :: !Int
    , brUnpaddedExcess :: ![Int64]
    {- ^ unpadded transactions: built size without attribution minus the row's
    mainnet size, at percentiles 0, 5, 25, 50, 75, 95, 100
    -}
    , brUnpaddedOver :: !Int
    -- ^ unpadded transactions more than 16 bytes above their mainnet size
    , brUnpaddedUnder :: !Int
    -- ^ unpadded transactions more than 16 bytes below their mainnet size
    }
    deriving (Eq, Show)

data Fidelity = Fidelity
    { fColumns :: ![ColumnResult]
    , fCorrelations :: ![CorrelationResult]
    , fTiming :: !TimingResult
    , fBuilt :: !(Maybe BuiltResult)
    }
    deriving (Eq, Show)

fidelityPasses :: Fidelity -> Bool
fidelityPasses f =
    all ((/= Off) . crGrade) (fColumns f)
        && all ((/= Off) . corrGrade) (fCorrelations f)
        && trPass (fTiming f)
        && maybe True (\b -> brPaddedReached b == brPadded b) (fBuilt f)

{- | Two-sample KS statistic between an unweighted sample and a weighted
reference distribution.
-}
ksStatistic :: [Double] -> [(Double, Double)] -> Double
ksStatistic xs ref
    | n <= 0 || w <= 0 = 0
    | otherwise = snd (Map.foldl' step ((0, 0), 0) merged)
  where
    n = fromIntegral (length xs) :: Double
    w = sum (map snd ref)
    add (a, b) (c, d) = (a + c, b + d)
    merged =
        Map.unionWith
            add
            (Map.fromListWith add [(x, (1, 0)) | x <- xs])
            (Map.fromListWith add [(v, (0, wt)) | (v, wt) <- ref])
    step ((ca, cb), d) (a, b) =
        let ca' = ca + a
            cb' = cb + b
         in ((ca', cb'), max d (abs (ca' / n - cb' / w)))

{- | Haar wavelet variance of event counts: bins of @baseMs@, then doubling, while
at least 8 coefficients remain. Returns (bin width, variance); for a Poisson
process the variance equals the expected count per bin.
-}
haarWaveletVariance :: Int64 -> Int64 -> [Int64] -> [(Int64, Double)]
haarWaveletVariance durMs baseMs times = go baseMs (elems counts)
  where
    nb = fromIntegral (durMs `div` baseMs) :: Int
    counts =
        accumArray (+) 0 (0, max 0 (nb - 1)) [(fromIntegral (t `div` baseMs), 1) | t <- times, t < fromIntegral nb * baseMs] ::
            UArray Int Double
    go w cs
        | length cs < 16 = []
        | otherwise =
            let ps = pairs cs
                v = sum [(a - b) ^ (2 :: Int) | (a, b) <- ps] / (2 * fromIntegral (length ps))
             in (w, v) : go (2 * w) [a + b | (a, b) <- ps]
    pairs (a : b : rest) = (a, b) : pairs rest
    pairs _ = []

-- | Weighted Pearson correlation of (x, y, weight) triples.
weightedCorrelation :: [(Double, Double, Double)] -> Double
weightedCorrelation xs
    | sw <= 0 || vx <= 0 || vy <= 0 = 0
    | otherwise = cxy / sqrt (vx * vy)
  where
    sw = sum [w | (_, _, w) <- xs]
    mx = sum [w * x | (x, _, w) <- xs] / sw
    my = sum [w * y | (_, y, w) <- xs] / sw
    cxy = sum [w * (x - mx) * (y - my) | (x, y, w) <- xs] / sw
    vx = sum [w * (x - mx) ^ (2 :: Int) | (x, _, w) <- xs] / sw
    vy = sum [w * (y - my) ^ (2 :: Int) | (_, y, w) <- xs] / sw

{- | A shape column: its value in a table row and, when the current phase
generates it, its realized value in a planned transaction.
-}
data Column = Column
    { colName :: String
    , colResolution :: Int64
    -- ^ values are compared in bins of this width (1 = exact values)
    , colTable :: ShapeRow -> Int64
    , colRealized :: Maybe (PlannedTx -> Int64)
    , colLimited :: Bool
    -- ^ txflow cannot realize it fully ('Limited')
    }

{- | Assess a plan. @built@ maps workload transaction indices to what txflow
built (from a manifest), if available. Built sizes are compared without txflow's
attribution (accepted overhead): the planner pads to mainnet size plus the
attribution, so built size minus attribution is what should match the table.
-}
assessFidelity ::
    FidelityConfig ->
    ShapeTable ->
    Timing ->
    Double ->
    Int64 ->
    Gen ->
    Maybe (IM.IntMap BuiltTx) ->
    Plan ->
    Fidelity
assessFidelity cfg table timing startHour durMs gen built plan =
    Fidelity
        { fColumns = map assessColumn columns
        , fCorrelations = correlations
        , fTiming = assessTiming cfg timing startHour durMs gen (map ptTimeMs txs)
        , fBuilt = builtResult <$> built
        }
  where
    txs = planTxs plan
    rows = tableRows table
    n = length txs
    m = length rows
    bound = fcKsCoefficient cfg * sqrt (fromIntegral (n + m) / fromIntegral (max 1 (n * m)))
    datumsRealized = any ((> 0) . ptInlineDatums) txs
    -- phase 3: realized when the plan carries any script run or reference input
    scriptsRealized = any (\t -> isJust (ptCost t) || not (null (ptRefScripts t)) || not (null (ptDatumRefs t))) txs
    scriptsCol f = if scriptsRealized then Just f else Nothing
    costField f t = maybe 0 f (ptCost t)
    -- phase 2: assets are realized when the plan carries any (off with pcAssets = False)
    assetsRealized = any (\t -> not (all null (ptTokens t)) || not (null (ptMint t))) txs
    assetsCol f = if assetsRealized then Just f else Nothing
    realizedSize t = case built >>= IM.lookup (ptIndex t) of
        Just b -> btSize b - btAttribution b
        Nothing ->
            -- the planner's own expectation (Leios.TxGen.Plan.choosePad)
            let cfg' = defaultPlanConfig
             in case ptPadBytes t of
                    Just p -> p + pcPadOvershootMeanBytes cfg' - pcAttributionBytes cfg'
                    Nothing ->
                        ptNaturalSize t
                            - (if ptMetadataBytes t > 0 then pcAttributionBytes cfg' else pcAttributionAuxOnlyBytes cfg')
    column name res fromRow realized = Column name res fromRow realized False
    columns =
        [ -- graded at txflow's padding granularity: it pads in 64-byte metadata chunks (D18)
          column "size_bytes" 64 srSizeBytes (Just realizedSize)
        , -- txflow's burner fuel is an input too
          column "n_inputs" 1 srInputs (Just (\t -> fromIntegral (length (ptInputs t)) + maybe 0 (const 1) (ptCost t)))
        , column "n_outputs" 1 srOutputs (Just (fromIntegral . length . ptOutputs))
        , column "metadata_bytes" 1 srMetadataBytes (Just ptMetadataBytes)
        , column "has_validity_start" 1 srHasValidityStart (Just (srHasValidityStart . ptRow))
        , column "n_outputs_inline_datum" 1 srOutputsInlineDatum (if datumsRealized then Just (fromIntegral . ptInlineDatums) else Nothing)
        , column "n_outputs_with_assets" 1 srOutputsWithAssets (assetsCol (fromIntegral . length . filter (not . null) . ptTokens))
        , column "n_asset_entries" 1 srAssetEntries (assetsCol (fromIntegral . length . concat . ptTokens))
        , column "n_mint_entries" 1 srMintEntries (assetsCol (fromIntegral . length . ptMint))
        , column "n_outputs_script_address" 1 srOutputsScriptAddress Nothing
        , (column "n_script_inputs" 1 srScriptInputs (scriptsCol (maybe 0 (const 1) . ptCost))){colLimited = True}
        , column "exunits_mem" 1 srExunitsMem (scriptsCol (costField costMem))
        , column "exunits_steps" 1 srExunitsSteps (scriptsCol (costField costSteps))
        , column "n_ref_scripts" 1 srRefScripts (scriptsCol (fromIntegral . length . ptRefScripts))
        , -- the planner hits the middle of each grid-wide bin (Leios.TxGen.Plan.refScriptSizes)
          column "ref_script_bytes" (pcRefScriptGrid defaultPlanConfig) srRefScriptBytes (scriptsCol (sum . map snd . ptRefScripts))
        , column "n_reference_inputs_datum_only" 1 srRefInputsDatumOnly (scriptsCol (fromIntegral . length . ptDatumRefs))
        , column "witness_script_bytes" 1 srWitnessScriptBytes Nothing
        ]
    assessColumn c =
        let binned x = fromIntegral (x `div` colResolution c) :: Double
            sampled = map (binned . colTable c . ptRow) txs
            realizedRaw = map (fromMaybe (const 0) (colRealized c)) txs
            realized = map binned realizedRaw
            ref = [(binned (colTable c r), fromIntegral (srWeight r)) | r <- rows]
            ksR = ksStatistic realized ref
            grade
                | isNothing (colRealized c) = NotRealized
                | ksR <= bound = Exact
                | ksR <= fcApproxKs cfg = Approximate
                | colLimited c = Limited
                | otherwise = Off
         in ColumnResult
                { crName = colName c
                , crGrade = grade
                , crKsSampled = ksStatistic sampled ref
                , crKsRealized = ksR
                , crBound = bound
                , crTableMean = weightedMean (colTable c) table
                , crResolution = colResolution c
                , crRealizedMean = if n == 0 then 0 else fromIntegral (sum realizedRaw) / fromIntegral n
                }
    realizedCols = [(colName c, colTable c, f) | c <- columns, colName c /= "has_validity_start", not (colLimited c), Just f <- [colRealized c]]
    correlations =
        [ CorrelationResult (na <> "~" <> nb) rt rr (gradeCorr (abs (rt - rr)))
        | (i, (na, ta, fa)) <- zip [0 :: Int ..] realizedCols
        , (j, (nb, tb, fb)) <- zip [0 ..] realizedCols
        , i < j
        , let rt = weightedCorrelation [(lg (ta r), lg (tb r), fromIntegral (srWeight r)) | r <- rows]
              rr = weightedCorrelation [(lg (fa t), lg (fb t), 1) | t <- txs]
        ]
    lg x = log (1 + fromIntegral x)
    gradeCorr d
        | d <= fcExactCorr cfg = Exact
        | d <= fcApproxCorr cfg = Approximate
        | otherwise = Off
    builtResult bmap =
        let matched = [(t, b) | t <- txs, Just b <- [IM.lookup (ptIndex t) bmap]]
            padded = [(p, btSize b) | (t, b) <- matched, Just p <- [ptPadBytes t]]
            net (t, b) = btSize b - btAttribution b - srSizeBytes (ptRow t)
            excess = sort [net tb | tb@(t, _) <- matched, isNothing (ptPadBytes t)]
            paddedExcess = sort [net tb | tb@(t, _) <- matched, isJust (ptPadBytes t)]
            pctl xs q = if null xs then 0 else xs !! min (length xs - 1) (floor (q * fromIntegral (length xs) :: Double))
            percentiles xs = map (pctl xs) [0, 0.05, 0.25, 0.5, 0.75, 0.95, 1]
         in BuiltResult
                { brMatched = length matched
                , brPadded = length padded
                , brPaddedReached = length [() | (p, b) <- padded, b >= p]
                , brMaxOvershoot = maximum (0 : [b - p | (p, b) <- padded])
                , brMeanAttribution =
                    if null matched then 0 else sum [fromIntegral (btAttribution b) | (_, b) <- matched] / fromIntegral (length matched)
                , brUnpadded = length excess
                , brPaddedExcess = percentiles paddedExcess
                , brUnpaddedExcess = percentiles excess
                , brUnpaddedOver = length (filter (> 16) excess)
                , brUnpaddedUnder = length (filter (< -16) excess)
                }

assessTiming :: FidelityConfig -> Timing -> Double -> Int64 -> Gen -> [Int64] -> TimingResult
assessTiming cfg timing startHour durMs gen0 planned =
    TimingResult
        { trScales = scales
        , trOutside = outside
        , trAllowed = allowed
        , trPass = outside <= allowed
        }
  where
    n = length planned
    base = fcTimingBaseMs cfg
    plannedWv = haarWaveletVariance durMs base planned
    gens = take (fcTimingPaths cfg) (unfoldr (Just . split) gen0)
    simWvs = [haarWaveletVariance durMs base (fst (arrivalTimes timing startHour durMs n g)) | g <- gens]
    perScale = Map.fromListWith (++) [(w, [v]) | wv <- simWvs, (w, v) <- wv]
    rate = fromIntegral n / fromIntegral durMs -- arrivals per ms
    scales =
        [ TimingScale w v (minimum vs) (maximum vs) (rate * fromIntegral w)
        | (w, v) <- plannedWv
        , Just vs <- [Map.lookup w perScale]
        ]
    outside = length [() | s <- scales, tsPlanned s < tsLow s || tsPlanned s > tsHigh s]
    allowed = max 1 (floor (fcTimingMaxOutside cfg * fromIntegral (length scales)))

renderFidelity :: Fidelity -> Builder
renderFidelity f =
    mconcat
        [ "fidelity:\n"
        , "  verdict: " <> (if fidelityPasses f then "pass" else "fail") <> "\n"
        , "  # KS: largest gap between cumulative distributions (table vs sampled, table vs realized).\n"
        , "  # exact: within the 1% sampling-noise bound; approximate: KS <= 0.10; off: beyond.\n"
        , "  # size_bytes is compared in 64-byte bins (txflow's padding granularity), ref_script_bytes in 512-byte bins.\n"
        , "  # limited: realized only as far as txflow allows (one burner run per tx); reported, not failing.\n"
        , "  columns:\n"
        , foldMap column (fColumns f)
        , "  correlations:  # Pearson of log(1+x), weighted table vs realized\n"
        , foldMap correlation (fCorrelations f)
        , "  timing:  # Haar wavelet variance of arrivals per bin width; band from simulated spec paths\n"
        , "    verdict: " <> (if trPass t then "pass" else "fail") <> "\n"
        , "    scales_outside_band: " <> intDec (trOutside t) <> "\n"
        , "    allowed_outside: " <> intDec (trAllowed t) <> "\n"
        , "    scales:\n"
        , foldMap scale (trScales t)
        , maybe "" built (fBuilt f)
        ]
  where
    t = fTiming f
    column c =
        "    "
            <> string7 (crName c)
            <> ": { grade: "
            <> grade (crGrade c)
            <> ", ks_sampled: "
            <> dbl (crKsSampled c)
            <> ", ks_realized: "
            <> dbl (crKsRealized c)
            <> ", bound: "
            <> dbl (crBound c)
            <> (if crResolution c > 1 then ", resolution_bytes: " <> int64Dec (crResolution c) else "")
            <> ", mean_table: "
            <> dbl (crTableMean c)
            <> ", mean_realized: "
            <> dbl (crRealizedMean c)
            <> " }\n"
    correlation c =
        "    "
            <> string7 (corrPair c)
            <> ": { grade: "
            <> grade (corrGrade c)
            <> ", table: "
            <> dbl (corrTable c)
            <> ", realized: "
            <> dbl (corrRealized c)
            <> " }\n"
    scale s =
        "      - { width_ms: "
            <> int64Dec (tsWidthMs s)
            <> ", planned: "
            <> dbl (tsPlanned s)
            <> ", band: ["
            <> dbl (tsLow s)
            <> ", "
            <> dbl (tsHigh s)
            <> "], poisson: "
            <> dbl (tsPoisson s)
            <> (if tsPlanned s < tsLow s || tsPlanned s > tsHigh s then ", outside: true" else "")
            <> " }\n"
    built b =
        mconcat
            [ "  built:  # sizes txflow materialised\n"
            , "    matched_transactions: " <> intDec (brMatched b) <> "\n"
            , "    padded: " <> intDec (brPadded b) <> "\n"
            , "    padded_reached_target: " <> intDec (brPaddedReached b) <> "\n"
            , "    max_overshoot_bytes: " <> int64Dec (brMaxOvershoot b) <> "\n"
            , "    padded_excess_bytes_p0_5_25_50_75_95_100: [" <> mconcat (intersperse ", " (map int64Dec (brPaddedExcess b))) <> "]  # built minus attribution minus mainnet size\n"
            , "    mean_attribution_bytes: " <> dbl (brMeanAttribution b) <> "  # txflow's label 674; excluded from sizes\n"
            , "    unpadded: " <> intDec (brUnpadded b) <> "\n"
            , "    unpadded_excess_bytes_p0_5_25_50_75_95_100: [" <> mconcat (intersperse ", " (map int64Dec (brUnpaddedExcess b))) <> "]  # built minus attribution minus mainnet size\n"
            , "    unpadded_over_16_bytes: " <> intDec (brUnpaddedOver b) <> "\n"
            , "    unpadded_under_16_bytes: " <> intDec (brUnpaddedUnder b) <> "\n"
            ]
    grade Exact = "exact"
    grade Approximate = "approximate"
    grade Off = "off"
    grade Limited = "limited"
    grade NotRealized = "not_realized"
    dbl x = string7 (showFFloat (Just 4) (x :: Double) "")
