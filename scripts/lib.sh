#!/usr/bin/env bash
# Shared settings. Everything uses a project-local kubeconfig, so ~/.kube/config and any
# other cluster on the machine are never touched.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT}/versions.env"
export CLUSTER=linkflare
export KUBECONFIG="${ROOT}/.lab/kubeconfig"
export NS=linkflare
export IMAGE=linkflare:local
log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
