#!/bin/bash
# Source with an existing local build from the pdc-encryption repository.
if [[ -n ${PDC_ENV:-} ]]; then
    source "$PDC_ENV" || return
elif [[ -z ${PDC_SRC_DIR:-} && -z ${PDC_BIN_DIR:-} ]]; then
    _ew_enc_env="$(dirname -- "${BASH_SOURCE[0]}")/../../../pdc-encryption/pdc_env.sh"
    if [[ ! -r "$_ew_enc_env" ]]; then
        echo "Build pdc-encryption locally first or set PDC_ENV to its pdc_env.sh." >&2
        unset _ew_enc_env
        return 1
    fi
    source "$_ew_enc_env" || return
    unset _ew_enc_env
fi

if [[ -z ${PDC_BIN_DIR:-} ]]; then
    if [[ -z ${PDC_SRC_DIR:-} ]]; then
        echo "Set PDC_BIN_DIR to the PDC build's bin directory." >&2
        return 1
    fi
    PDC_BIN_DIR="$PDC_SRC_DIR/build/bin"
fi
export PDC_BIN_DIR
if ! PDC_BIN_DIR=$(cd -- "$PDC_BIN_DIR" && pwd -P); then
    echo "The PDC build's bin directory is missing. Build PDC with tests enabled." >&2
    return 1
fi
# Use the PDC libraries built beside these executables when running from a build tree.
if [[ -e "$PDC_BIN_DIR/libpdc.so" ]]; then
    export LD_LIBRARY_PATH="$PDC_BIN_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
for _ew_enc_program in pdc_server ew_enc close_server; do
    if [[ ! -x "$PDC_BIN_DIR/$_ew_enc_program" ]]; then
        echo "Missing executable: $PDC_BIN_DIR/$_ew_enc_program" >&2
        unset _ew_enc_program
        return 1
    fi
done
unset _ew_enc_program
export HG_TRANSPORT="${HG_TRANSPORT:-sockets}" HG_HOST="${HG_HOST:-lo}"
