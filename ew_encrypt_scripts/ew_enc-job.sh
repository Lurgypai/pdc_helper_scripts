#!/bin/bash

#SBATCH --job-name=ew-enc-scale
#SBATCH --nodes=64
#SBATCH --ntasks-per-node=64
#SBATCH --cpus-per-task=1
#SBATCH --account=m2621
#SBATCH --time=00:10:00
#SBATCH --constraint=cpu
#SBATCH --qos=regular

set -euo pipefail

: "${WIDTH_K:?WIDTH_K must be set}"
: "${HEIGHT_K:?HEIGHT_K must be set}"

TEST_NAME=${TEST_NAME:-scale}
ENC_LIB=${ENC_LIB:-none}
ENC_ALG=${ENC_ALG:-none}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

exec bash "$SCRIPT_DIR/run_case.sh" \
    "$TEST_NAME" \
    "$WIDTH_K" \
    "$HEIGHT_K" \
    "$ENC_LIB" \
    "$ENC_ALG"
