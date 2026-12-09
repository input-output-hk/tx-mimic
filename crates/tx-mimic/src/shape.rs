//! The transaction-shape table (design/design-history.md D6, D12; schema version 2).
//!
//! One row per transaction shape, integer columns in native units, sampled
//! whole (rows, not marginals) with probability proportional to `weight`.
//! Column definitions are in the header of `sql/tx_shape.sql.in`.
//!
//! To make hand-written tables easy, only `size_bytes`, `n_inputs` and
//! `n_outputs` are required: other integer columns default to 0, `weight` to 1
//! and `tx_hash` to empty. Blank lines and lines starting with `#` are
//! ignored. An unknown column is an error, so a misspelled column name cannot
//! be silently dropped. The file may be gzip-compressed.

use std::io::Read;

use crate::random::Gen;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShapeRow {
    pub tx_hash: String,
    pub epoch_no: i64,
    pub size_bytes: i64,
    pub inputs: i64,
    pub outputs: i64,
    pub outputs_with_assets: i64,
    pub asset_entries: i64,
    pub outputs_inline_datum: i64,
    pub outputs_script_address: i64,
    pub metadata_bytes: i64,
    pub has_validity_start: i64,
    pub script_inputs: i64,
    pub exunits_mem: i64,
    pub exunits_steps: i64,
    pub ref_scripts: i64,
    pub ref_script_bytes: i64,
    pub ref_inputs_datum_only: i64,
    pub mint_entries: i64,
    pub witness_script_bytes: i64,
    pub weight: i64,
}

impl Default for ShapeRow {
    /// A one-input, one-output row of weight 1 with every other column 0.
    fn default() -> Self {
        ShapeRow {
            tx_hash: String::new(),
            epoch_no: 0,
            size_bytes: 0,
            inputs: 1,
            outputs: 1,
            outputs_with_assets: 0,
            asset_entries: 0,
            outputs_inline_datum: 0,
            outputs_script_address: 0,
            metadata_bytes: 0,
            has_validity_start: 0,
            script_inputs: 0,
            exunits_mem: 0,
            exunits_steps: 0,
            ref_scripts: 0,
            ref_script_bytes: 0,
            ref_inputs_datum_only: 0,
            mint_entries: 0,
            witness_script_bytes: 0,
            weight: 1,
        }
    }
}

/// The integer columns, in the table's documented order.
pub const INT_COLUMNS: [&str; 19] = [
    "epoch_no",
    "size_bytes",
    "n_inputs",
    "n_outputs",
    "n_outputs_with_assets",
    "n_asset_entries",
    "n_outputs_inline_datum",
    "n_outputs_script_address",
    "metadata_bytes",
    "has_validity_start",
    "n_script_inputs",
    "exunits_mem",
    "exunits_steps",
    "n_ref_scripts",
    "ref_script_bytes",
    "n_reference_inputs_datum_only",
    "n_mint_entries",
    "witness_script_bytes",
    "weight",
];

const REQUIRED_COLUMNS: [&str; 3] = ["size_bytes", "n_inputs", "n_outputs"];

impl ShapeRow {
    fn set(&mut self, name: &str, v: i64) {
        let slot = match name {
            "epoch_no" => &mut self.epoch_no,
            "size_bytes" => &mut self.size_bytes,
            "n_inputs" => &mut self.inputs,
            "n_outputs" => &mut self.outputs,
            "n_outputs_with_assets" => &mut self.outputs_with_assets,
            "n_asset_entries" => &mut self.asset_entries,
            "n_outputs_inline_datum" => &mut self.outputs_inline_datum,
            "n_outputs_script_address" => &mut self.outputs_script_address,
            "metadata_bytes" => &mut self.metadata_bytes,
            "has_validity_start" => &mut self.has_validity_start,
            "n_script_inputs" => &mut self.script_inputs,
            "exunits_mem" => &mut self.exunits_mem,
            "exunits_steps" => &mut self.exunits_steps,
            "n_ref_scripts" => &mut self.ref_scripts,
            "ref_script_bytes" => &mut self.ref_script_bytes,
            "n_reference_inputs_datum_only" => &mut self.ref_inputs_datum_only,
            "n_mint_entries" => &mut self.mint_entries,
            "witness_script_bytes" => &mut self.witness_script_bytes,
            "weight" => &mut self.weight,
            _ => unreachable!("column names are checked against INT_COLUMNS"),
        };
        *slot = v;
    }
}

pub struct ShapeTable {
    rows: Vec<ShapeRow>,
    cumulative: Vec<f64>,
}

impl ShapeTable {
    /// Validate rows and build the sampling table.
    pub fn new(rows: Vec<ShapeRow>) -> Result<ShapeTable, String> {
        if rows.is_empty() {
            return Err("shape table has no rows".into());
        }
        for (i, r) in rows.iter().enumerate() {
            validate_row(i + 1, r)?;
        }
        let mut acc = 0.0;
        let cumulative: Vec<f64> = rows
            .iter()
            .map(|r| {
                acc += r.weight as f64;
                acc
            })
            .collect();
        if acc <= 0.0 {
            return Err("shape table weights sum to zero".into());
        }
        Ok(ShapeTable { rows, cumulative })
    }

    pub fn rows(&self) -> &[ShapeRow] {
        &self.rows
    }

    pub fn total_weight(&self) -> f64 {
        *self.cumulative.last().expect("a table has rows")
    }

    /// Weighted mean of a column over the table.
    pub fn weighted_mean(&self, f: impl Fn(&ShapeRow) -> i64) -> f64 {
        self.rows
            .iter()
            .map(|r| f(r) as f64 * r.weight as f64)
            .sum::<f64>()
            / self.total_weight()
    }

    /// Parse a (possibly gzip-compressed) TSV shape table.
    pub fn parse(raw: &[u8]) -> Result<ShapeTable, String> {
        let bytes = if raw.starts_with(&[0x1f, 0x8b]) {
            let mut out = Vec::new();
            flate2::read::MultiGzDecoder::new(raw)
                .read_to_end(&mut out)
                .map_err(|e| format!("gzip: {e}"))?;
            out
        } else {
            raw.to_vec()
        };
        let text = String::from_utf8(bytes).map_err(|_| "shape table is not UTF-8".to_string())?;
        let mut lines = text
            .lines()
            .enumerate()
            .map(|(n, l)| (n + 1, l.strip_suffix('\r').unwrap_or(l)))
            .filter(|(_, l)| !l.is_empty() && !l.starts_with('#'));
        let (_, header) = lines.next().ok_or("shape table is empty")?;
        let names: Vec<&str> = header.split('\t').collect();
        for c in &names {
            if *c != "tx_hash" && !INT_COLUMNS.contains(c) {
                return Err(format!("unknown column {c:?}"));
            }
        }
        for c in REQUIRED_COLUMNS {
            if !names.contains(&c) {
                return Err(format!("missing required column {c:?}"));
            }
        }
        let mut seen = std::collections::BTreeSet::new();
        if !names.iter().all(|c| seen.insert(*c)) {
            return Err("duplicate column in header".into());
        }
        let mut rows = Vec::new();
        for (n, line) in lines {
            rows.push(parse_row(&names, n, line)?);
        }
        ShapeTable::new(rows)
    }

    pub fn read(path: &std::path::Path) -> Result<ShapeTable, String> {
        let raw = std::fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
        ShapeTable::parse(&raw).map_err(|e| format!("{}: {e}", path.display()))
    }

    /// Draw `n` rows independently, each with probability proportional to its
    /// weight.
    pub fn sample(&self, n: usize, g: &mut Gen) -> Vec<ShapeRow> {
        let total = self.total_weight();
        (0..n)
            .map(|_| {
                let x = g.uniform01() * total;
                // the first row whose cumulative weight exceeds x (zero-weight
                // rows are never chosen)
                let i = self.cumulative.partition_point(|&c| c <= x);
                self.rows[i.min(self.rows.len() - 1)].clone()
            })
            .collect()
    }
}

fn validate_row(i: usize, r: &ShapeRow) -> Result<(), String> {
    let checks = [
        (r.inputs >= 1, "n_inputs must be at least 1"),
        (r.outputs >= 1, "n_outputs must be at least 1"),
        (
            r.script_inputs <= r.inputs,
            "n_script_inputs exceeds n_inputs",
        ),
        (
            r.outputs_with_assets <= r.outputs,
            "n_outputs_with_assets exceeds n_outputs",
        ),
        (
            r.outputs_inline_datum <= r.outputs,
            "n_outputs_inline_datum exceeds n_outputs",
        ),
        (
            r.outputs_script_address <= r.outputs,
            "n_outputs_script_address exceeds n_outputs",
        ),
        (
            r.has_validity_start <= 1,
            "has_validity_start must be 0 or 1",
        ),
    ];
    match checks.iter().find(|(ok, _)| !ok) {
        Some((_, msg)) => Err(format!("row {i}: {msg}")),
        None => Ok(()),
    }
}

fn parse_row(names: &[&str], n: usize, line: &str) -> Result<ShapeRow, String> {
    let fields: Vec<&str> = line.split('\t').collect();
    if fields.len() != names.len() {
        return Err(format!(
            "line {n}: expected {} fields, found {}",
            names.len(),
            fields.len()
        ));
    }
    let mut row = ShapeRow::default();
    for (name, v) in names.iter().zip(fields) {
        if *name == "tx_hash" {
            row.tx_hash = v.to_string();
            continue;
        }
        let parsed = if v.bytes().all(|b| b.is_ascii_digit()) && !v.is_empty() {
            v.parse::<i64>().ok()
        } else {
            None
        };
        match parsed {
            Some(x) => row.set(name, x),
            None => {
                return Err(format!(
                    "line {n}: column {name:?}: not a non-negative integer: {v:?}"
                ))
            }
        }
    }
    Ok(row)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_the_proof_of_concept_extract() {
        let t = ShapeTable::read(std::path::Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../data/poc/tx_shape.tsv.gz"
        )))
        .unwrap();
        assert_eq!(t.rows().len(), 5000);
    }

    #[test]
    fn hand_written_table_with_required_columns_only() {
        let t = ShapeTable::parse(b"# hand-written\nsize_bytes\tn_inputs\tn_outputs\n300\t1\t2\n")
            .unwrap();
        assert_eq!(t.rows()[0].outputs, 2);
        assert_eq!(t.rows()[0].weight, 1);
    }

    #[test]
    fn rejects_an_unknown_column() {
        assert!(ShapeTable::parse(b"size_bytes\tn_inputs\tn_outputz\n300\t1\t2\n").is_err());
    }

    #[test]
    fn never_samples_a_zero_weight_row() {
        let t = ShapeTable::new(vec![
            ShapeRow {
                outputs: 1,
                weight: 0,
                ..Default::default()
            },
            ShapeRow {
                outputs: 2,
                weight: 1,
                ..Default::default()
            },
        ])
        .unwrap();
        assert!(t
            .sample(1000, &mut Gen::new(7))
            .iter()
            .all(|r| r.outputs == 2));
    }
}
