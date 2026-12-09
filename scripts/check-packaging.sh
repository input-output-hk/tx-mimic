# shellcheck shell=bash
# The packaging checks the agent container can run (design/design-history.md D25):
# everything short of building, which happens on the host.
#
# Usage (from the repository root, in the dev shell):
#   bash scripts/check-packaging.sh
#
# Checks that:
# - nix/txflow.json's rev is the commit of txflow's release tag v<version>
#   (asks GitHub: git ls-remote), or, for a version <release>-unstable-<date>,
#   a commit on txflow's main that contains tag v<release> (asks GitHub's
#   compare API); and its hash is the NAR hash of GitHub's archive of that rev
#   (what fetchFromGitHub in nix/txflow.nix checks);
# - data/plutus-*/ are what scripts/reweight_shape.py makes of data/poc/;
# - nix/musashi/ matches its SOURCES checksums;
# - the Nix files pass statix, deadnix and nixfmt;
# - the shell scripts pass shellcheck, the Python scripts parse, and the kube
#   file passes yamllint and kubeconform.
# `nix flake check` on the host runs the same lint (nix/checks.nix) except
# kubeconform and the txflow tag check, plus the builds.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fail=0
# check DESCRIPTION COMMAND...: run COMMAND quietly and report.
check() {
  local what="$1"; shift
  if "$@" > /dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}

tf_version="$(jq -r .version nix/txflow.json)"
tf_rev="$(jq -r .rev nix/txflow.json)"
if [[ "$tf_version" =~ ^([0-9.]+)-unstable-[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  # An unreleased commit: on main, and at or after its base release. GitHub's
  # compare BASE...HEAD reports HEAD relative to BASE: `ahead` or `identical`
  # when HEAD contains BASE, `behind` or `diverged` when it does not. So the
  # rev is on main when main is `ahead` of it (or the same commit), and
  # contains the release when the rev is `ahead` of the tag (or is it).
  tf_api=https://api.github.com/repos/input-output-hk/txflow/compare
  tf_on_main="$(curl -fsS "$tf_api/$tf_rev...main" | jq -r .status)"
  tf_after="$(curl -fsS "$tf_api/v${BASH_REMATCH[1]}...$tf_rev" | jq -r .status)"
  check "nix/txflow.json rev (${tf_rev:0:12}) is on txflow's main (main $tf_on_main) and contains v${BASH_REMATCH[1]} ($tf_after)" \
    test \( "$tf_on_main" == ahead -o "$tf_on_main" == identical \) -a \( "$tf_after" == ahead -o "$tf_after" == identical \)
else
  tf_tag="$(git ls-remote --tags https://github.com/input-output-hk/txflow.git "refs/tags/v$tf_version^{}" | cut -f1)"
  check "nix/txflow.json rev (${tf_rev:0:12}) is txflow's tag v$tf_version (${tf_tag:0:12})" test -n "$tf_tag" -a "$tf_tag" == "$tf_rev"
fi
tf_hash="$(jq -r .hash nix/txflow.json)"
# shellcheck disable=SC2016  # expanded by the inner bash
check "nix/txflow.json hash ($tf_hash) is the archive of ${tf_rev:0:12}" bash -c 't=$(mktemp -d) && curl -fsSL "https://github.com/input-output-hk/txflow/archive/$1.tar.gz" | tar -xz -C "$t" --strip-components=1 && h=$(nix --extra-experimental-features nix-command hash path --type sha256 --sri "$t") && rm -rf "$t" && test "$h" == "$2"' _ "$tf_rev" "$tf_hash"
# shellcheck disable=SC2016  # expanded by the inner bash
check "data/plutus-* are scripts/reweight_shape.py of data/poc" bash -c 't=$(mktemp -d) && for m in plutus-linear plutus-squared; do python3 -I scripts/reweight_shape.py "$m" data/poc data/musashi-pparams.json "$t/$m" > /dev/null && for f in tx_shape.tsv.gz tx_shape.provenance.yaml timing.yaml; do cmp -s "$t/$m/$f" "data/$m/$f" || exit 1; done; done; rm -rf "$t"'
check "nix/musashi matches its SOURCES checksums" bash -c 'cd nix/musashi && grep -v "^#" SOURCES | sha256sum --check --quiet'

nix_files=(flake.nix nix/*.nix)
check "statix" statix check flake.nix
check "deadnix" deadnix --fail "${nix_files[@]}"
check "nixfmt (fix: nixfmt flake.nix nix/*.nix)" nixfmt --check "${nix_files[@]}"
check "shellcheck scripts/ deploy/" shellcheck scripts/*.sh deploy/*.sh
check "yamllint deploy/" yamllint -d '{extends: default, rules: {line-length: disable, document-start: disable, comments: {min-spaces-from-content: 1}}}' deploy/*.yaml
check "kubeconform deploy/" kubeconform -strict deploy/*.yaml
# shellcheck disable=SC2016  # expanded by the inner bash
check "scripts/*.py parse" bash -c 'for f in scripts/*.py; do python3 -c "import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])" "$f" || exit 1; done'

exit "$fail"
