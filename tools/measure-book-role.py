"""Replay captured OKX Book updates through the Linux Engine role."""
import argparse
from collections import deque
from contextlib import ExitStack
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
from threading import Condition, Thread
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))
from verify_production_strategy_chain import configure_host
import verify_production_strategy_chain as fixture
from verify_production_venue_recovery import role, read_committed
from venue_recovery import _receive
from venue_dispatch import relay_committed_commands

# TradingShard's stable journal EventKind values.
HOST_ACTIVATED_FACT = 11
ORDER_COMMAND_FACT = 26
ORDER_DISPATCHED_FACT = 27
FILL_FACT = 31
ORDER_FILLED_FACT = 35
OMS_INTENT_GROUP_FACT = 38

spec = importlib.util.spec_from_file_location("raw_measurement", ROOT / "tools/measure-raw-market.py")
raw_measurement = importlib.util.module_from_spec(spec)
spec.loader.exec_module(raw_measurement)

STRATEGY = '''
import json
from strategy_api import IntentGroup, OrderIntent
from strategy_host import decode_depth_snapshot

def validate_config(config):
    assert config == b"{}"

def create(context, config):
    return Strategy()

class Strategy:
    def restore(self, state):
        self.next_intent_sequence = json.loads(state)["next"]

    def snapshot(self):
        return json.dumps({"next": self.next_intent_sequence}, separators=(",", ":")).encode()

    def validate(self):
        assert self.next_intent_sequence >= 7

    def on_event(self, event):
        book = decode_depth_snapshot(event.payload_bytes)
        if book["sequence"] != TRIGGER_SEQUENCE or self.next_intent_sequence != 7:
            return ()
        self.next_intent_sequence += 1
        return (OrderIntent(7, 10, 20, book["instrument"], "buy", "ioc", False, 1, 100),)
'''


def recover_frame(scanner, archive, sequence):
    return json.loads(subprocess.check_output([scanner, archive / "raw", "2", str(sequence)]))


def canonical(node, index, op, frame):
    result = raw_measurement.submit(node, 2, index, op, frame["payload"],
                                    (frame["visible_at_ns"], frame["utc_ns"]))
    return [bytes.fromhex(item) for item in result["canonical_frames"]]


def send_frame(connection, frame):
    connection.sendall(struct.pack("<I", len(frame)) + frame)


def count_facts(records, kind):
    return sum(struct.unpack_from("<H", row)[0] == kind for row in records)


def wait_for_facts(connection, cursor, kind, count):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        cursor, records = read_committed(connection, cursor)
        count -= count_facts(records, kind)
        if count <= 0:
            return cursor
        time.sleep(0.001)
    raise RuntimeError(f"Writer did not commit fact kind {kind}")


def replay(connection, node, frames, speed, gateway):
    queue = deque()
    ready = Condition()
    capacity = len(frames)
    high_water = 0
    offered = time.monotonic_ns()
    zero = frames[0]["visible_at_ns"]
    done = False

    def produce():
        nonlocal high_water, done
        for index, frame in enumerate(frames, 4):
            due = offered + int((frame["visible_at_ns"] - zero) / speed)
            time.sleep(max(0, (due - time.monotonic_ns()) / 1e9))
            with ready:
                queue.append((index, time.monotonic_ns(), frame))
                high_water = max(high_water, len(queue))
                ready.notify()
        with ready:
            done = True
            ready.notify()

    thread = Thread(target=produce)
    thread.start()
    samples = []
    try:
        while True:
            with ready:
                ready.wait_for(lambda: queue or done)
                if not queue:
                    break
                index, enqueued, frame = queue.popleft()
                started = time.monotonic_ns()
            events = canonical(node, index, "book", frame)
            normalized = time.monotonic_ns()
            if not events:
                raise RuntimeError("Book update emitted no canonical records")
            barriers = []
            for event in events:
                connection.sendall(b"I")
                send_frame(connection, event)
                barrier, extra = struct.unpack("<QI", _receive(connection, 12))
                if extra:
                    raise RuntimeError("unexpected Engine acknowledgment")
                barriers.append(barrier)
            finished = time.monotonic_ns()
            candidate_committed = None
            candidate_barrier = None
            receipts = None
            if index == 4:
                candidate_kind = ORDER_COMMAND_FACT if gateway is None else OMS_INTENT_GROUP_FACT
                candidate_barrier = wait_for_facts(connection, barriers[0], candidate_kind, 1)
                candidate_committed = time.monotonic_ns()
                if gateway is not None:
                    relay_committed_commands(connection, gateway, (1, 2))
                    receipts = time.monotonic_ns()
            samples.append(dict(raw_sha256=frame["raw_sha256"], frame=index, barriers=barriers,
                                enqueued_ns=enqueued, started_ns=started, normalized_ns=normalized,
                                finished_ns=finished, candidate_committed_ns=candidate_committed,
                                candidate_barrier=candidate_barrier,
                                receipts_committed_ns=receipts))
    finally:
        thread.join()
    return samples, high_water, capacity


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("engine", "provision", "scanner", "archive", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--speed", type=float, default=1)
    parser.add_argument("--dispatch", action="store_true")
    args = parser.parse_args()
    if args.speed <= 0:
        parser.error("speed must be positive")
    engine, provision, scanner, archive, root = (getattr(args, name).resolve()
        for name in ("engine", "provision", "scanner", "archive", "output"))
    root.mkdir()
    core = root / "core"
    core.mkdir()
    result = subprocess.run([provision, core, "--with-recovery"], check=True, text=True, capture_output=True)
    cursor = int(result.stderr.strip().split("=")[-1])
    cfg_path = core / "engine.json"
    cfg = json.loads(cfg_path.read_text())
    cfg["recovery_sources"] = [dict(venue=1, raw_stream=2, session=2)]
    cfg_path.write_text(json.dumps(cfg))
    metadata, ack = (recover_frame(scanner, archive, sequence) for sequence in (2, 4))
    config = json.loads(metadata["metadata"])["configuration"]
    config.update(instrument=101, rules_version=1, export_canonical=True)
    config["okx_binding"]["instrument"] = 101
    lines = (archive / "samples.jsonl").read_text().splitlines()
    frames = [recover_frame(scanner, archive, row["raw_sequence"])
              for row in map(json.loads, lines[:21])]
    trigger = json.loads(frames[1]["payload"])["data"][0]["seqId"]
    fixture.FIXTURE = STRATEGY.replace("TRIGGER_SEQUENCE", str(trigger))
    if args.dispatch:
        fixture.FIXTURE = fixture.FIXTURE.replace("self.next_intent_sequence += 1", "self.next_intent_sequence += 2")
        fixture.FIXTURE = fixture.FIXTURE.replace(
            'return (OrderIntent(7, 10, 20, book["instrument"], "buy", "ioc", False, 1, 100),)',
            'return (IntentGroup((OrderIntent(7, 10, 20, book["instrument"], "buy", "ioc", False, 10000, 100), '
            'OrderIntent(8, 10, 30, 102, "sell", "ioc", False, 10000, 100))),)')
    configure_host(core, root, cursor)
    if args.dispatch:
        request_path = root / "host-request.json"
        request = json.loads(request_path.read_text())
        request["binding"]["scopes"].append(dict(exchange_account=f"{30:032x}", instrument=f"{102:032x}"))
        request["manifest"]["output_kinds"] = ["intent_group"]
        request_path.write_bytes(fixture.strategy_package.canonical(request))
        gateway_state = root / "gateway"
        gateway_state.mkdir()
        (gateway_state / "gateway.json").write_text(json.dumps(dict(
            environment="simulation", deployment_digest=cfg["deployment_digest"], dispatch_stream=92,
            initialize_dispatch=True,
            okx_wire_capture=dict(instrument=101, symbol="btc_usdt_swap", tick="1", lot="0.0001"))))
    with ExitStack() as stack:
        gateway = None
        if args.dispatch:
            gateway_log = stack.enter_context((root / "gateway.log").open("w"))
            gateway_process, gateway = stack.enter_context(
                role(engine, "execution_gateway", gateway_state, root / "gateway.sock", stderr=gateway_log,
                     env=dict(os.environ, RINGWIN_HOT_PATH_BASELINE="1")))
        node = stack.enter_context(raw_measurement.worker(scanner, root / "raw", config))
        log = stack.enter_context((root / "engine.log").open("w"))
        prefix = canonical(node, 1, "metadata", metadata) + canonical(node, 2, "subscribe", ack)
        prefix += canonical(node, 3, "book", frames[0])
        with role(engine, "engine", core, root / "engine.sock", stderr=log,
                  env=dict(os.environ, RINGWIN_HOT_PATH_BASELINE="1")) as (process, connection):
            connection.sendall(b"U" + struct.pack("<QQQQ", 1, 2, 2, frames[0]["raw_sequence"]))
            for event in prefix:
                send_frame(connection, event)
            send_frame(connection, b"")
            if _receive(connection, 1) != b"R":
                raise RuntimeError("Engine rejected archived Book prefix")
            cursor = wait_for_facts(connection, cursor, HOST_ACTIVATED_FACT, 1)
            samples, high_water, capacity = replay(connection, node, frames[1:], args.speed, gateway)
            end, records = read_committed(connection, cursor)
            connection.sendall(b"D")
            if _receive(connection, 1) != b"G":
                raise RuntimeError("Engine drain failed")
            connection.sendall(b"S")
            if _receive(connection, 1) != b"T" or process.wait(timeout=15):
                raise RuntimeError("Engine stop failed")
        if gateway is not None:
            gateway.sendall(b"D")
            if _receive(gateway, 1) != b"G":
                raise RuntimeError("Gateway drain failed")
            gateway.sendall(b"S")
            if _receive(gateway, 1) != b"T" or gateway_process.wait(timeout=15):
                raise RuntimeError("Gateway stop failed")
    (root / "samples.json").write_text(json.dumps(samples, indent=2))
    engine_log = (root / "engine.log").read_text().splitlines()
    if [line for line in engine_log if line.startswith("hot_path_dropped ")] != ["hot_path_dropped 0"]:
        raise RuntimeError("incomplete Engine trace")
    trace = []
    for line in engine_log:
        if line.startswith("hot_path "):
            _, name, start, end_ns, _ = line.split()
            trace.append((name, int(start), int(end_ns)))
    anchor = next(row for row in samples if row["candidate_committed_ns"] is not None)
    intents = [(start, finish) for name, start, finish in trace if name == "python_decision"
               and anchor["normalized_ns"] <= start <= finish <= anchor["candidate_committed_ns"]]
    if len(intents) != 1:
        raise RuntimeError(f"expected one timed candidate, received {len(intents)}")
    publish, validated = intents[0]
    writer_start = min(start for name, start, _ in trace
                       if name == "engine_canonical_commit" and anchor["normalized_ns"] <= start <= publish)
    summary = dict(speed=args.speed, frames=len(samples), queue_high_water=high_water, queue_capacity=capacity,
                   first_barrier=cursor, last_barrier=end, committed_records=len(records),
                   frames_per_second=len(samples) * 1e9 / (samples[-1]["finished_ns"] - samples[0]["enqueued_ns"]),
                   candidate_barrier=anchor["candidate_barrier"], candidate_raw_sha256=anchor["raw_sha256"],
                   python_candidate_ms=(validated-publish)/1e6, writer_to_candidate_ms=(validated-writer_start)/1e6,
                   queue_wait_ms=raw_measurement.percentiles([r["started_ns"]-r["enqueued_ns"] for r in samples]),
                   ingress_to_canonical_ms=raw_measurement.percentiles([r["normalized_ns"]-r["started_ns"] for r in samples]),
                   canonical_to_ack_ms=raw_measurement.percentiles([r["finished_ns"]-r["normalized_ns"] for r in samples]))
    if args.dispatch:
        dispatches = count_facts(records, ORDER_DISPATCHED_FACT)
        fills = count_facts(records, FILL_FACT)
        filled_orders = count_facts(records, ORDER_FILLED_FACT)
        if dispatches != 2 or filled_orders != 2:
            raise RuntimeError("Writer did not commit both simulated orders through their fills")
        lines = (root / "gateway.log").read_text().splitlines()
        drops = [line for line in lines if line.startswith("hot_path_dropped ")]
        if drops != ["hot_path_dropped 0"]:
            raise RuntimeError("incomplete Gateway trace")
        marker, = [line for line in lines if line.startswith("hot_path okx_order_body_ready ")]
        _, _, start_ns, ready_ns, identity = marker.split()
        request_marker, = [line for line in lines if line.startswith("hot_path okx_fixture_request_ready ")]
        _, _, sign_ns, request_ns, signed_identity = request_marker.split()
        wire, = [line for line in lines if line.startswith(f"okx_order_body {identity} ")]
        _, _, path, body = wire.split(" ", 3)
        if json.loads(body)["instId"] != "BTC-USDT-SWAP":
            raise RuntimeError("unexpected encoded instrument")
        ready_ns = int(ready_ns)
        request_ns = int(request_ns)
        if signed_identity != identity or not (anchor["finished_ns"] <= ready_ns <= request_ns <= anchor["receipts_committed_ns"]):
            raise RuntimeError("encoded request and committed receipts did not match candidate timing")
        summary.update(committed_dispatches=dispatches, committed_fills=fills, filled_orders=filled_orders,
                       okx_request_path=path, okx_request_bytes=len(body.encode()),
                       okx_request_sha256=hashlib.sha256(body.encode()).hexdigest(),
                       okx_body_encode_ms=(ready_ns-int(start_ns))/1e6,
                       okx_fixture_sign_ms=(request_ns-int(sign_ns))/1e6,
                       replay_arrival_to_okx_body_ms=(ready_ns-anchor["enqueued_ns"])/1e6,
                       replay_arrival_to_fixture_request_ms=(request_ns-anchor["enqueued_ns"])/1e6,
                       replay_arrival_to_committed_receipts_ms=(anchor["receipts_committed_ns"]-anchor["enqueued_ns"])/1e6)
    print(json.dumps(summary, indent=2))
    (root / "summary.json").write_text(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
