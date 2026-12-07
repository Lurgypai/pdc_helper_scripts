#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
RESULT_ROOT="$SCRIPT_DIR/ew_enc"

if [ ! -d "$RESULT_ROOT" ]; then
    echo "No ew_enc results found at $RESULT_ROOT"
    exit 0
fi

find "$RESULT_ROOT" -type f -name client.out -print0 |
    sort -z |
    while IFS= read -r -d '' file; do
        echo "$file"
        "$SCRIPT_DIR/parse.sh" "$file"
    done
