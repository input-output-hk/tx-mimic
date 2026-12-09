//! Reading a txflow manifest (txflow's specs/data-model.md § Manifest):
//! built sizes of the workload transactions and, from their CBOR, the bytes
//! that txflow's mandatory attribution adds (design/design-history.md D18).
//!
//! txflow tags every experiment transaction with a CIP-20 message under
//! metadata label 674 (`txflow/1 cli`, the spec hash, the run ID and index).
//! That costs the label's map entry and, when it is a transaction's only
//! auxiliary data, the whole auxiliary-data map plus the 35-byte
//! auxiliary-data hash in the body (key 7 and a 32-byte hash).
//! [`attribution_bytes`] measures exactly what removing it would save. Brian
//! (2026-11-23): the attribution is accepted overhead, so fidelity compares
//! sizes without it.

use std::collections::HashMap;

use serde::Deserialize;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BuiltTx {
    pub size: i64,
    /// bytes the transaction would lose without txflow's attribution
    pub attribution: i64,
}

#[derive(Deserialize)]
struct ManifestTx {
    name: String,
    kind: String,
    size: i64,
    cbor_hex: String,
}

#[derive(Deserialize)]
struct Manifest {
    txs: Vec<ManifestTx>,
}

/// Workload transactions (names `t<index>`) of a manifest, by workload index.
pub fn read_manifest(path: &std::path::Path) -> Result<HashMap<usize, BuiltTx>, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let m: Manifest =
        serde_json::from_str(&text).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut out = HashMap::new();
    for t in m.txs {
        if t.kind != "experiment" {
            continue;
        }
        let Some(digits) = t.name.strip_prefix('t') else {
            continue;
        };
        if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let bytes =
            hex::decode(&t.cbor_hex).map_err(|e| format!("{}: bad cbor_hex: {e}", t.name))?;
        let attribution = attribution_bytes(&bytes).map_err(|e| format!("{}: {e}", t.name))?;
        let index = digits.parse().map_err(|e| format!("{}: {e}", t.name))?;
        out.insert(
            index,
            BuiltTx {
                size: t.size,
                attribution,
            },
        );
    }
    Ok(out)
}

/// Bytes txflow's label-674 attribution adds to a serialized transaction
/// `[body, witnesses, auxiliary data]` (Dijkstra) or `[body, witnesses,
/// is_valid, auxiliary data]` (Conway): its map entry, or — when it is the
/// only metadata — the whole auxiliary-data map (which would otherwise be
/// `null`, one byte) plus the body's 35-byte auxiliary-data hash entry.
pub fn attribution_bytes(b: &[u8]) -> Result<i64, String> {
    let (mt, fields, i0) = header(b, 0)?;
    if mt != 4 || !(3..=4).contains(&fields) {
        return Err("transaction is not a 3- or 4-element array".into());
    }
    let body_end = skip(b, i0)?;
    let mut wit_end = skip(b, body_end)?;
    if fields == 4 {
        // Conway's is_valid flag sits between the witnesses and the auxiliary data.
        wit_end = skip(b, wit_end)?;
    }
    if b.get(wit_end).copied().unwrap_or(0) == 0xf6 {
        return Ok(0);
    }
    let (mt, entries, mut j) = header(b, wit_end)?;
    if mt != 5 {
        return Err("auxiliary data is not a metadata map".into());
    }
    let (mut att, mut others) = (0i64, 0usize);
    for _ in 0..entries {
        let (_, key, _) = header(b, j)?;
        let after_key = skip(b, j)?;
        let after_val = skip(b, after_key)?;
        if key == 674 {
            att = (after_val - j) as i64;
        } else {
            others += 1;
        }
        j = after_val;
    }
    Ok(if others == 0 && att > 0 {
        (b.len() - wit_end) as i64 - 1 + 35
    } else {
        att
    })
}

/// Major type, argument and offset after a CBOR item's header.
fn header(b: &[u8], i: usize) -> Result<(u8, u64, usize), String> {
    let ib = *b.get(i).ok_or("truncated CBOR")?;
    let mt = ib >> 5;
    let ai = (ib & 31) as usize;
    match ai {
        0..=23 => Ok((mt, ai as u64, i + 1)),
        24..=27 => {
            let n = 1usize << (ai - 24);
            let bytes = b.get(i + 1..i + 1 + n).ok_or("truncated CBOR")?;
            let v = bytes.iter().fold(0u64, |acc, &w| acc * 256 + w as u64);
            Ok((mt, v, i + 1 + n))
        }
        _ => Err("indefinite-length CBOR not supported".into()),
    }
}

/// Offset just after the CBOR item starting at `i`.
fn skip(b: &[u8], i: usize) -> Result<usize, String> {
    let (mt, v, j) = header(b, i)?;
    match mt {
        2 | 3 => Ok(j + v as usize),
        4 => (0..v).try_fold(j, |k, _| skip(b, k)),
        5 => (0..2 * v).try_fold(j, |k, _| skip(b, k)),
        6 => skip(b, j),
        _ => Ok(j),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conway_is_valid_flag_is_skipped() {
        // [{}, {}, true, {674: "x"}]: as the Dijkstra form, after the flag.
        let tx = [0x84, 0xa0, 0xa0, 0xf5, 0xa1, 0x19, 0x02, 0xa2, 0x61, b'x'];
        assert_eq!(attribution_bytes(&tx).unwrap(), 6 - 1 + 35);
        // [{}, {}, true, null]: no auxiliary data.
        assert_eq!(
            attribution_bytes(&[0x84, 0xa0, 0xa0, 0xf5, 0xf6]).unwrap(),
            0
        );
    }

    #[test]
    fn attribution_alone_counts_the_whole_map_and_the_hash() {
        // [{}, {}, {674: "x"}]: the map is 1 + 3 + 2 bytes; without it, null.
        let tx = [0x83, 0xa0, 0xa0, 0xa1, 0x19, 0x02, 0xa2, 0x61, b'x'];
        assert_eq!(attribution_bytes(&tx).unwrap(), 6 - 1 + 35);
        // with another label, only its entry: key (3 bytes) and value (2)
        let tx = [
            0x83, 0xa0, 0xa0, 0xa2, 0x19, 0x02, 0xa2, 0x61, b'x', 0x01, 0x00,
        ];
        assert_eq!(attribution_bytes(&tx).unwrap(), 5);
        // no auxiliary data
        assert_eq!(attribution_bytes(&[0x83, 0xa0, 0xa0, 0xf6]).unwrap(), 0);
    }
}
