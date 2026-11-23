{- | UTxO plan (design-history.md D13, D14, D20): transactions whose inputs come
from earlier outputs or from pre-run funding sources, native assets carried and
minted as the shape table says, lovelace values worked out backwards, a setup
phase that mints the token supply the workload needs, and a clean-up phase that
burns every leftover token and consolidates every leftover output.

__Timeline.__ Setup transactions are released at time 0; the workload starts
'pcSetupLeadMs' later (its arrival times are relative to that start); clean-up
follows the workload. Readiness compares absolute times.

__Allocation__ is greedy in arrival order. An input reuses the oldest earlier
output of the right kind that is at least @lag@ old and whose depth still allows
extension; otherwise it becomes a new funding source, funded before the run
starts. A transaction's depth is 0 if it spends only sources and setup outputs,
and otherwise one more than its deepest parent; outputs at the maximum depth are
left for clean-up.

__Native assets__ (phase 2). Assets are synthetic: asset @i@ is @a<i>@ under
policy @p<i mod P + 1>@ (time-lock policies, D20). A row with @A@ asset outputs
and @E@ asset entries places @E@ entries round-robin over a set @S@ of distinct
assets, so every asset in @S@ is placed, no output repeats an asset, and nothing
is left for @change@; @S@ is the @M@ assets the row mints plus one token input
holding @s@ distinct assets, @⌈E/A⌉ − M ≤ s ≤ E − M@ (none when the mints
suffice). A row with mint entries but no asset outputs burns a token input of
exactly @M@ assets. When no suitable token output is ready, a setup transaction
mints one.

__Values.__ Each transaction needs @fee bound + Σ output needs@ from its inputs,
split equally among them. A consumed output carries its share of its consumer's
need (at least its minimum ADA, which grows with its assets); any other output
is @min@ (txflow sizes it); one output per transaction is @change@. Bounds are
conservative: over-funding costs nothing on Musashi and clean-up recovers it.
-}
module Leios.TxGen.Plan (
    PlanConfig (..),
    defaultPlanConfig,
    Ref (..),
    OutValue (..),
    Holding (..),
    PlannedTx (..),
    SetupTx (..),
    CleanupTx (..),
    Plan (..),
    PlanStats (..),
    planWorkload,
    naturalSizeEstimate,
    txFeeBound,
    assetPolicy,
    assetName,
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
    -- ^ lovelace; fee bound of setup and clean-up transactions (@minFeeA × maxTxSize + minFeeB@)
    , pcMinFeeA :: !Int64
    , pcMinFeeB :: !Int64
    {- ^ the network's linear fee (Musashi: 44 per byte + 155381); a workload
    transaction's fee bound is 110% of this at its size bound ('txFeeBound')
    -}
    , pcMinUtxoUpperBound :: !Int64
    -- ^ lovelace; bound on an ADA-only output's minimum ADA
    , pcCoinsPerUtxoByte :: !Int64
    -- ^ for the minimum ADA of outputs holding assets
    , pcCleanupDelayMs :: !Int64
    -- ^ settling time before each clean-up level
    , pcCleanupBatch :: !Int
    -- ^ inputs per clean-up transaction (at least 2)
    , pcCleanupMaxBurn :: !Int
    -- ^ asset entries burned per clean-up transaction, at most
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
    -- ^ emit inline datums (txflow's IR does not implement @datum@ yet; off by default)
    , pcMaxMetadataBytes :: !Int64
    {- ^ metadata beyond this moves into padding (txflow's code caps metadata at
    8192 encoded bytes; padding is also auxiliary data, so the size is unchanged)
    -}
    , pcAssets :: !Bool
    -- ^ realize native assets (phase 2); off gives ADA-only transactions
    , pcPolicies :: !Int
    -- ^ number of synthetic time-lock policies
    , pcMintQuantity :: !Int64
    -- ^ units minted per asset (large, so repeated splitting never runs out)
    , pcMaxEntriesPerOutput :: !Int
    {- ^ asset entries per output, at most: keeps an output's value under the
    network's @maxValueSize@ (5000 bytes on Musashi)
    -}
    , pcCleanup :: !Bool
    {- ^ end with the clean-up phase (D14); off leaves leftovers, tokens
    included, at the run address (D21: Musashi is respun, so recovery may be moot)
    -}
    , pcPadding :: !Bool
    -- ^ pad to mainnet sizes (off only to calibrate 'naturalSizeEstimate')
    , pcSetupLeadMs :: !Int64
    -- ^ time from the setup releases to the workload's start (at least the lag)
    }
    deriving (Eq, Show)

defaultPlanConfig :: PlanConfig
defaultPlanConfig =
    PlanConfig
        { pcLagMs = 60000
        , pcMaxDepth = 50
        , pcFeeUpperBound = 44 * 16384 + 155381
        , pcMinFeeA = 44
        , pcMinFeeB = 155381
        , pcMinUtxoUpperBound = 1200000
        , pcCoinsPerUtxoByte = 4310
        , pcCleanupDelayMs = 120000
        , pcCleanupBatch = 100
        , pcCleanupMaxBurn = 150
        , pcPadMarginBytes = 16
        , pcMaxTxSize = 16384
        , pcPadOvershootBytes = 80
        , pcAttributionBytes = 70
        , pcPadOvershootMeanBytes = 36
        , pcAttributionAuxOnlyBytes = 106
        , pcInlineDatums = False
        , pcMaxMetadataBytes = 8000
        , pcAssets = True
        , pcPolicies = 16
        , pcMintQuantity = 1000000000000
        , pcMaxEntriesPerOutput = 200
        , pcCleanup = True
        , pcPadding = True
        , pcSetupLeadMs = 120000
        }

{- | Policy index (1-based) of a synthetic asset. Consecutive asset ids share a
policy in blocks of 'assetsPerPolicy', so the assets minted together (and the
outputs holding them) carry few policies, as multi-asset outputs on mainnet
mostly do (collections under one policy). ❓🤖 SCRUTINY: the shape table does not
record policies per output; the block size is an assumption (D20).
-}
assetPolicy :: Int -> Int -> Int
assetPolicy nPolicies a = (a `div` assetsPerPolicy) `mod` max 1 nPolicies + 1

-- | Synthetic assets per policy block ('assetPolicy').
assetsPerPolicy :: Int
assetsPerPolicy = 32

-- | Asset name of a synthetic asset.
assetName :: Int -> String
assetName a = 'a' : show a

data Ref
    = Source !Int
    | -- | workload transaction index, output index
      Output !Int !Int
    | -- | setup transaction index, output index
      SetupOutput !Int !Int
    | -- | the single output of a clean-up transaction
      CleanupOutput !Int
    deriving (Eq, Ord, Show)

data OutValue = Explicit !Int64 | MinValue | ChangeValue
    deriving (Eq, Show)

-- | An asset and a quantity.
data Holding = Holding {hAsset :: !Int, hQty :: !Int64}
    deriving (Eq, Ord, Show)

data PlannedTx = PlannedTx
    { ptIndex :: !Int
    , ptTimeMs :: !Int64
    -- ^ arrival, relative to the workload's start
    , ptRow :: !ShapeRow
    , ptInputs :: ![Ref]
    , ptDepth :: !Int
    , ptOutputs :: ![OutValue]
    , ptTokens :: ![[Holding]]
    {- ^ assets each output holds; the @change@ output's are implied (txflow
    gives it whatever the others leave)
    -}
    , ptMint :: ![Holding]
    -- ^ minted (positive) or burned (negative)
    , ptPadBytes :: !(Maybe Int64)
    , ptFeeBound :: !Int64
    -- ^ lovelace reserved for the fee ('txFeeBound')
    , ptInlineDatums :: !Int
    -- ^ outputs (the first ones) given an inline datum
    , ptMetadataBytes :: !Int64
    -- ^ metadata emitted (the row's, capped at 'pcMaxMetadataBytes')
    }
    deriving (Eq, Show)

{- | Mints a token supply for the workload: one input (a source), a token output
and an ADA change output; released at time 0.
-}
data SetupTx = SetupTx
    { stIndex :: !Int
    , stInput :: !Ref
    , stMint :: ![Holding]
    , stOutputs :: ![OutValue]
    -- ^ [token output, change]
    }
    deriving (Eq, Show)

{- | Spends its inputs into one change output at the run wallet, burning every
asset they hold.
-}
data CleanupTx = CleanupTx
    { ctIndex :: !Int
    , ctLevel :: !Int
    , ctTimeMs :: !Int64
    -- ^ absolute (setup releases at 0)
    , ctInputs :: ![Ref]
    , ctBurn :: ![Holding]
    }
    deriving (Eq, Show)

data Plan = Plan
    { planSources :: ![Int64]
    -- ^ lovelace of each funding source, by source index
    , planSetup :: ![SetupTx]
    , planTxs :: ![PlannedTx]
    , planCleanup :: ![CleanupTx]
    , planSetupLeadMs :: !Int64
    , planPolicies :: ![Int]
    -- ^ policy indices used
    , planPolicyCount :: !Int
    -- ^ 'pcPolicies': asset @i@ is under policy @i mod planPolicyCount + 1@
    , planStats :: !PlanStats
    }
    deriving (Eq, Show)

data PlanStats = PlanStats
    { psTxs :: !Int
    , psInputs :: !Int
    , psInputsFromSources :: !Int
    , psSourceLovelace :: !Int64
    , psFundingRequired :: !Int64
    {- ^ upper bound on the lovelace the funding wallet must offer: the sources,
    plus txflow's reserve of one maximum-size fee per funding transaction (at most
    200 sources each), plus 2 tADA for the minimum-ADA change (txflow
    specs/data-model.md § Chain context)
    -}
    , psDepthMedian :: !Int
    , psDepthMax :: !Int
    , psLeftover :: !Int
    , psCleanupTxs :: !Int
    , psCleanupLevels :: !Int
    , psUnpadded :: !Int
    -- ^ transactions not padded ('choosePad')
    , psMetadataCapped :: !Int
    -- ^ transactions whose metadata exceeded 'pcMaxMetadataBytes' (the rest is padding)
    , psSetupTxs :: !Int
    , psEntriesClipped :: !Int
    -- ^ rows whose asset entries exceeded 'pcMaxEntriesPerOutput' per asset output
    , psMintClipped :: !Int
    -- ^ rows minting more assets than they place (the excess is not minted)
    }
    deriving (Eq, Show)

{- | Estimate of a transaction's serialized size before padding, as txflow
materialises it (one signature, enterprise addresses, metadata and assets as
planned).

Calibrated 2026-11-23 against transactions that txflow @materialise@ built
unpadded (vendor/txflow at 5c0b0c2; journal/2026-11.md). ADA-only terms (106
transactions): @227.1 + 36.1 in + 39.0 out + 6.2 validity + 1.011 md + 5.9 [md >
0]@, every residual within 2.6 bytes. Asset terms (3,000 transactions, 1,726 with
assets): per output 14.2 bytes per entry and 30.6 per policy; per mint 16.5 per
entry and 42.9 per policy. Coefficients are rounded up; the estimate was at most
5 bytes below the built size. 'pcPadMarginBytes' keeps padding targets clear of
the estimate: txflow rejects a @pad_bytes@ that does not exceed the natural size.
The inline-datum term is not calibrated (txflow has no datums yet).
-}
naturalSizeEstimate :: Int -> Bool -> Int64 -> [[Holding]] -> [Holding] -> ShapeRow -> Int64
naturalSizeEstimate nPolicies datums md tokens mint r =
    230
        + 37 * srInputs r
        + 40 * srOutputs r
        + (if datums then 40 * srOutputsInlineDatum r else 0)
        + (if md > 0 then md + md `div` 64 + 8 else 0)
        + 7 * srHasValidityStart r
        + sum (map assetBytes tokens)
        + mintBytes mint
  where
    policies hs = fromIntegral (Map.size (Map.fromList [(assetPolicy nPolicies (hAsset h), ()) | h <- hs]))
    -- an entry: the asset name (a CBOR byte string) and its quantity (a CBOR integer)
    entry h = 1 + fromIntegral (length (assetName (hAsset h))) + cborIntBytes (hQty h)
    assetBytes [] = 0
    assetBytes hs = 4 + 31 * policies hs + sum (map entry hs)
    mintBytes [] = 0
    mintBytes hs = 4 + 43 * policies hs + sum (map ((+ 2) . entry) hs)

-- | Bytes of a CBOR-encoded integer.
cborIntBytes :: Int64 -> Int64
cborIntBytes x
    | n < 24 = 1
    | n < 256 = 2
    | n < 65536 = 3
    | n < 4294967296 = 5
    | otherwise = 9
  where
    n = if x < 0 then negate x - 1 else x

{- | Fee reserved for a workload transaction: 110% of the linear fee at its size
bound (the padding target plus the largest padding overshoot, or the natural-size
estimate plus a 64-byte margin). Fees are not refundable, but over-reserving only
locks value that clean-up recovers; the bound replaced a flat worst-case
(16384-byte) fee, which locked about 0.88 tADA per transaction and, compounded
along chains, 270,000 tADA for 100,000 transactions.
-}
txFeeBound :: PlanConfig -> Int64 -> Maybe Int64 -> Int64
txFeeBound cfg natural pad =
    let size = maybe (natural + 64) (+ pcPadOvershootBytes cfg) pad
     in (pcMinFeeA cfg * size + pcMinFeeB cfg) * 11 `div` 10

{- | Padding target for a transaction, or none (design-history.md D18).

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
choosePad :: PlanConfig -> Int64 -> Int64 -> ShapeRow -> Maybe Int64
choosePad cfg md natural row
    | p > cap = Nothing
    | abs (netPadded - goal) < abs (netUnpadded - goal) = Just p
    | otherwise = Nothing
  where
    goal = srSizeBytes row
    attrUnpadded = if md > 0 then pcAttributionBytes cfg else pcAttributionAuxOnlyBytes cfg
    netUnpadded = natural - attrUnpadded
    cap = pcMaxTxSize cfg - pcPadOvershootBytes cfg
    aim = goal + pcAttributionBytes cfg - pcPadOvershootMeanBytes cfg
    p = min cap (max aim (natural + pcPadMarginBytes cfg + 1))
    netPadded = p + pcPadOvershootMeanBytes cfg - pcAttributionBytes cfg

-- | Minimum-ADA bound of an output holding these assets (25% margin over the ledger's formula).
minAdaFor :: PlanConfig -> [Holding] -> Int64
minAdaFor cfg [] = pcMinUtxoUpperBound cfg
minAdaFor cfg hs =
    let pols = Map.size (Map.fromList [(assetPolicy (pcPolicies cfg) (hAsset h), ()) | h <- hs])
        bytes = 160 + 70 + 31 * fromIntegral pols + 17 * fromIntegral (length hs)
     in max (pcMinUtxoUpperBound cfg) (bytes * pcCoinsPerUtxoByte cfg * 5 `div` 4)

-- | An available output: when it is ready, its depth, and the assets it holds.
data Avail = Avail {avReady :: !Int64, avDepth :: !Int, avRef :: !Ref, avTokens :: ![Holding]}

-- | A workload transaction after allocation.
data Pre = Pre
    { preIndex :: !Int
    , preTime :: !Int64
    , preRow :: !ShapeRow
    , preInputs :: ![Ref]
    , preDepth :: !Int
    , preTokens :: ![[Holding]]
    , preMint :: ![Holding]
    }

-- | A setup transaction after allocation: source, minted assets.
data PreSetup = PreSetup {psuIndex :: !Int, psuSource :: !Int, psuMint :: ![Holding]}

data AllocState = AllocState
    { asPlain :: !(Seq Avail)
    , asToken :: !(Seq Avail)
    , asSources :: !Int
    , asNextAsset :: !Int
    , asSetup :: ![PreSetup]
    , asPres :: ![Pre]
    , asEntriesClipped :: !Int
    , asMintClipped :: !Int
    }

nOutputs :: Pre -> Int
nOutputs = fromIntegral . srOutputs . preRow

-- | Plan the workload. Arrival times are relative to the workload's start and sorted.
planWorkload :: PlanConfig -> Int64 -> [(Int64, ShapeRow)] -> Plan
planWorkload cfg durMs arrivals =
    Plan
        { planSources = sourceValues
        , planSetup = setups
        , planTxs = txs
        , planCleanup = cleanups
        , planSetupLeadMs = lead
        , planPolicies = policiesUsed
        , planPolicyCount = pcPolicies cfg
        , planStats = stats
        }
  where
    lead = max (pcLagMs cfg) (pcSetupLeadMs cfg)
    final = allocate cfg lead arrivals
    pres = reverse (asPres final)
    preSetups = reverse (asSetup final)
    nSources = asSources final
    consumer = Map.fromList [(r, preIndex p) | p <- pres, r <- preInputs p]
    sourceUser = Map.fromList [(r, Left (psuIndex s)) | s <- preSetups, let r = Source (psuSource s)]
    -- assets each output holds (workload and setup), for minimum ADA and clean-up
    holdings =
        Map.fromList $
            [(Output (preIndex p) j, hs) | p <- pres, (j, hs) <- zip [0 ..] (preTokens p), not (null hs)]
                ++ [(SetupOutput (psuIndex s) 0, psuMint s) | s <- preSetups]
    tokensOf r = Map.findWithDefault [] r holdings
    -- lovelace each workload transaction asks of each of its inputs, filled in
    -- reverse order (a consumer always comes after its producer)
    -- metadata, natural size, padding and fee bound of each workload transaction
    sized =
        IM.fromList
            [ (preIndex p, (md, natural, pad, txFeeBound cfg natural pad))
            | p <- pres
            , let row = preRow p
                  md = min (pcMaxMetadataBytes cfg) (srMetadataBytes row)
                  natural = naturalSizeEstimate (pcPolicies cfg) (pcInlineDatums cfg) md (preTokens p) (preMint p) row
                  pad = if pcPadding cfg then choosePad cfg md natural row else Nothing
            ]
    feeOf p = let (_, _, _, f) = sized IM.! preIndex p in f
    shares = foldl' addShare IM.empty (reverse pres)
    addShare m p =
        let need = feeOf p + sum [outNeed m (Output (preIndex p) j) | j <- [0 .. nOutputs p - 1]]
            k = fromIntegral (length (preInputs p))
         in IM.insert (preIndex p) ((need + k - 1) `div` k) m
    outNeed m r =
        let base = minAdaFor cfg (tokensOf r)
         in maybe base (\c -> max base (m IM.! c)) (Map.lookup r consumer)
    setupNeed s =
        pcFeeUpperBound cfg + outNeed shares (SetupOutput (psuIndex s) 0) + outNeed shares (SetupOutput (psuIndex s) 1)
    sourceValues =
        [ case Map.lookup (Source i) sourceUser of
            Just (Left si) -> setupNeed (preSetups !! si)
            _ -> outNeed shares (Source i)
        | i <- [0 .. nSources - 1]
        ]
    setups =
        [ SetupTx
            { stIndex = psuIndex s
            , stInput = Source (psuSource s)
            , stMint = psuMint s
            , stOutputs =
                [ if Map.member (SetupOutput (psuIndex s) 0) consumer then Explicit (outNeed shares (SetupOutput (psuIndex s) 0)) else MinValue
                , ChangeValue
                ]
            }
        | s <- preSetups
        ]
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
            (md, _, pad, fee) = sized IM.! i
            datums = if pcInlineDatums cfg then fromIntegral (srOutputsInlineDatum row) else 0
         in PlannedTx
                { ptIndex = i
                , ptTimeMs = preTime p
                , ptRow = row
                , ptInputs = preInputs p
                , ptDepth = preDepth p
                , ptOutputs = zipWith value [0 ..] consumed
                , ptTokens = preTokens p
                , ptMint = preMint p
                , ptPadBytes = pad
                , ptFeeBound = fee
                , ptInlineDatums = datums
                , ptMetadataBytes = md
                }
    leftovers =
        [r | p <- pres, j <- [0 .. nOutputs p - 1], let r = Output (preIndex p) j, not (Map.member r consumer)]
            ++ [r | s <- preSetups, j <- [0, 1], let r = SetupOutput (psuIndex s) j, not (Map.member r consumer)]
    lastTime = if null pres then 0 else preTime (last pres)
    step = max (pcLagMs cfg) (pcCleanupDelayMs cfg)
    cleanups
        | pcCleanup cfg = cleanupLevels cfg tokensOf step (lead + max durMs lastTime + step) leftovers
        | otherwise = []
    policiesUsed =
        Map.keys . Map.fromList $
            [ (assetPolicy (pcPolicies cfg) (hAsset h), ())
            | h <- concatMap (concat . preTokens) pres ++ concatMap preMint pres ++ concatMap psuMint preSetups
            ]
    depths = sort (map preDepth pres)
    stats =
        PlanStats
            { psTxs = length pres
            , psInputs = sum (map (length . preInputs) pres)
            , psInputsFromSources = nSources
            , psSourceLovelace = sum sourceValues
            , psFundingRequired =
                sum sourceValues
                    + fromIntegral ((nSources + 199) `div` 200) * pcFeeUpperBound cfg
                    + 2000000
            , psDepthMedian = if null depths then 0 else depths !! (length depths `div` 2)
            , psDepthMax = if null depths then 0 else last depths
            , psLeftover = length leftovers
            , psCleanupTxs = length cleanups
            , psCleanupLevels = if null cleanups then 0 else 1 + maximum (map ctLevel cleanups)
            , psUnpadded = length (filter (isNothing . ptPadBytes) txs)
            , psMetadataCapped = length [() | t <- txs, ptMetadataBytes t < srMetadataBytes (ptRow t)]
            , psSetupTxs = length preSetups
            , psEntriesClipped = asEntriesClipped final
            , psMintClipped = asMintClipped final
            }

-- | Allocate inputs and assets for every arrival, creating setup transactions as needed.
allocate :: PlanConfig -> Int64 -> [(Int64, ShapeRow)] -> AllocState
allocate cfg lead = foldl' step (AllocState Seq.empty Seq.empty 0 0 [] [] 0 0) . zip [0 ..]
  where
    step st (i, (t, row)) =
        let now = lead + t
            a = if pcAssets cfg then fromIntegral (srOutputsWithAssets row) else 0
            m = if pcAssets cfg then fromIntegral (srMintEntries row) else 0
            cap = max 1 (pcMaxEntriesPerOutput cfg)
            e0 = max a (fromIntegral (srAssetEntries row))
            e = min e0 (a * cap)
            mintN = if a > 0 then min m e else m
            -- distinct assets wanted from a token input
            want
                | a > 0 && mintN >= ceilDiv e a = Nothing
                | a > 0 = Just (max 1 (ceilDiv e a - mintN), e - mintN, e) -- (lo, hi, placements)
                | m > 0 = Just (m, m, 1) -- burn exactly m assets
                | otherwise = Nothing
            (st0, tokenIn) = case want of
                Nothing -> (st, Nothing)
                Just (lo, hi, placements) -> takeToken now lo hi placements st
            -- asset rows fill further input slots with token outputs while the
            -- distinct assets stay within budget (mainnet spends asset UTxOs as
            -- ordinary inputs; otherwise token outputs pile up)
            (st1, extraTokens) = case (want, tokenIn) of
                (Just (_, hi, placements), Just first)
                    | a > 0 ->
                        takeExtraTokens now (hi - distinctCount (avTokens first)) placements (fromIntegral (srInputs row) - 1) (avTokens first) st0
                _ -> (st0, [])
            (minted, st2) =
                if a > 0 && mintN > 0
                    then
                        let ids = [asNextAsset st1 .. asNextAsset st1 + mintN - 1]
                         in ([Holding x (pcMintQuantity cfg) | x <- ids], st1{asNextAsset = asNextAsset st1 + mintN})
                    else ([], st1)
            tokenInputs = maybe [] pure tokenIn ++ extraTokens
            held = mergeHoldings (concatMap avTokens tokenInputs)
            k = fromIntegral (srInputs row)
            nPlain = k - length tokenInputs
            (plainRefs, plainQ', plainDepth) = takePlain now nPlain (asPlain st2)
            nNew = nPlain - length plainRefs
            newRefs = map Source [asSources st2 .. asSources st2 + nNew - 1]
            depth = maximum (plainDepth : [avDepth x + 1 | x <- tokenInputs])
            nOut = fromIntegral (srOutputs row)
            tokens
                | a > 0 = distribute a e (held ++ minted) ++ replicate (nOut - a) []
                | otherwise = replicate nOut []
            mint
                | a > 0 = minted
                | m > 0 = [Holding (hAsset h) (negate (hQty h)) | h <- held]
                | otherwise = []
            outs = [Avail (now + pcLagMs cfg) depth (Output i j) hs | (j, hs) <- zip [0 ..] tokens]
            (tokOuts, plainOuts) = (filter (not . null . avTokens) outs, filter (null . avTokens) outs)
            pre = Pre i t row (map avRef tokenInputs ++ plainRefs ++ newRefs) depth tokens mint
         in st2
                { asPlain = foldl' (|>) plainQ' plainOuts
                , asToken = foldl' (|>) (asToken st2) tokOuts
                , asSources = asSources st2 + nNew
                , asPres = pre : asPres st2
                , asEntriesClipped = asEntriesClipped st2 + (if e < e0 then 1 else 0)
                , asMintClipped = asMintClipped st2 + (if a > 0 && mintN < m then 1 else 0)
                }
    -- the oldest ready token output holding lo..hi distinct assets, each with at
    -- least `placements` units; otherwise a new setup transaction minting lo assets
    takeToken now lo hi placements st =
        let q = asToken st
            usable x = avReady x <= now && avDepth x < pcMaxDepth cfg
            fits x = let s = length (avTokens x) in s >= lo && s <= hi && all ((>= fromIntegral placements) . hQty) (avTokens x)
            idx = Seq.findIndexL (\x -> usable x && fits x) q
         in case idx of
                Just j -> (st{asToken = Seq.deleteAt j q}, Seq.lookup j q)
                Nothing ->
                    let si = length (asSetup st)
                        ids = [asNextAsset st .. asNextAsset st + lo - 1]
                        hs = [Holding x (pcMintQuantity cfg) | x <- ids]
                        setupOut = Avail (pcLagMs cfg) 0 (SetupOutput si 0) hs
                        changeOut = Avail (pcLagMs cfg) 0 (SetupOutput si 1) []
                     in ( st
                            { asSetup = PreSetup si (asSources st) hs : asSetup st
                            , asSources = asSources st + 1
                            , asNextAsset = asNextAsset st + lo
                            , asPlain = asPlain st |> changeOut
                            }
                        , Just setupOut
                        )
    -- further ready token outputs, up to `slots` of them, adding at most `budget`
    -- new distinct assets (beyond those already held), each with enough units
    takeExtraTokens :: Int64 -> Int -> Int -> Int -> [Holding] -> AllocState -> (AllocState, [Avail])
    takeExtraTokens now budget placements slots held0 st = go slots budget (Map.fromList [(hAsset h, ()) | h <- held0]) st []
      where
        go n b seen s acc
            | n <= 0 || b <= 0 = (s, reverse acc)
            | otherwise =
                let q = asToken s
                    newAssets x = [hAsset h | h <- avTokens x, not (Map.member (hAsset h) seen)]
                    ok x =
                        avReady x <= now
                            && avDepth x < pcMaxDepth cfg
                            && length (newAssets x) <= b
                            && all ((>= fromIntegral placements) . hQty) (avTokens x)
                 in case Seq.findIndexL ok q of
                        Nothing -> (s, reverse acc)
                        Just j ->
                            let x = Seq.index q j
                                new = newAssets x
                             in go (n - 1) (b - length new) (foldr (`Map.insert` ()) seen new) s{asToken = Seq.deleteAt j q} (x : acc)
    takePlain now = loop [] 0
      where
        loop acc d n q
            | n <= 0 = (reverse acc, q, d)
            | otherwise = case viewl q of
                x :< q'
                    | avReady x <= now ->
                        if avDepth x >= pcMaxDepth cfg
                            then loop acc d n q' -- too deep to extend; left for clean-up
                            else loop (avRef x : acc) (max d (avDepth x + 1)) (n - 1) q'
                _ -> (reverse acc, q, d)

-- | Holdings with each asset once (quantities summed), in asset order.
mergeHoldings :: [Holding] -> [Holding]
mergeHoldings hs = [Holding x q | (x, q) <- Map.toList (Map.fromListWith (+) [(hAsset h, hQty h) | h <- hs])]

distinctCount :: [Holding] -> Int
distinctCount hs = Map.size (Map.fromList [(hAsset h, ()) | h <- hs])

ceilDiv :: Int -> Int -> Int
ceilDiv x y = (x + y - 1) `div` y

{- | Spread @e@ asset entries over @a@ outputs, round-robin over @assets@ (which
has at most @e@ and at least @⌈e/a⌉@ members): every asset is placed, no output
repeats an asset, and each asset's quantity is split among its placements with
the remainder on the last, so the outputs hold exactly what came in.
-}
distribute :: Int -> Int -> [Holding] -> [[Holding]]
distribute a e assets =
    [ [Holding (hAsset (assetAt k)) (qtyAt k) | k <- [off .. off + sz - 1]]
    | (off, sz) <- zip offsets sizes
    ]
  where
    n = length assets
    sizes = [e `div` a + (if j < e `mod` a then 1 else 0) | j <- [0 .. a - 1]]
    offsets = scanl (+) 0 sizes
    assetAt k = assets !! (k `mod` n)
    placements = IM.fromListWith (+) [(k `mod` n, 1 :: Int) | k <- [0 .. e - 1]]
    qtyAt k =
        let ix = k `mod` n
            c = placements IM.! ix
            q = hQty (assets !! ix)
            base = q `div` fromIntegral c
            isLast = k + n >= e
         in if isLast then q - base * fromIntegral (c - 1) else base

{- | Consolidate leftovers, level after level, until one output remains. A
clean-up transaction takes at most 'pcCleanupBatch' inputs and burns at most
'pcCleanupMaxBurn' asset entries, which it burns entirely.
-}
cleanupLevels :: PlanConfig -> (Ref -> [Holding]) -> Int64 -> Int64 -> [Ref] -> [CleanupTx]
cleanupLevels cfg tokensOf step = go 0 0
  where
    batch = max 2 (pcCleanupBatch cfg)
    go level idx t refs
        | length refs <= 1 && all (null . tokensOf) refs = []
        | otherwise =
            let chunks = chunk refs
                cts = [CleanupTx (idx + b) level t c (burnOf c) | (b, c) <- zip [0 ..] chunks]
             in cts ++ go (level + 1) (idx + length cts) (t + step) (map (CleanupOutput . ctIndex) cts)
    burnOf c =
        [ Holding x (negate q)
        | (x, q) <- Map.toList (Map.fromListWith (+) [(hAsset h, hQty h) | r <- c, h <- tokensOf r])
        ]
    -- batches limited by input count and by asset entries to burn
    chunk [] = []
    chunk rs =
        let (taken, rest) = grab rs 0 0 []
         in reverse taken : chunk rest
    grab [] _ _ acc = (acc, [])
    grab (r : rs) n entries acc
        | n >= batch || (n > 0 && entries + length (tokensOf r) > pcCleanupMaxBurn cfg) = (acc, r : rs)
        | otherwise = grab rs (n + 1) (entries + length (tokensOf r)) (r : acc)
