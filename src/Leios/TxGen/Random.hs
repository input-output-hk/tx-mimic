{- | Deterministic pseudo-random helpers over SplitMix.

Everything random in the planner threads a 'Gen' explicitly, so the same seed
always gives the same plan (AGENTS.md: the sampler and temporal model are pure
and seedable).
-}
module Leios.TxGen.Random (
    Gen,
    mkGen,
    split,
    uniform01,
    uniformR,
    normal,
    poisson,
) where

import Data.Word (Word64)
import System.Random.SplitMix (SMGen, mkSMGen, nextDouble, splitSMGen)

type Gen = SMGen

mkGen :: Word64 -> Gen
mkGen = mkSMGen

split :: Gen -> (Gen, Gen)
split = splitSMGen

-- | Uniform in [0, 1).
uniform01 :: Gen -> (Double, Gen)
uniform01 = nextDouble

-- | Uniform in [lo, hi).
uniformR :: Double -> Double -> Gen -> (Double, Gen)
uniformR lo hi g = let (u, g') = nextDouble g in (lo + (hi - lo) * u, g')

-- | Standard normal variate (Box–Muller, using two uniforms per draw).
normal :: Gen -> (Double, Gen)
normal g0 =
    let (u1, g1) = nextDouble g0
        (u2, g2) = nextDouble g1
        r = sqrt (-(2 * log (1 - u1))) -- 1 - u1 is in (0, 1]
     in (r * cos (2 * pi * u2), g2)

{- | Poisson variate: Knuth's method for means up to 30, a rounded normal
approximation above.
-}
poisson :: Double -> Gen -> (Int, Gen)
poisson lambda g
    | lambda <= 0 = (0, g)
    | lambda > 30 =
        let (z, g') = normal g
         in (max 0 (round (lambda + sqrt lambda * z)), g')
    | otherwise = go 0 1 g
  where
    limit = exp (negate lambda)
    go :: Int -> Double -> Gen -> (Int, Gen)
    go k p gen =
        let (u, gen') = nextDouble gen
            p' = p * u
         in if p' <= limit then (k, gen') else go (k + 1) p' gen'
