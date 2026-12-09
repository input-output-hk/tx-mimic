# 🤖 N2C submission spike (retired)

Throwaway check for [design-history.md](../../design-history.md) D23: can `pallas-network` 1.4.0 (txflow's Pallas pin) submit Dijkstra transactions to a Leios-prototype node over node-to-client (N2C) LocalTxSubmission, on one long-lived connection? Result (2026-11-23): yes. The journal entries are in [journal/2026-11.md](../../journal/2026-11.md).

The spike's code was removed on 2026-11-24, once everything it did was in txflow; it is in git history up to commit `ba11836` (`spikes/n2c/src/main.rs`, `spikes/n2c/src/bin/observe.rs`). Where each part went:

| Spike | txflow (our patches 0002 and 0003, upstream since [txflow v0.4.0](https://github.com/input-output-hk/txflow/releases/tag/v0.4.0); D27) |
|---|---|
| `n2c-spike`: handshake, submit with era tag 7, raw rejects | `Conn::open`, `Conn::submit`, `classify` in `crates/txflow/src/replay/n2c.rs` (patch 0002) |
| `observe era` | `check_context` (era, magic, protocol parameters) in `txflow fund` and `txflow replay` (0002) |
| `observe utxo` | `Conn::utxos_present` (0002) |
| `observe hastx` | `Conn::has_tx`, the era-wrapped id (0002) |
| `observe follow` | `txflow replay`'s observer (0002) |
| `observe bench` | `txflow replay --connections N` (0002) |
| `observe sizes` | `txflow mempool --every MS --for DURATION` (0003) |
| `observe mempool` | `txflow mempool --manifest M --size 1300` (0003) |
