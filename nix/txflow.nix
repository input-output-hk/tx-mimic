# txflow (input-output-hk/txflow) at the commit pinned in nix/txflow.json (a
# release, or a later commit on main), unpatched: our N2C submitter (fund,
# replay) and mempool command landed upstream in v0.4.0 (design-history.md
# D27). The checkout scripts build the same commit with cargo
# (scripts/txflow.sh).
{
  lib,
  rustPlatform,
}:
let
  pin = lib.importJSON ./txflow.json;
  # The public repository at the pinned commit; `allRefs` because a commit
  # need not be on the default branch.
  src = builtins.fetchGit {
    url = "https://github.com/input-output-hk/txflow";
    inherit (pin) rev;
    allRefs = true;
  };
in
rustPlatform.buildRustPackage {
  pname = "txflow";
  inherit (pin) version;
  inherit src;

  # txflow's own lock file, from the fetched source.
  cargoLock.lockFile = "${src}/Cargo.lock";

  # The CLI crate only: not txflow-wasm (the browser build of its spec check).
  cargoBuildFlags = [
    "-p"
    "txflow"
  ];
  # txflow's tests run in its own CI.
  doCheck = false;

  meta = {
    description = "txflow: declarative Cardano transaction graphs and their submission";
    homepage = "https://github.com/input-output-hk/txflow";
    license = lib.licenses.asl20;
    mainProgram = "txflow";
  };
}
