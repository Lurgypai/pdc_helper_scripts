# Run ew_enc locally

Run these commands from the root of `pdc_helper_scripts`. The runner uses Bash,
GNU `timeout`, and the local MPI launcher. It starts one PDC server and uses
`mpiexec` for the benchmark clients.

Build the PDC fork with MPI, tests, and the Libgcrypt transforms enabled. If `pdc-encryption` is a sibling checkout, run
`(cd ../pdc-encryption && ./setup_pdc.sh)` once. The runner loads that build's
`pdc_env.sh` by default. Set `PDC_ENV` to use a different environment file, or
set `PDC_BIN_DIR` after sourcing your own environment. The binary directory
must contain `pdc_server`, `ew_enc`, and `close_server` from the same build.

```bash
./ew_encrypt_scripts/local/run.sh                   # Unencrypted baseline
./ew_encrypt_scripts/local/run.sh aes256 2 2 1      # AES-256
./ew_encrypt_scripts/local/run.sh chacha20 4 4 2    # ChaCha20, two client ranks
```

The arguments are the algorithm, width and height in KiB, and client rank
count. Both dimensions must be positive and even. Height divided by two gives
the number of chunk rows, which must be divisible by the client rank count.
Keep runs sequential because PDC uses fixed loopback ports. Encrypted runs use
`PDC_TF_EW_KEY` if set or generate a key with `openssl rand -hex 32` for that
server. The read verifies the decrypted data against the write pattern.

The runner prints its run directory under `ew_encrypt_scripts/local/runs/`.
Each run retains its data, server address file, and separate server, write,
read, and shutdown logs. `PDC_DEBUG=1` adds PDC debug logging.
`PDC_LOCAL_TIMEOUT` sets the timeout per client or shutdown command in seconds.
Set `MPIEXEC` to select a different local launcher.

On the Codex Linux sandbox with Unix sockets enabled and read-only
`/dev/shm`, the installed MPICH/UCX stack works with:

```bash
export UCX_TLS=self,sysv MPIR_CVAR_NOLOCAL=1
```

## Debug an encrypted run with GDB

Run interactive GDB in a terminal where the OS permits `ptrace`.

Build a separate Debug tree against the existing local dependencies. Set
`MPICC` if your build uses a different MPI C compiler.

```bash
source ew_encrypt_scripts/local/env.sh
debug_build="$PWD/deps/build-ew-enc-debug"
mkdir -p "$debug_build/tmp"
export TMPDIR="$debug_build/tmp"
cmake -S "$PDC_SRC_DIR" -B "$debug_build" \
  -DCMAKE_BUILD_TYPE=Debug -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_C_COMPILER="${MPICC:-mpicc}" -DCMAKE_PREFIX_PATH="$MERCURY_DIR" \
  -DBUILD_SHARED_LIBS=ON -DBUILD_TESTING=ON -DPDC_ENABLE_MPI=ON
cmake --build "$debug_build" -j4 --target pdc_server close_server ew_enc
PDC_BIN_DIR="$debug_build/bin" ./ew_encrypt_scripts/local/run.sh aes256
```

For an interactive server session, use two terminals with the same PDC
environment and Debug binary directory. In the first terminal, start from
the helper repository root and create a fresh run directory:

```bash
source ew_encrypt_scripts/local/env.sh
export PDC_BIN_DIR="$PWD/deps/build-ew-enc-debug/bin"
mkdir -p ew_encrypt_scripts/local/runs
run_dir=$(mktemp -d "$PWD/ew_encrypt_scripts/local/runs/gdb.XXXXXX")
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
source ew_encrypt_scripts/local/env.sh
export PDC_BIN_DIR="$PWD/deps/build-ew-enc-debug/bin"
cd /path/to/the/printed/run-directory
export PDC_TMPDIR=./pdc_tmp PDC_DATA_LOC=. TMPDIR="$PWD/tmp"
mpiexec -n 1 "$PDC_BIN_DIR/ew_enc" write gcrypt aes256 2 2
mpiexec -n 1 "$PDC_BIN_DIR/ew_enc" read gcrypt aes256 2 2
"$PDC_BIN_DIR/close_server"
```

With server caching enabled, the breakpoint can fire during shutdown when
the server flushes the data. A read before shutdown can hit the server
cache. Continue the server in GDB to let shutdown finish. To inspect the client instead, start the server directly and
substitute `gdb --args "$PDC_BIN_DIR/ew_enc" write gcrypt aes256 2 2`
for the one-rank write command.

In the tested PDC checkout, both AES-256 and ChaCha20 reach the server
transform but Libgcrypt reports `Missing key` on flush. The transform
allocates a key buffer without passing it to `enc_set_key`. The runner
reports this server-side failure even when the benchmark clients return
success.
