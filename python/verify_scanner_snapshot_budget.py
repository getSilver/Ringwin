"""Measure fixed scanner routes on public OKX books5 and Hyperliquid l2Book."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import gzip
import hashlib
import json
from pathlib import Path
import subprocess
import threading
import time
from unittest.mock import patch

from opportunity_scanner.scanner_assets import AssetBindings
from opportunity_scanner.scanner_runtime import (
    ACTIVE_BOOKS, QUOTE_PRIORITY_ROUTES, VENUE_CONCURRENCY,
    NativeScannerAdapter, PublicTransport, ScannerRuntime,
)
from verify_scanner_capacity import count_coverage, sustained_sample

COINS = (
    "BTC ETH SOL XRP DOGE ADA AVAX LINK SUI LTC BCH DOT UNI AAVE NEAR ARB OP ATOM "
    "FIL APT TON TRX XLM INJ ETC WLD PEPE RENDER TIA SEI ONDO JUP"
).split()


def registry(coins):
    # The operator-selected symbol associations are scoped to this public probe.
    digest = hashlib.sha256(json.dumps(coins).encode()).hexdigest()
    rows = []
    for asset, coin in enumerate(["USDT", "USDC", *coins], 1):
        for venue in (1, 21):
            rows.append(dict(asset=str(asset), atomic_scale=8, version="1", barrier="1",
                             source_identity="1", source_digest=digest, source_kind="test_fixture",
                             venue=str(venue), environment="production", code=coin))
    return dict(schema=1, bindings=rows)


def subscription_command(venue, frame):
    if venue == 1:
        return frame["op"], frame["args"][0]["instId"]
    return frame["method"], frame["subscription"]["coin"]


def write(log, row):
    log.write(json.dumps(row, separators=(",", ":")) + "\n")


class Capture(PublicTransport):
    def __init__(self, log, *, compare):
        super().__init__()
        self.log = log
        self.lock = threading.Lock()
        self.drop = None
        self.live = {}
        self.timings = [] if compare else None
        self.connection = 0
        self.confirmed = {}
        self.sent = {}
        self.first = {}
        self.limited = Counter()

    def record(self, *, at_ns=None, **row):
        with self.lock:
            write(self.log, dict(at_ns=time.monotonic_ns() if at_ns is None else at_ns,
                                 utc_ns=time.time_ns(), **row))

    def _request(self, url, body, max_bytes, endpoint, budget):
        started = time.monotonic_ns()
        try:
            payload = super()._request(url, body, max_bytes, endpoint, budget)
        except OSError as error:
            if getattr(error, "code", None) == 429:
                with self.lock:
                    self.limited[budget] += 1
            self.record(kind="http_error", budget=budget, url=url, request=body, error=str(error))
            raise
        finally:
            if self.timings is not None and threading.current_thread().name == "scanner-depth":
                self.timings.append(dict(kind="metadata_http", venue=1 if budget == "okx" else 21,
                    started_ns=started, ended_ns=time.monotonic_ns(), thread="scanner-depth"))
        self.record(kind="http", budget=budget, url=url, request=body, payload=payload)
        return payload

    @contextmanager
    def open_depth_stream(self, endpoint):
        venue = 1 if "okx" in endpoint else 21
        with self.lock:
            self.connection += 1
            connection = self.connection
        labels = dict(venue=venue, connection=connection)
        try:
            with super().open_depth_stream(endpoint) as socket:
                self.record(kind="connected", **labels)
                with self.lock:
                    self.live[venue] = connection
                try:
                    yield RecordedSocket(socket, self, labels)
                finally:
                    with self.lock:
                        self.live.pop(venue, None)
                        for key in tuple(self.confirmed):
                            if key[0] == venue:
                                del self.confirmed[key]
        except Exception as error:
            self.record(kind="disconnected", error=str(error), **labels)
            raise


class RecordedSocket:
    def __init__(self, socket, capture, labels):
        self.socket, self.capture, self.labels = socket, capture, labels

    def send(self, payload):
        self.socket.send(payload)
        self.capture.record(kind="send", payload=payload, **self.labels)
        frame = json.loads(payload)
        method, symbol = subscription_command(self.labels["venue"], frame)
        key = self.labels["venue"], symbol
        with self.capture.lock:
            if method == "subscribe":
                self.capture.sent[key] = time.monotonic_ns()
                self.capture.first.pop(key, None)
            else:
                self.capture.confirmed.pop(key, None)

    def recv(self, *, timeout):
        venue = self.labels["venue"]
        with self.capture.lock:
            drop = self.capture.drop == self.labels["connection"]
            if drop:
                self.capture.drop = None
        if drop:
            self.capture.record(kind="disconnect_applied", **self.labels)
            raise ConnectionResetError("scheduled Hyperliquid disconnect")
        payload = self.socket.recv(timeout=timeout)
        received = time.monotonic_ns()
        utc = time.time_ns()
        self.capture.record(kind="receive", payload=payload, received_ns=received,
                            received_utc_ns=utc, **self.labels)
        if self.capture.timings is not None:
            self.capture.timings.append(dict(kind="recv", **self.labels, started_ns=received,
                                             ended_ns=time.monotonic_ns()))
        if payload == "pong":
            return payload
        operation, symbol, _ = frame_details(venue, json.loads(payload))
        key = venue, symbol
        with self.capture.lock:
            if operation == "subscribe":
                self.capture.confirmed[key] = received
            elif operation == "book" and key in self.capture.confirmed:
                self.capture.first.setdefault(key, received)
        return payload


class FixedFocusRuntime(ScannerRuntime):
    def __init__(self, *args, focus, **kwargs):
        self.focus_coins = focus
        super().__init__(*args, **kwargs)

    def _quote_priorities(self, now):
        signals, reasons, _ = super()._quote_priorities(now)
        by_coin = {self.bindings[pair[1]]["symbol"]: pair for pair in self.coverage_routes}
        focus = tuple(by_coin[coin] for coin in self.focus_coins if coin in by_coin)
        return signals, reasons, focus

    def _timed(self, operation, labels, call, *args, **kwargs):
        if self.transport.timings is None:
            return call(*args, **kwargs)
        started = self.clock()
        outcome = None
        try:
            result = call(*args, **kwargs)
            if isinstance(result, dict):
                outcome = result.get("failure")
            return result
        except Exception as error:
            outcome = str(error)
            raise
        finally:
            self.transport.timings.append(dict(kind=operation, venue=labels["venue"],
                instrument=labels["instrument"], started_ns=started, ended_ns=self.clock(), error=outcome,
                session=labels.get("session"), thread=threading.current_thread().name))

    def _open(self, identity, *, row=None, discovery=False):
        return self._timed("discover_worker" if discovery else "open_worker",
                           row or self.bindings[identity], super()._open, identity, row=row, discovery=discovery)

    def _metadata(self, row, key):
        return self._timed("fetch_metadata", row, super()._metadata, row, key)

    def _validate_worker_metadata(self, worker, row, key):
        return self._timed("validate_metadata", worker[2], super()._validate_worker_metadata, worker, row, key)

    def _input(self, worker, operation, payload, *, received=None):
        return self._timed(operation, worker[2], super()._input, worker, operation, payload, received=received)


def sample(runtime, start, scheduled_ms):
    deadline = start + scheduled_ms * 1_000_000
    time.sleep(max(0, (deadline - runtime.clock()) / 1e9))
    waiting = runtime.clock()
    with runtime.console.lock, runtime.source.lock, runtime.lock:
        now = runtime.clock()
        row, coverage, routes = sustained_sample(runtime, start, scheduled_ms, now=now)
        row["observed_ns"] = now
        row["lock_wait_ns"] = now - waiting
        row["priority_routes"] = count_coverage(row["priority_routes"]["covered"], len(runtime.focus_coins))
        transport = runtime.transport
        with transport.lock:
            confirmations = [[venue, symbol, at, transport.first.get((venue, symbol)), transport.sent[venue, symbol]]
                             for (venue, symbol), at in sorted(transport.confirmed.items())]
            limited = dict(transport.limited)
        confirmed = {(venue, symbol) for venue, symbol, _, _, _ in confirmations}
        row.update(backlog=coverage["backlog"], pending=coverage["active"], limited=limited,
                   confirmations=confirmations, failures=list(runtime.failures.values()),
                   routes=[dict(coin=runtime.bindings[pair[1]]["symbol"], state=state,
                                book_times_ns=books, mode=mode,
                                confirmed=all((i[0], runtime.bindings[i]["symbol"]) in confirmed for i in pair))
                           for pair, _, state, books, mode in routes])
    row["in_slot"] = 0 <= row["observed_ms"] - scheduled_ms < 500
    row["passed"] = (row["in_slot"] and row["priority_routes"]["covered"] == len(runtime.focus_coins))
    return row


def window(runtime, log, name, seconds, recovery=None):
    started = runtime.clock()
    write(log, dict(window=name, started_ns=started, seconds=seconds, focus=runtime.focus_coins,
                    **(recovery or {})))
    for scheduled_ms in range(0, seconds * 1000, 500):
        write(log, dict(window=name, **sample(runtime, started, scheduled_ms)))
        log.flush()
    time.sleep(max(0, (started + seconds * 10**9 - runtime.clock()) / 1e9))


def recover(runtime, log, name, seconds, wait_seconds, next_focus=None):
    transport = runtime.transport
    deadline = runtime.clock() + wait_seconds * 10**9
    ready = None
    while runtime.clock() < deadline:
        with runtime.console.lock, runtime.source.lock, runtime.lock:
            now = runtime.clock()
            _, _, focus = runtime._quote_priorities(now)
            routes = [dict(coin=runtime.bindings[pair[1]]["symbol"], state="fresh")
                      for pair in focus if runtime._book_issue(pair, now) is None
                      and (name != "disconnect" or runtime.evidence[pair[1]]["depth_source"] == "stream")]
            with transport.lock:
                connection = transport.live.get(21)
                stream_symbols = {symbol for venue, symbol in transport.confirmed if venue == 21}
                if (now < deadline and len(routes) == len(runtime.focus_coins) and connection is not None
                        and set(runtime.focus_coins) <= stream_symbols):
                    ready = dict(baseline=routes, connection=connection, trigger_ns=now)
                    if name == "disconnect":
                        transport.drop = connection
                    else:
                        runtime.focus_coins = next_focus
                        runtime.wake.set()
            if ready is not None:
                transport.record(kind="disconnect_requested" if name == "disconnect" else name,
                                 venue=21, at_ns=ready["trigger_ns"], **ready)
                break
        time.sleep(.1)
    if ready is None:
        write(log, dict(recovery_not_started=name, reason="healthy baseline or active session unavailable",
                        wait_seconds=wait_seconds, at_ns=runtime.clock()))
    else:
        window(runtime, log, name, seconds, ready)


def observe_public(endpoint, venue, focus, stop, path):
    with path.open("x", encoding="utf-8") as log:
        def record(kind, **fields):
            write(log, dict(kind=kind, venue=venue, at_ns=time.monotonic_ns(), utc_ns=time.time_ns(), **fields))

        try:
            with PublicTransport.open_depth_stream(endpoint) as socket:
                record("connected")
                for coin in focus:
                    command = (dict(op="subscribe", args=[dict(channel="books5", instId=coin + "-USDT")])
                               if venue == 1 else dict(method="subscribe",
                                                       subscription=dict(type="l2Book", coin=coin, fast=True)))
                    record("send", payload=command)
                    socket.send(json.dumps(command))
                while not stop.is_set():
                    try:
                        payload = socket.recv(timeout=.25)
                    except TimeoutError:
                        continue
                    record("receive", payload=payload)
        except Exception as error:
            record("disconnected", error=str(error))


def configure(runtime, coins):
    for venue, kind in ((1, "okx"), (21, "hyperliquid")):
        runtime.discover(dict(identity=str(venue).zfill(32), venue=str(venue), type=kind,
                              environment="production", name=kind))
    runtime.transport.record(kind="discovery", status=runtime.discovery_status)
    scopes = []
    for venue, product in ((1, "spot"), (21, "linear")):
        selected = [row for row in runtime.bindings.values()
                    if row["venue"] == venue and row["product"] == product
                    and row["symbol"] in (set(coins) if venue == 21 else {coin+"-USDT" for coin in coins})]
        if not selected:
            status = runtime.discovery_status.get(f"{venue}:production", {})
            raise ValueError(f"no selected markets for {venue}: {status.get('error') or 'catalogue mismatch'}")
        scopes.append(dict(venue=str(venue), product=product, environment="production",
                           include_assets=[row["base_asset"] for row in selected], exclude_assets=[],
                           quote_asset=next(row["quote_asset"] for row in selected) if venue == 1 else None,
                           min_depth_atoms=None, max_depth_atoms=None, new_instruments=False))
    runtime.console.configure(dict(expected_version="0", scopes=scopes))


def collect(root, worker, tier, seconds, warmup, recovery, recovery_wait, compare):
    root.mkdir(parents=True)
    universe = COINS[:max(4, min(len(COINS), tier + 1))]
    focus = universe[:min(tier, QUOTE_PRIORITY_ROUTES)]
    config = dict(coins=universe, focus=focus, tier=tier, seconds=seconds, warmup=warmup, recovery=recovery,
                  recovery_wait=recovery_wait, compare=compare,
                  priority_limit=QUOTE_PRIORITY_ROUTES, active_books=ACTIVE_BOOKS, venue_concurrency=VENUE_CONCURRENCY,
                  worker_sha256=hashlib.sha256(worker.read_bytes()).hexdigest(),
                  git_head=subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
                  registry=registry(universe))
    (root / "config.json").write_text(json.dumps(config, indent=2), encoding="utf-8")
    with (gzip.open(root / "public.jsonl.gz", "xt", encoding="utf-8") as capture,
          (root / "samples.jsonl").open("x", encoding="utf-8") as log,
          patch.object(NativeScannerAdapter, "executable", worker),
          patch("opportunity_scanner.scanner_runtime.AssetBindings",
                lambda value, **_: AssetBindings(value, allow_fixture=True))):
        transport = Capture(capture, compare=compare)
        runtime = FixedFocusRuntime(root / "runtime", transport=transport, focus=focus,
                                    asset_provider=lambda: config["registry"], depth_subscriptions_per_source=tier)
        stop = threading.Event()
        observers = ThreadPoolExecutor(max_workers=2)
        try:
            configure(runtime, universe)
            if compare:
                for venue in (1, 21):
                    observers.submit(observe_public, runtime.adapters[venue].depth_streams["production"],
                                     venue, focus, stop, root / f"observer-{venue}.jsonl")
            runtime.console.start()
            window(runtime, log, "warmup", warmup)
            window(runtime, log, "steady", seconds)
            stop.set()
            if recovery:
                recover(runtime, log, "switch", recovery, recovery_wait, [*focus[1:], universe[len(focus)]])
                with runtime.console.lock:
                    runtime.focus_coins = focus
                    runtime.wake.set()
                recover(runtime, log, "disconnect", recovery, recovery_wait)
            write(log, dict(storage=runtime.segments.status()))
        finally:
            stop.set()
            observers.shutdown()
            runtime.close()
            if compare:
                with (root / "scanner-timings.jsonl").open("x", encoding="utf-8") as timing_log:
                    for row in transport.timings:
                        write(timing_log, row)


def frame_details(venue, frame):
    if venue == 1 and frame.get("arg", {}).get("channel") == "books5":
        event = frame.get("event")
        return (event or "book", frame["arg"]["instId"],
                None if event else int(frame["data"][0]["ts"]))
    if venue == 21 and frame.get("channel") == "subscriptionResponse":
        data = frame["data"]
        subscription = data["subscription"]
        if subscription["type"] == "l2Book" and subscription.get("fast") is True:
            return data["method"], subscription["coin"], None
    if venue == 21 and frame.get("channel") == "l2Book":
        return "book", frame["data"]["coin"], frame["data"]["time"]
    return None, None, None


def raw_observations(root, windows):
    sessions = {}
    events = {"unsubscribe": []}
    delays = {}
    errors = {}
    accepted = {name: {1: set(), 21: set()} for name in windows}
    limits = [(name, header["started_ns"], header["started_ns"] + header["seconds"] * 10**9)
              for name, rows in windows.items() for header in rows[:1]]
    with gzip.open(root / "public.jsonl.gz", "rt", encoding="utf-8") as raw:
        for line in raw:
            row = json.loads(line)
            at, kind = row["at_ns"], row["kind"]
            name = next((name for name, start, end in limits if start <= at < end), None)
            if kind in ("switch", "disconnect_requested", "disconnect_applied"):
                events[kind] = at
            if kind == "disconnected" and name:
                errors.setdefault(name, Counter())[row["error"]] += 1
            if kind == "send":
                venue = row["venue"]
                frame = json.loads(row["payload"])
                method, symbol = subscription_command(venue, frame)
                if method == "unsubscribe":
                    events["unsubscribe"].append((at, venue, symbol, "sent"))
                if method == "subscribe":
                    key = row["connection"], venue, symbol
                    sessions.setdefault(key, []).append(dict(sent_ns=at, ack_ns=None, first_ns=None))
            if kind != "receive" or row["payload"] == "pong":
                continue
            venue = row["venue"]
            operation, symbol, source_ms = frame_details(venue, json.loads(row["payload"]))
            if name and source_ms is not None:
                delay = round((row["utc_ns"] - source_ms * 10**6) / 1e6, 3)
                key = name, venue
                delays[key] = max(delays.get(key, delay), delay)
            if operation == "unsubscribe":
                events["unsubscribe"].append((at, venue, symbol, "acknowledged"))
            key = row["connection"], venue, symbol
            if key not in sessions:
                continue
            last = sessions[key][-1]
            if operation == "subscribe":
                last["ack_ns"] = at
                if name:
                    accepted[name][venue].add(symbol)
            elif operation == "book" and last["ack_ns"] is not None and last["first_ns"] is None:
                last["first_ns"] = at
    return sessions, events, accepted, delays, errors


def recovery_timeline(name, header, samples, previous_samples, events, sessions):
    if name not in ("switch", "disconnect"):
        return None
    event_kind = "switch" if name == "switch" else "disconnect_requested"
    trigger = events.get(event_kind)
    if trigger is None:
        return None

    def elapsed(at):
        return round((at - trigger) / 1e6, 3) if at is not None else None

    before = header.get("baseline") or next((row["routes"] for row in reversed(previous_samples) if row["in_slot"]), [])
    previously_fresh = {r["coin"] for r in before if r["state"] == "fresh"}
    previous_focus = ({r["coin"] for r in header["baseline"]} if "baseline" in header else
                      {hl for _, hl in previous_samples[-1]["priority_markets"]} if previous_samples else set())
    focus_removed = previous_focus - set(header["focus"])
    affected = set(header["focus"]) if name == "disconnect" else focus_removed
    restored = set(header["focus"])
    if name == "switch" and "baseline" in header:
        restored -= previous_focus
    uncovered = {}
    qualified = {}
    qualified_modes = {}
    applied = events.get("disconnect_applied") if name == "disconnect" and "connection" in header else trigger
    for row in samples:
        if not row["in_slot"] or applied is None or row["observed_ns"] < applied:
            continue
        elapsed_ms = elapsed(row["observed_ns"])
        routes = {r["coin"]: r for r in row["routes"]}
        for coin in affected & routes.keys():
            if routes[coin]["state"] != "fresh":
                uncovered.setdefault(coin, elapsed_ms)
        for coin in routes.keys() & restored:
            if routes[coin]["state"] == "fresh" and (coin not in affected or coin in uncovered):
                qualified.setdefault(coin, elapsed_ms)
                qualified_modes.setdefault(coin, routes[coin]["mode"])
    end = header["started_ns"] + header["seconds"] * 10**9
    connections = [
        dict(venue=venue, symbol=symbol, connection=connection,
             **{field.removesuffix("_ns") + "_ms": elapsed(at) if at is None or at < end else None
                for field, at in attempt.items()})
        for (connection, venue, symbol), attempts in sessions.items() for attempt in attempts
        if trigger <= attempt["sent_ns"] < end and (name != "disconnect" or venue == 21)
    ]
    result = dict(trigger_ns=trigger, affected=sorted(affected), previously_fresh=sorted(previously_fresh),
                focus_removed=sorted(focus_removed) if name == "switch" else [],
                first_observed_uncovered_ms=uncovered,
                first_observed_withdrawal_ms={coin: at for coin, at in uncovered.items()
                                              if coin in previously_fresh},
                first_observed_qualified_ms=qualified, subscriptions=connections)
    if "connection" in header:
        result["connection"] = header["connection"]
        result["first_observed_qualified_modes"] = qualified_modes
        if name == "disconnect":
            result["disconnect_applied_ms"] = elapsed(events.get("disconnect_applied"))
        else:
            result["unsubscribed"] = [
                dict(venue=venue, symbol=symbol, event=event, elapsed_ms=elapsed(at))
                for at, venue, symbol, event in events["unsubscribe"]
                if trigger <= at < end and symbol.removesuffix("-USDT") in focus_removed
            ]
    return result


def summarize(root):
    config = json.loads((root / "config.json").read_text(encoding="utf-8"))
    windows = {}
    skipped = []
    for line in (root / "samples.jsonl").read_text(encoding="utf-8").splitlines():
        row = json.loads(line)
        if "window" in row:
            windows.setdefault(row["window"], []).append(row)
        elif "recovery_not_started" in row:
            skipped.append(row)
    sessions, events, accepted, delays, errors = raw_observations(root, windows)
    result = {}
    previous_samples = []
    for name, (header, *samples) in windows.items():
        planned = 2 * header["seconds"]
        on_time = {}
        for row in samples:
            scheduled = row["scheduled_ms"]
            delay = row["observed_ns"] - header["started_ns"] - scheduled * 1_000_000
            if 0 <= delay < 500_000_000:
                on_time[scheduled] = row
        passes = [t in on_time and on_time[t]["priority_routes"]["covered"] == len(header["focus"])
                  for t in range(0, planned * 500, 500)]
        timeline = recovery_timeline(name, header, samples, previous_samples, events, sessions)
        previous_samples = samples
        longest = streak = 0
        for passed in passes:
            streak = 0 if passed else streak + 1
            longest = max(longest, streak)
        totals = {}
        for field in ("quotes", "priority_routes", "all_routes"):
            totals[field] = count_coverage(sum(r[field]["covered"] for r in on_time.values()),
                                           sum(r[field]["total"] for r in on_time.values()))
        counts = {field: dict(sum((Counter(row[field]) for row in on_time.values()), Counter()))
                  for field in ("quote_gaps", "priority_gaps", "route_gaps", "fresh_depth_modes")}
        skews = [abs(times[0] - times[1]) / 1e6 for row in on_time.values()
                 for route in row["routes"] if (times := route["book_times_ns"]) is not None]
        result[name] = dict(points=count_coverage(sum(passes), planned), missed=planned-len(on_time),
                            pass_99=bool(planned and sum(passes)*100 >= planned*99),
                            longest_uncovered_ms=longest*500, focus=header["focus"], **totals, **counts,
                            confirmed={venue: sorted({s for row in samples for v, s, _, _, _ in row["confirmations"]
                                                     if v == venue}) for venue in (1, 21)},
                            acknowledged_in_window={venue: sorted(symbols)
                                                    for venue, symbols in accepted[name].items()},
                            max_source_to_capture_ms={venue: delays.get((name, venue))
                                                      for venue in (1, 21)},
                            websocket_errors=dict(errors.get(name, {})),
                            max_confirmed_both=max((sum(r["confirmed"] for r in row["routes"])
                                                    for row in samples), default=0),
                            max_observed_leg_skew_ms=max(skews, default=None),
                            max_backlog=max((row["backlog"] for row in samples), default=0),
                            max_pending=max((row["pending"] for row in samples), default=0),
                            http_429={venue: max((r["limited"].get(venue, 0) for r in samples), default=0)
                                      for venue in ("okx", "hyperliquid")},
                            recovery=timeline)
    subscriptions = [dict(connection=connection, venue=venue, symbol=symbol, **attempt)
                     for (connection, venue, symbol), attempts in sessions.items() for attempt in attempts]
    summary = dict(tier=config["tier"], windows=result, subscriptions=subscriptions)
    if "recovery_wait" in config:
        summary["recovery_not_started"] = skipped
    if config.get("compare"):
        summary["comparison"] = compare_paths(root, windows)
    return summary


def milliseconds(values):
    if not values:
        return dict(count=0, p50=None, p95=None, max=None)
    values = sorted(values)
    return dict(count=len(values), p50=round(values[(len(values) - 1) // 2] / 1e6, 3),
                p95=round(values[(len(values) * 95 - 1) // 100] / 1e6, 3),
                max=round(values[-1] / 1e6, 3))


def compare_paths(root, windows):
    header = windows["steady"][0]
    start = windows["warmup"][0]["started_ns"]
    end = header["started_ns"] + header["seconds"] * 10**9
    def read_frames(log, venue):
        acks, books = {}, {}
        for line in log:
            row = json.loads(line)
            at = row.get("received_ns", row["at_ns"])
            if not (start <= at < end and row.get("venue") == venue and row["kind"] == "receive"
                    and row["payload"] != "pong"):
                continue
            operation, symbol, source_ms = frame_details(venue, json.loads(row["payload"]))
            if operation == "subscribe":
                acks.setdefault(symbol, []).append(at)
            elif operation == "book":
                books.setdefault(symbol, {}).setdefault(source_ms, at)
        return acks, books

    comparison = {}
    for venue in (1, 21):
        with gzip.open(root / "public.jsonl.gz", "rt", encoding="utf-8") as log:
            scanner_acks, scanner_books = read_frames(log, venue)
        with (root / f"observer-{venue}.jsonl").open(encoding="utf-8") as log:
            observer_acks, observer_books = read_frames(log, venue)
        comparison[venue] = {}
        for symbol in sorted(observer_acks.keys() | observer_books.keys() | scanner_acks.keys() | scanner_books.keys()):
            direct = observer_books.get(symbol, {})
            scanner = scanner_books.get(symbol, {})
            observed = sorted(direct.values())
            comparison[venue][symbol] = dict(
                observer_acks=len(observer_acks.get(symbol, [])), scanner_acks=len(scanner_acks.get(symbol, [])),
                observer_books=len(direct), scanner_books=len(scanner),
                observer_gaps_ms=milliseconds([b - a for a, b in zip(observed, observed[1:])]),
                matching_frame_delay_ms=milliseconds([scanner[t] - direct[t] for t in direct.keys() & scanner.keys()]))
    stages = {}
    with (root / "scanner-timings.jsonl").open(encoding="utf-8") as log:
        for row in map(json.loads, log):
            if not start <= row["started_ns"] < end:
                continue
            if row["kind"] != "recv" and row["thread"] != "scanner-depth":
                continue
            key = f'{row["venue"]}:{row["kind"]}'
            stages.setdefault(key, []).append(row["ended_ns"] - row["started_ns"])
    return dict(markets=comparison, scanner_stages_ms={key: milliseconds(values) for key, values in stages.items()},
                sampling_lock_wait_ms=milliseconds([r["lock_wait_ns"] for rows in
                                                    (windows["warmup"], windows["steady"]) for r in rows[1:]]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--worker", type=Path)
    parser.add_argument("--tier", type=int, choices=(2, 4, 8, 16, 32))
    parser.add_argument("--seconds", type=int, default=600)
    parser.add_argument("--warmup", type=int, default=30)
    parser.add_argument("--recovery", type=int, default=20)
    parser.add_argument("--recovery-wait", type=int, default=30)
    parser.add_argument("--compare", action="store_true")
    args = parser.parse_args()
    if args.worker:
        if args.tier is None:
            parser.error("--worker requires --tier")
        collect(args.directory, args.worker.resolve(), args.tier, args.seconds, args.warmup, args.recovery,
                args.recovery_wait, args.compare)
    print(json.dumps(summarize(args.directory), ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
