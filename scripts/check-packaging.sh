# shellcheck shell=bash
# The packaging checks the agent container can run (design-history.md D25):
# everything short of building, which happens on the host.
#
# Usage (from the repository root, in the dev shell):
#   bash scripts/check-packaging.sh
#
# Checks that:
# - flake.nix's txflowRev is the vendor/txflow submodule's commit;
# - nix/txflow/Cargo.lock is txflow's Cargo.lock after our patches;
# - nix/musashi/ matches its SOURCES checksums;
# - the Nix files pass statix, deadnix and nixfmt;
# - the shell scripts pass shellcheck, the Python scripts parse, and the kube
#   file passes yamllint and kubeconform.
# `nix flake check` on the host runs the same lint (nix/checks.nix) except
# kubeconform and the txflow checks, plus the builds.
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

sub="$(git rev-parse HEAD:vendor/txflow)"
pinned="$(grep -oE 'txflowRev = "[0-9a-f]{40}"' flake.nix | grep -oE '[0-9a-f]{40}')"
check "flake.nix txflowRev ($pinned) is the submodule's commit ($sub)" test "$sub" == "$pinned"
check "patches/txflow apply to vendor/txflow" bash scripts/apply-txflow-patches.sh
check "nix/txflow/Cargo.lock is txflow's Cargo.lock after the patches" cmp -s nix/txflow/Cargo.lock vendor/txflow/Cargo.lock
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
