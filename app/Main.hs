{-# LANGUAGE OverloadedStrings #-}

{- | @txgen@: plan mainnet-like transaction workloads as txflow experiment specs
(design-history.md D13) and check their fidelity (D18).
-}
module Main (main) where

import Control.Monad (join, unless, (<=<))
import Crypto.Hash.SHA256 qualified as SHA256
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as B16
import Data.ByteString.Builder (Builder, hPutBuilder)
import Data.ByteString.Char8 qualified as BC
import Data.Char (isDigit)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IM
import Data.List (isSuffixOf)
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Leios.TxGen.Fidelity (assessFidelity, defaultFidelityConfig, fidelityPasses, renderFidelity)
import Leios.TxGen.Manifest (BuiltTx, readManifest)
import Leios.TxGen.Plan
import Leios.TxGen.Random (mkGen, split)
import Leios.TxGen.Report (renderReport)
import Leios.TxGen.Shape (ShapeTable, readShapeTable, sampleRows)
import Leios.TxGen.Timing (Timing, arrivalTimes, readTiming)
import Leios.TxGen.Txflow (RenderConfig (..), renderSpec)
import Options.Applicative
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (BufferMode (..), IOMode (..), hPutStrLn, hSetBinaryMode, hSetBuffering, stderr, stdout, withFile)

-- | What determines a plan: the same inputs always give the same plan.
data Inputs = Inputs
    { iShape :: FilePath
    , iTiming :: FilePath
    , iCount :: Int
    , iDurationMs :: Int64
    , iSeed :: Word64
    , iLagMs :: Int64
    , iMaxDepth :: Int
    , iStartHourUtc :: Double
    , iInlineDatums :: Bool
    , iNoPadding :: Bool
    , iNoAssets :: Bool
    , iNoCleanup :: Bool
    , iNoScripts :: Bool
    }

data PlanOpts = PlanOpts
    { oInputs :: Inputs
    , oExperiment :: String
    , oWallet :: String
    , oTarget :: String
    , oVia :: String
    , oOut :: FilePath
    , oReport :: Maybe FilePath
    }

data CheckOpts = CheckOpts
    { cInputs :: Inputs
    , cManifest :: Maybe FilePath
    , cReport :: Maybe FilePath
    }

main :: IO ()
main =
    join . execParser $
        info (commands <**> helper) (fullDesc <> progDesc "Plan mainnet-like Cardano transaction workloads as txflow experiment specs")

commands :: Parser (IO ())
commands =
    hsubparser
        ( command "plan" (info (runPlan <$> planOpts) (progDesc "Write a txflow experiment spec and its report (phase 3: ADA, native assets, Plutus cost, reference scripts and reference inputs)"))
            <> command "check" (info (runCheck <$> checkOpts) (progDesc "Check a plan's fidelity to its shape table and timing spec; exit 1 if it fails"))
        )

inputs :: Parser Inputs
inputs =
    Inputs
        <$> strOption (long "shape" <> metavar "TSV" <> help "transaction-shape table (gzip allowed)")
        <*> strOption (long "timing" <> metavar "YAML" <> help "timing spec")
        <*> option auto (long "count" <> metavar "N" <> help "number of workload transactions")
        <*> option duration (long "duration" <> metavar "DUR" <> help "workload duration, e.g. 3600, 90m, 1h, 500ms")
        <*> option auto (long "seed" <> metavar "N" <> value 1 <> showDefault <> help "random seed")
        <*> option duration (long "lag" <> metavar "DUR" <> value 60000 <> help "minimum output age before reuse (default 60s)")
        <*> option auto (long "max-depth" <> metavar "N" <> value 50 <> showDefault <> help "longest dependency chain")
        <*> option auto (long "start-hour-utc" <> metavar "H" <> value 0 <> showDefault <> help "UTC hour of day at the start (diurnal term)")
        <*> switch (long "inline-datums" <> help "emit inline datums (not yet accepted by txflow's IR)")
        <*> switch (long "no-padding" <> help "leave every transaction at its natural size (to calibrate the size estimate)")
        <*> switch (long "no-assets" <> help "ADA-only transactions (phase 1)")
        <*> switch (long "no-cleanup" <> help "omit the clean-up phase: leave leftovers (and their tokens) at the run address")
        <*> switch (long "no-scripts" <> help "no Plutus execution, reference scripts or datum-only reference inputs (phase 3 off)")

planOpts :: Parser PlanOpts
planOpts =
    PlanOpts
        <$> inputs
        <*> strOption (long "experiment" <> metavar "NAME" <> value "leios-txgen" <> showDefault <> help "txflow experiment name")
        <*> strOption (long "wallet" <> metavar "NAME" <> value "w" <> showDefault <> help "txflow wallet name")
        <*> strOption (long "target" <> metavar "NAME" <> value "relay" <> showDefault <> help "schedule release target")
        <*> strOption (long "via" <> metavar "n2n|n2c" <> value "n2n" <> showDefault <> help "schedule release protocol")
        <*> strOption (long "out" <> metavar "YAML" <> help "output txflow experiment spec")
        <*> optional (strOption (long "report" <> metavar "YAML" <> help "report file (default: OUT with .report.yaml)"))

checkOpts :: Parser CheckOpts
checkOpts =
    CheckOpts
        <$> inputs
        <*> optional (strOption (long "manifest" <> metavar "JSON" <> help "txflow manifest of this plan: check built sizes too"))
        <*> optional (strOption (long "report" <> metavar "YAML" <> help "write the report here (default: stdout)"))

-- | Durations: an integer with an optional unit ms, s, m, h or d (default seconds).
duration :: ReadM Int64
duration = eitherReader $ \s ->
    let (num, unit) = span isDigit s
        scale = case unit of
            "" -> Just 1000
            "ms" -> Just 1
            "s" -> Just 1000
            "m" -> Just 60000
            "h" -> Just 3600000
            "d" -> Just 86400000
            _ -> Nothing
     in case (num, scale) of
            (_ : _, Just k) -> Right (read num * k)
            _ -> Left ("bad duration " <> show s <> " (examples: 3600, 90m, 1h, 500ms)")

-- | Read the inputs and build the plan (pure apart from reading the files).
buildPlan :: Inputs -> IO (ShapeTable, Timing, Plan)
buildPlan i = do
    table <- orDie =<< readShapeTable (iShape i)
    timing <- orDie =<< readTiming (iTiming i)
    let (gRows, gTimes) = split (mkGen (iSeed i))
        (rows, _) = sampleRows table (iCount i) gRows
        (times, _) = arrivalTimes timing (iStartHourUtc i) (iDurationMs i) (iCount i) gTimes
        cfg = defaultPlanConfig{pcLagMs = iLagMs i, pcMaxDepth = iMaxDepth i, pcInlineDatums = iInlineDatums i, pcPadding = not (iNoPadding i), pcAssets = not (iNoAssets i), pcCleanup = not (iNoCleanup i), pcScripts = not (iNoScripts i)}
    pure (table, timing, planWorkload cfg (iDurationMs i) (zip times rows))

-- | Fidelity report for a plan; simulations use a stream independent of the plan's.
fidelityReport :: Inputs -> ShapeTable -> Timing -> Maybe (IM.IntMap BuiltTx) -> Plan -> (Bool, Builder)
fidelityReport i table timing built plan =
    let f = assessFidelity defaultFidelityConfig table timing (iStartHourUtc i) (iDurationMs i) (mkGen (iSeed i + 0x5DEECE66D)) built plan
     in (fidelityPasses f, renderFidelity f)

runPlan :: PlanOpts -> IO ()
runPlan o = do
    let i = oInputs o
    (table, timing, plan) <- buildPlan i
    args <- getArgs
    shapeHash <- sha256File (iShape i)
    timingHash <- sha256File (iTiming i)
    let headerLines =
            [ "Generated by txgen 0.1.0.0 (leios-txgen; design-history.md D13, D20): "
                <> phaseText
            , "Command: txgen " <> unwords args
            , "Shape table: " <> iShape i <> " sha256 " <> shapeHash
            , "Timing spec: " <> iTiming i <> " sha256 " <> timingHash
            , "Format: txflow experiment spec, specs/data-model.md version 0; txflow's own limits not enforced (D11)."
            ]
        phaseText = case (iNoAssets i, iNoScripts i) of
            (True, True) -> "phase 1: ADA only."
            (False, True) -> "phase 2: ADA and native assets, no scripts."
            (True, False) -> "phase 3 without native assets: ADA, Plutus cost, reference scripts and reference inputs."
            (False, False) -> "phase 3: ADA, native assets, Plutus cost, reference scripts and reference inputs."
        rc = RenderConfig (oExperiment o) (iSeed i) (oWallet o) (oTarget o) (oVia o) headerLines
        reportPath = fromMaybe (defaultReport (oOut o)) (oReport o)
        (passes, fidelity) = fidelityReport i table timing Nothing plan
    writeBuilder (oOut o) (renderSpec rc plan)
    writeBuilder reportPath (renderReport timing (iDurationMs i) plan <> fidelity)
    let s = planStats plan
    hPutStrLn stderr $
        "wrote "
            <> oOut o
            <> ": "
            <> show (psTxs s)
            <> " workload txs, "
            <> show (psInputsFromSources s)
            <> " funding sources, "
            <> show (psSetupTxs s + psPoolTxs s)
            <> " setup txs, "
            <> show (psCleanupTxs s)
            <> " clean-up txs; funding wallet needs at most "
            <> show ((psFundingRequired s + 999999) `div` 1000000)
            <> " tADA; fidelity "
            <> (if passes then "pass" else "FAIL")
            <> "; report "
            <> reportPath
  where
    defaultReport p = (if ".yaml" `isSuffixOf` p then take (length p - 5) p else p) <> ".report.yaml"

runCheck :: CheckOpts -> IO ()
runCheck o = do
    let i = cInputs o
    (table, timing, plan) <- buildPlan i
    built <- traverse (orDie <=< readManifest) (cManifest o)
    let (passes, fidelity) = fidelityReport i table timing built plan
    case cReport o of
        Just p -> writeBuilder p fidelity
        Nothing -> hSetBinaryMode stdout True >> hPutBuilder stdout fidelity
    hPutStrLn stderr ("fidelity " <> (if passes then "pass" else "FAIL"))
    unless passes exitFailure

orDie :: Either String a -> IO a
orDie = either (\e -> hPutStrLn stderr ("txgen: " <> e) >> exitFailure) pure

writeBuilder :: FilePath -> Builder -> IO ()
writeBuilder path b = withFile path WriteMode $ \h -> do
    hSetBinaryMode h True
    hSetBuffering h (BlockBuffering Nothing)
    hPutBuilder h b

sha256File :: FilePath -> IO String
sha256File p = BC.unpack . B16.encode . SHA256.hash <$> BS.readFile p
