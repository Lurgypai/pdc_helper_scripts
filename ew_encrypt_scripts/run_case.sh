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

if [[ ! "$CASE_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "ERROR: case name may only contain letters, numbers, '.', '_' and '-'" >&2
    exit 2
fi

: "${SLURM_JOB_ID:?run_case.sh must run inside a Slurm allocation}"
: "${SLURM_JOB_NUM_NODES:?SLURM_JOB_NUM_NODES is not set}"

BIN_DIR=${BIN_DIR:-/pscratch/sd/k/keeganih/code/pdc-encryption/source/pdc/build/bin}
PDC_DATA_ROOT=${PDC_DATA_ROOT:-/pscratch/sd/k/keeganih/code/pdc-encryption/run-data}
PDC_LUSTRE_STRIPE_SIZE=${PDC_LUSTRE_STRIPE_SIZE:-8}

NUM_NODES=$SLURM_JOB_NUM_NODES
DATA_SERVERS_PER_NODE=1
CLIENTS_PER_NODE=63
SERVER_TOTAL_TASKS=$((NUM_NODES * DATA_SERVERS_PER_NODE))
CLIENT_TOTAL_TASKS=$((NUM_NODES * CLIENTS_PER_NODE))

RUN_DIR="$PDC_DATA_ROOT/$SLURM_JOB_ID/$CASE_NAME"
CASE_DIR="$RUN_DIR/logs"

export PDC_TMPDIR="$RUN_DIR/pdc_tmp"
export PDC_DATA_LOC="$RUN_DIR"
export PDC_LUSTRE_STRIPE_SIZE
export MPICH_MAX_THREAD_SAFETY=multiple
unset HG_HOST

for exe in pdc_server ew_enc close_server; do
    if [ ! -x "$BIN_DIR/$exe" ]; then
        echo "ERROR: expected executable not found: $BIN_DIR/$exe" >&2
        exit 1
    fi
done

rm -rf "$RUN_DIR"
mkdir -p "$CASE_DIR" "$PDC_TMPDIR"

server_step_pid=""

cleanup()
{
    local rc=$?

    trap - EXIT INT TERM
    set +e

    if [ -n "$server_step_pid" ] && kill -0 "$server_step_pid" 2>/dev/null; then
        kill "$server_step_pid"
        wait "$server_step_pid"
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

srun \
    --exact \
    --mem=0 \
    --kill-on-bad-exit=1 \
    -N "$NUM_NODES" \
    -n "$CLIENT_TOTAL_TASKS" \
    --ntasks-per-node="$CLIENTS_PER_NODE" \
    --cpus-per-task=1 \
    --cpu-bind=cores \
    --output="$CASE_DIR/client.out" \
    --error="$CASE_DIR/client.err" \
    "$BIN_DIR/ew_enc" write "$ENC_LIB" "$ENC_ALG" "$WIDTH_K" "$HEIGHT_K"

srun \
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
    "$BIN_DIR/close_server"

# close_server does not propagate every RPC failure through its process exit
# code, so do not wait forever if the original server step fails to terminate.
server_exited=0

for ((attempt = 0; attempt < 60; ++attempt)); do
    if ! server_state=$(ps -o stat= -p "$server_step_pid" 2>/dev/null); then
        server_exited=1
        break
    fi

    if [[ "$server_state" == *Z* ]]; then
        server_exited=1
        break
    fi

    sleep 1
done

if [ "$server_exited" -ne 1 ]; then
    echo "ERROR: PDC server step did not exit within 60 seconds after close_server" >&2
    exit 1
fi

server_rc=0
wait "$server_step_pid" || server_rc=$?
server_step_pid=""

if [ "$server_rc" -ne 0 ]; then
    echo "ERROR: PDC server step exited with status $server_rc" >&2
    exit "$server_rc"
fi

echo "PASS: $CASE_NAME"
