//! Render a [`Plan`] as a txflow experiment spec (design/design-history.md D11):
//! txflow's graph-IR syntax and semantics (specs/data-model.md, format
//! `version: 0`), with explicit `sources`, `txs` and a per-transaction
//! `schedule`. txflow's own limits (one-hour offsets, 8 KB metadata, …) are
//! deliberately not enforced here.
//!
//! Names: sources `sNNNNNN`, setup (minting) transactions `uNNNNNN`, pool
//! transactions `rNNNNNN`, workload transactions `tNNNNNN`, clean-up
//! transactions `cNNNNNN` (zero-padded to a common width). Labels: `setup`
//! (minting and pool), `workload` and `cleanup`. Every output goes to the
//! single run wallet.

use std::fmt::Write;

use crate::plan::{asset_name, asset_policy, Holding, OutValue, Plan, PlannedTx, Ref};

pub struct RenderConfig {
    pub experiment: String,
    pub seed: u64,
    pub wallet: String,
    pub target: String,
    pub via: String,
    /// comment lines written at the top (provenance)
    pub header: Vec<String>,
}

/// Metadata label carrying the planned `metadata_bytes` (txflow reserves 674,
/// 1022 and, for padding, 1023).
pub const METADATA_LABEL: u32 = 1000;

/// A 32-byte CBOR byte string (`0x5820` header), as an inline datum.
fn inline_datum() -> String {
    format!("5820{}", "0".repeat(64))
}

struct Names {
    width: usize,
}

impl Names {
    fn padded(&self, c: char, i: usize) -> String {
        format!("{c}{i:0w$}", w = self.width)
    }
    fn source(&self, i: usize) -> String {
        self.padded('s', i)
    }
    fn tx(&self, i: usize) -> String {
        self.padded('t', i)
    }
    fn cleanup(&self, i: usize) -> String {
        self.padded('c', i)
    }
    fn setup(&self, i: usize) -> String {
        self.padded('u', i)
    }
    fn pool(&self, i: usize) -> String {
        self.padded('r', i)
    }
    fn reference(&self, r: &Ref) -> String {
        match *r {
            Ref::Source(s) => self.source(s),
            Ref::Output(i, j) => format!("{}.{j}", self.tx(i)),
            Ref::SetupOutput(i, j) => format!("{}.{j}", self.setup(i)),
            Ref::CleanupOutput(c) => format!("{}.0", self.cleanup(c)),
            Ref::PoolOutput(p, j) => format!("{}.{j}", self.pool(p)),
        }
    }
}

fn policy_name(p: usize) -> String {
    format!("p{p:02}")
}

fn quoted(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn list(xs: impl IntoIterator<Item = String>) -> String {
    format!("[{}]", xs.into_iter().collect::<Vec<_>>().join(", "))
}

/// Metadata items whose CBOR encoding totals about `n` bytes: 64-byte byte
/// strings (66 bytes encoded, the ledger's per-string maximum) plus one
/// shorter remainder, written in txflow's `0x` hex form.
fn metadata_items(n: i64) -> Vec<String> {
    let full = (n / 66) as usize;
    let rest = (n % 66) as usize;
    let item = |k: usize| format!("0x{}", "a".repeat(2 * k));
    let mut items = vec![item(64); full];
    if rest > 2 {
        items.push(item(rest - 2));
    } else if full == 0 {
        items.push(item(1));
    }
    items
}

pub fn render_spec(rc: &RenderConfig, plan: &Plan) -> String {
    let digits = |n: usize| n.to_string().len();
    let names = Names {
        width: [
            6,
            digits(plan.sources.len()),
            digits(plan.setup.len()),
            digits(plan.pool.len()),
            digits(plan.txs.len()),
            digits(plan.cleanup.len()),
        ]
        .into_iter()
        .max()
        .unwrap_or(6),
    };
    let wallet = &rc.wallet;
    let npol = plan.policy_count;
    let holdings = |hs: &[Holding]| {
        let entries: Vec<String> = hs
            .iter()
            .map(|h| {
                format!(
                    "{}.{}: {}",
                    policy_name(asset_policy(npol, h.asset)),
                    asset_name(h.asset),
                    h.qty
                )
            })
            .collect();
        format!("{{ {} }}", entries.join(", "))
    };
    let mint_field = |hs: &[Holding]| {
        if hs.is_empty() {
            String::new()
        } else {
            format!(", mint: {}", holdings(hs))
        }
    };
    let lovelace = |v: &OutValue| match v {
        OutValue::Explicit(n) => n.to_string(),
        OutValue::Min => "min".into(),
        OutValue::Change => "change".into(),
    };

    let mut out = String::new();
    for l in &rc.header {
        let _ = writeln!(out, "# {l}");
    }
    out.push_str("version: 0\n");
    let _ = writeln!(out, "experiment: {}", quoted(&rc.experiment));
    let _ = writeln!(out, "seed: {}", rc.seed);
    let _ = writeln!(out, "wallets: {{ {wallet}: {{}} }}");
    if !plan.policies.is_empty() {
        out.push_str("policies:\n");
        for &p in &plan.policies {
            let _ = writeln!(out, "  {}: {{ after_slot: {p} }}", policy_name(p));
        }
    }
    out.push_str("sources:\n");
    for (s, v) in plan.sources.iter().enumerate() {
        let _ = writeln!(
            out,
            "  {}: {{ owner: {wallet}, lovelace: {v} }}",
            names.source(s)
        );
    }
    out.push_str("txs:\n");
    for s in &plan.setup {
        let _ = writeln!(
            out,
            "  {}: {{ inputs: [{}]{}, outputs: [{{ to: {wallet}, lovelace: {}, tokens: {} }}, {{ to: {wallet}, lovelace: change }}], labels: [setup] }}",
            names.setup(s.index),
            names.reference(&s.input),
            mint_field(&s.mint),
            lovelace(s.outputs.first().unwrap_or(&OutValue::Min)),
            holdings(&s.mint),
        );
    }
    for p in &plan.pool {
        let outs: String = p
            .outputs
            .iter()
            .map(|o| {
                let script = o.map_or(String::new(), |b| {
                    format!(", reference_script: {{ bytes: {b} }}")
                });
                format!("{{ to: {wallet}, lovelace: min{script} }}, ")
            })
            .collect();
        let _ = writeln!(
            out,
            "  {}: {{ inputs: [{}], outputs: [{outs}{{ to: {wallet}, lovelace: change }}], labels: [setup] }}",
            names.pool(p.index),
            names.reference(&p.input),
        );
    }
    for t in &plan.txs {
        out.push_str(&workload_tx(
            &names,
            wallet,
            t,
            &holdings,
            &mint_field,
            &lovelace,
        ));
    }
    for c in &plan.cleanup {
        let _ = writeln!(
            out,
            "  {}: {{ inputs: {}{}, outputs: [{{ to: {wallet}, lovelace: change }}], labels: [cleanup] }}",
            names.cleanup(c.index),
            list(c.inputs.iter().map(|r| names.reference(r))),
            mint_field(&c.burn),
        );
    }
    out.push_str("schedule:\n  releases:\n");
    let mut release = |name: String, ms: i64| {
        let _ = writeln!(
            out,
            "    - {{ select: {{ names: [{name}] }}, target: {}, via: {}, at: {ms}ms }}",
            rc.target, rc.via
        );
    };
    for s in &plan.setup {
        release(names.setup(s.index), 0);
    }
    for p in &plan.pool {
        release(names.pool(p.index), 0);
    }
    for t in &plan.txs {
        release(names.tx(t.index), plan.setup_lead_ms + t.time_ms);
    }
    for c in &plan.cleanup {
        release(names.cleanup(c.index), c.time_ms);
    }
    out
}

fn workload_tx(
    names: &Names,
    wallet: &str,
    t: &PlannedTx,
    holdings: &dyn Fn(&[Holding]) -> String,
    mint_field: &dyn Fn(&[Holding]) -> String,
    lovelace: &dyn Fn(&OutValue) -> String,
) -> String {
    let outs = t
        .outputs
        .iter()
        .zip(&t.tokens)
        .enumerate()
        .map(|(j, (v, hs))| {
            let mut o = format!("{{ to: {wallet}, lovelace: {}", lovelace(v));
            // the change output lists no tokens: txflow gives it what the others leave
            if !hs.is_empty() && *v != OutValue::Change {
                let _ = write!(o, ", tokens: {}", holdings(hs));
            }
            if j == 0 {
                if let Some(p) = t.pad_bytes {
                    let _ = write!(o, ", pad_bytes: {p}");
                }
            }
            if j < t.inline_datums {
                let _ = write!(o, ", datum: {{ inline: {} }}", quoted(&inline_datum()));
            }
            o.push_str(" }");
            o
        });
    let meta = if t.metadata_bytes > 0 {
        format!(
            ", metadata: {{ {METADATA_LABEL}: {} }}",
            list(metadata_items(t.metadata_bytes).iter().map(|s| quoted(s)))
        )
    } else {
        String::new()
    };
    let validity = if t.row.has_validity_start > 0 {
        ", validity: { from: 0 }"
    } else {
        ""
    };
    let refs: Vec<String> = t
        .ref_scripts
        .iter()
        .map(|(r, _)| r)
        .chain(&t.datum_refs)
        .map(|r| names.reference(r))
        .collect();
    let refs = if refs.is_empty() {
        String::new()
    } else {
        format!(", reference_inputs: {}", list(refs))
    };
    let cost = t.cost.map_or(String::new(), |c| {
        format!(", cost: {{ cpu: {}, mem: {} }}", c.steps, c.mem)
    });
    format!(
        "  {}: {{ inputs: {}{refs}, outputs: {}{}, labels: [workload]{meta}{validity}{cost} }}\n",
        names.tx(t.index),
        list(t.inputs.iter().map(|r| names.reference(r))),
        list(outs),
        mint_field(&t.mint),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn metadata_items_cover_the_size() {
        assert_eq!(metadata_items(1), vec!["0xaa".to_string()]);
        let items = metadata_items(140);
        assert_eq!(items.len(), 3);
        assert_eq!(items[2].len(), 2 + 2 * 6);
    }
}
