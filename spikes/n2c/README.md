# 🤖 N2C submission spike

Throwaway check for [design-history.md](../../design-history.md) D23: can `pallas-network` 1.4.0 (txflow's Pallas pin) submit Dijkstra transactions to a Leios-prototype node over node-to-client (N2C) LocalTxSubmission, on one long-lived connection? Result (2026-11-23): yes. The journal entry is in [journal/2026-11.md](../../journal/2026-11.md).

It does three things:
1. Runs a query-mode handshake and prints the versions the node offers.
2. Opens one connection, negotiates a version, and submits each transaction file with the given era tag (7 is Dijkstra), printing the verdict and round-trip time.
3. Keeps rejects as raw CBOR, because Pallas 1.4.0's reject decoder knows eras only up to Conway.

```bash
cargo build --release --manifest-path spikes/n2c/Cargo.toml
spikes/n2c/target/release/n2c-spike "$CARDANO_NODE_SOCKET_PATH" 164 7 TX_FILE...
```

Each `TX_FILE` is a cardano-cli text envelope (`cborHex`) or bare hex. Submitting a new, valid transaction spends tADA (Musashi rules in [AGENTS.md](../../AGENTS.md)); resubmitting one already on chain costs nothing and exercises the reject path.

A second binary, `observe` (2026-11-24), checks observation and throughput. Results are in the journal and in D23. It also runs from the repository root:

```bash
O=spikes/n2c/target/release/observe
$O "$CARDANO_NODE_SOCKET_PATH" 164 era                         # current era index
$O "$CARDANO_NODE_SOCKET_PATH" 164 utxo TXINS.txt 300          # GetUTxOByTxIn, first 300 txid#ix lines
$O "$CARDANO_NODE_SOCKET_PATH" 164 hastx TXID                  # TxMonitor HasTx, three id encodings
$O "$CARDANO_NODE_SOCKET_PATH" 164 follow 600 TXID...          # mempool and UTxO#0 timeline, 500 ms polls
$O "$CARDANO_NODE_SOCKET_PATH" 164 bench 8 7 TX_FILE...        # resubmit over 8 connections
$O "$CARDANO_NODE_SOCKET_PATH" 164 mempool 240 15 MANIFEST...  # mempool census: ours / 1,300-byte / other
$O "$CARDANO_NODE_SOCKET_PATH" 164 sizes 6000 2000             # mempool capacity, bytes, count (TSV, UTC ms), every 2,000 ms
```

`bench` with transactions already on chain spends nothing; with new ones, it spends tADA.

This is not the client. The real submitter is planned as `txflow replay` (D23), delivered as a patch in `patches/txflow/`.
