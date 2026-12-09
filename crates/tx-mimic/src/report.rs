//! Plan report: funding and clean-up overhead, chain depth, and an arrival
//! summary. The fidelity assessment is [`crate::fidelity`].

use std::fmt::Write;

use crate::plan::Plan;
use crate::timing::Timing;

/// Variance-to-mean ratio of event counts in consecutive windows of
/// `window_ms` (1 for a Poisson process), or `None` if there are fewer than 4
/// windows.
pub fn fano_factor(dur_ms: i64, window_ms: i64, times: &[i64]) -> Option<f64> {
    let n_win = (dur_ms / window_ms) as usize;
    if n_win < 4 || times.is_empty() {
        return None;
    }
    let mut counts = vec![0.0; n_win];
    for &t in times {
        if t >= 0 && t < n_win as i64 * window_ms {
            counts[(t / window_ms) as usize] += 1.0;
        }
    }
    let mean = counts.iter().sum::<f64>() / n_win as f64;
    let var = counts.iter().map(|x| (x - mean) * (x - mean)).sum::<f64>() / n_win as f64;
    Some(var / mean)
}

pub fn render(timing: &Timing, dur_ms: i64, plan: &Plan) -> String {
    let s = &plan.stats;
    let dbl = |x: f64| crate::fixed::fixed(x, 3);
    let ratio = |a: usize, b: usize| if b == 0 { 0.0 } else { a as f64 / b as f64 };
    let n = plan.txs.len();
    let times: Vec<i64> = plan.txs.iter().map(|t| t.time_ms).collect();
    let implied_rate = n as f64 / (dur_ms as f64 / 1000.0);
    let mut out =
        String::from("# tx-mimic plan report (design-history.md D13, D18, D20, D22, D24)\nplan:\n");
    let mut kv = |ind: usize, key: &str, val: String| {
        let _ = writeln!(out, "{:ind$}{key}: {val}", "");
    };
    kv(2, "transactions", s.txs.to_string());
    kv(2, "inputs", s.inputs.to_string());
    kv(2, "funding_sources", s.inputs_from_sources.to_string());
    kv(
        2,
        "inputs_from_sources_pct",
        dbl(100.0 * ratio(s.inputs_from_sources, s.inputs)),
    );
    kv(2, "funding_lovelace", s.source_lovelace.to_string());
    kv(2, "funding_required_lovelace", format!("{}  # upper bound the funding wallet must offer (sources + txflow's funding fee reserve + change)", s.funding_required));
    kv(2, "chain_depth_median", s.depth_median.to_string());
    kv(2, "chain_depth_max", s.depth_max.to_string());
    kv(2, "leftover_outputs", s.leftover.to_string());
    kv(2, "cleanup_transactions", s.cleanup_txs.to_string());
    kv(2, "cleanup_levels", s.cleanup_levels.to_string());
    kv(
        2,
        "schedule_end_ms",
        format!(
            "{}  # the last release (workload or clean-up), from the schedule's start",
            plan.schedule_end_ms()
        ),
    );
    kv(2, "unpadded_transactions", s.unpadded.to_string());
    kv(
        2,
        "metadata_capped_transactions",
        s.metadata_capped.to_string(),
    );
    kv(2, "setup_transactions", s.setup_txs.to_string());
    kv(
        2,
        "asset_entries_clipped_rows",
        s.entries_clipped.to_string(),
    );
    kv(2, "mint_clipped_rows", s.mint_clipped.to_string());
    kv(
        2,
        "script_transactions",
        format!(
            "{}  # with a burner run (txflow adds a fuel input and the shared collateral)",
            s.script_txs
        ),
    );
    kv(
        2,
        "burner_fuel_lovelace",
        format!(
            "{}  # funded to the burner script; stranded there for any script transaction that never runs",
            s.fuel_lovelace
        ),
    );
    kv(
        2,
        "script_steps_raised",
        format!(
            "{}  # below the burner's floor or its ~239 steps per memory unit",
            s.steps_raised
        ),
    );
    kv(
        2,
        "script_mem_raised",
        format!(
            "{}  # below the burner's floor or above ~20,000 steps per memory unit",
            s.mem_raised
        ),
    );
    kv(
        2,
        "script_extra_input",
        format!(
            "{}  # script rows with one input, which gain the fuel input",
            s.fuel_extra_input
        ),
    );
    kv(2, "pool_transactions", s.pool_txs.to_string());
    kv(
        2,
        "pool_reference_script_bytes",
        s.pool_script_bytes.to_string(),
    );
    kv(
        2,
        "pool_datum_outputs",
        format!(
            "{}  # plain outputs read as datum-only reference inputs (txflow has no datums)",
            s.pool_datum_outputs
        ),
    );
    kv(
        2,
        "reference_scripts_clipped_rows",
        s.ref_scripts_clipped.to_string(),
    );
    out.push_str("timing:\n");
    let mut kv = |ind: usize, key: &str, val: String| {
        let _ = writeln!(out, "{:ind$}{key}: {val}", "");
    };
    kv(2, "duration_ms", dur_ms.to_string());
    kv(2, "implied_rate_tx_per_s", dbl(implied_rate));
    kv(2, "spec_mean_rate_tx_per_s", dbl(timing.mean_rate));
    kv(2, "scale_vs_spec", dbl(implied_rate / timing.mean_rate));
    out.push_str("  fano_factor:  # variance/mean of arrivals per window; 1 = Poisson\n");
    for (label, w) in [("60s", 60_000), ("600s", 600_000), ("3600s", 3_600_000)] {
        let v = fano_factor(dur_ms, w, &times).map_or("null".to_string(), dbl);
        let _ = writeln!(out, "    {label}: {v}");
    }
    out
}
