#!/bin/bash

#SBATCH --nodes=8
#SBATCH --ntasks-per-node=64
#SBATCH --cpus-per-task=1
#SBATCH --account=m2621
#SBATCH --time=00:30:00
#SBATCH --constraint=cpu
#SBATCH --qos=debug

set -euo pipefail

# Set environment variables
export TRANSFORM=ew_enc
export NUM_NODES=$SLURM_JOB_NUM_NODES
export DATA_SERVERS_PER_NODE=1
export CLIENTS_PER_NODE=63
export SERVER_TOTAL_TASKS=$((NUM_NODES * DATA_SERVERS_PER_NODE))
export CLIENT_TOTAL_TASKS=$((NUM_NODES * CLIENTS_PER_NODE))
export BIN_DIR=/pscratch/sd/k/keeganih/code/pdc-encryption/source/pdc/build/bin
export PDC_DATA_LOC=/pscratch/sd/k/keeganih/code/pdc-encryption/install/pdc
export PDC_LUSTRE_STRIPE_SIZE=8
export SUPERCOMPUTER=perlmutter

# Print them
echo "NUM_NODES=$NUM_NODES"
echo "DATA_SERVERS_PER_NODE=$DATA_SERVERS_PER_NODE"
echo "CLIENTS_PER_NODE=$CLIENTS_PER_NODE"
echo "SERVER_TOTAL_TASKS=$SERVER_TOTAL_TASKS"
echo "CLIENT_TOTAL_TASKS=$CLIENT_TOTAL_TASKS"
echo "PDC_LUSTRE_STRIPE_SIZE=$PDC_LUSTRE_STRIPE_SIZE"

echo "removing old logs"
rm -rf $BIN_DIR/*.err
rm -rf $BIN_DIR/*.log

echo "running server script"
time ./srun_server.sh ew_enc

echo "running client script"
time ./srun_client.sh ew_enc

echo "closing server script"
time ./srun_close_server.sh ew_enc

#echo "logging data dir"
#find $PDC_DATA_LOC/pdc_data -type f -exec sh -c '
#  for f do
#    s=$(stat -c %s "$f")
#    si=$(lfs getstripe "$f" 2>/dev/null)
#    c=$(echo "$si" | awk "/lmm_stripe_count/ {print \$2}")
#    sz=$(echo "$si" | awk "/lmm_stripe_size/ {print \$2}")
#    o=$(echo "$si" | awk "/^[[:space:]]*[0-9]+[[:space:]]/ {print \$1}" | paste -sd, -)
#    echo -e "$f\t$s\t${c:-N/A}\t${sz:-N/A}\t${o:-N/A}"
#  done
#
#sh {} +

mkdir -p ./$TRANSFORM/$SLURM_JOB_ID
mv *.out ./$TRANSFORM/$SLURM_JOB_ID
cp $BIN_DIR/*.log ./$TRANSFORM/$SLURM_JOB_ID
cp $BIN_DIR/*.err ./$TRANSFORM/$SLURM_JOB_ID
