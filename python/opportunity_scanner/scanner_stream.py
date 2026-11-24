"""Multiplex the scanner's priority markets on public depth connections."""

from concurrent.futures import Future
from dataclasses import dataclass
import json
import threading
import time
from typing import Optional


@dataclass(eq=False)
class Subscription:
    identity: tuple
    row: dict
    worker: Optional[tuple] = None
    preparing: Optional[Future] = None
    barrier: str = ""
    acknowledged: bool = False
    sent_at: float = 0
    retry_at: float = 0


class DepthStream:
    def __init__(self, runtime, venue, endpoint, limit):
        self.runtime = runtime
        self.venue = venue
        self.endpoint = endpoint
        self.limit = limit
        self.targets = {}
        self.epoch = 0
        self.changed = threading.Event()
        self.thread = threading.Thread(target=self._run, name="scanner-depth", daemon=True)
        self.thread.start()

    def update(self, targets):
        if self.targets != targets:
            self.targets = targets
            self.changed.set()

    def _send(self, socket, method, symbol):
        if self.venue == 1:
            command = dict(op=method, args=[dict(channel="books5", instId=symbol)])
        else:
            command = dict(method=method, subscription=dict(type="l2Book", coin=symbol, fast=True))
        socket.send(json.dumps(command, separators=(",", ":")))

    def _message(self, payload):
        if payload == "pong":
            return None, None
        frame = json.loads(payload)
        if self.venue == 1:
            event = frame.get("event")
            if event == "error":
                raise ValueError(f"OKX public depth: {frame}")
            arg = frame["arg"]
            if arg["channel"] == "books5":
                return arg["instId"], event or "book"
        else:
            channel, data = frame["channel"], frame.get("data")
            if channel == "error":
                raise ValueError(f"Hyperliquid public depth: {data}")
            if channel == "subscriptionResponse":
                subscription = data["subscription"]
                if subscription["type"] == "l2Book" and subscription.get("fast") is True:
                    return subscription["coin"], data["method"]
            if channel == "l2Book":
                return data["coin"], "book"
        return None, None

    def _retire(self, market, reason):
        if market.preparing is not None:
            future, market.preparing = market.preparing, None
            if not future.cancel():
                future.add_done_callback(self._discard_prepared)
        if market.worker is None:
            return
        try:
            self.runtime._input(market.worker, "disconnected", json.dumps(dict(event=reason)))
        except (OSError, ValueError, RuntimeError) as error:
            self.runtime._stream_result(market, error=error)
        finally:
            self.runtime._close_worker(market.worker)
            market.worker = None

    def _prepare(self, market):
        runtime = self.runtime
        worker = runtime._open(market.identity, row=market.row)
        try:
            runtime._validate_worker_metadata(worker, market.row, runtime._metadata_key(market.row))
            return worker
        except Exception:
            runtime._close_worker(worker)
            raise

    def _discard_prepared(self, future):
        if future.exception() is None:
            self.runtime._close_worker(future.result())

    def _start_preparing(self, market, barrier):
        market.barrier = barrier
        market.preparing = self.runtime.executor.submit(self._prepare, market)

    def _activate(self, market):
        future, market.preparing = market.preparing, None
        market.worker = future.result()
        self.epoch += 1
        market.worker[2]["epoch"] = self.epoch
        result = self.runtime._input(market.worker, "subscribe", market.barrier)
        if result["failure"]:
            raise ValueError(result["failure"])

    def _ingest(self, market, operation, payload, received=None):
        runtime = self.runtime
        try:
            if operation == "rotate":
                self._retire(market, "capture_rotated")
                self._start_preparing(market, json.dumps(dict(event="continued_subscription")))
            elif operation == "subscribe":
                self._start_preparing(market, payload)
            elif operation == "activate":
                self._activate(market)
            else:
                result = runtime._input(market.worker, "book", payload, received=received)
                market.worker[2]["sampled"] |= result["healthy"]
                if result["failure"] == "AwaitingFreshSnapshot":
                    runtime._stream_result(market, error=ValueError(result["failure"]))
                    return
                if result["failure"]:
                    raise ValueError(result["failure"])
                runtime.segments.report_capture(market.row["venue"], market.row["environment"],
                                                market.row["instrument"])
                runtime._stream_result(market, result)
        except Exception as error:
            runtime._stream_result(market, error=error)
            market.retry_at = time.monotonic() + 1
            self._retire(market, "subscription_failed")

    def _receive(self, socket, active):
        last_message = time.monotonic()
        while self.targets and not self.runtime.closing.is_set():
            targets = self.targets
            for symbol, market in tuple(active.items()):
                if not market.acknowledged:
                    continue
                if targets.get(symbol) is market and market.preparing is not None:
                    if market.preparing.done():
                        self._ingest(market, "activate", "")
                    continue
                if targets.get(symbol) is market and market.worker is not None:
                    if (self.runtime._needs_rotation(market.worker)
                            or self.runtime.clock() >= market.worker[2]["next_metadata_ns"]):
                        self._ingest(market, "rotate", "")
                    continue
                self._send(socket, "unsubscribe", symbol)
                del active[symbol]
                self._retire(market, "unsubscribed")
            for symbol, market in targets.items():
                if len(active) == self.limit:
                    break
                if symbol in active or time.monotonic() < market.retry_at:
                    continue
                self._send(socket, "subscribe", symbol)
                active[symbol] = market
                market.acknowledged = False
                market.sent_at = time.monotonic()
            if any(not m.acknowledged and time.monotonic() - m.sent_at >= 5 for m in active.values()):
                raise TimeoutError("public depth subscription acknowledgement timed out")
            try:
                payload = socket.recv(timeout=.25)
            except TimeoutError:
                if time.monotonic() - last_message >= 15:
                    raise TimeoutError("public depth connection idle")
                continue
            received = self.runtime.clock(), self.runtime.utc_clock()
            last_message = time.monotonic()
            symbol, operation = self._message(payload)
            market = active.get(symbol)
            if market is None:
                continue
            if operation == "subscribe" and not market.acknowledged:
                market.acknowledged = True
                if self.targets.get(symbol) is market:
                    self._ingest(market, operation, payload)
            elif operation == "book" and market.worker is not None and self.targets.get(symbol) is market:
                self._ingest(market, operation, payload, received)

    def _run(self):
        runtime = self.runtime
        while True:
            self.changed.clear()
            if runtime.closing.is_set():
                return
            if not self.targets:
                self.changed.wait()
                continue
            active = {}
            error = None
            try:
                with runtime.transport.open_depth_stream(self.endpoint) as socket:
                    self._receive(socket, active)
            except Exception as failure:
                error = failure
            finally:
                if error is not None:
                    for market in self.targets.values():
                        runtime._stream_result(market, error=error)
                for market in active.values():
                    self._retire(market, "disconnected")
            if error is not None:
                runtime.closing.wait(1)
