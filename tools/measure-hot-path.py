"""Measure the existing routed dual-IOC scenario on Linux, from the repo root."""

import argparse
from collections import defaultdict
from contextlib import suppress
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import tarfile
from time import monotonic_ns


def capture(command):
    return subprocess.check_output(command, text=True).strip()


def distribution(values):
    values = sorted(values)
    return dict(
        samples=len(values),
        **{name: values[math.ceil(len(values) * fraction) - 1] / 1000
           for name, fraction in (("p50_us", .5), ("p99_us", .99), ("p99_9_us", .999))},
    )


def collect(log, stages, sizes):
    rows = defaultdict(list)
    drops = []
    for line in log.splitlines():
        if line.startswith("hot_path "):
            _, stage, start, end, value = line.split()
            rows[stage].append((int(start), int(end), int(value)))
        elif line.startswith("hot_path_dropped "):
            drops.append(int(line.split()[1]))
    if drops != [0, 0]:
        raise SystemExit(f"expected complete Writer/Host and Gateway traces, got {drops}")
    windows = rows["scenario_window"]
    if (len(windows) != 1 or len(rows["python_decision"]) != 2 or
            len(rows["trade_to_writer_and_host_complete"]) != 6 or
            any(len(rows[stage]) != 4 for stage in (
                "dispatch_evidence_encode", "dispatch_evidence_socket_write",
                "dispatch_evidence_socket_read", "dispatch_evidence_decode",
                "gateway_attempt_commit", "writer_receipt_commit",
            ))):
        raise SystemExit("incomplete routed dispatch trace")
    window_start, window_end, _ = windows[0]
    trades = {step: start for start, _, step in rows["trade_to_writer_and_host_complete"]}
    for write, read in zip(rows["dispatch_evidence_socket_write"], rows["dispatch_evidence_socket_read"]):
        start, _, sent = write
        _, end, received = read
        if sent != received or not window_start <= start <= end <= window_end:
            raise SystemExit("evidence transfer trace did not match the serial dispatch")
        stages["dispatch_evidence_socket_transfer"].append(end - start)
    for _, end, command in rows["gateway_attempt_commit"]:
        stages["canonical_trade_to_gateway_attempt_committed"].append(end - trades[5 if command <= 2 else 6])
    for start, end, step in rows["trade_to_writer_and_host_complete"]:
        candidates = [finish for _, finish, _ in rows["python_decision"] if start <= finish <= end]
        if step in (5, 6):
            stages["canonical_trade_to_validated_candidate"].append(max(candidates) - start)
        else:
            stages["canonical_trade_no_intent_to_pump_complete"].append(end - start)
    for stage, entries in rows.items():
        stages[stage].extend(end - start for start, end, _ in entries if window_start <= start <= end <= window_end)
    sizes.extend(size for _, _, size in rows["dispatch_evidence_encode"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scenario", type=Path)
    parser.add_argument("ringwin", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--runs", type=int, default=20)
    parser.add_argument("--source-archive", type=Path, help="git archive used to populate the working directory")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    scenario, ringwin = (path.resolve() for path in (args.scenario, args.ringwin))
    args.output.mkdir(parents=True)
    stages, sizes = defaultdict(list), []
    if args.source_archive:
        with tarfile.open(args.source_archive) as archive:
            revision = archive.pax_headers["comment"]
        worktree = None
        source_archive_sha256 = hashlib.sha256(args.source_archive.read_bytes()).hexdigest()
    else:
        revision = capture(["git", "rev-parse", "HEAD"])
        worktree = capture(["git", "status", "--porcelain"])
        source_archive_sha256 = None
    metadata = dict(
        revision=revision,
        worktree=worktree,
        source_archive_sha256=source_archive_sha256,
        os=platform.platform(),
        machine=platform.node(),
        logical_cpus=os.cpu_count(),
        cpu=capture(["lscpu"]),
        filesystems=capture(["df", "-T", ".", ".scratch/build"]),
        python=sys.version,
        binaries_sha256={path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in (scenario, ringwin)},
        runs=args.runs,
    )
    (args.output / "environment.json").write_text(json.dumps(metadata, indent=2) + "\n")
    command = [scenario, sys.executable, ringwin, "--routed-dual-ioc-only"]
    env = dict(os.environ, RINGWIN_HOT_PATH_BASELINE="1")
    beginning = monotonic_ns()
    with (args.output / "trace.log").open("w") as raw:
        for index in range(args.runs):
            raw.write(f"run {index + 1}\n")
            raw.flush()
            offset = raw.tell()
            with subprocess.Popen(command, env=env, stdout=raw, stderr=subprocess.STDOUT,
                                  start_new_session=True) as process:
                try:
                    status = process.wait(timeout=120)
                    if status:
                        raise subprocess.CalledProcessError(status, command)
                except BaseException:
                    with suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)
                    raise
            with (args.output / "trace.log").open() as recorded:
                recorded.seek(offset)
                collect(recorded.read(), stages, sizes)
    elapsed = monotonic_ns() - beginning
    active = sum(stages["scenario_window"]) / 1e9
    summary = dict(
        concurrency=dict(writers=1, python_hosts=1, gateways=1, active_scenarios=1),
        backlog_bounds=dict(offered_waiting_trades=0, commands_per_pair=2, in_flight_dispatch=1),
        elapsed_seconds=elapsed / 1e9,
        active_seconds=active,
        trades_per_active_second=args.runs * 6 / active,
        commands_per_active_second=args.runs * 4 / active,
        dispatch_evidence_bytes=dict(min=min(sizes), max=max(sizes), samples=len(sizes)),
        stages={stage: distribution(values) for stage, values in sorted(stages.items())},
    )
    (args.output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


if __name__ == "__main__":
    main()
