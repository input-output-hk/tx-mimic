# shellcheck shell=bash
# Start the leios-txgen pod (deploy/leios-txgen.yaml) with WORK_DIR, an
# absolute host path, as the toolbox's /work. On the host:
#
#   bash deploy/play.sh WORK_DIR
#
# Tear down with: podman kube down deploy/leios-txgen.yaml
#
# `--replace` removes whatever already holds the pod's names, so the script
# first refuses if a container outside this pod is named leios-txgen,
# leios-txgen-node or leios-txgen-txgen (lessons-learned.md, 2026-11-25: it
# once removed the agent's own container, which was named leios-txgen).

set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: bash $0 WORK_DIR" >&2; exit 2; }
DEPLOY="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
WORK_DIR="$(realpath "$1")"
POD=leios-txgen
for name in "$POD" "$POD-node" "$POD-txgen"; do
  # Containers with this exact name, and the pod each belongs to ("" if none).
  while IFS= read -r owner; do
    [[ "$owner" == "$POD" ]] || { echo "a container outside pod $POD is named $name (pod: '${owner:-none}'); --replace would remove it. Rename it or that pod first." >&2; exit 1; }
  done < <(podman ps -a --filter "name=^${name}\$" --format '{{.PodName}}')
done
podman secret exists musashi-payment || { echo "no Podman secret musashi-payment: run bash deploy/create-secret.sh KEYS_DIR first" >&2; exit 1; }
sed -e "s|path: \./work$|path: $WORK_DIR|" "$DEPLOY/leios-txgen.yaml" | podman kube play --replace -
