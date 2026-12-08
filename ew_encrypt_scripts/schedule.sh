#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

usage()
{
    cat <<EOF
Usage:
  $0 [debug]
  $0 scale [none none|gcrypt aes256|gcrypt chacha20]

Examples:
  $0
  $0 debug
  $0 scale
  $0 scale gcrypt aes256
  $0 scale gcrypt chacha20

Use the corrected PDC build (ew_enc 2). Encrypted cases require an exported
PDC_TF_EW_KEY. Each attempt gets a unique directory on scratch.
PDC_CLOSE_TIMEOUT sets the shutdown timeout in seconds (default 60).

Environment overrides for scale-job walltimes:
  SMOKE_TIME   (default 00:05:00)
  MEDIUM_TIME  (default 00:10:00)
  LARGE_TIME   (default 00:15:00)
  FULL_TIME    (default 02:00:00)
EOF
}

require_encryption_key()
{
    if [[ ! ${PDC_TF_EW_KEY:-} =~ ^[[:xdigit:]]{64}$ ]]; then
        echo "ERROR: export PDC_TF_EW_KEY as a 32-byte hexadecimal key before submitting encrypted cases" >&2
        exit 2
    fi
}

MODE=${1:-debug}

if [ "$MODE" = "debug" ]; then
    if [ "$#" -ne 0 ] && [ "$#" -ne 1 ]; then
        usage >&2
        exit 2
    fi

    require_encryption_key
    jid=$(EW_SCRIPT_DIR="$SCRIPT_DIR" sbatch --parsable --export=ALL "$SCRIPT_DIR/debug-suite.sh")
    echo "Submitted 8-node debug suite: $jid"
    echo "Monitor with: squeue -j $jid"
    exit 0
fi

if [ "$MODE" != "scale" ]; then
    usage >&2
    exit 2
fi

if [ "$#" -gt 3 ]; then
    usage >&2
    exit 2
fi

ENC_LIB=${2:-none}
ENC_ALG=${3:-none}

case "$ENC_LIB:$ENC_ALG" in
    none:none) ;;
    gcrypt:aes256|gcrypt:chacha20) require_encryption_key ;;
    *)
        echo "ERROR: expected 'none none', 'gcrypt aes256', or 'gcrypt chacha20'" >&2
        exit 2
        ;;
esac

SMOKE_TIME=${SMOKE_TIME:-00:05:00}
MEDIUM_TIME=${MEDIUM_TIME:-00:10:00}
LARGE_TIME=${LARGE_TIME:-00:15:00}
FULL_TIME=${FULL_TIME:-02:00:00}

submit_scale_case()
{
    local dependency=$1
    local name=$2
    local width=$3
    local height=$4
    local walltime=$5

    local args=(
        --parsable
        --time="$walltime"
        --job-name="$name"
        --export=ALL
    )

    if [ -n "$dependency" ]; then
        args+=(
            --dependency="afterok:$dependency"
            --kill-on-invalid-dep=yes
        )
    fi

    EW_SCRIPT_DIR="$SCRIPT_DIR" TEST_NAME="$name" WIDTH_K="$width" HEIGHT_K="$height" \
        ENC_LIB="$ENC_LIB" ENC_ALG="$ENC_ALG" sbatch "${args[@]}" "$SCRIPT_DIR/ew_enc-job.sh"
}

suffix="$ENC_ALG"

smoke=$(submit_scale_case ""       "ew64-smoke-$suffix"  2    8064 "$SMOKE_TIME")
medium=$(submit_scale_case "$smoke" "ew64-medium-$suffix" 32   8064 "$MEDIUM_TIME")
large=$(submit_scale_case "$medium" "ew64-large-$suffix"  128  8064 "$LARGE_TIME")
full=$(submit_scale_case "$large"   "ew64-full-$suffix"   1040 8064 "$FULL_TIME")

jobs="$smoke,$medium,$large,$full"

echo "Submitted 64-node scale chain:"
echo "  smoke:  $smoke   2 x 8064"
echo "  medium: $medium  32 x 8064   afterok:$smoke"
echo "  large:  $large   128 x 8064  afterok:$medium"
echo "  full:   $full    1040 x 8064 afterok:$large"
echo
echo "Encryption: $ENC_LIB $ENC_ALG"
echo "Monitor with:"
echo "  squeue -j $jobs"
echo "Inspect results with:"
echo "  sacct -j $jobs --format=JobID,JobName,State,ExitCode,Elapsed"
