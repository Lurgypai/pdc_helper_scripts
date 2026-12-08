#!/bin/bash
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: run.sh [none|aes256|chacha20] [width_k] [height_k] [client_ranks]
Defaults: none 2 2 1
Runs a verified write/read against one local PDC server with up to 32 MPI
clients and at most 128 GiB of payload. The default retains data and logs.
HELP
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi

algorithm=${1:-none}
width=${2:-2}
height=${3:-2}
ranks=${4:-1}
case "$algorithm" in
    none) library=none ;;
    aes256|chacha20) library=gcrypt ;;
    *) usage >&2; exit 2 ;;
esac
if (( $# > 4 )) ||
    [[ ! $width =~ ^[1-9][0-9]{0,5}$ || ! $height =~ ^[1-9][0-9]{0,5}$ ||
       ! $ranks =~ ^[1-9][0-9]?$ ]] ||
    [[ $width != *[02468] || $height != *[02468] ]]; then
    echo "Use positive, even width_k and height_k and a positive MPI rank count." >&2
    usage >&2
    exit 2
fi

chunks=$(( (width / 2) * (height / 2) ))
if (( ranks > 32 || (height / 2) % ranks || chunks > 128 * 1024 )); then
    echo "Use up to 32 clients and 128 GiB, with height_k/2 divisible by the client rank count." >&2
    exit 2
fi

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/env.sh"
launcher=${MPIEXEC:-mpiexec}
phase_timeout=${PDC_LOCAL_TIMEOUT:-300}
close_timeout=${PDC_LOCAL_CLOSE_TIMEOUT:-120}
keep_data=${PDC_LOCAL_KEEP_DATA:-1}
if [[ ! $phase_timeout =~ ^[1-9][0-9]{0,8}$ || ! $close_timeout =~ ^[1-9][0-9]{0,8}$ ||
      ( $keep_data != 0 && $keep_data != 1 ) ]]; then
    echo "Use positive timeouts in seconds and set PDC_LOCAL_KEEP_DATA to 0 or 1." >&2
    exit 2
fi
for command in "$launcher" timeout; do
    command -v "$command" >/dev/null || { echo "Required command not found: $command" >&2; exit 1; }
done
if ! version=$(timeout --kill-after=2s 5s "$PDC_BIN_DIR/ew_enc" --version 2>/dev/null) ||
    [[ "$version" != "ew_enc 2" ]]; then
    echo "Build ew_enc 2 with MPI and verified readback before running this benchmark." >&2
    exit 1
fi

key=""
if [[ "$library" == gcrypt ]]; then
    key=${PDC_TF_EW_KEY:-}
    if [[ -z $key ]]; then
        key=$(openssl rand -hex 32)
    fi
    if [[ ! $key =~ ^[[:xdigit:]]{64}$ ]]; then
        echo "PDC_TF_EW_KEY must contain 64 hexadecimal digits." >&2
        exit 2
    fi
fi

run_root=${PDC_LOCAL_RUN_ROOT:-$here/runs}
mkdir -p -- "$run_root"
run_root=$(cd -- "$run_root" && pwd -P)
available_kib=$(df -Pk -- "$run_root" | awk 'NR == 2 {print $4}')
# Allow an extra 4 KiB per chunk for encryption overhead and block rounding.
required_kib=$((chunks * 1028))
if [[ ! $available_kib =~ ^[0-9]+$ ]] || (( available_kib < required_kib )); then
    echo "Need at least $required_kib KiB free under $run_root for this case." >&2
    exit 1
fi
run_dir=$(mktemp -d -- "$run_root/$algorithm.XXXXXX")
echo "Run directory: $run_dir"
cd -- "$run_dir"

# PDC stores its server address and data under these per-run paths.
export PDC_TMPDIR=./pdc_tmp PDC_DATA_LOC=. PDC_SERVER_CACHE_MAX_SIZE=0
mkdir -p "$PDC_TMPDIR"
if [[ ! -d ${TMPDIR:-/tmp} || ! -w ${TMPDIR:-/tmp} ]]; then
    export TMPDIR="$run_dir/tmp"
    mkdir -p "$TMPDIR"
fi

printf 'phase\telapsed_seconds\texit_code\n' > timings.tsv

run_phase() {
    local phase=$1 duration=$2 start=$SECONDS status=0
    shift 2
    {
        printf 'Command:'
        printf ' %q' "$@"
        printf '\n'
        timeout --kill-after=5s "$duration" "$@" || status=$?
    } > "$phase.log" 2>&1
    printf '%s\t%d\t%d\n' "$phase" "$((SECONDS - start))" "$status" >> timings.tsv
    if (( status != 0 )); then
        echo "$phase exited with status $status. See $run_dir/$phase.log" >&2
    fi
    return "$status"
}

cleanup() {
    local status=$?
    if kill -0 "$server_pid" 2>/dev/null; then
        if [[ -s "$PDC_TMPDIR/server.cfg" && ! -e close.log ]]; then
            timeout --kill-after=2s 5s "$PDC_BIN_DIR/close_server" > close.log 2>&1 || true
        fi
        kill "$server_pid" 2>/dev/null || true
        for ((attempt=0; attempt<30; attempt++)); do
            kill -0 "$server_pid" 2>/dev/null || break
            sleep 0.1
        done
        kill -KILL "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    if (( status != 0 )); then
        printf 'FAIL exit_code=%d\n' "$status" > status.txt
        echo "Run failed. See logs in $run_dir" >&2
    else
        printf 'PASS\n' > status.txt
    fi
}

if [[ "$library" == gcrypt ]]; then
    PDC_TF_EW_KEY="$key" "$PDC_BIN_DIR/pdc_server" > server.log 2>&1 &
else
    "$PDC_BIN_DIR/pdc_server" > server.log 2>&1 &
fi
server_pid=$!
unset key PDC_TF_EW_KEY
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

deadline=$((SECONDS + 15))
until [[ -s "$PDC_TMPDIR/server.cfg" ]]; do
    if ! kill -0 "$server_pid" 2>/dev/null || (( SECONDS >= deadline )); then
        echo "PDC did not publish its address. See server.log." >&2
        exit 1
    fi
    sleep 0.1
done

run_phase write "$phase_timeout" "$launcher" -n "$ranks" "$PDC_BIN_DIR/ew_enc" write "$library" "$algorithm" "$width" "$height"
run_phase read "$phase_timeout" "$launcher" -n "$ranks" "$PDC_BIN_DIR/ew_enc" read "$library" "$algorithm" "$width" "$height"
run_phase close "$close_timeout" "$PDC_BIN_DIR/close_server"

deadline=$((SECONDS + close_timeout))
while kill -0 "$server_pid" 2>/dev/null; do
    if (( SECONDS >= deadline )); then
        echo "PDC did not exit after close_server. See server.log and close.log." >&2
        exit 1
    fi
    sleep 0.1
done
wait "$server_pid"

if [[ "$library" == gcrypt ]]; then
    log_status=0
    grep -nE 'ERROR FROM GCRYPT:|cipher_(encrypt|decrypt):|Libgcrypt .*failed|Error running transformation' \
        server.log >&2 || log_status=$?
    if (( log_status != 1 )); then
        echo "Encryption failed or server.log could not be checked." >&2
        exit 1
    fi

    files=$(find pdc_data -type f -name '*.bin' -printf '%h\n' |
        awk -F/ '$NF == "server0" { total++; next } { failed = 1 } END { print total + 0; exit failed }')
    printf 'server\tfiles\texpected\nserver0\t%d\t%d\n' "$files" "$chunks" > placement.tsv
    if (( files != chunks )); then
        echo "Expected $chunks encrypted files on server0, found $files. See $run_dir/placement.tsv." >&2
        exit 1
    fi
fi

if [[ "$keep_data" == 0 ]]; then
    # The run directory is unique to this invocation. Preserve logs and checkpoints.
    rm -rf -- "$run_dir/pdc_data"
fi

echo "ew_enc write and read completed ($algorithm, $chunks MiB, $ranks client rank(s))."
