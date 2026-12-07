#!/bin/bash

prev_jid=""

for nodes in 64; do
    if [ -z "$prev_jid" ]; then
        # Submit the first job with no dependency
        jid=$(TRANSFORM=zfp sbatch --nodes=$nodes ew_enc-job.sh | awk '{print $4}')
    else
        # Submit subsequent jobs dependent on previous
        jid=$(TRANSFORM=zfp sbatch --nodes=$nodes --dependency=afterok:$prev_jid ew_enc-job.sh | awk '{print $4}')
    fi
    echo "Submitted job $jid with $nodes nodes"
    prev_jid=$jid
done
