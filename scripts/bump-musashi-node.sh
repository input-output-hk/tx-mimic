# shellcheck shell=bash
# Move the Musashi node pin to the latest official release (design/design-history.md
# D25): nix/cardano-node-leios.nix (version, the leios-prototype revision and
# the Linux tarball hashes) and the network files in nix/musashi/ (Musashi's
# config, topology, genesis files and peer snapshot from the Operations Book).
# The same pin feeds the dev shell's cardano-cli, the tx-mimic image and the
# musashi-node image.
#
# Usage (from the repository root; needs gh, curl, jq, python3):
#   bash scripts/bump-musashi-node.sh            # the newest rc-YYYYwNN or hotfix rc-YYYYwNNa release
#   bash scripts/bump-musashi-node.sh rc-2026w47 # a given tag
#   FORCE=1 bash scripts/bump-musashi-node.sh rc-2026w48  # despite a CAUTION
#
# It refuses a tag below the network's MinNodeVersion, and a release whose
# notes carry a `> [!CAUTION]` callout (rc-2026w48's said "Run 2026w47 or
# await 2026w49"; design/lessons-learned.md, 2026-12-02) unless FORCE=1. It prints the
# release notes (look for "respin" or "resync" before committing) and the
# diff summary, and changes nothing outside the two places above. Commit the bump on
# its own, then rebuild the images on the host.
#
# No shebang: this container has no /usr/bin/env; invoke with `bash`.

set -euo pipefail

REPO="input-output-hk/ouroboros-leios"
BOOK="https://book.play.dev.cardano.org/environments-pre/leios"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NIX="$ROOT/nix/cardano-node-leios.nix"
NET="$ROOT/nix/musashi"

for tool in gh curl jq python3; do
  command -v "$tool" > /dev/null || { echo "$tool not on PATH" >&2; exit 1; }
done

TAG="${1:-}"
if [[ -z "$TAG" ]]; then
  TAG="$(gh release list --repo "$REPO" --limit 50 --json tagName,isDraft \
    --jq '[.[] | select(.isDraft | not) | .tagName | select(test("^rc-[0-9]{4}w[0-9]{2}[a-z]?$"))] | sort | last')"
fi
[[ "$TAG" =~ ^rc-[0-9]{4}w[0-9]{2}[a-z]?$ ]] || { echo "not a release tag of the form rc-YYYYwNN or rc-YYYYwNNx (a hotfix): $TAG" >&2; exit 1; }

# The network's floor, e.g. "11.2.0.164-rc-2026w44"; weeks compare as text.
MIN="$(curl -fsS "$BOOK/config.json" | jq -r '.MinNodeVersion // empty')"
MIN_TAG="$(grep -oE 'rc-[0-9]{4}w[0-9]{2}[a-z]?' <<< "$MIN" || true)"
if [[ -n "$MIN_TAG" && "$TAG" < "$MIN_TAG" ]]; then
  echo "$TAG is below Musashi's MinNodeVersion $MIN; refusing" >&2
  exit 1
fi

# Releases the maintainers have since warned against carry a CAUTION callout
# in their notes; refuse those before changing anything.
NOTES="$(gh release view "$TAG" --repo "$REPO" --json body --jq .body)"
if grep -q '^> \[!CAUTION\]' <<< "$NOTES"; then
  echo "the $TAG release notes carry a CAUTION:" >&2
  awk '/^> \[!CAUTION\]/ { on = 1 } on && !/^>/ { exit } on' <<< "$NOTES" >&2
  if [[ "${FORCE:-0}" != 1 ]]; then
    echo "refusing; pin an earlier tag, wait for the next release, or rerun with FORCE=1" >&2
    exit 1
  fi
  echo "FORCE=1: continuing anyway" >&2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
gh release download "$TAG" --repo "$REPO" --pattern '*-linux.sha256' --dir "$TMP"
hex_of() { awk -v f="cardano-node-leios-$1.tar.gz" '$2 == f { print $1 }' "$TMP"/*.sha256; }
sri() { python3 -c 'import base64, sys; print("sha256-" + base64.b64encode(bytes.fromhex(sys.argv[1])).decode())' "$1"; }
X86_HEX="$(hex_of x86_64-linux)"
ARM_HEX="$(hex_of aarch64-linux)"
[[ ${#X86_HEX} == 64 && ${#ARM_HEX} == 64 ]] || { echo "missing Linux checksums in the $TAG release" >&2; exit 1; }
REV="$(gh api "repos/$REPO/contents/flake.lock?ref=$TAG" -H "Accept: application/vnd.github.raw" \
  | jq -r '.nodes["cardano-node-leios"].locked.rev')"
[[ "$REV" =~ ^[0-9a-f]{40}$ ]] || { echo "no cardano-node-leios revision in $TAG's flake.lock" >&2; exit 1; }

python3 - "$NIX" "$TAG" "$REV" "$X86_HEX" "$(sri "$X86_HEX")" "$(sri "$ARM_HEX")" <<'PY'
import re, sys
path, tag, rev, x86_hex, x86, arm = sys.argv[1:]
s = open(path).read()
subs = [
    (r'version = "rc-[0-9]{4}w[0-9]{2}[a-z]?";', f'version = "{tag}";'),
    (r'rev = "[0-9a-f]{40}";', f'rev = "{rev}";'),
    (r'# x86_64-linux hex: [0-9a-f]{64}', f'# x86_64-linux hex: {x86_hex}'),
    (r'x86_64-linux = "sha256-[A-Za-z0-9+/=]+";', f'x86_64-linux = "{x86}";'),
    (r'aarch64-linux = "sha256-[A-Za-z0-9+/=]+";', f'aarch64-linux = "{arm}";'),
]
for pattern, new in subs:
    s, n = re.subn(pattern, new, s)
    if n != 1:
        sys.exit(f"{path}: expected one match for {pattern}, found {n}")
open(path, "w").write(s)
PY

# The network files: config.json, every file it names, topology.json and the
# peer snapshot topology.json names.
mkdir -p "$NET"
curl -fsS "$BOOK/config.json" -o "$TMP/config.json"
curl -fsS "$BOOK/topology.json" -o "$TMP/topology.json"
files=(config.json topology.json)
mapfile -t named < <(jq -r 'to_entries[] | select(.key | endswith("File")) | .value' "$TMP/config.json")
snapshot="$(jq -r '.peerSnapshotFile // empty' "$TMP/topology.json")"
[[ -n "$snapshot" ]] && named+=("$snapshot")
for f in "${named[@]}"; do
  [[ "$f" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "unexpected file name in Musashi's config: $f" >&2; exit 1; }
  curl -fsS "$BOOK/$f" -o "$TMP/$f"
  files+=("$f")
done
rm -f "$NET"/*.json
for f in "${files[@]}"; do cp "$TMP/$f" "$NET/$f"; done
{
  echo "# Musashi network files, copied from $BOOK"
  echo "# by scripts/bump-musashi-node.sh on $(date -u +%Y-%m-%dT%H:%MZ) with node release $TAG."
  echo "# MinNodeVersion then: $MIN"
  (cd "$NET" && sha256sum -- *.json)
} > "$NET/SOURCES"

echo "pinned $TAG (leios-prototype $REV); network files: ${files[*]}"
echo
echo "---- release notes for $TAG (check for a respin or resync before committing) ----"
printf '%s\n' "$NOTES"
echo "----"
git -C "$ROOT" status --short -- nix/
