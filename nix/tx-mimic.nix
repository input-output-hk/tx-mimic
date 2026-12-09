# tx-mimic, the workload planner (crates/tx-mimic; design/design-history.md D24), with its
# tests, which read the proof-of-concept table in data/poc and the protocol
# parameters snapshot data/musashi-pparams.json.
{
  lib,
  rustPlatform,
}:
let
  root = ../.;
in
rustPlatform.buildRustPackage {
  pname = "tx-mimic";
  version = (lib.importTOML ../crates/tx-mimic/Cargo.toml).package.version;

  src = lib.fileset.toSource {
    inherit root;
    fileset = lib.fileset.unions [
      ../Cargo.toml
      ../Cargo.lock
      ../crates
      ../data/poc
      ../data/musashi-pparams.json
    ];
  };

  cargoLock.lockFile = ../Cargo.lock;
  cargoBuildFlags = [
    "-p"
    "tx-mimic"
  ];
  cargoTestFlags = [
    "-p"
    "tx-mimic"
  ];

  meta = {
    description = "Plan mainnet-like Cardano transaction workloads as txflow experiment specs";
    mainProgram = "tx-mimic";
  };
}
