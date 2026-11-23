{-# LANGUAGE OverloadedStrings #-}

{- | The timing spec (design-history.md D10; timing schema version 1) and arrival
times drawn from it.

Arrivals are Poisson with rate

> rate(t) = mean_rate × diurnal(t) × Π layers × Π episodes
> diurnal(t) = 1 + amplitude × cos(2π (hour_utc(t) − peak_hour_utc) / 24)

where each layer is a log-scale Ornstein–Uhlenbeck multiplier with standard
deviation @ln factor@ and correlation time @timescale_s@. Because the caller
fixes the transaction count N and the duration, 'arrivalTimes' draws exactly N
times with density proportional to one simulated rate path (a Poisson process
conditioned on its count), so @mean_rate@ only matters for reporting the
implied scale factor N / (duration × mean_rate).
-}
module Leios.TxGen.Timing (
    Timing (..),
    Diurnal (..),
    Layer (..),
    Episode (..),
    readTiming,
    validateTiming,
    poissonTiming,
    arrivalTimes,
) where

import Control.Monad (forM_, unless)
import Data.Aeson (FromJSON (..), withObject, (.!=), (.:), (.:?))
import Data.Array.Unboxed (UArray, listArray, (!))
import Data.Int (Int64)
import Data.List (sort, zipWith4)
import Data.Yaml qualified as Yaml
import Leios.TxGen.Random

data Timing = Timing
    { tSchemaVersion :: !Int
    , tMeanRate :: !Double
    , tDiurnal :: !Diurnal
    , tLayers :: ![Layer]
    , tEpisodes :: ![Episode]
    }
    deriving (Eq, Show)

data Diurnal = Diurnal {dAmplitude :: !Double, dPeakHourUtc :: !Double}
    deriving (Eq, Show)

data Layer = Layer {lTimescaleS :: !Double, lFactor :: !Double}
    deriving (Eq, Show)

data Episode = Episode {eMultiplier :: !Double, eDurationS :: !Double, ePerYear :: !Double}
    deriving (Eq, Show)

instance FromJSON Timing where
    parseJSON = withObject "timing spec" $ \o ->
        Timing
            <$> o .: "timing_schema_version"
            <*> o .: "mean_rate"
            <*> o .:? "diurnal" .!= Diurnal 0 0
            <*> o .:? "layers" .!= []
            <*> o .:? "episodes" .!= []

instance FromJSON Diurnal where
    parseJSON = withObject "diurnal" $ \o -> Diurnal <$> o .: "amplitude" <*> o .: "peak_hour_utc"

instance FromJSON Layer where
    parseJSON = withObject "layer" $ \o -> Layer <$> o .: "timescale_s" <*> o .: "factor"

instance FromJSON Episode where
    parseJSON = withObject "episode" $ \o ->
        Episode <$> o .: "multiplier" <*> o .: "duration_s" <*> o .: "per_year"

-- | A plain Poisson process at one transaction per second.
poissonTiming :: Timing
poissonTiming = Timing 1 1 (Diurnal 0 0) [] []

validateTiming :: Timing -> Either String Timing
validateTiming tm = do
    unless (tSchemaVersion tm == 1) $
        Left ("unsupported timing_schema_version " <> show (tSchemaVersion tm) <> " (expected 1)")
    unless (tMeanRate tm > 0) $ Left "mean_rate must be positive"
    let Diurnal a p = tDiurnal tm
    unless (a >= 0 && a < 1) $ Left "diurnal.amplitude must be in [0, 1)"
    unless (p >= 0 && p < 24) $ Left "diurnal.peak_hour_utc must be in [0, 24)"
    forM_ (tLayers tm) $ \(Layer tau f) -> do
        unless (tau > 0) $ Left "layer timescale_s must be positive"
        unless (f >= 1) $ Left "layer factor must be at least 1"
    forM_ (tEpisodes tm) $ \(Episode m d y) ->
        unless (m > 0 && d > 0 && y >= 0) $
            Left "episode multiplier and duration_s must be positive and per_year non-negative"
    pure tm

readTiming :: FilePath -> IO (Either String Timing)
readTiming path = do
    r <- Yaml.decodeFileEither path
    pure (either (Left . Yaml.prettyPrintParseException) validateTiming r)

{- | Draw exactly @n@ sorted arrival times in milliseconds, in @[0, durationMs)@.
@startHourUtc@ is the UTC hour of day at time 0 (for the diurnal term).
-}
arrivalTimes :: Timing -> Double -> Int64 -> Int -> Gen -> ([Int64], Gen)
arrivalTimes tm startHourUtc durMs n g0
    | n <= 0 || durMs <= 0 = ([], g0)
    | otherwise = (map toTime (sort xs), g3)
  where
    cellMs = max 1 (min 10000 (durMs `div` 100))
    nCells = fromIntegral ((durMs + cellMs - 1) `div` cellMs) :: Int
    starts = [fromIntegral i * cellMs | i <- [0 .. nCells - 1]]
    lens = [min cellMs (durMs - s) | s <- starts]
    startArr = listArray (0, nCells - 1) starts :: UArray Int Int64
    lenArr = listArray (0, nCells - 1) lens :: UArray Int Int64
    (logRates, g1) = layerSeries (tLayers tm) (fromIntegral cellMs / 1000) nCells g0
    (epiMults, g2) = episodeSeries (tEpisodes tm) durMs starts g1
    Diurnal amp peak = tDiurnal tm
    diurnal s l =
        let hour = startHourUtc + (fromIntegral s + fromIntegral l / 2) / 3.6e6
         in 1 + amp * cos (2 * pi * (hour - peak) / 24)
    weights = zipWith4 (\s l lr em -> diurnal s l * exp lr * em * fromIntegral l) starts lens logRates epiMults
    cum = listArray (0, nCells - 1) (scanl1 (+) weights) :: UArray Int Double
    total = cum ! (nCells - 1)
    (xs, g3) = uniforms n total g2
    toTime x =
        let i = search 0 (nCells - 1) x
            prev = if i == 0 then 0 else cum ! (i - 1)
            w = cum ! i - prev
            frac = if w > 0 then (x - prev) / w else 0
            t = startArr ! i + floor (frac * fromIntegral (lenArr ! i))
         in min (durMs - 1) (max 0 t)
    search a b x
        | a >= b = a
        | otherwise =
            let m = (a + b) `div` 2
             in if cum ! m > x then search a m x else search (m + 1) b x

uniforms :: Int -> Double -> Gen -> ([Double], Gen)
uniforms n scale = go n []
  where
    go k acc g
        | k <= 0 = (acc, g)
        | otherwise = let (u, g') = uniform01 g in go (k - 1) (u * scale : acc) g'

-- | Sum over layers of stationary log-scale Ornstein–Uhlenbeck series, one value per cell.
layerSeries :: [Layer] -> Double -> Int -> Gen -> ([Double], Gen)
layerSeries layers cellS n g0 = foldl step (replicate n 0, g0) layers
  where
    step (acc, g) (Layer tau factor) =
        let (zs, g') = ouSeries (log factor) (exp (negate cellS / tau)) n g
         in (zipWith (+) acc zs, g')

ouSeries :: Double -> Double -> Int -> Gen -> ([Double], Gen)
ouSeries sigma phi n g0 =
    let (e0, g1) = normal g0
        z0 = sigma * e0
     in go (n - 1) z0 [z0] g1
  where
    innovation = sigma * sqrt (1 - phi * phi)
    go k z acc g
        | k <= 0 = (reverse acc, g)
        | otherwise =
            let (e, g') = normal g
                z' = phi * z + innovation * e
             in go (k - 1) z' (z' : acc) g'

{- | Product over episodes of their multipliers, one value per cell (by cell start).
Each episode occurs a Poisson number of times with mean @per_year × duration / year@,
starting uniformly so that it overlaps the run.
-}
episodeSeries :: [Episode] -> Int64 -> [Int64] -> Gen -> ([Double], Gen)
episodeSeries eps durMs starts g0 = foldl step (map (const 1) starts, g0) eps
  where
    yearMs = 31557600000 :: Double
    step (acc, g) (Episode m durS perYear) =
        let epMs = durS * 1000
            (k, g1) = poisson (perYear * fromIntegral durMs / yearMs) g
            (onsets, g2) = uniforms k (fromIntegral durMs + epMs) g1
            inside s = any (\o -> let a = o - epMs in fromIntegral s >= a && fromIntegral s < a + epMs) onsets
         in (zipWith (\v s -> if inside s then v * m else v) acc starts, g2)
