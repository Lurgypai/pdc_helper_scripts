#!/bin/bash
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: sweep.sh [plan|smoke|scaling|capacity|all]
Defaults to smoke. Use plan to print the full matrix without starting MPI.
Set PDC_LOCAL_RUN_ROOT for logs and PDC_LOCAL_KEEP_DATA=1 to retain data.
HELP
}

selection=${1:-smoke}
case "$selection" in
    -h|--help) usage; exit 0 ;;
    plan|smoke|scaling|capacity|all) ;;
    *) usage >&2; exit 2 ;;
esac
if (( $# > 1 )); then
    usage >&2
    exit 2
fi

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

emit_case() {
    local tier=$1 algorithm=$2 ranks=$3 width=$4 height=$5 timeout=$6
    local chunks=$(( (width / 2) * (height / 2) ))
    printf '%s\t%s\t%d\t%d\t%d\t%d\t%d\n' "$tier" "$algorithm" "$ranks" "$width" "$height" "$chunks" "$timeout"
}

matrix() {
    local ranks algorithm
    if [[ $selection == smoke || $selection == all || $selection == plan ]]; then
        for ranks in 1 2 4 8 16 32; do
            for algorithm in none aes256 chacha20; do
                emit_case smoke "$algorithm" "$ranks" 2 "$((2 * ranks))" 120
            done
        done
    fi
    if [[ $selection == scaling || $selection == all || $selection == plan ]]; then
        for ranks in 1 2 4 8 16 32; do
            for algorithm in none aes256 chacha20; do
                emit_case scaling "$algorithm" "$ranks" 64 64 600
            done
        done
    fi
    if [[ $selection == capacity || $selection == all || $selection == plan ]]; then
        for algorithm in aes256 chacha20; do emit_case capacity "$algorithm" 8 128 256 1800; done
        for algorithm in aes256 chacha20; do emit_case capacity "$algorithm" 16 256 512 3600; done
        for algorithm in aes256 chacha20; do emit_case capacity "$algorithm" 32 512 1024 14400; done
    fi
}

header=$'tier\talgorithm\tclients\twidth_k\theight_k\tpayload_mib\tphase_timeout_seconds'
if [[ $selection == plan ]]; then
    printf '%s\n' "$header"
    matrix
    exit 0
fi

run_root=${PDC_LOCAL_RUN_ROOT:-$here/runs}
mkdir -p -- "$run_root"
run_root=$(cd -- "$run_root" && pwd -P)
sweep_dir=$(mktemp -d -- "$run_root/sweep.XXXXXX")
summary="$sweep_dir/summary.tsv"
printf '%s\t%s\t%s\n' "$header" exit_code case_directory > "$summary"
echo "Sweep summary: $summary"

failed=0
while IFS=$'\t' read -r tier algorithm ranks width height mib timeout; do
    case_dir="$sweep_dir/$tier-$algorithm-r$ranks-$mib"
    mkdir -- "$case_dir"
    timeout=${PDC_LOCAL_TIMEOUT:-$timeout}

    printf '%s %s: %s MiB with %s client rank(s)\n' "$tier" "$algorithm" "$mib" "$ranks"
    status=0
    PDC_LOCAL_RUN_ROOT="$case_dir" PDC_LOCAL_KEEP_DATA="${PDC_LOCAL_KEEP_DATA:-0}" \
        PDC_LOCAL_TIMEOUT="$timeout" "$here/run.sh" "$algorithm" "$width" "$height" "$ranks" \
        </dev/null > "$case_dir/case.log" 2>&1 || status=$?

    printf '%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%s\n' "$tier" "$algorithm" "$ranks" \
        "$width" "$height" "$mib" "$timeout" "$status" "$case_dir" >> "$summary"
    if (( status != 0 )); then
        failed=1
        printf 'Failed (exit %d). See %s/case.log\n' "$status" "$case_dir" >&2
        if (( status == 130 || status == 143 )); then
            exit "$status"
        fi
    fi
done < <(matrix)

exit "$failed"
