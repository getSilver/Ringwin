"""Multiplex the scanner's priority markets on public depth connections."""

from collections import deque
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass
import json
from queue import Empty, Full, Queue
import threading
import time
from typing import Optional


OKX_DEPTH_QUEUE_CAPACITY = 64
OKX_DEPTH_MAX_QUEUE_NS = 2_000_000_000
OKX_BOOK_PUBLICATION_NS = 100_000_000


@dataclass(eq=False)
class Subscription:
    identity: tuple
    row: dict
    worker: Optional[tuple] = None
    preparing: Optional[Future] = None
    successor: Optional[tuple] = None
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
            return None, None, None
        frame = json.loads(payload)
        if self.venue == 1:
            event = frame.get("event")
            if event == "error":
                raise ValueError(f"OKX public depth: {frame}")
            arg = frame["arg"]
            if arg["channel"] == "books5":
                return arg["instId"], event or "book", frame.get("data")
        else:
            channel, data = frame["channel"], frame.get("data")
            if channel == "error":
                raise ValueError(f"Hyperliquid public depth: {data}")
            if channel == "subscriptionResponse":
                subscription = data["subscription"]
                if subscription["type"] == "l2Book" and subscription.get("fast") is True:
                    return subscription["coin"], data["method"], None
            if channel == "l2Book":
                return data["coin"], "book", None
        return None, None, None

    def _retire(self, market, reason):
        if market.preparing is not None:
            future, market.preparing = market.preparing, None
            if not future.cancel():
                future.add_done_callback(self._discard_prepared)
        successor, market.successor = market.successor, None
        if successor is not None:
            self._close_capture(market, successor, reason)
        if market.worker is not None:
            self._close_capture(market, market.worker, reason)
            market.worker = None

    def _close_capture(self, market, worker, reason):
        try:
            self.runtime._input(worker, "disconnected", json.dumps(dict(event=reason)))
        except (OSError, ValueError, RuntimeError) as error:
            self.runtime._stream_result(market, error=error)
        finally:
            self.runtime._close_worker(worker)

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

    def _activate(self, worker, barrier, received=None):
        self.epoch += 1
        worker[2]["epoch"] = self.epoch
        received = received or (self.runtime.clock(), self.runtime.utc_clock())
        worker[2]["stream_started_ns"] = received[0]
        result = self.runtime._input(worker, "subscribe", barrier, received=received)
        if result["failure"]:
            raise ValueError(result["failure"])

    def _decode_book(self, market, payload, received):
        runtime = self.runtime
        result = runtime._input(market.worker, "book", payload, received=received)
        market.worker[2]["sampled"] |= result["healthy"]
        if result["failure"] == "AwaitingFreshSnapshot":
            return result, None
        if result["failure"]:
            raise ValueError(result["failure"])
        successor = market.successor
        if successor is not None and received[0] >= successor[2]["stream_started_ns"]:
            first = runtime._input(successor, "book", payload, received=received)
            if first["failure"] and first["failure"] != "AwaitingFreshSnapshot":
                raise ValueError(first["failure"])
            if first["healthy"]:
                successor[2]["sampled"] = True
                return first, successor
        return result, None

    def _complete_book(self, market, outcome, received, book_data, pending):
        runtime = self.runtime
        result, successor = outcome
        if result["failure"] == "AwaitingFreshSnapshot":
            if pending is not None:
                pending.pop(market, None)
            runtime._stream_result(market, error=ValueError(result["failure"]))
            return
        if successor is not None:
            self._close_capture(market, market.worker, "capture_rotated")
            market.worker, market.successor = successor, None
        runtime.segments.report_capture(market.row["venue"], market.row["environment"], market.row["instrument"])
        if self.venue != 1:
            runtime._stream_result(market, result)
            return
        received_ns, received_utc_ns = received
        source_age_ns = received_utc_ns - int(book_data[0]["ts"]) * 1_000_000
        source_expires_ns = received_ns + runtime.console.max_age_ns - source_age_ns
        if result["healthy"]:
            pending[market] = (market.worker, result, None, source_expires_ns)
        else:
            pending.pop(market, None)
            runtime._stream_result(market, result, source_expires_ns=source_expires_ns)

    def _fail_market(self, market, error):
        self.runtime._stream_result(market, error=error)
        market.retry_at = time.monotonic() + 1
        self._retire(market, "subscription_failed")

    def _ingest(self, market, operation, payload, received=None):
        try:
            if operation == "subscribe":
                self._activate(market.worker, payload, received)
            elif operation == "continue":
                self._activate(market.successor, payload)
            else:
                self._complete_book(market, self._decode_book(market, payload, received), received, None, None)
        except Exception as error:
            self._fail_market(market, error)

    def _read_message(self, socket, timeout=.25):
        payload = socket.recv(timeout=timeout)
        return payload, (self.runtime.clock(), self.runtime.utc_clock())

    @contextmanager
    def _messages(self, socket):
        if self.venue != 1:
            yield lambda timeout: self._read_message(socket, timeout)
            return

        messages = Queue(OKX_DEPTH_QUEUE_CAPACITY)
        stopped = threading.Event()
        failed = Future()

        def read():
            try:
                while not stopped.is_set():
                    try:
                        message = self._read_message(socket)
                    except TimeoutError:
                        continue
                    try:
                        messages.put_nowait(message)
                    except Full:
                        raise RuntimeError("OKX depth receive queue full") from None
            except Exception as error:
                failed.set_exception(error)

        def take(timeout):
            if failed.done():
                failed.result()
            try:
                message = messages.get(timeout=timeout)
            except Empty:
                if failed.done():
                    failed.result()
                raise TimeoutError from None
            if failed.done():
                failed.result()
            if self.runtime.clock() - message[1][0] >= OKX_DEPTH_MAX_QUEUE_NS:
                raise RuntimeError("OKX depth receive queue expired")
            return message

        reader = threading.Thread(target=read, name="scanner-okx-receive", daemon=True)
        reader.start()
        try:
            yield take
        finally:
            stopped.set()
            reader.join()

    def _receive(self, socket, active, receive, book_pool):
        last_message = time.monotonic()
        pending = {}
        book_queues = {}
        book_tasks = {}
        next_book_publication = 0
        while self.targets and not self.runtime.closing.is_set():
            targets = self.targets
            for symbol, market in tuple(active.items()):
                wanted = targets.get(symbol) is market
                if market in book_tasks:
                    future, received, book_data = book_tasks[market]
                    if not future.done():
                        continue
                    del book_tasks[market]
                    if wanted:
                        try:
                            self._complete_book(market, future.result(), received, book_data, pending)
                        except Exception as error:
                            pending.pop(market, None)
                            self._fail_market(market, error)
                if market.preparing is not None and market.preparing.done() and wanted:
                    future, market.preparing = market.preparing, None
                    try:
                        prepared = future.result()
                    except Exception as error:
                        self.runtime._stream_result(market, error=error)
                        market.retry_at = time.monotonic() + 1
                        if not market.acknowledged:
                            del active[symbol]
                            continue
                    else:
                        if market.acknowledged:
                            barrier = '{"event":"continued_subscription"}'
                            if (self.runtime.clock() < market.worker[2]["next_metadata_ns"]
                                    and not self.runtime._needs_rotation(market.worker)):
                                market.successor = prepared
                                self._ingest(market, "continue", barrier)
                            else:
                                self.runtime._stream_result(market, error=ValueError("depth capture rotation interrupted"))
                                self._retire(market, "capture_rotated")
                                market.worker = prepared
                                self._ingest(market, "subscribe", barrier)
                        else:
                            market.worker = prepared
                            self._send(socket, "subscribe", symbol)
                            market.sent_at = last_message = time.monotonic()
                if not market.acknowledged:
                    if not wanted and market.preparing is not None:
                        del active[symbol]
                        self._retire(market, "unsubscribed")
                    continue
                if wanted and market.worker is not None and time.monotonic() >= market.retry_at:
                    remaining = market.worker[2]["next_metadata_ns"] - self.runtime.clock()
                    if remaining > 0 and not self.runtime._needs_rotation(market.worker):
                        if remaining < 5_000_000_000 and market.preparing is None and market.successor is None:
                            market.preparing = self.runtime.executor.submit(self._prepare, market)
                        if market in book_queues:
                            queue = book_queues[market]
                            payload, received, book_data = queue.popleft()
                            if not queue:
                                del book_queues[market]
                            if self.runtime.clock() - received[0] >= OKX_DEPTH_MAX_QUEUE_NS:
                                raise RuntimeError("OKX depth worker queue expired")
                            if received[0] >= market.worker[2]["stream_started_ns"]:
                                future = book_pool.submit(self._decode_book, market, payload, received)
                                book_tasks[market] = future, received, book_data
                        continue
                book_queues.pop(market, None)
                pending.pop(market, None)
                if wanted and market.worker is not None:
                    self.runtime._stream_result(market, error=ValueError("depth subscription interrupted"))
                self._send(socket, "unsubscribe", symbol)
                del active[symbol]
                self._retire(market, "unsubscribed")
            for symbol, market in targets.items():
                if len(active) == self.limit:
                    break
                if symbol in active or time.monotonic() < market.retry_at:
                    continue
                market.preparing = self.runtime.executor.submit(self._prepare, market)
                active[symbol] = market
                market.acknowledged = False
            if any(m.preparing is None and not m.acknowledged and time.monotonic() - m.sent_at >= 5 for m in active.values()):
                raise TimeoutError("public depth subscription acknowledgement timed out")
            now = self.runtime.clock()
            if pending and now >= next_book_publication:
                self.runtime._stream_results(pending)
                pending.clear()
                next_book_publication = now + OKX_BOOK_PUBLICATION_NS
            try:
                timeout = min(.25, max(0, (next_book_publication - self.runtime.clock()) / 1e9)) if pending else .25
                payload, received = receive(min(timeout, .025) if book_tasks else timeout)
            except TimeoutError:
                if any(m.preparing is None for m in active.values()) and time.monotonic() - last_message >= 15:
                    raise TimeoutError("public depth connection idle")
                continue
            last_message = time.monotonic()
            symbol, operation, book_data = self._message(payload)
            market = active.get(symbol)
            if market is None:
                continue
            if operation == "subscribe" and not market.acknowledged and market.worker is not None:
                market.acknowledged = True
                if self.targets.get(symbol) is market:
                    self._ingest(market, operation, payload, received if self.venue == 1 else None)
            elif (operation == "book" and market.acknowledged and market.worker is not None
                  and received[0] >= market.worker[2]["stream_started_ns"] and self.targets.get(symbol) is market):
                if book_pool is None:
                    self._ingest(market, operation, payload, received)
                else:
                    if sum(map(len, book_queues.values())) >= OKX_DEPTH_QUEUE_CAPACITY:
                        raise RuntimeError("OKX depth worker queue full")
                    book_queues.setdefault(market, deque()).append((payload, received, book_data))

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
            book_pool = (ThreadPoolExecutor(max_workers=self.limit, thread_name_prefix="scanner-okx-book")
                         if self.venue == 1 else None)
            error = None
            try:
                with runtime.transport.open_depth_stream(self.endpoint) as socket:
                    with self._messages(socket) as receive:
                        self._receive(socket, active, receive, book_pool)
            except Exception as failure:
                error = failure
            finally:
                if error is not None:
                    for market in self.targets.values():
                        runtime._stream_result(market, error=error)
                if book_pool is not None:
                    book_pool.shutdown()
                for market in active.values():
                    self._retire(market, "disconnected")
            if error is not None:
                runtime.closing.wait(1)
