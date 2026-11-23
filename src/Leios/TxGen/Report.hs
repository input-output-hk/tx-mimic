{-# LANGUAGE OverloadedStrings #-}

{- | Plan report: funding and clean-up overhead, chain depth, and a first
fidelity summary (sampled workload vs shape table, arrivals vs timing spec).
Columns that phase 1 does not realize are reported as such.
-}
module Leios.TxGen.Report (
    renderReport,
    fanoFactor,
) where

import Data.ByteString.Builder (Builder, int64Dec, intDec, string7)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IM
import Leios.TxGen.Plan
import Leios.TxGen.Shape
import Leios.TxGen.Timing (Timing (..))
import Numeric (showFFloat)

{- | Variance-to-mean ratio of event counts in consecutive windows of @windowMs@
(1 for a Poisson process), or 'Nothing' if there are fewer than 4 windows.
-}
fanoFactor :: Int64 -> Int64 -> [Int64] -> Maybe Double
fanoFactor durMs windowMs times
    | nWin < 4 || null times = Nothing
    | otherwise = Just (var / mean)
  where
    nWin = fromIntegral (durMs `div` windowMs) :: Int
    counts = IM.fromListWith (+) [(fromIntegral (t `div` windowMs), 1 :: Int) | t <- times, t < fromIntegral nWin * windowMs]
    xs = [fromIntegral (IM.findWithDefault 0 w counts) | w <- [0 .. nWin - 1]] :: [Double]
    mean = sum xs / fromIntegral nWin
    var = sum [(x - mean) ^ (2 :: Int) | x <- xs] / fromIntegral nWin

renderReport :: ShapeTable -> Timing -> Int64 -> Plan -> Builder
renderReport table timing durMs plan =
    mconcat
        [ "# txgen plan report (phase 1: ADA only; design-history.md D13)\n"
        , "plan:\n"
        , kv 2 "transactions" (intDec (psTxs s))
        , kv 2 "inputs" (intDec (psInputs s))
        , kv 2 "funding_sources" (intDec (psInputsFromSources s))
        , kv 2 "inputs_from_sources_pct" (dbl (100 * ratio (psInputsFromSources s) (psInputs s)))
        , kv 2 "funding_lovelace" (int64Dec (psSourceLovelace s))
        , kv 2 "chain_depth_median" (intDec (psDepthMedian s))
        , kv 2 "chain_depth_max" (intDec (psDepthMax s))
        , kv 2 "leftover_outputs" (intDec (psLeftover s))
        , kv 2 "cleanup_transactions" (intDec (psCleanupTxs s))
        , kv 2 "cleanup_levels" (intDec (psCleanupLevels s))
        , kv 2 "unpadded_transactions" (intDec (psUnpadded s))
        , kv 2 "metadata_capped_transactions" (intDec (psMetadataCapped s))
        , "fidelity:\n"
        , "  # weighted table mean vs mean over the planned workload\n"
        , foldMap meanLine meanColumns
        , "  not_realized_in_phase_1:  # share of planned transactions using the feature\n"
        , foldMap shareLine unrealized
        , kv 4 "any" (pct (\r -> any (\(_, f) -> f r > 0) unrealized))
        , "timing:\n"
        , kv 2 "duration_ms" (int64Dec durMs)
        , kv 2 "implied_rate_tx_per_s" (dbl impliedRate)
        , kv 2 "spec_mean_rate_tx_per_s" (dbl (tMeanRate timing))
        , kv 2 "scale_vs_spec" (dbl (impliedRate / tMeanRate timing))
        , "  fano_factor:  # variance/mean of arrivals per window; 1 = Poisson\n"
        , foldMap fanoLine [("60s", 60000), ("600s", 600000), ("3600s", 3600000)]
        ]
  where
    s = planStats plan
    txs = planTxs plan
    rows = map ptRow txs
    n = length rows
    times = map ptTimeMs txs
    impliedRate = fromIntegral n / (fromIntegral durMs / 1000)
    meanColumns =
        [ ("size_bytes", srSizeBytes)
        , ("n_inputs", srInputs)
        , ("n_outputs", srOutputs)
        , ("metadata_bytes", srMetadataBytes)
        , ("has_validity_start", srHasValidityStart)
        , ("n_outputs_inline_datum", srOutputsInlineDatum)
        ]
    datumsUnrealized = [("n_outputs_inline_datum", srOutputsInlineDatum) | sum (map ptInlineDatums txs) == 0]
    unrealized =
        datumsUnrealized
            ++ [ ("n_script_inputs", srScriptInputs)
               , ("n_outputs_script_address", srOutputsScriptAddress)
               , ("n_outputs_with_assets", srOutputsWithAssets)
               , ("n_mint_entries", srMintEntries)
               , ("n_ref_scripts", srRefScripts)
               , ("n_reference_inputs_datum_only", srRefInputsDatumOnly)
               , ("witness_script_bytes", srWitnessScriptBytes)
               ]
    meanLine (name, f) =
        "  "
            <> string7 name
            <> ": { table: "
            <> dbl (weightedMean f table)
            <> ", planned: "
            <> dbl (if n == 0 then 0 else sum (map (fromIntegral . f) rows) / fromIntegral n)
            <> " }\n"
    shareLine (name, f) = kv 4 name (pct (\r -> f r > 0))
    pct p = dbl (100 * ratio (length (filter p rows)) n)
    fanoLine (label, w) = kv 4 label (maybe "null" dbl (fanoFactor durMs w times))
    kv ind key val = string7 (replicate ind ' ') <> string7 key <> ": " <> val <> "\n"
    dbl x = string7 (showFFloat (Just 3) (x :: Double) "")
    ratio :: Int -> Int -> Double
    ratio a b = if b == 0 then 0 else fromIntegral a / fromIntegral b
