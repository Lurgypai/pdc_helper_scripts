#!/bin/bash

#SBATCH --job-name=ew-enc-scale
#SBATCH --nodes=64
#SBATCH --account=m2621
#SBATCH --time=00:10:00
#SBATCH --constraint=cpu
#SBATCH --qos=regular
#SBATCH --licenses=scratch

set -euo pipefail

: "${WIDTH_K:?WIDTH_K must be set}"
: "${HEIGHT_K:?HEIGHT_K must be set}"

TEST_NAME=${TEST_NAME:-scale}
ENC_LIB=${ENC_LIB:-none}
ENC_ALG=${ENC_ALG:-none}

SCRIPT_DIR=${EW_SCRIPT_DIR:-${SLURM_SUBMIT_DIR:-}}

if [ -z "$SCRIPT_DIR" ] || [ ! -f "$SCRIPT_DIR/run_case.sh" ]; then
    echo "ERROR: unable to locate run_case.sh; submit through schedule.sh or from ew_encrypt_scripts" >&2
    exit 1
fi

exec bash "$SCRIPT_DIR/run_case.sh" \
    "$TEST_NAME" \
    "$WIDTH_K" \
    "$HEIGHT_K" \
    "$ENC_LIB" \
    "$ENC_ALG"
