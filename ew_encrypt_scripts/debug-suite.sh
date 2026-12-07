#!/bin/bash

#SBATCH --job-name=ew-enc-debug
#SBATCH --nodes=8
#SBATCH --account=m2621
#SBATCH --time=00:30:00
#SBATCH --constraint=cpu
#SBATCH --qos=debug
#SBATCH --licenses=scratch
#SBATCH --output=ew-enc-debug-%j.out
#SBATCH --error=ew-enc-debug-%j.err

set -euo pipefail

SCRIPT_DIR=${EW_SCRIPT_DIR:-${SLURM_SUBMIT_DIR:-}}

if [ -z "$SCRIPT_DIR" ] || [ ! -f "$SCRIPT_DIR/run_case.sh" ]; then
    echo "ERROR: unable to locate run_case.sh; submit through schedule.sh or from ew_encrypt_scripts" >&2
    exit 1
fi

echo "Starting ew_enc debug suite in Slurm job $SLURM_JOB_ID"
echo "Each case must pass before the next case starts."

# 8 nodes x 63 clients/node = 504 client ranks.
# height_k=1008 gives exactly 504 chunk rows, so every client rank receives
# one row of chunks.
bash "$SCRIPT_DIR/run_case.sh" smoke-none      2  1008 none   none
bash "$SCRIPT_DIR/run_case.sh" smoke-aes       2  1008 gcrypt aes256
bash "$SCRIPT_DIR/run_case.sh" smoke-chacha20  2  1008 gcrypt chacha20
bash "$SCRIPT_DIR/run_case.sh" medium-aes     32  1008 gcrypt aes256

echo "All ew_enc debug cases passed."
