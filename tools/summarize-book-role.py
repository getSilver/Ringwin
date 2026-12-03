"""Summarize Linux Book replay and native pair measurements from role traces."""

import argparse
from collections import defaultdict
from dataclasses import dataclass
import json
import math
from pathlib import Path


@dataclass
class Trace:
    stage: str
    start: int
    end: int
    value: int


def read_trace(path):
    lines = path.read_text().splitlines()
    if [line for line in lines if line.startswith("hot_path_dropped ")] != ["hot_path_dropped 0"]:
        raise ValueError(f"incomplete trace in {path}")
    for line in lines:
        if line.startswith("hot_path "):
            _, stage, start, end, value = line.split()
            yield Trace(stage, int(start), int(end), int(value))


def percentiles(values):
    values = sorted(values)
    return dict(n=len(values), **{
        name: round(values[math.ceil(fraction * len(values)) - 1] / 1e6, 3)
        for name, fraction in (("p50", .50), ("p99", .99), ("p99.9", .999))
    })


def read_json(path):
    return json.loads(path.read_text())


def stages_between(trace, stage, start, end):
    return [sample for sample in trace if sample.stage == stage and start <= sample.start <= sample.end <= end]


def summarize(runs, native):
    stages = defaultdict(list)
    input_hashes = set()
    evidence_bytes = []
    request_hashes = set()
    high_water = []
    host_pending_facts = []
    elapsed = frames = commands = 0
    filled_orders = []
    fills = []
    for run in runs:
        engine = list(read_trace(run / "engine.log"))
        gateway = list(read_trace(run / "gateway.log"))
        ready, = [row for row in gateway if row.stage == "okx_fixture_request_ready"]
        attempts = [row for row in gateway if row.stage == "gateway_attempt_commit"]
        if len(attempts) != 2:
            raise ValueError(f"expected two send attempts in {run}")
        commands += len(attempts)
        received = [row for row in gateway if row.stage in (
            "snapshot_socket_read", "dispatch_evidence_socket_read")]
        evidence_bytes.append(sum(row.value for row in received))
        if native:
            row = read_json(run / "native-sample.json")
            input_hashes.add(tuple(row["frames_sha256"]))
            start, ack, settled = (row[key] for key in ("started_ns", "admitted_ns", "finished_ns"))
            ingress, = stages_between(engine, "engine_canonical_commit", start, ack)
            _, admission, *_ = stages_between(engine, "writer_candidate_copy", ingress.start, ingress.end)
            book_commit, *_, intent_commit = stages_between(engine, "writer_sync_commit", ingress.start, ingress.end)
            stages["core_book_to_native_admission"].append(admission.start - ingress.start)
            stages["committed_book_to_native_admission"].append(admission.start - book_commit.end)
            stages["native_admission_to_sync"].append(intent_commit.end - admission.start)
            stages["native_submit_to_ack"].append(ack - start)
            stages["native_ack_to_gateway_request"].append(ready.end - ack)
            frames += 1
            elapsed += settled - start
            filled_orders.append(row["filled_orders"])
            fills.append(row["fills"])
        else:
            rows = read_json(run / "samples.json")
            summary = read_json(run / "summary.json")
            input_hashes.add(tuple(row["raw_sha256"] for row in rows))
            request_hashes.add(summary["okx_request_sha256"])
            high_water.append(summary["queue_high_water"])
            frames += len(rows)
            if "filled_orders" in summary:
                filled_orders.append(summary["filled_orders"])
                fills.append(summary["committed_fills"])
            start = rows[0]["enqueued_ns"]
            settled = rows[0]["receipts_committed_ns"]
            elapsed += rows[-1]["finished_ns"] - start
            for row in rows:
                enqueued, began, normalized, ack = (row[key] for key in (
                    "enqueued_ns", "started_ns", "normalized_ns", "finished_ns"))
                stages["queue_wait"].append(began - enqueued)
                stages["scanner_to_canonical"].append(normalized - began)
                stages["canonical_to_ack"].append(ack - normalized)
                canonical = stages_between(engine, "engine_canonical_commit", normalized, ack)
                stages["market_engine_commit"].extend(span.end - span.start for span in canonical)
                if row["receipts_committed_ns"] is None:
                    pump = stages_between(engine, "engine_host_pump", normalized, ack)
                    if pump:
                        stages["baseline_core_no_candidate"].append(
                            max(span.end for span in pump) - canonical[0].start)
            candidate, = stages_between(engine, "python_decision", rows[0]["normalized_ns"], settled)
            ingress = stages_between(engine, "engine_canonical_commit", rows[0]["normalized_ns"], candidate.start)[0]
            stages["core_book_to_python_candidate"].append(candidate.end - ingress.start)
            observed = rows[0].get("candidate_committed_ns")
            if observed is not None:
                stages["python_candidate_to_commit_observed"].append(observed - candidate.end)
        stages["input_to_fixture_request"].append(ready.end - start)
        stages["input_to_settled"].append(settled - start)
        accepted = max(row.end for row in gateway if row.stage == "gateway_accepted_commit")
        receipts = stages_between(engine, "engine_canonical_commit", accepted, settled)
        stages["last_gateway_accepted_to_settled"].append(settled - accepted)
        stages["receipt_engine_commit"].extend(row.end - row.start for row in receipts)
        engine_end = settled if native else rows[-1]["finished_ns"]
        replay = stages_between(engine, "host_committed_replay", start, engine_end)
        if replay:
            host_pending_facts.append(max(row.value for row in replay))
        for row in engine:
            if row.stage != "engine_canonical_commit" and start <= row.start <= row.end <= engine_end:
                stages[row.stage].append(row.end - row.start)
        for row in gateway:
            stages[row.stage].append(row.end - row.start)

    summary = dict(runs=len(runs), frames=frames, commands=commands,
                   filled_orders=sum(filled_orders) if filled_orders else None,
                   fills=sum(fills) if fills else None, window_s=elapsed / 1e9,
                   frames_per_second=frames * 1e9 / elapsed, commands_per_second=commands * 1e9 / elapsed,
                   queue_high_water_per_run=high_water, input_sha256=sorted(input_hashes),
                   request_sha256=sorted(request_hashes), gateway_evidence_bytes_per_group=evidence_bytes,
                   stages={key: percentiles(value) for key, value in sorted(stages.items())})
    if host_pending_facts:
        summary["host_max_pending_facts_per_run"] = host_pending_facts
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runs", nargs="+", type=Path)
    parser.add_argument("--native", action="store_true")
    args = parser.parse_args()
    print(json.dumps(summarize(args.runs, args.native), indent=2))


if __name__ == "__main__":
    main()
