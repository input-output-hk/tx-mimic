{-# LANGUAGE OverloadedStrings #-}

{- | The transaction-shape table (design-history.md D6, D12; schema version 2).

One row per transaction shape, integer columns in native units, sampled whole
(rows, not marginals) with probability proportional to @weight@. Column
definitions are in the header of @sql/tx_shape.sql.in@.

To make hand-written tables easy, only @size_bytes@, @n_inputs@ and
@n_outputs@ are required: other integer columns default to 0, @weight@ to 1 and
@tx_hash@ to empty. Blank lines and lines starting with @#@ are ignored. An
unknown column is an error, so a misspelled column name cannot be silently
dropped. The file may be gzip-compressed.
-}
module Leios.TxGen.Shape (
    ShapeRow (..),
    defaultRow,
    ShapeTable,
    tableRows,
    tableTotalWeight,
    mkShapeTable,
    parseShapeTable,
    readShapeTable,
    sampleRows,
    shapeColumns,
    weightedMean,
) where

import Codec.Compression.GZip qualified as GZip
import Control.Monad (foldM, forM, forM_, unless, when)
import Data.Array (Array, elems, listArray, (!))
import Data.Array.Unboxed (UArray)
import Data.Array.Unboxed qualified as U
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Int (Int64)
import Data.List (mapAccumL, nub)
import Leios.TxGen.Random (Gen, uniform01)

data ShapeRow = ShapeRow
    { srTxHash :: !BC.ByteString
    , srEpochNo :: !Int64
    , srSizeBytes :: !Int64
    , srInputs :: !Int64
    , srOutputs :: !Int64
    , srOutputsWithAssets :: !Int64
    , srAssetEntries :: !Int64
    , srOutputsInlineDatum :: !Int64
    , srOutputsScriptAddress :: !Int64
    , srMetadataBytes :: !Int64
    , srHasValidityStart :: !Int64
    , srScriptInputs :: !Int64
    , srExunitsMem :: !Int64
    , srExunitsSteps :: !Int64
    , srRefScripts :: !Int64
    , srRefScriptBytes :: !Int64
    , srRefInputsDatumOnly :: !Int64
    , srMintEntries :: !Int64
    , srWitnessScriptBytes :: !Int64
    , srWeight :: !Int64
    }
    deriving (Eq, Show)

-- | A one-input, one-output row of weight 1 with every other column 0.
defaultRow :: ShapeRow
defaultRow = ShapeRow "" 0 0 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1

intColumns :: [(BC.ByteString, ShapeRow -> Int64 -> ShapeRow)]
intColumns =
    [ ("epoch_no", \r v -> r{srEpochNo = v})
    , ("size_bytes", \r v -> r{srSizeBytes = v})
    , ("n_inputs", \r v -> r{srInputs = v})
    , ("n_outputs", \r v -> r{srOutputs = v})
    , ("n_outputs_with_assets", \r v -> r{srOutputsWithAssets = v})
    , ("n_asset_entries", \r v -> r{srAssetEntries = v})
    , ("n_outputs_inline_datum", \r v -> r{srOutputsInlineDatum = v})
    , ("n_outputs_script_address", \r v -> r{srOutputsScriptAddress = v})
    , ("metadata_bytes", \r v -> r{srMetadataBytes = v})
    , ("has_validity_start", \r v -> r{srHasValidityStart = v})
    , ("n_script_inputs", \r v -> r{srScriptInputs = v})
    , ("exunits_mem", \r v -> r{srExunitsMem = v})
    , ("exunits_steps", \r v -> r{srExunitsSteps = v})
    , ("n_ref_scripts", \r v -> r{srRefScripts = v})
    , ("ref_script_bytes", \r v -> r{srRefScriptBytes = v})
    , ("n_reference_inputs_datum_only", \r v -> r{srRefInputsDatumOnly = v})
    , ("n_mint_entries", \r v -> r{srMintEntries = v})
    , ("witness_script_bytes", \r v -> r{srWitnessScriptBytes = v})
    , ("weight", \r v -> r{srWeight = v})
    ]

requiredColumns :: [BC.ByteString]
requiredColumns = ["size_bytes", "n_inputs", "n_outputs"]

-- | Every column the table may contain (schema version 2).
shapeColumns :: [BC.ByteString]
shapeColumns = "tx_hash" : map fst intColumns

data ShapeTable = ShapeTable
    { stRows :: !(Array Int ShapeRow)
    , stCumulative :: !(UArray Int Double)
    }

tableRows :: ShapeTable -> [ShapeRow]
tableRows = elems . stRows

tableTotalWeight :: ShapeTable -> Double
tableTotalWeight t = let (_, hi) = U.bounds (stCumulative t) in stCumulative t U.! hi

-- | Weighted mean of a column over the table.
weightedMean :: (ShapeRow -> Int64) -> ShapeTable -> Double
weightedMean f t =
    sum [fromIntegral (f r) * fromIntegral (srWeight r) | r <- tableRows t] / tableTotalWeight t

-- | Validate rows and build the sampling table.
mkShapeTable :: [ShapeRow] -> Either String ShapeTable
mkShapeTable rows = do
    when (null rows) $ Left "shape table has no rows"
    forM_ (zip [1 :: Int ..] rows) (uncurry validateRow)
    let cumulative = snd (mapAccumL (\acc r -> let a = acc + fromIntegral (srWeight r) in (a, a)) 0 rows)
        n = length rows
    unless (last cumulative > 0) $ Left "shape table weights sum to zero"
    pure ShapeTable{stRows = listArray (0, n - 1) rows, stCumulative = U.listArray (0, n - 1) cumulative}

validateRow :: Int -> ShapeRow -> Either String ()
validateRow i r = do
    check (srInputs r >= 1) "n_inputs must be at least 1"
    check (srOutputs r >= 1) "n_outputs must be at least 1"
    check (srScriptInputs r <= srInputs r) "n_script_inputs exceeds n_inputs"
    check (srOutputsWithAssets r <= srOutputs r) "n_outputs_with_assets exceeds n_outputs"
    check (srOutputsInlineDatum r <= srOutputs r) "n_outputs_inline_datum exceeds n_outputs"
    check (srOutputsScriptAddress r <= srOutputs r) "n_outputs_script_address exceeds n_outputs"
    check (srHasValidityStart r <= 1) "has_validity_start must be 0 or 1"
  where
    check ok msg = unless ok $ Left ("row " <> show i <> ": " <> msg)

-- | Parse a (possibly gzip-compressed) TSV shape table.
parseShapeTable :: BL.ByteString -> Either String ShapeTable
parseShapeTable raw =
    case numbered of
        [] -> Left "shape table is empty"
        ((_, header) : body) -> do
            let names = BC.split '\t' header
            forM_ names $ \c -> unless (c `elem` shapeColumns) $ Left ("unknown column " <> show c)
            forM_ requiredColumns $ \c -> unless (c `elem` names) $ Left ("missing required column " <> show c)
            unless (length (nub names) == length names) $ Left "duplicate column in header"
            rows <- forM body (uncurry (parseRow names))
            mkShapeTable rows
  where
    bytes = if BL.take 2 raw == BL.pack [0x1f, 0x8b] then GZip.decompress raw else raw
    numbered =
        [ (n, l)
        | (n, l0) <- zip [1 :: Int ..] (BLC.lines bytes)
        , let l = stripCR (BL.toStrict l0)
        , not (BC.null l)
        , BC.head l /= '#'
        ]
    stripCR s = if not (BC.null s) && BC.last s == '\r' then BC.init s else s

parseRow :: [BC.ByteString] -> Int -> BC.ByteString -> Either String ShapeRow
parseRow names n line = do
    let fields = BC.split '\t' line
    unless (length fields == length names) $
        Left (loc <> "expected " <> show (length names) <> " fields, found " <> show (length fields))
    foldM step defaultRow (zip names fields)
  where
    loc = "line " <> show n <> ": "
    step r ("tx_hash", v) = Right r{srTxHash = v}
    step r (name, v) = case lookup name intColumns of
        Nothing -> Left (loc <> "unknown column " <> show name)
        Just set -> case BC.readInteger v of
            Just (i, rest)
                | BC.null rest, i >= 0, i <= toInteger (maxBound :: Int64) -> Right (set r (fromInteger i))
            _ -> Left (loc <> "column " <> show name <> ": not a non-negative integer: " <> show v)

readShapeTable :: FilePath -> IO (Either String ShapeTable)
readShapeTable path = parseShapeTable <$> BL.readFile path

-- | Draw @n@ rows independently, each with probability proportional to its weight.
sampleRows :: ShapeTable -> Int -> Gen -> ([ShapeRow], Gen)
sampleRows t n0 g0 = go n0 g0 []
  where
    cum = stCumulative t
    (lo, hi) = U.bounds cum
    total = cum U.! hi
    go k g acc
        | k <= 0 = (reverse acc, g)
        | otherwise =
            let (u, g') = uniform01 g
             in go (k - 1) g' (stRows t ! search lo hi (u * total) : acc)
    -- smallest index whose cumulative weight exceeds x (zero-weight rows are never chosen)
    search a b x
        | a >= b = a
        | otherwise =
            let m = (a + b) `div` 2
             in if cum U.! m > x then search a m x else search (m + 1) b x
