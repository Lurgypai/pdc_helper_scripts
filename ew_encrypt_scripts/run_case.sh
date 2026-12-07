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

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

BIN_DIR=${BIN_DIR:-/pscratch/sd/k/keeganih/code/pdc-encryption/source/pdc/build/bin}
PDC_DATA_LOC=${PDC_DATA_LOC:-/pscratch/sd/k/keeganih/code/pdc-encryption/install/pdc}
PDC_LUSTRE_STRIPE_SIZE=${PDC_LUSTRE_STRIPE_SIZE:-8}
SUPERCOMPUTER=${SUPERCOMPUTER:-perlmutter}

NUM_NODES=$SLURM_JOB_NUM_NODES
DATA_SERVERS_PER_NODE=1
CLIENTS_PER_NODE=63
SERVER_TOTAL_TASKS=$((NUM_NODES * DATA_SERVERS_PER_NODE))
CLIENT_TOTAL_TASKS=$((NUM_NODES * CLIENTS_PER_NODE))

export PDC_DATA_LOC
export PDC_LUSTRE_STRIPE_SIZE
export SUPERCOMPUTER

for exe in pdc_server ew_enc close_server; do
    if [ ! -x "$BIN_DIR/$exe" ]; then
        echo "ERROR: expected executable not found: $BIN_DIR/$exe" >&2
        exit 1
    fi
done

CASE_DIR="$SCRIPT_DIR/ew_enc/$SLURM_JOB_ID/$CASE_NAME"
mkdir -p "$CASE_DIR"

# PDC writes additional runtime logs into BIN_DIR. Each case starts clean so
# those logs can be unambiguously attributed to this case.
rm -f "$BIN_DIR"/*.log "$BIN_DIR"/*.err
rm -rf "$PDC_DATA_LOC/pdc_data"

server_step_pid=""

archive_pdc_logs()
{
    shopt -s nullglob
    local files=("$BIN_DIR"/*.log "$BIN_DIR"/*.err)

    if [ "${#files[@]}" -gt 0 ]; then
        cp -- "${files[@]}" "$CASE_DIR/"
    fi

    shopt -u nullglob
}

cleanup()
{
    local rc=$?

    trap - EXIT INT TERM
    set +e

    if [ -n "$server_step_pid" ] && kill -0 "$server_step_pid" 2>/dev/null; then
        kill "$server_step_pid"
        wait "$server_step_pid"
    fi

    archive_pdc_logs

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
echo "LOG DIRECTORY: $CASE_DIR"
echo "============================================================"

# --exact limits each concurrent job step to the CPUs it requests. --mem=0
# shares the allocation's memory between the server and client steps without
# making their CPU allocations overlap.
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

# Catch an immediately failed server step. Normal server readiness is handled
# by PDC's existing client-side connection retry logic.
sleep 1

if ! kill -0 "$server_step_pid" 2>/dev/null; then
    server_rc=0
    wait "$server_step_pid" || server_rc=$?
    server_step_pid=""

    if [ "$server_rc" -eq 0 ]; then
        server_rc=1
    fi

    echo "ERROR: PDC server step exited during startup" >&2
    exit "$server_rc"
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

# A case is only successful after the original server step has exited cleanly.
wait "$server_step_pid"
server_step_pid=""

echo "PASS: $CASE_NAME"
