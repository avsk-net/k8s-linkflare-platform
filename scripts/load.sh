#!/usr/bin/env bash
# load.sh [rate] [duration]  - run the k6 scenario (k6 runs in a container on the host network).
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
RATE="${1:-60}"; DURATION="${2:-60s}"
docker run --rm --network host -v "${ROOT}/tests:/tests:ro" -e RATE="${RATE}" -e DURATION="${DURATION}" \
  grafana/k6:1.1.0 run --quiet /tests/load.js
