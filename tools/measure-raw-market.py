"""Capture live OKX books through the existing public scanner worker."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import math
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))

from opportunity_scanner.scanner_runtime import OkxScannerAdapter, PublicTransport
from strategy_instance import NativeAuthority


@contextmanager
def worker(binary, directory, config):
    with subprocess.Popen([binary, directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        node = NativeAuthority(process, timeout=15)
        try:
            if not node.request(config)["ready"]:
                raise RuntimeError("scanner worker did not become ready")
            yield node
            process.stdin.close()
            if process.wait(timeout=10):
                raise RuntimeError("scanner worker exited unsuccessfully")
        finally:
            if process.poll() is None:
                process.kill()
            node.pipes.close()


def submit(node, session, sequence, operation, payload, received=None):
    monotonic, utc = received or (time.monotonic_ns(), time.time_ns())
    result = node.request(dict(schema=1, session=session, sequence=sequence, operation=operation,
                               epoch=1, monotonic_ns=monotonic, utc_ns=utc, payload=payload))
    if result["sequence"] != sequence or result.get("failure") or result.get("capture_failed") or result.get("capture_full"):
        raise RuntimeError(f"scanner rejected {operation}: {result}")
    return result


def percentiles(values):
    values = sorted(values)
    return {label: values[math.ceil(fraction * len(values)) - 1] / 1e6
            for label, fraction in (("p50", .5), ("p99", .99), ("p99_9", .999))}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--frames", type=int, default=100)
    args = parser.parse_args()
    if not 1 <= args.frames <= 100:
        parser.error("use 1 to 100 frames within the capture budget")
    binary, root = args.binary.resolve(), args.output.resolve()
    root.mkdir()
    adapter, transport = OkxScannerAdapter(), PublicTransport()
    symbol = "BTC-USDT"
    metadata = adapter.request(transport, "metadata", "production", "spot", symbol)
    base = dict(schema=1, venue=1, environment="production", instrument=1, rules_version=1, tick="1", lot="1")
    with worker(binary, root / "discovery", dict(base, session=1, discovery=True, discovery_product="spot")) as node:
        items = submit(node, 1, 1, "discover", metadata)["items"]
        item, = (row["item"] for row in items if row["item"] and row["item"]["symbol"] == symbol)
    instrument, rules_version, binding = adapter.rule_binding(item)
    config = dict(base, session=2, instrument=instrument, rules_version=rules_version, tick=item["tick"],
                  lot=item["lot"], minimum_size=item["minimum_size"], okx_binding=binding,
                  okx_specification=item)
    endpoint = adapter.depth_streams["production"]
    captures = []
    raw_path = root / "raw"
    with worker(binary, raw_path, config) as node, PublicTransport.open_depth_stream(endpoint) as socket:
        submit(node, 2, 1, "metadata", metadata)
        socket.send(json.dumps(dict(op="subscribe", args=[dict(channel="books", instId=symbol)])))
        ack = socket.recv(timeout=10)
        if json.loads(ack).get("event") != "subscribe":
            raise RuntimeError(f"subscription refused: {ack}")
        submit(node, 2, 2, "subscribe", ack)
        with (root / "samples.jsonl").open("w") as sample_file:
            for sequence in range(3, 3 + args.frames):
                wait_start = time.monotonic_ns()
                payload = socket.recv(timeout=10)
                received = (time.monotonic_ns(), time.time_ns())
                action = json.loads(payload)["action"]
                if action != ("snapshot" if sequence == 3 else "update"):
                    raise RuntimeError(f"unexpected book action {action}")
                result = submit(node, 2, sequence, "book", payload, received)
                complete = time.monotonic_ns()
                digest = hashlib.sha256(payload.encode()).hexdigest()
                if not result["healthy"] or not result["depth"] or result["raw_sha256"] != digest:
                    raise RuntimeError("raw capture and canonical Book did not agree")
                sample = dict(sequence=sequence, action=action, wait_start_ns=wait_start,
                              received_ns=received[0], received_utc_ns=received[1], completed_ns=complete,
                              raw_bytes=len(payload.encode()), raw_sequence=result["raw_sequence"],
                              raw_sha256=digest, canonical_depth_sha256=hashlib.sha256(bytes.fromhex(result["depth"])).hexdigest())
                captures.append(sample)
                sample_file.write(json.dumps(sample) + "\n")
    audit = json.loads(subprocess.check_output([binary, raw_path, "2"]))
    last = json.loads(subprocess.check_output([binary, raw_path, "2", str(captures[-1]["raw_sequence"])]))
    if (audit["captures"] != args.frames + 2 or audit["incomplete_tail"] or last["payload"] != payload
            or last["raw_sha256"] != captures[-1]["raw_sha256"]):
        raise RuntimeError("committed RawIngress did not recover the expected captures")
    elapsed = (captures[-1]["completed_ns"] - captures[0]["wait_start_ns"]) / 1e9
    report = dict(endpoint=endpoint, symbol=symbol, frames=len(captures), elapsed_seconds=elapsed,
                  frames_per_second=len(captures) / elapsed, audit=audit,
                  receipt_to_book_response_ms=percentiles([row["completed_ns"] - row["received_ns"] for row in captures]),
                  blocking_recv_ms=percentiles([row["received_ns"] - row["wait_start_ns"] for row in captures]))
    (root / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
