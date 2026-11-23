{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Int (Int64)
import Data.List (isInfixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Leios.TxGen.Fidelity (ColumnResult (..), Fidelity (..), Grade (..), assessFidelity, defaultFidelityConfig, haarWaveletVariance, ksStatistic)
import Leios.TxGen.Plan
import Leios.TxGen.Random (mkGen, split)
import Leios.TxGen.Shape
import Leios.TxGen.Timing
import Leios.TxGen.Txflow (RenderConfig (..), renderSpec)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

-- A small random shape table.
newtype SmallTable = SmallTable [ShapeRow] deriving (Show)

instance Arbitrary SmallTable where
    arbitrary = do
        k <- chooseInt (1, 8)
        SmallTable <$> vectorOf k row
      where
        row = do
            nin <- chooseInt64 (1, 6)
            nout <- chooseInt64 (1, 6)
            size <- chooseInt64 (150, 4000)
            md <- elements [0, 0, 40, 300]
            w <- chooseInt64 (1, 5)
            v <- elements [0, 1]
            plutus <- elements [False, False, True]
            mem <- if plutus then chooseInt64 (800, 16500000) else pure 0
            steps <- if plutus then chooseInt64 (100000, 10000000000) else pure 0
            nRef <- elements [0, 0, 1, 3]
            refBytes <- if nRef > 0 then chooseInt64 (400, 46000) else pure 0
            datums <- elements [0, 0, 1, 6]
            pure
                defaultRow
                    { srInputs = nin
                    , srOutputs = nout
                    , srSizeBytes = size
                    , srMetadataBytes = md
                    , srWeight = w
                    , srHasValidityStart = v
                    , srExunitsMem = mem
                    , srExunitsSteps = steps
                    , srScriptInputs = if plutus then 1 else 0
                    , srRefScripts = nRef
                    , srRefScriptBytes = refBytes
                    , srRefInputsDatumOnly = datums
                    }

-- Plan a workload from a table with a layered timing spec.
planFrom :: [ShapeRow] -> Int -> Int64 -> PlanConfig -> Integer -> Plan
planFrom rows n durMs cfg seed =
    let table = either error id (mkShapeTable rows)
        timing = poissonTiming{tLayers = [Layer 600 1.5]}
        (g1, g2) = split (mkGen (fromInteger seed))
        (sampled, _) = sampleRows table n g1
        (times, _) = arrivalTimes timing 0 durMs n g2
     in planWorkload cfg durMs (zip times sampled)

-- Every input is a source or an output of an earlier transaction that is old enough;
-- nothing is spent twice; every output count matches its row.
wellFormed :: PlanConfig -> Plan -> Property
wellFormed cfg plan =
    conjoin
        [ counterexample "an output is spent twice" (length allRefs === Set.size (Set.fromList allRefs))
        , conjoin (map checkTx txs)
        , counterexample "depth cap exceeded" (all ((<= pcMaxDepth cfg) . ptDepth) txs)
        , counterexample "source index out of range" (all (< length (planSources plan)) [s | Source s <- allRefs])
        , counterexample "a reference input is not a pool output" (all (`Set.member` poolOuts) readRefs)
        , counterexample "the workload spends a pool output" (not (any (any isPool . ptInputs) txs))
        ]
  where
    txs = planTxs plan
    byIndex = Map.fromList [(ptIndex t, t) | t <- txs]
    allRefs = concatMap ptInputs txs ++ concatMap ctInputs (planCleanup plan) ++ map poInput (planPool plan)
    poolOuts = Set.fromList [PoolOutput (poIndex p) j | p <- planPool plan, j <- [0 .. length (poOutputs p) - 1]]
    readRefs = concatMap (\t -> map fst (ptRefScripts t) ++ ptDatumRefs t) txs
    isPool PoolOutput{} = True
    isPool _ = False
    checkTx t =
        conjoin
            [ length (ptInputs t) === fromIntegral (ordinaryInputs cfg (ptRow t))
            , counterexample "reference inputs repeat" (length (readRefs' t) === Set.size (Set.fromList (readRefs' t)))
            , counterexample "too many reference-script bytes" (sum (map snd (ptRefScripts t)) <= pcMaxRefScriptBytesPerTx cfg)
            , length (ptOutputs t) === fromIntegral (srOutputs (ptRow t))
            , length (filter (== ChangeValue) (ptOutputs t)) === 1
            , conjoin [parentOk t p j | Output p j <- ptInputs t]
            ]
    readRefs' t = map fst (ptRefScripts t) ++ ptDatumRefs t
    parentOk t p j = case Map.lookup p byIndex of
        Nothing -> counterexample "dangling input" False
        Just parent ->
            counterexample "input not old enough" (ptTimeMs parent + pcLagMs cfg <= ptTimeMs t)
                .&&. counterexample "output index out of range" (j < length (ptOutputs parent))

-- Value flow, checked forward through the graph: each transaction's inputs cover
-- the fee bound, every explicit output and a minimum for every @min@ output, and
-- what remains for @change@ is at least the minimum. A consumed output is never
-- @min@ (its value would be unknown to the consumer), and an explicit value is at
-- least the minimum.
valuesBalance :: PlanConfig -> Plan -> Property
valuesBalance cfg plan = conjoin (consumedNotMin : explicitAboveMin : checks)
  where
    minU = pcMinUtxoUpperBound cfg
    txs = planTxs plan
    consumed = Set.fromList [r | t <- txs, r@(Output _ _) <- ptInputs t]
    consumedNotMin =
        counterexample "a consumed output is min" $
            and [v /= MinValue | t <- txs, (j, v) <- zip [0 ..] (ptOutputs t), Output (ptIndex t) j `Set.member` consumed]
    explicitAboveMin = counterexample "explicit below minimum" (and [x >= minU | t <- txs, Explicit x <- ptOutputs t])
    (checks, _) = foldl step ([], Map.empty) txs
    step (acc, vals) t =
        let inVal (Source s) = planSources plan !! s
            inVal r = Map.findWithDefault 0 r vals
            others = sum [case v of Explicit x -> x; _ -> minU | v <- ptOutputs t, v /= ChangeValue]
            changeVal = sum (map inVal (ptInputs t)) - ptFeeBound t - others
            vals' =
                Map.union vals . Map.fromList $
                    [ (Output (ptIndex t) j, case v of Explicit x -> x; ChangeValue -> changeVal; MinValue -> minU)
                    | (j, v) <- zip [0 ..] (ptOutputs t)
                    ]
            ok = counterexample ("tx " <> show (ptIndex t) <> " underfunded: change " <> show changeVal) (changeVal >= minU)
         in (ok : acc, vals')

-- Asset bookkeeping over the whole plan: setup outputs hold what setup mints;
-- each workload transaction's input holdings plus its mint equal the sum of its
-- outputs' holdings; no output lists an asset twice or more than the cap; and
-- clean-up burns exactly what the leftovers hold.
assetsConserved :: PlanConfig -> Plan -> Property
assetsConserved cfg plan =
    conjoin
        [ conjoin (map txOk (planTxs plan))
        , counterexample "clean-up does not burn every leftover token" cleanupOk
        ]
  where
    bag hs = Map.filter (/= 0) (Map.fromListWith (+) [(hAsset h, hQty h) | h <- hs])
    setupHold = Map.fromList [(SetupOutput (stIndex s) 0, stMint s) | s <- planSetup plan]
    txHold = Map.fromList [(Output (ptIndex t) j, hs) | t <- planTxs plan, (j, hs) <- zip [0 ..] (ptTokens t)]
    holdOf r = Map.findWithDefault [] r (Map.union setupHold txHold)
    txOk t =
        let inBag = Map.unionWith (+) (bag (concatMap holdOf (ptInputs t))) (bag (ptMint t))
            outBag = bag (concat (ptTokens t))
         in counterexample ("tx " <> show (ptIndex t) <> " does not conserve assets") (Map.filter (/= 0) inBag === outBag)
                .&&. counterexample "an output repeats an asset" (all (\hs -> length hs == Map.size (bag hs)) (ptTokens t))
                .&&. counterexample "an output exceeds the entry cap" (all ((<= pcMaxEntriesPerOutput cfg) . length) (ptTokens t))
                .&&. counterexample "a placement holds no units" (all (all ((> 0) . hQty)) (ptTokens t))
    spent = Set.fromList (concatMap ptInputs (planTxs plan))
    leftovers =
        [r | r <- Map.keys (Map.union setupHold txHold), r `Set.notMember` spent]
    cleanupOk =
        bag (concatMap holdOf leftovers) == Map.map negate (bag (concatMap ctBurn (planCleanup plan)))

main :: IO ()
main = hspec $ do
    describe "Shape" $ do
        it "parses the proof-of-concept extract (schema version 2)" $ do
            Right t <- readShapeTable "data/poc/tx_shape.tsv.gz"
            length (tableRows t) `shouldBe` 5000
        it "accepts a hand-written table with only the required columns" $ do
            let t = either error id (parseShapeTable "# hand-written\nsize_bytes\tn_inputs\tn_outputs\n300\t1\t2\n")
            map srOutputs (tableRows t) `shouldBe` [2]
            map srWeight (tableRows t) `shouldBe` [1]
        it "rejects an unknown column" $
            either (const True) (const False) (parseShapeTable "size_bytes\tn_inputs\tn_outputz\n300\t1\t2\n")
                `shouldBe` True
        it "never samples a zero-weight row" $ do
            let t = either error id (mkShapeTable [defaultRow{srOutputs = 1, srWeight = 0}, defaultRow{srOutputs = 2, srWeight = 1}])
            all ((== 2) . srOutputs) (fst (sampleRows t 1000 (mkGen 7))) `shouldBe` True

    describe "Timing" $ do
        it "reads the fitted proof-of-concept spec" $ do
            Right tm <- readTiming "data/poc/timing.yaml"
            length (tLayers tm) `shouldBe` 4
        prop "draws exactly N sorted times inside the run" $ \(Positive n0) (Positive d0) seed ->
            let n = n0 `mod` 2000
                durMs = 1000 + d0 `mod` 7200000
                (ts, _) = arrivalTimes poissonTiming{tLayers = [Layer 3600 1.4]} 7 durMs n (mkGen seed)
             in length ts == n && ts == sort ts && all (\t -> t >= 0 && t < durMs) ts

    describe "Plan" $ modifyMaxSuccess (const 200) $ do
        prop "is well formed" $ \(SmallTable rows) (Positive n0) seed ->
            let cfg = defaultPlanConfig{pcLagMs = 5000, pcMaxDepth = 4}
             in wellFormed cfg (planFrom rows (n0 `mod` 400) 600000 cfg seed)
        prop "funds every transaction" $ \(SmallTable rows) (Positive n0) seed ->
            let cfg = defaultPlanConfig{pcLagMs = 5000}
             in valuesBalance cfg (planFrom rows (n0 `mod` 400) 600000 cfg seed)
        prop "clean-up spends every leftover and ends with one output" $ \(SmallTable rows) (Positive n0) seed ->
            let cfg = defaultPlanConfig{pcLagMs = 5000, pcCleanupBatch = 7}
                plan = planFrom rows (1 + n0 `mod` 400) 600000 cfg seed
                spent = Set.fromList (concatMap ptInputs (planTxs plan) ++ concatMap ctInputs (planCleanup plan))
                produced =
                    [Output (ptIndex t) j | t <- planTxs plan, j <- [0 .. length (ptOutputs t) - 1]]
                        ++ [CleanupOutput (ctIndex c) | c <- planCleanup plan]
                        ++ [PoolOutput (poIndex p) j | p <- planPool plan, j <- [0 .. length (poOutputs p)]]
                unspent = filter (`Set.notMember` spent) produced
             in length unspent === 1
        prop "is reproducible from its seed" $ \(SmallTable rows) seed ->
            let cfg = defaultPlanConfig
                render = toLazyByteString . renderSpec (RenderConfig "x" 1 "w" "relay" "n2n" []) . planFrom rows 200 600000 cfg
             in render seed === render seed

    describe "Assets (phase 2)" $ modifyMaxSuccess (const 25) $ do
        prop "conserve every asset, never repeat one in an output, and leave none after clean-up" $ \seed -> ioProperty $ do
            Right table <- readShapeTable "data/poc/tx_shape.tsv.gz"
            let (g1, g2) = split (mkGen seed)
                n = 300
                (rows, _) = sampleRows table n g1
                (ts, _) = arrivalTimes poissonTiming 0 600000 n g2
                cfg = defaultPlanConfig{pcLagMs = 5000}
                plan = planWorkload cfg 600000 (zip ts rows)
            pure (assetsConserved cfg plan)

    describe "Fidelity" $ do
        it "KS is 0 for identical distributions and 1 for disjoint ones" $ do
            ksStatistic [1, 2, 3] [(1, 1), (2, 1), (3, 1)] `shouldBe` 0
            ksStatistic [1, 2] [(5, 1), (6, 1)] `shouldBe` 1
        it "KS respects reference weights" $
            ksStatistic [1, 1, 1, 2] [(1, 3), (2, 1)] `shouldBe` 0
        it "Haar wavelet variance of evenly spaced arrivals is 0" $
            all ((== 0) . snd) (haarWaveletVariance 64000 1000 [500, 1500 .. 63500]) `shouldBe` True
        it "Haar wavelet variance of Poisson arrivals is near the expected count per bin" $ do
            let (ts, _) = arrivalTimes poissonTiming 0 3600000 36000 (mkGen 5)
                fine = take 3 (haarWaveletVariance 3600000 1000 ts)
            all (\(w, v) -> abs (v / (10 * fromIntegral w / 1000) - 1) < 0.1) fine `shouldBe` True
        it "grades the realized phase-1 columns of a sampled plan as exact" $ do
            Right table <- readShapeTable "data/poc/tx_shape.tsv.gz"
            Right timing <- readTiming "data/poc/timing.yaml"
            let (g1, g2) = split (mkGen 3)
                n = 4000
                (rows, _) = sampleRows table n g1
                (ts, _) = arrivalTimes timing 0 3600000 n g2
                plan = planWorkload defaultPlanConfig 3600000 (zip ts rows)
                f = assessFidelity defaultFidelityConfig table timing 0 3600000 (mkGen 9) Nothing plan
                gradeOf c = [crGrade r | r <- fColumns f, crName r == c]
            map gradeOf ["n_inputs", "n_outputs", "metadata_bytes", "has_validity_start"] `shouldBe` replicate 4 [Exact]
            map gradeOf ["exunits_mem", "exunits_steps", "n_ref_scripts", "ref_script_bytes", "n_reference_inputs_datum_only"] `shouldBe` replicate 5 [Exact]
            gradeOf "n_script_inputs" `shouldBe` [Limited]
            let plan1 = planWorkload defaultPlanConfig{pcScripts = False} 3600000 (zip ts rows)
                f1 = assessFidelity defaultFidelityConfig table timing 0 3600000 (mkGen 9) Nothing plan1
            [crGrade r | r <- fColumns f1, crName r == "exunits_mem"] `shouldBe` [NotRealized]

    describe "Clean-up option" $
        it "--no-cleanup omits clean-up but leaves the workload unchanged" $ do
            let rows = [defaultRow{srInputs = 2, srOutputs = 3, srSizeBytes = 900}]
                with = planFrom rows 200 600000 defaultPlanConfig{pcLagMs = 5000} 4
                without = planFrom rows 200 600000 defaultPlanConfig{pcLagMs = 5000, pcCleanup = False} 4
            null (planCleanup without) `shouldBe` True
            not (null (planCleanup with)) `shouldBe` True
            planTxs without `shouldBe` planTxs with

    describe "Txflow rendering" $ do
        it "emits one schedule release per transaction" $ do
            let cfg = defaultPlanConfig{pcLagMs = 1000}
                plan = planFrom [defaultRow{srInputs = 1, srOutputs = 2, srSizeBytes = 900, srMetadataBytes = 100}] 50 60000 cfg 3
                out = toLazyByteString (renderSpec (RenderConfig "x" 3 "w" "relay" "n2n" []) plan)
                releases = length (filter ("    - { select:" `BLC.isPrefixOf`) (BLC.lines out))
            releases `shouldBe` length (planTxs plan) + length (planCleanup plan)
        it "renders cost, reference inputs and pool transactions" $ do
            let cfg = defaultPlanConfig{pcLagMs = 1000}
                row = defaultRow{srInputs = 2, srOutputs = 2, srSizeBytes = 2000, srExunitsMem = 1000000, srExunitsSteps = 300000000, srRefScripts = 2, srRefScriptBytes = 9000, srRefInputsDatumOnly = 1}
                plan = planFrom [row] 20 60000 cfg 3
                out = toLazyByteString (renderSpec (RenderConfig "x" 3 "w" "relay" "n2n" []) plan)
                has str = str `isInfixOf` BLC.unpack out
            (has "cost: { cpu: ", has "reference_inputs: [r", has "reference_script: { bytes: ") `shouldBe` (True, True, True)
            length [() | l <- BLC.lines out, "    - { select:" `BLC.isPrefixOf` l] `shouldBe` length (planPool plan) + length (planTxs plan) + length (planCleanup plan)

    describe "Plutus (phase 3)" $ do
        let cfg = defaultPlanConfig
            b = pcBurner cfg
            reachable c =
                -- some knobs (h hashes of w words, l loops) give exactly c
                or
                    [ costSteps c == bBaseSteps b + h * (bHashSteps b + bHashWordSteps b * (w - 1)) + l * bCountSteps b
                    | let em = costMem c - bBaseMem b
                    , h <- [0 .. em `div` bHashMem b]
                    , let (l, r) = (em - h * bHashMem b) `divMod` bCountMem b
                    , r == 0
                    , let rest = costSteps c - bBaseSteps b - l * bCountSteps b
                    , h == 0 && rest == 0 || h > 0 && rest >= h * bHashSteps b && (rest - h * bHashSteps b) `mod` (h * bHashWordSteps b) == 0
                    , let w = if h == 0 then 1 else 1 + (rest - h * bHashSteps b) `div` (h * bHashWordSteps b)
                    , w <= bMaxWords b
                    ]
        prop "burner costs are reachable, within limits, and fixed points" $ \(Positive s0) (Positive m0) ->
            let s = 1 + s0 `mod` 12000000000
                m = 1 + m0 `mod` 18000000
                c = burnerCost cfg s m
             in counterexample (show c) $
                    conjoin
                        [ counterexample "unreachable" (reachable c)
                        , counterexample "above the per-tx limit" (costSteps c <= pcMaxTxSteps cfg && costMem c <= pcMaxTxMem cfg)
                        , counterexample "below the floor" (costSteps c >= bBaseSteps b && costMem c >= bBaseMem b)
                        , counterexample "not a fixed point" (burnerCost cfg (costSteps c) (costMem c) === c)
                        ]
        it "keeps a typical target to within one loop of memory and one word per hash of steps" $ do
            let c = burnerCost cfg 403209911 1235000
            (1235000 - costMem c < bCountMem b, costMem c <= 1235000) `shouldBe` (True, True)
            (403209911 - costSteps c < 2 * bCountSteps b, costSteps c <= 403209911) `shouldBe` (True, True)
        it "raises steps below the counting ratio" $
            costSteps (burnerCost cfg 100000000 1000000) `shouldSatisfy` (> 200000000)
        prop "reference-script sizes sum to the middle of the total's bin" $ \(Positive n0) (Positive t0) ->
            let n = 1 + n0 `mod` 6
                t = 1 + t0 `mod` 46000
                g = pcRefScriptGrid cfg
                (sizes, clipped) = refScriptSizes cfg n t
             in counterexample (show sizes) $
                    conjoin
                        [ clipped .||. (sum sizes === (t `div` g) * g + g `div` 2)
                        , counterexample "too many scripts" (length sizes <= n)
                        , counterexample "script out of range" (all (\x -> x >= g `div` 2 && x <= pcMaxRefScriptBytes cfg) sizes)
                        ]
        it "prices reference scripts in tiers" $
            map (refScriptFee cfg) [0, 1000, 25600, 51200] `shouldBe` [0, 15000, 384000, 844800]
