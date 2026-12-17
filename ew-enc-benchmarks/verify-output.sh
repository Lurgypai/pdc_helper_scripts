#!/usr/bin/env bash
set -euo pipefail

if (( $# != 5 && $# != 7 )); then
    echo "Usage: $0 <pdc-data-dir> <nodes> <width_k> <height_k> <none|aes256|chacha20> [servers-per-node clients-per-node]" >&2
    exit 2
fi

data_dir=$1 nodes=$2 width=$3 height=$4 algorithm=$5
servers_per_node=${6-1} clients_per_node=${7-63}
for value in "$nodes" "$width" "$height" "$servers_per_node" "$clients_per_node"; do
    if [[ ! $value =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: nodes, rank counts, and dimensions must be positive decimal integers." >&2
        exit 2
    fi
done
servers=$((nodes * servers_per_node))
clients=$((nodes * clients_per_node))
if (( width % 2 || height % (2 * clients) || height % (2 * servers) )); then
    echo "ERROR: dimensions must assign whole chunk rows evenly to clients and servers." >&2
    exit 2
fi

chunks_per_server=$(( (width / 2) * (height / 2) / servers ))
case "$algorithm" in
    none)
        # The current untransformed path appends the assigned regions to one file per server.
        expected_files=1
        expected_size=$((chunks_per_server * 1048576))
        ;;
    aes256|chacha20)
        expected_files=$chunks_per_server
        expected_size=$((1048576 + 12 + 16))
        ;;
    *) echo "ERROR: unknown algorithm $algorithm" >&2; exit 2 ;;
esac

# Stream Lustre metadata so even the 2 TiB case needs only one counter per server.
find "$data_dir" -type f -name '*.bin' -printf '%h\t%s\n' |
    awk -F '\t' -v servers="$servers" -v wanted="$expected_files" -v size="$expected_size" '
        {
            rank = $1
            sub(/^.*\//, "", rank)
            if (rank !~ /^server(0|[1-9][0-9]*)$/ || substr(rank, 7) + 0 >= servers) {
                unexpected++
                next
            }
            rank = substr(rank, 7) + 0
            count[rank]++
            bytes[rank] += $2
            if ($2 != size)
                wrong_size[rank]++
        }
        END {
            print "server\tfiles\texpected_files\tlogical_bytes\texpected_bytes\twrong_size_files"
            for (rank = 0; rank < servers; rank++) {
                printf "server%d\t%d\t%d\t%.0f\t%.0f\t%d\n", rank, count[rank], wanted, bytes[rank], wanted * size, wrong_size[rank]
                if (count[rank] != wanted || wrong_size[rank])
                    failed = 1
            }
            if (unexpected)
                printf "ERROR: %d files had unexpected server paths\n", unexpected > "/dev/stderr"
            if (failed || unexpected)
                print "ERROR: unexpected benchmark output. See placement.tsv." > "/dev/stderr"
            exit (failed || unexpected)
        }
    '
