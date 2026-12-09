//! Fidelity check (AGENTS.md § Statistical ground rules; design/design-history.md
//! D18): how faithfully a plan reproduces its shape table and its timing spec.
//!
//! * **Columns.** For each shape column, the two-sample Kolmogorov–Smirnov
//!   (KS) statistic — the largest gap between cumulative distributions —
//!   between the weighted table and (a) the *sampled* rows (what the planner
//!   intended) and (b) the *realized* values (what the plan emits, or what
//!   txflow built when a manifest is given). A realized column is graded
//!   `exact` when its KS is within the sampling-noise bound
//!   `c(α) √((n + m) / (n m))` (α = 0.01 → c = 1.628; n planned
//!   transactions, m table rows), `approximate` when within `approx_ks`, and
//!   `off` otherwise. Columns the current phase does not generate are
//!   `not_realized`; their gap (KS as if realized as 0) is still reported.
//!   `size_bytes` is compared in 64-byte bins, txflow's padding granularity
//!   (Brian, 2026-11-23).
//! * **Joint structure.** Pearson correlations of `log(1 + x)` between pairs
//!   of realized columns, weighted table vs realized; graded by absolute
//!   difference.
//! * **Timing.** Haar wavelet variance of arrival counts at dyadic time
//!   scales (the Abry–Veitch logscale diagram), for the planned arrivals and
//!   for `timing_paths` independent simulations of the same timing spec with
//!   the same count and duration. The plan passes when at most
//!   `timing_max_outside` of the scales fall outside the simulations' range.
//!   A Poisson reference (variance = expected count per bin) is shown for
//!   contrast.
//! * **Built sizes** (with a txflow manifest): padded transactions reaching
//!   their target, overshoot, and excess of unpadded transactions over their
//!   mainnet size.
//!
//! The check passes when no realized column or correlation is `off` and
//! (with a manifest) every padded transaction reaches its target. The timing
//! result is reported but does not decide the verdict (design/design-history.md
//! D30): the planned arrivals and the reference band are draws from the same
//! spec, so the comparison can only fail by chance (about 6% of plans).

use std::collections::{BTreeMap, HashMap};
use std::fmt::Write;

use crate::manifest::BuiltTx;
use crate::plan::{Plan, PlanConfig, PlannedTx};
use crate::random::Gen;
use crate::shape::{ShapeRow, ShapeTable};
use crate::timing::{arrival_times, Timing};

#[derive(Clone, Debug, PartialEq)]
pub struct FidelityConfig {
    /// c(α) of the two-sample KS bound; 1.628 for α = 0.01
    pub ks_coefficient: f64,
    /// largest KS still graded approximate
    pub approx_ks: f64,
    /// largest correlation difference graded exact
    pub exact_corr: f64,
    /// largest correlation difference graded approximate
    pub approx_corr: f64,
    /// simulated timing paths forming the reference band
    pub timing_paths: usize,
    /// finest bin width for the wavelet variance
    pub timing_base_ms: i64,
    /// fraction of scales allowed outside the band (at least one)
    pub timing_max_outside: f64,
}

impl Default for FidelityConfig {
    fn default() -> Self {
        FidelityConfig {
            ks_coefficient: 1.628,
            approx_ks: 0.10,
            exact_corr: 0.05,
            approx_corr: 0.10,
            timing_paths: 39,
            timing_base_ms: 1000,
            timing_max_outside: 0.10,
        }
    }
}

/// `Limited`: a column realized only as far as txflow allows (one burner run
/// per transaction, so `n_script_inputs` is 0 or 1), whose KS would be `Off`.
/// It is reported but does not fail the check, and it is left out of the
/// correlations.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Grade {
    Exact,
    Approximate,
    Off,
    Limited,
    NotRealized,
}

impl Grade {
    fn as_str(self) -> &'static str {
        match self {
            Grade::Exact => "exact",
            Grade::Approximate => "approximate",
            Grade::Off => "off",
            Grade::Limited => "limited",
            Grade::NotRealized => "not_realized",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct ColumnResult {
    pub name: String,
    pub grade: Grade,
    pub ks_sampled: f64,
    pub ks_realized: f64,
    pub bound: f64,
    pub resolution: i64,
    pub table_mean: f64,
    pub realized_mean: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CorrelationResult {
    pub pair: String,
    pub table: f64,
    pub realized: f64,
    pub grade: Grade,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TimingScale {
    pub width_ms: i64,
    pub planned: f64,
    pub low: f64,
    pub high: f64,
    pub poisson: f64,
}

impl TimingScale {
    fn outside(&self) -> bool {
        self.planned < self.low || self.planned > self.high
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct TimingResult {
    pub scales: Vec<TimingScale>,
    pub outside: usize,
    pub allowed: usize,
    pub pass: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct BuiltResult {
    pub matched: usize,
    pub padded: usize,
    pub padded_reached: usize,
    pub max_overshoot: i64,
    /// mean bytes of txflow's attribution per transaction (excluded from sizes)
    pub mean_attribution: f64,
    /// padded transactions: built size without attribution minus the row's
    /// mainnet size, at percentiles 0, 5, 25, 50, 75, 95, 100
    pub padded_excess: Vec<i64>,
    pub unpadded: usize,
    /// the same for unpadded transactions
    pub unpadded_excess: Vec<i64>,
    /// unpadded transactions more than 16 bytes above their mainnet size
    pub unpadded_over: usize,
    /// unpadded transactions more than 16 bytes below their mainnet size
    pub unpadded_under: usize,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Fidelity {
    pub columns: Vec<ColumnResult>,
    pub correlations: Vec<CorrelationResult>,
    pub timing: TimingResult,
    pub built: Option<BuiltResult>,
}

impl Fidelity {
    pub fn passes(&self) -> bool {
        self.columns.iter().all(|c| c.grade != Grade::Off)
            && self.correlations.iter().all(|c| c.grade != Grade::Off)
            && self
                .built
                .as_ref()
                .is_none_or(|b| b.padded_reached == b.padded)
    }
}

/// Two-sample KS statistic between an unweighted sample and a weighted
/// reference distribution.
pub fn ks_statistic(xs: &[f64], reference: &[(f64, f64)]) -> f64 {
    let n = xs.len() as f64;
    let w: f64 = reference.iter().map(|r| r.1).sum();
    if n <= 0.0 || w <= 0.0 {
        return 0.0;
    }
    // (sample count, reference weight) at each distinct value, in value order
    let mut merged: Vec<(f64, f64, f64)> = xs
        .iter()
        .map(|&x| (x, 1.0, 0.0))
        .chain(reference.iter().map(|&(v, wt)| (v, 0.0, wt)))
        .collect();
    merged.sort_by(|a, b| a.0.total_cmp(&b.0));
    let (mut ca, mut cb, mut d) = (0.0, 0.0, 0.0f64);
    let mut i = 0;
    while i < merged.len() {
        let v = merged[i].0;
        while i < merged.len() && merged[i].0 == v {
            ca += merged[i].1;
            cb += merged[i].2;
            i += 1;
        }
        d = d.max((ca / n - cb / w).abs());
    }
    d
}

/// Haar wavelet variance of event counts: bins of `base_ms`, then doubling,
/// while at least 8 coefficients remain. Returns (bin width, variance); for a
/// Poisson process the variance equals the expected count per bin.
pub fn haar_wavelet_variance(dur_ms: i64, base_ms: i64, times: &[i64]) -> Vec<(i64, f64)> {
    let nb = (dur_ms / base_ms).max(0) as usize;
    let mut counts = vec![0.0; nb.max(1)];
    for &t in times {
        if t >= 0 && t < nb as i64 * base_ms {
            counts[(t / base_ms) as usize] += 1.0;
        }
    }
    let mut out = vec![];
    let mut w = base_ms;
    while counts.len() >= 16 {
        let pairs: Vec<(f64, f64)> = counts.chunks_exact(2).map(|p| (p[0], p[1])).collect();
        let v =
            pairs.iter().map(|(a, b)| (a - b) * (a - b)).sum::<f64>() / (2.0 * pairs.len() as f64);
        out.push((w, v));
        counts = pairs.iter().map(|(a, b)| a + b).collect();
        w *= 2;
    }
    out
}

/// Weighted Pearson correlation of (x, y, weight) triples.
fn weighted_correlation(xs: &[(f64, f64, f64)]) -> f64 {
    let sw: f64 = xs.iter().map(|t| t.2).sum();
    if sw <= 0.0 {
        return 0.0;
    }
    let mx = xs.iter().map(|&(x, _, w)| w * x).sum::<f64>() / sw;
    let my = xs.iter().map(|&(_, y, w)| w * y).sum::<f64>() / sw;
    let cxy = xs
        .iter()
        .map(|&(x, y, w)| w * (x - mx) * (y - my))
        .sum::<f64>()
        / sw;
    let vx = xs
        .iter()
        .map(|&(x, _, w)| w * (x - mx) * (x - mx))
        .sum::<f64>()
        / sw;
    let vy = xs
        .iter()
        .map(|&(_, y, w)| w * (y - my) * (y - my))
        .sum::<f64>()
        / sw;
    if vx <= 0.0 || vy <= 0.0 {
        0.0
    } else {
        cxy / (vx * vy).sqrt()
    }
}

type Realize<'a> = Box<dyn Fn(&PlannedTx) -> i64 + 'a>;

/// A shape column: its value in a table row and, when the current phase
/// generates it, its realized value in a planned transaction.
struct Column<'a> {
    name: &'static str,
    /// values are compared in bins of this width (1 = exact values)
    resolution: i64,
    table: fn(&ShapeRow) -> i64,
    realized: Option<Realize<'a>>,
    /// txflow cannot realize it fully (`Limited`)
    limited: bool,
}

/// Assess a plan. `built` maps workload transaction indices to what txflow
/// built (from a manifest), if available. Built sizes are compared without
/// txflow's attribution (accepted overhead): the planner pads to mainnet size
/// plus the attribution, so built size minus attribution is what should match
/// the table.
#[allow(clippy::too_many_arguments)]
pub fn assess(
    cfg: &FidelityConfig,
    table: &ShapeTable,
    timing: &Timing,
    start_hour: f64,
    dur_ms: i64,
    gen: Gen,
    built: Option<&HashMap<usize, BuiltTx>>,
    plan: &Plan,
) -> Fidelity {
    let txs = &plan.txs;
    let rows = table.rows();
    let (n, m) = (txs.len(), rows.len());
    let bound = cfg.ks_coefficient * (((n + m) as f64) / ((n * m).max(1) as f64)).sqrt();
    let datums_realized = txs.iter().any(|t| t.inline_datums > 0);
    // phase 3: realized when the plan carries any script run or reference input
    let scripts_realized = txs
        .iter()
        .any(|t| t.cost.is_some() || !t.ref_scripts.is_empty() || !t.datum_refs.is_empty());
    // phase 2: realized when the plan carries any asset
    let assets_realized = txs
        .iter()
        .any(|t| t.tokens.iter().any(|hs| !hs.is_empty()) || !t.mint.is_empty());
    let pc = PlanConfig::default();
    let realized_size = move |t: &PlannedTx| match built.and_then(|b| b.get(&t.index)) {
        Some(b) => b.size - b.attribution,
        // the planner's own expectation (plan::choose_pad)
        None => match t.pad_bytes {
            Some(p) => p + pc.pad_overshoot_mean_bytes - pc.attribution_bytes,
            None => {
                t.natural_size
                    - if t.metadata_bytes > 0 {
                        pc.attribution_bytes
                    } else {
                        pc.attribution_aux_only_bytes
                    }
            }
        },
    };
    fn when<'a>(on: bool, f: impl Fn(&PlannedTx) -> i64 + 'a) -> Option<Realize<'a>> {
        on.then(|| Box::new(f) as Realize<'a>)
    }
    let col = |name, resolution, table, realized| Column {
        name,
        resolution,
        table,
        realized,
        limited: false,
    };
    let columns: Vec<Column> = vec![
        // graded at txflow's padding granularity: it pads in 64-byte metadata chunks (D18)
        col(
            "size_bytes",
            64,
            |r| r.size_bytes,
            when(true, realized_size),
        ),
        // txflow's burner fuel is an input too
        col(
            "n_inputs",
            1,
            |r| r.inputs,
            when(true, |t| {
                t.inputs.len() as i64 + i64::from(t.cost.is_some())
            }),
        ),
        col(
            "n_outputs",
            1,
            |r| r.outputs,
            when(true, |t| t.outputs.len() as i64),
        ),
        col(
            "metadata_bytes",
            1,
            |r| r.metadata_bytes,
            when(true, |t| t.metadata_bytes),
        ),
        col(
            "has_validity_start",
            1,
            |r| r.has_validity_start,
            when(true, |t| t.row.has_validity_start),
        ),
        col(
            "n_outputs_inline_datum",
            1,
            |r| r.outputs_inline_datum,
            when(datums_realized, |t| t.inline_datums as i64),
        ),
        col(
            "n_outputs_with_assets",
            1,
            |r| r.outputs_with_assets,
            when(assets_realized, |t| {
                t.tokens.iter().filter(|h| !h.is_empty()).count() as i64
            }),
        ),
        col(
            "n_asset_entries",
            1,
            |r| r.asset_entries,
            when(assets_realized, |t| {
                t.tokens.iter().map(Vec::len).sum::<usize>() as i64
            }),
        ),
        col(
            "n_mint_entries",
            1,
            |r| r.mint_entries,
            when(assets_realized, |t| t.mint.len() as i64),
        ),
        col(
            "n_outputs_script_address",
            1,
            |r| r.outputs_script_address,
            None,
        ),
        Column {
            limited: true,
            ..col(
                "n_script_inputs",
                1,
                |r| r.script_inputs,
                when(scripts_realized, |t| i64::from(t.cost.is_some())),
            )
        },
        col(
            "exunits_mem",
            1,
            |r| r.exunits_mem,
            when(scripts_realized, |t| t.cost.map_or(0, |c| c.mem)),
        ),
        col(
            "exunits_steps",
            1,
            |r| r.exunits_steps,
            when(scripts_realized, |t| t.cost.map_or(0, |c| c.steps)),
        ),
        col(
            "n_ref_scripts",
            1,
            |r| r.ref_scripts,
            when(scripts_realized, |t| t.ref_scripts.len() as i64),
        ),
        // the planner hits the middle of each grid-wide bin (plan::ref_script_sizes)
        col(
            "ref_script_bytes",
            pc.ref_script_grid,
            |r| r.ref_script_bytes,
            when(scripts_realized, |t| {
                t.ref_scripts.iter().map(|r| r.1).sum()
            }),
        ),
        col(
            "n_reference_inputs_datum_only",
            1,
            |r| r.ref_inputs_datum_only,
            when(scripts_realized, |t| t.datum_refs.len() as i64),
        ),
        col("witness_script_bytes", 1, |r| r.witness_script_bytes, None),
    ];

    let column_results = columns
        .iter()
        .map(|c| {
            let binned = |x: i64| x.div_euclid(c.resolution) as f64;
            let sampled: Vec<f64> = txs.iter().map(|t| binned((c.table)(&t.row))).collect();
            let realized_raw: Vec<i64> = txs
                .iter()
                .map(|t| c.realized.as_ref().map_or(0, |f| f(t)))
                .collect();
            let realized: Vec<f64> = realized_raw.iter().map(|&x| binned(x)).collect();
            let reference: Vec<(f64, f64)> = rows
                .iter()
                .map(|r| (binned((c.table)(r)), r.weight as f64))
                .collect();
            let ks_r = ks_statistic(&realized, &reference);
            let grade = if c.realized.is_none() {
                Grade::NotRealized
            } else if ks_r <= bound {
                Grade::Exact
            } else if ks_r <= cfg.approx_ks {
                Grade::Approximate
            } else if c.limited {
                Grade::Limited
            } else {
                Grade::Off
            };
            ColumnResult {
                name: c.name.to_string(),
                grade,
                ks_sampled: ks_statistic(&sampled, &reference),
                ks_realized: ks_r,
                bound,
                resolution: c.resolution,
                table_mean: table.weighted_mean(c.table),
                realized_mean: if n == 0 {
                    0.0
                } else {
                    realized_raw.iter().sum::<i64>() as f64 / n as f64
                },
            }
        })
        .collect();

    let realized_cols: Vec<&Column> = columns
        .iter()
        .filter(|c| c.name != "has_validity_start" && !c.limited && c.realized.is_some())
        .collect();
    let lg = |x: i64| (1.0 + x as f64).ln();
    let grade_corr = |d: f64| {
        if d <= cfg.exact_corr {
            Grade::Exact
        } else if d <= cfg.approx_corr {
            Grade::Approximate
        } else {
            Grade::Off
        }
    };
    let mut correlations = vec![];
    for (i, a) in realized_cols.iter().enumerate() {
        for b in &realized_cols[i + 1..] {
            let rt = weighted_correlation(
                &rows
                    .iter()
                    .map(|r| (lg((a.table)(r)), lg((b.table)(r)), r.weight as f64))
                    .collect::<Vec<_>>(),
            );
            let (fa, fb) = (a.realized.as_ref().unwrap(), b.realized.as_ref().unwrap());
            let rr = weighted_correlation(
                &txs.iter()
                    .map(|t| (lg(fa(t)), lg(fb(t)), 1.0))
                    .collect::<Vec<_>>(),
            );
            correlations.push(CorrelationResult {
                pair: format!("{}~{}", a.name, b.name),
                table: rt,
                realized: rr,
                grade: grade_corr((rt - rr).abs()),
            });
        }
    }

    let times: Vec<i64> = txs.iter().map(|t| t.time_ms).collect();
    Fidelity {
        columns: column_results,
        correlations,
        timing: assess_timing(cfg, timing, start_hour, dur_ms, gen, &times),
        built: built.map(|b| built_result(txs, b)),
    }
}

fn built_result(txs: &[PlannedTx], bmap: &HashMap<usize, BuiltTx>) -> BuiltResult {
    let matched: Vec<(&PlannedTx, BuiltTx)> = txs
        .iter()
        .filter_map(|t| bmap.get(&t.index).map(|&b| (t, b)))
        .collect();
    let padded: Vec<(i64, i64)> = matched
        .iter()
        .filter_map(|(t, b)| t.pad_bytes.map(|p| (p, b.size)))
        .collect();
    let net = |t: &PlannedTx, b: &BuiltTx| b.size - b.attribution - t.row.size_bytes;
    let mut excess: Vec<i64> = matched
        .iter()
        .filter(|(t, _)| t.pad_bytes.is_none())
        .map(|(t, b)| net(t, b))
        .collect();
    excess.sort_unstable();
    let mut padded_excess: Vec<i64> = matched
        .iter()
        .filter(|(t, _)| t.pad_bytes.is_some())
        .map(|(t, b)| net(t, b))
        .collect();
    padded_excess.sort_unstable();
    let percentiles = |xs: &[i64]| -> Vec<i64> {
        [0.0, 0.05, 0.25, 0.5, 0.75, 0.95, 1.0]
            .iter()
            .map(|q| {
                if xs.is_empty() {
                    0
                } else {
                    xs[((q * xs.len() as f64).floor() as usize).min(xs.len() - 1)]
                }
            })
            .collect()
    };
    BuiltResult {
        matched: matched.len(),
        padded: padded.len(),
        padded_reached: padded.iter().filter(|(p, b)| b >= p).count(),
        max_overshoot: padded.iter().map(|(p, b)| b - p).fold(0, i64::max),
        mean_attribution: if matched.is_empty() {
            0.0
        } else {
            matched
                .iter()
                .map(|(_, b)| b.attribution as f64)
                .sum::<f64>()
                / matched.len() as f64
        },
        unpadded: excess.len(),
        padded_excess: percentiles(&padded_excess),
        unpadded_excess: percentiles(&excess),
        unpadded_over: excess.iter().filter(|&&x| x > 16).count(),
        unpadded_under: excess.iter().filter(|&&x| x < -16).count(),
    }
}

fn assess_timing(
    cfg: &FidelityConfig,
    timing: &Timing,
    start_hour: f64,
    dur_ms: i64,
    gen0: Gen,
    planned: &[i64],
) -> TimingResult {
    let n = planned.len();
    let base = cfg.timing_base_ms;
    let planned_wv = haar_wavelet_variance(dur_ms, base, planned);
    let mut per_scale: BTreeMap<i64, Vec<f64>> = BTreeMap::new();
    let mut g = gen0;
    for _ in 0..cfg.timing_paths {
        let (mut path, rest) = g.split();
        g = rest;
        let sim = arrival_times(timing, start_hour, dur_ms, n, &mut path);
        for (w, v) in haar_wavelet_variance(dur_ms, base, &sim) {
            per_scale.entry(w).or_default().push(v);
        }
    }
    let rate = n as f64 / dur_ms as f64; // arrivals per ms
    let scales: Vec<TimingScale> = planned_wv
        .into_iter()
        .filter_map(|(w, v)| {
            per_scale.get(&w).map(|vs| TimingScale {
                width_ms: w,
                planned: v,
                low: vs.iter().copied().fold(f64::INFINITY, f64::min),
                high: vs.iter().copied().fold(f64::NEG_INFINITY, f64::max),
                poisson: rate * w as f64,
            })
        })
        .collect();
    let outside = scales.iter().filter(|s| s.outside()).count();
    let allowed = ((cfg.timing_max_outside * scales.len() as f64).floor() as usize).max(1);
    TimingResult {
        scales,
        outside,
        allowed,
        pass: outside <= allowed,
    }
}

fn dbl(x: f64) -> String {
    crate::fixed::fixed(x, 4)
}

pub fn render(f: &Fidelity) -> String {
    let mut out = String::new();
    out.push_str("fidelity:\n");
    let _ = writeln!(
        out,
        "  verdict: {}",
        if f.passes() { "pass" } else { "fail" }
    );
    out.push_str("  # KS: largest gap between cumulative distributions (table vs sampled, table vs realized).\n");
    out.push_str(
        "  # exact: within the 1% sampling-noise bound; approximate: KS <= 0.10; off: beyond.\n",
    );
    out.push_str("  # size_bytes is compared in 64-byte bins (txflow's padding granularity), ref_script_bytes in 512-byte bins.\n");
    out.push_str("  # limited: realized only as far as txflow allows (one burner run per tx); reported, not failing.\n");
    out.push_str("  columns:\n");
    for c in &f.columns {
        let res = if c.resolution > 1 {
            format!(", resolution_bytes: {}", c.resolution)
        } else {
            String::new()
        };
        let _ = writeln!(
            out,
            "    {}: {{ grade: {}, ks_sampled: {}, ks_realized: {}, bound: {}{res}, mean_table: {}, mean_realized: {} }}",
            c.name,
            c.grade.as_str(),
            dbl(c.ks_sampled),
            dbl(c.ks_realized),
            dbl(c.bound),
            dbl(c.table_mean),
            dbl(c.realized_mean)
        );
    }
    out.push_str("  correlations:  # Pearson of log(1+x), weighted table vs realized\n");
    for c in &f.correlations {
        let _ = writeln!(
            out,
            "    {}: {{ grade: {}, table: {}, realized: {} }}",
            c.pair,
            c.grade.as_str(),
            dbl(c.table),
            dbl(c.realized)
        );
    }
    let t = &f.timing;
    out.push_str("  timing:  # Haar wavelet variance of arrivals per bin width; band from simulated spec paths\n");
    let _ = writeln!(
        out,
        "    within_band: {}  # reported, not part of the verdict (D30)",
        t.pass
    );
    let _ = writeln!(out, "    scales_outside_band: {}", t.outside);
    let _ = writeln!(out, "    allowed_outside: {}", t.allowed);
    out.push_str("    scales:\n");
    for s in &t.scales {
        let _ = writeln!(
            out,
            "      - {{ width_ms: {}, planned: {}, band: [{}, {}], poisson: {}{} }}",
            s.width_ms,
            dbl(s.planned),
            dbl(s.low),
            dbl(s.high),
            dbl(s.poisson),
            if s.outside() { ", outside: true" } else { "" }
        );
    }
    if let Some(b) = &f.built {
        let ints = |xs: &[i64]| xs.iter().map(i64::to_string).collect::<Vec<_>>().join(", ");
        out.push_str("  built:  # sizes txflow materialised\n");
        let _ = writeln!(out, "    matched_transactions: {}", b.matched);
        let _ = writeln!(out, "    padded: {}", b.padded);
        let _ = writeln!(out, "    padded_reached_target: {}", b.padded_reached);
        let _ = writeln!(out, "    max_overshoot_bytes: {}", b.max_overshoot);
        let _ = writeln!(out, "    padded_excess_bytes_p0_5_25_50_75_95_100: [{}]  # built minus attribution minus mainnet size", ints(&b.padded_excess));
        let _ = writeln!(
            out,
            "    mean_attribution_bytes: {}  # txflow's label 674; excluded from sizes",
            dbl(b.mean_attribution)
        );
        let _ = writeln!(out, "    unpadded: {}", b.unpadded);
        let _ = writeln!(out, "    unpadded_excess_bytes_p0_5_25_50_75_95_100: [{}]  # built minus attribution minus mainnet size", ints(&b.unpadded_excess));
        let _ = writeln!(out, "    unpadded_over_16_bytes: {}", b.unpadded_over);
        let _ = writeln!(out, "    unpadded_under_16_bytes: {}", b.unpadded_under);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ks_identical_disjoint_and_weighted() {
        assert_eq!(
            ks_statistic(&[1.0, 2.0, 3.0], &[(1.0, 1.0), (2.0, 1.0), (3.0, 1.0)]),
            0.0
        );
        assert_eq!(ks_statistic(&[1.0, 2.0], &[(5.0, 1.0), (6.0, 1.0)]), 1.0);
        assert_eq!(
            ks_statistic(&[1.0, 1.0, 1.0, 2.0], &[(1.0, 3.0), (2.0, 1.0)]),
            0.0
        );
    }

    #[test]
    fn haar_wavelet_variance_of_even_arrivals_is_zero() {
        let ts: Vec<i64> = (0..64).map(|i| 500 + 1000 * i).collect();
        assert!(haar_wavelet_variance(64_000, 1000, &ts)
            .iter()
            .all(|&(_, v)| v == 0.0));
    }

    #[test]
    fn haar_wavelet_variance_of_poisson_arrivals_is_the_count_per_bin() {
        let ts = arrival_times(&Timing::poisson(), 0.0, 3_600_000, 36_000, &mut Gen::new(5));
        for (w, v) in haar_wavelet_variance(3_600_000, 1000, &ts)
            .into_iter()
            .take(3)
        {
            assert!(
                (v / (10.0 * w as f64 / 1000.0) - 1.0).abs() < 0.1,
                "{w}: {v}"
            );
        }
    }
}
