//! UTxO plan (design/design-history.md D13, D14, D20, D22): transactions whose inputs
//! come from earlier outputs or from pre-run funding sources, native assets
//! carried and minted as the shape table says, lovelace values worked out
//! backwards, a setup phase that mints the token supply the workload needs and
//! creates the reference-input pool, and a clean-up phase that burns every
//! leftover token and consolidates every leftover output.
//!
//! **Timeline.** Setup transactions are released at time 0; the workload
//! starts `setup_lead_ms` later (its arrival times are relative to that
//! start); clean-up follows the workload. Readiness compares absolute times.
//!
//! **Allocation** is greedy in arrival order. An input reuses the oldest
//! earlier output of the right kind that is at least `lag` old and whose depth
//! still allows extension; otherwise it becomes a new funding source, funded
//! before the run starts. A transaction's depth is 0 if it spends only sources
//! and setup outputs, and otherwise one more than its deepest parent; outputs
//! at the maximum depth are left for clean-up.
//!
//! **Native assets** (phase 2). Assets are synthetic: asset `i` is `a<i>`
//! under a time-lock policy ([`asset_policy`]). A row with `A` asset outputs
//! and `E` asset entries places `E` entries round-robin over a set `S` of
//! distinct assets, so every asset in `S` is placed, no output repeats an
//! asset, and nothing is left for `change`; `S` is the `M` assets the row
//! mints plus one token input holding `s` distinct assets,
//! `⌈E/A⌉ − M ≤ s ≤ E − M` (none when the mints suffice). A row with mint
//! entries but no asset outputs burns a token input of exactly `M` assets.
//! When no suitable token output is ready, a setup transaction mints one.
//!
//! **Values.** Each transaction needs `fee bound + Σ output needs` from its
//! inputs, split equally among them. A consumed output carries its share of
//! its consumer's need (at least its minimum ADA, which grows with its
//! assets); any other output is `min` (txflow sizes it); one output per
//! transaction is `change`. Bounds are conservative: over-funding costs
//! nothing on Musashi and clean-up recovers it.
//!
//! **Plutus** (phase 3, D22). A row with execution units gets a txflow `cost`
//! at the nearest point txflow's burner can reach ([`burner_cost`]); txflow
//! then adds the burner-locked "fuel" input and a shared collateral input, so
//! the row's other inputs number one fewer (at least one). Reference scripts
//! and datum-only reference inputs are reference inputs to a pool of outputs
//! that pool transactions (released with the setup) create:
//! reference-script outputs of grid sizes ([`ref_script_sizes`]) and plain
//! outputs standing in for datum outputs (txflow has no datums yet). Workload
//! transactions only read the pool; clean-up spends it.

use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};

use crate::shape::ShapeRow;

/// An exact fraction, for the ledger's fee arithmetic.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ratio {
    pub num: i128,
    pub den: i128,
}

impl Ratio {
    pub const fn new(num: i128, den: i128) -> Ratio {
        Ratio { num, den }
    }
    fn int(n: i64) -> Ratio {
        Ratio::new(n as i128, 1)
    }
    fn add(self, o: Ratio) -> Ratio {
        Ratio::new(self.num * o.den + o.num * self.den, self.den * o.den).reduced()
    }
    fn mul(self, o: Ratio) -> Ratio {
        Ratio::new(self.num * o.num, self.den * o.den).reduced()
    }
    fn reduced(self) -> Ratio {
        let g = gcd(self.num.unsigned_abs(), self.den.unsigned_abs()).max(1) as i128;
        Ratio::new(self.num / g, self.den / g)
    }
    fn ceiling(self) -> i64 {
        self.num.div_euclid(self.den) as i64 + i64::from(self.num.rem_euclid(self.den) != 0)
    }
}

fn gcd(a: u128, b: u128) -> u128 {
    if b == 0 {
        a
    } else {
        gcd(b, a % b)
    }
}

/// Integer division rounding up, for non-negative operands.
pub fn ceil_div(x: i64, y: i64) -> i64 {
    (x + y - 1).div_euclid(y)
}

#[derive(Clone, Debug, PartialEq)]
pub struct PlanConfig {
    /// minimum age of an output before a later transaction may spend it
    pub lag_ms: i64,
    /// longest dependency chain allowed (one rejection orphans its descendants)
    pub max_depth: usize,
    /// lovelace; fee bound of setup and clean-up transactions (`minFeeA × maxTxSize + minFeeB`)
    pub fee_upper_bound: i64,
    /// the network's linear fee (Musashi: 44 per byte + 155381); a workload
    /// transaction's fee bound is 110% of this at its size bound ([`tx_fee_bound`])
    pub min_fee_a: i64,
    pub min_fee_b: i64,
    /// lovelace; bound on an ADA-only output's minimum ADA
    pub min_utxo_upper_bound: i64,
    /// for the minimum ADA of outputs holding assets
    pub coins_per_utxo_byte: i64,
    /// settling time before each clean-up level
    pub cleanup_delay_ms: i64,
    /// inputs per clean-up transaction (at least 2)
    pub cleanup_batch: usize,
    /// asset entries burned per clean-up transaction, at most
    pub cleanup_max_burn: usize,
    /// pad only when the target exceeds the natural-size estimate by this much
    pub pad_margin_bytes: i64,
    pub max_tx_size: i64,
    /// txflow pads in 64-byte metadata chunks and so overshoots a target (by up
    /// to 70 bytes, measured 2026-11-23); padding targets are capped this far
    /// below `max_tx_size` so the built transaction stays within it
    pub pad_overshoot_bytes: i64,
    /// bytes txflow's mandatory label-674 attribution adds to a padded
    /// transaction (67–72 measured, median 71; 2026-11-23). Accepted overhead
    /// (Brian): padding aims at the mainnet size plus this, so that the built
    /// size minus the attribution matches mainnet (D18)
    pub attribution_bytes: i64,
    /// mean of txflow's padding overshoot (uniform over about 4–70 bytes, mean
    /// 36, measured); subtracted so built sizes center on the target
    pub pad_overshoot_mean_bytes: i64,
    /// bytes the attribution adds when it is a transaction's only auxiliary
    /// data: the whole map plus the body's auxiliary-data hash (102–107
    /// measured, median 106)
    pub attribution_aux_only_bytes: i64,
    /// emit inline datums (txflow's IR does not implement `datum` yet; off by default)
    pub inline_datums: bool,
    /// metadata beyond this moves into padding (txflow caps metadata at 8192
    /// encoded bytes; padding is also auxiliary data, so the size is unchanged)
    pub max_metadata_bytes: i64,
    /// realize native assets (phase 2); off gives ADA-only transactions
    pub assets: bool,
    /// number of synthetic time-lock policies
    pub policies: usize,
    /// units minted per asset (large, so repeated splitting never runs out)
    pub mint_quantity: i64,
    /// asset entries per output, at most: keeps an output's value under the
    /// network's `maxValueSize` (5000 bytes on Musashi)
    pub max_entries_per_output: usize,
    /// end with the clean-up phase (D14); off leaves leftovers, tokens
    /// included, at the run address (D21)
    pub cleanup: bool,
    /// pad to mainnet sizes (off only to calibrate [`natural_size_estimate`])
    pub padding: bool,
    /// time from the setup releases to the workload's start (at least the lag)
    pub setup_lead_ms: i64,
    /// realize Plutus execution, reference scripts and datum-only reference
    /// inputs (phase 3); off gives transactions without scripts
    pub scripts: bool,
    pub burner: Burner,
    /// the network's per-transaction execution limits (`maxTxExecutionUnits`)
    pub max_tx_steps: i64,
    pub max_tx_mem: i64,
    /// lovelace per CPU step and per memory unit (`executionUnitPrices`)
    pub price_steps: Ratio,
    pub price_mem: Ratio,
    pub collateral_percentage: i64,
    /// reference-script sizes are multiples of this, plus half of it for one
    /// script per transaction, so a transaction's total lands mid-bin
    /// ([`ref_script_sizes`]); also the fidelity resolution of `ref_script_bytes`
    pub ref_script_grid: i64,
    /// largest pool script; with `pool_tx_script_bytes` it keeps pool
    /// transactions under `maxTxSize` (txflow allows 16384 − 400 bytes of
    /// scripts per transaction)
    pub max_ref_script_bytes: i64,
    /// reference-script bytes one pool transaction creates, at most
    pub pool_tx_script_bytes: i64,
    /// the reference-script fee: `minFeeRefScriptCostPerByte`, rising by
    /// `refScriptCostMultiplier` every `refScriptCostStride` bytes
    pub ref_script_cost_per_byte: Ratio,
    pub ref_script_stride: i64,
    pub ref_script_multiplier: Ratio,
    /// `maxRefScriptSizePerTx`: reference-script bytes a transaction may spend or read
    pub max_ref_script_bytes_per_tx: i64,
    /// reference-script bytes one clean-up transaction spends, at most
    pub cleanup_max_ref_bytes: i64,
}

impl Default for PlanConfig {
    fn default() -> Self {
        PlanConfig {
            lag_ms: 60_000,
            max_depth: 50,
            fee_upper_bound: 44 * 16384 + 155_381,
            min_fee_a: 44,
            min_fee_b: 155_381,
            min_utxo_upper_bound: 1_200_000,
            coins_per_utxo_byte: 4310,
            cleanup_delay_ms: 120_000,
            cleanup_batch: 100,
            cleanup_max_burn: 150,
            pad_margin_bytes: 16,
            max_tx_size: 16384,
            pad_overshoot_bytes: 80,
            attribution_bytes: 70,
            pad_overshoot_mean_bytes: 36,
            attribution_aux_only_bytes: 106,
            inline_datums: false,
            max_metadata_bytes: 8000,
            assets: true,
            policies: 16,
            mint_quantity: 1_000_000_000_000,
            max_entries_per_output: 200,
            cleanup: true,
            padding: true,
            setup_lead_ms: 120_000,
            scripts: true,
            burner: MUSASHI_BURNER,
            max_tx_steps: 10_000_000_000,
            max_tx_mem: 16_500_000,
            price_steps: Ratio::new(721, 10_000_000),
            price_mem: Ratio::new(577, 10_000),
            collateral_percentage: 150,
            ref_script_grid: 512,
            max_ref_script_bytes: 15360,
            pool_tx_script_bytes: 15400,
            ref_script_cost_per_byte: Ratio::new(15, 1),
            ref_script_stride: 25600,
            ref_script_multiplier: Ratio::new(6, 5),
            max_ref_script_bytes_per_tx: 204_800,
            cleanup_max_ref_bytes: 150_000,
        }
    }
}

/// The affine cost of txflow's burner script (txflow
/// `crates/txflow/src/burner.rs`): a run with `h` hashes of `w` 8-byte words
/// and `l` countdown loops uses `base + h (hash + (w − 1) hash_word) + l count`
/// CPU steps and `base + h hash + l count` memory units, with `1 ≤ w ≤ 8192`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Burner {
    pub base_steps: i64,
    pub base_mem: i64,
    pub hash_steps: i64,
    pub hash_mem: i64,
    pub hash_word_steps: i64,
    pub count_steps: i64,
    pub count_mem: i64,
    pub max_words: i64,
}

/// The burner under Musashi's Plutus V3 cost model (protocol version 12),
/// measured 2026-11-23 with txflow's `Calibration::predict` and checked
/// against `Calibration::run` (design/journal/2026-11.md). Re-measured 2026-12-04
/// under the respun Musashi's Plutus V3 cost model (its Conway genesis, 251
/// entries) at protocol versions 11 and 12, with txflow v0.4.0: identical.
/// Re-measure when the cost model changes; txflow evaluates every run anyway,
/// so a stale calibration costs fidelity, not validity.
///
/// Measured under Musashi's Plutus V3 cost model; the test
/// `built_in_protocol_parameters_match_the_packaged_snapshot` pins that model's
/// hash, so a new cost model in the snapshot fails it until these are measured
/// again.
pub const MUSASHI_BURNER: Burner = Burner {
    base_steps: 7_576_215,
    base_mem: 38_164,
    hash_steps: 983_251,
    hash_mem: 3408,
    hash_word_steps: 8356,
    count_steps: 693_590,
    count_mem: 2904,
    max_words: 8192,
};

/// Execution units a transaction's script run uses.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cost {
    pub steps: i64,
    pub mem: i64,
}

/// The execution units txflow's burner will use for a target: the target
/// clamped to the burner's floor and the per-transaction limit, then moved to
/// a point the burner reaches. Memory is kept (to within one countdown loop,
/// 2,904 units) unless the target's steps per memory unit exceed what hashing
/// reaches (about 20,000), when memory rises. Steps are kept (to within one
/// hashed word per hash) unless their ratio to memory is below what counting
/// reaches (about 239), when steps rise. The point is then re-solved until it
/// is a fixed point, because txflow's `solve` starts again from the point:
/// rounding down can admit fewer hashes. So the result is exactly what
/// txflow's `Calibration::predict` gives for the knobs txflow's `solve`
/// chooses for it (checked on 3,387 runs, 2026-11-23).
pub fn burner_cost(cfg: &PlanConfig, steps: i64, mem: i64) -> Cost {
    let mut c = solve_burner(cfg, steps, mem);
    for _ in 0..8 {
        let next = solve_burner(cfg, c.steps, c.mem);
        if next == c {
            break;
        }
        c = next;
    }
    c
}

/// One pass of [`burner_cost`].
fn solve_burner(cfg: &PlanConfig, steps0: i64, mem0: i64) -> Cost {
    let b = cfg.burner;
    let es = steps0.clamp(b.base_steps, cfg.max_tx_steps.max(b.base_steps)) - b.base_steps;
    let em = mem0.clamp(b.base_mem, cfg.max_tx_mem.max(b.base_mem)) - b.base_mem;
    let hash_max = b.hash_steps + b.hash_word_steps * (b.max_words - 1);
    let loops = |h: i64| (em - h * b.hash_mem).div_euclid(b.count_mem);
    let counted = |h: i64| loops(h) * b.count_steps;
    let words_for = |h: i64, left: i64| {
        (1 + (left.div_euclid(h) - b.hash_steps).max(0) / b.hash_word_steps.max(1))
            .clamp(1, b.max_words)
    };
    let point = |h: i64, w: i64, l: i64| Cost {
        steps: b.base_steps + h * (b.hash_steps + b.hash_word_steps * (w - 1)) + l * b.count_steps,
        mem: b.base_mem + h * b.hash_mem + l * b.count_mem,
    };
    if es < counted(0) + b.hash_steps {
        return point(0, 1, loops(0));
    }
    match (1..=em / b.hash_mem).find(|&h| es <= counted(h) + h * hash_max) {
        Some(h) => point(h, words_for(h, es - counted(h)), loops(h)),
        None => {
            let h = ceil_div(es, hash_max).max(1);
            point(h, words_for(h, es), 0)
        }
    }
}

/// The execution fee of a script run, as the ledger computes it (rounded up).
pub fn execution_fee(cfg: &PlanConfig, c: Cost) -> i64 {
    cfg.price_steps
        .mul(Ratio::int(c.steps))
        .add(cfg.price_mem.mul(Ratio::int(c.mem)))
        .ceiling()
}

/// The ledger's reference-script fee for `n` bytes (Conway's tiered
/// `tierRefScriptFee`, rounded up).
pub fn ref_script_fee(cfg: &PlanConfig, n: i64) -> i64 {
    let stride = cfg.ref_script_stride;
    let mut acc = Ratio::int(0);
    let mut price = cfg.ref_script_cost_per_byte;
    let mut n = n;
    while n >= stride {
        acc = acc.add(Ratio::int(stride).mul(price));
        price = price.mul(cfg.ref_script_multiplier);
        n -= stride;
    }
    acc.add(Ratio::int(n).mul(price)).ceiling()
}

/// Sizes of the `n` reference scripts standing in for a row's `total` bytes:
/// `n − 1` multiples of the grid `g` and one script of a multiple plus `g/2`,
/// so the sum is the middle of `total`'s `g`-byte bin. The bin is split as
/// evenly as possible; fewer scripts when the bin is too small for `n` (every
/// script is at least `g/2` bytes); each script at most
/// `max_ref_script_bytes`. The flag says whether the total had to be clipped.
pub fn ref_script_sizes(cfg: &PlanConfig, n: i64, total: i64) -> (Vec<i64>, bool) {
    if n <= 0 || total <= 0 {
        return (vec![], false);
    }
    let g = cfg.ref_script_grid;
    let half = g / 2;
    let q0 = cfg.max_ref_script_bytes_per_tx.min(total) / g;
    let n1 = n.min(q0 + 1);
    let k_body = cfg.max_ref_script_bytes / g;
    let k_tail = (cfg.max_ref_script_bytes - half) / g;
    let q = q0.min(k_tail + (n1 - 1) * k_body);
    let clipped = q < total / g;
    let (k, r) = (q / n1, q % n1);
    // parts: r of k + 1, then n1 − r of k; the smallest (last) is the tail
    let mut parts: Vec<i64> = (0..n1).map(|i| if i < r { k + 1 } else { k }).collect();
    let tail_k = parts.pop().unwrap_or(0);
    parts.reverse();
    let mut sizes = vec![tail_k * g + half];
    sizes.extend(parts.into_iter().map(|p| p * g));
    (sizes, clipped)
}

/// Synthetic assets per policy block ([`asset_policy`]).
pub const ASSETS_PER_POLICY: usize = 32;

/// Policy index (1-based) of a synthetic asset. Consecutive asset ids share a
/// policy in blocks of [`ASSETS_PER_POLICY`], so the assets minted together
/// (and the outputs holding them) carry few policies, as multi-asset outputs
/// on mainnet mostly do. ❓🤖 **SCRUTINY:** the shape table does not record
/// policies per output; the block size is an assumption (D20).
pub fn asset_policy(n_policies: usize, a: usize) -> usize {
    (a / ASSETS_PER_POLICY) % n_policies.max(1) + 1
}

/// Asset name of a synthetic asset.
pub fn asset_name(a: usize) -> String {
    format!("a{a}")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Ref {
    Source(usize),
    /// workload transaction index, output index
    Output(usize, usize),
    /// setup transaction index, output index
    SetupOutput(usize, usize),
    /// the single output of a clean-up transaction
    CleanupOutput(usize),
    /// pool transaction index, output index
    PoolOutput(usize, usize),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutValue {
    Explicit(i64),
    Min,
    Change,
}

/// An asset and a quantity (negative in a burn).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Holding {
    pub asset: usize,
    pub qty: i64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PlannedTx {
    pub index: usize,
    /// arrival, relative to the workload's start
    pub time_ms: i64,
    pub row: ShapeRow,
    pub inputs: Vec<Ref>,
    pub depth: usize,
    pub outputs: Vec<OutValue>,
    /// assets each output holds; the `change` output's are implied (txflow
    /// gives it whatever the others leave)
    pub tokens: Vec<Vec<Holding>>,
    /// minted (positive) or burned (negative)
    pub mint: Vec<Holding>,
    pub pad_bytes: Option<i64>,
    /// lovelace reserved for the fee ([`tx_fee_bound`])
    pub fee_bound: i64,
    /// outputs (the first ones) given an inline datum
    pub inline_datums: usize,
    /// metadata emitted (the row's, capped at `max_metadata_bytes`)
    pub metadata_bytes: i64,
    /// the script run (txflow adds its fuel input, which is not in `inputs`,
    /// and a collateral input)
    pub cost: Option<Cost>,
    /// reference inputs carrying reference scripts, with each script's size
    pub ref_scripts: Vec<(Ref, i64)>,
    /// reference inputs standing in for datum-only reference inputs
    pub datum_refs: Vec<Ref>,
    /// [`natural_size_estimate`]
    pub natural_size: i64,
}

/// Mints a token supply for the workload: one input (a source), a token
/// output and an ADA change output; released at time 0.
#[derive(Clone, Debug, PartialEq)]
pub struct SetupTx {
    pub index: usize,
    pub input: Ref,
    pub mint: Vec<Holding>,
    /// [token output, change]
    pub outputs: Vec<OutValue>,
}

/// Spends its inputs into one change output at the run wallet, burning every
/// asset they hold.
#[derive(Clone, Debug, PartialEq)]
pub struct CleanupTx {
    pub index: usize,
    pub level: usize,
    /// absolute (setup releases at 0)
    pub time_ms: i64,
    pub inputs: Vec<Ref>,
    pub burn: Vec<Holding>,
}

/// Creates reference-input pool outputs: one input (a source), the pool
/// outputs (`min` lovelace each), then an ADA change output; released at
/// time 0.
#[derive(Clone, Debug, PartialEq)]
pub struct PoolTx {
    pub index: usize,
    pub input: Ref,
    /// a reference script of this many bytes, or a plain output
    pub outputs: Vec<Option<i64>>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Plan {
    /// lovelace of each funding source, by source index
    pub sources: Vec<i64>,
    pub setup: Vec<SetupTx>,
    pub pool: Vec<PoolTx>,
    pub txs: Vec<PlannedTx>,
    pub cleanup: Vec<CleanupTx>,
    pub setup_lead_ms: i64,
    /// policy indices used
    pub policies: Vec<usize>,
    /// `policies` of the config: asset `i` is under [`asset_policy`]
    pub policy_count: usize,
    pub stats: PlanStats,
}

impl Plan {
    /// The last release in the schedule, in ms from its start (setup and pool
    /// transactions release at 0): the end of the workload or of the last
    /// clean-up level, whichever is later.
    pub fn schedule_end_ms(&self) -> i64 {
        let last_tx = self
            .txs
            .iter()
            .map(|t| self.setup_lead_ms + t.time_ms)
            .max()
            .unwrap_or(0);
        let last_cleanup = self.cleanup.iter().map(|c| c.time_ms).max().unwrap_or(0);
        last_tx.max(last_cleanup)
    }
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct PlanStats {
    pub txs: usize,
    pub inputs: usize,
    pub inputs_from_sources: usize,
    pub source_lovelace: i64,
    /// upper bound on the lovelace the funding wallet must offer: the sources,
    /// plus txflow's reserve of one maximum-size fee per funding transaction
    /// (at most 200 sources each), plus 2 tADA for the minimum-ADA change
    /// (txflow specs/data-model.md § Chain context)
    pub funding_required: i64,
    pub depth_median: usize,
    pub depth_max: usize,
    pub leftover: usize,
    pub cleanup_txs: usize,
    pub cleanup_levels: usize,
    /// transactions not padded ([`choose_pad`])
    pub unpadded: usize,
    /// transactions whose metadata exceeded `max_metadata_bytes` (the rest is padding)
    pub metadata_capped: usize,
    pub setup_txs: usize,
    /// rows whose asset entries exceeded `max_entries_per_output` per asset output
    pub entries_clipped: usize,
    /// rows minting more assets than they place (the excess is not minted)
    pub mint_clipped: usize,
    /// transactions with a script run
    pub script_txs: usize,
    /// script runs whose steps (or memory) the burner had to raise above the
    /// row's ([`burner_cost`] otherwise rounds down)
    pub steps_raised: usize,
    pub mem_raised: usize,
    /// script transactions with one input more than their row (the row had one)
    pub fuel_extra_input: usize,
    pub pool_txs: usize,
    pub pool_script_bytes: i64,
    pub pool_datum_outputs: usize,
    /// rows whose reference-script bytes exceeded what the pool scripts can sum to
    pub ref_scripts_clipped: usize,
    /// lovelace txflow funds to the burner script, one fuel output per script
    /// transaction (its minimum ADA plus the execution fee it pays); recovered
    /// only when that transaction runs
    pub fuel_lovelace: i64,
}

fn distinct_policies(n_policies: usize, hs: &[Holding]) -> i64 {
    hs.iter()
        .map(|h| asset_policy(n_policies, h.asset))
        .collect::<BTreeSet<_>>()
        .len() as i64
}

/// Estimate of a transaction's serialized size before padding, as txflow
/// materialises it (one signature, enterprise addresses, metadata and assets
/// as planned).
///
/// Calibrated 2026-11-23 against transactions that txflow `materialise` built
/// unpadded (txflow at 5c0b0c2; design/journal/2026-11.md). ADA-only terms
/// (106 transactions): `227.1 + 36.1 in + 39.0 out + 6.2 validity + 1.011 md +
/// 5.9 [md > 0]`, every residual within 2.6 bytes. Asset terms (3,000
/// transactions, 1,726 with assets): per output 14.2 bytes per entry and 30.6
/// per policy; per mint 16.5 per entry and 42.9 per policy. Coefficients are
/// rounded up; the estimate was at most 5 bytes below the built size.
/// `pad_margin_bytes` keeps padding targets clear of the estimate: txflow
/// rejects a `pad_bytes` that does not exceed the natural size. The
/// inline-datum term is not calibrated (txflow has no datums yet).
///
/// Inputs are counted as built (`n_in`, the burner's fuel included). A script
/// run adds [`script_run_bytes`]; reference inputs add [`REF_INPUT_BYTES`]
/// each plus the field's header. Phase-3 terms calibrated 2026-11-23 against
/// 693 script transactions txflow built unpadded with Musashi's protocol
/// parameters: the estimate was 1 byte below to 121 bytes above the built size
/// (median 10 above).
#[allow(clippy::too_many_arguments)]
pub fn natural_size_estimate(
    n_policies: usize,
    datums: bool,
    md: i64,
    tokens: &[Vec<Holding>],
    mint: &[Holding],
    n_in: i64,
    cost: Option<Cost>,
    n_ref: i64,
    r: &ShapeRow,
) -> i64 {
    let entry = |h: &Holding| 1 + asset_name(h.asset).len() as i64 + cbor_int_bytes(h.qty);
    let asset_bytes = |hs: &Vec<Holding>| {
        if hs.is_empty() {
            0
        } else {
            4 + 31 * distinct_policies(n_policies, hs) + hs.iter().map(entry).sum::<i64>()
        }
    };
    let mint_bytes = if mint.is_empty() {
        0
    } else {
        4 + 43 * distinct_policies(n_policies, mint)
            + mint.iter().map(|h| entry(h) + 2).sum::<i64>()
    };
    230 + 37 * n_in
        + cost.map_or(0, script_run_bytes)
        + if n_ref > 0 {
            3 + REF_INPUT_BYTES * n_ref
        } else {
            0
        }
        + 40 * r.outputs
        + if datums {
            40 * r.outputs_inline_datum
        } else {
            0
        }
        + if md > 0 { md + md / 64 + 8 } else { 0 }
        + 7 * r.has_validity_start
        + tokens.iter().map(asset_bytes).sum::<i64>()
        + mint_bytes
}

/// Bytes a burner run adds besides its fuel input: the collateral input, the
/// redeemer, the burner script in the witness set and the script-data hash.
pub fn script_run_bytes(c: Cost) -> i64 {
    305 + cbor_int_bytes(c.steps) + cbor_int_bytes(c.mem)
}

/// Bytes per reference input.
pub const REF_INPUT_BYTES: i64 = 36;

/// Bytes of a CBOR-encoded integer.
pub fn cbor_int_bytes(x: i64) -> i64 {
    let n = if x < 0 { -x - 1 } else { x };
    match n {
        0..=23 => 1,
        24..=255 => 2,
        256..=65535 => 3,
        65536..=4_294_967_295 => 5,
        _ => 9,
    }
}

/// Fee reserved for a workload transaction: 110% of the linear fee at its size
/// bound (the padding target plus the largest padding overshoot, or the
/// natural-size estimate plus a 64-byte margin). Over-reserving only locks
/// value that clean-up recovers.
pub fn tx_fee_bound(cfg: &PlanConfig, natural: i64, pad: Option<i64>) -> i64 {
    let size = pad.map_or(natural + 64, |p| p + cfg.pad_overshoot_bytes);
    (cfg.min_fee_a * size + cfg.min_fee_b) * 11 / 10
}

/// Padding target for a transaction, or none (D18).
///
/// Sizes are compared without txflow's attribution, so the aim is a built
/// size of mainnet size + attribution. Two choices, whichever lands nearer the
/// mainnet size:
///
/// * no padding: built size minus attribution is the natural size minus the
///   attribution, which is `attribution_aux_only_bytes` when the transaction
///   has no other metadata and `attribution_bytes` otherwise;
/// * padding to `p`, at least the natural size plus `pad_margin_bytes` (txflow
///   rejects a target not above the natural size) and at most `max_tx_size`
///   minus `pad_overshoot_bytes`: built size ≈ `p + pad_overshoot_mean_bytes`,
///   minus `attribution_bytes`.
pub fn choose_pad(cfg: &PlanConfig, md: i64, natural: i64, row: &ShapeRow) -> Option<i64> {
    let goal = row.size_bytes;
    let attr_unpadded = if md > 0 {
        cfg.attribution_bytes
    } else {
        cfg.attribution_aux_only_bytes
    };
    let net_unpadded = natural - attr_unpadded;
    let cap = cfg.max_tx_size - cfg.pad_overshoot_bytes;
    let aim = goal + cfg.attribution_bytes - cfg.pad_overshoot_mean_bytes;
    let p = cap.min(aim.max(natural + cfg.pad_margin_bytes + 1));
    let net_padded = p + cfg.pad_overshoot_mean_bytes - cfg.attribution_bytes;
    if p > cap || (net_padded - goal).abs() >= (net_unpadded - goal).abs() {
        None
    } else {
        Some(p)
    }
}

/// Minimum-ADA bound of an output holding these assets (25% margin over the
/// ledger's formula).
fn min_ada_for(cfg: &PlanConfig, hs: &[Holding]) -> i64 {
    if hs.is_empty() {
        return cfg.min_utxo_upper_bound;
    }
    let bytes = 160 + 70 + 31 * distinct_policies(cfg.policies, hs) + 17 * hs.len() as i64;
    cfg.min_utxo_upper_bound
        .max(bytes * cfg.coins_per_utxo_byte * 5 / 4)
}

/// Whether a row runs scripts and phase 3 is on.
pub fn is_script_row(cfg: &PlanConfig, row: &ShapeRow) -> bool {
    cfg.scripts && (row.exunits_mem > 0 || row.exunits_steps > 0)
}

/// Inputs the plan gives a row: one fewer for a script row, whose burner fuel
/// txflow adds, but at least one (the fuel pays only its own execution fee).
pub fn ordinary_inputs(cfg: &PlanConfig, row: &ShapeRow) -> i64 {
    if is_script_row(cfg, row) {
        (row.inputs - 1).max(1)
    } else {
        row.inputs
    }
}

/// An available output: when it is ready, its depth, and the assets it holds.
#[derive(Clone, Debug)]
struct Avail {
    ready: i64,
    depth: usize,
    r: Ref,
    tokens: Vec<Holding>,
}

/// A workload transaction after allocation.
struct Pre {
    index: usize,
    time: i64,
    row: ShapeRow,
    inputs: Vec<Ref>,
    depth: usize,
    tokens: Vec<Vec<Holding>>,
    mint: Vec<Holding>,
}

impl Pre {
    fn n_outputs(&self) -> usize {
        self.row.outputs as usize
    }
}

/// A setup transaction after allocation: source, minted assets.
struct PreSetup {
    index: usize,
    source: usize,
    mint: Vec<Holding>,
}

#[derive(Default)]
struct AllocState {
    plain: VecDeque<Avail>,
    token: VecDeque<Avail>,
    sources: usize,
    next_asset: usize,
    setup: Vec<PreSetup>,
    pres: Vec<Pre>,
    entries_clipped: usize,
    mint_clipped: usize,
}

/// Holdings with each asset once (quantities summed), in asset order.
fn merge_holdings(hs: impl IntoIterator<Item = Holding>) -> Vec<Holding> {
    let mut m: BTreeMap<usize, i64> = BTreeMap::new();
    for h in hs {
        *m.entry(h.asset).or_default() += h.qty;
    }
    m.into_iter()
        .map(|(asset, qty)| Holding { asset, qty })
        .collect()
}

fn distinct_count(hs: &[Holding]) -> usize {
    hs.iter().map(|h| h.asset).collect::<BTreeSet<_>>().len()
}

/// Spread `e` asset entries over `a` outputs, round-robin over `assets` (which
/// has at most `e` and at least `⌈e/a⌉` members): every asset is placed, no
/// output repeats an asset, and each asset's quantity is split among its
/// placements with the remainder on the last, so the outputs hold exactly what
/// came in.
fn distribute(a: usize, e: usize, assets: &[Holding]) -> Vec<Vec<Holding>> {
    let n = assets.len();
    let mut placements = vec![0i64; n];
    for k in 0..e {
        placements[k % n] += 1;
    }
    let qty_at = |k: usize| {
        let ix = k % n;
        let c = placements[ix];
        let q = assets[ix].qty;
        let base = q.div_euclid(c);
        if k + n >= e {
            q - base * (c - 1)
        } else {
            base
        }
    };
    let mut off = 0;
    (0..a)
        .map(|j| {
            let sz = e / a + usize::from(j < e % a);
            let out = (off..off + sz)
                .map(|k| Holding {
                    asset: assets[k % n].asset,
                    qty: qty_at(k),
                })
                .collect();
            off += sz;
            out
        })
        .collect()
}

/// Allocate inputs and assets for every arrival, creating setup transactions
/// as needed.
fn allocate(cfg: &PlanConfig, lead: i64, arrivals: Vec<(i64, ShapeRow)>) -> AllocState {
    let mut st = AllocState::default();
    for (i, (t, row)) in arrivals.into_iter().enumerate() {
        let now = lead + t;
        let k = ordinary_inputs(cfg, &row) as usize;
        let a = if cfg.assets {
            row.outputs_with_assets as usize
        } else {
            0
        };
        let m = if cfg.assets {
            row.mint_entries as usize
        } else {
            0
        };
        let cap = cfg.max_entries_per_output.max(1);
        let e0 = a.max(row.asset_entries as usize);
        let e = e0.min(a * cap);
        let mint_n = if a > 0 { m.min(e) } else { m };
        // distinct assets wanted from a token input: (lo, hi, placements)
        let want = if a > 0 && mint_n as i64 >= ceil_div(e as i64, a as i64) {
            None
        } else if a > 0 {
            let lo = (ceil_div(e as i64, a as i64) - mint_n as i64).max(1) as usize;
            Some((lo, e - mint_n, e))
        } else if m > 0 {
            Some((m, m, 1)) // burn exactly m assets
        } else {
            None
        };
        let token_in =
            want.map(|(lo, hi, placements)| take_token(cfg, &mut st, now, lo, hi, placements));
        // asset rows fill further input slots with token outputs while the
        // distinct assets stay within budget (mainnet spends asset UTxOs as
        // ordinary inputs; otherwise token outputs pile up)
        let extra_tokens = match (want, &token_in) {
            (Some((_, hi, placements)), Some(first)) if a > 0 => take_extra_tokens(
                cfg,
                &mut st,
                now,
                hi as i64 - distinct_count(&first.tokens) as i64,
                placements,
                k as i64 - 1,
                &first.tokens,
            ),
            _ => vec![],
        };
        let minted: Vec<Holding> = if a > 0 && mint_n > 0 {
            let ids = st.next_asset..st.next_asset + mint_n;
            st.next_asset += mint_n;
            ids.map(|x| Holding {
                asset: x,
                qty: cfg.mint_quantity,
            })
            .collect()
        } else {
            vec![]
        };
        let token_inputs: Vec<Avail> = token_in.into_iter().chain(extra_tokens).collect();
        let held = merge_holdings(token_inputs.iter().flat_map(|x| x.tokens.iter().copied()));
        let n_plain = k.saturating_sub(token_inputs.len());
        let (plain_refs, plain_depth) = take_plain(cfg, &mut st.plain, now, n_plain);
        let n_new = n_plain - plain_refs.len();
        let new_refs: Vec<Ref> = (st.sources..st.sources + n_new).map(Ref::Source).collect();
        let depth = token_inputs
            .iter()
            .map(|x| x.depth + 1)
            .fold(plain_depth, usize::max);
        let n_out = row.outputs as usize;
        let tokens: Vec<Vec<Holding>> = if a > 0 {
            let assets: Vec<Holding> = held.iter().chain(&minted).copied().collect();
            let mut ts = distribute(a, e, &assets);
            ts.resize(n_out, vec![]);
            ts
        } else {
            vec![vec![]; n_out]
        };
        let mint = if a > 0 {
            minted
        } else if m > 0 {
            held.iter()
                .map(|h| Holding {
                    asset: h.asset,
                    qty: -h.qty,
                })
                .collect()
        } else {
            vec![]
        };
        for (j, hs) in tokens.iter().enumerate() {
            let out = Avail {
                ready: now + cfg.lag_ms,
                depth,
                r: Ref::Output(i, j),
                tokens: hs.clone(),
            };
            if hs.is_empty() {
                st.plain.push_back(out);
            } else {
                st.token.push_back(out);
            }
        }
        let inputs = token_inputs
            .iter()
            .map(|x| x.r)
            .chain(plain_refs)
            .chain(new_refs)
            .collect();
        st.sources += n_new;
        st.entries_clipped += usize::from(e < e0);
        st.mint_clipped += usize::from(a > 0 && mint_n < m);
        st.pres.push(Pre {
            index: i,
            time: t,
            row,
            inputs,
            depth,
            tokens,
            mint,
        });
    }
    st
}

/// The oldest ready token output holding `lo..=hi` distinct assets, each with
/// at least `placements` units; otherwise a new setup transaction minting `lo`
/// assets.
fn take_token(
    cfg: &PlanConfig,
    st: &mut AllocState,
    now: i64,
    lo: usize,
    hi: usize,
    placements: usize,
) -> Avail {
    let found = st.token.iter().position(|x| {
        let s = x.tokens.len();
        x.ready <= now
            && x.depth < cfg.max_depth
            && s >= lo
            && s <= hi
            && x.tokens.iter().all(|h| h.qty >= placements as i64)
    });
    if let Some(j) = found {
        return st.token.remove(j).expect("found");
    }
    let si = st.setup.len();
    let hs: Vec<Holding> = (st.next_asset..st.next_asset + lo)
        .map(|x| Holding {
            asset: x,
            qty: cfg.mint_quantity,
        })
        .collect();
    st.setup.push(PreSetup {
        index: si,
        source: st.sources,
        mint: hs.clone(),
    });
    st.sources += 1;
    st.next_asset += lo;
    st.plain.push_back(Avail {
        ready: cfg.lag_ms,
        depth: 0,
        r: Ref::SetupOutput(si, 1),
        tokens: vec![],
    });
    Avail {
        ready: cfg.lag_ms,
        depth: 0,
        r: Ref::SetupOutput(si, 0),
        tokens: hs,
    }
}

/// Further ready token outputs, up to `slots` of them, adding at most `budget`
/// new distinct assets (beyond those already held), each with enough units.
fn take_extra_tokens(
    cfg: &PlanConfig,
    st: &mut AllocState,
    now: i64,
    budget: i64,
    placements: usize,
    slots: i64,
    held: &[Holding],
) -> Vec<Avail> {
    let mut seen: BTreeSet<usize> = held.iter().map(|h| h.asset).collect();
    let mut out = vec![];
    let (mut n, mut b) = (slots, budget);
    while n > 0 && b > 0 {
        let found = st.token.iter().position(|x| {
            x.ready <= now
                && x.depth < cfg.max_depth
                && x.tokens.iter().filter(|h| !seen.contains(&h.asset)).count() as i64 <= b
                && x.tokens.iter().all(|h| h.qty >= placements as i64)
        });
        let Some(j) = found else { break };
        let x = st.token.remove(j).expect("found");
        let new: Vec<usize> = x
            .tokens
            .iter()
            .map(|h| h.asset)
            .filter(|a| !seen.contains(a))
            .collect();
        b -= new.len() as i64;
        seen.extend(new);
        n -= 1;
        out.push(x);
    }
    out
}

/// Up to `n` ready plain outputs from the front of the queue (the oldest);
/// outputs at the maximum depth are dropped from the queue, left for
/// clean-up. Returns the outputs and the depth a spender of them has.
fn take_plain(cfg: &PlanConfig, q: &mut VecDeque<Avail>, now: i64, n: usize) -> (Vec<Ref>, usize) {
    let mut refs = vec![];
    let mut depth = 0;
    while refs.len() < n {
        match q.front() {
            Some(x) if x.ready <= now => {
                let x = q.pop_front().expect("front");
                if x.depth < cfg.max_depth {
                    depth = depth.max(x.depth + 1);
                    refs.push(x.r);
                }
            }
            _ => break,
        }
    }
    (refs, depth)
}

/// A workload transaction's phase-3 parts: its script run, its
/// reference-script sizes (and whether they were clipped), and its datum-only
/// reference inputs.
struct Scripts {
    cost: Option<Cost>,
    ref_sizes: Vec<i64>,
    clipped: bool,
    datums: usize,
}

/// The assets an output holds (none if it is not in `holdings`).
fn tokens_in<'a>(holdings: &'a HashMap<Ref, Vec<Holding>>, r: &Ref) -> &'a [Holding] {
    holdings.get(r).map_or(&[], |v| &v[..])
}

/// Each size with its occurrence within the list: (size, copy).
fn with_copies(sizes: &[i64]) -> Vec<(i64, usize)> {
    let mut seen: BTreeMap<i64, usize> = BTreeMap::new();
    sizes
        .iter()
        .map(|&b| {
            let c = seen.entry(b).or_default();
            let key = (b, *c);
            *c += 1;
            key
        })
        .collect()
}

/// Plan the workload. Arrival times are relative to the workload's start and
/// sorted.
pub fn plan_workload(cfg: &PlanConfig, dur_ms: i64, arrivals: Vec<(i64, ShapeRow)>) -> Plan {
    let lead = cfg.lag_ms.max(cfg.setup_lead_ms);
    let alloc = allocate(cfg, lead, arrivals);
    let pres = &alloc.pres;
    let pre_setups = &alloc.setup;
    let n_alloc_sources = alloc.sources;

    // phase 3: each transaction's script run, reference-script sizes and datum-only reads
    let scripts: Vec<Scripts> = pres
        .iter()
        .map(|p| {
            if !cfg.scripts {
                return Scripts {
                    cost: None,
                    ref_sizes: vec![],
                    clipped: false,
                    datums: 0,
                };
            }
            let row = &p.row;
            let (ref_sizes, clipped) = ref_script_sizes(cfg, row.ref_scripts, row.ref_script_bytes);
            Scripts {
                cost: is_script_row(cfg, row)
                    .then(|| burner_cost(cfg, row.exunits_steps, row.exunits_mem)),
                ref_sizes,
                clipped,
                datums: row.ref_inputs_datum_only as usize,
            }
        })
        .collect();

    // the pool: one output per (script size, copy) any transaction reads, the
    // copy being the size's occurrence within that transaction
    let pool_keys: BTreeSet<(i64, usize)> = scripts
        .iter()
        .flat_map(|s| with_copies(&s.ref_sizes))
        .collect();
    let mut pool_keys: Vec<(i64, usize)> = pool_keys.into_iter().collect();
    pool_keys.sort_by_key(|&(b, _)| std::cmp::Reverse(b)); // stable: copies stay ascending
    let n_datum_pool = scripts.iter().map(|s| s.datums).max().unwrap_or(0);
    let pool_key_groups = pack_scripts(cfg, &pool_keys);
    let mut pool_groups: Vec<Vec<Option<i64>>> = pool_key_groups
        .iter()
        .map(|g| g.iter().map(|&(b, _)| Some(b)).collect())
        .collect();
    if n_datum_pool > 0 {
        pool_groups.push(vec![None; n_datum_pool]);
    }
    let pool_ref: HashMap<(i64, usize), Ref> = pool_key_groups
        .iter()
        .enumerate()
        .flat_map(|(gi, g)| {
            g.iter()
                .enumerate()
                .map(move |(j, &key)| (key, Ref::PoolOutput(gi, j)))
        })
        .collect();
    let datum_pool_ix = pool_key_groups.len();
    let pool_out_bytes: HashMap<Ref, i64> = pool_groups
        .iter()
        .enumerate()
        .flat_map(|(gi, g)| {
            g.iter()
                .enumerate()
                .filter_map(move |(j, b)| b.map(|b| (Ref::PoolOutput(gi, j), b)))
        })
        .collect();
    let pool_min = |o: &Option<i64>| match o {
        None => cfg.min_utxo_upper_bound,
        Some(b) => cfg
            .min_utxo_upper_bound
            .max((b + 300) * cfg.coins_per_utxo_byte),
    };
    let pools: Vec<PoolTx> = pool_groups
        .iter()
        .enumerate()
        .map(|(gi, g)| PoolTx {
            index: gi,
            input: Ref::Source(n_alloc_sources + gi),
            outputs: g.clone(),
        })
        .collect();
    let pool_source_values: Vec<i64> = pool_groups
        .iter()
        .map(|g| {
            cfg.fee_upper_bound + g.iter().map(pool_min).sum::<i64>() + cfg.min_utxo_upper_bound
        })
        .collect();
    let n_sources = n_alloc_sources + pool_groups.len();

    let consumer: HashMap<Ref, usize> = pres
        .iter()
        .flat_map(|p| p.inputs.iter().map(move |&r| (r, p.index)))
        .collect();
    let source_user: HashMap<usize, usize> =
        pre_setups.iter().map(|s| (s.source, s.index)).collect();
    // assets each output holds (workload and setup), for minimum ADA and clean-up
    let mut holdings: HashMap<Ref, Vec<Holding>> = HashMap::new();
    for p in pres {
        for (j, hs) in p.tokens.iter().enumerate() {
            if !hs.is_empty() {
                holdings.insert(Ref::Output(p.index, j), hs.clone());
            }
        }
    }
    for s in pre_setups {
        holdings.insert(Ref::SetupOutput(s.index, 0), s.mint.clone());
    }
    let tokens_of = |r: &Ref| tokens_in(&holdings, r);

    // metadata, natural size, padding and fee bound of each workload transaction
    let sized: Vec<(i64, i64, Option<i64>, i64)> = pres
        .iter()
        .zip(&scripts)
        .map(|(p, s)| {
            let row = &p.row;
            let md = cfg.max_metadata_bytes.min(row.metadata_bytes);
            let n_in = p.inputs.len() as i64 + i64::from(s.cost.is_some());
            let n_ref = (s.ref_sizes.len() + s.datums) as i64;
            let natural = natural_size_estimate(
                cfg.policies,
                cfg.inline_datums,
                md,
                &p.tokens,
                &p.mint,
                n_in,
                s.cost,
                n_ref,
                row,
            );
            let pad = if cfg.padding {
                choose_pad(cfg, md, natural, row)
            } else {
                None
            };
            let ref_fee = if s.ref_sizes.is_empty() {
                0
            } else {
                ref_script_fee(cfg, s.ref_sizes.iter().sum()) * 11 / 10
            };
            (md, natural, pad, tx_fee_bound(cfg, natural, pad) + ref_fee)
        })
        .collect();

    // lovelace each workload transaction asks of each of its inputs, filled in
    // reverse order (a consumer always comes after its producer)
    let mut shares = vec![0i64; pres.len()];
    let out_need = |shares: &[i64], r: &Ref| {
        let base = min_ada_for(cfg, tokens_of(r));
        consumer.get(r).map_or(base, |&c| base.max(shares[c]))
    };
    for p in pres.iter().rev() {
        let need = sized[p.index].3
            + (0..p.n_outputs())
                .map(|j| out_need(&shares, &Ref::Output(p.index, j)))
                .sum::<i64>();
        let k = p.inputs.len() as i64;
        shares[p.index] = (need + k - 1).div_euclid(k);
    }
    let setup_need = |s: &PreSetup| {
        cfg.fee_upper_bound
            + out_need(&shares, &Ref::SetupOutput(s.index, 0))
            + out_need(&shares, &Ref::SetupOutput(s.index, 1))
    };
    let mut source_values: Vec<i64> = (0..n_alloc_sources)
        .map(|i| match source_user.get(&i) {
            Some(&si) => setup_need(&pre_setups[si]),
            None => out_need(&shares, &Ref::Source(i)),
        })
        .collect();
    source_values.extend(&pool_source_values);

    let setups: Vec<SetupTx> = pre_setups
        .iter()
        .map(|s| {
            let token_out = Ref::SetupOutput(s.index, 0);
            SetupTx {
                index: s.index,
                input: Ref::Source(s.source),
                mint: s.mint.clone(),
                outputs: vec![
                    if consumer.contains_key(&token_out) {
                        OutValue::Explicit(out_need(&shares, &token_out))
                    } else {
                        OutValue::Min
                    },
                    OutValue::Change,
                ],
            }
        })
        .collect();

    let txs: Vec<PlannedTx> = pres
        .iter()
        .zip(&scripts)
        .map(|(p, s)| {
            let i = p.index;
            let consumed: Vec<bool> = (0..p.n_outputs())
                .map(|j| consumer.contains_key(&Ref::Output(i, j)))
                .collect();
            let change = consumed.iter().rposition(|c| !c).unwrap_or(0);
            let outputs = consumed
                .iter()
                .enumerate()
                .map(|(j, &c)| {
                    if j == change {
                        OutValue::Change
                    } else if c {
                        OutValue::Explicit(out_need(&shares, &Ref::Output(i, j)))
                    } else {
                        OutValue::Min
                    }
                })
                .collect();
            let (md, natural, pad, fee) = sized[i];
            PlannedTx {
                index: i,
                time_ms: p.time,
                row: p.row.clone(),
                inputs: p.inputs.clone(),
                depth: p.depth,
                outputs,
                tokens: p.tokens.clone(),
                mint: p.mint.clone(),
                pad_bytes: pad,
                fee_bound: fee,
                inline_datums: if cfg.inline_datums {
                    p.row.outputs_inline_datum as usize
                } else {
                    0
                },
                metadata_bytes: md,
                cost: s.cost,
                ref_scripts: with_copies(&s.ref_sizes)
                    .into_iter()
                    .map(|key| (pool_ref[&key], key.0))
                    .collect(),
                datum_refs: (0..s.datums)
                    .map(|j| Ref::PoolOutput(datum_pool_ix, j))
                    .collect(),
                natural_size: natural,
            }
        })
        .collect();

    let mut leftovers: Vec<Ref> = vec![];
    for p in pres {
        for j in 0..p.n_outputs() {
            let r = Ref::Output(p.index, j);
            if !consumer.contains_key(&r) {
                leftovers.push(r);
            }
        }
    }
    for s in pre_setups {
        for j in [0, 1] {
            let r = Ref::SetupOutput(s.index, j);
            if !consumer.contains_key(&r) {
                leftovers.push(r);
            }
        }
    }
    for po in &pools {
        // the pool outputs and the pool transaction's change
        leftovers.extend((0..=po.outputs.len()).map(|j| Ref::PoolOutput(po.index, j)));
    }
    let last_time = pres.last().map_or(0, |p| p.time);
    let step = cfg.lag_ms.max(cfg.cleanup_delay_ms);
    let cleanups = if cfg.cleanup {
        cleanup_levels(
            cfg,
            &holdings,
            &pool_out_bytes,
            step,
            lead + dur_ms.max(last_time) + step,
            leftovers.clone(),
        )
    } else {
        vec![]
    };
    let policies_used: Vec<usize> = pres
        .iter()
        .flat_map(|p| p.tokens.iter().flatten().chain(&p.mint))
        .chain(pre_setups.iter().flat_map(|s| &s.mint))
        .map(|h| asset_policy(cfg.policies, h.asset))
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();

    let mut depths: Vec<usize> = pres.iter().map(|p| p.depth).collect();
    depths.sort_unstable();
    let costs: Vec<Cost> = scripts.iter().filter_map(|s| s.cost).collect();
    // txflow's shared collateral: the collateral percentage of the fee of a
    // maximum-size transaction using the whole execution limit and reading the
    // most reference-script bytes any transaction reads
    let collateral = if costs.is_empty() {
        0
    } else {
        let max_ref = scripts
            .iter()
            .map(|s| s.ref_sizes.iter().sum::<i64>())
            .max()
            .unwrap_or(0);
        cfg.min_utxo_upper_bound
            + cfg.collateral_percentage
                * (cfg.fee_upper_bound
                    + execution_fee(
                        cfg,
                        Cost {
                            steps: cfg.max_tx_steps,
                            mem: cfg.max_tx_mem,
                        },
                    )
                    + ref_script_fee(cfg, max_ref))
                / 100
    };
    // a fuel output: the burner's enterprise address and ADA only, 43 bytes
    // serialized (874,930 lovelace on Musashi, as txflow funded it)
    let fuel_min = (160 + 43) * cfg.coins_per_utxo_byte;
    let funding_outputs = n_sources + costs.len() + usize::from(!costs.is_empty());
    let source_lovelace: i64 = source_values.iter().sum();
    let stats = PlanStats {
        txs: pres.len(),
        inputs: pres.iter().map(|p| p.inputs.len()).sum(),
        inputs_from_sources: n_sources,
        source_lovelace,
        funding_required: source_lovelace
            + costs
                .iter()
                .map(|&c| fuel_min + execution_fee(cfg, c))
                .sum::<i64>()
            + collateral
            + funding_outputs.div_ceil(200) as i64 * cfg.fee_upper_bound
            + 2_000_000,
        depth_median: depths.get(depths.len() / 2).copied().unwrap_or(0),
        depth_max: depths.last().copied().unwrap_or(0),
        leftover: leftovers.len(),
        cleanup_txs: cleanups.len(),
        cleanup_levels: cleanups.iter().map(|c| c.level + 1).max().unwrap_or(0),
        unpadded: txs.iter().filter(|t| t.pad_bytes.is_none()).count(),
        metadata_capped: txs
            .iter()
            .filter(|t| t.metadata_bytes < t.row.metadata_bytes)
            .count(),
        setup_txs: pre_setups.len(),
        entries_clipped: alloc.entries_clipped,
        mint_clipped: alloc.mint_clipped,
        script_txs: costs.len(),
        steps_raised: pres
            .iter()
            .zip(&scripts)
            .filter(|(p, s)| s.cost.is_some_and(|c| c.steps > p.row.exunits_steps))
            .count(),
        mem_raised: pres
            .iter()
            .zip(&scripts)
            .filter(|(p, s)| s.cost.is_some_and(|c| c.mem > p.row.exunits_mem))
            .count(),
        fuel_extra_input: pres
            .iter()
            .zip(&scripts)
            .filter(|(p, s)| p.row.inputs <= 1 && s.cost.is_some())
            .count(),
        pool_txs: pool_groups.len(),
        pool_script_bytes: pool_out_bytes.values().sum(),
        pool_datum_outputs: n_datum_pool,
        ref_scripts_clipped: scripts.iter().filter(|s| s.clipped).count(),
        fuel_lovelace: costs
            .iter()
            .map(|&c| fuel_min + execution_fee(cfg, c))
            .sum(),
    };
    Plan {
        sources: source_values,
        setup: setups,
        pool: pools,
        txs,
        cleanup: cleanups,
        setup_lead_ms: lead,
        policies: policies_used,
        policy_count: cfg.policies,
        stats,
    }
}

/// Consolidate leftovers, level after level, until one output remains. A
/// clean-up transaction takes at most `cleanup_batch` inputs, burns at most
/// `cleanup_max_burn` asset entries (it burns them entirely) and spends at
/// most `cleanup_max_ref_bytes` of reference scripts.
fn cleanup_levels(
    cfg: &PlanConfig,
    holdings: &HashMap<Ref, Vec<Holding>>,
    pool_out_bytes: &HashMap<Ref, i64>,
    step: i64,
    start: i64,
    leftovers: Vec<Ref>,
) -> Vec<CleanupTx> {
    let batch = cfg.cleanup_batch.max(2);
    let tokens_of = |r: &Ref| tokens_in(holdings, r);
    let ref_bytes_of = |r: &Ref| pool_out_bytes.get(r).copied().unwrap_or(0);
    let mut out: Vec<CleanupTx> = vec![];
    let mut refs = leftovers;
    let (mut level, mut t) = (0, start);
    while !(refs.len() <= 1 && refs.iter().all(|r| tokens_of(r).is_empty())) {
        let mut next = vec![];
        let mut rest = &refs[..];
        while !rest.is_empty() {
            let (mut n, mut entries, mut bytes) = (0, 0, 0);
            for r in rest {
                let e = tokens_of(r).len();
                let b = ref_bytes_of(r);
                if n >= batch
                    || (n > 0 && entries + e > cfg.cleanup_max_burn)
                    || (n > 0 && bytes + b > cfg.cleanup_max_ref_bytes)
                {
                    break;
                }
                n += 1;
                entries += e;
                bytes += b;
            }
            let (chunk, after) = rest.split_at(n);
            let burn = merge_holdings(chunk.iter().flat_map(|r| tokens_of(r).iter().copied()))
                .into_iter()
                .map(|h| Holding {
                    asset: h.asset,
                    qty: -h.qty,
                })
                .collect();
            let index = out.len();
            out.push(CleanupTx {
                index,
                level,
                time_ms: t,
                inputs: chunk.to_vec(),
                burn,
            });
            next.push(Ref::CleanupOutput(index));
            rest = after;
        }
        refs = next;
        level += 1;
        t += step;
    }
    out
}

/// Pack (size, copy) reference scripts into pool transactions, largest first,
/// each into the first transaction with room: at most `pool_tx_script_bytes`
/// per transaction, counting 64 bytes per output besides its script.
fn pack_scripts(cfg: &PlanConfig, keys: &[(i64, usize)]) -> Vec<Vec<(i64, usize)>> {
    let cap = cfg.pool_tx_script_bytes;
    let mut bins: Vec<(i64, Vec<(i64, usize)>)> = vec![];
    for &key in keys {
        let b = key.0;
        match bins.iter_mut().find(|(used, _)| used + b + 64 <= cap) {
            Some((used, ks)) => {
                *used += b + 64;
                ks.push(key);
            }
            None => bins.push((b + 64, vec![key])),
        }
    }
    bins.into_iter().map(|(_, ks)| ks).collect()
}

#[cfg(test)]
mod tests;
