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
benchmark_mode=${EW_BENCH_MODE:-}
benchmark_keep_data=${EW_BENCH_KEEP_DATA:-0}

case "$benchmark_mode:$benchmark_keep_data" in
    :* ) ;;
    write:0|write:1|readback:0|readback:1 )
        export PDC_SERVER_CACHE_MAX_SIZE=0
        unset PDC_SERVER_CACHE_NO_FLUSH
        ;;
    * ) echo "ERROR: expected EW_BENCH_MODE=write or readback and EW_BENCH_KEEP_DATA=0 or 1" >&2; exit 2 ;;
esac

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
DATA_SERVERS_PER_NODE=${EW_BENCH_SERVERS_PER_NODE:-1}
CLIENTS_PER_NODE=${EW_BENCH_CLIENTS_PER_NODE:-63}
step_placement=(--cpus-per-task="${EW_BENCH_CPUS_PER_TASK:-1}" --cpu-bind=cores)
if [[ -n "$benchmark_mode" ]]; then
    step_placement+=(--distribution=block:block)
fi
SERVER_TOTAL_TASKS=$((NUM_NODES * DATA_SERVERS_PER_NODE))
CLIENT_TOTAL_TASKS=$((NUM_NODES * CLIENTS_PER_NODE))

if [[ -n "$benchmark_mode" ]]; then
    if [[ ! $WIDTH_K =~ ^[1-9][0-9]*$ || ! $HEIGHT_K =~ ^[1-9][0-9]*$ ]] ||
        (( WIDTH_K % 2 || HEIGHT_K % (2 * CLIENT_TOTAL_TASKS) || HEIGHT_K % (2 * SERVER_TOTAL_TASKS) )); then
        echo "ERROR: use positive dimensions that assign whole chunk rows evenly to clients and servers." >&2
        exit 2
    fi
fi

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

if [[ -n "$benchmark_mode" ]]; then
    # Record the libraries resolved by this job, including a wrapper rebuilt in place.
    executables=("$BIN_DIR/pdc_server" "$BIN_DIR/ew_enc" "$BIN_DIR/close_server")
    ldd "${executables[@]}" > "$CASE_DIR/linkage.txt" 2>&1 || true
    if grep -q '=> not found' "$CASE_DIR/linkage.txt"; then
        echo "ERROR: build libraries are missing. See $CASE_DIR/linkage.txt." >&2
        exit 1
    fi
    mapfile -t libraries < <(awk '
        $2 == "=>" && $1 ~ /^lib(pdc|enc_wrapper|gcrypt|gpg-error|nettle|mercury|fabric|mpi|pmi|cxi)/ {
            sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+=>[[:space:]]+/, "")
            sub(/[[:space:]]+\(0x[0-9a-f]+\)[[:space:]]*$/, "")
            print
        }
    ' "$CASE_DIR/linkage.txt" | LC_ALL=C sort -u)
    sha256sum -- "${executables[@]}" "${libraries[@]}" > "$CASE_DIR/build.sha256"
    build_id=$(sha256sum < "$CASE_DIR/build.sha256")
    build_id=${build_id%% *}
fi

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

# Server and client steps run concurrently. --exact keeps their CPU allocations
# disjoint. --mem=0 lets both steps share the job's memory allocation.
srun \
    --exact \
    --mem=0 \
    --kill-on-bad-exit=1 \
    -N "$NUM_NODES" \
    -n "$SERVER_TOTAL_TASKS" \
    --ntasks-per-node="$DATA_SERVERS_PER_NODE" \
    "${step_placement[@]}" \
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
        "${step_placement[@]}" \
        --output="$CASE_DIR/$log_name.out" \
        --error="$CASE_DIR/$log_name.err" \
        "$BIN_DIR/ew_enc" "$operation" "$ENC_LIB" "$ENC_ALG" "$WIDTH_K" "$HEIGHT_K"
}

run_timed()
{
    local phase=$1 start=$SECONDS rc=0
    shift
    printf 'Starting %s\n' "$phase"
    if [[ -n "$benchmark_mode" ]]; then start=$(benchmark_ticks); fi
    "$@" || rc=$?
    if [[ -n "$benchmark_mode" ]]; then
        record_benchmark_time "$phase" "$start" "$rc"
    else
        printf '%s\t%d\t%d\n' "$phase" "$((SECONDS - start))" "$rc" >> "$CASE_DIR/timings.tsv"
    fi
    return "$rc"
}

benchmark_ticks()
{
    local uptime
    read -r uptime _ < /proc/uptime
    printf '%d\n' "$((10#${uptime/./}))"
}

record_benchmark_time()
{
    local phase=$1 start=$2 rc=$3 end elapsed
    end=$(benchmark_ticks)
    elapsed=$((end - start))
    printf '%s\t%d.%02d\t%d\n' "$phase" "$((elapsed / 100))" "$((elapsed % 100))" \
        "$rc" >> "$CASE_DIR/timings.tsv"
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
        "${step_placement[@]}" \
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

if [[ "$benchmark_mode" == write ]]; then write_start=$(benchmark_ticks); fi
run_timed write run_client write client
if [[ "$benchmark_mode" == readback || ( -z "$benchmark_mode" && "$ENC_LIB" == gcrypt ) ]]; then
    run_timed read run_client read read
fi
run_timed shutdown shutdown_server
if [[ "$benchmark_mode" == write ]]; then
    record_benchmark_time write_to_shutdown "$write_start" 0
fi

if [[ "$ENC_LIB" == gcrypt ]]; then
    log_status=0
    grep -nE 'ERROR FROM GCRYPT:|cipher_(encrypt|decrypt):|Libgcrypt .*failed|Error running transformation' \
        "$CASE_DIR/server.out" "$CASE_DIR/server.err" >&2 || log_status=$?
    if (( log_status != 1 )); then
        echo "ERROR: encryption failed or server logs could not be checked" >&2
        exit 1
    fi

fi

if [[ -n "$benchmark_mode" ]]; then
    # Older ew_enc binaries leave both in-process timings absent.
    LC_ALL=C awk -F '\t' '
        $1 == "api_return" || $1 == "native_complete" {
            if (NF != 2 || $2 !~ /^[0-9]+[.][0-9]+$/ || $2 + 0 <= 0 || $1 in elapsed)
                invalid = 1
            elapsed[$1] = $2
        }
        END {
            if (invalid || (("api_return" in elapsed) != ("native_complete" in elapsed)) ||
                elapsed["api_return"] + 0 > elapsed["native_complete"] + 0) {
                print "ERROR: invalid ew_enc write timings" > "/dev/stderr"
                exit 1
            }
            if (elapsed["api_return"] != "") {
                printf "api_return\t%s\t0\n", elapsed["api_return"]
                printf "native_complete\t%s\t0\n", elapsed["native_complete"]
            }
        }
    ' "$CASE_DIR/client.out" >> "$CASE_DIR/timings.tsv"
    benchmark_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../ew-enc-benchmarks" && pwd -P)
    bash "$benchmark_dir/verify-output.sh" "$RUN_DIR/pdc_data" "$NUM_NODES" "$WIDTH_K" "$HEIGHT_K" \
        "$ENC_ALG" "$DATA_SERVERS_PER_NODE" "$CLIENTS_PER_NODE" > "$CASE_DIR/placement.tsv"
    printf 'case\tstage\tjob_id\tnodes\tclients\twidth_k\theight_k\talgorithm\tmode\tpayload_mib\tbin_dir\tstripe_setting\tbuild_id\tservers\n' \
        > "$CASE_DIR/case.tsv"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$CASE_NAME" "${EW_BENCH_STAGE:-manual}" \
        "$SLURM_JOB_ID" "$NUM_NODES" "$CLIENT_TOTAL_TASKS" "$WIDTH_K" "$HEIGHT_K" "$ENC_ALG" \
        "$benchmark_mode" "$(( (10#$WIDTH_K / 2) * (10#$HEIGHT_K / 2) ))" "$BIN_DIR" \
        "$PDC_LUSTRE_STRIPE_SIZE" "$build_id" "$SERVER_TOTAL_TASKS" >> "$CASE_DIR/case.tsv"
    if [[ "$benchmark_keep_data" == 0 ]]; then
        rm -rf -- "$RUN_DIR/pdc_data"
    fi
elif [[ "$ENC_LIB" == gcrypt ]]; then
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
