#!/usr/bin/env python3
"""Summarize successful ew_enc benchmark cases as TSV on stdout."""

import argparse
import csv
from collections import defaultdict
from pathlib import Path
from statistics import median
import sys


def read_tsv(path):
    with path.open(newline="") as stream:
        return list(csv.DictReader(stream, delimiter="\t"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path, help="PDC_DATA_ROOT used to submit the cases")
    parser.add_argument("--stage", choices=("smoke", "calibrate", "ramp", "repeat", "controls"))
    parser.add_argument("--job-ids", nargs="+", type=int, help="include only these Slurm job IDs")
    args = parser.parse_args()
    groups = defaultdict(list)
    metadata_paths = args.results.glob("*/*/logs/case.tsv")
    if args.job_ids:
        metadata_paths = (
            path
            for job_id in dict.fromkeys(args.job_ids)
            for path in (args.results / str(job_id)).glob("*/logs/case.tsv")
        )
    for metadata in metadata_paths:
        logs = metadata.parent
        status = logs / "status.txt"
        if not status.is_file() or status.read_text().strip() != "PASS":
            continue
        (case,) = read_tsv(metadata)
        if args.stage and case["stage"] != args.stage:
            continue
        nodes = int(case["nodes"])
        servers = int(case.get("servers", nodes))
        clients = int(case.get("clients", nodes * 63))
        times = {
            row["phase"]: float(row["elapsed_seconds"])
            for row in read_tsv(logs / "timings.tsv")
            if row["exit_code"] == "0"
        }
        key = (
            case["stage"], case["algorithm"], nodes, int(case["payload_mib"]),
            case["mode"], case["bin_dir"], case["stripe_setting"], case.get("build_id", "unrecorded"),
            servers, clients,
        )
        groups[key].append(times)

    if not groups:
        print(f"No successful benchmark cases found under {args.results}", file=sys.stderr)
        return 1

    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow((
        "stage", "algorithm", "nodes", "payload_gib", "mode", "bin_dir", "stripe_setting", "build_id",
        "runs", "write_gib_s_median", "write_gib_s_min", "write_gib_s_max", "write_gib_s_per_server_median",
        "read_gib_s_median", "shutdown_s_median", "write_to_shutdown_gib_s_median",
        "servers_per_node", "clients_per_node",
        "api_return_gib_s_median", "api_return_gib_s_min", "api_return_gib_s_max",
        "native_complete_gib_s_median", "native_complete_gib_s_min", "native_complete_gib_s_max",
    ))
    for key, runs in sorted(groups.items()):
        stage, algorithm, nodes, payload_mib, mode, bin_dir, stripe, build_id, servers, clients = key
        payload_gib = payload_mib / 1024
        exact_gib = f"{payload_gib:.10f}".rstrip("0").rstrip(".")
        write_rates = rates(payload_gib, runs, "write")
        api_rates = rates(payload_gib, runs, "api_return")
        completion_rates = rates(payload_gib, runs, "native_complete")
        writer.writerow((
            stage, algorithm, nodes, exact_gib, mode, bin_dir, stripe, build_id, len(runs),
            statistic(write_rates, median), statistic(write_rates, min), statistic(write_rates, max),
            statistic([rate / servers for rate in write_rates], median),
            statistic(rates(payload_gib, runs, "read"), median),
            statistic([run["shutdown"] for run in runs], median),
            statistic(rates(payload_gib, runs, "write_to_shutdown"), median),
            servers // nodes, clients // nodes,
            statistic(api_rates, median), statistic(api_rates, min), statistic(api_rates, max),
            statistic(completion_rates, median), statistic(completion_rates, min),
            statistic(completion_rates, max),
        ))
    return 0


def rates(payload_gib, runs, phase):
    return [payload_gib / run[phase] for run in runs if run.get(phase, 0) > 0]


def statistic(values, function):
    return f"{function(values):.3f}" if values else "NA"


if __name__ == "__main__":
    sys.exit(main())
