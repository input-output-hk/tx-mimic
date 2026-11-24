//! Spike 2 (design-history D23): observation over N2C on a Leios-prototype node,
//! and submission throughput across connections. Read-only apart from `bench`,
//! which resubmits transactions that are already on chain (rejected, no cost).
//!
//! Usage: observe SOCKET MAGIC MODE ARGS...
//!   era                          current era index (HardForkQuery GetCurrentEra)
//!   utxo FILE N                  GetUTxOByTxIn for the first N `txid#ix` lines of FILE,
//!                                with the input set tagged 258 and untagged
//!   hastx TXID                   LocalTxMonitor HasTx with three id encodings
//!   follow SECONDS TXID...       poll mempool (HasTx) and UTxO (txid#0) every 500 ms,
//!                                printing when each changes
//!   bench CONNS ERA TX_FILE...   resubmit TX_FILEs round-robin over CONNS connections
//!   mempool SECONDS EVERY MANIFEST...  census of the mempool: ours (in a manifest),
//!                                exactly 1,300 bytes, or other

use std::time::{Duration, Instant};

use pallas_codec::minicbor::{self, decode, encode, Decoder, Encoder};
use pallas_codec::utils::AnyCbor;
use pallas_network::miniprotocols::handshake::{self, n2c, Confirmation};
use pallas_network::miniprotocols::localstate::{self, queries_v16};
use pallas_network::miniprotocols::localtxsubmission::{EraTx, GenericClient, Response};
use pallas_network::miniprotocols::{
    PROTOCOL_N2C_HANDSHAKE, PROTOCOL_N2C_STATE_QUERY, PROTOCOL_N2C_TX_MONITOR, PROTOCOL_N2C_TX_SUBMISSION,
};
use pallas_network::multiplexer::{AgentChannel, Bearer, ChannelBuffer, Plexer, RunningPlexer};

const DIJKSTRA: u64 = 7;

struct Conn {
    _plexer: RunningPlexer,
    sq: Option<AgentChannel>,
    mo: Option<AgentChannel>,
    tx: Option<AgentChannel>,
}

async fn connect(socket: &str, magic: u64) -> Conn {
    let bearer = Bearer::connect_unix(socket).await.expect("connect");
    let mut plexer = Plexer::new(bearer);
    let hs = plexer.subscribe_client(PROTOCOL_N2C_HANDSHAKE);
    let sq = plexer.subscribe_client(PROTOCOL_N2C_STATE_QUERY);
    let mo = plexer.subscribe_client(PROTOCOL_N2C_TX_MONITOR);
    let tx = plexer.subscribe_client(PROTOCOL_N2C_TX_SUBMISSION);
    let running = plexer.spawn();
    let mut hsc = handshake::N2CClient::new(hs);
    match hsc.handshake(n2c::VersionTable::v10_and_above(magic)).await.expect("handshake") {
        Confirmation::Accepted(..) => {}
        other => panic!("handshake: {other:?}"),
    }
    Conn { _plexer: running, sq: Some(sq), mo: Some(mo), tx: Some(tx) }
}

/// `txid#ix` → (32 bytes, ix)
fn parse_txin(s: &str) -> (Vec<u8>, u64) {
    let (h, i) = s.trim().split_once('#').expect("txid#ix");
    (hex::decode(h).expect("hex txid"), i.parse().expect("index"))
}

/// [0, [0, [7, [15, set]]]]: LedgerQuery (BlockQuery (era 7, GetUTxOByTxIn set)).
fn utxo_query(txins: &[(Vec<u8>, u64)], tagged: bool) -> AnyCbor {
    let mut e = Encoder::new(Vec::new());
    e.array(2).unwrap().u16(0).unwrap();
    e.array(2).unwrap().u16(0).unwrap();
    e.array(2).unwrap().u64(DIJKSTRA).unwrap();
    e.array(2).unwrap().u16(15).unwrap();
    if tagged {
        e.tag(minicbor::data::Tag::new(258)).unwrap();
    }
    e.array(txins.len() as u64).unwrap();
    for (h, i) in txins {
        e.array(2).unwrap().bytes(h).unwrap().u64(*i).unwrap();
    }
    AnyCbor::from_raw_bytes(e.into_writer())
}

/// The keys of the UTxO map in a QueryIfCurrent result ([map] when the era matches).
fn utxo_keys(raw: &[u8]) -> Result<Vec<String>, String> {
    let mut d = Decoder::new(raw);
    let n = d.array().map_err(|e| e.to_string())?;
    if n != Some(1) {
        return Err(format!("era mismatch or unexpected shape: {}", hex::encode(&raw[..raw.len().min(80)])));
    }
    let m = d.map().map_err(|e| e.to_string())?.ok_or("indefinite map")?;
    let mut keys = Vec::new();
    for _ in 0..m {
        d.array().map_err(|e| e.to_string())?;
        let h = d.bytes().map_err(|e| e.to_string())?.to_vec();
        let i = d.u64().map_err(|e| e.to_string())?;
        keys.push(format!("{}#{}", hex::encode(h), i));
        d.skip().map_err(|e| e.to_string())?;
    }
    Ok(keys)
}

async fn query_utxo(sq: &mut localstate::Client, txins: &[(Vec<u8>, u64)], tagged: bool) -> Result<Vec<String>, String> {
    sq.acquire(None).await.map_err(|e| format!("acquire: {e:?}"))?;
    let r = sq.query_any(utxo_query(txins, tagged)).await.map_err(|e| format!("query: {e:?}"));
    sq.send_release().await.map_err(|e| format!("release: {e:?}"))?;
    utxo_keys(r?.raw_bytes())
}

/// LocalTxMonitor messages, encoded by hand to try id encodings.
enum Mon {
    Acquire,
    Acquired,
    Release,
    HasTx(Vec<u8>),
    ReplyHasTx(bool),
    NextTx,
    ReplyNextTx(Option<Vec<u8>>),
    Sizes,
    /// [capacity_in_bytes, size_in_bytes, number_of_txs, ...] as plain integers
    ReplySizes(Vec<u64>),
}

impl minicbor::Encode<()> for Mon {
    fn encode<W: encode::Write>(&self, e: &mut Encoder<W>, _: &mut ()) -> Result<(), encode::Error<W::Error>> {
        match self {
            Mon::Acquire => {
                e.array(1)?.u16(1)?;
            }
            Mon::Release => {
                e.array(1)?.u16(3)?;
            }
            Mon::NextTx => {
                e.array(1)?.u16(5)?;
            }
            Mon::Sizes => {
                e.array(1)?.u16(9)?;
            }
            Mon::HasTx(raw) => {
                e.array(2)?.u16(7)?;
                e.writer_mut().write_all(raw).map_err(encode::Error::write)?;
            }
            _ => unreachable!(),
        }
        Ok(())
    }
}

impl<'b> minicbor::Decode<'b, ()> for Mon {
    fn decode(d: &mut Decoder<'b>, _: &mut ()) -> Result<Self, decode::Error> {
        d.array()?;
        match d.u16()? {
            2 => {
                d.u64()?;
                Ok(Mon::Acquired)
            }
            8 => Ok(Mon::ReplyHasTx(d.bool()?)),
            10 => {
                // [10, [capacity, size, count]]; newer nodes may add fields, kept if integers.
                let n = d.array()?.unwrap_or(0);
                let mut v = Vec::new();
                for _ in 0..n {
                    match d.datatype()? {
                        minicbor::data::Type::U8 | minicbor::data::Type::U16 | minicbor::data::Type::U32 | minicbor::data::Type::U64 => v.push(d.u64()?),
                        _ => d.skip()?,
                    }
                }
                Ok(Mon::ReplySizes(v))
            }
            6 => {
                if d.position() >= d.input().len() || d.datatype()? == minicbor::data::Type::Break {
                    return Ok(Mon::ReplyNextTx(None));
                }
                // [6] (empty) or [6, [era, #6.24(bytes)]]
                let s = d.position();
                d.skip()?;
                Ok(Mon::ReplyNextTx(Some(d.input()[s..d.position()].to_vec())))
            }
            t => Err(decode::Error::message(format!("unexpected tx-monitor message {t}"))),
        }
    }
}

#[derive(Clone, Copy)]
enum IdEnc {
    EraWrapped,
    Bytes,
    Text,
}

fn tx_id_cbor(id: &[u8], enc: IdEnc) -> Vec<u8> {
    let mut e = Encoder::new(Vec::new());
    match enc {
        IdEnc::EraWrapped => {
            e.array(2).unwrap().u64(DIJKSTRA).unwrap().bytes(id).unwrap();
        }
        IdEnc::Bytes => {
            e.bytes(id).unwrap();
        }
        IdEnc::Text => {
            e.str(&hex::encode(id)).unwrap();
        }
    }
    e.into_writer()
}

async fn has_tx(mo: &mut ChannelBuffer, id: &[u8], enc: IdEnc) -> Result<bool, String> {
    mo.send_msg_chunks(&Mon::Acquire).await.map_err(|e| format!("{e:?}"))?;
    match mo.recv_full_msg::<Mon>().await.map_err(|e| format!("{e:?}"))? {
        Mon::Acquired => {}
        _ => return Err("no Acquired".into()),
    }
    mo.send_msg_chunks(&Mon::HasTx(tx_id_cbor(id, enc))).await.map_err(|e| format!("{e:?}"))?;
    let r = match tokio::time::timeout(Duration::from_secs(5), mo.recv_full_msg::<Mon>()).await {
        Ok(Ok(Mon::ReplyHasTx(b))) => Ok(b),
        Ok(Ok(_)) => Err("unexpected reply".into()),
        Ok(Err(e)) => Err(format!("{e:?}")),
        Err(_) => Err("timeout (node probably closed the connection)".into()),
    };
    if r.is_ok() {
        mo.send_msg_chunks(&Mon::Release).await.map_err(|e| format!("{e:?}"))?;
    }
    r
}

#[derive(Debug)]
struct RawReject(Vec<u8>);
impl<'b, C> minicbor::Decode<'b, C> for RawReject {
    fn decode(d: &mut Decoder<'b>, _: &mut C) -> Result<Self, decode::Error> {
        let s = d.position();
        d.skip()?;
        Ok(RawReject(d.input()[s..d.position()].to_vec()))
    }
}
impl<C> minicbor::Encode<C> for RawReject {
    fn encode<W: encode::Write>(&self, e: &mut Encoder<W>, _: &mut C) -> Result<(), encode::Error<W::Error>> {
        e.writer_mut().write_all(&self.0).map_err(encode::Error::write)?;
        Ok(())
    }
}
impl From<String> for RawReject {
    fn from(s: String) -> Self {
        RawReject(s.into_bytes())
    }
}

fn read_tx(path: &str) -> Vec<u8> {
    let text = std::fs::read_to_string(path).expect("read tx file");
    let h = match serde_json::from_str::<serde_json::Value>(&text) {
        Ok(v) => v["cborHex"].as_str().expect("cborHex").to_string(),
        Err(_) => text.trim().to_string(),
    };
    hex::decode(h).expect("hex")
}

/// A mempool entry is era-wrapped: [era, #6.24(bytes)]; return the transaction CBOR.
fn unwrap_era_tx(raw: &[u8]) -> Vec<u8> {
    let mut d = Decoder::new(raw);
    if let Ok(Some(2)) = d.array() {
        if d.u64().is_ok() {
            if let Ok(t) = d.tag() {
                if t.as_u64() == 24 {
                    if let Ok(b) = d.bytes() {
                        return b.to_vec();
                    }
                }
            }
        }
    }
    raw.to_vec()
}

/// Transaction id: blake2b-256 of the body, the transaction's first element.
fn tx_id(tx: &[u8]) -> String {
    let mut d = Decoder::new(tx);
    d.array().expect("tx array");
    let s = d.position();
    d.skip().expect("body");
    hex::encode(pallas_crypto::hash::Hasher::<256>::hash(&tx[s..d.position()]).as_ref())
}

fn pct(v: &mut [f64], p: f64) -> f64 {
    v.sort_by(|a, b| a.partial_cmp(b).unwrap());
    v[((v.len() - 1) as f64 * p).round() as usize]
}

#[tokio::main]
async fn main() {
    let a: Vec<String> = std::env::args().collect();
    let (socket, magic, mode) = (a[1].clone(), a[2].parse::<u64>().unwrap(), a[3].as_str());
    match mode {
        "era" => {
            let mut c = connect(&socket, magic).await;
            let mut sq = localstate::Client::new(c.sq.take().unwrap());
            sq.acquire(None).await.unwrap();
            println!("current era index: {}", queries_v16::get_current_era(&mut sq).await.unwrap());
        }
        "utxo" => {
            let lines: Vec<String> = std::fs::read_to_string(&a[4]).unwrap().lines().map(String::from).collect();
            let n: usize = a[5].parse().unwrap();
            let txins: Vec<_> = lines.iter().take(n).map(|s| parse_txin(s)).collect();
            for tagged in [true, false] {
                let mut c = connect(&socket, magic).await;
                let mut sq = localstate::Client::new(c.sq.take().unwrap());
                let mut times = Vec::new();
                let mut last = Ok(vec![]);
                for _ in 0..5 {
                    let t = Instant::now();
                    last = query_utxo(&mut sq, &txins, tagged).await;
                    times.push(t.elapsed().as_secs_f64() * 1e3);
                    if last.is_err() {
                        break;
                    }
                }
                match last {
                    Ok(k) => println!(
                        "utxo {} inputs, set {}: {} unspent; ms per query (acquire+query+release) median {:.1}, max {:.1}",
                        txins.len(), if tagged { "tagged 258" } else { "untagged" }, k.len(), pct(&mut times.clone(), 0.5), pct(&mut times, 1.0)
                    ),
                    Err(e) => println!("utxo {} inputs, set {}: error {e}", txins.len(), if tagged { "tagged 258" } else { "untagged" }),
                }
            }
        }
        "hastx" => {
            let id = hex::decode(&a[4]).unwrap();
            for (name, enc) in [("era-wrapped [7, bytes]", IdEnc::EraWrapped), ("bare bytes", IdEnc::Bytes), ("hex text (pallas)", IdEnc::Text)] {
                let mut c = connect(&socket, magic).await;
                let mut mo = ChannelBuffer::new(c.mo.take().unwrap());
                let t = Instant::now();
                let r = has_tx(&mut mo, &id, enc).await;
                println!("HasTx, id as {name}: {r:?} in {:?}", t.elapsed());
            }
        }
        "follow" => {
            let secs: u64 = a[4].parse().unwrap();
            let ids: Vec<Vec<u8>> = a[5..].iter().map(|h| hex::decode(h).unwrap()).collect();
            let mut c = connect(&socket, magic).await;
            let mut sq = localstate::Client::new(c.sq.take().unwrap());
            let mut mo = ChannelBuffer::new(c.mo.take().unwrap());
            let t0 = Instant::now();
            let mut state: Vec<(Option<bool>, Option<bool>)> = vec![(None, None); ids.len()];
            while t0.elapsed() < Duration::from_secs(secs) {
                let tick = Instant::now();
                let outs: Vec<_> = ids.iter().map(|id| (id.clone(), 0u64)).collect();
                let unspent = query_utxo(&mut sq, &outs, true).await.unwrap();
                for (k, id) in ids.iter().enumerate() {
                    let inm = has_tx(&mut mo, id, IdEnc::EraWrapped).await.unwrap();
                    let onc = unspent.contains(&format!("{}#0", hex::encode(id)));
                    if state[k] != (Some(inm), Some(onc)) {
                        println!("{:8.1} s  {}…  mempool {:5}  utxo#0 {:5}", t0.elapsed().as_secs_f64(), &hex::encode(id)[..12], inm, onc);
                        state[k] = (Some(inm), Some(onc));
                    }
                }
                if state.iter().all(|s| s == &(Some(false), Some(true))) {
                    println!("{:8.1} s  all on chain and out of the mempool", t0.elapsed().as_secs_f64());
                    break;
                }
                tokio::time::sleep(Duration::from_millis(500).saturating_sub(tick.elapsed())).await;
            }
        }
        "bench" => {
            let conns: usize = a[4].parse().unwrap();
            assert!((1..=8).contains(&conns), "at most 8 connections to a node (AGENTS.md)");
            let era: u16 = a[5].parse().unwrap();
            let txs: Vec<Vec<u8>> = a[6..].iter().map(|p| read_tx(p)).collect();
            let mut handles = Vec::new();
            let t0 = Instant::now();
            for c in 0..conns {
                let mine: Vec<Vec<u8>> = txs.iter().skip(c).step_by(conns).cloned().collect();
                let (socket, magic) = (socket.clone(), magic);
                handles.push(tokio::spawn(async move {
                    let mut conn = connect(&socket, magic).await;
                    let mut sub: GenericClient<EraTx, RawReject> = GenericClient::new(conn.tx.take().unwrap());
                    let mut lat = Vec::new();
                    let (mut acc, mut rej) = (0, 0);
                    for tx in mine {
                        let t = Instant::now();
                        match sub.submit_tx(EraTx(era, tx)).await.expect("submit") {
                            Response::Accepted => acc += 1,
                            Response::Rejected(_) => rej += 1,
                        }
                        lat.push(t.elapsed().as_secs_f64() * 1e3);
                    }
                    (lat, acc, rej)
                }));
            }
            let mut lat = Vec::new();
            let (mut acc, mut rej) = (0, 0);
            for h in handles {
                let (l, x, y) = h.await.unwrap();
                lat.extend(l);
                acc += x;
                rej += y;
            }
            let wall = t0.elapsed().as_secs_f64();
            println!(
                "bench {conns} connections: {} submissions ({acc} accepted, {rej} rejected) in {wall:.2} s = {:.1}/s; latency ms p50 {:.1}, p90 {:.1}, max {:.1} (wall includes handshakes)",
                lat.len(), lat.len() as f64 / wall, pct(&mut lat.clone(), 0.5), pct(&mut lat.clone(), 0.9), pct(&mut lat, 1.0)
            );
        }
        "mempool" => {
            // mempool SECONDS INTERVAL_S MANIFEST...: census of the node's mempool.
            let secs: u64 = a[4].parse().unwrap();
            let every: u64 = a[5].parse().unwrap();
            let mut ours = std::collections::HashSet::new();
            for m in &a[6..] {
                let v: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(m).unwrap()).unwrap();
                for t in v["txs"].as_array().unwrap() {
                    ours.insert(t["tx_id"].as_str().unwrap().to_string());
                }
            }
            let mut c = connect(&socket, magic).await;
            let mut mo = ChannelBuffer::new(c.mo.take().unwrap());
            let mut seen: std::collections::HashMap<String, (usize, &'static str)> = Default::default();
            let t0 = Instant::now();
            while t0.elapsed() < Duration::from_secs(secs) {
                mo.send_msg_chunks(&Mon::Acquire).await.unwrap();
                let _ = mo.recv_full_msg::<Mon>().await.unwrap();
                let (mut n, mut no, mut nj, mut nx, mut bytes) = (0, 0, 0, 0, 0usize);
                loop {
                    mo.send_msg_chunks(&Mon::NextTx).await.unwrap();
                    match mo.recv_full_msg::<Mon>().await.unwrap() {
                        Mon::ReplyNextTx(Some(raw)) => {
                            let tx = unwrap_era_tx(&raw);
                            let id = tx_id(&tx);
                            let class = if ours.contains(&id) { "ours" } else if tx.len() == 1300 { "1300-byte" } else { "other" };
                            match class { "ours" => no += 1, "1300-byte" => nj += 1, _ => nx += 1 }
                            n += 1;
                            bytes += tx.len();
                            seen.insert(id, (tx.len(), class));
                        }
                        Mon::ReplyNextTx(None) => break,
                        _ => panic!("unexpected reply"),
                    }
                }
                mo.send_msg_chunks(&Mon::Release).await.unwrap();
                println!("{:6.0} s  mempool {n:5} txs {bytes:8} bytes: ours {no}, 1300-byte {nj}, other {nx}", t0.elapsed().as_secs_f64());
                tokio::time::sleep(Duration::from_secs(every)).await;
            }
            let mut by: std::collections::BTreeMap<&str, (usize, usize)> = Default::default();
            let mut other_sizes: std::collections::BTreeMap<usize, usize> = Default::default();
            for (len, class) in seen.values() {
                let e = by.entry(class).or_default();
                e.0 += 1;
                e.1 += len;
                if *class == "other" {
                    *other_sizes.entry(*len).or_default() += 1;
                }
            }
            println!("distinct transactions seen: {}", seen.len());
            for (class, (k, b)) in &by {
                println!("  {class:10} {k:6} txs  {b:9} bytes");
            }
            let mut os: Vec<_> = other_sizes.into_iter().collect();
            os.sort_by(|x, y| y.1.cmp(&x.1));
            println!("  other, most common sizes (bytes: count): {:?}", &os[..os.len().min(15)]);
        }
        "sizes" => {
            // sizes SECONDS INTERVAL_MS: mempool capacity, bytes and count, one line per poll
            // (UTC ms since the epoch, then the reply's integers), for joining with a submission log.
            let secs: u64 = a[4].parse().unwrap();
            let every: u64 = a[5].parse().unwrap();
            let mut c = connect(&socket, magic).await;
            let mut mo = ChannelBuffer::new(c.mo.take().unwrap());
            println!("utc_ms\tcapacity_bytes\tsize_bytes\tn_txs");
            let t0 = Instant::now();
            while t0.elapsed() < Duration::from_secs(secs) {
                mo.send_msg_chunks(&Mon::Acquire).await.unwrap();
                let _ = mo.recv_full_msg::<Mon>().await.unwrap();
                mo.send_msg_chunks(&Mon::Sizes).await.unwrap();
                let v = match mo.recv_full_msg::<Mon>().await.unwrap() {
                    Mon::ReplySizes(v) => v,
                    _ => panic!("unexpected reply"),
                };
                mo.send_msg_chunks(&Mon::Release).await.unwrap();
                let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();
                let cols: Vec<String> = v.iter().map(|x| x.to_string()).collect();
                println!("{now}\t{}", cols.join("\t"));
                tokio::time::sleep(Duration::from_millis(every)).await;
            }
        }
        _ => panic!("unknown mode {mode}"),
    }
}
