{- | Phase-1 UTxO plan (design-history.md D13, D14): ADA-only transactions whose
inputs come from earlier outputs or from pre-run funding sources, lovelace
values worked out backwards, and a clean-up phase that consolidates leftovers.

Allocation is greedy in arrival order. An input reuses the oldest earlier output
that is at least @lag@ old and whose depth still allows extension; otherwise it
becomes a new funding source, funded before the run starts, so nothing is
replenished during the run. A transaction's depth is 0 if it spends only sources
and otherwise one more than its deepest parent; outputs of transactions at the
maximum depth are not reused (they are left for clean-up).

Values: each transaction needs @fee bound + Σ output needs@ from its inputs,
split equally among them. A consumed output must carry its share of its
consumer's need; any other output is @min@ (txflow sizes it); one output per
transaction is @change@ (an unconsumed one when possible). Bounds are
conservative (unlimited tADA on Musashi): over-funding costs nothing and the
clean-up phase recovers it.
-}
module Leios.TxGen.Plan (
    PlanConfig (..),
    defaultPlanConfig,
    Ref (..),
    OutValue (..),
    PlannedTx (..),
    CleanupTx (..),
    Plan (..),
    PlanStats (..),
    planWorkload,
    naturalSizeEstimate,
) where

import Data.Int (Int64)
import Data.IntMap.Strict qualified as IM
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Sequence (Seq, ViewL (..), viewl, (|>))
import Data.Sequence qualified as Seq
import Leios.TxGen.Shape (ShapeRow (..))

data PlanConfig = PlanConfig
    { pcLagMs :: !Int64
    -- ^ minimum age of an output before a later transaction may spend it
    , pcMaxDepth :: !Int
    -- ^ longest dependency chain allowed (one rejection orphans its descendants)
    , pcFeeUpperBound :: !Int64
    -- ^ lovelace; default is mainnet's @minFeeA × maxTxSize + minFeeB@
    , pcMinUtxoUpperBound :: !Int64
    -- ^ lovelace; bound on any phase-1 output's minimum ADA
    , pcCleanupDelayMs :: !Int64
    -- ^ settling time before each clean-up level
    , pcCleanupBatch :: !Int
    -- ^ inputs per clean-up transaction (at least 2)
    , pcPadMarginBytes :: !Int64
    -- ^ pad only when the target exceeds the natural-size estimate by this much
    , pcMaxTxSize :: !Int64
    , pcPadOvershootBytes :: !Int64
    {- ^ txflow pads in 64-byte metadata chunks and so overshoots a target (by up
    to 70 bytes, measured 2026-11-23); padding targets are capped this far below
    'pcMaxTxSize' so the built transaction stays within it
    -}
    , pcAttributionBytes :: !Int64
    {- ^ bytes txflow's mandatory label-674 attribution adds to a padded
    transaction (67–72 measured, median 71; 2026-11-23). Accepted overhead
    (Brian): padding aims at the mainnet size plus this, so that the built size
    minus the attribution matches mainnet (design-history.md D18)
    -}
    , pcPadOvershootMeanBytes :: !Int64
    {- ^ mean of txflow's padding overshoot (uniform over about 4–70 bytes, mean
    36, measured); subtracted so built sizes center on the target
    -}
    , pcAttributionAuxOnlyBytes :: !Int64
    {- ^ bytes the attribution adds when it is a transaction's only auxiliary
    data: the whole map plus the body's auxiliary-data hash (102–107 measured,
    median 106)
    -}
    , pcInlineDatums :: !Bool
    , pcMaxMetadataBytes :: !Int64
    {- ^ metadata beyond this moves into padding (txflow's code caps metadata at
    8192 encoded bytes; padding is also auxiliary data, so the size is unchanged)
    -}
    }
    -- \^ emit inline datums (txflow's IR does not implement @datum@ yet; off by default)

    deriving (Eq, Show)

defaultPlanConfig :: PlanConfig
defaultPlanConfig =
    PlanConfig
        { pcLagMs = 60000
        , pcMaxDepth = 50
        , pcFeeUpperBound = 44 * 16384 + 155381
        , pcMinUtxoUpperBound = 2000000
        , pcCleanupDelayMs = 120000
        , pcCleanupBatch = 100
        , pcPadMarginBytes = 16
        , pcMaxTxSize = 16384
        , pcPadOvershootBytes = 80
        , pcAttributionBytes = 70
        , pcPadOvershootMeanBytes = 36
        , pcAttributionAuxOnlyBytes = 106
        , pcInlineDatums = False
        , pcMaxMetadataBytes = 8000
        }

data Ref
    = Source !Int
    | -- | workload transaction index, output index
      Output !Int !Int
    | -- | the single output of a clean-up transaction
      CleanupOutput !Int
    deriving (Eq, Ord, Show)

data OutValue = Explicit !Int64 | MinValue | ChangeValue
    deriving (Eq, Show)

data PlannedTx = PlannedTx
    { ptIndex :: !Int
    , ptTimeMs :: !Int64
    , ptRow :: !ShapeRow
    , ptInputs :: ![Ref]
    , ptDepth :: !Int
    , ptOutputs :: ![OutValue]
    , ptPadBytes :: !(Maybe Int64)
    , ptInlineDatums :: !Int
    , ptMetadataBytes :: !Int64
    {- ^ metadata emitted (the row's, capped at 'pcMaxMetadataBytes')
    ^ outputs (the first ones) given an inline datum
    -}
    }
    deriving (Eq, Show)

-- | Spends its inputs into one change output at the run wallet.
data CleanupTx = CleanupTx
    { ctIndex :: !Int
    , ctLevel :: !Int
    , ctTimeMs :: !Int64
    , ctInputs :: ![Ref]
    }
    deriving (Eq, Show)

data Plan = Plan
    { planSources :: ![Int64]
    -- ^ lovelace of each funding source, by source index
    , planTxs :: ![PlannedTx]
    , planCleanup :: ![CleanupTx]
    , planStats :: !PlanStats
    }
    deriving (Eq, Show)

data PlanStats = PlanStats
    { psTxs :: !Int
    , psInputs :: !Int
    , psInputsFromSources :: !Int
    , psSourceLovelace :: !Int64
    , psDepthMedian :: !Int
    , psDepthMax :: !Int
    , psLeftover :: !Int
    , psCleanupTxs :: !Int
    , psCleanupLevels :: !Int
    , psUnpadded :: !Int
    , psMetadataCapped :: !Int
    {- ^ transactions whose metadata exceeded 'pcMaxMetadataBytes' (the rest is padding)
    ^ transactions whose size target is not above the natural-size estimate
    -}
    }
    deriving (Eq, Show)

{- | Estimate of a phase-1 transaction's serialized size before padding, as
txflow materialises it (one signature, enterprise addresses, metadata as
planned).

Calibrated 2026-11-23 against 106 unpadded transactions that txflow
@materialise@ built (vendor/txflow at 5c0b0c2; journal/2026-11.md): least
squares gave @227.1 + 36.1 in + 39.0 out + 6.2 validity + 1.011 md + 5.9 [md > 0]@
with every residual within 2.6 bytes. Coefficients are rounded up so the
estimate errs high, then 'pcPadMarginBytes' keeps padding targets clear of it:
txflow rejects a @pad_bytes@ that does not exceed the natural size. The
inline-datum term is not calibrated (txflow has no datums yet).
-}
naturalSizeEstimate :: Bool -> Int64 -> ShapeRow -> Int64
naturalSizeEstimate datums md r =
    230
        + 37 * srInputs r
        + 40 * srOutputs r
        + (if datums then 40 * srOutputsInlineDatum r else 0)
        + (if md > 0 then md + md `div` 64 + 8 else 0)
        + 7 * srHasValidityStart r

{- | Padding target for a row, or none (design-history.md D18).

Sizes are compared without txflow's attribution, so the aim is a built size of
mainnet size + attribution. Two choices, whichever lands nearer the mainnet size:

* no padding: built size minus attribution is the natural size minus the
  attribution, which is 'pcAttributionAuxOnlyBytes' when the transaction has no
  other metadata (the attribution then brings the whole auxiliary data and its
  hash) and 'pcAttributionBytes' otherwise;
* padding to @p@, at least the natural size plus 'pcPadMarginBytes' (txflow
  rejects a target not above the natural size) and at most 'pcMaxTxSize' minus
  'pcPadOvershootBytes': built size ≈ @p@ + 'pcPadOvershootMeanBytes', minus
  'pcAttributionBytes'.
-}
choosePad :: PlanConfig -> Int64 -> ShapeRow -> Maybe Int64
choosePad cfg md row
    | p > cap = Nothing
    | abs (netPadded - goal) < abs (netUnpadded - goal) = Just p
    | otherwise = Nothing
  where
    goal = srSizeBytes row
    natural = naturalSizeEstimate (pcInlineDatums cfg) md row
    attrUnpadded = if md > 0 then pcAttributionBytes cfg else pcAttributionAuxOnlyBytes cfg
    netUnpadded = natural - attrUnpadded
    cap = pcMaxTxSize cfg - pcPadOvershootBytes cfg
    aim = goal + pcAttributionBytes cfg - pcPadOvershootMeanBytes cfg
    p = min cap (max aim (natural + pcPadMarginBytes cfg + 1))
    netPadded = p + pcPadOvershootMeanBytes cfg - pcAttributionBytes cfg

data Avail = Avail {avReady :: !Int64, avDepth :: !Int, avRef :: !Ref}

data Pre = Pre {preIndex :: !Int, preTime :: !Int64, preRow :: !ShapeRow, preInputs :: ![Ref], preDepth :: !Int}

nOutputs :: Pre -> Int
nOutputs = fromIntegral . srOutputs . preRow

-- | Plan the workload. The arrivals must be sorted by time.
planWorkload :: PlanConfig -> Int64 -> [(Int64, ShapeRow)] -> Plan
planWorkload cfg durMs arrivals =
    Plan
        { planSources = sourceValues
        , planTxs = txs
        , planCleanup = cleanups
        , planStats = stats
        }
  where
    (pres, nSources) = allocate cfg arrivals
    consumer = Map.fromList [(r, preIndex p) | p <- pres, r <- preInputs p]
    minU = pcMinUtxoUpperBound cfg
    -- lovelace each transaction asks of each of its inputs, filled in reverse order
    -- (a consumer always comes after its producer)
    shares = foldl addShare IM.empty (reverse pres)
    addShare m p =
        let need = pcFeeUpperBound cfg + sum [outNeed m (Output (preIndex p) j) | j <- [0 .. nOutputs p - 1]]
            k = fromIntegral (length (preInputs p))
         in IM.insert (preIndex p) ((need + k - 1) `div` k) m
    outNeed m r = maybe minU (\c -> max minU (m IM.! c)) (Map.lookup r consumer)
    sourceValues = [outNeed shares (Source s) | s <- [0 .. nSources - 1]]
    txs = map mkTx pres
    mkTx p =
        let i = preIndex p
            consumed = [Map.member (Output i j) consumer | j <- [0 .. nOutputs p - 1]]
            change = case [j | (j, False) <- zip [0 ..] consumed] of
                [] -> 0
                js -> last js
            value j c
                | j == change = ChangeValue
                | c = Explicit (outNeed shares (Output i j))
                | otherwise = MinValue
            row = preRow p
            pad = choosePad cfg md row
            datums = if pcInlineDatums cfg then fromIntegral (srOutputsInlineDatum row) else 0
            md = min (pcMaxMetadataBytes cfg) (srMetadataBytes row)
         in PlannedTx i (preTime p) row (preInputs p) (preDepth p) (zipWith value [0 ..] consumed) pad datums md
    leftovers =
        [Output (preIndex p) j | p <- pres, j <- [0 .. nOutputs p - 1], not (Map.member (Output (preIndex p) j) consumer)]
    lastTime = if null pres then 0 else preTime (last pres)
    step = max (pcLagMs cfg) (pcCleanupDelayMs cfg)
    cleanups = cleanupLevels (max 2 (pcCleanupBatch cfg)) step (max durMs lastTime + step) leftovers
    depths = sort (map preDepth pres)
    stats =
        PlanStats
            { psTxs = length pres
            , psInputs = sum (map (length . preInputs) pres)
            , psInputsFromSources = nSources
            , psSourceLovelace = sum sourceValues
            , psDepthMedian = if null depths then 0 else depths !! (length depths `div` 2)
            , psDepthMax = if null depths then 0 else last depths
            , psLeftover = length leftovers
            , psCleanupTxs = length cleanups
            , psCleanupLevels = if null cleanups then 0 else 1 + maximum (map ctLevel cleanups)
            , psUnpadded = length (filter (isNothing . ptPadBytes) txs)
            , psMetadataCapped = length [() | t <- txs, ptMetadataBytes t < srMetadataBytes (ptRow t)]
            }

allocate :: PlanConfig -> [(Int64, ShapeRow)] -> ([Pre], Int)
allocate cfg = go 0 0 Seq.empty []
  where
    go :: Int -> Int -> Seq Avail -> [Pre] -> [(Int64, ShapeRow)] -> ([Pre], Int)
    go _ nSrc _ acc [] = (reverse acc, nSrc)
    go i nSrc q acc ((t, row) : rest) =
        let k = fromIntegral (srInputs row)
            (taken, q', depth) = takeReady t k q
            nNew = k - length taken
            newRefs = map Source [nSrc .. nSrc + nNew - 1]
            outs = [Avail (t + pcLagMs cfg) depth (Output i j) | j <- [0 .. fromIntegral (srOutputs row) - 1]]
         in go (i + 1) (nSrc + nNew) (foldl (|>) q' outs) (Pre i t row (taken ++ newRefs) depth : acc) rest
    takeReady t = loop [] 0
      where
        loop acc d n q
            | n <= 0 = (reverse acc, q, d)
            | otherwise = case viewl q of
                a :< q'
                    | avReady a <= t ->
                        if avDepth a >= pcMaxDepth cfg
                            then loop acc d n q' -- too deep to extend; left for clean-up
                            else loop (avRef a : acc) (max d (avDepth a + 1)) (n - 1) q'
                _ -> (reverse acc, q, d)

-- | Consolidate leftovers in batches, level after level, until one output remains.
cleanupLevels :: Int -> Int64 -> Int64 -> [Ref] -> [CleanupTx]
cleanupLevels batch step = go 0 0
  where
    go level idx t refs
        | length refs <= 1 = []
        | otherwise =
            let cts = [CleanupTx (idx + b) level t chunk | (b, chunk) <- zip [0 ..] (chunksOf batch refs)]
             in cts ++ go (level + 1) (idx + length cts) (t + step) (map (CleanupOutput . ctIndex) cts)

chunksOf :: Int -> [a] -> [[a]]
chunksOf _ [] = []
chunksOf n xs = let (a, b) = splitAt n xs in a : chunksOf n b
