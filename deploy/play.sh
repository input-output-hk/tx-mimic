# shellcheck shell=bash
# Start the leios-txgen pod (deploy/leios-txgen.yaml) with WORK_DIR, an
# absolute host path, as the toolbox's /work. On the host:
#
#   bash deploy/play.sh WORK_DIR
#
# Tear down with: podman kube down deploy/leios-txgen.yaml

set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: bash $0 WORK_DIR" >&2; exit 2; }
DEPLOY="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
WORK_DIR="$(realpath "$1")"
podman secret exists musashi-payment || { echo "no Podman secret musashi-payment: run bash deploy/create-secret.sh KEYS_DIR first" >&2; exit 1; }
sed -e "s|path: \./work$|path: $WORK_DIR|" "$DEPLOY/leios-txgen.yaml" | podman kube play --replace -
