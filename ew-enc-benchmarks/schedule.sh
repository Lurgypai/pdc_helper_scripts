#!/usr/bin/env bash
set -euo pipefail

suite_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$suite_dir/layout.sh"

usage() {
    cat <<'USAGE'
Usage: schedule.sh plan [smoke|calibrate|ramp [256|512|1024|2048]|repeat [aes256|chacha20|none]|controls]
       schedule.sh smoke [8|16|32|64]
       schedule.sh calibrate
       schedule.sh ramp <256|512|1024|2048>
       schedule.sh repeat [aes256|chacha20|none]
       schedule.sh controls

Environment options:
  EW_BENCH_NODES       Limit calibration, ramp, repeats, or controls to one node count.
  EW_BENCH_SIZE_GIB    Limit repeats or controls to one nominal payload size.
  EW_BENCH_REPEATS     Number of repeat passes (default 3).
  EW_BENCH_ENABLE_8_2TIB=1  Include the gated 8-node, ~2 TiB case.
  EW_BENCH_ACCOUNT, EW_BENCH_QOS, EW_BENCH_TIME  Slurm overrides.
  PDC_ENV, BIN_DIR, PDC_DATA_ROOT, PDC_TF_EW_KEY  Build and run settings.
USAGE
}

action=submit
if [[ ${1:-plan} == plan ]]; then
    action=plan
    if (( $# )); then shift; fi
fi
stage=${1:-matrix}
if (( $# )); then shift; fi

nodes=(8 16 32 64)
sizes=(128 256 512 1024 2048)
node_column=([8]=0 [16]=1 [32]=2 [64]=3)
# Walltime in minutes. Rows follow sizes and columns follow nodes.
# Leave the held 8-node, 2 TiB case at its original limit until measured.
encrypted_minutes=(
      7   6   6   6
     10   8   8   8
     18  13  12  12
     53  25  20  19
    240  56  38  34
)
plaintext_minutes=(
      5   5   5   5
      6   5   5   5
     11   6   6   5
     39  12   7   6
    240  30  12   8
)
repeats=${EW_BENCH_REPEATS:-3}
repeat_algorithm=aes256
node_filter=${EW_BENCH_NODES:-}
size_filter=${EW_BENCH_SIZE_GIB:-}
enable_large=${EW_BENCH_ENABLE_8_2TIB:-0}
if [[ ! $repeats =~ ^[1-9][0-9]*$ || ( $enable_large != 0 && $enable_large != 1 ) ]]; then
    echo "ERROR: set a positive repeat count and use 0 or 1 for EW_BENCH_ENABLE_8_2TIB." >&2
    exit 2
fi
case "$node_filter" in ''|8|16|32|64) ;; *) usage >&2; exit 2 ;; esac
case "$size_filter" in ''|128|256|512|1024|2048) ;; *) usage >&2; exit 2 ;; esac

case "$stage" in
    matrix) [[ $action == plan && $# == 0 ]] || { usage >&2; exit 2; } ;;
    smoke)
        (( $# <= 1 )) || { usage >&2; exit 2; }
        smoke_nodes=${1:-${EW_BENCH_NODES:-8}}
        case "$smoke_nodes" in 8|16|32|64) ;; *) usage >&2; exit 2 ;; esac
        ;;
    ramp)
        if (( $# == 0 )) && [[ $action == plan ]]; then
            ramp_sizes=(1 2 3 4)
        elif (( $# == 1 )); then
            case "$1" in
                256) ramp_sizes=(1) ;; 512) ramp_sizes=(2) ;; 1024) ramp_sizes=(3) ;; 2048) ramp_sizes=(4) ;;
                *) usage >&2; exit 2 ;;
            esac
        else
            usage >&2
            exit 2
        fi
        ;;
    repeat)
        (( $# <= 1 )) || { usage >&2; exit 2; }
        repeat_algorithm=${1-aes256}
        case "$repeat_algorithm" in aes256|chacha20|none) ;; *) usage >&2; exit 2 ;; esac
        ;;
    calibrate|controls) (( $# == 0 )) || { usage >&2; exit 2; } ;;
    -h|--help|help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

if [[ $action == submit ]]; then
    command -v sbatch >/dev/null || { echo "ERROR: sbatch is required to submit a stage." >&2; exit 1; }
    if [[ -n ${PDC_ENV:-} ]]; then source "$PDC_ENV"; fi
    if [[ -z ${BIN_DIR:-} && -n ${PDC_SRC_DIR:-} ]]; then BIN_DIR="$PDC_SRC_DIR/build/bin"; fi
    : "${BIN_DIR:?Set BIN_DIR to the Perlmutter PDC build bin directory or set PDC_ENV.}"
    for program in pdc_server ew_enc close_server; do
        [[ -x "$BIN_DIR/$program" ]] || { echo "ERROR: missing $BIN_DIR/$program" >&2; exit 1; }
    done
    BIN_DIR=$(cd -- "$BIN_DIR" && pwd -P)
    scratch=${PSCRATCH:-${SCRATCH:-}}
    if [[ -z ${PDC_DATA_ROOT:-} && -n $scratch ]]; then PDC_DATA_ROOT="$scratch/ew-enc-benchmarks"; fi
    : "${PDC_DATA_ROOT:?Set PDC_DATA_ROOT to a benchmark results directory on scratch.}"
    if [[ $repeat_algorithm != none && ! ${PDC_TF_EW_KEY:-} =~ ^[[:xdigit:]]{64}$ ]]; then
        echo "ERROR: export PDC_TF_EW_KEY as a 32-byte hexadecimal key before submitting." >&2
        exit 2
    fi
    mkdir -p -- "$PDC_DATA_ROOT/slurm"
    PDC_DATA_ROOT=$(cd -- "$PDC_DATA_ROOT" && pwd -P)
    export BIN_DIR PDC_DATA_ROOT PDC_TF_EW_KEY
fi

last_job=
submitted=0
printf 'stage\tcase\tnodes\tclients\tnominal_gib\tpayload_mib\twidth_k\theight_k\talgorithm\tmode\tjob_or_status\twalltime\tservers\n'

submit_case() {
    local name=$1 n=$2 width=$3 height=$4 algorithm=$5 mode=$6 walltime=$7 job
    local args=(--parsable --export=ALL --nodes="$n"
                --ntasks-per-node="$((EW_BENCH_SERVERS_PER_NODE + EW_BENCH_CLIENTS_PER_NODE))"
                --cpus-per-task="$EW_BENCH_CPUS_PER_TASK"
                --job-name="$name" --time="$walltime"
                --account="${EW_BENCH_ACCOUNT:-m2621}" --qos="${EW_BENCH_QOS:-regular}"
                --output="$PDC_DATA_ROOT/slurm/%x-%j.out" --error="$PDC_DATA_ROOT/slurm/%x-%j.err")
    if [[ -n $last_job ]]; then args+=(--dependency="afterok:$last_job" --kill-on-invalid-dep=yes); fi
    job=$(sbatch "${args[@]}" "$suite_dir/job.sh" "$suite_dir" "$stage" "$name" "$n" \
          "$width" "$height" "$algorithm" "$mode")
    last_job=${job%%;*}
    if [[ ! $last_job =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: sbatch did not return a job ID for $name." >&2
        exit 1
    fi
    ((submitted+=1))
}

emit_case() {
    local n=$1 index=$2 algorithm=$3 repetition=$4 mode=$5
    local nominal width height payload name walltime status walltime_index minutes clients
    if [[ $stage != smoke && -n $node_filter && $node_filter != "$n" ]]; then return 0; fi
    clients=$((EW_BENCH_CLIENTS_PER_NODE * n))
    height=$((2 * clients))
    if [[ $mode == readback ]]; then
        nominal=smoke
        width=4
        minutes=5
    else
        nominal=${sizes[index]}
        if [[ ( $stage == repeat || $stage == controls ) && -n $size_filter && $size_filter != "$nominal" ]]; then
            return 0
        fi
        # One row of 1 MiB chunks per client, with 2 KiB per chunk along each axis.
        width=$((2 * nominal * 1024 / clients))
        walltime_index=$((index * ${#nodes[@]} + node_column[n]))
        if [[ $algorithm == none ]]; then
            minutes=${plaintext_minutes[walltime_index]}
        else
            minutes=${encrypted_minutes[walltime_index]}
        fi
    fi
    printf -v walltime '%02d:%02d:00' "$((minutes / 60))" "$((minutes % 60))"
    walltime=${EW_BENCH_TIME:-$walltime}
    payload=$(( (width / 2) * (height / 2) ))
    name="ewbench-$stage-n$n-$nominal-$algorithm-r$repetition"
    status=ready
    if [[ $n == 8 && $nominal == 2048 && $enable_large == 0 ]]; then
        status=held-memory-check
    elif [[ $action == submit ]]; then
        submit_case "$name" "$n" "$width" "$height" "$algorithm" "$mode" "$walltime"
        status=$last_job
    fi
    printf '%s\t%s\t%d\t%d\t%s\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%d\n' "$stage" "$name" "$n" "$clients" \
        "$nominal" "$payload" "$width" "$height" "$algorithm" "$mode" "$status" "$walltime" \
        "$((EW_BENCH_SERVERS_PER_NODE * n))"
}

case "$stage" in
    smoke)
        for algorithm in none aes256 chacha20; do emit_case "$smoke_nodes" 0 "$algorithm" 1 readback; done
        ;;
    calibrate)
        for n in "${nodes[@]}"; do emit_case "$n" 0 aes256 1 write; done
        ;;
    ramp)
        for index in "${ramp_sizes[@]}"; do
            for n in 64 32 16 8; do emit_case "$n" "$index" aes256 1 write; done
        done
        ;;
    matrix|repeat)
        passes=1
        if [[ $stage == repeat ]]; then passes=$repeats; fi
        for ((pass=1; pass<=passes; pass++)); do
            # Shift the matrix order across repetitions to vary the run order reproducibly.
            for ((offset=0; offset<20; offset++)); do
                cell=$(( (offset + 7 * (pass - 1)) % 20 ))
                emit_case "${nodes[cell / 5]}" "$((cell % 5))" "$repeat_algorithm" "$pass" write
            done
        done
        ;;
    controls)
        for index in 0 4; do
            for n in 64 8; do
                for algorithm in none chacha20; do emit_case "$n" "$index" "$algorithm" 1 write; done
            done
        done
        ;;
esac

if [[ $action == submit && $submitted == 0 ]]; then
    echo "No jobs submitted. Check the stage filters and 8-node memory gate." >&2
    exit 1
fi
