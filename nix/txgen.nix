# txgen, the workload planner (crates/txgen; design-history.md D24), with its
# tests, which read the proof-of-concept table in data/poc.
{
  lib,
  rustPlatform,
}:
let
  root = ../.;
in
rustPlatform.buildRustPackage {
  pname = "txgen";
  version = (lib.importTOML ../crates/txgen/Cargo.toml).package.version;

  src = lib.fileset.toSource {
    inherit root;
    fileset = lib.fileset.unions [
      ../Cargo.toml
      ../Cargo.lock
      ../crates
      ../data/poc
    ];
  };

  cargoLock.lockFile = ../Cargo.lock;
  cargoBuildFlags = [
    "-p"
    "txgen"
  ];
  cargoTestFlags = [
    "-p"
    "txgen"
  ];

  meta = {
    description = "Plan mainnet-like Cardano transaction workloads as txflow experiment specs";
    mainProgram = "txgen";
  };
}
