{-# LANGUAGE OverloadedStrings #-}

{- | Reading a txflow manifest (vendor/txflow specs/data-model.md § Manifest):
built sizes of the workload transactions and, from their CBOR, the bytes that
txflow's mandatory attribution adds (design-history.md D18).

txflow tags every experiment transaction with a CIP-20 message under metadata
label 674 (@txflow/1 cli@, the spec hash, the run ID and index). That costs the
label's map entry and, when it is a transaction's only auxiliary data, the whole
auxiliary-data map plus the 35-byte auxiliary-data hash in the body (key 7 and a
32-byte hash). 'attributionBytes' measures exactly what removing it would save.
Brian (2026-11-23): the attribution is accepted overhead, so fidelity compares
sizes without it.
-}
module Leios.TxGen.Manifest (
    BuiltTx (..),
    readManifest,
    attributionBytes,
) where

import Data.Aeson (FromJSON (..), eitherDecodeFileStrict', withObject, (.:))
import Data.Bits (shiftR, (.&.))
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as B16
import Data.ByteString.Char8 qualified as BC
import Data.Char (isDigit)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IM
import Data.Word (Word64)

data BuiltTx = BuiltTx
    { btSize :: !Int64
    , btAttribution :: !Int64
    -- ^ bytes the transaction would lose without txflow's attribution
    }
    deriving (Eq, Show)

data ManifestTx = ManifestTx {mtName :: String, mtKind :: String, mtSize :: Int64, mtCbor :: String}

instance FromJSON ManifestTx where
    parseJSON = withObject "manifest tx" $ \v ->
        ManifestTx <$> v .: "name" <*> v .: "kind" <*> v .: "size" <*> v .: "cbor_hex"

newtype Manifest = Manifest [ManifestTx]

instance FromJSON Manifest where
    parseJSON = withObject "manifest" $ \v -> Manifest <$> v .: "txs"

-- | Workload transactions (names @t<index>@) of a manifest, by workload index.
readManifest :: FilePath -> IO (Either String (IM.IntMap BuiltTx))
readManifest path = do
    decoded <- eitherDecodeFileStrict' path
    pure $ do
        Manifest txs <- decoded
        entries <- sequence [entry t digits | t <- txs, mtKind t == "experiment", 't' : digits <- [mtName t], not (null digits), all isDigit digits]
        pure (IM.fromList entries)
  where
    entry t digits = do
        bytes <- either (\e -> Left (mtName t <> ": bad cbor_hex: " <> e)) Right (B16.decode (BC.pack (mtCbor t)))
        att <- either (\e -> Left (mtName t <> ": " <> e)) Right (attributionBytes bytes)
        pure (read digits, BuiltTx (mtSize t) att)

{- | Bytes txflow's label-674 attribution adds to a serialized transaction
@[body, witnesses, auxiliary data]@: its map entry, or — when it is the only
metadata — the whole auxiliary-data map (which would otherwise be @null@, one
byte) plus the body's 35-byte auxiliary-data hash entry.
-}
attributionBytes :: BS.ByteString -> Either String Int64
attributionBytes b = do
    (_, _, i0) <- header b 0
    bodyEnd <- skip b i0
    witEnd <- skip b bodyEnd
    if byteAt witEnd == 0xf6
        then pure 0
        else do
            (mt, entries, j0) <- header b witEnd
            if mt /= 5
                then Left "auxiliary data is not a metadata map"
                else do
                    (att, others) <- mapEntries (fromIntegral entries) j0 0 0
                    pure $
                        if others == 0 && att > 0
                            then fromIntegral (BS.length b - witEnd) - 1 + 35
                            else att
  where
    byteAt i = if i < BS.length b then BS.index b i else 0
    mapEntries :: Int -> Int -> Int64 -> Int -> Either String (Int64, Int)
    mapEntries 0 _ att others = Right (att, others)
    mapEntries k j att others = do
        (_, key, _) <- header b j
        afterKey <- skip b j
        afterVal <- skip b afterKey
        if key == 674
            then mapEntries (k - 1) afterVal (fromIntegral (afterVal - j)) others
            else mapEntries (k - 1) afterVal att (others + 1)

-- | Major type, argument and offset after a CBOR item's header.
header :: BS.ByteString -> Int -> Either String (Int, Word64, Int)
header b i
    | i >= BS.length b = Left "truncated CBOR"
    | ai < 24 = Right (mt, fromIntegral ai, i + 1)
    | ai <= 27 =
        let n = 2 ^ (ai - 24) :: Int
         in if i + n >= BS.length b
                then Left "truncated CBOR"
                else Right (mt, BS.foldl' (\acc w -> acc * 256 + fromIntegral w) 0 (BS.take n (BS.drop (i + 1) b)), i + 1 + n)
    | otherwise = Left "indefinite-length CBOR not supported"
  where
    ib = BS.index b i
    mt = fromIntegral (ib `shiftR` 5)
    ai = fromIntegral (ib .&. 31) :: Int

-- | Offset just after the CBOR item starting at @i@.
skip :: BS.ByteString -> Int -> Either String Int
skip b i = do
    (mt, v, j) <- header b i
    case mt of
        0 -> Right j
        1 -> Right j
        2 -> Right (j + fromIntegral v)
        3 -> Right (j + fromIntegral v)
        4 -> items (fromIntegral v) j
        5 -> items (2 * fromIntegral v) j
        6 -> skip b j
        _ -> Right j
  where
    items :: Int -> Int -> Either String Int
    items 0 k = Right k
    items n k = skip b k >>= items (n - 1)
