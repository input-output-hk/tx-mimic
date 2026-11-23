{-# LANGUAGE OverloadedStrings #-}

{- | Plan report: funding and clean-up overhead, chain depth, and an arrival
summary. The fidelity assessment is "Leios.TxGen.Fidelity".
-}
module Leios.TxGen.Report (
    renderReport,
    fanoFactor,
) where

import Data.ByteString.Builder (Builder, int64Dec, intDec, string7)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IM
import Leios.TxGen.Plan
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

renderReport :: Timing -> Int64 -> Plan -> Builder
renderReport timing durMs plan =
    mconcat
        [ "# txgen plan report (design-history.md D13, D18, D20, D22)\n"
        , "plan:\n"
        , kv 2 "transactions" (intDec (psTxs s))
        , kv 2 "inputs" (intDec (psInputs s))
        , kv 2 "funding_sources" (intDec (psInputsFromSources s))
        , kv 2 "inputs_from_sources_pct" (dbl (100 * ratio (psInputsFromSources s) (psInputs s)))
        , kv 2 "funding_lovelace" (int64Dec (psSourceLovelace s))
        , kv 2 "funding_required_lovelace" (int64Dec (psFundingRequired s) <> "  # upper bound the funding wallet must offer (sources + txflow's funding fee reserve + change)")
        , kv 2 "chain_depth_median" (intDec (psDepthMedian s))
        , kv 2 "chain_depth_max" (intDec (psDepthMax s))
        , kv 2 "leftover_outputs" (intDec (psLeftover s))
        , kv 2 "cleanup_transactions" (intDec (psCleanupTxs s))
        , kv 2 "cleanup_levels" (intDec (psCleanupLevels s))
        , kv 2 "unpadded_transactions" (intDec (psUnpadded s))
        , kv 2 "metadata_capped_transactions" (intDec (psMetadataCapped s))
        , kv 2 "setup_transactions" (intDec (psSetupTxs s))
        , kv 2 "asset_entries_clipped_rows" (intDec (psEntriesClipped s))
        , kv 2 "mint_clipped_rows" (intDec (psMintClipped s))
        , kv 2 "script_transactions" (intDec (psScriptTxs s) <> "  # with a burner run (txflow adds a fuel input and the shared collateral)")
        , kv 2 "script_steps_raised" (intDec (psStepsRaised s) <> "  # below the burner's floor or its ~239 steps per memory unit")
        , kv 2 "script_mem_raised" (intDec (psMemRaised s) <> "  # below the burner's floor or above ~20,000 steps per memory unit")
        , kv 2 "script_extra_input" (intDec (psFuelExtraInput s) <> "  # script rows with one input, which gain the fuel input")
        , kv 2 "pool_transactions" (intDec (psPoolTxs s))
        , kv 2 "pool_reference_script_bytes" (int64Dec (psPoolScriptBytes s))
        , kv 2 "pool_datum_outputs" (intDec (psPoolDatumOutputs s) <> "  # plain outputs read as datum-only reference inputs (txflow has no datums)")
        , kv 2 "reference_scripts_clipped_rows" (intDec (psRefScriptsClipped s))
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
    n = length txs
    times = map ptTimeMs txs
    impliedRate = fromIntegral n / (fromIntegral durMs / 1000)
    fanoLine (label, w) = kv 4 label (maybe "null" dbl (fanoFactor durMs w times))
    kv ind key val = string7 (replicate ind ' ') <> string7 key <> ": " <> val <> "\n"
    dbl x = string7 (showFFloat (Just 3) (x :: Double) "")
    ratio :: Int -> Int -> Double
    ratio a b = if b == 0 then 0 else fromIntegral a / fromIntegral b
