#!/usr/bin/env python3
"""Discover and audit ew_enc repeat jobs, then summarize passing runs."""

import argparse
import csv
from pathlib import Path
import subprocess
import sys


def jobs_from_logs(results):
    jobs = {}
    for logs in results.glob("*/ewbench-repeat-*.*/logs"):
        job = logs.parent.parent.name
        if job.isdecimal():
            jobs[job] = logs.parent.name.rsplit(".", 1)[0]
    for log in (results / "slurm").glob("ewbench-repeat-*"):
        case, _, job = log.stem.rpartition("-")
        if log.suffix in (".out", ".err") and job.isdecimal():
            jobs.setdefault(job, case)
    return jobs


def accounting():
    command = [
        "sacct", "-X", "-n", "-P", "-S", "1970-01-02",
        "--format=JobIDRaw,JobName%80,State%30,ExitCode",
    ]
    try:
        result = subprocess.run(
            command, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            universal_newlines=True,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"Could not read Slurm accounting: {getattr(error, 'stderr', None) or error}",
              file=sys.stderr)
        return {}
    states = {}
    for fields in csv.reader(result.stdout.splitlines(), delimiter="|"):
        if len(fields) == 4:
            job, case, state, exit_code = (field.strip() for field in fields)
            if job.isdecimal() and case.startswith("ewbench-repeat-"):
                states[job] = (case, state, exit_code)
    return states


def benchmark_status(results, job):
    log_dirs = list((results / job).glob("ewbench-repeat-*.*/logs"))
    if len(log_dirs) != 1:
        return "MISSING logs" if not log_dirs else "MULTIPLE log directories", results / job
    logs = log_dirs[0]
    status_file = logs / "status.txt"
    if not status_file.is_file():
        return "MISSING status.txt", logs
    status = status_file.read_text().strip()
    if status == "PASS":
        for name in ("case.tsv", "timings.tsv", "placement.tsv"):
            if not (logs / name).is_file():
                return f"MISSING {name}", logs
        with (logs / "case.tsv").open(newline="") as stream:
            case = next(csv.DictReader(stream, delimiter="\t"), {})
        if case.get("stage") != "repeat" or case.get("job_id") != job:
            return "MISMATCH in case.tsv", logs
    return status or "EMPTY status.txt", logs


def audit_result(status, state, exit_code):
    failure = state.partition(" ")[0] in {
        "CANCELLED", "DEADLINE", "FAILED", "NODE_FAIL", "OUT_OF_MEMORY", "PREEMPTED", "TIMEOUT",
    }
    if status.startswith("FAIL") or failure or exit_code not in ("-", "0:0"):
        return "FAIL"
    if status == "PASS" and state == "COMPLETED" and exit_code == "0:0":
        return "PASS"
    if status == "PASS" and state == "UNKNOWN":
        return "LOGS_ONLY"
    return "REVIEW"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path, help="PDC_DATA_ROOT used to submit the jobs")
    args = parser.parse_args()
    if not args.results.is_dir():
        parser.error(f"Results directory is unavailable: {args.results}")

    local_jobs = jobs_from_logs(args.results)
    job_states = accounting()
    jobs = sorted(local_jobs.keys() | job_states.keys(), key=int)
    audit = csv.writer(sys.stderr, delimiter="\t", lineterminator="\n")
    audit.writerow(("job_id", "case", "slurm_state", "slurm_exit", "benchmark_status", "result", "logs"))
    passed = []
    for job in jobs:
        case, state, exit_code = job_states.get(job, (local_jobs.get(job, ""), "UNKNOWN", "-"))
        status, logs = benchmark_status(args.results, job)
        result = audit_result(status, state, exit_code)
        if result in ("PASS", "LOGS_ONLY"):
            passed.append(job)
        audit.writerow((job, case, state, exit_code, status, result, logs))

    print(f"{len(passed)} of {len(jobs)} repeat jobs included in the summary.", file=sys.stderr)
    if not passed:
        return 0
    summary = Path(__file__).with_name("summarize.py")
    result = subprocess.run(
        [sys.executable, str(summary), str(args.results), "--stage", "repeat", "--job-ids", *passed],
        check=False,
    )
    return result.returncode


if __name__ == "__main__":
    sys.exit(main())
