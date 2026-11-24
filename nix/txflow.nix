# txflow (input-output-hk/txflow) at the commit the vendor/txflow submodule
# records, with our patches from patches/txflow applied in name order, for the
# leios-txgen image (design-history.md D15, D25). Nix applies the patches at
# build time, so the image never depends on the working-tree copy of the
# submodule.
#
# Two things must follow the submodule and the patches:
# - `rev` (passed from flake.nix) is the submodule's commit
#   (`git submodule status vendor/txflow`);
# - nix/txflow/Cargo.lock is txflow's Cargo.lock *after* the patches (patch
#   0002 adds pallas-network and tokio), copied from vendor/txflow after
#   `bash scripts/apply-txflow-patches.sh`.
# `bash scripts/check-packaging.sh` checks both.
{
  lib,
  rustPlatform,
  rev,
}:
let
  patchDir = ../patches/txflow;
  patchNames = lib.filter (lib.hasSuffix ".patch") (lib.attrNames (builtins.readDir patchDir));
in
rustPlatform.buildRustPackage {
  pname = "txflow";
  version = "0.3.0-leios-txgen";

  # The public repository at a fixed commit; `allRefs` because the commit
  # need not be on the default branch.
  src = builtins.fetchGit {
    url = "https://github.com/input-output-hk/txflow";
    inherit rev;
    allRefs = true;
  };

  # builtins.readDir lists names in order, so 0001 applies before 0002.
  patches = map (name: patchDir + "/${name}") patchNames;

  cargoLock.lockFile = ./txflow/Cargo.lock;

  # The CLI crate only: not txflow-wasm (the browser build of its spec check).
  cargoBuildFlags = [
    "-p"
    "txflow"
  ];
  # txflow's tests run in its own CI and in our patch workflow (AGENTS.md).
  doCheck = false;

  meta = {
    description = "txflow with leios-txgen's patches (fund, replay, mempool over N2C)";
    homepage = "https://github.com/input-output-hk/txflow";
    license = lib.licenses.asl20;
    mainProgram = "txflow";
  };
}
