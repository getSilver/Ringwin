"""Relay committed execution commands over trusted Linux role connections."""

import struct

from venue_recovery import _receive

MAX_SNAPSHOT_BYTES = 32 * 1024 * 1024
MAX_CANONICAL_BYTES = 16 * 1024
MAX_DISPATCH_EVIDENCE_BYTES = 1024 * 1024
MAX_DISPATCH_COMMANDS = 4


def read_committed_snapshot(engine):
    engine.sendall(b"X")
    size, = struct.unpack("<I", _receive(engine, 4))
    if not 0 < size <= MAX_SNAPSHOT_BYTES:
        raise ValueError("invalid committed Writer snapshot size")
    return _receive(engine, size)


def relay_committed_commands(engine, gateway, command_ids):
    """Dispatch a bounded group and commit the receipts at the same Writer.

    The caller supplies identities observed at its committed Writer cutoff.
    A lost reply leaves the outcome unknown. The caller must reconcile before
    resuming this group.
    """
    receipts, unresolved = collect_committed_commands(engine, gateway, command_ids)
    return commit_dispatch_receipts(engine, gateway, receipts, unresolved)


def collect_committed_commands(engine, gateway, command_ids):
    ids = tuple(command_ids)
    if not 1 <= len(ids) <= MAX_DISPATCH_COMMANDS or len(set(ids)) != len(ids) or any(
            type(identity) is not int or not 0 < identity < 1 << 64 for identity in ids):
        raise ValueError("invalid committed command identities")
    engine.sendall(b"V" + struct.pack(f"<B{len(ids)}Q", len(ids), *ids))
    size, = struct.unpack("<I", _receive(engine, 4))
    if not 0 < size <= MAX_DISPATCH_EVIDENCE_BYTES:
        raise ValueError("invalid committed dispatch evidence size")
    evidence = _receive(engine, size)
    gateway.sendall(b"W" + struct.pack("<I", size) + evidence)
    receipts = []
    unresolved = []
    for identity in ids:
        member_receipts = _gateway_receipts(gateway)
        if not member_receipts:
            unresolved.append(identity)
        receipts.extend(member_receipts)
    return receipts, unresolved


def commit_dispatch_receipts(engine, gateway, receipts, unresolved):
    barrier = _commit_receipts(engine, receipts)
    barrier = relay_order_queries(engine, gateway, barrier=barrier)
    if unresolved:
        raise RuntimeError(f"no dispatch receipt for committed commands {unresolved}")
    return barrier


def relay_order_queries(engine, gateway, *, barrier=0):
    """Relay Host queries with a fresh Writer cutoff over the trusted role links."""
    for _ in range(64):
        engine.sendall(b"J")
        present = _receive(engine, 1)
        if present == b"\0":
            break
        if present != b"\1":
            raise ValueError("invalid Writer order query response")
        query = _receive(engine, 40)
        if not _relay_query_evidence(engine, gateway, b"H", b"Z", query):
            continue
        receipts = _gateway_receipts(gateway)
        if receipts:
            barrier = _commit_receipts(engine, receipts, barrier)
            if (_relay_query_evidence(engine, gateway, b"N", b"K", query)
                    and _receive(gateway, 1) != b"K"):
                raise ValueError("invalid Gateway order query settlement acknowledgment")
    return barrier


def _relay_query_evidence(engine, gateway, writer_command, gateway_command, query):
    engine.sendall(writer_command + query)
    size, = struct.unpack("<I", _receive(engine, 4))
    if size > MAX_DISPATCH_EVIDENCE_BYTES:
        raise ValueError("invalid committed order query evidence size")
    if not size:
        return False
    evidence = _receive(engine, size)
    gateway.sendall(gateway_command + struct.pack("<I", size) + evidence)
    return True


def _gateway_receipts(gateway):
    if _receive(gateway, 4) != struct.pack("<I", 1):
        raise ValueError("invalid Gateway receipt count frame")
    count = _receive(gateway, 1)[0]
    if count > 64:
        raise ValueError("invalid Gateway receipt count")
    receipts = []
    for _ in range(count):
        size, = struct.unpack("<I", _receive(gateway, 4))
        if not 0 < size < MAX_CANONICAL_BYTES:
            raise ValueError("invalid canonical receipt size")
        receipts.append(_receive(gateway, size))
    return receipts


def _commit_receipts(engine, receipts, barrier=0):
    for receipt in receipts:
        engine.sendall(b"I" + struct.pack("<I", len(receipt)) + receipt)
        committed, extra = struct.unpack("<QI", _receive(engine, 12))
        if extra or committed < barrier:
            raise ValueError("invalid Writer receipt acknowledgment")
        barrier = committed
    return barrier
