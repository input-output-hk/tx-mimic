# shellcheck shell=bash
# Print the path of a txflow binary at the release pinned in nix/txflow.json,
# building it first if needed (design-history.md D27). For a checkout: the
# packaged commands set TXFLOW to the Nix-built txflow instead.
#
# Usage (from anywhere in a checkout; needs git, cargo, jq):
#   TXFLOW="$(bash scripts/txflow.sh)"         # the binary
#   bash scripts/txflow.sh --src               # the source tree (examples/, specs/)
#
# The source is fetched once into target/txflow/REV (git-ignored) and built
# there with `cargo build --release --locked -p txflow`; later calls only print
# the path. Progress goes to stderr, the path to stdout.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIN="$REPO_ROOT/nix/txflow.json"
URL="https://github.com/input-output-hk/txflow.git"
REV="$(jq -r .rev "$PIN")"
[[ "$REV" =~ ^[0-9a-f]{40}$ ]] || { echo "$PIN: no 40-hex rev" >&2; exit 1; }
SRC="$REPO_ROOT/target/txflow/$REV"
BIN="$SRC/target/release/txflow"

if [[ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$REV" ]]; then
  echo "fetching txflow $(jq -r .version "$PIN") ($REV) ..." >&2
  rm -rf "$SRC"
  mkdir -p "$SRC"
  git -C "$SRC" init -q
  git -C "$SRC" fetch -q --depth 1 "$URL" "$REV"
  git -C "$SRC" -c advice.detachedHead=false checkout -q FETCH_HEAD
fi

if [[ "${1:-}" == --src ]]; then
  echo "$SRC"
  exit 0
fi

if [[ ! -x "$BIN" ]]; then
  echo "building txflow (cargo, a few minutes the first time) ..." >&2
  cargo build --release --locked --quiet -p txflow --manifest-path "$SRC/Cargo.toml" --target-dir "$SRC/target" >&2
fi
echo "$BIN"
