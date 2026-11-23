"""Capture the scanner's BTC/ETH shadow depth and verify it from native RawIngress."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
from dataclasses import replace
from fractions import Fraction
from itertools import groupby
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
from threading import Barrier
import time

from opportunity_scanner.arbitrage_scanner import Observation, scan
from strategies.cross_venue.arbitrage_economics import InstrumentRules
from opportunity_scanner.scanner_runtime import (
    MAX_FRAME, MAX_HL_METADATA_BYTES, HyperliquidScannerAdapter,
    NativeScannerAdapter, OkxScannerAdapter, PublicTransport,
)
from strategy_host import decode_depth_snapshot
from strategy_instance import NativeAuthority

COINS = ("BTC", "ETH")
OKX_WS = "wss://ws.okx.com/ws/v5/public"
HL_WS = "wss://api.hyperliquid.xyz/ws"
OKX_REST = "https://openapi.okx.com"
HL_REST = "https://api.hyperliquid.xyz"
ENVIRONMENT = "production"
MAX_SESSION_FRAMES = 512


@contextmanager
def worker(executable, path, config):
    with subprocess.Popen([str(executable), str(path)], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        channel = NativeAuthority(process, timeout=15, max_frame_bytes=5 * 1024 * 1024)
        try:
            if channel.request(config) != {"ready": True, "schema": 1}:
                raise ValueError("scanner worker not ready")
            yield channel
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            channel.pipes.close()


def request(config, sequence, operation, payload, timestamp, epoch):
    return dict(schema=1, session=config["session"], sequence=sequence, operation=operation,
                epoch=epoch, monotonic_ns=timestamp[0], utc_ns=timestamp[1], payload=payload)


def timestamp():
    return time.monotonic_ns(), time.time_ns()


def configuration(venue):
    return dict(schema=1, session=secrets.randbelow((1 << 53) - 1) + 1, venue=venue,
                environment=ENVIRONMENT, instrument=1, rules_version=1, tick="1", lot="1")


def market_configuration(venue, item):
    config = configuration(venue)
    if venue == 1:
        instrument, version, binding = OkxScannerAdapter.rule_binding(item)
        return dict(config, instrument=instrument, rules_version=version, tick=item["tick"], lot=item["lot"],
                    minimum_size=item["minimum_size"], okx_specification=item, okx_binding=binding)
    instrument, version, tick, lot, binding = HyperliquidScannerAdapter.rule_binding(item, ENVIRONMENT)
    return dict(config, instrument=instrument, rules_version=version, tick=tick, lot=lot, binding=binding)


def discover(executable, directory, venue, payload, received, symbols):
    config = dict(configuration(venue), discovery=True, discovery_product="spot" if venue == 1 else "linear")
    with worker(executable, directory, config) as channel:
        discovered = channel.request(request(config, 1, "discover", payload, received, 0))
    return {symbol: market_configuration(venue, next(
        entry["item"] for entry in discovered["items"] if entry["symbol"] == symbol and entry["item"]
    )) for symbol in symbols}


def write_record(channel, log, config, sequence, operation, payload, received, epoch):
    message = request(config, sequence, operation, payload, received, epoch)
    result = channel.request(message)
    del message["payload"]
    log.write(json.dumps(dict(input=message, result=result), separators=(",", ":")) + "\n")
    log.flush()
    if (operation != "book" and result["failure"]) or result["capture_failed"] or result["capture_full"]:
        raise ValueError(f"{operation}: {result['failure']}")
    return message, result, config, payload


def stream(executable, root, venue, seconds, ready, recover):
    from websockets.sync.client import connect

    okx = venue == 1
    symbols = tuple(coin + "-USDT" if okx else coin for coin in COINS)
    directory = root / ("okx" if okx else "hyperliquid")
    directory.mkdir()
    transport = PublicTransport()
    if okx:
        metadata = {}
        for symbol in symbols:
            payload = transport.request(OKX_REST + "/api/v5/public/instruments?instType=SPOT&instId=" + symbol)
            metadata[symbol] = payload, timestamp()
    else:
        payload = transport.request(HL_REST + "/info", {"type": "meta"}, max_bytes=MAX_HL_METADATA_BYTES)
        metadata = dict.fromkeys(symbols, (payload, timestamp()))
    configs = {}
    for symbol in symbols if okx else symbols[:1]:
        payload, received = metadata[symbol]
        configs.update(discover(executable, directory / ("catalogue-" + symbol), venue, payload, received,
                                (symbol,) if okx else symbols))

    with ExitStack() as stack:
        channels = {symbol: stack.enter_context(worker(executable, directory / symbol, config))
                    for symbol, config in configs.items()}
        logs = {symbol: stack.enter_context((directory / (symbol + ".jsonl")).open("x", encoding="utf-8"))
                for symbol in symbols}
        sequence = dict.fromkeys(symbols, 0)
        healthy_books = dict.fromkeys(symbols, 0)
        live_events = {symbol: [] for symbol in symbols}

        def submit(symbol, operation, payload, received, epoch):
            sequence[symbol] += 1
            event = write_record(channels[symbol], logs[symbol], configs[symbol], sequence[symbol],
                                 operation, payload, received, epoch)
            if recover:
                live_events[symbol].append(event)
            _, result, _, _ = event
            if operation == "book" and result["healthy"]:
                healthy_books[symbol] += 1

        for symbol, (payload, received) in metadata.items():
            submit(symbol, "metadata", payload, received, 0)
        url = OKX_WS if okx else HL_WS
        # Timestamp socket delivery before the native worker waits on durable writes.
        writer = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        pending = []
        frame_limit = 2 * MAX_SESSION_FRAMES if recover else MAX_SESSION_FRAMES
        def capture(epoch, duration):
            with connect(url, open_timeout=10, close_timeout=2, max_size=MAX_FRAME) as socket:
                receive(socket, epoch, duration)

        def receive(socket, epoch, duration):
            if epoch == 1:
                ready.wait(timeout=30)
            if okx:
                subscriptions = [(symbols, dict(op="subscribe", args=[
                    dict(channel="books5", instId=symbol) for symbol in symbols]))]
            else:
                subscriptions = [((symbol,), dict(method="subscribe", subscription=dict(type="l2Book", coin=symbol, fast=True)))
                                 for symbol in symbols]
            sent = {}
            for markets, subscription in subscriptions:
                payload = json.dumps(subscription, separators=(",", ":"))
                monotonic_ns, utc_ns = timestamp()
                socket.send(payload)
                for symbol in markets:
                    sent[symbol] = dict(payload=payload, monotonic_ns=monotonic_ns, utc_ns=utc_ns)
            name = "connection.json" if epoch == 1 else f"connection-{epoch}.json"
            (directory / name).write_text(json.dumps(dict(endpoint=url, subscriptions=sent), indent=2),
                                          encoding="utf-8")
            deadline = time.monotonic() + duration
            while (remaining := deadline - time.monotonic()) > 0:
                try:
                    payload = socket.recv(timeout=remaining)
                except TimeoutError:
                    break
                received = timestamp()
                frame = json.loads(payload)
                if okx:
                    if frame.get("event") == "error":
                        raise ValueError(frame)
                    ack = frame.get("event") == "subscribe"
                    symbol = frame["arg"]["instId"]
                else:
                    ack = frame["channel"] == "subscriptionResponse"
                    data = frame["data"]
                    if ack and data["subscription"].get("fast") is not True:
                        raise ValueError("Hyperliquid did not acknowledge fast l2Book")
                    symbol = data["subscription"]["coin"] if ack else data["coin"]
                if len(pending) == frame_limit:
                    raise ValueError(f"{url}: shadow capture frame limit reached")
                pending.append(writer.submit(submit, symbol, "subscribe" if ack else "book", payload, received, epoch))
            if recover and not okx and epoch == 1:
                cut = timestamp()
                payload = json.dumps(dict(event="disconnected", cause="controlled_client_close", epoch=epoch))
                for symbol in symbols:
                    pending.append(writer.submit(submit, symbol, "disconnected", payload, cut, epoch))

        capture(1, 2 * seconds + 5 if recover and okx else seconds)
        if recover and not okx:
            time.sleep(1)
            capture(2, seconds)
        for future in pending:
            future.result()
        if min(healthy_books.values()) < 2:
            raise ValueError(f"{url}: insufficient healthy snapshots: {healthy_books}")
        return live_events


def capture_incremental_gap(executable, root):
    from websockets.sync.client import connect

    symbol = "BTC-USDT"
    directory = root / "okx-incremental"
    directory.mkdir()
    metadata = PublicTransport().request(OKX_REST + "/api/v5/public/instruments?instType=SPOT&instId=" + symbol)
    received = timestamp()
    config = discover(executable, directory / "catalogue", 1, metadata, received, (symbol,))[symbol]
    with (worker(executable, directory / symbol, config) as channel,
          (directory / (symbol + ".jsonl")).open("x", encoding="utf-8") as log,
          connect(OKX_WS, open_timeout=10, close_timeout=2, max_size=MAX_FRAME) as socket):
        write_record(channel, log, config, 1, "metadata", metadata, received, 0)
        dropped = None
        snapshot_sequence = None
        topic = "books"
        socket.send(json.dumps(dict(op="subscribe", args=[dict(channel=topic, instId=symbol)])))
        deadline = time.monotonic() + 12
        sequence = 1
        for _ in range(MAX_SESSION_FRAMES):
            payload = socket.recv(timeout=max(0, deadline - time.monotonic()))
            received = timestamp()
            frame = json.loads(payload)
            if frame.get("event") == "error":
                raise ValueError(frame)
            if frame["arg"]["channel"] != topic:
                continue
            ack = frame.get("event") == "subscribe"
            is_update = frame.get("action") == "update"
            if is_update:
                book = frame["data"][0]
                if snapshot_sequence is None or book["seqId"] == book["prevSeqId"]:
                    continue
                if dropped is None:
                    if book["prevSeqId"] != snapshot_sequence:
                        raise ValueError("OKX incremental capture already had a gap before the controlled drop")
                    dropped = book["seqId"]
                    marker = dict(cause="controlled_drop", payload=payload,
                                  monotonic_ns=received[0], utc_ns=received[1])
                    (directory / "dropped.json").write_text(json.dumps(marker, indent=2), encoding="utf-8")
                    continue
                if book["prevSeqId"] != dropped:
                    raise ValueError("OKX incremental capture missed the successor of the controlled drop")
            sequence += 1
            _, result, _, _ = write_record(channel, log, config, sequence, "subscribe" if ack else "book",
                                           payload, received, 1 if topic == "books" else 2)
            if is_update:
                if result["healthy"] or result["failure"]:
                    raise ValueError("OKX MarketFeedAdapter did not publish the expected sequence gap")
                topic = "books5"
                socket.send(json.dumps(dict(op="subscribe", args=[dict(channel=topic, instId=symbol)])))
            elif not ack and result["healthy"]:
                if topic == "books5":
                    return
                snapshot_sequence = frame["data"][0]["seqId"]
        raise ValueError("OKX incremental capture frame limit reached")


def read_raw(executable, raw_path, session, sequence):
    return json.loads(subprocess.check_output(
        [str(executable), str(raw_path), str(session), str(sequence)], timeout=15))


def verify_market(executable, directory, symbol, replay_root, recover=False):
    raw_path = directory / symbol
    transitions = []
    book_count = 0
    failures = Counter()
    events = []
    log = (directory / (symbol + ".jsonl")).read_text(encoding="utf-8").splitlines()
    with ExitStack() as stack:
        for index, line in enumerate(log):
            record = json.loads(line)
            message, expected = record["input"], record["result"]
            raw_sequence = expected["raw_sequence"]
            raw = read_raw(executable, raw_path, message["session"], raw_sequence)
            if (raw["raw_sha256"], raw["visible_at_ns"], raw["utc_ns"]) != (
                    expected["raw_sha256"], message["monotonic_ns"], message["utc_ns"]):
                raise ValueError(f"{symbol}: RawIngress mismatch at {raw_sequence}")
            if index == 0:
                config = json.loads(raw["metadata"])["configuration"]
                channel = stack.enter_context(worker(executable, replay_root, config))
            actual = channel.request(dict(message, payload=raw["payload"]))
            if actual != expected:
                raise ValueError(f"{symbol}: replay mismatch at {raw_sequence}")
            if recover:
                events.append((message, actual, config, raw["payload"]))
            if actual["failure"]:
                failures[actual["failure"]] += 1
            if message["operation"] == "book" and actual["healthy"]:
                depth = decode_depth_snapshot(bytes.fromhex(actual["depth"]))
                if depth["visible_at_ns"] == message["monotonic_ns"]:
                    book_count += 1
                    book = dict(raw_sequence=raw_sequence, session=message["session"],
                                received_ns=message["utc_ns"], depth=depth)
                    transitions.append((message["monotonic_ns"], book))
            elif not actual["healthy"]:
                transitions.append((message["monotonic_ns"], None))
    audit = json.loads(subprocess.check_output(
        [str(executable), str(raw_path), str(config["session"])], timeout=15,
    ))
    if audit["captures"] != len(log) or audit["incomplete_tail"] or book_count < 2:
        raise ValueError(f"{symbol}: incomplete capture or insufficient healthy snapshots")
    return transitions, book_count, failures, events


def paired_books(spot, perp):
    timeline = [(at, leg, book) for leg, transitions in enumerate((spot, perp)) for at, book in transitions]
    timeline.sort(key=lambda event: event[0])
    current = [None, None]
    best = None
    for _, updates in groupby(timeline, key=lambda event: event[0]):
        for _, leg, book in updates:
            current[leg] = book
        if all(current):
            skew = abs(current[0]["depth"]["visible_at_ns"] - current[1]["depth"]["visible_at_ns"])
            if best is None or skew < best[0]:
                best = (skew, *current)
    return best


def route_recovery(spot, perp):
    observations = []
    timeline = []
    end = min(events[-1][0]["monotonic_ns"] for events in (spot, perp))
    for leg, events in enumerate((spot, perp)):
        metadata, _, config, _ = events[0]
        # This shadow route supplies market facts only. The shared asset units
        # let the scanner calculate an observation, with no execution plans.
        rules = InstrumentRules(config["instrument"], config["rules_version"], 1, 2,
                                Fraction(config["tick"]), Fraction(config["lot"]),
                                1, 0, metadata["monotonic_ns"], (1 << 64) - 1)
        observations.append(Observation(config["venue"], config["session"], ("spot", "linear")[leg],
                                        rules, None, False, ENVIRONMENT))
        timeline.extend((message["monotonic_ns"], leg, message, result, payload)
                        for message, result, _, payload in events if message["monotonic_ns"] <= end)
    timeline.sort(key=lambda event: event[0])
    current = [None, None]
    transitions = []
    previous = None
    last_eligible = None
    for cursor, (at, events) in enumerate(groupby(timeline, key=lambda event: event[0]), 1):
        utc_ns = 0
        session_events = []
        for _, leg, message, result, payload in events:
            utc_ns = max(utc_ns, message["utc_ns"])
            wire = bytes.fromhex(result["depth"]) if result["depth"] else None
            observations[leg] = replace(observations[leg], book=wire, continuous=result["healthy"])
            current[leg] = dict(session=message["session"], epoch=message["epoch"],
                                raw_sequence=result["raw_sequence"], healthy=result["healthy"],
                                utc_ns=message["utc_ns"], failure=result["failure"],
                                depth=decode_depth_snapshot(wire) if wire else None)
            if message["operation"] in ("disconnected", "subscribe"):
                session_events.append(dict(leg=leg, **message, payload=json.loads(payload)))
        rows = scan(tuple(observations), (), at_ns=at, cursor=cursor,
                    max_age_ns=5_000_000_000, max_skew_ns=1_000_000_000)["candidates"]
        candidate = next(row for row in rows if row["direction"] == 1 and row["mode"] == "taker_taker")
        eligible = candidate["observed_edge_bp"] is not None
        state = eligible, candidate["reason"]
        row = dict(at_ns=at, utc_ns=utc_ns, eligible=eligible, reason=candidate["reason"],
                   candidate=candidate["id"], spot=current[0], perp=current[1], session_events=session_events)
        if state != previous or session_events:
            if not eligible and last_eligible is not None and last_eligible is not transitions[-1]:
                transitions.append(last_eligible)
            transitions.append(row)
        last_eligible = row if eligible else None
        previous = state
    cut = next((i for i, row in enumerate(transitions) if any(event["operation"] == "disconnected"
                                                             for event in row["session_events"])), None)
    if cut is None or cut == 0 or not transitions[cut-1]["eligible"] or transitions[cut]["reason"] != "data_gap":
        raise ValueError("expected an eligible route to be withdrawn at the controlled disconnect")
    restored = next((row for row in transitions[cut+1:] if row["eligible"]), None)
    if restored is None or restored["perp"]["depth"]["capture_epoch"] != 2:
        raise ValueError("expected a fresh Hyperliquid snapshot from the second connection")
    return transitions


def verify_incremental_gap(executable, root, replay_root):
    directory = root / "okx-incremental"
    _, _, _, events = verify_market(executable, directory, "BTC-USDT", replay_root, recover=True)
    marker = json.loads((directory / "dropped.json").read_text(encoding="utf-8"))
    dropped = json.loads(marker["payload"])["data"][0]
    books = [(message, result, json.loads(payload)) for message, result, _, payload in events
             if message["operation"] == "book"]
    snapshot, gap, recovered = books[-3:]
    before = snapshot[2]["data"][0]
    after = gap[2]["data"][0]
    if (snapshot[2]["action"] != "snapshot" or gap[2]["action"] != "update"
            or not snapshot[1]["healthy"] or gap[1]["healthy"] or gap[1]["failure"]
            or not recovered[1]["healthy"] or recovered[2]["arg"]["channel"] != "books5"
            or not snapshot[0]["monotonic_ns"] <= marker["monotonic_ns"] <= gap[0]["monotonic_ns"]
            or before["seqId"] != dropped["prevSeqId"] or dropped["seqId"] != after["prevSeqId"]
            or before["seqId"] == after["prevSeqId"]):
        raise ValueError("OKX incremental gap replay did not reproduce the controlled omission and recovery")
    return dict(snapshot_sequence=before["seqId"], dropped_sequence=dropped["seqId"],
                observed_previous_sequence=after["prevSeqId"], observed_sequence=after["seqId"],
                gap_utc_ns=gap[0]["utc_ns"], gap_raw_sequence=gap[1]["raw_sequence"],
                recovered_utc_ns=recovered[0]["utc_ns"], recovered_raw_sequence=recovered[1]["raw_sequence"],
                recovered_depth=decode_depth_snapshot(bytes.fromhex(recovered[1]["depth"])))


def verify(executable, root, recover=False):
    report = {}
    if recover:
        live_report = json.loads((root / "live-recovery.json").read_text(encoding="utf-8"))
    with tempfile.TemporaryDirectory(dir=root, prefix="replay-") as temporary:
        for coin in COINS:
            spot, spot_count, spot_failures, spot_events = verify_market(
                executable, root / "okx", coin + "-USDT", Path(temporary) / (coin + "-spot"), recover)
            perp, perp_count, perp_failures, perp_events = verify_market(
                executable, root / "hyperliquid", coin, Path(temporary) / (coin + "-perp"), recover)
            paired = paired_books(spot, perp)
            if paired is None or paired[0] > 1_000_000_000:
                raise ValueError(f"{coin}: no healthy double-leg depth within one second")
            skew, spot_book, perp_book = paired
            report[coin] = dict(spot=spot_book, perp=perp_book, receive_skew_ns=skew,
                                spot_books=spot_count, perp_books=perp_count,
                                spot_failures=spot_failures, perp_failures=perp_failures)
            if recover:
                recovery = route_recovery(spot_events, perp_events)
                if json.loads(json.dumps(recovery)) != live_report[coin]:
                    raise ValueError(f"{coin}: route state replay differed from capture")
                report[coin]["recovery"] = recovery
        if recover:
            report["okx_incremental"] = verify_incremental_gap(executable, root, Path(temporary) / "okx-incremental")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--worker", type=Path, default=NativeScannerAdapter.executable)
    parser.add_argument("--seconds", type=int, default=9, choices=range(2, 16), metavar="2..15")
    parser.add_argument("--replay", action="store_true")
    parser.add_argument("--recover", action="store_true", help="verify a controlled reconnect and an incremental gap")
    args = parser.parse_args()
    root, executable = args.directory.resolve(), args.worker.resolve()
    if not args.replay:
        root.mkdir(parents=True)
        ready = Barrier(2)
        captured = {}
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = {venue: pool.submit(stream, executable, root, venue, args.seconds, ready, args.recover)
                       for venue in (1, 21)}
            failures = {}
            for venue, future in futures.items():
                try:
                    captured[venue] = future.result()
                except Exception as error:
                    failures[venue] = str(error)
        if failures:
            raise SystemExit(f"Shadow capture failed: {failures}")
        if args.recover:
            live_report = {coin: route_recovery(captured[1][coin + "-USDT"], captured[21][coin]) for coin in COINS}
            (root / "live-recovery.json").write_text(json.dumps(live_report, indent=2), encoding="utf-8")
            capture_incremental_gap(executable, root)
    print(json.dumps(verify(executable, root, args.recover), indent=2))


if __name__ == "__main__":
    main()
