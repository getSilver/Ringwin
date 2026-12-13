"""Feed a live ShadowSimulation through the formal Engine and Gateway sockets."""

import argparse
from contextlib import ExitStack, contextmanager
from decimal import Decimal
import json
import os
from pathlib import Path
from queue import Empty, Full, Queue
import secrets
import select
import socket
import struct
from threading import Event, Lock, Thread
import time

from opportunity_scanner.scanner_runtime import DEFAULT_SCANNER_ADAPTERS, PublicTransport
from venue_dispatch import (MAX_CANONICAL_BYTES, _commit_receipts, collect_committed_commands,
                            commit_dispatch_receipts, relay_order_queries)
from venue_recovery import _receive
from control_plane_node import relay_engine_strategy


def read_projection(engine, operation, **fields):
    payload = json.dumps(dict(operation=operation, **fields)).encode()
    engine.sendall(b"P" + struct.pack("<I", len(payload)) + payload)
    size, = struct.unpack("<I", _receive(engine, 4))
    if not 0 < size <= 256 * 1024:
        raise ValueError("invalid shadow projection size")
    result = json.loads(_receive(engine, size))
    if "error" in result:
        raise ValueError(result["error"])
    return result


class Source:
    def __init__(self, config, transport):
        self.config = config
        self.transport = transport
        venue = config["venue"]
        self.adapter = transport.adapters[venue]
        binding = config["okx_binding"] if venue == 1 else config["binding"]
        self.symbol = binding["symbol"] if venue == 1 else binding["coin"]
        self.product = binding["product"] if venue == 1 else "linear"
        self.subscription = (
            dict(op="subscribe", args=[dict(channel="books", instId=self.symbol)]) if venue == 1
            else dict(method="subscribe", subscription=dict(type="l2Book", coin=self.symbol, fast=True))
        )
        self.sequence = 0
        self.epoch = 0

    @contextmanager
    def capture(self, connection):
        self.session = secrets.randbits(52) + 1
        self.sequence = self.epoch = 0
        config = dict(self.config, schema=1, session=self.session, environment="production", export_canonical=True)
        self.connection = connection
        connection.sendall(b"M")
        with connection.makefile("rb") as response:
            self.response = response
            if self.exchange(config) != {"ready": True, "schema": 1}:
                raise ValueError("formal market feed did not start capture")
            try:
                yield
            finally:
                connection.sendall(bytes(4))
                if response.read(1) != b"R":
                    raise OSError("formal market feed did not stop capture")

    def exchange(self, request):
        data = json.dumps(request, separators=(",", ":")).encode()
        self.connection.sendall(struct.pack("<I", len(data)) + data)
        payload = self.response.readline(5 * 1024 * 1024)
        if not payload.endswith(b"\n"):
            raise OSError("incomplete formal market response")
        return json.loads(payload)

    def submit(self, engine, operation, payload, received):
        self.sequence += 1
        monotonic, utc = received
        if operation == "subscribe":
            self.epoch = utc
        result = self.exchange(dict(schema=1, session=self.session, sequence=self.sequence,
                                           operation=operation, epoch=self.epoch, monotonic_ns=monotonic,
                                           utc_ns=utc, payload=payload))
        if (result["session"], result["sequence"]) != (self.session, self.sequence):
            raise ValueError("market capture response identity")
        frames = [bytes.fromhex(frame) for frame in result["canonical_frames"]]
        if any(not 0 < len(frame) < MAX_CANONICAL_BYTES for frame in frames):
            raise ValueError("canonical market frame size")
        _commit_receipts(engine, frames)
        if (result["capture_full"] or result["capture_failed"] or
                result["failure"] not in (None, "AwaitingFreshSnapshot")):
            raise MarketUnavailable(result["failure"] or "RawIngress unavailable")

    def decode(self, payload):
        if payload == "pong":
            return None
        message = json.loads(payload)
        if self.config["venue"] == 1:
            if message.get("event") == "error":
                raise MarketUnavailable(message["msg"])
            if message.get("arg") != self.subscription["args"][0]:
                return None
            if message.get("event") == "subscribe":
                return "subscribe"
            if message.get("action") in ("snapshot", "update"):
                return "book"
        else:
            if message["channel"] == "error":
                raise MarketUnavailable(str(message["data"]))
            if message["channel"] == "subscriptionResponse" and message["data"]["method"] == "subscribe":
                if message["data"]["subscription"]["type"] == "l2Book":
                    return "subscribe"
            if message["channel"] == "l2Book" and message["data"]["coin"] == self.symbol:
                return "book"
            if message["channel"] == "activeAssetCtx" and message["data"]["coin"] == self.symbol:
                return "context"
        return None

    def read(self, publish, stopped):
        try:
            with self.transport.open_depth_stream(self.adapter.depth_streams["production"]) as stream:
                stream.send(json.dumps(self.subscription))
                if self.config["venue"] == 21:
                    stream.send(json.dumps(dict(method="subscribe", subscription=dict(type="activeAssetCtx", coin=self.symbol))))
                while not stopped.is_set():
                    try:
                        payload = stream.recv(timeout=5)
                    except TimeoutError as error:
                        raise MarketUnavailable("public depth timed out") from error
                    publish(self, "receive", payload)
        except Exception as error:
            publish(self, "disconnected", json.dumps({"reason": str(error)}))


class MarketUnavailable(RuntimeError):
    pass


def now():
    return time.monotonic_ns(), time.time_ns()


def write_public(connection, item):
    payload = json.dumps(item, separators=(",", ":")).encode()
    connection.sendall(struct.pack("<I", len(payload)) + payload)


def serve_public_session(connection, sources):
    pending = Queue(maxsize=64)
    ordered = Lock()
    stopped = Event()
    overflow = Event()

    def publish(source, operation, payload):
        with ordered:
            try:
                pending.put_nowait((sources.index(source), operation, payload, now()))
            except Full:
                overflow.set()

    for index, source in enumerate(sources):
        endpoint, _ = source.adapter.routes["production"]
        if source.config["venue"] == 1:
            endpoint = "https://openapi.okx.com"
        try:
            metadata = source.adapter.request_public(source.transport, endpoint, "metadata", source.product, source.symbol)
        except (OSError, ValueError) as error:
            write_public(connection, (index, "disconnected", str(error), now()))
            return
        write_public(connection, (index, "metadata", metadata, now()))
    threads = [Thread(target=source.read, args=(publish, stopped), daemon=True) for source in sources]
    for thread in threads:
        thread.start()
    try:
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and not overflow.is_set():
            try:
                item = pending.get(timeout=0.02)
            except Empty:
                continue
            write_public(connection, item)
            if item[1] == "disconnected":
                return
    finally:
        stopped.set()
        for thread in threads:
            thread.join()


def serve_public(path, sources):
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(path)
        try:
            server.listen(1)
            while True:
                connection, _ = server.accept()
                with connection:
                    connection.settimeout(10)
                    try:
                        serve_public_session(connection, sources)
                    except OSError:
                        pass
        finally:
            Path(path).unlink()


def relay_session(engine, gateway, sources, feeds, public_path, engine_lock):
    with ExitStack() as context:
        for source, feed in zip(sources, feeds):
            context.enter_context(source.capture(feed))
        public = context.enter_context(socket.socket(socket.AF_UNIX))
        public.settimeout(10)
        try:
            public.connect(public_path)
        except OSError as error:
            raise MarketUnavailable(str(error)) from error
        pending = None
        try:
            while True:
                if pending is not None and time.monotonic_ns() >= pending[0]:
                    with engine_lock:
                        commit_dispatch_receipts(engine, gateway, *pending[1])
                    pending = None
                timeout = 0.02 if pending is None else min(0.02, max(0, pending[0] - time.monotonic_ns()) / 1e9)
                ready = select.select([public], [], [], timeout)[0]
                if ready:
                    try:
                        size, = struct.unpack("<I", _receive(public, 4))
                    except EOFError:
                        return
                    if not 0 < size <= 5 * 1024 * 1024:
                        raise ValueError("public market relay frame size")
                    index, operation, payload, received = json.loads(_receive(public, size))
                    source = sources[index]
                    if operation == "receive":
                        operation = source.decode(payload)
                    if operation == "context" and not source.epoch:
                        continue
                    if operation is not None:
                        with engine_lock:
                            source.submit(engine, operation, payload, received)
                    if operation == "disconnected":
                        raise MarketUnavailable(payload)
                if pending is not None:
                    continue
                with engine_lock:
                    dispatch = read_projection(engine, "shadow_dispatch")
                    ids = dispatch["command_ids"]
                    if ids:
                        receipts = collect_committed_commands(engine, gateway, ids)
                        delay = dispatch["receipt_visibility_ns"]
                        if delay:
                            pending = time.monotonic_ns() + delay, receipts
                        else:
                            commit_dispatch_receipts(engine, gateway, *receipts)
                    elif not ready:
                        relay_order_queries(engine, gateway)
        finally:
            if pending is not None:
                time.sleep(max(0, pending[0] - time.monotonic_ns()) / 1e9)
                with engine_lock:
                    commit_dispatch_receipts(engine, gateway, *pending[1])
            for source in sources:
                if source.epoch == 0:
                    continue
                try:
                    with engine_lock:
                        source.submit(engine, "expired", '{"event":"capture_ended"}', now())
                except MarketUnavailable:
                    pass


def connect(path):
    connection = socket.socket(socket.AF_UNIX)
    try:
        connection.settimeout(10)
        connection.connect(path)
        if _receive(connection, 2) != b"HR":
            raise ValueError("shadow role recovery incomplete")
        return connection
    except BaseException:
        connection.close()
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine")
    parser.add_argument("--gateway")
    parser.add_argument("--market-feed", action="append", default=[])
    parser.add_argument("--public-socket", required=True)
    parser.add_argument("--serve-public", action="store_true")
    parser.add_argument("--web-relay-fd", type=int)
    parser.add_argument("--allow-pair-approval", action="store_true")
    parser.add_argument("--public-books", required=True, type=Path)
    args = parser.parse_args()
    transport = PublicTransport(DEFAULT_SCANNER_ADAPTERS)
    configs = json.loads(args.public_books.read_text())
    sources = [Source(config, transport) for config in configs]
    if args.serve_public:
        serve_public(args.public_socket, sources)
        return
    if not args.engine or not args.gateway or len(args.market_feed) != 2:
        parser.error("the supervisor requires Engine, Gateway and two market-feed sockets")
    with ExitStack() as context:
        engine = context.enter_context(connect(args.engine))
        gateway = context.enter_context(connect(args.gateway))
        feeds = [context.enter_context(connect(path)) for path in args.market_feed]
        projection = read_projection(engine, "shadow_market")
        engine_lock = Lock()
        if args.web_relay_fd is not None:
            web = context.enter_context(socket.socket(fileno=os.dup(args.web_relay_fd)))
            Thread(target=relay_engine_strategy, args=(web, engine),
                   kwargs=dict(pair_approval=args.allow_pair_approval, native=True, engine_lock=engine_lock), daemon=True).start()
        configured = {(cfg["venue"], int(cfg["instrument"]), int(cfg["rules_version"]), source.symbol,
                       Decimal(cfg["tick"]), Decimal(cfg["lot"])) for cfg, source in zip(configs, sources)}
        deployed = {(scope["venue"], int(scope["instrument"]), int(scope["version"]), scope["symbol"],
                     Decimal(scope["tick"]), Decimal(scope["lot"])) for scope in projection["scope"]}
        if len(configs) != 2 or configured != deployed or any(cfg.get("discovery") for cfg in configs):
            raise ValueError("public books do not match the committed shadow scope")
        for scope in projection["scope"]:
            if scope["venue"] == 1:
                config = next(cfg for cfg in configs if int(cfg["instrument"]) == int(scope["instrument"]))
                if (config["okx_binding"]["product"] != "spot" or
                        Decimal(config["minimum_size"]) != Decimal(scope["lot"]) * int(scope["minimum_lots"])):
                    raise ValueError("OKX minimum size does not match the committed shadow scope")
        while True:
            try:
                relay_session(engine, gateway, sources, feeds, args.public_socket, engine_lock)
            except MarketUnavailable as error:
                print(f"shadow market waiting: {error}", flush=True)
                time.sleep(1)


if __name__ == "__main__":
    main()
