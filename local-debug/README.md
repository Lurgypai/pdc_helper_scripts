# Run ew_enc locally

Run these commands from the root of the helper repository. The launcher uses
Bash, GNU coreutils, and a local MPI launcher. It starts one PDC server and uses
`mpiexec` for the clients. Build the PDC fork with MPI, tests, and the Libgcrypt
transforms enabled. The runner expects `ew_enc --version` to report `ew_enc 2`
and loads `../pdc-encryption/pdc_env.sh` by default. Use `PDC_ENV` for a
different environment file, or set `PDC_BIN_DIR` to the directory containing
`pdc_server`, `ew_enc`, and `close_server` from the same build.

## Test sweep

| Tier | Clients | Payload per case | Algorithms | What it checks |
| --- | --- | --- | --- | --- |
| Smoke | 1, 2, 4, 8, 16, 32 | 1 MiB per client | Plaintext, AES-256, ChaCha20 | MPI launch, region placement, verified readback, and shutdown with increasing client counts |
| Scaling | 1, 2, 4, 8, 16, 32 | 1 GiB at every rank count | Plaintext, AES-256, ChaCha20 | The effect of client count with a fixed workload |
| Capacity | 8, 16, 32 | 8, 32, 128 GiB, respectively | AES-256, ChaCha20 | Sustained encrypted I/O and resource use, ending at 4 GiB per client |

```bash
./local-debug/sweep.sh plan       # Print all 42 cases and their exact dimensions
./local-debug/sweep.sh smoke      # Default tier
./local-debug/sweep.sh scaling
./local-debug/sweep.sh capacity
./local-debug/sweep.sh all        # All tiers, sequentially
```

The largest case writes and reads 128 GiB of payload. It needs more than 128 GiB
of free storage and substantial RAM. The current PDC read path keeps transfer
buffers in flight, so peak memory consumption can be several times the payload.
The defaults for each write and read phase are in the plan. Use
`PDC_LOCAL_TIMEOUT` to override them and `PDC_LOCAL_CLOSE_TIMEOUT` for shutdown.

Sweep outputs go under `local-debug/runs/`, or under `PDC_LOCAL_RUN_ROOT`
if set. Each sweep writes `summary.tsv` with case exit codes and paths. Each
started run writes server and phase logs, `timings.tsv`, and `status.txt`.
Encrypted cases also record the ciphertext file count in `placement.tsv`.
The sweep removes benchmark data from successful cases to limit disk use and
retains their logs. Set `PDC_LOCAL_KEEP_DATA=1` to retain successful data as well.

## Run one case

```bash
./local-debug/run.sh none 2 2 1
./local-debug/run.sh aes256 2 2 1
./local-debug/run.sh chacha20 4 4 2
```

The arguments are algorithm, width in KiB, height in KiB, and client ranks.
Dimensions must be positive and even, and `height_k / 2` must be divisible
by the client ranks. The payload in MiB is
`(width_k / 2) * (height_k / 2)`. The runner accepts up to 32 client ranks
and 128 GiB. It verifies readback from disk and retains the data by default.
The encrypted server uses `PDC_TF_EW_KEY` when set or generates a temporary
key with `openssl rand -hex 32` for that run. Supply your own key if you
plan to read retained ciphertext after the server exits.

Set `MPIEXEC` to select another MPI launcher. Use `PDC_DEBUG=1` to see
additional PDC messages. Run one case at a time on each host because the PDC
instances use fixed loopback ports. On the Codex Linux sandbox with MPICH,
UCX and read-only `/dev/shm`, use:

```bash
export UCX_TLS=self,sysv MPIR_CVAR_NOLOCAL=1
```

## Debug an encrypted run with GDB

Run interactive GDB in a terminal where the OS permits `ptrace`.

Build a separate Debug tree against the existing local dependencies. Set
`MPICC` if your build uses a different MPI C compiler.

```bash
source local-debug/env.sh
debug_build="$PWD/deps/build-ew-enc-debug"
mkdir -p "$debug_build/tmp"
export TMPDIR="$debug_build/tmp"
cmake -S "$PDC_SRC_DIR" -B "$debug_build" \
  -DCMAKE_BUILD_TYPE=Debug -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_C_COMPILER="${MPICC:-mpicc}" -DCMAKE_PREFIX_PATH="$MERCURY_DIR" \
  -DBUILD_SHARED_LIBS=ON -DBUILD_TESTING=ON -DPDC_ENABLE_MPI=ON
cmake --build "$debug_build" -j4 --target pdc_server close_server ew_enc
PDC_BIN_DIR="$debug_build/bin" ./local-debug/run.sh aes256
```

For an interactive server session, use two terminals with the same PDC
environment and Debug binary directory. In the first terminal, start from
the helper repository root and create a fresh run directory:

```bash
source local-debug/env.sh
export PDC_BIN_DIR="$PWD/deps/build-ew-enc-debug/bin"
mkdir -p local-debug/runs
run_dir=$(mktemp -d "$PWD/local-debug/runs/gdb.XXXXXX")
printf '%s\n' "$run_dir"
cd "$run_dir"
mkdir -p pdc_tmp tmp
export PDC_TMPDIR=./pdc_tmp PDC_DATA_LOC=. TMPDIR="$PWD/tmp" PDC_DEBUG=1
export PDC_TF_EW_KEY=$(openssl rand -hex 32)
gdb --args "$PDC_BIN_DIR/pdc_server"
```

In GDB, enter `set breakpoint pending on`, `break pdc_tf_builtin_ew_encrypt`,
then `run`. Once the server is ready, run the client commands in the second
terminal. Replace the example directory with the printed path:

```bash
source local-debug/env.sh
export PDC_BIN_DIR="$PWD/deps/build-ew-enc-debug/bin"
cd /path/to/the/printed/run-directory
export PDC_TMPDIR=./pdc_tmp PDC_DATA_LOC=. TMPDIR="$PWD/tmp"
mpiexec -n 1 "$PDC_BIN_DIR/ew_enc" write gcrypt aes256 2 2
mpiexec -n 1 "$PDC_BIN_DIR/ew_enc" read gcrypt aes256 2 2
"$PDC_BIN_DIR/close_server"
```

For client-side debugging, start the server and substitute
`gdb --args "$PDC_BIN_DIR/ew_enc" write gcrypt aes256 2 2` for the
one-rank write command.
