# `nix flake check` (D26): the lint that scripts/check-packaging.sh runs in the
# agent container, as a derivation, so the host can run it with the builds.
# kubeconform is left out: it fetches its schemas from the network, which the
# build sandbox does not have (check-packaging.sh still runs it). The txflow
# pin and lock-file checks need the submodule's git metadata, so they stay in
# check-packaging.sh too.
{
  lib,
  runCommand,
  statix,
  deadnix,
  nixfmt,
  shellcheck,
  yamllint,
  python3,
}:
let
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../flake.nix
      (lib.fileset.fileFilter (f: f.hasExt "nix") ../nix)
      ../scripts
      ../deploy
    ];
  };
in
{
  lint =
    runCommand "leios-txgen-lint"
      {
        nativeBuildInputs = [
          statix
          deadnix
          nixfmt
          shellcheck
          yamllint
          python3
        ];
      }
      ''
        cd ${src}
        statix check .
        deadnix --fail flake.nix nix/*.nix
        nixfmt --check flake.nix nix/*.nix
        shellcheck scripts/*.sh deploy/*.sh
        yamllint -d '{extends: default, rules: {line-length: disable, document-start: disable, comments: {min-spaces-from-content: 1}}}' deploy/*.yaml
        for f in scripts/*.py; do python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' "$f"; done
        touch $out
      '';
}
