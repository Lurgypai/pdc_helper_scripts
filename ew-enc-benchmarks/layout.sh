#!/usr/bin/env bash

# Reserve both hardware threads of each Perlmutter CPU core for one rank.
readonly EW_BENCH_SERVERS_PER_NODE=4
readonly EW_BENCH_CLIENTS_PER_NODE=64
readonly EW_BENCH_CPUS_PER_TASK=2
