# The batch workflow as installed commands (design-history.md D25):
# share/leios-txgen holds scripts/, sql/, the two on-chain comparisons from
# analysis/, data/ (the proof-of-concept inputs and Musashi's protocol
# parameters) and Musashi's Shelley genesis (its systemStart, for slot times in
# the run report; D26), laid out as in the repository, so the scripts find them
# relative to themselves. bin/ holds wrappers (run-batch, run-report,
# sweep-run, check-inclusion, and the optional db-sync comparisons
# onchain-timing and onchain-shape) that pin every tool the
# scripts call on PATH and set the packaged txgen and txflow. The working
# directory (runs/, keys/) is LEIOS_TXGEN_WORK, by default the current
# directory.
{
  lib,
  runCommand,
  symlinkJoin,
  writeShellApplication,
  bash,
  coreutils,
  gawk,
  gnugrep,
  gnused,
  jq,
  util-linux,
  python3,
  postgresql,
  cardano-cli,
  txgen,
  txflow,
}:
let
  share = runCommand "leios-txgen-share" { } ''
    d=$out/share/leios-txgen
    mkdir -p $d/data $d/analysis $d/nix/musashi
    cp -r ${../scripts} $d/scripts
    cp -r ${../sql} $d/sql
    cp -r ${../data/poc} $d/data/poc
    cp ${../data/musashi-pparams.json} $d/data/musashi-pparams.json
    cp ${../nix/musashi/shelley-genesis.json} $d/nix/musashi/shelley-genesis.json
    cp ${../analysis/compare_onchain_timing.py} ${../analysis/compare_onchain_shape.py} $d/analysis/
  '';

  runtimeInputs = [
    bash
    coreutils
    gawk # strftime and asort in run-batch.sh's summary
    gnugrep
    gnused
    jq
    util-linux # flock (submit-manifest.sh, SUBMITTER=cli)
    (python3.withPackages (ps: [
      ps.numpy # analysis/compare_onchain_*.py
      ps.pandas
    ]))
    postgresql # psql, for the optional onchain-timing and onchain-shape against db-sync
    cardano-cli
    txgen
    txflow
  ];

  wrap =
    name:
    writeShellApplication {
      inherit name runtimeInputs;
      text = ''
        export LEIOS_TXGEN_WORK="''${LEIOS_TXGEN_WORK:-$PWD}"
        export TXGEN="''${TXGEN:-${lib.getExe txgen}}"
        export TXFLOW="''${TXFLOW:-${lib.getExe txflow}}"
        exec ${lib.getExe bash} ${share}/share/leios-txgen/scripts/${name}.sh "$@"
      '';
    };
in
symlinkJoin {
  name = "leios-txgen-scripts";
  paths = [
    share
  ]
  ++ map wrap [
    "run-batch"
    "run-report"
    "sweep-run"
    "check-inclusion"
    "onchain-timing"
    "onchain-shape"
  ];
  meta.description = "leios-txgen's batch workflow (run-batch and its steps) with its data";
}
