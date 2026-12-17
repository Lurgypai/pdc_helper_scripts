#!/usr/bin/env bash
#SBATCH --constraint=cpu
#SBATCH --licenses=scratch

set -euo pipefail

if (( $# != 8 )); then
    echo "Submit this job through ew-enc-benchmarks/schedule.sh." >&2
    exit 2
fi

suite_dir=$1
source "$suite_dir/layout.sh"
export EW_BENCH_SERVERS_PER_NODE EW_BENCH_CLIENTS_PER_NODE EW_BENCH_CPUS_PER_TASK
export EW_BENCH_STAGE=$2
name=$3 nodes=$4 width=$5 height=$6 algorithm=$7
export EW_BENCH_MODE=$8
: "${SLURM_JOB_NUM_NODES:?This script requires a Slurm allocation.}"
if [[ $SLURM_JOB_NUM_NODES != "$nodes" ]]; then
    echo "ERROR: expected $nodes nodes, got $SLURM_JOB_NUM_NODES." >&2
    exit 2
fi

library=gcrypt
if [[ $algorithm == none ]]; then library=none; fi
exec bash "$suite_dir/../ew_encrypt_scripts/run_case.sh" "$name" "$width" "$height" "$library" "$algorithm"
