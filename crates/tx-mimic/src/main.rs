//! `tx-mimic`: plan mainnet-like transaction workloads as txflow experiment specs
//! (design/design-history.md D13, D24) and check their fidelity (D18).

mod fidelity;
mod fixed;
mod manifest;
mod plan;
mod random;
mod report;
mod shape;
mod timing;
mod txflow;

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use clap::{Args, Parser, Subcommand};
use sha2::{Digest, Sha256};

use plan::{plan_workload, Plan, PlanConfig};
use random::Gen;
use shape::ShapeTable;
use timing::{arrival_times, Timing};

#[derive(Parser)]
#[command(
    name = "tx-mimic",
    version,
    about = "Plan mainnet-like Cardano transaction workloads as txflow experiment specs"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Write a txflow experiment spec and its report (phase 3: ADA, native
    /// assets, Plutus cost, reference scripts and reference inputs)
    Plan(PlanOpts),
    /// Check a plan's fidelity to its shape table and timing spec; exit 1 if
    /// it fails
    Check(CheckOpts),
}

/// What determines a plan: the same inputs always give the same plan.
#[derive(Args, Clone)]
struct Inputs {
    /// transaction-shape table (gzip allowed)
    #[arg(long, value_name = "TSV")]
    shape: PathBuf,
    /// timing spec
    #[arg(long, value_name = "YAML")]
    timing: PathBuf,
    /// number of workload transactions
    #[arg(long, value_name = "N")]
    count: usize,
    /// workload duration, e.g. 3600, 90m, 1h, 500ms
    #[arg(long, value_name = "DUR", value_parser = duration)]
    duration: i64,
    /// random seed
    #[arg(long, value_name = "N", default_value_t = 1)]
    seed: u64,
    /// minimum output age before reuse
    #[arg(long, value_name = "DUR", value_parser = duration, default_value = "60s")]
    lag: i64,
    /// longest dependency chain
    #[arg(long, value_name = "N", default_value_t = 50)]
    max_depth: usize,
    /// UTC hour of day at the start (diurnal term)
    #[arg(long, value_name = "H", default_value_t = 0.0)]
    start_hour_utc: f64,
    /// emit inline datums (not yet accepted by txflow's IR)
    #[arg(long)]
    inline_datums: bool,
    /// leave every transaction at its natural size (to calibrate the size estimate)
    #[arg(long)]
    no_padding: bool,
    /// ADA-only transactions (phase 1)
    #[arg(long)]
    no_assets: bool,
    /// omit the clean-up phase: leave leftovers (and their tokens) at the run address
    #[arg(long)]
    no_cleanup: bool,
    /// no Plutus execution, reference scripts or datum-only reference inputs (phase 3 off)
    #[arg(long)]
    no_scripts: bool,
}

#[derive(Args)]
struct PlanOpts {
    #[command(flatten)]
    inputs: Inputs,
    /// txflow experiment name
    #[arg(long, value_name = "NAME", default_value = "tx-mimic")]
    experiment: String,
    /// txflow wallet name
    #[arg(long, value_name = "NAME", default_value = "w")]
    wallet: String,
    /// schedule release target
    #[arg(long, value_name = "NAME", default_value = "relay")]
    target: String,
    /// schedule release protocol
    #[arg(long, value_name = "n2n|n2c", default_value = "n2n")]
    via: String,
    /// output txflow experiment spec
    #[arg(long, value_name = "YAML")]
    out: PathBuf,
    /// report file (default: OUT with .report.yaml)
    #[arg(long, value_name = "YAML")]
    report: Option<PathBuf>,
}

#[derive(Args)]
struct CheckOpts {
    #[command(flatten)]
    inputs: Inputs,
    /// txflow manifest of this plan: check built sizes too
    #[arg(long, value_name = "JSON")]
    manifest: Option<PathBuf>,
    /// write the report here (default: stdout)
    #[arg(long, value_name = "YAML")]
    report: Option<PathBuf>,
}

/// Durations: an integer with an optional unit ms, s, m, h or d (default
/// seconds), in milliseconds.
fn duration(s: &str) -> Result<i64, String> {
    let split = s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len());
    let (num, unit) = s.split_at(split);
    let scale = match unit {
        "" | "s" => 1000,
        "ms" => 1,
        "m" => 60_000,
        "h" => 3_600_000,
        "d" => 86_400_000,
        _ => 0,
    };
    match num.parse::<i64>() {
        Ok(n) if scale > 0 => Ok(n * scale),
        _ => Err(format!(
            "bad duration {s:?} (examples: 3600, 90m, 1h, 500ms)"
        )),
    }
}

/// Read the inputs and build the plan (pure apart from reading the files).
fn build_plan(i: &Inputs) -> Result<(ShapeTable, Timing, Plan), String> {
    if i.duration <= 0 && i.count > 0 {
        return Err(format!(
            "--duration must be positive to schedule {} transactions",
            i.count
        ));
    }
    let table = ShapeTable::read(&i.shape)?;
    let timing = Timing::read(&i.timing)?;
    let (mut g_rows, mut g_times) = Gen::new(i.seed).split();
    let rows = table.sample(i.count, &mut g_rows);
    let times = arrival_times(&timing, i.start_hour_utc, i.duration, i.count, &mut g_times);
    let cfg = PlanConfig {
        lag_ms: i.lag,
        max_depth: i.max_depth,
        inline_datums: i.inline_datums,
        padding: !i.no_padding,
        assets: !i.no_assets,
        cleanup: !i.no_cleanup,
        scripts: !i.no_scripts,
        ..PlanConfig::default()
    };
    let plan = plan_workload(&cfg, i.duration, times.into_iter().zip(rows).collect());
    Ok((table, timing, plan))
}

/// Fidelity report for a plan; simulations use a stream independent of the
/// plan's.
fn fidelity_report(
    i: &Inputs,
    table: &ShapeTable,
    timing: &Timing,
    built: Option<&std::collections::HashMap<usize, manifest::BuiltTx>>,
    plan: &Plan,
) -> (bool, String) {
    let f = fidelity::assess(
        &fidelity::FidelityConfig::default(),
        table,
        timing,
        i.start_hour_utc,
        i.duration,
        Gen::new(i.seed.wrapping_add(0x5_DEEC_E66D)),
        built,
        plan,
    );
    (f.passes(), fidelity::render(&f))
}

fn sha256_file(p: &Path) -> Result<String, String> {
    let bytes = std::fs::read(p).map_err(|e| format!("{}: {e}", p.display()))?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

fn write_file(p: &Path, text: &str) -> Result<(), String> {
    std::fs::write(p, text).map_err(|e| format!("{}: {e}", p.display()))
}

fn run_plan(o: PlanOpts) -> Result<(), String> {
    let i = &o.inputs;
    let (table, timing, plan) = build_plan(i)?;
    let args: Vec<String> = std::env::args().skip(1).collect();
    let phase = match (i.no_assets, i.no_scripts) {
        (true, true) => "phase 1: ADA only.",
        (false, true) => "phase 2: ADA and native assets, no scripts.",
        (true, false) => "phase 3 without native assets: ADA, Plutus cost, reference scripts and reference inputs.",
        (false, false) => "phase 3: ADA, native assets, Plutus cost, reference scripts and reference inputs.",
    };
    let header = vec![
        format!(
            "Generated by tx-mimic {} (Rust; design-history.md D13, D20, D24): {phase}",
            env!("CARGO_PKG_VERSION")
        ),
        format!("Command: tx-mimic {}", args.join(" ")),
        format!("Shape table: {} sha256 {}", i.shape.display(), sha256_file(&i.shape)?),
        format!("Timing spec: {} sha256 {}", i.timing.display(), sha256_file(&i.timing)?),
        "Format: txflow experiment spec, specs/data-model.md version 0; txflow's own limits not enforced (D11).".into(),
    ];
    let rc = txflow::RenderConfig {
        experiment: o.experiment.clone(),
        seed: i.seed,
        wallet: o.wallet.clone(),
        target: o.target.clone(),
        via: o.via.clone(),
        header,
    };
    let report_path = o.report.clone().unwrap_or_else(|| {
        let s = o.out.to_string_lossy();
        PathBuf::from(format!(
            "{}.report.yaml",
            s.strip_suffix(".yaml").unwrap_or(&s)
        ))
    });
    let (passes, fid) = fidelity_report(i, &table, &timing, None, &plan);
    write_file(&o.out, &txflow::render_spec(&rc, &plan))?;
    write_file(
        &report_path,
        &(report::render(&timing, i.duration, &plan) + &fid),
    )?;
    let s = &plan.stats;
    eprintln!(
        "wrote {}: {} workload txs, {} funding sources, {} setup txs, {} clean-up txs; funding wallet needs at most {} tADA; fidelity {}; report {}",
        o.out.display(),
        s.txs,
        s.inputs_from_sources,
        s.setup_txs + s.pool_txs,
        s.cleanup_txs,
        (s.funding_required + 999_999) / 1_000_000,
        if passes { "pass" } else { "FAIL" },
        report_path.display()
    );
    Ok(())
}

fn run_check(o: CheckOpts) -> Result<bool, String> {
    let i = &o.inputs;
    let (table, timing, plan) = build_plan(i)?;
    let built = o
        .manifest
        .as_deref()
        .map(manifest::read_manifest)
        .transpose()?;
    let (passes, fid) = fidelity_report(i, &table, &timing, built.as_ref(), &plan);
    match &o.report {
        Some(p) => write_file(p, &fid)?,
        None => print!("{fid}"),
    }
    eprintln!("fidelity {}", if passes { "pass" } else { "FAIL" });
    Ok(passes)
}

fn main() -> ExitCode {
    let result = match Cli::parse().command {
        Command::Plan(o) => run_plan(o).map(|_| true),
        Command::Check(o) => run_check(o),
    };
    match result {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::FAILURE,
        Err(e) => {
            eprintln!("tx-mimic: {e}");
            ExitCode::FAILURE
        }
    }
}
