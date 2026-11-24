//! Spike (design-history D23): can pallas-network 1.4.0 submit Dijkstra transactions
//! to a Leios-prototype node over N2C, on one long-lived connection?
//!
//! Usage: n2c-spike SOCKET MAGIC ERA TX_FILE...
//! Each TX_FILE is a cardano-cli text envelope (cborHex) or bare hex.

use std::time::Instant;

use pallas_codec::minicbor::{self, decode, encode, Decoder, Encoder};
use pallas_network::miniprotocols::handshake::{self, n2c, Confirmation};
use pallas_network::miniprotocols::localtxsubmission::{EraTx, GenericClient, Response};
use pallas_network::miniprotocols::{PROTOCOL_N2C_HANDSHAKE, PROTOCOL_N2C_TX_SUBMISSION};
use pallas_network::multiplexer::{Bearer, Plexer};

/// A rejection kept as raw CBOR: pallas 1.4.0's decoder stops at Conway (era 6).
#[derive(Debug)]
struct RawReject(Vec<u8>);

impl<'b, C> minicbor::Decode<'b, C> for RawReject {
    fn decode(d: &mut Decoder<'b>, _: &mut C) -> Result<Self, decode::Error> {
        let start = d.position();
        d.skip()?;
        Ok(RawReject(d.input()[start..d.position()].to_vec()))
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

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let (socket, magic, era) = (&args[1], args[2].parse::<u64>().unwrap(), args[3].parse::<u16>().unwrap());

    // 1. What the node offers (handshake in query mode, its own connection).
    let bearer = Bearer::connect_unix(socket).await.expect("connect");
    let mut plexer = Plexer::new(bearer);
    let hs = plexer.subscribe_client(PROTOCOL_N2C_HANDSHAKE);
    let running = plexer.spawn();
    let mut hsc = handshake::N2CClient::new(hs);
    match hsc.handshake(n2c::VersionTable::v15_with_query(magic)).await {
        Ok(Confirmation::QueryReply(t)) => {
            let mut v: Vec<u64> = t.values.keys().copied().collect();
            v.sort();
            println!("node offers N2C versions: {:?}", v.iter().map(|x| x & 0x7fff).collect::<Vec<_>>());
        }
        other => println!("query handshake: {other:?}"),
    }
    running.abort().await;

    // 2. One connection for every submission.
    let t0 = Instant::now();
    let bearer = Bearer::connect_unix(socket).await.expect("connect");
    let mut plexer = Plexer::new(bearer);
    let hs = plexer.subscribe_client(PROTOCOL_N2C_HANDSHAKE);
    let tx = plexer.subscribe_client(PROTOCOL_N2C_TX_SUBMISSION);
    let _running = plexer.spawn();
    let mut hsc = handshake::N2CClient::new(hs);
    match hsc.handshake(n2c::VersionTable::v10_and_above(magic)).await.expect("handshake") {
        Confirmation::Accepted(v, d) => println!("negotiated N2C version {} ({:?}) in {:?}", v & 0x7fff, d, t0.elapsed()),
        other => panic!("handshake: {other:?}"),
    }
    let mut sub: GenericClient<EraTx, RawReject> = GenericClient::new(tx);
    for path in &args[4..] {
        let bytes = read_tx(path);
        let t = Instant::now();
        let r = sub.submit_tx(EraTx(era, bytes)).await;
        let dt = t.elapsed();
        match r {
            Ok(Response::Accepted) => println!("{path}: accepted in {dt:?}"),
            Ok(Response::Rejected(RawReject(b))) => {
                println!("{path}: rejected in {dt:?}; reason ({} bytes) {}", b.len(), hex::encode(&b[..b.len().min(400)]))
            }
            Err(e) => println!("{path}: protocol error after {dt:?}: {e:?}"),
        }
    }
}
