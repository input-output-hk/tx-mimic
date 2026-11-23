{-# LANGUAGE OverloadedStrings #-}

{- | Render a 'Plan' as a txflow experiment spec (design-history.md D11): txflow's
graph-IR syntax and semantics (specs/data-model.md, format @version: 0@), with
explicit @sources@, @txs@ and a per-transaction @schedule@. txflow's own limits
(one-hour offsets, 8 KB metadata, …) are deliberately not enforced here.

Names: sources @sNNNNNN@, setup (minting) transactions @uNNNNNN@, pool
transactions @rNNNNNN@, workload transactions @tNNNNNN@, clean-up transactions
@cNNNNNN@ (zero-padded to a common width). Labels: @setup@ (minting and pool),
@workload@ and @cleanup@. Every output goes to the single run wallet.
-}
module Leios.TxGen.Txflow (
    RenderConfig (..),
    renderSpec,
    metadataLabel,
) where

import Data.ByteString.Builder (Builder, int64Dec, intDec, string7, stringUtf8, word64Dec)
import Data.Int (Int64)
import Data.List (intersperse)
import Data.Word (Word64)
import Leios.TxGen.Plan
import Leios.TxGen.Shape (ShapeRow (..))

data RenderConfig = RenderConfig
    { rcExperiment :: !String
    , rcSeed :: !Word64
    , rcWallet :: !String
    , rcTarget :: !String
    , rcVia :: !String
    , rcHeader :: ![String]
    -- ^ comment lines written at the top (provenance)
    }

{- | Metadata label carrying the planned @metadata_bytes@ (txflow reserves 674,
1022 and, for padding, 1023).
-}
metadataLabel :: Int
metadataLabel = 1000

renderSpec :: RenderConfig -> Plan -> Builder
renderSpec rc plan =
    mconcat
        [ foldMap (\l -> "# " <> stringUtf8 l <> "\n") (rcHeader rc)
        , "version: 0\n"
        , "experiment: " <> quoted (rcExperiment rc) <> "\n"
        , "seed: " <> word64Dec (rcSeed rc) <> "\n"
        , "wallets: { " <> wallet <> ": {} }\n"
        , if null (planPolicies plan)
            then ""
            else "policies:\n" <> foldMap policy (planPolicies plan)
        , "sources:\n"
        , foldMap source (zip [0 ..] (planSources plan))
        , "txs:\n"
        , foldMap setupTx (planSetup plan)
        , foldMap poolTx (planPool plan)
        , foldMap workloadTx (planTxs plan)
        , foldMap cleanupTx (planCleanup plan)
        , "schedule:\n  releases:\n"
        , foldMap (\s -> release (setupName (stIndex s)) 0) (planSetup plan)
        , foldMap (\p -> release (poolName (poIndex p)) 0) (planPool plan)
        , foldMap (\t -> release (txName (ptIndex t)) (planSetupLeadMs plan + ptTimeMs t)) (planTxs plan)
        , foldMap (\c -> release (cleanupName (ctIndex c)) (ctTimeMs c)) (planCleanup plan)
        ]
  where
    wallet = string7 (rcWallet rc)
    width =
        maximum
            [ 6
            , digits (length (planSources plan))
            , digits (length (planSetup plan))
            , digits (length (planPool plan))
            , digits (length (planTxs plan))
            , digits (length (planCleanup plan))
            ]
    digits = length . show
    padded c i = let s = show i in string7 (c : replicate (width - length s) '0' ++ s)
    sourceName = padded 's'
    txName = padded 't'
    cleanupName = padded 'c'
    setupName = padded 'u'
    poolName = padded 'r'
    refName (Source s) = sourceName s
    refName (Output i j) = txName i <> "." <> intDec j
    refName (SetupOutput i j) = setupName i <> "." <> intDec j
    refName (CleanupOutput c) = cleanupName c <> ".0"
    refName (PoolOutput p j) = poolName p <> "." <> intDec j
    list xs = "[" <> mconcat (intersperse ", " xs) <> "]"
    source (s, v) = "  " <> sourceName s <> ": { owner: " <> wallet <> ", lovelace: " <> int64Dec v <> " }\n"
    policy p = "  " <> policyName p <> ": { after_slot: " <> intDec p <> " }\n"
    policyName p = let s = show p in string7 ('p' : replicate (2 - length s) '0' ++ s)
    asset h = policyName (assetPolicy npol (hAsset h)) <> "." <> string7 (assetName (hAsset h))
    npol = planPolicyCount plan
    holdings hs = "{ " <> mconcat (intersperse ", " [asset h <> ": " <> int64Dec (hQty h) | h <- hs]) <> " }"
    mintField [] = ""
    mintField hs = ", mint: " <> holdings hs

    setupTx s =
        "  "
            <> setupName (stIndex s)
            <> ": { inputs: ["
            <> refName (stInput s)
            <> "]"
            <> mintField (stMint s)
            <> ", outputs: [{ to: "
            <> wallet
            <> ", lovelace: "
            <> lovelace (case stOutputs s of v : _ -> v; [] -> MinValue)
            <> ", tokens: "
            <> holdings (stMint s)
            <> " }, { to: "
            <> wallet
            <> ", lovelace: change }], labels: [setup] }\n"

    poolTx p =
        "  "
            <> poolName (poIndex p)
            <> ": { inputs: ["
            <> refName (poInput p)
            <> "], outputs: ["
            <> mconcat (map (\o -> "{ to: " <> wallet <> ", lovelace: min" <> maybe "" (\b -> ", reference_script: { bytes: " <> int64Dec b <> " }") o <> " }, ") (poOutputs p))
            <> "{ to: "
            <> wallet
            <> ", lovelace: change }], labels: [setup] }\n"

    workloadTx t =
        let row = ptRow t
            nInline = ptInlineDatums t
            outs = zipWith3 (output (ptPadBytes t) nInline) [0 ..] (ptOutputs t) (ptTokens t)
            meta
                | ptMetadataBytes t > 0 =
                    ", metadata: { " <> intDec metadataLabel <> ": " <> list (map quotedB (metadataItems (ptMetadataBytes t))) <> " }"
                | otherwise = ""
            validity = if srHasValidityStart row > 0 then ", validity: { from: 0 }" else ""
            refs = map fst (ptRefScripts t) ++ ptDatumRefs t
            cost = case ptCost t of
                Just c -> ", cost: { cpu: " <> int64Dec (costSteps c) <> ", mem: " <> int64Dec (costMem c) <> " }"
                Nothing -> ""
         in "  "
                <> txName (ptIndex t)
                <> ": { inputs: "
                <> list (map refName (ptInputs t))
                <> (if null refs then "" else ", reference_inputs: " <> list (map refName refs))
                <> ", outputs: "
                <> list outs
                <> mintField (ptMint t)
                <> ", labels: [workload]"
                <> meta
                <> validity
                <> cost
                <> " }\n"

    output :: Maybe Int64 -> Int -> Int -> OutValue -> [Holding] -> Builder
    output pad nInline j v hs =
        "{ to: "
            <> wallet
            <> ", lovelace: "
            <> lovelace v
            -- the change output lists no tokens: txflow gives it what the others leave
            <> (if null hs || v == ChangeValue then "" else ", tokens: " <> holdings hs)
            <> (if j == 0 then maybe "" (\p -> ", pad_bytes: " <> int64Dec p) pad else "")
            <> (if j < nInline then ", datum: { inline: " <> quoted inlineDatum <> " }" else "")
            <> " }"
    lovelace (Explicit n) = int64Dec n
    lovelace MinValue = "min"
    lovelace ChangeValue = "change"

    cleanupTx c =
        "  "
            <> cleanupName (ctIndex c)
            <> ": { inputs: "
            <> list (map refName (ctInputs c))
            <> mintField (ctBurn c)
            <> ", outputs: [{ to: "
            <> wallet
            <> ", lovelace: change }], labels: [cleanup] }\n"

    release name ms =
        "    - { select: { names: ["
            <> name
            <> "] }, target: "
            <> string7 (rcTarget rc)
            <> ", via: "
            <> string7 (rcVia rc)
            <> ", at: "
            <> int64Dec ms
            <> "ms }\n"

-- | A 32-byte CBOR byte string (@0x5820@ header), as an inline datum.
inlineDatum :: String
inlineDatum = "5820" ++ replicate 64 '0'

{- | Metadata items whose CBOR encoding totals about @n@ bytes: 64-byte byte
strings (66 bytes encoded, the ledger's per-string maximum) plus one shorter
remainder, written in txflow's @0x@ hex form.
-}
metadataItems :: Int64 -> [String]
metadataItems n =
    let full = fromIntegral (n `div` 66) :: Int
        rest = fromIntegral (n `mod` 66) :: Int
        item k = "0x" ++ replicate (2 * k) 'a'
        tailItem
            | rest > 2 = [item (rest - 2)]
            | full == 0 = [item 1]
            | otherwise = []
     in replicate full (item 64) ++ tailItem

quoted :: String -> Builder
quoted s = "\"" <> stringUtf8 (concatMap esc s) <> "\""
  where
    esc '"' = "\\\""
    esc '\\' = "\\\\"
    esc c = [c]

quotedB :: String -> Builder
quotedB = quoted
