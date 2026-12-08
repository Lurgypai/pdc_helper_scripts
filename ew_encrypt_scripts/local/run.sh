#!/bin/bash
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: run.sh [none|aes256|chacha20] [width_k] [height_k] [client_ranks]
Defaults: none 2 2 1
Runs a write and read against one local PDC server using mpiexec for clients.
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
    [[ ! $width =~ ^[1-9][0-9]*$ || ! $height =~ ^[1-9][0-9]*$ || ! $ranks =~ ^[1-9][0-9]*$ ]] ||
    [[ $width != *[02468] || $height != *[02468] ]]; then
    echo "Use positive, even width_k and height_k and a positive MPI rank count." >&2
    usage >&2
    exit 2
fi

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$here/env.sh"
launcher=${MPIEXEC:-mpiexec}
phase_timeout=${PDC_LOCAL_TIMEOUT:-60}
for command in "$launcher" timeout; do
    command -v "$command" >/dev/null || { echo "Required command not found: $command" >&2; exit 1; }
done

mkdir -p "$here/runs"
run_dir=$(mktemp -d "$here/runs/$algorithm.XXXXXX")
echo "Run directory: $run_dir"
cd -- "$run_dir"

# PDC stores its server address and data under these per-run paths.
export PDC_TMPDIR=./pdc_tmp PDC_DATA_LOC=.
mkdir -p "$PDC_TMPDIR"
if [[ ! -d ${TMPDIR:-/tmp} || ! -w ${TMPDIR:-/tmp} ]]; then
    export TMPDIR="$run_dir/tmp"
    mkdir -p "$TMPDIR"
fi

run_phase() {
    local phase=$1
    shift
    if {
        printf 'Command:'
        printf ' %q' "$@"
        printf '\n'
        time timeout --kill-after=5s "$phase_timeout" "$@"
    } > "$phase.log" 2>&1; then
        return 0
    else
        local status=$?
        echo "$phase exited with status $status. See $run_dir/$phase.log" >&2
        return "$status"
    fi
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
        echo "Run failed. See logs in $run_dir" >&2
    fi
}

if [[ "$library" == gcrypt ]]; then
    key=${PDC_TF_EW_KEY:-}
    if [[ -z $key ]]; then
        key=$(openssl rand -hex 32)
    fi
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

run_phase write "$launcher" -n "$ranks" "$PDC_BIN_DIR/ew_enc" write "$library" "$algorithm" "$width" "$height"
run_phase read "$launcher" -n "$ranks" "$PDC_BIN_DIR/ew_enc" read "$library" "$algorithm" "$width" "$height"
run_phase close "$PDC_BIN_DIR/close_server"

deadline=$((SECONDS + 10))
while kill -0 "$server_pid" 2>/dev/null; do
    if (( SECONDS >= deadline )); then
        echo "PDC did not exit after close_server. See server.log and close.log." >&2
        exit 1
    fi
    sleep 0.1
done
wait "$server_pid"

# The server can log a crypto failure during shutdown after both clients exit 0.
if [[ "$library" == gcrypt ]] && grep -nE '^ERROR FROM GCRYPT:|^cipher_(encrypt|decrypt):|Libgcrypt .*failed|Error running transformation' server.log >&2; then
    echo "Libgcrypt reported errors in server.log." >&2
    exit 1
fi

echo "ew_enc write and read completed ($algorithm, ${width}x${height} KiB, $ranks client rank(s))."
