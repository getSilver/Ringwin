"""Read-only BTC/ETH channel comparison and targeted RawIngress acceptance."""

import argparse
import base64
from bisect import bisect_right
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from fractions import Fraction
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import time
import zlib

from opportunity_scanner.arbitrage_scanner import Observation, scan
from strategies.cross_venue.arbitrage_economics import InstrumentRules
from strategy_host import decode_depth_snapshot
from verify_scanner_shadow_depth import (
    COINS, ENVIRONMENT, HL_WS, MAX_FRAME, OKX_WS, read_raw, request, timestamp, worker,
)

NS = 1_000_000_000
TOPICS = ("books5", "books", "l2Book", "l2")


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def archived(executable, directory, symbol, select):
    path = directory / symbol
    rows = [json.loads(line) for line in path.with_suffix(".jsonl").read_text().splitlines()]
    return [(row["input"], row["result"], read_raw(executable, path, row["input"]["session"],
                                                  row["result"]["raw_sequence"]))
            for row in rows if select(row["input"], row["result"])]


def event(operation, payload, at, utc, epoch=1):
    return dict(operation=operation, payload=payload, monotonic_ns=at, utc_ns=utc, epoch=epoch)


def native(executable, path, configuration, events, captured=None):
    results = []
    with worker(executable, path, configuration) as channel:
        # Query the individual native process so other feed readers cannot affect its CPU count.
        import psutil
        process = psutil.Process(channel.process.pid)
        before = process.cpu_times()
        for sequence, record in enumerate(events, 1):
            message = request(configuration, sequence, record["operation"], record["payload"],
                              (record["monotonic_ns"], record["utc_ns"]), record["epoch"])
            if captured is not None:
                raw = read_raw(executable, captured[0], configuration["session"], captured[1][sequence-1]["raw_sequence"])
                assert (raw["payload"], raw["visible_at_ns"], raw["utc_ns"]) == (
                    record["payload"], record["monotonic_ns"], record["utc_ns"])
                message["payload"] = raw["payload"]
            result = channel.request(message)
            assert not result["capture_full"] and not result["capture_failed"], result
            assert result["raw_sha256"] == sha256(message["payload"].encode()).hexdigest()
            results.append(result)
        after = process.cpu_times()
    audit = json.loads(subprocess.check_output(
        [str(executable), str(path), str(configuration["session"])], timeout=15))
    assert audit["captures"] == len(events) and not audit["incomplete_tail"], audit
    return results, after.user + after.system - before.user - before.system


def book(result):
    return decode_depth_snapshot(bytes.fromhex(result["depth"])) if result["healthy"] else None


def observation(configuration, result):
    config = configuration
    rules = InstrumentRules(config["instrument"], config["rules_version"], 1, 2,
                            Fraction(config["tick"]), Fraction(config["lot"]), 1, 0, 0, (1 << 64) - 1)
    return Observation(config["venue"], config["session"], "spot" if config["venue"] == 1 else "linear",
                       rules, bytes.fromhex(result["depth"]) if result["depth"] else None,
                       result["healthy"], ENVIRONMENT)


def route(spot, perp, at, cursor):
    rows = scan((spot, perp), (), at_ns=at, cursor=cursor, max_age_ns=5*NS, max_skew_ns=NS)["candidates"]
    row = next(row for row in rows if row["direction"] == 1 and row["mode"] == "taker_taker")
    return dict(eligible=row["observed_edge_bp"] is not None, reason=row["reason"])


def offline(exe, source, root):
    old = source / "okx-incremental"
    metadata, ack, snapshot, successor, *_ = archived(exe, old, "BTC-USDT", lambda *_: True)
    marker = json.loads((old / "dropped.json").read_text())
    spot_config = json.loads(metadata[2]["metadata"])["configuration"]
    perp_meta, perp_ack, perp_book = archived(
        exe, source / "hyperliquid", "BTC",
        lambda message, result: message["sequence"] <= 2 or (
            message["epoch"] == 1 and result["healthy"] and result["depth"] and
            book(result)["visible_at_ns"] == message["monotonic_ns"]
        ))[:3]
    perp_config = json.loads(perp_meta[2]["metadata"])["configuration"]
    perp_inputs = [event(m["operation"], r["payload"], m["monotonic_ns"], m["utc_ns"], m["epoch"])
                   for m, _, r in (perp_meta, perp_ack, perp_book)]
    perp_results, _ = native(exe, root / "fault-perp", perp_config, perp_inputs)
    base = perp_inputs[-1]
    at, utc = base["monotonic_ns"], snapshot[0]["utc_ns"]
    snap = json.loads(snapshot[2]["payload"])
    first = json.loads(marker["payload"])
    second = json.loads(successor[2]["payload"])
    initial = snap["data"][0]
    assert [len(initial[name]) for name in ("bids", "asks")] == [400, 400]
    delete = deepcopy(first)
    delete["data"][0].update({side: [[price, "0", "0", "0"] for price, *_ in initial[side][:5]]
                              for side in ("bids", "asks")})
    reset = deepcopy(second)
    reset["data"][0].update(seqId=0, prevSeqId=second["data"][0]["seqId"], bids=[], asks=[])
    after_reset = deepcopy(first)
    after_reset["data"][0].update(prevSeqId=0, seqId=1, bids=[], asks=[])

    # Recovery inputs reuse the recorded books ladder with generated sequence IDs.
    fresh = deepcopy(snap)
    fresh["data"][0]["seqId"] = second["data"][0]["seqId"] + 1
    continuation = deepcopy(delete)
    continuation["data"][0].update(prevSeqId=fresh["data"][0]["seqId"],
                                    seqId=fresh["data"][0]["seqId"] + 1)
    ack_json = json.loads(ack[2]["payload"])
    disconnect = dict(event="disconnected", cause="controlled_client_close")
    heartbeat = deepcopy(first)
    heartbeat["data"][0].update(bids=[], asks=[], prevSeqId=first["data"][0]["seqId"])
    scenarios = {
        "normal": ([snap, first, first, heartbeat, second, reset, after_reset],
                   [True, True, True, True, True, True, True]),
        "delete": ([snap, delete], [True, True]),
        "drop": ([snap, second, first, ack_json, fresh, continuation],
                 [True, False, False, False, True, True]),
        "reorder": ([snap, first, second, first, ack_json, fresh, continuation],
                    [True, True, True, False, False, True, True]),
        "disconnect": ([snap, disconnect, first, ack_json, snap, first],
                       [True, False, False, False, True, True]),
    }

    report = {}
    for name, (frames, expected) in scenarios.items():
        inputs = [event("metadata", metadata[2]["payload"], at-2, utc-2, 0),
                  event("subscribe", ack[2]["payload"], at-1, utc-1)]
        epoch = 1
        for index, frame in enumerate(frames):
            offset = (index + 1) * 20_000_000
            operation = frame.get("event", "book")
            if operation == "subscribe":
                epoch += 1
            payload = next((raw for original, raw in ((snap, snapshot[2]["payload"]), (first, marker["payload"]),
                                                      (second, successor[2]["payload"])) if frame is original), None)
            received = int(frame["data"][0]["ts"])*1_000_000 + 100_000_000 if operation == "book" else utc+offset
            inputs.append(event(operation, payload or json.dumps(frame, separators=(",", ":")), at+offset, received, epoch))
        capture_path = root / ("fault-" + name)
        results, _ = native(exe, capture_path, spot_config, inputs)
        replayed, _ = native(exe, root / ("replay-" + name), spot_config, inputs, (capture_path, results))
        assert results == replayed
        assert [result["healthy"] for result in results[2:]] == expected, (name, [(r["healthy"], r["failure"]) for r in results])
        actual_routes = [route(observation(spot_config, result), observation(perp_config, perp_results[-1] if cursor > 2 else perp_results[0]),
                               item["monotonic_ns"], cursor)
                         for cursor, (item, result) in enumerate(zip(inputs, results), 1)]
        assert [row["eligible"] for row in actual_routes[2:]] == expected, (name, actual_routes)
        assert not route(observation(spot_config, results[-1]), observation(perp_config, perp_results[-1]),
                         at+6*NS, 99)["eligible"]
        if name == "normal":
            assert results[3]["depth"] == results[4]["depth"] == results[5]["depth"]
            assert book(results[-2])["sequence"] == 0 and book(results[-1])["sequence"] == 1
            # Independently fold the two unchanged 03 updates by exact decimal price/quantity.
            levels = {side: {Fraction(px): Fraction(qty) for px, qty, *_ in initial[side]} for side in ("bids", "asks")}
            for frame, result in ((first, results[3]), (second, results[6])):
                for side in levels:
                    for px, qty, *_ in frame["data"][0][side]:
                        if Fraction(qty):
                            levels[side][Fraction(px)] = Fraction(qty)
                        else:
                            levels[side].pop(Fraction(px), None)
                    expected_levels = sorted(levels[side].items(), reverse=side == "bids")[:8]
                    assert tuple((px / Fraction(spot_config["tick"]), qty / Fraction(spot_config["lot"]))
                                 for px, qty in expected_levels) == book(result)[side]
        if name == "delete":
            for side in ("bids", "asks"):
                sixth_price, sixth_qty, *_ = initial[side][5]
                assert book(results[-1])[side][0] == (Fraction(sixth_price) / Fraction(spot_config["tick"]),
                                                      Fraction(sixth_qty) / Fraction(spot_config["lot"]))
        report[name] = [dict(operation=e["operation"], epoch=e["epoch"], at_ns=e["monotonic_ns"],
                             venue_sequence=json.loads(e["payload"]).get("data", [{}])[0].get("seqId")
                             if e["operation"] == "book" else None,
                             raw_sequence=r["raw_sequence"], sha256=r["raw_sha256"],
                             depth=book(r), failure=r["failure"], **state)
                        for e, r, state in zip(inputs, results, actual_routes)]
    write_json(root / "offline.json", report)


def subscriptions(topic):
    if topic.startswith("books"):
        return [dict(op="subscribe", args=[dict(channel=topic, instId=coin+"-USDT") for coin in COINS])]
    if topic == "l2":
        return [dict(method="subscribe", subscription=dict(type=topic, c=coin)) for coin in COINS]
    return [dict(method="subscribe", subscription=dict(type=topic, coin=coin, fast=True)) for coin in COINS]


def capture(topic, start, cut, end, path):
    from websockets.sync.client import connect
    from websockets.exceptions import WebSocketException

    with path.open("x", encoding="utf-8") as log:
        def record(kind, payload, epoch):
            at, utc = timestamp()
            log.write(json.dumps(dict(kind=kind, payload=payload, epoch=epoch,
                                      monotonic_ns=at, utc_ns=utc), separators=(",", ":"))+"\n")

        time.sleep(max(0, (start-time.monotonic_ns())/NS))
        for epoch, deadline in enumerate((cut, end), 1):
            connected = False
            try:
                with connect(OKX_WS if topic.startswith("books") else HL_WS, open_timeout=6,
                             close_timeout=1, max_size=MAX_FRAME, compression=None) as socket:
                    connected = True
                    for subscription in subscriptions(topic):
                        payload = json.dumps(subscription)
                        record("send", payload, epoch)
                        socket.send(payload)
                    while time.monotonic_ns() < deadline:
                        try:
                            record("receive", socket.recv(timeout=max(0, (deadline-time.monotonic_ns())/NS)), epoch)
                        except TimeoutError:
                            break
            except (OSError, WebSocketException) as error:
                connected = False
                record("error", str(error), epoch)
            if epoch == 1:
                time.sleep(max(0, (deadline-time.monotonic_ns())/NS))
                if connected:
                    record("disconnect", json.dumps(dict(event="disconnected", cause="controlled_client_close")), epoch)
                else:
                    record("cut", json.dumps(dict(event="scheduled_cut")), epoch)



def live_stream(topic, rows, coin, start, end):
    symbol = coin + "-USDT" if topic.startswith("books") else coin
    for row in rows:
        if not start <= row["monotonic_ns"] < end:
            continue
        if row["kind"] in ("disconnect", "error"):
            payload = row["payload"] if row["kind"] == "disconnect" else json.dumps(dict(event="disconnected", cause=row["payload"]))
            yield event("disconnected", payload, row["monotonic_ns"], row["utc_ns"], row["epoch"]), None
        if row["kind"] != "receive":
            continue
        frame = json.loads(row["payload"])
        if topic.startswith("books"):
            if frame.get("arg", {}).get("instId") != symbol:
                continue
            is_ack = frame.get("event") == "subscribe"
            source_ms = None if is_ack else int(frame["data"][0]["ts"])
        elif frame["channel"] == "subscriptionResponse":
            if frame["data"]["subscription"].get("coin") != coin:
                continue
            is_ack, source_ms = True, None
        elif frame["channel"] == topic and frame["data"]["coin"] == coin:
            is_ack, source_ms = False, frame["data"]["time"]
        else:
            continue
        yield event("subscribe" if is_ack else "book", row["payload"], row["monotonic_ns"],
                    row["utc_ns"], row["epoch"]), source_ms


def hl_protocol(rows):
    events = []
    for row in rows:
        if row["kind"] != "receive":
            continue
        frame = json.loads(row["payload"])
        data = frame.get("data")
        if frame["channel"] == "subscriptionResponse":
            events.append((row["epoch"], data["subscription"]["c"], "ack"))
        elif frame["channel"] == "l2":
            if "s" in data:
                events.append((row["epoch"], data["s"]["coin"], "snapshot"))
            else:
                # The compressed variant carries raw DEFLATE JSON.
                diff = data["u"] if "u" in data else json.loads(zlib.decompress(base64.b64decode(data["c"]), -15))
                if set(diff) == {"c", "t", "l", "r"}:
                    events.append((row["epoch"], diff["c"], "diff"))
    return {f"{epoch}/{coin}/{kind}": count for (epoch, coin, kind), count in Counter(events).items()}


def review_window(exe, source, directory, output):
    config = json.loads((directory / "config.json").read_text())
    start, cut, end = (config[key] for key in ("start_ns", "cut_ns", "end_ns"))
    start_sample, step = config["sample_start_ns"], config["step_ns"]
    output.mkdir()
    series = {}
    stats = {}
    cuts = {}
    for topic in TOPICS:
        rows = [json.loads(line) for line in (directory / (topic+".jsonl")).read_text().splitlines()]
        sizes = [len(row["payload"].encode()) for row in rows
                 if row["kind"] == "receive" and start <= row["monotonic_ns"] < end]
        stats[topic] = dict(ws_payload_bytes=sum(sizes), ws_received=len(sizes),
                            connection_errors=[r["payload"] for r in rows if r["kind"] == "error"])
        if topic == "l2":
            stats[topic]["protocol"] = hl_protocol(rows)
            continue
        marker = next(r for r in rows if r["kind"] in ("cut", "disconnect") and r["epoch"] == 1)
        closed = marker["kind"] == "disconnect" and any(
            r["kind"] == "send" and r["epoch"] == 1 for r in rows
        )
        cuts[topic] = (marker["monotonic_ns"], closed)
        stats[topic].update(worker_cpu_s=0, raw_ingress_bytes=0, markets={})
        for coin in COINS:
            okx = topic.startswith("books")
            symbol = coin + "-USDT" if okx else coin
            [(message, _, raw)] = archived(exe, source / ("okx" if okx else "hyperliquid"), symbol,
                                          lambda m, _: m["operation"] == "metadata")
            configuration = json.loads(raw["metadata"])["configuration"]
            mapped = list(live_stream(topic, rows, coin, start, end))
            metadata_at = min(message["monotonic_ns"], start - 1)
            inputs = [event("metadata", raw["payload"], metadata_at, message["utc_ns"], 0)]
            inputs.extend(e for e, _ in mapped)
            results, cpu = native(exe, output / (topic+"-"+coin), configuration, inputs)
            observations = [observation(configuration, r) for r in results]
            published = None
            last_wire = None
            healthy_frames = 0
            points = []
            for e, result, ob, source_ms in zip(inputs, results, observations, [None]+[ms for _, ms in mapped]):
                depth = book(result)
                if not depth:
                    published = None
                elif source_ms is not None and result["depth"] != last_wire:
                    published = (source_ms, depth, result["raw_sequence"])
                    healthy_frames += 1
                last_wire = result["depth"]
                points.append((ob, published, e))
            series[topic, coin] = ([e["monotonic_ns"] for e in inputs], points)
            stat = stats[topic]
            stat["worker_cpu_s"] += cpu
            stat["raw_ingress_bytes"] += results[-1]["capture_bytes"]
            stat["markets"][coin] = dict(healthy_book_frames=healthy_frames,
                                         failures=Counter(r["failure"] for r in results if r["failure"]))
            write_json(output / f"{topic}-{coin}.json", dict(configuration=configuration,
                       requests=inputs, results=results))

    def point(topic, coin, at):
        times, points = series[topic, coin]
        return points[bisect_right(times, at)-1]

    comparison = []
    for at in range(start_sample, end, step):
        for coin in COINS:
            perp, perp_book, _ = point("l2Book", coin, at)
            row = dict(at_ns=at, coin=coin, window="steady" if at < cut else "recovery",
                       perp_raw_sequence=perp_book[2] if perp_book else None)
            for topic in ("books5", "books"):
                spot, spot_book, _ = point(topic, coin, at)
                row[topic] = dict(**route(spot, perp, at, 1),
                                  source_ms=spot_book[0] if spot_book else None,
                                  raw_sequence=spot_book[2] if spot_book else None,
                                  depth=spot_book[1] if spot_book else None)
            baseline, candidate = row["books5"], row["books"]
            matched = baseline["eligible"] and candidate["eligible"] and baseline["source_ms"] == candidate["source_ms"]
            row["match"] = ("equal" if all(baseline["depth"][side] == candidate["depth"][side][:5]
                                            for side in ("bids", "asks")) else "different") if matched else "unmatched"
            comparison.append(row)

    summary = dict(worker_sha256=sha256(exe.read_bytes()).hexdigest(), channels=stats, windows={})
    for phase in ("steady", "recovery"):
        selected = [r for r in comparison if r["window"] == phase]
        summary["windows"][phase] = dict(planned_route_points=len(selected),
            eligible={topic: sum(row[topic]["eligible"] for row in selected) for topic in ("books5", "books")},
            matching=Counter(r["match"] for r in selected))
    for topic in ("books5", "books"):
        for coin in COINS:
            times, _ = series[topic, coin]
            marker_at, closed = cuts[topic]
            first_eligible_ms = None
            perp_times, _ = series["l2Book", coin]
            eligible_before = route(point(topic, coin, marker_at-1)[0],
                                    point("l2Book", coin, marker_at-1)[0], marker_at-1, 1)["eligible"]
            for at in sorted(set(times + perp_times)):
                if marker_at <= at < end and route(point(topic, coin, at)[0],
                                                   point("l2Book", coin, at)[0], at, 1)["eligible"]:
                    first_eligible_ms = (at-marker_at)/1_000_000
                    break
            stats[topic]["markets"][coin].update(
                controlled_disconnect=closed, eligible_before_cut=eligible_before,
                first_eligible_after_cut_ms=first_eligible_ms,
                recovery_ms=first_eligible_ms if closed and eligible_before else None,
            )
    write_json(output / "points.json", comparison)
    write_json(output / "summary.json", summary)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--worker", required=True, type=Path)
    parser.add_argument("--source", required=True, type=Path, help="extracted 03 archive")
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--review-live", type=Path, help="reprocess the saved live windows")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True)
    exe = args.worker.resolve()
    if args.review_live:
        for number in ("1", "2"):
            review_window(exe, args.source.resolve(), args.review_live / number, root / number)
        return
    offline(exe, args.source.resolve(), root)
    if args.live:
        for number in (1, 2):
            directory = root / str(number)
            directory.mkdir()
            start = time.monotonic_ns() + NS
            cut, end = start+35*NS, start+50*NS
            write_json(directory / "config.json", dict(
                markets=COINS, topics=TOPICS, start_ns=start, sample_start_ns=start+5*NS, cut_ns=cut,
                end_ns=end, step_ns=500_000_000, connection_per_channel=1, polling=False,
                match="Same market and source timestamp, received by the planned point, healthy on both legs",
                worker_sha256=sha256(exe.read_bytes()).hexdigest()))
            with ThreadPoolExecutor(max_workers=len(TOPICS)) as pool:
                futures = [pool.submit(capture, topic, start, cut, end, directory / (topic+".jsonl"))
                           for topic in TOPICS]
                for future in futures:
                    future.result()
        for number in ("1", "2"):
            review_window(exe, args.source.resolve(), root / number, root / ("review-" + number))


if __name__ == "__main__":
    main()
