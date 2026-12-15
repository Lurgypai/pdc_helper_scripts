#!/usr/bin/env python3
"""Discover and audit ew_enc repeat jobs, then summarize passing runs."""

import argparse
import csv
from datetime import date, datetime, timedelta
from pathlib import Path
import subprocess
import sys


def jobs_from_logs(results):
    jobs = {}
    oldest_log = date.today()
    for logs in results.glob("*/ewbench-repeat-*.*/logs"):
        job = logs.parent.parent.name
        if job.isdecimal():
            jobs[job] = logs.parent.name.rsplit(".", 1)[0]
            oldest_log = min(oldest_log, date.fromtimestamp(logs.stat().st_mtime))
    for log in (results / "slurm").glob("ewbench-repeat-*"):
        case, _, job = log.stem.rpartition("-")
        if log.suffix in (".out", ".err") and job.isdecimal():
            jobs.setdefault(job, case)
            oldest_log = min(oldest_log, date.fromtimestamp(log.stat().st_mtime))
    return jobs, oldest_log


def accounting(start, today):
    # NERSC limits each sacct query to 31 days. Leave a day for clock changes.
    limit = today + timedelta(days=1)
    states = {}
    while start < limit:
        end = min(start + timedelta(days=30), limit)
        start_arg = start.isoformat()
        end_arg = "now" if end == limit else end.isoformat()
        command = [
            "sacct", "-X", "-n", "-P", "-S", start_arg, "-E", end_arg,
            "--format=JobIDRaw,JobName%80,State%30,ExitCode",
        ]
        start = end
        try:
            result = subprocess.run(
                command, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                universal_newlines=True,
            )
        except OSError as error:
            print(f"Could not run sacct: {error}", file=sys.stderr)
            break
        except subprocess.CalledProcessError as error:
            print(f"Could not read Slurm accounting for {start_arg} to {end_arg}: "
                  f"{(error.stderr or str(error)).strip()}", file=sys.stderr)
            continue
        for fields in csv.reader(result.stdout.splitlines(), delimiter="|"):
            if len(fields) != 4:
                continue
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
    parser.add_argument("--since", metavar="YYYY-MM-DD", help="first day to search Slurm accounting")
    args = parser.parse_args()
    if not args.results.is_dir():
        parser.error(f"Results directory is unavailable: {args.results}")

    local_jobs, oldest_log = jobs_from_logs(args.results)
    today = date.today()
    start = min(today - timedelta(days=29), oldest_log - timedelta(days=1))
    if args.since:
        try:
            start = datetime.strptime(args.since, "%Y-%m-%d").date()
        except ValueError:
            parser.error("--since must be a date in YYYY-MM-DD format")
        if start > today:
            parser.error("--since cannot be in the future")
    job_states = accounting(start, today)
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
