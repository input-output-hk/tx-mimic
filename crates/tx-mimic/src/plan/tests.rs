//! Planner properties (ported from the Haskell test suite): well-formed plans,
//! balanced values, conserved assets, clean-up to one output, burner fixed
//! points, reference-script sizes and fees. Each runs over many random small
//! tables and seeds.

use std::collections::{BTreeMap, HashMap, HashSet};

use super::*;
use crate::random::Gen;
use crate::shape::ShapeTable;
use crate::timing::{arrival_times, Layer, Timing};

fn range(g: &mut Gen, lo: i64, hi: i64) -> i64 {
    lo + (g.next_u64() % (hi - lo + 1) as u64) as i64
}

fn pick<T: Copy>(g: &mut Gen, xs: &[T]) -> T {
    xs[(g.next_u64() % xs.len() as u64) as usize]
}

/// A small random shape table, as the Haskell `SmallTable`.
fn small_table(g: &mut Gen) -> Vec<ShapeRow> {
    let k = range(g, 1, 8);
    (0..k)
        .map(|_| {
            let plutus = pick(g, &[false, false, true]);
            let n_ref = pick(g, &[0, 0, 1, 3]);
            ShapeRow {
                inputs: range(g, 1, 6),
                outputs: range(g, 1, 6),
                size_bytes: range(g, 150, 4000),
                metadata_bytes: pick(g, &[0, 0, 40, 300]),
                weight: range(g, 1, 5),
                has_validity_start: pick(g, &[0, 1]),
                exunits_mem: if plutus { range(g, 800, 16_500_000) } else { 0 },
                exunits_steps: if plutus {
                    range(g, 100_000, 10_000_000_000)
                } else {
                    0
                },
                script_inputs: i64::from(plutus),
                ref_scripts: n_ref,
                ref_script_bytes: if n_ref > 0 { range(g, 400, 46_000) } else { 0 },
                ref_inputs_datum_only: pick(g, &[0, 0, 1, 6]),
                ..Default::default()
            }
        })
        .collect()
}

/// Plan a workload from a table with a layered timing spec.
fn plan_from(rows: Vec<ShapeRow>, n: usize, dur_ms: i64, cfg: &PlanConfig, seed: u64) -> Plan {
    let table = ShapeTable::new(rows).unwrap();
    let timing = Timing {
        layers: vec![Layer {
            timescale_s: 600.0,
            factor: 1.5,
        }],
        ..Timing::poisson()
    };
    let (mut g1, mut g2) = Gen::new(seed).split();
    let sampled = table.sample(n, &mut g1);
    let times = arrival_times(&timing, 0.0, dur_ms, n, &mut g2);
    plan_workload(cfg, dur_ms, times.into_iter().zip(sampled).collect())
}

/// Run `f` on `cases` random (table, count, seed) cases.
fn for_cases(cases: usize, max_n: usize, f: impl Fn(Vec<ShapeRow>, usize, u64)) {
    let mut g = Gen::new(0x7e57);
    for _ in 0..cases {
        let rows = small_table(&mut g);
        let n = (g.next_u64() % max_n as u64) as usize;
        f(rows, n, g.next_u64());
    }
}

/// Every input is a source or an output of an earlier transaction that is
/// old enough; nothing is spent twice; every output count matches its row.
fn assert_well_formed(cfg: &PlanConfig, plan: &Plan) {
    let txs = &plan.txs;
    let by_index: HashMap<usize, &PlannedTx> = txs.iter().map(|t| (t.index, t)).collect();
    let all_refs: Vec<Ref> = txs
        .iter()
        .flat_map(|t| t.inputs.iter().copied())
        .chain(plan.cleanup.iter().flat_map(|c| c.inputs.iter().copied()))
        .chain(plan.pool.iter().map(|p| p.input))
        .collect();
    assert_eq!(
        all_refs.len(),
        all_refs.iter().collect::<HashSet<_>>().len(),
        "an output is spent twice"
    );
    assert!(
        txs.iter().all(|t| t.depth <= cfg.max_depth),
        "depth cap exceeded"
    );
    assert!(
        all_refs.iter().all(|r| match r {
            Ref::Source(s) => *s < plan.sources.len(),
            _ => true,
        }),
        "source index out of range"
    );
    let pool_outs: HashSet<Ref> = plan
        .pool
        .iter()
        .flat_map(|p| (0..p.outputs.len()).map(move |j| Ref::PoolOutput(p.index, j)))
        .collect();
    for t in txs {
        let reads: Vec<Ref> = t
            .ref_scripts
            .iter()
            .map(|r| r.0)
            .chain(t.datum_refs.iter().copied())
            .collect();
        assert!(
            reads.iter().all(|r| pool_outs.contains(r)),
            "a reference input is not a pool output"
        );
        assert_eq!(
            reads.len(),
            reads.iter().collect::<HashSet<_>>().len(),
            "reference inputs repeat"
        );
        assert!(
            !t.inputs.iter().any(|r| matches!(r, Ref::PoolOutput(..))),
            "the workload spends a pool output"
        );
        assert!(t.ref_scripts.iter().map(|r| r.1).sum::<i64>() <= cfg.max_ref_script_bytes_per_tx);
        assert_eq!(t.inputs.len() as i64, ordinary_inputs(cfg, &t.row));
        assert_eq!(t.outputs.len() as i64, t.row.outputs);
        assert_eq!(
            t.outputs.iter().filter(|v| **v == OutValue::Change).count(),
            1
        );
        for r in &t.inputs {
            if let Ref::Output(p, j) = *r {
                let parent = by_index.get(&p).expect("dangling input");
                assert!(
                    parent.time_ms + cfg.lag_ms <= t.time_ms,
                    "input not old enough"
                );
                assert!(j < parent.outputs.len(), "output index out of range");
            }
        }
    }
}

/// Value flow, checked forward: each transaction's inputs cover the fee
/// bound, every explicit output and a minimum for every `min` output, and what
/// remains for `change` is at least the minimum. A consumed output is never
/// `min`, and an explicit value is at least the minimum.
fn assert_values_balance(cfg: &PlanConfig, plan: &Plan) {
    let min_u = cfg.min_utxo_upper_bound;
    let consumed: HashSet<Ref> = plan
        .txs
        .iter()
        .flat_map(|t| t.inputs.iter().copied())
        .filter(|r| matches!(r, Ref::Output(..)))
        .collect();
    let mut vals: HashMap<Ref, i64> = HashMap::new();
    // setup transactions: [token output, change] from one source
    for st in &plan.setup {
        let Ref::Source(src) = st.input else {
            panic!("a setup input is not a source")
        };
        let token = match st.outputs[0] {
            OutValue::Explicit(x) => x,
            _ => min_u,
        };
        let change = plan.sources[src] - cfg.fee_upper_bound - token;
        assert!(
            change >= min_u,
            "setup {} underfunded: change {change}",
            st.index
        );
        vals.insert(Ref::SetupOutput(st.index, 0), token);
        vals.insert(Ref::SetupOutput(st.index, 1), change);
    }
    for t in &plan.txs {
        for (j, v) in t.outputs.iter().enumerate() {
            if consumed.contains(&Ref::Output(t.index, j)) {
                assert_ne!(*v, OutValue::Min, "a consumed output is min");
            }
            if let OutValue::Explicit(x) = v {
                assert!(*x >= min_u, "explicit below minimum");
            }
        }
        let in_val = |r: &Ref| match r {
            Ref::Source(s) => plan.sources[*s],
            r => vals.get(r).copied().unwrap_or(0),
        };
        let others: i64 = t
            .outputs
            .iter()
            .filter(|v| **v != OutValue::Change)
            .map(|v| match v {
                OutValue::Explicit(x) => *x,
                _ => min_u,
            })
            .sum();
        let change = t.inputs.iter().map(in_val).sum::<i64>() - t.fee_bound - others;
        assert!(
            change >= min_u,
            "tx {} underfunded: change {change}",
            t.index
        );
        for (j, v) in t.outputs.iter().enumerate() {
            let x = match v {
                OutValue::Explicit(x) => *x,
                OutValue::Change => change,
                OutValue::Min => min_u,
            };
            vals.insert(Ref::Output(t.index, j), x);
        }
    }
}

fn bag(hs: impl IntoIterator<Item = Holding>) -> BTreeMap<usize, i64> {
    let mut m: BTreeMap<usize, i64> = BTreeMap::new();
    for h in hs {
        *m.entry(h.asset).or_default() += h.qty;
    }
    m.retain(|_, q| *q != 0);
    m
}

/// Asset bookkeeping over the whole plan: each workload transaction's input
/// holdings plus its mint equal its outputs' holdings; no output lists an
/// asset twice or more than the cap; clean-up burns exactly what the
/// leftovers hold.
fn assert_assets_conserved(cfg: &PlanConfig, plan: &Plan) {
    let mut hold: HashMap<Ref, Vec<Holding>> = plan
        .setup
        .iter()
        .map(|s| (Ref::SetupOutput(s.index, 0), s.mint.clone()))
        .collect();
    for t in &plan.txs {
        for (j, hs) in t.tokens.iter().enumerate() {
            hold.insert(Ref::Output(t.index, j), hs.clone());
        }
    }
    let hold_of = |r: &Ref| hold.get(r).cloned().unwrap_or_default();
    for t in &plan.txs {
        let input = bag(t
            .inputs
            .iter()
            .flat_map(hold_of)
            .chain(t.mint.iter().copied()));
        let output = bag(t.tokens.iter().flatten().copied());
        assert_eq!(input, output, "tx {} does not conserve assets", t.index);
        for hs in &t.tokens {
            assert_eq!(
                hs.len(),
                bag(hs.iter().copied()).len(),
                "an output repeats an asset"
            );
            assert!(
                hs.len() <= cfg.max_entries_per_output,
                "an output exceeds the entry cap"
            );
            assert!(hs.iter().all(|h| h.qty > 0), "a placement holds no units");
        }
    }
    let spent: HashSet<Ref> = plan
        .txs
        .iter()
        .flat_map(|t| t.inputs.iter().copied())
        .collect();
    let leftover = bag(hold
        .iter()
        .filter(|(r, _)| !spent.contains(r))
        .flat_map(|(_, hs)| hs.iter().copied()));
    let burned = bag(plan.cleanup.iter().flat_map(|c| {
        c.burn.iter().map(|h| Holding {
            asset: h.asset,
            qty: -h.qty,
        })
    }));
    assert_eq!(
        leftover, burned,
        "clean-up does not burn every leftover token"
    );
}

#[test]
fn is_well_formed() {
    let cfg = PlanConfig {
        lag_ms: 5000,
        max_depth: 4,
        ..Default::default()
    };
    for_cases(200, 400, |rows, n, seed| {
        assert_well_formed(&cfg, &plan_from(rows, n, 600_000, &cfg, seed))
    });
}

#[test]
fn funds_every_transaction() {
    let cfg = PlanConfig {
        lag_ms: 5000,
        ..Default::default()
    };
    for_cases(200, 400, |rows, n, seed| {
        assert_values_balance(&cfg, &plan_from(rows, n, 600_000, &cfg, seed))
    });
}

#[test]
fn cleanup_spends_every_leftover_and_ends_with_one_output() {
    let cfg = PlanConfig {
        lag_ms: 5000,
        cleanup_batch: 7,
        ..Default::default()
    };
    for_cases(200, 400, |rows, n, seed| {
        let plan = plan_from(rows, n + 1, 600_000, &cfg, seed);
        let spent: HashSet<Ref> = plan
            .txs
            .iter()
            .flat_map(|t| t.inputs.iter().copied())
            .chain(plan.cleanup.iter().flat_map(|c| c.inputs.iter().copied()))
            .collect();
        let produced = plan
            .txs
            .iter()
            .flat_map(|t| (0..t.outputs.len()).map(move |j| Ref::Output(t.index, j)))
            .chain(plan.cleanup.iter().map(|c| Ref::CleanupOutput(c.index)))
            .chain(
                plan.pool
                    .iter()
                    .flat_map(|p| (0..=p.outputs.len()).map(move |j| Ref::PoolOutput(p.index, j))),
            );
        assert_eq!(produced.filter(|r| !spent.contains(r)).count(), 1);
    });
}

#[test]
fn is_reproducible_from_its_seed() {
    let rc = crate::txflow::RenderConfig {
        experiment: "x".into(),
        seed: 1,
        wallet: "w".into(),
        target: "relay".into(),
        via: "n2n".into(),
        header: vec![],
    };
    for_cases(50, 1, |rows, _, seed| {
        let cfg = PlanConfig::default();
        let a = crate::txflow::render_spec(&rc, &plan_from(rows.clone(), 200, 600_000, &cfg, seed));
        let b = crate::txflow::render_spec(&rc, &plan_from(rows, 200, 600_000, &cfg, seed));
        assert_eq!(a, b);
    });
}

fn poc_table() -> ShapeTable {
    ShapeTable::read(std::path::Path::new(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../data/poc/tx_shape.tsv.gz"
    )))
    .unwrap()
}

#[test]
fn assets_are_conserved_on_the_proof_of_concept_table() {
    let table = poc_table();
    let cfg = PlanConfig {
        lag_ms: 5000,
        ..Default::default()
    };
    for seed in 0..25 {
        let (mut g1, mut g2) = Gen::new(seed).split();
        let rows = table.sample(300, &mut g1);
        let ts = arrival_times(&Timing::poisson(), 0.0, 600_000, 300, &mut g2);
        let plan = plan_workload(&cfg, 600_000, ts.into_iter().zip(rows).collect());
        assert_assets_conserved(&cfg, &plan);
        assert_well_formed(&cfg, &plan);
        assert_values_balance(&cfg, &plan);
    }
}

#[test]
fn no_cleanup_leaves_the_workload_unchanged() {
    let rows = vec![ShapeRow {
        inputs: 2,
        outputs: 3,
        size_bytes: 900,
        ..Default::default()
    }];
    let with = plan_from(
        rows.clone(),
        200,
        600_000,
        &PlanConfig {
            lag_ms: 5000,
            ..Default::default()
        },
        4,
    );
    let without = plan_from(
        rows,
        200,
        600_000,
        &PlanConfig {
            lag_ms: 5000,
            cleanup: false,
            ..Default::default()
        },
        4,
    );
    assert!(without.cleanup.is_empty());
    assert!(!with.cleanup.is_empty());
    assert_eq!(with.txs, without.txs);
}

#[test]
fn renders_one_release_per_transaction_and_phase_3_fields() {
    let rc = crate::txflow::RenderConfig {
        experiment: "x".into(),
        seed: 3,
        wallet: "w".into(),
        target: "relay".into(),
        via: "n2n".into(),
        header: vec![],
    };
    let cfg = PlanConfig {
        lag_ms: 1000,
        ..Default::default()
    };
    let releases = |s: &str| {
        s.lines()
            .filter(|l| l.starts_with("    - { select:"))
            .count()
    };
    let plan = plan_from(
        vec![ShapeRow {
            outputs: 2,
            size_bytes: 900,
            metadata_bytes: 100,
            ..Default::default()
        }],
        50,
        60_000,
        &cfg,
        3,
    );
    let out = crate::txflow::render_spec(&rc, &plan);
    assert_eq!(releases(&out), plan.txs.len() + plan.cleanup.len());
    let plan = plan_from(
        vec![ShapeRow {
            inputs: 2,
            outputs: 2,
            size_bytes: 2000,
            exunits_mem: 1_000_000,
            exunits_steps: 300_000_000,
            ref_scripts: 2,
            ref_script_bytes: 9000,
            ref_inputs_datum_only: 1,
            ..Default::default()
        }],
        20,
        60_000,
        &cfg,
        3,
    );
    let out = crate::txflow::render_spec(&rc, &plan);
    assert!(out.contains("cost: { cpu: "));
    assert!(out.contains("reference_inputs: [r"));
    assert!(out.contains("reference_script: { bytes: "));
    assert_eq!(
        releases(&out),
        plan.pool.len() + plan.txs.len() + plan.cleanup.len()
    );
}

/// Some knobs (h hashes of w words, l loops) give exactly c.
fn reachable(cfg: &PlanConfig, c: Cost) -> bool {
    let b = cfg.burner;
    let em = c.mem - b.base_mem;
    (0..=em / b.hash_mem).any(|h| {
        let rem = em - h * b.hash_mem;
        if rem % b.count_mem != 0 {
            return false;
        }
        let l = rem / b.count_mem;
        let rest = c.steps - b.base_steps - l * b.count_steps;
        if h == 0 {
            return rest == 0;
        }
        rest >= h * b.hash_steps
            && (rest - h * b.hash_steps) % (h * b.hash_word_steps) == 0
            && (rest - h * b.hash_steps) / (h * b.hash_word_steps) < b.max_words
    })
}

#[test]
fn burner_costs_are_reachable_within_limits_and_fixed_points() {
    let cfg = PlanConfig::default();
    let b = cfg.burner;
    let mut g = Gen::new(21);
    for _ in 0..300 {
        let s = range(&mut g, 1, 12_000_000_000);
        let m = range(&mut g, 1, 18_000_000);
        let c = burner_cost(&cfg, s, m);
        assert!(reachable(&cfg, c), "unreachable {c:?}");
        assert!(
            c.steps <= cfg.max_tx_steps && c.mem <= cfg.max_tx_mem,
            "above the limit {c:?}"
        );
        assert!(
            c.steps >= b.base_steps && c.mem >= b.base_mem,
            "below the floor {c:?}"
        );
        assert_eq!(burner_cost(&cfg, c.steps, c.mem), c, "not a fixed point");
    }
}

#[test]
fn burner_keeps_a_typical_target_and_raises_low_steps() {
    let cfg = PlanConfig::default();
    let b = cfg.burner;
    let c = burner_cost(&cfg, 403_209_911, 1_235_000);
    assert!(1_235_000 - c.mem < b.count_mem && c.mem <= 1_235_000);
    assert!(403_209_911 - c.steps < 2 * b.count_steps && c.steps <= 403_209_911);
    assert!(burner_cost(&cfg, 100_000_000, 1_000_000).steps > 200_000_000);
}

#[test]
fn reference_script_sizes_sum_to_the_middle_of_the_bin() {
    let cfg = PlanConfig::default();
    let g_ = cfg.ref_script_grid;
    let mut g = Gen::new(22);
    for _ in 0..1000 {
        let n = range(&mut g, 1, 6);
        let t = range(&mut g, 1, 46_000);
        let (sizes, clipped) = ref_script_sizes(&cfg, n, t);
        assert!(
            clipped || sizes.iter().sum::<i64>() == (t / g_) * g_ + g_ / 2,
            "{sizes:?}"
        );
        assert!(sizes.len() as i64 <= n);
        assert!(sizes
            .iter()
            .all(|&x| x >= g_ / 2 && x <= cfg.max_ref_script_bytes));
    }
}

#[test]
fn prices_reference_scripts_in_tiers() {
    let cfg = PlanConfig::default();
    let fees: Vec<i64> = [0, 1000, 25600, 51200]
        .iter()
        .map(|&n| ref_script_fee(&cfg, n))
        .collect();
    assert_eq!(fees, [0, 15000, 384_000, 844_800]);
}

#[test]
fn execution_fee_rounds_up() {
    let cfg = PlanConfig::default();
    // 721/1e7 × 1e7 + 577/1e4 × 1 = 721.0577 → 722
    assert_eq!(
        execution_fee(
            &cfg,
            Cost {
                steps: 10_000_000,
                mem: 1
            }
        ),
        722
    );
}

#[test]
fn grades_the_realized_columns_of_a_sampled_plan_as_exact() {
    use crate::fidelity::{assess, FidelityConfig, Grade};
    let table = poc_table();
    let timing = Timing::read(std::path::Path::new(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../data/poc/timing.yaml"
    )))
    .unwrap();
    let (mut g1, mut g2) = Gen::new(3).split();
    let n = 4000;
    let rows = table.sample(n, &mut g1);
    let ts = arrival_times(&timing, 0.0, 3_600_000, n, &mut g2);
    let arrivals: Vec<(i64, ShapeRow)> = ts.into_iter().zip(rows).collect();
    let plan = plan_workload(&PlanConfig::default(), 3_600_000, arrivals.clone());
    let f = assess(
        &FidelityConfig::default(),
        &table,
        &timing,
        0.0,
        3_600_000,
        Gen::new(9),
        None,
        &plan,
    );
    let grade = |c: &str| f.columns.iter().find(|r| r.name == c).unwrap().grade;
    for c in [
        "n_inputs",
        "n_outputs",
        "metadata_bytes",
        "has_validity_start",
        "exunits_mem",
        "exunits_steps",
        "n_ref_scripts",
        "ref_script_bytes",
        "n_reference_inputs_datum_only",
    ] {
        assert_eq!(grade(c), Grade::Exact, "{c}");
    }
    assert_eq!(grade("n_script_inputs"), Grade::Limited);
    let plan1 = plan_workload(
        &PlanConfig {
            scripts: false,
            ..Default::default()
        },
        3_600_000,
        arrivals,
    );
    let f1 = assess(
        &FidelityConfig::default(),
        &table,
        &timing,
        0.0,
        3_600_000,
        Gen::new(9),
        None,
        &plan1,
    );
    assert_eq!(
        f1.columns
            .iter()
            .find(|r| r.name == "exunits_mem")
            .unwrap()
            .grade,
        Grade::NotRealized
    );
}

/// SHA-256 of the Plutus V3 cost model (compact JSON) `MUSASHI_BURNER` was
/// measured under.
const MUSASHI_PLUTUS_V3_COST_MODEL_SHA256: &str =
    "6b74a19b00bcca178a4c723c0ce871d41fc5c5a417d738798faea60930961b4e";

/// The planner's built-in protocol parameters agree with the packaged
/// snapshot (data/musashi-pparams.json). run-batch compares the node with the
/// snapshot; this ties the snapshot to the code, so refreshing it after a
/// change fails here until `PlanConfig::default` (and, for a new cost model,
/// `MUSASHI_BURNER`) is updated.
#[test]
fn built_in_protocol_parameters_match_the_packaged_snapshot() {
    use sha2::{Digest, Sha256};
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../data/musashi-pparams.json"
    );
    let pp: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let int = |k: &str| pp[k].as_i64().unwrap_or_else(|| panic!("{k}"));
    let num = |v: &serde_json::Value| v.as_f64().unwrap();
    let ratio = |r: Ratio| r.num as f64 / r.den as f64;
    let close = |a: f64, b: f64| (a - b).abs() <= 1e-12 * a.abs().max(b.abs());
    let c = PlanConfig::default();
    assert_eq!(c.min_fee_a, int("txFeePerByte"));
    assert_eq!(c.min_fee_b, int("txFeeFixed"));
    assert_eq!(c.max_tx_size, int("maxTxSize"));
    assert_eq!(c.fee_upper_bound, c.min_fee_a * c.max_tx_size + c.min_fee_b);
    assert_eq!(c.coins_per_utxo_byte, int("utxoCostPerByte"));
    assert_eq!(c.collateral_percentage, int("collateralPercentage"));
    assert_eq!(
        c.max_tx_steps,
        num(&pp["maxTxExecutionUnits"]["steps"]) as i64
    );
    assert_eq!(
        c.max_tx_mem,
        num(&pp["maxTxExecutionUnits"]["memory"]) as i64
    );
    assert!(close(
        ratio(c.price_steps),
        num(&pp["executionUnitPrices"]["priceSteps"])
    ));
    assert!(close(
        ratio(c.price_mem),
        num(&pp["executionUnitPrices"]["priceMemory"])
    ));
    assert!(close(
        ratio(c.ref_script_cost_per_byte),
        num(&pp["minFeeRefScriptCostPerByte"])
    ));
    assert_eq!(c.ref_script_stride, int("refScriptCostStride"));
    assert!(close(
        ratio(c.ref_script_multiplier),
        num(&pp["refScriptCostMultiplier"])
    ));
    assert_eq!(c.max_ref_script_bytes_per_tx, int("maxRefScriptSizePerTx"));
    let cm = serde_json::to_string(&pp["costModels"]["PlutusV3"]).unwrap();
    let sha: String = Sha256::digest(cm.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    assert_eq!(
        sha, MUSASHI_PLUTUS_V3_COST_MODEL_SHA256,
        "the Plutus V3 cost model changed: re-measure MUSASHI_BURNER"
    );
}
