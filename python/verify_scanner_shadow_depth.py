"""Capture the scanner's BTC/ETH shadow depth and verify it from native RawIngress."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
from itertools import groupby
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
from threading import Barrier
import time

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


def stream(executable, root, venue, seconds, ready):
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

        def submit(symbol, operation, payload, received, epoch):
            sequence[symbol] += 1
            message = request(configs[symbol], sequence[symbol], operation, payload, received, epoch)
            result = channels[symbol].request(message)
            del message["payload"]
            logs[symbol].write(json.dumps(dict(input=message, result=result), separators=(",", ":")) + "\n")
            logs[symbol].flush()
            if (operation != "book" and result["failure"]) or result["capture_failed"] or result["capture_full"]:
                raise ValueError(f"{symbol}: {operation}: {result['failure']}")
            if operation == "book" and result["healthy"]:
                healthy_books[symbol] += 1

        for symbol, (payload, received) in metadata.items():
            submit(symbol, "metadata", payload, received, 0)
        url = OKX_WS if okx else HL_WS
        # Timestamp socket delivery before the native worker waits on durable writes.
        writer = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        pending = []
        with connect(url, open_timeout=10, close_timeout=2, max_size=MAX_FRAME) as socket:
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
            (directory / "connection.json").write_text(json.dumps(dict(endpoint=url, subscriptions=sent), indent=2),
                                                       encoding="utf-8")
            deadline = time.monotonic() + seconds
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
                if len(pending) == MAX_SESSION_FRAMES:
                    raise ValueError(f"{url}: shadow capture frame limit reached")
                pending.append(writer.submit(submit, symbol, "subscribe" if ack else "book", payload, received, 1))
        for future in pending:
            future.result()
        if min(healthy_books.values()) < 2:
            raise ValueError(f"{url}: insufficient healthy snapshots: {healthy_books}")


def verify_market(executable, directory, symbol, replay_root):
    raw_path = directory / symbol
    transitions = []
    book_count = 0
    failures = Counter()
    log = (directory / (symbol + ".jsonl")).read_text(encoding="utf-8").splitlines()
    with ExitStack() as stack:
        for index, line in enumerate(log):
            record = json.loads(line)
            message, expected = record["input"], record["result"]
            raw_sequence = expected["raw_sequence"]
            raw = json.loads(subprocess.check_output(
                [str(executable), str(raw_path), str(message["session"]), str(raw_sequence)],
                timeout=15,
            ))
            if (raw["raw_sha256"], raw["visible_at_ns"], raw["utc_ns"]) != (
                    expected["raw_sha256"], message["monotonic_ns"], message["utc_ns"]):
                raise ValueError(f"{symbol}: RawIngress mismatch at {raw_sequence}")
            if index == 0:
                config = json.loads(raw["metadata"])["configuration"]
                channel = stack.enter_context(worker(executable, replay_root, config))
            actual = channel.request(dict(message, payload=raw["payload"]))
            if actual != expected:
                raise ValueError(f"{symbol}: replay mismatch at {raw_sequence}")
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
    return transitions, book_count, failures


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


def verify(executable, root):
    report = {}
    with tempfile.TemporaryDirectory(dir=root, prefix="replay-") as temporary:
        for coin in COINS:
            spot, spot_count, spot_failures = verify_market(
                executable, root / "okx", coin + "-USDT", Path(temporary) / (coin + "-spot"))
            perp, perp_count, perp_failures = verify_market(
                executable, root / "hyperliquid", coin, Path(temporary) / (coin + "-perp"))
            paired = paired_books(spot, perp)
            if paired is None or paired[0] > 1_000_000_000:
                raise ValueError(f"{coin}: no healthy double-leg depth within one second")
            skew, spot_book, perp_book = paired
            report[coin] = dict(spot=spot_book, perp=perp_book, receive_skew_ns=skew,
                                spot_books=spot_count, perp_books=perp_count,
                                spot_failures=spot_failures, perp_failures=perp_failures)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--worker", type=Path, default=NativeScannerAdapter.executable)
    parser.add_argument("--seconds", type=int, default=9, choices=range(2, 16), metavar="2..15")
    parser.add_argument("--replay", action="store_true")
    args = parser.parse_args()
    root, executable = args.directory.resolve(), args.worker.resolve()
    if not args.replay:
        root.mkdir(parents=True)
        ready = Barrier(2)
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = {venue: pool.submit(stream, executable, root, venue, args.seconds, ready) for venue in (1, 21)}
            failures = {}
            for venue, future in futures.items():
                try:
                    future.result()
                except Exception as error:
                    failures[venue] = str(error)
        if failures:
            raise SystemExit(f"Shadow capture failed: {failures}")
    print(json.dumps(verify(executable, root), indent=2))


if __name__ == "__main__":
    main()
