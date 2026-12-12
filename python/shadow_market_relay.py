"""Feed a live ShadowSimulation through the formal Engine and Gateway sockets."""

import argparse
from contextlib import ExitStack, contextmanager
from decimal import Decimal
import json
from pathlib import Path
from queue import Empty, Full, Queue
import secrets
import socket
import struct
import subprocess
from threading import Event, Lock, Thread
import time

from opportunity_scanner.scanner_runtime import DEFAULT_SCANNER_ADAPTERS, PublicTransport
from strategy_instance import NativeAuthority
from venue_dispatch import MAX_CANONICAL_BYTES, _commit_receipts, relay_committed_commands, relay_order_queries
from venue_recovery import _receive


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
        self.channel = None

    @contextmanager
    def capture(self, executable, directory):
        session = secrets.randbits(52) + 1
        path = directory / str(session)
        path.mkdir()
        self.sequence = self.epoch = 0
        config = dict(self.config, schema=1, session=session, environment="production", export_canonical=True)
        self.session = session
        with subprocess.Popen([executable, path], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            self.channel = NativeAuthority(child, timeout=5, max_frame_bytes=5 * 1024 * 1024)
            try:
                self.channel.request(config)
                yield
            finally:
                child.stdin.close()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
                self.channel.pipes.close()

    def submit(self, engine, operation, payload, received):
        self.sequence += 1
        monotonic, utc = received
        if operation == "subscribe":
            self.epoch = utc
        result = self.channel.request(dict(schema=1, session=self.session, sequence=self.sequence,
                                           operation=operation, epoch=self.epoch, monotonic_ns=monotonic,
                                           utc_ns=utc, payload=payload))
        if (result["session"], result["sequence"]) != (self.session, self.sequence):
            raise ValueError("market capture response identity")
        frames = [bytes.fromhex(frame) for frame in result["canonical_frames"]]
        if any(not 0 < len(frame) < MAX_CANONICAL_BYTES for frame in frames):
            raise ValueError("canonical market frame size")
        _commit_receipts(engine, frames)
        if result["capture_full"] or result["capture_failed"] or result["failure"]:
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
                return "subscribe"
            if message["channel"] == "l2Book" and message["data"]["coin"] == self.symbol:
                return "book"
        return None

    def read(self, publish, stopped):
        try:
            with self.transport.open_depth_stream(self.adapter.depth_streams["production"]) as stream:
                stream.send(json.dumps(self.subscription))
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


def relay_session(engine, gateway, sources, worker, raw_directory):
    pending = Queue(maxsize=64)
    ordered = Lock()
    stopped = Event()
    overflow = Event()

    def publish(source, operation, payload):
        with ordered:
            try:
                pending.put_nowait((source, operation, payload, now()))
            except Full:
                overflow.set()

    with ExitStack() as context:
        for source in sources:
            context.enter_context(source.capture(worker, raw_directory))
            endpoint, _ = source.adapter.routes["production"]
            try:
                metadata = source.adapter.request_public(source.transport, endpoint, "metadata", source.product, source.symbol)
            except (OSError, ValueError) as error:
                raise MarketUnavailable(str(error)) from error
            source.submit(engine, "metadata", metadata, now())
        threads = [Thread(target=source.read, args=(publish, stopped), daemon=True) for source in sources]
        for thread in threads:
            thread.start()
        try:
            # Retire each capture before its rules observation and storage budget expire.
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and not overflow.is_set():
                try:
                    source, operation, payload, received = pending.get(timeout=0.02)
                except Empty:
                    pass
                else:
                    if operation == "receive":
                        operation = source.decode(payload)
                    if operation is None:
                        continue
                    source.submit(engine, operation, payload, received)
                    if operation == "disconnected":
                        raise MarketUnavailable(payload)
                ids = read_projection(engine, "shadow_dispatch")["command_ids"]
                if ids:
                    relay_committed_commands(engine, gateway, ids)
                else:
                    relay_order_queries(engine, gateway)
        finally:
            stopped.set()
            for thread in threads:
                thread.join()
            for source in sources:
                try:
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
    parser.add_argument("--engine", required=True)
    parser.add_argument("--gateway", required=True)
    parser.add_argument("--worker", required=True)
    parser.add_argument("--raw-directory", required=True, type=Path)
    parser.add_argument("--public-books", required=True, type=Path)
    args = parser.parse_args()
    transport = PublicTransport(DEFAULT_SCANNER_ADAPTERS)
    configs = json.loads(args.public_books.read_text())
    with connect(args.engine) as engine, connect(args.gateway) as gateway:
        projection = read_projection(engine, "shadow_market")
        sources = [Source(config, transport) for config in configs]
        configured = {(cfg["venue"], int(cfg["instrument"]), int(cfg["rules_version"]), source.symbol,
                       Decimal(cfg["tick"]), Decimal(cfg["lot"])) for cfg, source in zip(configs, sources)}
        deployed = {(scope["venue"], int(scope["instrument"]), int(scope["version"]), scope["symbol"],
                     Decimal(scope["tick"]), Decimal(scope["lot"])) for scope in projection["scope"]}
        if len(configs) != 2 or configured != deployed or any(cfg.get("discovery") for cfg in configs):
            raise ValueError("public books do not match the committed shadow scope")
        for scope in projection["scope"]:
            if scope["venue"] == 1:
                config = next(cfg for cfg in configs if int(cfg["instrument"]) == int(scope["instrument"]))
                if Decimal(config["minimum_size"]) != Decimal(scope["lot"]) * int(scope["minimum_lots"]):
                    raise ValueError("OKX minimum size does not match the committed shadow scope")
        while True:
            try:
                relay_session(engine, gateway, sources, args.worker, args.raw_directory)
            except MarketUnavailable as error:
                print(f"shadow market waiting: {error}", flush=True)
                time.sleep(1)


if __name__ == "__main__":
    main()
