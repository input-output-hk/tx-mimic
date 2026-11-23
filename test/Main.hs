{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Int (Int64)
import Data.List (sort)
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
            pure defaultRow{srInputs = nin, srOutputs = nout, srSizeBytes = size, srMetadataBytes = md, srWeight = w, srHasValidityStart = v}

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
        ]
  where
    txs = planTxs plan
    byIndex = Map.fromList [(ptIndex t, t) | t <- txs]
    allRefs = concatMap ptInputs txs ++ concatMap ctInputs (planCleanup plan)
    checkTx t =
        conjoin
            [ length (ptInputs t) === fromIntegral (srInputs (ptRow t))
            , length (ptOutputs t) === fromIntegral (srOutputs (ptRow t))
            , length (filter (== ChangeValue) (ptOutputs t)) === 1
            , conjoin [parentOk t p j | Output p j <- ptInputs t]
            ]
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
            gradeOf "n_script_inputs" `shouldBe` [NotRealized]

    describe "Clean-up option" $
        it "--no-cleanup omits clean-up but leaves the workload unchanged" $ do
            let rows = [defaultRow{srInputs = 2, srOutputs = 3, srSizeBytes = 900}]
                with = planFrom rows 200 600000 defaultPlanConfig{pcLagMs = 5000} 4
                without = planFrom rows 200 600000 defaultPlanConfig{pcLagMs = 5000, pcCleanup = False} 4
            null (planCleanup without) `shouldBe` True
            not (null (planCleanup with)) `shouldBe` True
            planTxs without `shouldBe` planTxs with

    describe "Txflow rendering" $
        it "emits one schedule release per transaction" $ do
            let cfg = defaultPlanConfig{pcLagMs = 1000}
                plan = planFrom [defaultRow{srInputs = 1, srOutputs = 2, srSizeBytes = 900, srMetadataBytes = 100}] 50 60000 cfg 3
                out = toLazyByteString (renderSpec (RenderConfig "x" 3 "w" "relay" "n2n" []) plan)
                releases = length (filter ("    - { select:" `BLC.isPrefixOf`) (BLC.lines out))
            releases `shouldBe` length (planTxs plan) + length (planCleanup plan)
