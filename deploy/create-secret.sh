# shellcheck shell=bash
# Store the funding wallet's signing key and address as the Podman secret
# musashi-payment, which the tx-mimic pod mounts read-only at /keys
# (design/design-history.md D25). On the host:
#
#   bash deploy/create-secret.sh KEYS_DIR    # e.g. keys/, holding musashi-payment.{skey,address}
#
# The key goes to Podman through a pipe: no copy of it is written to disk here.
# Replace it by running this again; remove it with `podman secret rm musashi-payment`.

set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: bash $0 KEYS_DIR" >&2; exit 2; }
SKEY="$1/musashi-payment.skey"
ADDR="$1/musashi-payment.address"
[[ -f "$SKEY" && -f "$ADDR" ]] || { echo "missing $SKEY or $ADDR" >&2; exit 1; }
podman secret rm musashi-payment > /dev/null 2>&1 || true
{
  echo "apiVersion: v1"
  echo "kind: Secret"
  echo "metadata:"
  echo "  name: musashi-payment"
  echo "data:"
  echo "  musashi-payment.skey: $(base64 -w0 < "$SKEY")"
  echo "  musashi-payment.address: $(base64 -w0 < "$ADDR")"
} | podman kube play -
echo "created Podman secret musashi-payment"
