"""Exercise Web, Venue recovery and StrategyHost against one formal Writer."""
from contextlib import contextmanager
from dataclasses import replace
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import secrets
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace

import owner_session
import strategy_host
import strategy_package
from venue_recovery import recover_market_inputs
from venue_dispatch import read_committed_snapshot
from verify_production_strategy_web import child, receive, relay_strategy_reads, request
from verify_production_venue_recovery import read_committed, role


def approve_dual_ioc(state):
    import control_plane
    import control_plane_node
    import control_plane_web
    from opportunity_scanner.scanner_console import CanonicalSource, History, ScannerConsole
    from opportunity_scanner.scanner_event_history import DAY_MS
    from test_arbitrage_evaluation import T
    from verify_scanner_console import canonical_fixture

    observations, plan = canonical_fixture(environments=("simulation", "simulation"), mixed_stablecoins=True)

    class WriterPipe:
        def recv(self, size):
            return sys.stdin.buffer.read(size)

        def sendall(self, data):
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()

    frontend, relay = socket.socketpair()
    with frontend, relay:
        worker = threading.Thread(target=relay_strategy_reads, args=(relay, WriterPipe()),
                                  kwargs={"pair_approval": True}, daemon=True)
        worker.start()
        history = History(event_path=state / "scanner-history.sqlite3")
        console = ScannerConsole(CanonicalSource(observations), history, clock=lambda: T)
        commands = control_plane.CommandServer(b"offline" * 8)
        try:
            adapters = tuple(SimpleNamespace(settings=lambda venue=venue: dict(
                type=f"fixture-{venue}", label=f"Fixture {venue}", venue=str(venue),
                environments=["simulation"], products=["linear"])) for venue in (1, 21))
            app = control_plane_web.ControlPlaneApp(str(state), commands, scanner_console=console,
                scanner_adapters=adapters, engine_strategy_authority=control_plane_node.EngineStrategyAuthority(frontend))
            for version, venue in enumerate((1, 21)):
                app.exchange_settings_store.save(dict(expected_version=str(version), type=f"fixture-{venue}",
                                                      name=f"Fixture {venue}", environment="simulation"))
            rows = [dict(venue=str(venue), account=str(account), product="linear", fee_asset=str(asset),
                         maker_percent="0", taker_percent="0")
                    for venue, account, asset in ((1, 20, 1), (21, 30, 3))]
            password = secrets.token_urlsafe(24)
            assert app.setup(password)[0] == 200
            server = control_plane_web.serve(app)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                port = server.server_port
                status, login = request(port, "/login", credentials=dict(passphrase=password,
                    code=owner_session.totp_at(app.totp.read_secret(), int(time.time()))))
                assert status == 200, login
                status, saved = request(port, "/api/manual-fees", session=login,
                    credentials=dict(expected_version="0", rows=rows))
                assert status == 200, saved
                status, initial = request(port, "/api/strategy-instances", session=login)
                assert status == 200 and initial["instances"][0]["pair_trading_list"] == [], initial

                def scan(operation, payload=None):
                    credentials = {"operation": operation}
                    if payload is not None:
                        credentials["payload"] = payload
                    status, result = request(port, "/api/scanner", credentials=credentials, session=login)
                    assert status == 200, result
                    return result["result"]

                scopes = [dict(venue=str(o.venue), product=o.kind, environment=o.environment,
                    include_assets=[], exclude_assets=[], quote_asset=None, min_depth_atoms=None,
                    max_depth_atoms=None, new_instruments=False) for o in observations]
                scan("configure", dict(expected_version="0", scopes=scopes))
                session = scan("start")["session"]
                versioned_plan = replace(plan, fee_version="1")
                console.publish(session, 1, observations, (versioned_plan,), at_ns=T,
                    input_versions={plan.policy.scope: {str(plan.policy.original_base): {"fees": "1"}}})
                scan("stop")
                event, = scan("history", dict(window_ms=DAY_MS))["rows"]
                receipt = scan("approve", dict(identity="98765", event_identity=event["identity"], strategy_identity="9",
                    portfolio_identity="10", expected_config_version="1", expected_core_version=None, enabled=True))
                assert receipt["status"] == "accepted", receipt
                assert [int(leg["account"], 16) for leg in receipt["pair"]["legs"]] == [20, 30], receipt
                print(f"dual_ioc_web: identity={receipt['identity']} writer_barrier={receipt['barrier']}", file=sys.stderr)
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=5)
        finally:
            console.close()
            commands.close()
            frontend.shutdown(socket.SHUT_RDWR)
            worker.join(timeout=5)


def verify_dual_ioc_fx(state, expected_deviation):
    from fractions import Fraction
    from strategies.cross_venue.arbitrage_economics import FxRate, actual_fx_report
    from strategies.cross_venue.arbitrage_fx_archive import CycleFxArchive
    from test_arbitrage_cycle import facts

    projection = json.loads((state / "cycle-fx.json").read_text())
    first = projection["first_sequence"]
    frame = facts(cursor=projection["barrier"], at_ns=projection["closed_at_ns"],
                  cycle_ref=f"cycle:9:{first}", closed_ref="core-closure")
    archive = CycleFxArchive(state / "cycle-fx-archive.json", 9, first, max_age_ns=60_000_000_000)
    rate = FxRate(Fraction(998, 1000), min(row["at_ns"] for row in projection["flows"]), "offline fixture")
    attached = archive.capture(frame, projection, rate)
    assert attached.fx_complete, attached
    report = actual_fx_report(attached.fx_exposures)
    assert report["deviation_usdt"] == list(expected_deviation), report
    assert archive.restore(frame).fx_exposures == attached.fx_exposures
    print(f"dual_ioc_fx: deviation_usdt={'/'.join(expected_deviation)}", file=sys.stderr)


@contextmanager
def web(engine, core, state):
    python = Path(owner_session.__file__).resolve().parent
    state.mkdir()
    password = secrets.token_urlsafe(24)
    owner_session.PassphraseStore(str(state)).set(password)
    totp = owner_session.TotpStore(str(state)).initialize()
    frontend, controller = socket.socketpair()
    with frontend, controller:
        worker = threading.Thread(target=relay_strategy_reads, args=(controller, engine), daemon=True)
        worker.start()
        cmd = [sys.executable, str(python / "control_plane_node.py"), "--directory", str(state),
               "--core-directory", str(core), "--ui", str(python / "operator_ui.html"),
               "--port", "0", "--engine-authority-fd", str(frontend.fileno())]
        with child(cmd, stdout=subprocess.PIPE, text=True, pass_fds=(frontend.fileno(),)) as process:
            frontend.close()
            assert select.select([process.stdout], [], [], 15)[0], "Web startup timeout"
            line = process.stdout.readline().strip()
            assert line.startswith("Web control plane:"), line
            port = int(line.rsplit(":", 1)[1])
            status, login = request(port, "/login", credentials={
                "passphrase": password, "code": owner_session.totp_at(totp, int(time.time()))})
            assert status == 200, status
            yield lambda: request(port, "/api/strategy-instances", session=login)
        worker.join(timeout=5)
        assert not worker.is_alive()


def strategy_view(get_instances, expected_status):
    status, body = get_instances()
    assert status == 200, (status, body)
    instance, = body["instances"]
    assert instance["binding"]["strategy_identity"] == f"{9:032x}"
    assert instance["pair_trading_list"] == [] and instance["pair_trading_list_empty"] is True
    assert instance["trading_authorized"] is False
    assert instance["status"] == expected_status
    return instance


FIXTURE = '''
import json
import sys
from strategy_api import OrderIntent


def validate_config(config):
    assert config == b"{}"


def create(context, config):
    return Strategy()


class Strategy:
    def validate(self):
        assert self.next_intent_sequence >= 7

    def restore(self, state):
        saved = json.loads(state)
        self.next_intent_sequence = saved["next"]

    def snapshot(self):
        return json.dumps({"next": self.next_intent_sequence}, separators=(",", ":")).encode()

    def on_event(self, event):
        assert event.event_type == 7 and event.payload_bytes
        print(f"acceptance_strategy_event={event.sequence}", file=sys.stderr, flush=True)
        sequence = self.next_intent_sequence
        self.next_intent_sequence += 1
        return (OrderIntent(sequence, 10, 20, 101, "buy", "ioc", False, 1, 100),)
'''

@lru_cache(maxsize=1)
def calibrated_ioc_case(observations, now, base):
    from test_arbitrage_evaluation import MODEL
    from test_scanner_evaluation import native_inputs

    document = native_inputs(observations, now, "formal-ioc", quantity=base, closing_bid=80, forecast=MODEL)
    return document["cases"][0]


def funded_ioc_opportunity(route, cursor, model_hash, fee_path):
    """Build calibrated offline inputs for the approved Writer instruments."""
    from fractions import Fraction
    from opportunity_scanner import arbitrage_scanner as scanner
    from opportunity_scanner.fee_schedules import FeeSchedules
    from strategies.cross_venue import arbitrage_admission as a, arbitrage_baseline as b
    from strategies.cross_venue import arbitrage_cycle as c, arbitrage_economics as e
    from strategies.cross_venue.arbitrage_signals import Signal
    from strategies.cross_venue.arbitrage_strategy import OpeningOpportunity
    from test_arbitrage_admission import config
    from test_arbitrage_cycle import plan
    from test_arbitrage_evaluation import wire
    from test_scanner_evaluation import END

    now = 3_000_000_000
    books = []
    for i, leg in enumerate(route.legs):
        base_scale = 4  # Registered base precision in initializeMixedStablecoinOwner.
        unit = Fraction(10**base_scale * leg.quantity_numerator, leg.quantity_denominator)
        rule = e.InstrumentRules(leg.instrument, leg.rules_version, leg.base_asset, leg.settlement_asset,
            Fraction(leg.tick_atoms, 10**base_scale), unit, 1, 1, 0, END,
            quote_unit=(("USDT", "USDC")[i], leg.settlement_scale), registered_base=(leg.base_asset, base_scale))
        bid = leg.mark_ticks - (i == 0)
        book = strategy_host.decode_depth_snapshot(wire(leg.instrument, now, bid, bid+1, 10000))
        books.append(scanner.Observation(leg.venue, leg.account, "linear", rule,
            strategy_host.encode_depth_snapshot(dict(book, rules_version=leg.rules_version)), True))
    observations = tuple(books)
    base = 10000 * observations[0].rules.base_atoms_per_lot
    case = calibrated_ioc_case(observations, now, base)
    case = dict(case, capital_factors=tuple(Fraction(max(leg.internal_margin_ppm, leg.venue_margin_ppm), 1000000)
                                            for leg in route.legs))
    policy = case["policy"]
    assert model_hash == policy.model_hash
    cfg = config(valid_until_ns=END)
    pair = case["key"][0]
    grant = a.Approval(case["key"], cfg.content_hash, 0, END, True, "web-activation", model_hash,
        policy.version, case["calibration"].version, tuple(o.rules.version for o in observations), "b"*64, "c"*64)
    signal = Signal(a.signal_scope(pair, route.direction), cfg.signal)
    signal.activate(grant.activation_ref, 0)
    signal.observe(1, now-1, 0, qualified=True)
    signal.observe(2, now, 3, qualified=True)
    keys = ["total", "pair:"+b.fingerprint("pair", pair), "base:"+str(policy.base_asset)]
    for leg in route.legs:
        keys.extend(("venue:"+str(leg.venue), "account:"+str(leg.account)))
    facts = a.Facts(now, cursor, policy.quote_asset, cfg.content_hash, tuple((k, 1000000) for k in keys),
                    (), True, "writer-"+str(cursor))
    limits = tuple(leg.mark_ticks for leg in route.legs)
    execution = plan(policy=policy, portfolio=route.portfolio, config_hash=cfg.content_hash,
        legs=tuple(c.LegSpec(o.account, o.rules, o.kind, direction, lots) for o, direction, lots in
                   zip(observations, (1, -1), case["target_lots"])), entry_limits=limits,
        repair_deadline_ns=now+20, exit_deadline_ns=policy.deadline_ns+50)
    return a.Admission(cfg, fees=FeeSchedules(fee_path)), OpeningOpportunity(route.identity, observations, grant,
        signal, facts, base*2, limits, (1, 1), lambda size, lots, fills: case if size == base else None,
        END, 20, execution)


DUAL_IOC = '''
import json
from dataclasses import replace
from pathlib import Path
from strategy_host import decode_market_trade
from strategy_api import OrderQuery
from opportunity_scanner.approved_evaluation import read_approved_evaluation
from strategies.cross_venue.arbitrage_cycle import Action, Intent
from test_arbitrage_cycle import with_price_units
from test_arbitrage_evaluation import T
from test_strategy_cycle_recovery import core_plan
from verify_production_strategy_chain import funded_ioc_opportunity
from opportunity_scanner.scanner_evaluation import EvaluationInputs
from arbitrage_strategy import FundedOpening


def validate_config(config):
    assert Path(json.loads(config)["approval"]).is_absolute()


def create(context, config):
    paths = json.loads(config)
    return Strategy(paths["approval"], int(context.strategy_identity, 16), paths["portfolio"])


class Strategy(FundedOpening):
    def __init__(self, approval, strategy, portfolio):
        self.approval = approval
        self.strategy = strategy
        self.portfolio = portfolio

    def validate(self):
        assert self.next_intent_sequence >= 7

    def restore(self, state):
        saved = json.loads(state)
        self.next_intent_sequence = saved["next"]
        self.step = saved.get("step", 0)
        self.opening = saved.get("opening")

    def snapshot(self):
        state = {"next": self.next_intent_sequence, "step": self.step}
        if self.opening is not None:
            state["opening"] = self.opening
        return json.dumps(state, sort_keys=True, separators=(",", ":")).encode()

    def on_event(self, event):
        return self.handle_event(event, None)

    def on_event_with_route_funds(self, event, funds):
        return self.handle_event(event, funds)

    def opening_opportunities(self, event, funds):
        return self.opportunities

    def handle_event(self, event, funds):
        if event.event_type == 9:
            projection = json.loads(event.payload_bytes)
            assert projection["barrier"] == event.sequence
            cycle, = projection["cycles"]
            assert cycle["first_sequence"] == 7 and cycle["portfolio"] == self.portfolio
            return tuple(OrderQuery(cycle["first_sequence"], order["intent_sequence"])
                         for order in cycle["orders"] if order["state"] == "unknown")
        assert event.event_type == 8
        trigger = decode_market_trade(event.payload_bytes)["trade_identity"]
        reducing = trigger == 6
        if reducing:
            evaluation, pair, selected_lots = self.opening
        else:
            if funds is None:
                return ()
            current = read_approved_evaluation(self.approval, strategy_identity=self.strategy, clock=lambda: T+5)
            if current is None:
                return ()
            portfolio, evaluation, pair = current
            assert portfolio == self.portfolio
            route = next((r for r in funds.routes if r.identity == int(pair["identity"], 16) and r.opening_allowed), None)
            if route is None:
                return ()
            fee_path = Path(self.approval).parents[1] / "manual-fees.json"
            self.admission, opportunity = funded_ioc_opportunity(route, event.sequence, evaluation["model_hash"], fee_path)
            self.evaluation = EvaluationInputs(Path(self.approval), "formal-ioc")
            self.cycles = {}
            self.opportunities = (opportunity,)
            outputs = super().on_event_with_route_funds(event, funds)
            if not outputs:
                return ()
            self.opening = [{key: evaluation[key] for key in ("model_hash", "target_atoms")}, pair,
                            [leg.target_lots for leg in self.cycles[route.identity].plan.legs]]
            self.step += 1
            # Exercise the existing stale-version rejection and rollback path.
            version = "2" if trigger == 4 else evaluation["input_versions"]["fees"]
            return (outputs[0]._replace(fee_version=version),)
        self.step += 1
        assert self.step == (2 if reducing else 1), "fee rejection advanced private state"
        plan = core_plan()
        direction = pair["direction"]
        legs = tuple(replace(leg, account=int(bound["account"], 16), direction=direction if index == 0 else -direction,
            rules=replace(leg.rules, instrument=int(bound["instrument"], 16), version=2))
            for index, (leg, bound) in enumerate(zip(plan.legs, pair["legs"])))
        plan = replace(plan, portfolio=self.portfolio, legs=legs, first_sequence=self.next_intent_sequence,
            policy=replace(plan.policy, direction=direction, model_hash=evaluation["model_hash"]),
            entry_limits=(100, 100), target_atoms=int(evaluation["target_atoms"]))
        action = Action(plan, event.sequence, "fixture_exit",
            tuple(Intent(self.next_intent_sequence + index, index, lots, 100, True)
                  for index, lots in enumerate(selected_lots)))
        self.next_intent_sequence += len(action.intents)
        return (with_price_units(action, base_scale=4).package_output(),)
'''


MAKER = '''
import json
from dataclasses import asdict
from strategy_api import IntentGroup, LegFunds, MakerIntent, OrderCancel, OrderIntent, OrderQuery, RouteFunds
from strategy_host import decode_market_trade


def validate_config(config):
    assert json.loads(config)["route"] > 0


def create(context, config):
    return Strategy(json.loads(config)["route"])


def order_queries(cycle):
    return tuple(OrderQuery(cycle["first_sequence"], order["intent_sequence"]) for order in cycle["orders"]
                 if order["state"] == "unknown" or
                 order["state"] == "canceled" and order["reported_lots"] != order["applied_lots"])


class Strategy:
    def __init__(self, route):
        self.route = route

    def validate(self):
        assert self.next_intent_sequence >= 7

    def restore(self, state):
        self.next_intent_sequence, self.exiting, self.pending, self.initial_reserved, binding = json.loads(state)
        self.binding = (RouteFunds(**{**binding, "legs": tuple(LegFunds(**leg) for leg in binding["legs"])})
                        if binding is not None else None)

    def snapshot(self):
        return json.dumps([self.next_intent_sequence, self.exiting, self.pending, self.initial_reserved,
                           None if self.binding is None else asdict(self.binding)],
                          sort_keys=True, separators=(",", ":")).encode()

    def on_event(self, event):
        if event.event_type == 9:
            return order_queries(json.loads(event.payload_bytes)["cycles"][0])
        return ()

    def on_event_with_route_funds(self, event, funds):
        if self.pending is not None:
            receipt = funds.opening_receipt(self.pending)
            if receipt.status == "unknown":
                return ()
            if receipt.status == "reserved":
                assert receipt.cycle_barrier <= funds.cursor, receipt
            self.pending = None
        if event.event_type == 9:
            projection = json.loads(event.payload_bytes)
            cycle, = projection["cycles"]
            orders = cycle["orders"]
            original = orders[0]
            uncertain = order_queries(cycle)
            if projection["recovery"] or uncertain:
                if original["state"] == "canceled":
                    assert original["possible_lots"] == original["reported_lots"] - original["applied_lots"], original
                    assert not any(route.opening_allowed for route in funds.routes if route.identity == self.route)
                return uncertain
            if self.exiting:
                return ()
        current = next((route for route in funds.routes if route.identity == self.route), None)
        route = current if current is not None else self.binding
        if route is None:
            return ()
        legs = route.legs
        maker = 0 if route.mode == "maker_first" else 1
        hedge = 1 - maker
        targets = tuple(leg.quantity_denominator // leg.quantity_numerator for leg in legs)
        intents, cancels = (), ()
        if event.event_type == 8:
            trigger = decode_market_trade(event.payload_bytes)["trade_identity"]
            if trigger in (3, 4):
                if trigger == 4:
                    leg = legs[maker]
                    target = targets[maker]
                    position = abs(leg.portfolio_lots)
                    assert not route.opening_allowed and 0 < position < target, route
                    assert leg.portfolio_margin_atoms > 0, leg
                    remaining = self.initial_reserved * (target - position)
                    assert leg.portfolio_reserved_atoms == (remaining + target - 1) // target, leg
                if current is None or not current.opening_allowed:
                    return ()
                assert funds.opening_receipt(self.next_intent_sequence).status == "unknown"
                self.pending = self.next_intent_sequence
                self.binding = current
                intents = ((maker, targets[maker], legs[maker].mark_ticks, False, "post-only"),)
            else:
                self.exiting = True
                intents = tuple((i, targets[i], leg.mark_ticks, True, "ioc") for i, leg in enumerate(legs))
        else:
            assert self.next_intent_sequence == 7 + len(orders), "Maker admission failed"
            positions = {(leg["account"], leg["instrument"]): leg["position_lots"] for leg in cycle["legs"]}
            maker_leg, hedge_leg = legs[maker], legs[hedge]
            if self.initial_reserved is None:
                assert original["reserved_atoms"] > 0, original
                self.initial_reserved = original["reserved_atoms"]
            if original["state"] == "canceled":
                assert original["reserved_atoms"] == 0 and (current is None or not current.opening_allowed), original
                assert positions[maker_leg.account, maker_leg.instrument] != 0, cycle
            quotes = [o for o in orders if (o["account"], o["instrument"]) == (original["account"], original["instrument"])]
            hedges = [o for o in orders if o not in quotes]
            applied = sum(o["applied_lots"] for o in quotes)
            outstanding = sum(o["applied_lots"] + o["possible_lots"] for o in hedges)
            hedge_target = (applied * maker_leg.quantity_numerator * hedge_leg.quantity_denominator
                            // (maker_leg.quantity_denominator * hedge_leg.quantity_numerator))
            if original["state"] == "partially_filled":
                assert original["applied_lots"] == applied and original["possible_lots"] == targets[maker] - applied, original
                assert not route.opening_allowed and positions[hedge_leg.account, hedge_leg.instrument] == 0, cycle
                cancels = (7,)
            if hedge_target > outstanding:
                intents = ((hedge, hedge_target - outstanding, hedge_leg.mark_ticks, False, "ioc"),)
            elif len(quotes) == 1 and original["state"] == "canceled" and all(o["state"] == "filled" for o in hedges):
                offset = -5 if (maker == 0) == (route.direction == 1) else 5
                intents = ((maker, targets[maker] - applied, maker_leg.mark_ticks + offset, False, "post-only"),)
        outputs = tuple(OrderCancel(7, sequence) for sequence in cancels)
        members = []
        for sequence, (index, lots, ticks, reducing, tif) in enumerate(intents, self.next_intent_sequence):
            leg = legs[index]
            buy = ((index == 0) == (route.direction == 1)) != reducing
            members.append(OrderIntent(sequence, route.portfolio, leg.account, leg.instrument,
                                       "buy" if buy else "sell", tif, reducing, lots, leg.limit_price(ticks)))
        self.next_intent_sequence += len(intents)
        if len(members) == 2:
            return outputs + (IntentGroup(tuple(members)),)
        if members:
            peer = legs[1 - intents[0][0]]
            return outputs + (MakerIntent(members[0], 7, peer.account, peer.instrument, "1"),)
        return outputs
'''


def configure_host(core, root, cursor, *, bad_ack=False, dual_ioc=False, order_queries=False, maker=None):
    runtime = Path(strategy_host.__file__).resolve().parent
    package_root = root / "package"
    code = package_root / "code"
    code.mkdir(parents=True, exist_ok=True)
    (code / "acceptance_strategy.py").write_text(MAKER if maker is not None else DUAL_IOC if dual_ioc else FIXTURE)
    if dual_ioc:
        shutil.copyfile(runtime / "strategies/cross_venue/arbitrage_strategy.py", code / "arbitrage_strategy.py")
    state_schema = f"{61:032x}"
    request_file = root / "host-request.json"
    checkpoint_path = root / "checkpoint.bin"
    checkpoint = strategy_host.encode_payload_checkpoint(dict(
        schema_registry=strategy_host.SCHEMA_REGISTRY, strategy=9, definition=42, state_schema=61,
        state_schema_version=1, config_version=1, cursor=cursor, next_intent=7), b'{"next":7}')
    checkpoint_path.write_bytes(checkpoint)
    binding = dict(strategy_identity=f"{9:032x}", definition_identity=f"{42:032x}",
                   decision_domain=f"{1:032x}", portfolio_identity=f"{10:032x}", config_version=1,
                   package_manifest_sha256="cc" * 32, config_json="{}",
                   config_sha256=hashlib.sha256(b"{}").hexdigest(),
                   scopes=[dict(exchange_account=f"{20:032x}", instrument=f"{101:032x}")])
    if dual_ioc:
        binding["scopes"].append(dict(exchange_account=f"{30:032x}", instrument=f"{102:032x}"))
        config = strategy_package.canonical(dict(approval=str(root / "approved-evaluations" / "98765.json"), portfolio=10))
        binding.update(config_json=config.decode("ascii"), config_sha256=hashlib.sha256(config).hexdigest())
    manifest = dict(entrypoint="acceptance_strategy:create",
                    compatibility=dict(python_abi=strategy_host.PYTHON_ABI,
                                       host_build=f"{strategy_host.HOST_BUILD:032x}",
                                       schema_registry=f"{strategy_host.SCHEMA_REGISTRY:032x}",
                                       host_protocol=strategy_host.PROTOCOL),
                    state_schema=dict(identity=state_schema, version=1),
                    subscriptions=[dict(event_type=7, schema_version=1)], output_kinds=["order_intent"],
                    limits=dict(max_private_state_bytes=2048, max_input_record_bytes=16384,
                                max_output_frame_bytes=512, max_output_frames_per_event=1,
                                max_warmup_events=100))
    if dual_ioc:
        manifest.update(subscriptions=[dict(event_type=8, schema_version=1)], output_kinds=["intent_group"])
        if order_queries:
            manifest["subscriptions"].append(dict(event_type=9, schema_version=1))
            manifest["output_kinds"].append("order_query")
        checkpoint = strategy_host.encode_payload_checkpoint(dict(
            schema_registry=strategy_host.SCHEMA_REGISTRY, strategy=9, definition=42, state_schema=61,
            state_schema_version=1, config_version=1, cursor=cursor, next_intent=7), b'{"next":7,"step":0}')
        checkpoint_path.write_bytes(checkpoint)
    if maker is not None:
        binding["scopes"].append(dict(exchange_account=f"{30:032x}", instrument=f"{102:032x}"))
        config = strategy_package.canonical(dict(route=98765))
        binding.update(config_json=config.decode("ascii"), config_sha256=hashlib.sha256(config).hexdigest())
        manifest.update(subscriptions=[dict(event_type=i, schema_version=1) for i in (8, 9)],
                        output_kinds=["maker_intent", "intent_group", "order_cancel", "order_query"],
                        opening_receipts=True)
        manifest["limits"].update(max_output_frames_per_event=3, max_input_record_bytes=656 * 1024)
        checkpoint = strategy_host.encode_payload_checkpoint(dict(
            schema_registry=strategy_host.SCHEMA_REGISTRY, strategy=9, definition=42, state_schema=61,
            state_schema_version=1, config_version=1, cursor=cursor, next_intent=7), b'[7,false,null,null,null]')
        checkpoint_path.write_bytes(checkpoint)
    spec = dict(binding=binding, manifest=manifest, package_root=str(package_root), recover=True,
                checkpoint_cursor=cursor, checkpoint=dict(cursor=cursor, sha256=hashlib.sha256(checkpoint).hexdigest()))
    spec["strategy_manifest"], spec["checkpoint_manifest"] = strategy_package.host_manifests([spec])
    request_file.write_bytes(strategy_package.canonical(spec))
    script = runtime / "strategy_candidate_host.py"
    if bad_ack:
        script = root / "bad_ack.py"
        script.write_text(f'''import struct, sys
sys.path.insert(0, {str(runtime)!r})
import strategy_candidate_host as host
read_frame = host.bridge.read_frame
write_frame = host.bridge.write_frame
activating = False

def read(*args):
    global activating
    frame = read_frame(*args)
    activating |= frame[0] == host.bridge.ACTIVATE_STRATEGY
    return frame

def write(stream, kind, session, sequence, payload=b""):
    if activating and kind == host.bridge.HOST_HEARTBEAT:
        cursor, outputs = struct.unpack("<QQ", payload)
        payload = struct.pack("<QQ", cursor - 1, outputs)
    return write_frame(stream, kind, session, sequence, payload)

host.bridge.read_frame = read
host.bridge.write_frame = write
host.run(sys.argv[3], tuple(map(int, sys.argv[5:])))
''')
    config_path = core / "engine.json"
    config = json.loads(config_path.read_text())
    config["strategy_host"] = dict(python=sys.executable, script=str(script), request=str(request_file),
                                   checkpoint=str(checkpoint_path), checkpoint_sha256=hashlib.sha256(checkpoint).hexdigest())
    if maker is not None:
        from opportunity_scanner.fee_schedules import FeeSchedules
        path = root / "manual-fees.json"
        config["strategy_host"]["manual_fees"] = str(path)
        FeeSchedules(path).save(dict(expected_version="0", rows=[
            dict(account=str(account), venue=str(venue), product="linear", fee_asset=str(asset),
                 maker_percent="0", taker_percent="0")
            for account, venue, asset in ((20, 1, 1), (30, 21, 3))]))
    if dual_ioc:
        from opportunity_scanner.fee_schedules import FeeSchedules
        path = root / "manual-fees.json"
        config["strategy_host"]["manual_fees"] = str(path)
        fees = FeeSchedules(path)
        rows = [dict(account=str(account), venue=str(venue), product="linear", fee_asset=str(asset),
                     maker_percent="0", taker_percent="0")
                for account, venue, asset in ((20, 1, 1), (30, 21, 3))]
        assert fees.view() == dict(version="1", rows=rows), fees.view()
        shutil.copyfile(path, root / "fees-1.json")
        for index, revision in enumerate((rows[:1], rows), 1):
            fees.save(dict(expected_version=str(index), rows=revision))
            shutil.copyfile(path, root / f"fees-{index + 1}.json")
        from opportunity_scanner.scanner_console import CanonicalSource, History, ScannerConsole
        from test_arbitrage_evaluation import T
        from verify_scanner_console import canonical_fixture

        observations, plan = canonical_fixture(environments=("simulation", "simulation"), mixed_stablecoins=True)
        assert fees.view()["version"] == "3"
        current_rules = [fees.rule(observation) for observation in observations]
        assert all(rule.maker_ppm == rule.taker_ppm == 0 for rule in current_rules)
        approval = root / "approved-evaluations" / "98765.json"
        console = ScannerConsole(CanonicalSource(observations), History(), clock=lambda: T,
                                 config_path=root / "scanner-config.json")
        try:
            for filename, fee, valid_until in (
                ("evaluation-expired.json", "1", T+5),
                ("evaluation-old-fees.json", "1", plan.valid_until_ns),
                ("evaluation-current.json", "3", plan.valid_until_ns),
            ):
                session = console.start()["session"]
                console.publish(session, 1, observations, (replace(plan, fee_version=fee, valid_until_ns=valid_until),),
                                at_ns=T, input_versions={plan.policy.scope: {str(plan.policy.original_base): {"fees": fee}}})
                assert json.loads(approval.read_bytes())["evaluation"] is not None
                shutil.copyfile(approval, root / filename)
                console.stop()
        finally:
            console.close()
        shutil.copyfile(approval, root / "evaluation-waiting.json")
        shutil.copyfile(root / "fees-1.json", path)
    config_path.write_bytes(strategy_package.canonical(config))


@contextmanager
def logged_role(binary, core, control, path):
    try:
        with path.open("w") as log, role(binary, "engine", core, control, stderr=log) as pair:
            try:
                yield pair
            except EOFError:
                print(f"engine exited with {pair[0].wait(timeout=15)}", file=sys.stderr)
                raise
    except BaseException:
        print(path.read_text(), file=sys.stderr)
        raise


def wait_host_log(path, expected):
    deadline = time.monotonic() + 10
    while True:
        result = path.read_text()
        if expected in result:
            return result
        assert time.monotonic() < deadline, result
        time.sleep(0.01)


def capture_host_log(path, expected, *, invalid=False):
    result = path.read_text()
    assert expected in result, result
    assert ("InvalidBatchAck" in result) is invalid, result
    if invalid:
        assert "strategy_host_activation:" not in result, result
    print(result.strip())


def ingest_live_capture(binary, provision, feed, feed_socket, engine, activation):
    subprocess.run([provision, "--append-capture", str(feed)], check=True, timeout=30)
    with role(binary, "market_feed", feed, feed_socket) as (_, market):
        market.sendall(b"U")
        assert struct.unpack("<QQQQ", receive(market, 32)) == (3, 1, 77, 9000)
        frames = []
        while True:
            size, = struct.unpack("<I", receive(market, 4))
            if not size:
                break
            assert size < 16 * 1024, size
            frames.append(receive(market, size))
        cursor = activation
        assert len(frames) > 3
        for frame in frames[3:]:
            engine.sendall(b"I" + struct.pack("<I", len(frame)) + frame)
            committed, extra = struct.unpack("<QI", receive(engine, 12))
            assert extra == 0 and committed >= cursor
            cursor = committed
        assert cursor > activation
        barrier = activation
        inputs = []
        deadline = time.monotonic() + 10
        while not any(record[41] != 2 for record in inputs):
            barrier, records = read_committed(engine, barrier)
            inputs.extend(record for record in records if record[4] & 1)
            assert time.monotonic() < deadline, "live Host output never reached the Writer"
            time.sleep(0.01)
        assert barrier >= cursor
        assert any(record[41] == 2 for record in inputs), inputs
        assert read_committed_snapshot(engine)
        return barrier


def main(binary, provision):
    with tempfile.TemporaryDirectory(prefix="rw07-chain-") as directory:
        state = Path(directory)
        core, feed = state / "core", state / "feed"
        for path in (core, feed):
            path.mkdir()
        engine_socket, feed_socket = state / "engine.sock", state / "market.sock"
        setup = subprocess.run([provision, str(core), "--with-recovery"],
                               stderr=subprocess.PIPE, text=True, check=True, timeout=30)
        start = int(setup.stderr.strip().split("=")[-1])
        configure_host(core, state, start)
        with role(binary, "engine", core, engine_socket) as (process, engine):
            assert read_committed(engine, start) == (start, [])
            with web(engine, core, state / "web-before") as get_instances:
                strategy_view(get_instances, "Stopped")
                subprocess.run([provision, "--capture", str(feed)], check=True, timeout=30)
                assert read_committed(engine, start) == (start, [])
                process.kill()
                process.wait(timeout=15)
                assert get_instances()[0] == 503

        with role(binary, "market_feed", feed, feed_socket) as (market_process, market):
            accepted = state / "accepted.log"
            with logged_role(binary, core, engine_socket, accepted) as (process, engine):
                assert recover_market_inputs(engine, market) == (2, b"R")
                wait_host_log(accepted, f"generation=2 committed={start + 4} ack={start + 4}")
                committed, records = read_committed(engine, start)
                assert committed == start + 4, (committed, start)
                assert len([record for record in records if record[4] & 1 and record[41] == 2]) == 3
                with web(engine, core, state / "web-after") as get_instances:
                    strategy_view(get_instances, "Ready")
                process.kill()
                process.wait(timeout=15)
            capture_host_log(accepted, f"generation=2 committed={committed} ack={committed} outputs_before_ack=0")
            assert f"checkpoint={start} replay_through={committed - 1} subscribed_events=1 next_intent=8" in accepted.read_text()

            configure_host(core, state, start, bad_ack=True)
            failed = state / "failed.log"
            with logged_role(binary, core, engine_socket, failed) as (_, engine):
                assert recover_market_inputs(engine, market) == (2, b"R")
                wait_host_log(failed, "InvalidBatchAck")
                # The Writer remains live and commits the session revocation.
                assert read_committed(engine, committed)[0] == committed + 3
            capture_host_log(failed, "InvalidBatchAck", invalid=True)

            configure_host(core, state, start)
            rebuilt = state / "rebuilt.log"
            with logged_role(binary, core, engine_socket, rebuilt) as (process, engine):
                barrier, prefix = read_committed(engine, start)
                assert prefix[:len(records)] == records
                # Startup revoked generation 2. Generation 3 committed an
                # activation and revoked it when its acknowledgment failed.
                assert barrier == committed + 3, (barrier, committed)
                assert recover_market_inputs(engine, market) == (2, b"R")
                wait_host_log(rebuilt, f"generation=4 committed={barrier + 1} ack={barrier + 1}")
                assert read_committed(engine, barrier)[0] == barrier + 1
                with web(engine, core, state / "web-rebuilt") as get_instances:
                    strategy_view(get_instances, "Ready")
                # Release the market role lock before appending to its test store.
                market.close()
                market_process.kill()
                market_process.wait(timeout=15)
                live_barrier = ingest_live_capture(binary, provision, feed, feed_socket, engine, barrier + 1)
                engine.sendall(b"D")
                assert receive(engine, 1) == b"G"
                with web(engine, core, state / "web-drained") as get_instances:
                    strategy_view(get_instances, "Stopped")
                engine.sendall(b"S")
                assert receive(engine, 1) == b"T"
                assert process.wait(timeout=15) == 0
            capture_host_log(rebuilt, f"generation=4 committed={barrier + 1} ack={barrier + 1} outputs_before_ack=0")
            assert any(f"acceptance_strategy_event={sequence}\n" in rebuilt.read_text()
                       for sequence in range(barrier + 2, live_barrier + 1))
        print(f"formal_strategy_chain: checkpoint={start} recovery_raw=2 recovery_canonical=3 first_host_ack={committed} "
              f"rebuilt_host_ack={barrier + 1} live_writer={live_barrier} stale_ack=rejected writer_prefix=identical web=empty disconnect=503")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--approve-dual-ioc"]:
        approve_dual_ioc(Path(sys.argv[2]))
    elif sys.argv[1:2] in (["--prepare-dual-ioc"], ["--prepare-dual-ioc-query"]):
        state = Path(sys.argv[2]).resolve()
        configure_host(state, state, int(sys.argv[3]), dual_ioc=True,
                       order_queries=sys.argv[1].endswith("-query"))
    elif sys.argv[1:2] == ["--prepare-maker"]:
        state = Path(sys.argv[2]).resolve()
        configure_host(state, state, int(sys.argv[3]), maker=int(sys.argv[4]))
    elif sys.argv[1:2] == ["--verify-dual-ioc-fx"]:
        verify_dual_ioc_fx(Path(sys.argv[2]), sys.argv[3:] or ("3", "250000000"))
    else:
        main(*map(os.path.abspath, sys.argv[1:]))
