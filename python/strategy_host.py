"""Bounded StrategyHost process; Zig validates and copies every data-plane frame."""

import argparse
import gc
import hashlib
import json
import os
import struct
import sys
import time
from typing import NamedTuple
import strategy_state

CROSS_VENUE_STATE_SCHEMA = strategy_state.SCHEMA

MAGIC = b"QSHC"
HEADER_LEN = 64
MAX_BRIDGE_PAYLOAD = 8 * 1024 * 1024 + 192 + 8
PROTOCOL = 1
SCHEMA_REGISTRY = 0x0102030405060708090A0B0C0D0E0F10
HOST_BUILD = 0x1112131415161718191A1B1C1D1E1F20
STRATEGY_MANIFEST = b"\x31" * 32
CHECKPOINT_MANIFEST = b"\x42" * 32
PYTHON_ABI = (sys.version_info.major << 16) | (sys.version_info.minor << 8)

SESSION_PLAN = 1
BEGIN_RECOVERY = 2
ACTIVATE_STRATEGY = 3
INPUT_BATCH = 4
SHUTDOWN = 6
REQUEST_CHECKPOINT = 7
HOST_HELLO = 101
STRATEGY_RECOVERED = 102
STRATEGY_FAULTED = 103
RECOVERY_REQUIRED = 104
STRATEGY_OUTPUT = 105
HOST_HEARTBEAT = 106
SHUTDOWN_ACK = 107
CHECKPOINT_CONTENT = 108


class RecoveryNeeded(RuntimeError):
    def __init__(self, reason, last_batch=0, last_cursor=0):
        super().__init__(f"recovery required: {reason}")
        self.reason = reason
        self.last_batch = last_batch
        self.last_cursor = last_cursor


def _crc32c_tables():
    entries = []
    for value in range(256):
        crc = value
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if crc & 1 else 0)
        entries.append(crc)
    tables = [tuple(entries)]
    for _ in range(3):
        tables.append(tuple((crc >> 8) ^ entries[crc & 0xFF] for crc in tables[-1]))
    return tuple(tables)


_CRC32C_TABLES = _crc32c_tables()


def crc32c(data):
    t0, t1, t2, t3 = _CRC32C_TABLES
    crc = 0xFFFFFFFF
    end = len(data) & ~3
    for (word,) in struct.iter_unpack("<I", memoryview(data)[:end]):
        crc ^= word
        crc = t3[crc & 0xFF] ^ t2[(crc >> 8) & 0xFF] ^ t1[(crc >> 16) & 0xFF] ^ t0[crc >> 24]
    for byte in data[end:]:
        crc = (crc >> 8) ^ t0[(crc ^ byte) & 0xFF]
    return crc ^ 0xFFFFFFFF


def read_exact(stream, size):
    chunks = bytearray()
    while len(chunks) != size:
        chunk = stream.read(size - len(chunks))
        if not chunk:
            raise EOFError
        chunks.extend(chunk)
    return bytes(chunks)


def read_frame(stream):
    frame_len = struct.unpack("<I", read_exact(stream, 4))[0]
    if frame_len < HEADER_LEN or frame_len > HEADER_LEN + MAX_BRIDGE_PAYLOAD:
        raise ValueError("invalid bridge frame length")
    frame = read_exact(stream, frame_len)
    if frame[:4] != MAGIC:
        raise ValueError("invalid bridge magic")
    version, header_len, _, schema_version = struct.unpack_from("<HHHH", frame, 4)
    flags, total_len, payload_len = struct.unpack_from("<III", frame, 12)
    if (
        version != PROTOCOL
        or header_len != HEADER_LEN
        or schema_version != 1
        or flags != 0
        or total_len != frame_len
        or payload_len != frame_len - HEADER_LEN
        or struct.unpack_from("<I", frame, 36)[0] != 0
        or crc32c(frame[HEADER_LEN:]) != struct.unpack_from("<I", frame, 56)[0]
        or crc32c(frame[:60]) != struct.unpack_from("<I", frame, 60)[0]
    ):
        raise ValueError("invalid bridge frame")
    session = (
        struct.unpack_from("<Q", frame, 24)[0],
        struct.unpack_from("<I", frame, 32)[0],
        struct.unpack_from("<Q", frame, 40)[0],
    )
    return struct.unpack_from("<H", frame, 8)[0], session, struct.unpack_from("<Q", frame, 48)[0], frame[64:]


def write_frame(stream, message_type, session, sequence, payload=b""):
    frame = bytearray(HEADER_LEN + len(payload))
    frame[:4] = MAGIC
    struct.pack_into("<HHHHIII", frame, 4, PROTOCOL, HEADER_LEN, message_type, 1, 0, len(frame), len(payload))
    struct.pack_into("<QIIQQ", frame, 24, session[0], session[1], 0, session[2], sequence)
    struct.pack_into("<I", frame, 56, crc32c(payload))
    struct.pack_into("<I", frame, 60, crc32c(frame[:60]))
    frame[64:] = payload
    stream.write(struct.pack("<I", len(frame)))
    stream.write(frame)
    stream.flush()


def hello_payload(plan_payload):
    session = (
        struct.unpack_from("<Q", plan_payload, 48)[0],
        struct.unpack_from("<I", plan_payload, 56)[0],
        struct.unpack_from("<Q", plan_payload, 64)[0],
    )
    payload = bytearray(160)
    payload[0:16] = HOST_BUILD.to_bytes(16, "little")
    payload[16:32] = SCHEMA_REGISTRY.to_bytes(16, "little")
    struct.pack_into("<QIHHQI", payload, 32, session[0], session[1], PROTOCOL, 0, session[2], PYTHON_ABI)
    payload[64:96] = STRATEGY_MANIFEST
    payload[96:128] = CHECKPOINT_MANIFEST
    payload[128:160] = hashlib.sha256(plan_payload).digest()
    return session, bytes(payload)


def output_header(batch, session, strategy_identity, config_version, activation_identity, schema, member_len):
    source_batch = struct.unpack_from("<Q", batch, 72)[0]
    strategy_cursor = struct.unpack_from("<Q", batch, 88)[0]
    schema_registry = int.from_bytes(batch[16:32], "little")
    frame = bytearray(128 + member_len)
    frame[:4] = b"QSHO"
    struct.pack_into("<HHII", frame, 4, 1, 128, 0, len(frame))
    frame[16:32] = schema_registry.to_bytes(16, "little")
    struct.pack_into("<QIIQ", frame, 32, session[0], session[1], 0, session[2])
    struct.pack_into("<Q", frame, 56, source_batch)
    frame[64:80] = strategy_identity.to_bytes(16, "little")
    struct.pack_into("<QQHHII", frame, 80, strategy_cursor, config_version, 1, schema, 1, member_len)
    frame[108:124] = activation_identity.to_bytes(16, "little")
    return frame


def output_query_frame(batch, session, strategy, config, activation, first_sequence, intent_sequence, *, cancel=False):
    frame = output_header(batch, session, strategy, config, activation, 4 if cancel else 3, 16)
    struct.pack_into("<QQ", frame, 128, first_sequence, intent_sequence)
    struct.pack_into("<I", frame, 124, crc32c(frame[:124] + frame[128:]))
    return bytes(frame)


def output_frame(batch, args, session, intent_sequence=None, limit_price=None):
    rules_version = getattr(args, "limit_price_rules_version", None)
    frame = output_header(batch, session, int(args.strategy_identity, 0), args.config_version,
                          int(args.activation_identity, 0), 1, 80 if rules_version is None else 104)
    side = 1 if args.side == "buy" else 2
    time_in_force = {"gtc": 1, "ioc": 2, "post-only": 3}[args.time_in_force]
    struct.pack_into(
        "<HBBBBH",
        frame,
        128,
        1 if rules_version is None else 2,
        side,
        2 if args.time_in_force == "post-only" else 1,
        time_in_force,
        int(args.portfolio_reduce_only),
        0,
    )
    struct.pack_into("<Q", frame, 136, args.intent_sequence if intent_sequence is None else intent_sequence)
    frame[144:160] = getattr(args, "portfolio_identity", 1).to_bytes(16, "little")
    frame[160:176] = getattr(args, "exchange_account_identity", 2).to_bytes(16, "little")
    frame[176:192] = args.instrument_identity.to_bytes(16, "little")
    struct.pack_into("<qq", frame, 192, args.quantity, args.limit_price if limit_price is None else limit_price)
    if rules_version is not None:
        struct.pack_into("<Q", frame, 208, rules_version)
        frame[216:232] = args.limit_price_tick_coefficient.to_bytes(16, "little", signed=True)
    struct.pack_into("<I", frame, 124, crc32c(frame[:124] + frame[128:]))
    return bytes(frame)


def output_group_frame(batch, args, session, first_sequence, second_args=None):
    """Schema 2 is one complete ordered group, never two output messages."""
    first = output_frame(batch, args, session, first_sequence)
    second = bytearray(output_frame(batch, second_args or args, session, first_sequence + 1)[128:])
    if second_args is None:
        second[32:48] = getattr(args, "second_exchange_account_identity", 4).to_bytes(16, "little")
        second[48:64] = (getattr(args, "second_instrument_identity", None) or args.instrument_identity).to_bytes(16, "little")
        second[2] = 2
    if len(first) - 128 != len(second):
        raise ValueError("mixed group price units")
    frame = bytearray(first + second)
    struct.pack_into("<I", frame, 12, len(frame))
    struct.pack_into("<HII", frame, 98, 2, 2, 2 * len(second))
    struct.pack_into("<I", frame, 124, crc32c(frame[:124] + frame[128:]))
    return bytes(frame)


def benchmark_frame(batch, session, callbacks, disabled, checksum):
    payload = struct.pack("<IIIq", callbacks, disabled, 0, checksum)
    frame = bytearray(128 + len(payload))
    frame[:4] = b"QSHO"
    struct.pack_into("<HHII", frame, 4, 1, 128, 0, len(frame))
    frame[16:32] = int.from_bytes(batch[16:32], "little").to_bytes(16, "little")
    struct.pack_into("<QIIQ", frame, 32, session[0], session[1], 0, session[2])
    struct.pack_into("<Q", frame, 56, struct.unpack_from("<Q", batch, 72)[0])
    frame[64:80] = (1).to_bytes(16, "little")
    struct.pack_into("<QQHHII", frame, 80, struct.unpack_from("<Q", batch, 88)[0], 1, 2, 1, 1, len(payload))
    frame[108:124] = (0).to_bytes(16, "little")
    frame[128:] = payload
    struct.pack_into("<I", frame, 124, crc32c(frame[:124] + frame[128:]))
    return bytes(frame)


def read_input(session, zig_sequence):
    message_type, received_session, sequence, payload = read_frame(sys.stdin.buffer)
    if message_type != INPUT_BATCH or received_session != session or sequence != zig_sequence[0]:
        raise RecoveryNeeded(2)
    zig_sequence[0] += 1
    return payload


def publish_intent(session, host_sequence, frame):
    write_frame(sys.stdout.buffer, STRATEGY_OUTPUT, session, host_sequence[0], frame)
    host_sequence[0] += 1


def validate_batch_schema(batch):
    if int.from_bytes(batch[16:32], "little") != SCHEMA_REGISTRY:
        raise RecoveryNeeded(2)
    offset = 128
    while offset < len(batch):
        record_len, _, event_type, schema_version = struct.unpack_from("<IIHH", batch, offset)
        if event_type not in range(1, 9) or schema_version != 1:
            raise RecoveryNeeded(2)
        if event_type == 8:
            payload_len = struct.unpack_from("<I", batch, offset + 4)[0]
            decode_market_trade(batch[offset + 64:offset + 64 + payload_len])
        if event_type == 7:
            payload_len = struct.unpack_from("<I", batch, offset + 4)[0]
            decode_depth_snapshot(batch[offset + 64:offset + 64 + payload_len])
        offset += record_len


def decode_book_health(payload):
    """Decode the Writer's book health, including cutoffs with no usable depth."""
    if (len(payload) != 26 or not any(payload[:16]) or payload[24] > 2 or
            payload[25] > 1 or (payload[25] and payload[24] != 1)):
        raise RecoveryNeeded(2)
    return {
        "instrument": int.from_bytes(payload[:16], "little"),
        "rules_version": int.from_bytes(payload[16:24], "little"),
        "health": ("awaiting_snapshot", "healthy", "gap")[payload[24]],
        "depth_available": bool(payload[25]),
    }


def decode_depth_snapshot(payload):
    """Canonical depth v1: eight levels per side, integer ticks/lots only."""
    if len(payload) != 704 or any(payload[45:48]) or any(payload[56:64]) or payload[44] > 1 or any(x > 1 for x in payload[42:44]):
        raise RecoveryNeeded(2)
    instrument = int.from_bytes(payload[:16], "little")
    rules, sequence, visible_at = struct.unpack_from("<QQQ", payload, 16)
    epoch = int.from_bytes(payload[48:56], "little")
    if (payload[44] == 1 and (not epoch or not sequence)) or (payload[44] == 0 and epoch):
        raise RecoveryNeeded(2)
    counts = payload[40:42]
    if not instrument or not rules or any(n < 1 or n > 8 for n in counts):
        raise RecoveryNeeded(2)
    sides = []
    for side, count in enumerate(counts):
        levels = []
        start = 64 + side * 320
        end = start + count * 40
        if payload[end:start + 320] != bytes((8 - count) * 40):
            raise RecoveryNeeded(2)
        for offset in range(start, end, 40):
            ticks = int.from_bytes(payload[offset:offset + 16], "little", signed=True)
            present = payload[offset + 16]
            lots = int.from_bytes(payload[offset + 24:offset + 40], "little", signed=True)
            if present > 1 or any(payload[offset + 17:offset + 24]) or (not present and lots):
                raise RecoveryNeeded(2)
            if ticks <= 0 or (present and lots < 0):
                raise RecoveryNeeded(2)
            if levels and (ticks >= levels[-1][0] if side == 0 else ticks <= levels[-1][0]):
                raise RecoveryNeeded(2)
            levels.append((ticks, lots if present else None))
        sides.append(tuple(levels))
    if sides[0][0][0] >= sides[1][0][0]:
        raise RecoveryNeeded(2)
    return {"instrument": instrument, "rules_version": rules, "sequence": sequence,
            "visible_at_ns": visible_at, "bids": sides[0], "asks": sides[1],
            "bids_truncated": bool(payload[42]), "asks_truncated": bool(payload[43]),
            **({"sequence_kind": "capture", "capture_epoch": epoch} if payload[44] else {})}


def encode_depth_snapshot(book):
    """Canonical depth inverse for offline joint-path replay; same validated wire."""
    encoded = _pack_depth_snapshot(book)
    decode_depth_snapshot(encoded)
    return encoded


def _pack_depth_snapshot(book):
    if type(book) is not dict or set(book) - {"sequence_kind", "capture_epoch"} != {"instrument", "rules_version", "sequence", "visible_at_ns",
                                             "bids", "asks", "bids_truncated", "asks_truncated"}:
        raise ValueError("invalid depth fields")
    payload = bytearray(704)
    if book.get("sequence_kind", "venue") not in ("venue", "capture"):
        raise ValueError("invalid sequence kind")
    payload[44] = book.get("sequence_kind") == "capture"
    epoch = book.get("capture_epoch", 0)
    if type(epoch) is not int:
        raise ValueError("invalid capture epoch")
    payload[48:56] = epoch.to_bytes(8, "little")
    for name, offset, size in (("instrument", 0, 16), ("rules_version", 16, 8),
                                ("sequence", 24, 8), ("visible_at_ns", 32, 8)):
        if type(book[name]) is not int:
            raise ValueError("invalid depth integer")
        payload[offset:offset+size] = book[name].to_bytes(size, "little")
    for side, name in enumerate(("bids", "asks")):
        levels = book[name]
        if type(levels) is not tuple or not 1 <= len(levels) <= 8 or type(book[name+"_truncated"]) is not bool:
            raise ValueError("invalid depth side")
        payload[40+side] = len(levels)
        payload[42+side] = book[name+"_truncated"]
        for index, level in enumerate(levels):
            if type(level) is not tuple or len(level) != 2:
                raise ValueError("invalid depth level")
            ticks, lots = level
            if type(ticks) is not int or (lots is not None and type(lots) is not int):
                raise ValueError("invalid depth integer")
            offset = 64+(side*8+index)*40
            payload[offset:offset+16] = ticks.to_bytes(16, "little", signed=True)
            payload[offset+16] = lots is not None
            payload[offset+24:offset+40] = (0 if lots is None else lots).to_bytes(16, "little", signed=True)
    return bytes(payload)


def trade_once(args, session, zig_sequence, host_sequence):
    for index in range(args.trade_batches):
        batch = read_input(session, zig_sequence)
        validate_batch_schema(batch)
        price = None
        if args.price_from_input:
            if len(batch) != 200 or struct.unpack_from("<I", batch, 128)[0] != 72 or struct.unpack_from("<I", batch, 132)[0] != 8:
                raise RecoveryNeeded(2)
            price = struct.unpack_from("<q", batch, 192)[0]
            if price <= 0:
                raise RecoveryNeeded(2)
        publish_intent(session, host_sequence, output_group_frame(batch, args, session, args.intent_sequence + index * 2) if args.intent_group else output_frame(batch, args, session, args.intent_sequence + index, price))


def await_direct_activation(args, session, zig_sequence):
    message_type, received_session, sequence, activation = read_frame(sys.stdin.buffer)
    if (
        message_type != ACTIVATE_STRATEGY
        or received_session != session
        or sequence != zig_sequence[0]
        or len(activation) != 72
        or int.from_bytes(activation[0:16], "little") != int(args.strategy_identity, 0)
        or int.from_bytes(activation[16:32], "little") != int(args.activation_identity, 0)
        or not any(activation[40:72])
    ):
        raise ValueError("invalid direct activation")
    zig_sequence[0] += 1


def prepare_benchmark(args):
    states = [index + 1 for index in range(args.benchmark_strategies)]
    active = [True] * args.benchmark_strategies
    return states, active


def benchmark_once(args, session, zig_sequence, host_sequence, prepared):
    states, active = prepared
    for batch_index in range(args.benchmark_batches):
        batch = read_input(session, zig_sequence)
        validate_batch_schema(batch)
        callbacks = 0
        event_count = struct.unpack_from("<I", batch, 104)[0]
        if args.benchmark_perturbed and args.benchmark_scenario == "gc_exception":
            if batch_index % 250 == 0:
                gc.collect()
            if batch_index == 50:
                try:
                    raise RuntimeError("representative strategy failure")
                except RuntimeError:
                    active[0] = False
        for event_index in range(event_count):
            for index, enabled in enumerate(active):
                if not enabled:
                    continue
                value = states[index]
                value = (
                    value * 1_103_515_245 + batch_index + event_index + index
                ) & 0x7FFFFFFF
                if args.benchmark_perturbed and args.benchmark_scenario == "recovery":
                    for replay in range(8):
                        value = (value * 33 + replay) & 0x7FFFFFFF
                states[index] = value
                callbacks += 1
        if args.benchmark_perturbed and args.benchmark_scenario == "slow":
            value = states[-1]
            for spin in range(20_000):
                value = (value * 33 + spin) & 0x7FFFFFFF
            states[-1] = value
        publish_intent(
            session,
            host_sequence,
            benchmark_frame(batch, session, callbacks, active.count(False), sum(states)),
        )


def decode_payload_checkpoint(container):
    if (
        len(container) < 192
        or len(container) > 192 + 8 * 1024 * 1024
        or container[:4] != b"QSSC"
        or struct.unpack_from("<HHII", container, 4) != (1, 192, 0, len(container))
        or struct.unpack_from("<HH", container, 84) != (1, 0)
        or struct.unpack_from("<I", container, 112)[0] != len(container) - 192
        or any(container[152:188])
        or crc32c(container[:188]) != struct.unpack_from("<I", container, 188)[0]
    ):
        raise ValueError("invalid checkpoint header")
    payload = container[192:]
    if (
        crc32c(payload) != struct.unpack_from("<I", container, 116)[0]
        or hashlib.sha256(container[:120] + payload).digest() != container[120:152]
    ):
        raise ValueError("invalid checkpoint content")
    return checkpoint_metadata(container), payload


def decode_checkpoint(container):
    metadata, payload = decode_payload_checkpoint(container)
    if metadata["state_schema"] == CROSS_VENUE_STATE_SCHEMA:
        if metadata["state_schema_version"] == 2:
            return metadata, strategy_state.decode(payload, metadata["cursor"], metadata["strategy"], metadata["next_intent"], version=2)
        if metadata["state_schema_version"] != 1:
            raise ValueError("unsupported strategy state version")
        return metadata, strategy_state.decode(payload, metadata["cursor"], metadata["strategy"], metadata["next_intent"])
    state = json.loads(payload, parse_int=strategy_state.parse_integer)
    if (
        not isinstance(state, dict)
        or list(state) != ["accumulator", "event_count"]
        or isinstance(state["accumulator"], bool)
        or not isinstance(state["accumulator"], int)
        or not -(1 << 63) <= state["accumulator"] < (1 << 63)
        or isinstance(state["event_count"], bool)
        or not isinstance(state["event_count"], int)
        or not 0 <= state["event_count"] < (1 << 64)
    ):
        raise ValueError("invalid portable state")
    canonical = (
        f'{{"accumulator":{state["accumulator"]},"event_count":{state["event_count"]}}}'.encode()
    )
    if canonical != payload:
        raise ValueError("non-canonical portable state")
    return metadata, state


def checkpoint_metadata(container):
    metadata = {
        "schema_registry": int.from_bytes(container[16:32], "little"),
        "strategy": int.from_bytes(container[32:48], "little"),
        "definition": int.from_bytes(container[48:64], "little"),
        "state_schema": int.from_bytes(container[64:80], "little"),
        "state_schema_version": struct.unpack_from("<I", container, 80)[0],
        "config_version": struct.unpack_from("<Q", container, 88)[0],
        "cursor": struct.unpack_from("<Q", container, 96)[0],
        "next_intent": struct.unpack_from("<Q", container, 104)[0],
    }
    if metadata["next_intent"] == 0:
        raise ValueError("invalid next intent sequence")
    return metadata


def state_payload(metadata, state):
    if metadata["state_schema"] == CROSS_VENUE_STATE_SCHEMA:
        if metadata["state_schema_version"] == 2:
            return strategy_state.encode(state, metadata["cursor"], metadata["strategy"], metadata["next_intent"], version=2)
        if metadata["state_schema_version"] != 1:
            raise ValueError("unsupported strategy state version")
        return strategy_state.encode(state, metadata["cursor"], metadata["strategy"], metadata["next_intent"])
    if type(state) is not dict or list(state) != ["accumulator", "event_count"]:
        raise ValueError("invalid example state schema")
    return f'{{"accumulator":{state["accumulator"]},"event_count":{state["event_count"]}}}'.encode()


def encode_payload_checkpoint(metadata, payload):
    container = bytearray(192 + len(payload))
    container[:4] = b"QSSC"
    struct.pack_into("<HHII", container, 4, 1, 192, 0, len(container))
    for offset, name in ((16, "schema_registry"), (32, "strategy"), (48, "definition"), (64, "state_schema")):
        container[offset:offset + 16] = metadata[name].to_bytes(16, "little")
    struct.pack_into("<IH2xQQQII", container, 80, metadata["state_schema_version"], 1,
                     metadata["config_version"], metadata["cursor"], metadata["next_intent"],
                     len(payload), crc32c(payload))
    container[192:] = payload
    container[120:152] = hashlib.sha256(container[:120] + payload).digest()
    struct.pack_into("<I", container, 188, crc32c(container[:188]))
    # Same boundary validation on save and restore; invalid metadata never publishes.
    decode_payload_checkpoint(container)
    return bytes(container)


def encode_checkpoint(metadata, state):
    container = encode_payload_checkpoint(metadata, state_payload(metadata, state))
    decode_checkpoint(container)
    return container


def state_digest(metadata, state):
    return payload_state_digest(metadata, state_payload(metadata, state))


def payload_state_digest(metadata, payload):
    """Existing QSSD identity over already validated schema-owned payload bytes."""
    body = bytearray(b"QSSD\x01")
    for key in ("schema_registry", "strategy", "definition", "state_schema"):
        body.extend(metadata[key].to_bytes(16, "little"))
    body.extend(struct.pack(
        "<IQQQI",
        metadata["state_schema_version"],
        metadata["config_version"],
        metadata["cursor"],
        metadata["next_intent"],
        len(payload),
    ))
    body.extend(payload)
    return hashlib.sha256(body).digest()


def apply_replay_batch(batch, metadata, state, allow_output):
    validate_batch_schema(batch)
    first, last = struct.unpack_from("<QQ", batch, 80)
    if first != metadata["cursor"] + 1:
        raise ValueError("strategy cursor gap")
    offset = 128
    output_sequences = []
    previous_sequence = None
    while offset < len(batch):
        record_len, payload_len, event_type, schema_version = struct.unpack_from("<IIHH", batch, offset)
        sequence = struct.unpack_from("<Q", batch, offset + 16)[0]
        payload = batch[offset + 64 : offset + 64 + payload_len]
        if (
            event_type not in range(1, 7)
            or schema_version != 1
            or payload_len != 9
            or sequence < first
            or sequence > last
            or (previous_sequence is not None and sequence <= previous_sequence)
        ):
            raise ValueError("invalid replay event")
        delta = struct.unpack_from("<q", payload)[0]
        emits = payload[8]
        if emits not in (0, 1):
            raise ValueError("invalid replay event")
        accumulator = state["accumulator"] + delta
        event_count = state["event_count"] + 1
        if not -(1 << 63) <= accumulator < (1 << 63) or event_count >= 1 << 64:
            raise OverflowError("portable state overflow")
        state["accumulator"] = accumulator
        state["event_count"] = event_count
        previous_sequence = sequence
        if emits:
            if metadata["next_intent"] == (1 << 64) - 1:
                raise OverflowError("intent sequence overflow")
            if allow_output:
                output_sequences.append(metadata["next_intent"])
            metadata["next_intent"] += 1
        offset += record_len
    if offset != len(batch):
        raise ValueError("invalid replay coverage")
    metadata["cursor"] = last
    return output_sequences


def recovery_once(args, session, zig_sequence, control_sequence, fault_strategy):
    message_type, received_session, sequence, payload = read_frame(sys.stdin.buffer)
    if message_type != BEGIN_RECOVERY or received_session != session or sequence != zig_sequence[0] or len(payload) < 200:
        raise ValueError("expected BeginRecovery v1")
    zig_sequence[0] += 1
    barrier = struct.unpack_from("<Q", payload)[0]
    metadata, state = decode_checkpoint(payload[8:])
    if (
        metadata["schema_registry"] != SCHEMA_REGISTRY
        or metadata["strategy"] != int(args.strategy_identity, 0)
        or metadata["config_version"] != args.config_version
    ):
        raise ValueError("checkpoint identity mismatch")
    while metadata["cursor"] < barrier:
        if apply_replay_batch(read_input(session, zig_sequence), metadata, state, False):
            raise AssertionError("recovery emitted intent")
    if metadata["cursor"] != barrier:
        raise ValueError("recovery crossed barrier")
    digest = state_digest(metadata, state)
    recovered = bytearray(96)
    recovered[0:16] = metadata["strategy"].to_bytes(16, "little")
    struct.pack_into("<Q", recovered, 16, metadata["config_version"])
    recovered[24:40] = metadata["state_schema"].to_bytes(16, "little")
    struct.pack_into(
        "<I4xQQ",
        recovered,
        40,
        metadata["state_schema_version"],
        metadata["cursor"],
        metadata["next_intent"],
    )
    recovered[64:96] = digest
    write_frame(sys.stdout.buffer, STRATEGY_RECOVERED, session, control_sequence[0], recovered)
    control_sequence[0] += 1

    message_type, received_session, sequence, activation = read_frame(sys.stdin.buffer)
    if message_type != ACTIVATE_STRATEGY or received_session != session or sequence != zig_sequence[0] or len(activation) != 72:
        raise ValueError("expected ActivateStrategy v1")
    zig_sequence[0] += 1
    strategy = int.from_bytes(activation[0:16], "little")
    activation_identity = int.from_bytes(activation[16:32], "little")
    activation_barrier = struct.unpack_from("<Q", activation, 32)[0]
    if (
        strategy != metadata["strategy"]
        or activation_identity != int(args.activation_identity, 0)
        or activation_barrier < metadata["cursor"]
        or activation[40:72] != digest
    ):
        raise ValueError("invalid activation")
    while metadata["cursor"] < activation_barrier:
        if apply_replay_batch(read_input(session, zig_sequence), metadata, state, False):
            raise AssertionError("catch-up emitted intent")
    while True:
        batch = read_input(session, zig_sequence)
        if fault_strategy:
            diagnostic = b"fixture callback exception"
            fault = bytearray(40 + len(diagnostic))
            fault[0:16] = fault_strategy.to_bytes(16, "little")
            struct.pack_into(
                "<HHIQIHH",
                fault,
                16,
                1,
                1,
                0,
                metadata["cursor"],
                0,
                len(diagnostic),
                0,
            )
            fault[40:] = diagnostic
            write_frame(
                sys.stdout.buffer,
                STRATEGY_FAULTED,
                session,
                control_sequence[0],
                fault,
            )
            control_sequence[0] += 1
        sequences = apply_replay_batch(batch, metadata, state, True)
        if sequences:
            try:
                publish_intent(session, control_sequence, output_frame(batch, args, session, sequences[0]))
            except RecoveryNeeded as failure:
                failure.last_batch = struct.unpack_from("<Q", batch, 72)[0]
                failure.last_cursor = metadata["cursor"]
                raise
            break


class InputRecord(NamedTuple):
    event_type: int
    schema_version: int
    time_presence: int
    shard_sequence: int
    source_time_ns: int
    receive_time_ns: int
    monotonic_time_ns: int
    wall_time_utc_ns: int
    payload: bytes
    route_funds: bytes = b""


def decode_component_batch(batch, session, number, cursor):
    """Validate bounded QSHB framing before invoking package-owned callbacks."""
    if (len(batch) < 128 or len(batch) > 1_048_576 or batch[:4] != b"QSHB" or
            struct.unpack_from("<HHII", batch, 4) != (1, 128, 0, len(batch)) or
            int.from_bytes(batch[16:32], "little") != SCHEMA_REGISTRY or
            struct.unpack_from("<QI", batch, 48) != session[:2] or any(batch[60:64]) or
            struct.unpack_from("<QQ", batch, 64) != (session[2], number) or
            any(batch[112:124]) or crc32c(batch[:124]+batch[128:]) != struct.unpack_from("<I", batch, 124)[0]):
        raise ValueError("invalid component batch")
    first, last, published, count, size = struct.unpack_from("<QQqII", batch, 80)
    if first != cursor+1 or last < first or published < 0 or count > 4096 or size != len(batch)-128:
        raise ValueError("component batch coverage")
    records = []
    offset, previous = 128, first-1
    while offset < len(batch):
        if len(batch)-offset < 64:
            raise ValueError("short component record")
        length, size, kind, version, flags, sequence = struct.unpack_from("<IIHHIQ", batch, offset)
        funds_size, funds_version = struct.unpack_from("<II", batch, offset+56)
        if (length < 64 or length % 8 or length > len(batch)-offset or size + funds_size > length-64 or
                kind not in range(1, 11) or version != 1 or flags & ~0x1f or
                funds_version != bool(funds_size) or not previous < sequence <= last or
                any(batch[offset+64+size+funds_size:offset+length])):
            raise ValueError("invalid component record")
        payload = batch[offset+64:offset+64+size]
        if kind == 8:
            decode_market_trade(payload)
        if kind == 7:
            decode_depth_snapshot(payload)
        if kind == 10:
            decode_book_health(payload)
        if len(records) >= count:
            raise ValueError("component record count")
        times = struct.unpack_from("<qqqq", batch, offset+24)
        funds = batch[offset+64+size:offset+64+size+funds_size]
        records.append(InputRecord(kind, version, flags, sequence, *times, payload, funds))
        previous = sequence
        offset += length
    if len(records) != count:
        raise ValueError("component record count")
    return records, last


def portable_once(args, session, zig_sequence, control_sequence, runtime_factory=None):
    """Versioned private-state transport. It never grants trading authority."""
    kind, actual_session, sequence, payload = read_frame(sys.stdin.buffer)
    if kind != BEGIN_RECOVERY or actual_session != session or sequence != zig_sequence[0] or len(payload) < 200:
        raise ValueError("expected portable BeginRecovery")
    zig_sequence[0] += 1
    barrier = struct.unpack_from("<Q", payload)[0]
    metadata, state = decode_checkpoint(payload[8:])
    if (metadata["state_schema"] != CROSS_VENUE_STATE_SCHEMA or
            metadata["schema_registry"] != SCHEMA_REGISTRY or
            metadata["strategy"] != int(args.strategy_identity, 0) or
            metadata["config_version"] != args.config_version or barrier < metadata["cursor"]):
        raise ValueError("portable checkpoint identity mismatch")
    runtime = runtime_factory(payload[8:]) if runtime_factory is not None else None
    if runtime is not None:
        if metadata["state_schema_version"] != 2 or runtime.metadata != metadata:
            raise ValueError("runtime checkpoint mismatch")
        while runtime.metadata["cursor"] < barrier:
            runtime.apply_batch(read_input(session, zig_sequence), session, barrier=barrier)
        metadata, state = decode_checkpoint(runtime.checkpoint())
    elif barrier != metadata["cursor"]:
        raise ValueError("portable replay implementation required")
    recovered = bytearray(96)
    recovered[:16] = metadata["strategy"].to_bytes(16, "little")
    struct.pack_into("<Q", recovered, 16, metadata["config_version"])
    recovered[24:40] = metadata["state_schema"].to_bytes(16, "little")
    struct.pack_into("<I4xQQ", recovered, 40, metadata["state_schema_version"], metadata["cursor"], metadata["next_intent"])
    recovered[64:] = state_digest(metadata, state)
    write_frame(sys.stdout.buffer, STRATEGY_RECOVERED, session, control_sequence[0], recovered)
    control_sequence[0] += 1
    last_request = 0
    activation = None
    while True:
        kind, actual_session, sequence, payload = read_frame(sys.stdin.buffer)
        if actual_session != session or sequence != zig_sequence[0]:
            raise ValueError("portable session or sequence mismatch")
        zig_sequence[0] += 1
        if kind == REQUEST_CHECKPOINT:
            if len(payload) != 16:
                raise ValueError("invalid checkpoint request")
            request, cursor = struct.unpack("<QQ", payload)
            if request <= last_request or cursor != metadata["cursor"]:
                raise ValueError("stale checkpoint request")
            container = runtime.checkpoint() if runtime is not None else encode_checkpoint(metadata, state)
            write_frame(sys.stdout.buffer, CHECKPOINT_CONTENT, session,
                        control_sequence[0], struct.pack("<Q", request) + container)
            control_sequence[0] += 1
            last_request = request
        elif kind == INPUT_BATCH and runtime is not None:
            actions = runtime.apply_batch(payload, session)
            metadata = runtime.metadata
            if activation is not None:
                identity, activation_barrier = activation
                for action in actions:
                    if action.cursor <= activation_barrier:
                        continue
                    boundary = bytearray(payload)
                    struct.pack_into("<Q", boundary, 88, action.cursor)
                    publish_intent(session, control_sequence, action.encode(bytes(boundary), session, activation=identity))
        elif kind == ACTIVATE_STRATEGY and runtime is not None:
            if activation is not None or len(payload) != 72:
                raise ValueError("invalid portable activation")
            identity = int.from_bytes(payload[16:32], "little")
            activation_barrier = struct.unpack_from("<Q", payload, 32)[0]
            current_metadata, current_state = decode_checkpoint(runtime.checkpoint())
            if (int.from_bytes(payload[:16], "little") != metadata["strategy"] or not identity or
                    not args.activation_identity or identity != int(args.activation_identity, 0) or
                    activation_barrier != metadata["cursor"]+1 or
                    payload[40:] != state_digest(current_metadata, current_state)):
                raise ValueError("portable activation mismatch")
            activation = identity, activation_barrier
        elif kind == SHUTDOWN:
            write_frame(sys.stdout.buffer, SHUTDOWN_ACK, session, control_sequence[0])
            return
        else:
            raise ValueError("invalid portable control message")


def assert_no_backing_capability():
    if sys.argv[1:] != ["--mode", "hostile-capability"]:
        raise AssertionError("unexpected child capability argument")
    if sys.platform.startswith("linux"):
        for entry in os.scandir("/proc/self/fd"):
            try:
                target = os.readlink(entry.path)
            except OSError:
                continue
            if "qsh-ring" in target:
                raise AssertionError("strategy child inherited ring backing")


def main(runtime_factory=None):
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--mode",
        choices=("normal", "crash", "hang", "hostile-capability", "trade", "recovery", "strategy-fault", "benchmark", "portable"),
        default="normal",
    )
    parser.add_argument("--strategy-identity")
    parser.add_argument("--activation-identity")
    parser.add_argument("--fault-strategy-identity")
    parser.add_argument("--config-version", type=int, default=1)
    parser.add_argument("--intent-group", action="store_true")
    parser.add_argument("--intent-sequence", type=int, default=1)
    parser.add_argument("--trade-batches", type=int, default=1)
    parser.add_argument("--quantity", type=int, default=100)
    parser.add_argument("--limit-price", type=int, default=50_100_000_000)
    parser.add_argument("--price-from-input", action="store_true")
    parser.add_argument("--portfolio-identity", type=int, default=1)
    parser.add_argument("--exchange-account-identity", type=int, default=2)
    parser.add_argument("--second-exchange-account-identity", type=int, default=4)
    parser.add_argument("--second-instrument-identity", type=int)
    parser.add_argument("--instrument-identity", type=int, default=3)
    parser.add_argument("--side", choices=("buy", "sell"), default="buy")
    parser.add_argument("--time-in-force", choices=("gtc", "ioc", "post-only"), default="gtc")
    parser.add_argument("--portfolio-reduce-only", action="store_true")
    parser.add_argument("--benchmark-strategies", type=int, default=25)
    parser.add_argument("--benchmark-batches", type=int, default=10_500)
    parser.add_argument(
        "--benchmark-scenario",
        choices=("normal", "gc_exception", "slow", "recovery"),
        default="normal",
    )
    parser.add_argument("--benchmark-perturbed", action="store_true")
    args = parser.parse_args()
    if args.mode == "hostile-capability":
        assert_no_backing_capability()
    if args.trade_batches <= 0:
        raise ValueError("trade batches must be positive")
    if args.benchmark_strategies <= 0 or args.benchmark_batches <= 0:
        raise ValueError("benchmark dimensions must be positive")
    message_type, session, sequence, plan = read_frame(sys.stdin.buffer)
    if message_type != SESSION_PLAN or sequence != 1 or len(plan) != 176:
        raise ValueError("expected SessionPlan v1")
    session, hello = hello_payload(plan)
    write_frame(sys.stdout.buffer, HOST_HELLO, session, 1, hello)
    if args.mode == "crash":
        return 23

    if args.mode in ("trade", "recovery", "strategy-fault", "benchmark"):
        if args.mode != "benchmark" and (not args.strategy_identity or not args.activation_identity):
            raise ValueError("data mode requires strategy and activation identities")
    if args.mode == "portable" and not args.strategy_identity:
        raise ValueError("portable mode requires strategy identity")
    benchmark_state = prepare_benchmark(args) if args.mode == "benchmark" else None
    write_frame(sys.stdout.buffer, HOST_HEARTBEAT, session, 2, struct.pack("<QQ", 0, 0))
    if args.mode == "hang":
        while True:
            time.sleep(60)
    control_sequence = [3]
    zig_sequence = [2]
    try:
        if args.mode == "portable":
            portable_once(args, session, zig_sequence, control_sequence, runtime_factory)
            return 0
        elif args.mode == "trade":
            await_direct_activation(args, session, zig_sequence)
            trade_once(args, session, zig_sequence, control_sequence)
        elif args.mode in ("recovery", "strategy-fault"):
            fault_strategy = (
                int(args.fault_strategy_identity, 0)
                if args.mode == "strategy-fault" and args.fault_strategy_identity
                else 0
            )
            if args.mode == "strategy-fault" and not fault_strategy:
                raise ValueError("strategy-fault mode requires fault strategy identity")
            recovery_once(args, session, zig_sequence, control_sequence, fault_strategy)
        elif args.mode == "benchmark":
            benchmark_once(args, session, zig_sequence, control_sequence, benchmark_state)
    except RecoveryNeeded as failure:
        payload = struct.pack(
            "<HHIQQ",
            2,
            failure.reason,
            0,
            failure.last_batch,
            failure.last_cursor,
        )
        write_frame(
            sys.stdout.buffer,
            RECOVERY_REQUIRED,
            session,
            control_sequence[0],
            payload,
        )
        return 24

    message_type, received_session, sequence, _ = read_frame(sys.stdin.buffer)
    if message_type != SHUTDOWN or received_session != session or sequence != zig_sequence[0]:
        raise ValueError("expected Shutdown v1")
    write_frame(sys.stdout.buffer, SHUTDOWN_ACK, session, control_sequence[0])
    return 0



def decode_market_trade(payload):
    """Public tape v1; no account attribution or economic Fill."""
    if len(payload) != 96 or payload[80] > 1 or any(payload[81:]):
        raise RecoveryNeeded(2)
    values = {
        "instrument": int.from_bytes(payload[0:16], "little"),
        "trade_identity": int.from_bytes(payload[16:32], "little"),
        "rules_version": int.from_bytes(payload[32:40], "little"),
        "ticks": int.from_bytes(payload[40:56], "little", signed=True),
        "lots": int.from_bytes(payload[56:72], "little", signed=True),
        "source_time_utc_ns": int.from_bytes(payload[72:80], "little"),
        "side": "buy" if payload[80] == 0 else "sell",
    }
    if any(values[name] <= 0 for name in values if name != "side"):
        raise RecoveryNeeded(2)
    return values

if __name__ == "__main__":
    raise SystemExit(main())
