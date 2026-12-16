"""Record the offline strategy/scanner performance baseline using canonical fixtures."""
import argparse
from collections import Counter, defaultdict
from contextlib import redirect_stderr
import cProfile
import ctypes
from dataclasses import asdict, is_dataclass, replace
from fractions import Fraction
import hashlib
import io
import json
import math
import os
from pathlib import Path
import platform
import pstats
import struct
import subprocess
import sys
from time import perf_counter_ns
from types import SimpleNamespace
from unittest.mock import patch

from opportunity_scanner.fee_schedules import FeeSchedules
from opportunity_scanner.scanner_archive import freeze
from opportunity_scanner.scanner_console import CanonicalSource, ScannerConsole
from opportunity_scanner.scanner_evaluation import publish_inputs
from opportunity_scanner.scanner_history import History
from strategies.cross_venue import arbitrage_admission as admission, live_ioc
from strategy_api import Event, LegFunds, RouteFunds, RouteFundsProjection
from strategy_candidate_host import check_opening_fees
from strategy_host import crc32c, decode_component_batch, decode_depth_snapshot, encode_depth_snapshot
from test_arbitrage_admission import ready
from test_arbitrage_host import batch
from test_arbitrage_shadow import fixture as shadow_fixture
from test_scanner_evaluation import NOW, inputs as model_fixture
from verify_scanner_console import canonical_fixture

ROOT = Path(__file__).resolve().parents[1]
PATHS = ("full_ioc", "trial_ioc", "admission", "shadow", "scanner")
ROUNDS = 5
STEADY = 100
IOC_WARMUP = 32
CLOCK = "offline-performance-v1"
WALL_MS = 1_800_000_000_000


def json_default(value):
    if is_dataclass(value):
        return asdict(value)
    if isinstance(value, Fraction):
        return str(value)
    if isinstance(value, bytes):
        return value.hex()
    raise TypeError(type(value))


def encoded(value):
    return json.dumps(value, default=json_default, sort_keys=True, separators=(",", ":"))


def save(path, value):
    path.write_text(encoded(value) + "\n", encoding="utf-8")


def peak_rss():
    if os.name != "nt":
        import resource
        peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        return peak if sys.platform == "darwin" else peak * 1024

    class MemoryCounters(ctypes.Structure):
        _fields_ = [("size", ctypes.c_ulong), ("faults", ctypes.c_ulong)] + [
            (field, ctypes.c_size_t) for field in (
                "peak_working_set", "working_set", "peak_paged_pool", "paged_pool",
                "peak_nonpaged_pool", "nonpaged_pool", "pagefile", "peak_pagefile")
        ]

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.GetCurrentProcess.restype = ctypes.c_void_p
    counters = MemoryCounters()
    counters.size = ctypes.sizeof(counters)
    if not kernel.K32GetProcessMemoryInfo(ctypes.c_void_p(kernel.GetCurrentProcess()),
                                         ctypes.byref(counters), counters.size):
        raise ctypes.WinError(ctypes.get_last_error())
    return counters.peak_working_set


class Run:
    def __init__(self, directory, mode):
        self.directory = directory
        self.profiler = cProfile.Profile() if mode == "profile" else None
        self.peaks = {}
        self.phase = None
        self.samples = defaultdict(list)
        self.frames = []

    def measure(self, phase, call, *args, **kwargs):
        if self.profiler:
            return call(*args, **kwargs)
        if self.phase is not None and phase != self.phase:
            self.peaks[self.phase] = peak_rss()
        self.phase = phase
        started = perf_counter_ns()
        result = call(*args, **kwargs)
        self.samples[phase].append(perf_counter_ns() - started)
        return result

    def record(self, phase, outcome, call, *args, **kwargs):
        result = self.measure(phase, call, *args, **kwargs)
        self.frames.append(dict(phase=phase, outcome=outcome(result), output=result))
        return result

    def write(self):
        if self.profiler:
            stats = pstats.Stats(self.profiler)
            selected = {"_load", "decode_depth_snapshot", "evaluate", "trial_ioc", "_quantity_tiers",
                        "build", "propose", "scan", "publish", "batch", "step", "_validate_rows",
                        "on_event", "wait", "emit_opening", "check_opening_fees", "decode_component_batch"}
            save(self.directory / "profile.json", [
                dict(file=Path(file).name, line=line, function=name, calls=calls, self_ms=own*1000,
                     cumulative_ms=total*1000)
                for (file, line, name), (_, calls, own, total, _) in sorted(stats.stats.items())
                if name in selected or name.startswith("<method 'read'")
            ])
            save(self.directory / "outputs.json", self.frames)
            return
        self.peaks[self.phase] = peak_rss()
        report = {}
        for phase, raw in self.samples.items():
            ordered = sorted(raw)
            report[phase] = dict(samples=len(raw), p50_ms=ordered[math.ceil(.50*len(raw))-1]/1e6,
                p95_ms=ordered[math.ceil(.95*len(raw))-1]/1e6, p99_ms=ordered[math.ceil(.99*len(raw))-1]/1e6,
                samples_per_second=len(raw)*1e9/sum(raw), raw_ns=raw, peak_rss_bytes=self.peaks[phase])
        save(self.directory / "metrics.json", dict(phases=report,
            outcomes=dict(Counter(f"{row['phase']}/{row['outcome']}" for row in self.frames))))
        save(self.directory / "outputs.json", self.frames)


def book_ages(observations, at):
    return [at - decode_depth_snapshot(observation.book)["visible_at_ns"] for observation in observations]


def book_at_sequence(observation, cursor):
    book = decode_depth_snapshot(observation.book)
    return encode_depth_snapshot(dict(book, sequence=book["sequence"] + cursor))


def funded_batch(cursor, book, projection):
    # Extend the existing offline batch builder with the formal funds attachment.
    session = (1, 0, 1)
    wire = bytearray(batch([(7, cursor, book)], session, number=cursor))
    funds = encoded(projection).encode()
    wire.extend(funds)
    wire.extend(bytes(-len(wire) % 8))
    struct.pack_into("<I", wire, 12, len(wire))
    struct.pack_into("<I", wire, 108, len(wire)-128)
    struct.pack_into("<I", wire, 128, len(wire)-128)
    struct.pack_into("<II", wire, 184, len(funds), 1)
    struct.pack_into("<I", wire, 124, crc32c(wire[:124]+wire[128:]))
    return bytes(wire)


def ioc(run, path, count):
    observations, model = model_fixture()
    observations = tuple(replace(o, rules=replace(o.rules, quote_unit=("USDT", 6))) for o in observations)
    fee_path = run.directory / "fees.json"
    model_path = run.directory / "model.json"
    legs = []
    for observation in observations:
        rules = observation.rules
        rule_fields = {key: value for key, value in asdict(rules).items() if value is not None}
        legs.append(dict(venue=observation.venue, account=f"{observation.account:032x}", product=observation.kind,
                         rules=dict(rule_fields, instrument=f"{rules.instrument:032x}")))
    config = dict(route=f"{41:032x}", direction=1, legs=legs, base_scale=0, max_book_age_ns=1000,
                  max_leg_skew_ns=10, manual_fees=str(fee_path), evaluation_inputs=str(model_path), hold_ns=100)
    if path == "trial_ioc":
        config["trial"] = dict(max_quote_atoms=105_000_000, minimum_edge_bp=1)
        del config["evaluation_inputs"]
    model["clock_id"] = CLOCK
    fee_rows = [dict(venue=str(o.venue), account=str(o.account), product=o.kind,
                     fee_asset=str(o.rules.quote_asset), maker_percent="-0.01", taker_percent="0")
                for o in observations]
    schedules = FeeSchedules(fee_path)
    funds = RouteFunds(41, 10, 1, "taker_taker", tuple(
        LegFunds(o.venue, o.account, o.rules.instrument, o.rules.version, "isolated_linear",
                 o.rules.base_asset, o.rules.quote_asset, 6, 1, 1, 100_000, 0,
                 1_000_000, 1_000_000, 0, 0, 0, 1, 1_000_000_000, 0) for o in observations))
    scopes = {(o.account, o.rules.instrument): (o.identity, o.kind) for o in observations}
    sequence = (("waiting", 0), ("cold", 1), ("update", 0),
                *(("warmup", i % 2) for i in range(IOC_WARMUP)),
                *(("steady", i % 2) for i in range(count)), ("rejection", 1))
    capture = []
    opening = None

    with (patch.object(live_ioc, "system_evaluation_clock_id", return_value=CLOCK),
          patch.object(live_ioc, "time", SimpleNamespace(monotonic_ns=lambda: NOW)),
          redirect_stderr(io.StringIO())):
        instance = run.measure("startup", live_ioc.create, None, encoded(config).encode())
        if instance.inputs is not None:
            instance.inputs.synthetic = True
        run.measure("market", instance.on_event, Event(0, 7, 1, observations[0].book))

        def evaluate(wire, cursor):
            records, _ = decode_component_batch(wire, (1, 0, 1), cursor, cursor-1)
            record, = records
            projection = RouteFundsProjection.decode(record.route_funds, cursor)
            event = Event(cursor, record.event_type, record.schema_version, record.payload)
            outputs = instance.on_event_with_route_funds(event, projection)
            charges = check_opening_fees(outputs, (fee_path, scopes))
            if any(not projection.affords(output.members, charges) for output in outputs):
                raise ValueError("opening failed the independent Host funds check")
            return outputs

        def decision(cursor, outputs):
            return dict(cursor=cursor, at_ns=NOW, reason=None if outputs else instance.reason,
                        intents=[dict(fee_version=output.fee_version, members=[
                            dict(member._asdict(), limit_price=member.limit_price._asdict())
                            for member in output.members]) for output in outputs],
                        snapshot=json.loads(instance.snapshot()))

        for cursor, (phase, leg) in enumerate(sequence, 1):
            if phase in ("waiting", "update", "rejection"):
                version = {"waiting": 1, "update": 2, "rejection": 3}[phase]
                rows = [dict(row, maker_percent="0" if version > 1 else row["maker_percent"],
                             taker_percent="10" if version == 3 else "0") for row in fee_rows]
                schedules.save(dict(expected_version=str(version-1), rows=rows))
                if instance.inputs is not None:
                    publish_inputs(model_path, dict(model, version=version))
                capture.append(dict(cursor=cursor, fee_revision=rows,
                                    model_version=version if instance.inputs is not None else None))
            wire = funded_batch(cursor, book_at_sequence(observations[leg], cursor),
                dict(cursor=cursor, routes=[asdict(funds)], known_groups=[] if opening is None else [opening]))
            capture.append(dict(cursor=cursor, input_batch=wire.hex()))
            result = decision(cursor, run.measure(phase, evaluate, wire, cursor))
            run.frames.append(dict(phase=phase, outcome="intent" if result["intents"] else result["reason"],
                                   output=result))
            opening = result["snapshot"].get("opening")
    save(run.directory / "inputs.json", dict(config=dict(config, manual_fees="fees.json",
         **({"evaluation_inputs": "model.json"} if path == "full_ioc" else {})),
         model=freeze(model) if path == "full_ioc" else None, sequence=capture,
         initial_event=dict(cursor=0, event_type=7, payload=observations[0].book.hex()),
         book_age_ns=book_ages(observations, NOW)))


def research(run, path, count):
    factory, fixture, _ = shadow_fixture()
    config = factory().config
    cases = [("cold", fixture), ("update", replace(fixture, approvals=())),
             *(("steady", fixture) for _ in range(count))]
    inputs = []
    for cursor, (phase, frame) in enumerate(cases, fixture.facts.cursor):
        frame = replace(frame, facts=replace(frame.facts, cursor=cursor, fact_ref=f"core-facts-{cursor}"))
        if path == "shadow":
            session = run.measure("startup", factory) if phase == "cold" else factory()
            run.record(phase, lambda row: "suggestion" if row["suggestion"] else "rejection", session.step, frame)
            if phase != "steady":
                capture = json.loads(session.capture_json())
                for row in capture["records"]:
                    del row["compute_ns"]
                save(run.directory / f"{phase}-capture.json", capture)
        else:
            state = ready(frame.options[0].plan, config)
            driver = (run.measure("startup", admission.Admission, config)
                      if phase == "cold" else admission.Admission(config))
            run.record(phase, lambda value: "request" if value.request else "rejection",
                       driver.propose, frame.observations, frame.options, frame.approvals, (state,), frame.facts)
        inputs.append(dict(phase=phase, approvals=bool(frame.approvals), cursor=frame.facts.cursor))
    save(run.directory / "inputs.json", dict(config=config, frame=fixture, order=inputs,
         book_age_ns=book_ages(fixture.observations, fixture.facts.at_ns)))


def scanner(run, count):
    observations, plan = canonical_fixture(environments=("production", "production"))
    now = plan.policy.at_ns
    wall_clock = lambda: WALL_MS
    history_path = run.directory / "history.sqlite3"
    history = History(clock=wall_clock, event_path=history_path)
    console = ScannerConsole(CanonicalSource(observations), history, clock=lambda: now, wall_clock=wall_clock,
                             max_age_ns=1000, max_skew_ns=10)
    scopes = [dict(venue=str(o.venue), product=o.kind, environment=o.environment, include_assets=[],
                   exclude_assets=[], quote_asset=None, min_depth_atoms=None, max_depth_atoms=None,
                   new_instruments=False) for o in observations]
    console.configure(dict(expected_version="0", scopes=scopes))
    run.measure("startup", console.start)
    try:
        for cursor, phase in enumerate(("cold", "update", *("steady" for _ in range(count))), 1):
            published = observations if phase != "update" else (
                replace(observations[0], continuous=False), observations[1])
            run.measure(phase, console.publish, console.session, cursor, published, (plan,), at_ns=now,
                        return_view=False)
            snapshot = console.snapshot
            statuses = Counter(row["status"] for row in snapshot["candidates"])
            run.frames.append(dict(phase=phase, outcome="evaluated" if statuses["evaluated"] else "unevaluable",
                                   output=snapshot, cursor=cursor, coverage=statuses,
                                   fresh_legs=sum(o.continuous for o in published),
                                   book_age_ns=book_ages(published, now),
                                   history_committed=console.committed == console.sequence))
        save(run.directory / "inputs.json", dict(observations=freeze(observations), plan=freeze(plan),
             scopes=scopes, at_ns=now, wall_ms=WALL_MS, update="first leg invalidated at cursor 2"))
        save(run.directory / "history-readback.json", {kind: run.measure(
            "history_readback", console.history_rows, kind=kind, limit=500)
             for kind in ("batches", "events", "gaps")})
    finally:
        console.close()
    with_history = History(clock=wall_clock, event_path=history_path)
    try:
        save(run.directory / "history-reopened.json", with_history.query("events", limit=500))
    finally:
        with_history.close()


def run_child(args):
    args.directory.mkdir(parents=True)
    run = Run(args.directory, args.mode)
    if run.profiler:
        run.profiler.enable()
    if args.path in ("full_ioc", "trial_ioc"):
        ioc(run, args.path, STEADY)
    elif args.path == "scanner":
        scanner(run, STEADY)
    else:
        research(run, args.path, STEADY)
    if run.profiler:
        run.profiler.disable()
    run.write()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--path", choices=PATHS)
    parser.add_argument("--mode", choices=("time", "profile"), default="time")
    args = parser.parse_args()
    args.directory = args.directory.resolve()
    if args.path:
        run_child(args)
        return

    args.directory.mkdir(parents=True)
    sources = sorted((ROOT / "python").rglob("*.py"))
    save(args.directory / "environment.json", dict(
        python=sys.version, executable=sys.executable, executable_sha256=hashlib.sha256(
            Path(sys.executable).read_bytes()).hexdigest(), platform=platform.platform(), machine=platform.node(),
        cpu=os.environ.get("PROCESSOR_IDENTIFIER", platform.processor()), logical_cpus=os.cpu_count(),
        git_head=subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
        source_sha256={file.relative_to(ROOT).as_posix(): hashlib.sha256(file.read_bytes()).hexdigest()
                       for file in sources}, rounds=ROUNDS, steady_samples_per_round=STEADY,
        ioc_warmup_samples_per_round=IOC_WARMUP, python_hash_seed=0))
    for path in PATHS:
        names = ("profile",) if args.mode == "profile" else tuple(f"round-{i}" for i in range(1, ROUNDS+1))
        for name in names:
            subprocess.run([sys.executable, __file__, str(args.directory / path / name),
                            "--path", path, "--mode", args.mode], cwd=ROOT, check=True,
                           env=dict(os.environ, PYTHONHASHSEED="0"))


if __name__ == "__main__":
    main()
