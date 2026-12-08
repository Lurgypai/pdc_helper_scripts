#!/bin/bash

set -euo pipefail

if [ "$#" -lt 3 ] || [ "$#" -gt 5 ]; then
    echo "Usage: $0 <name> <width_k> <height_k> [none|gcrypt] [none|aes256|chacha20]" >&2
    exit 2
fi

CASE_NAME=$1
WIDTH_K=$2
HEIGHT_K=$3
ENC_LIB=${4:-none}
ENC_ALG=${5:-none}

if [[ ! "$CASE_NAME" =~ ^[A-Za-z0-9._-]+$ || "$CASE_NAME" == "." || "$CASE_NAME" == ".." ]]; then
    echo "ERROR: use a case name made of letters, numbers, '.', '_' and '-', excluding '.' and '..'" >&2
    exit 2
fi

case "$ENC_LIB:$ENC_ALG" in
    none:none) ;;
    gcrypt:aes256|gcrypt:chacha20)
        if [[ ! ${PDC_TF_EW_KEY:-} =~ ^[0123456789abcdefABCDEF]{64}$ ]]; then
            echo "ERROR: export PDC_TF_EW_KEY as a 32-byte hexadecimal key for encrypted cases" >&2
            exit 2
        fi
        # Make the verification read exercise storage even with server caching enabled.
        export PDC_SERVER_CACHE_MAX_SIZE=0
        ;;
    *)
        echo "ERROR: expected 'none none', 'gcrypt aes256', or 'gcrypt chacha20'" >&2
        exit 2
        ;;
esac

: "${SLURM_JOB_ID:?run_case.sh must run inside a Slurm allocation}"
: "${SLURM_JOB_NUM_NODES:?SLURM_JOB_NUM_NODES is not set}"

BIN_DIR=${BIN_DIR:-/pscratch/sd/k/keeganih/code/pdc-encryption/source/pdc/build/bin}
PDC_DATA_ROOT=${PDC_DATA_ROOT:-/pscratch/sd/k/keeganih/code/pdc-encryption/run-data}
PDC_LUSTRE_STRIPE_SIZE=${PDC_LUSTRE_STRIPE_SIZE:-8}
PDC_CLOSE_TIMEOUT=${PDC_CLOSE_TIMEOUT:-60}
if [[ ! "$PDC_CLOSE_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: PDC_CLOSE_TIMEOUT must be a positive integer in seconds" >&2
    exit 2
fi

NUM_NODES=$SLURM_JOB_NUM_NODES
DATA_SERVERS_PER_NODE=1
CLIENTS_PER_NODE=63
SERVER_TOTAL_TASKS=$((NUM_NODES * DATA_SERVERS_PER_NODE))
CLIENT_TOTAL_TASKS=$((NUM_NODES * CLIENTS_PER_NODE))

for exe in pdc_server ew_enc close_server; do
    if [ ! -x "$BIN_DIR/$exe" ]; then
        echo "ERROR: expected executable not found: $BIN_DIR/$exe" >&2
        exit 1
    fi
done

# Use the libraries alongside build-tree executables when the environment also
# contains an installed PDC.
if [[ -e "$BIN_DIR/libpdc.so" ]]; then
    export LD_LIBRARY_PATH="$BIN_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
if ! ew_enc_version=$(timeout --kill-after=2s 5s "$BIN_DIR/ew_enc" --version 2>/dev/null) ||
    [[ "$ew_enc_version" != "ew_enc 2" ]]; then
    echo "ERROR: $BIN_DIR/ew_enc must support balanced placement and verified readback (ew_enc 2)" >&2
    exit 1
fi

job_dir="$PDC_DATA_ROOT/$SLURM_JOB_ID"
mkdir -p -- "$job_dir"
RUN_DIR=$(mktemp -d -- "$job_dir/$CASE_NAME.XXXXXX")
CASE_DIR="$RUN_DIR/logs"

export PDC_TMPDIR="$RUN_DIR/pdc_tmp"
export PDC_DATA_LOC="$RUN_DIR"
export PDC_LUSTRE_STRIPE_SIZE
export MPICH_MAX_THREAD_SAFETY=multiple
unset HG_HOST

mkdir -- "$CASE_DIR" "$PDC_TMPDIR"
printf 'phase\telapsed_seconds\texit_code\n' > "$CASE_DIR/timings.tsv"
server_step_pid=""

wait_for_server_exit()
{
    local deadline=$((SECONDS + $1))
    local state
    while state=$(ps -o stat= -p "$server_step_pid" 2>/dev/null) && [[ "$state" != *Z* ]]; do
        if (( SECONDS >= deadline )); then
            return 1
        fi
        sleep 1
    done
}

cleanup()
{
    local rc=$?

    trap - EXIT INT TERM
    set +e

    if [ -n "$server_step_pid" ] && kill -0 "$server_step_pid" 2>/dev/null; then
        kill "$server_step_pid"
        if wait_for_server_exit 5; then
            wait "$server_step_pid"
        else
            kill -KILL "$server_step_pid"
        fi
    fi

    if [ "$rc" -eq 0 ]; then
        echo "PASS" > "$CASE_DIR/status.txt"
    else
        echo "FAIL exit_code=$rc" > "$CASE_DIR/status.txt"
    fi

    exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "============================================================"
echo "CASE:          $CASE_NAME"
echo "SLURM JOB:     $SLURM_JOB_ID"
echo "NODES:         $NUM_NODES"
echo "SERVER RANKS:  $SERVER_TOTAL_TASKS"
echo "CLIENT RANKS:  $CLIENT_TOTAL_TASKS"
echo "COMMAND:       ew_enc write $ENC_LIB $ENC_ALG $WIDTH_K $HEIGHT_K"
echo "PDC TMPDIR:    $PDC_TMPDIR"
echo "PDC DATA:      $PDC_DATA_LOC"
echo "LOG DIRECTORY: $CASE_DIR"
echo "============================================================"

# The server and client run concurrently on each node: one server task and
# 63 client tasks. --exact keeps their CPU allocations disjoint, while
# --mem=0 lets both steps use memory from the enclosing job allocation.
srun \
    --exact \
    --mem=0 \
    --kill-on-bad-exit=1 \
    -N "$NUM_NODES" \
    -n "$SERVER_TOTAL_TASKS" \
    --ntasks-per-node="$DATA_SERVERS_PER_NODE" \
    --cpus-per-task=1 \
    --cpu-bind=cores \
    --output="$CASE_DIR/server.out" \
    --error="$CASE_DIR/server.err" \
    "$BIN_DIR/pdc_server" &
server_step_pid=$!

# PDC atomically writes server.cfg after all servers have initialized and
# exchanged addresses. Wait for that instead of guessing a startup delay.
server_cfg="$PDC_TMPDIR/server.cfg"
server_ready=0

for ((attempt = 0; attempt < 60; ++attempt)); do
    if [ -s "$server_cfg" ]; then
        server_ready=1
        break
    fi

    if ! kill -0 "$server_step_pid" 2>/dev/null; then
        server_rc=0
        wait "$server_step_pid" || server_rc=$?
        server_step_pid=""

        if [ "$server_rc" -eq 0 ]; then
            server_rc=1
        fi

        echo "ERROR: PDC server step exited before becoming ready" >&2
        exit "$server_rc"
    fi

    sleep 1
done

if [ "$server_ready" -ne 1 ]; then
    echo "ERROR: PDC server did not create $server_cfg within 60 seconds" >&2
    exit 1
fi

run_client()
{
    local operation=$1 log_name=$2
    srun \
        --exact \
        --mem=0 \
        --kill-on-bad-exit=1 \
        -N "$NUM_NODES" \
        -n "$CLIENT_TOTAL_TASKS" \
        --ntasks-per-node="$CLIENTS_PER_NODE" \
        --cpus-per-task=1 \
        --cpu-bind=cores \
        --output="$CASE_DIR/$log_name.out" \
        --error="$CASE_DIR/$log_name.err" \
        "$BIN_DIR/ew_enc" "$operation" "$ENC_LIB" "$ENC_ALG" "$WIDTH_K" "$HEIGHT_K"
}

run_timed()
{
    local phase=$1 start=$SECONDS rc=0
    shift
    printf 'Starting %s\n' "$phase"
    "$@" || rc=$?
    printf '%s\t%d\t%d\n' "$phase" "$((SECONDS - start))" "$rc" >> "$CASE_DIR/timings.tsv"
    return "$rc"
}

shutdown_server()
{
    local close_rc=0 server_rc=0
    timeout --kill-after=5s "$PDC_CLOSE_TIMEOUT" srun \
        --exact \
        --mem=0 \
        --kill-on-bad-exit=1 \
        -N "$NUM_NODES" \
        -n "$SERVER_TOTAL_TASKS" \
        --ntasks-per-node="$DATA_SERVERS_PER_NODE" \
        --cpus-per-task=1 \
        --cpu-bind=cores \
        --output="$CASE_DIR/close.out" \
        --error="$CASE_DIR/close.err" \
        "$BIN_DIR/close_server" || close_rc=$?

    if (( close_rc != 0 )); then
        echo "ERROR: close_server step failed or timed out (exit $close_rc)" >&2
        return "$close_rc"
    fi

    # close_server can return zero even when its RPC did not stop the server.
    if ! wait_for_server_exit "$PDC_CLOSE_TIMEOUT"; then
        echo "ERROR: PDC server step did not exit within $PDC_CLOSE_TIMEOUT seconds after close_server" >&2
        return 1
    fi

    wait "$server_step_pid" || server_rc=$?
    server_step_pid=""

    if [ "$server_rc" -ne 0 ]; then
        echo "ERROR: PDC server step exited with status $server_rc" >&2
        return "$server_rc"
    fi
}

run_timed write run_client write client
if [[ "$ENC_LIB" == gcrypt ]]; then
    run_timed read run_client read read
fi
run_timed shutdown shutdown_server

if [[ "$ENC_LIB" == gcrypt ]]; then
    log_status=0
    grep -nE 'ERROR FROM GCRYPT:|cipher_(encrypt|decrypt):|Libgcrypt .*failed|Error running transformation' \
        "$CASE_DIR/server.out" "$CASE_DIR/server.err" >&2 || log_status=$?
    if (( log_status != 1 )); then
        echo "ERROR: encryption failed or server logs could not be checked" >&2
        exit 1
    fi

    # Both suites assign whole chunk rows evenly across the data servers.
    expected_files=$(( (10#$WIDTH_K / 2) * (10#$HEIGHT_K / 2) / SERVER_TOTAL_TASKS ))
    if ! find "$RUN_DIR/pdc_data" -type f -name '*.bin' -printf '%h\n' |
        awk -F/ -v servers="$SERVER_TOTAL_TASKS" -v expected="$expected_files" '
            $NF ~ /^server(0|[1-9][0-9]*)$/ && substr($NF, 7) + 0 < servers {
                files[substr($NF, 7) + 0]++
                next
            }
            { failed = 1 }
            END {
                print "server\tfiles\texpected"
                for (rank = 0; rank < servers; rank++) {
                    printf "server%d\t%d\t%d\n", rank, files[rank], expected
                    if (files[rank] != expected)
                        failed = 1
                }
                exit failed
            }
        ' > "$CASE_DIR/placement.tsv"; then
        echo "ERROR: unexpected encrypted file distribution; see $CASE_DIR/placement.tsv" >&2
        exit 1
    fi
fi

echo "PASS: $CASE_NAME"
