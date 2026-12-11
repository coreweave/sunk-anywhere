#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2023-2026 CoreWeave, Ltd
# SPDX-License-Identifier: Apache-2.0
# SPDX-PackageName: sunk-anywhere

# Preflight for the SUNK-on-EKS deploy flow.
#
# Runs before create-cluster.sh. Two jobs, both idempotent:
#   1. Confirm every CLI the later scripts call is on PATH.
#   2. Confirm the SUNK charts (`oci://sunk.cwcr.io/charts/sunk` and
#      `oci://sunk.cwcr.io/charts/slurm`) can be pulled at $SUNK_VERSION so
#      steps 5+ can install them. Without this, step 5 fails after the
#      cluster is already up, which wastes 5-10 minutes of cluster time.
#
# Prerequisites this script does not create:
#   - `helm registry login sunk.cwcr.io` (username: the email of your
#     CoreWeave API access token, password: the token).
#   - A `sunk-registry` docker-registry pull secret for sunk.cwcr.io in each
#     namespace a chart is installed into (operator namespace and Slurm
#     namespace). Create it after the cluster exists, before the installs.
set -euo pipefail

SUNK_VERSION="${SUNK_VERSION:-8.3.0}"
SUNK_CHART="oci://sunk.cwcr.io/charts/sunk"
SLURM_CHART="oci://sunk.cwcr.io/charts/slurm"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

check_tools() {
    local missing=()
    for bin in eksctl kubectl aws jq envsubst helm python3; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            missing+=("$bin")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        die "missing required tools: ${missing[*]}. Install them and rerun."
    fi
    echo "==> Tools OK: eksctl kubectl aws jq envsubst helm python3"
}

check_sunk_charts() {
    local chart
    for chart in "$SUNK_CHART" "$SLURM_CHART"; do
        if ! helm show chart "$chart" --version "$SUNK_VERSION" >/dev/null 2>&1; then
            die "cannot pull $chart at version $SUNK_VERSION. The SUNK and Slurm charts are licensed; contact CoreWeave (sunk@coreweave.com) for access, then run 'helm registry login sunk.cwcr.io' (username: the email of your CoreWeave API access token, password: the token) and rerun."
        fi
    done
    echo "==> SUNK charts reachable ($SUNK_CHART, $SLURM_CHART at $SUNK_VERSION)"
}

main() {
    check_tools
    check_sunk_charts
    echo
    echo "Preflight OK. Next: infrastructure/eks/create-cluster.sh"
}

main "$@"
