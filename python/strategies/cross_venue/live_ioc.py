"""Formal Python Host entry for a single shadow IOC cycle."""

from dataclasses import replace
from fractions import Fraction
import json
from pathlib import Path
import sys
import time

from opportunity_scanner.arbitrage_scanner import Observation, candidate_id
from opportunity_scanner.fee_schedules import FeeSchedules
from opportunity_scanner.scanner_evaluation import EvaluationInputs, system_evaluation_clock_id
from strategies.cross_venue import arbitrage_baseline as baseline
from strategies.cross_venue.arbitrage_evaluation import _DecodedBooks
from strategies.cross_venue.arbitrage_admission import trial_ioc
from strategies.cross_venue.arbitrage_cycle import excess_lots
from strategies.cross_venue.arbitrage_economics import InstrumentRules, sweep
from strategy_api import ExactLimitPrice, FeeCheckedIntentGroup, IntentGroup, OrderIntent, OrderQuery
from strategy_host import decode_book_health, decode_depth_snapshot
from strategy_package import identity


def validate_config(config):
    LiveIOC(config)


def create(context, config):
    return LiveIOC(config)


class LiveIOC:
    def __init__(self, config):
        config = json.loads(config)
        self.route = None
        if "route" in config:
            identity(config["route"])
            self.route = int(config["route"], 16)
        self.max_age = baseline.uint(config["max_book_age_ns"], 1)
        self.max_skew = baseline.uint(config["max_leg_skew_ns"], 1)
        self.hold_ns = baseline.uint(config["hold_ns"]) if "hold_ns" in config else None
        self.repeat_cycles = config.get("repeat_cycles", False)
        if type(self.repeat_cycles) is not bool or (self.repeat_cycles and self.hold_ns is None):
            raise ValueError("repeated IOC cycles require a holding interval")
        self.exit_slippage_ppm = baseline.uint(config.get("exit_slippage_ppm", 0))
        if self.exit_slippage_ppm >= 1_000_000:
            raise ValueError("invalid shadow IOC exit protection")
        self.base_scale = config["base_scale"]
        baseline.uint(self.base_scale)
        self.legs = {}
        for leg in config["legs"]:
            rule = dict(leg["rules"])
            identity(rule["instrument"])
            rule["instrument"] = int(rule["instrument"], 16)
            identity(leg["account"])
            for field in ("tick_quote_atoms_per_base_atom", "base_atoms_per_lot"):
                rule[field] = Fraction(rule[field])
            rule["quote_unit"] = tuple(rule["quote_unit"])
            if "settlement" in rule:
                rule["settlement"] = tuple(rule["settlement"])
            rules = InstrumentRules(**rule)
            self.legs[rules.instrument] = Observation(leg["venue"], int(leg["account"], 16), leg["product"],
                                                      rules, None, False)
        pair = tuple(o.identity for o in self.legs.values())
        if len(pair) != 2 or pair != tuple(sorted(pair)) or config["direction"] not in (1, -1):
            raise ValueError("invalid shadow IOC pair")
        sell_leg = pair[1] if config["direction"] == 1 else pair[0]
        if self.legs[sell_leg[2]].kind == "spot":
            raise ValueError("shadow IOC does not open a spot sell")
        self.key = pair, config["direction"], "taker_taker", None
        self.fee_path = Path(config["manual_fees"])
        self.trial = config.get("trial")
        self.inputs = None
        if self.trial is None:
            path = Path(config["evaluation_inputs"])
            clock_id = system_evaluation_clock_id()
            if clock_id is None:
                raise ValueError("shadow IOC evaluation clock unavailable")
            if not path.is_absolute():
                raise ValueError("shadow IOC inputs require absolute paths")
            self.inputs = EvaluationInputs(path, clock_id)
        else:
            if set(self.trial) - {"max_quote_atoms"} != {"minimum_edge_bp"} or self.hold_ns is None:
                raise ValueError("shadow IOC trial requires edge and a holding interval")
            if "max_quote_atoms" in self.trial:
                baseline.uint(self.trial["max_quote_atoms"], 1)
            baseline.uint(self.trial["minimum_edge_bp"])
        if not self.fee_path.is_absolute():
            raise ValueError("shadow IOC inputs require absolute paths")
        self.books = {}
        self.reason = None
        self.next_intent_sequence = 1
        self.opening = None

    def validate(self):
        baseline.uint(self.next_intent_sequence, 1)
        if self.opening is not None and self.opening + 2 > self.next_intent_sequence:
            raise ValueError("shadow IOC checkpoint sequence")

    def snapshot(self):
        state = {"next": self.next_intent_sequence}
        if self.opening is not None:
            state["opening"] = self.opening
        return json.dumps(state, separators=(",", ":")).encode()

    def restore(self, state):
        saved = json.loads(state)
        self.next_intent_sequence = saved["next"]
        self.opening = saved.get("opening")
        self.books.clear()
        if self.inputs is not None:
            self.inputs.books.clear()

    def on_event(self, event):
        self.update_market(event)
        return ()

    def update_market(self, event):
        if event.event_type == 7:
            book = decode_depth_snapshot(event.payload_bytes)
            instrument = book["instrument"]
            leg = self.legs.get(instrument)
            if leg is None:
                return None
            if book["rules_version"] == leg.rules.version:
                self.books[instrument] = replace(leg, book=event.payload_bytes, continuous=True, _decoded=book)
            else:
                self.books.pop(instrument, None)
        elif event.event_type == 10:
            health = decode_book_health(event.payload_bytes)
            instrument = health["instrument"]
            leg = self.legs.get(instrument)
            if leg is None or (health["depth_available"] and health["rules_version"] == leg.rules.version):
                return None
            self.books.pop(instrument, None)
        else:
            return None
        if self.inputs is not None:
            self.inputs.remember_observations(self.observations())
        return instrument

    def observations(self):
        return tuple(self.books[instrument] for instrument in self.legs if instrument in self.books)

    def wait(self, reason):
        if reason != self.reason:
            print(f"shadow_live_ioc strategy_pair={self.key} {reason}", file=sys.stderr, flush=True)
            self.reason = reason
        return ()

    def opening_members(self, route, entry_orders):
        return tuple(OrderIntent(self.next_intent_sequence + index, route.portfolio, leg.account,
                                 leg.instrument, "buy" if (index == 0) == (route.direction == 1) else "sell",
                                 "ioc", False, lots, leg.limit_price(ticks))
                     for index, (leg, (lots, ticks)) in enumerate(zip(route.legs, entry_orders)))

    def emit_opening(self, group, valid_until):
        if time.monotonic_ns() >= valid_until:
            return self.wait("evaluation_expired")
        self.opening = self.next_intent_sequence
        self.next_intent_sequence += 2
        return (group,)

    def trial_opening(self, route, observations, schedules, at):
        version = schedules.version
        buy = 0 if route.direction == 1 else 1
        quote_budget = self.trial.get("max_quote_atoms")
        if quote_budget is None:
            quote_budget = route.legs[buy].available_atoms // observations[buy].rules.settlement_factor
            if quote_budget <= 0:
                return self.wait("route_funds_insufficient")
        try:
            fees = tuple(schedules.rule(leg, version=version) for leg in observations)
            orders, _ = trial_ioc(observations, fees, direction=route.direction, route=route, at_ns=at,
                                  max_age_ns=self.max_age, max_skew_ns=self.max_skew, max_quote_atoms=quote_budget,
                                  minimum_edge_bp=self.trial["minimum_edge_bp"])
        except ValueError as error:
            return self.wait(str(error))
        members = self.opening_members(route, orders)
        charges = {(leg.account, leg.rules.instrument): (fee.fee_asset, fee.taker_ppm)
                   for leg, fee in zip(observations, fees)}
        if any(member.limit_price is None for member in members) or not route.affords(members, charges):
            return self.wait("route_funds_insufficient")
        valid_until = min(min(leg.rules.valid_until_ns,
                              leg.depth["visible_at_ns"] + self.max_age)
                          for leg in observations)
        return self.emit_opening(FeeCheckedIntentGroup(members, version), valid_until)

    def restore_committed_cycle(self, event):
        view = json.loads(event.payload_bytes)
        if view["next_intent"] is None or view["barrier"] != event.sequence:
            return
        self.next_intent_sequence = max(self.next_intent_sequence, view["next_intent"])
        if view["cycles"]:
            cycle, = view["cycles"]
            self.opening = cycle["first_sequence"]
        elif view["last_closed"] is not None:
            self.opening = None if self.repeat_cycles else view["last_closed"]

    def manage_cycle(self, event):
        view = json.loads(event.payload_bytes)
        cycle = next((cycle for cycle in view["cycles"] if cycle["first_sequence"] == self.opening), None)
        if view["last_closed"] == self.opening:
            return self.wait("cycle_closed")
        if cycle is None or view["recovery"]:
            return ()
        orders = cycle["orders"]
        pending = tuple(order for order in orders if order["possible_lots"] or order["reserved_atoms"]
                        or order["state"] not in ("filled", "canceled", "rejected"))
        if pending:
            self.wait("orders_pending")
            return tuple(OrderQuery(self.opening, order["intent_sequence"])
                         for order in pending if order["queryable"] and
                         order["state"] in ("unknown", "filled", "canceled", "rejected"))[:1]
        if self.next_intent_sequence > view["next_intent"]:
            return self.wait("awaiting_intent_receipt")

        projected = {leg["instrument"]: leg for leg in cycle["legs"]}
        positions = tuple(projected[instrument] for instrument in self.legs)
        exposure = tuple(Fraction(position["spot_inventory_atoms"]) if leg.kind == "spot" else
                         abs(position["position_lots"]) * leg.rules.base_atoms_per_lot
                         for position, leg in zip(positions, self.legs.values()))
        if not any(exposure):
            return self.wait("cycle_flat")
        if not view["trading_enabled"] or not all(p["economics_available"] for p in positions):
            return self.wait("position_waiting_for_authority")
        deadline = cycle["opened_at_utc_ns"] + self.hold_ns
        before_deadline = time.time_ns() < deadline
        if exposure[0] == exposure[1] and before_deadline:
            return self.wait("holding")

        # Trim the excess when it is tradable. A rejected leg or an excess
        # below the Venue minimum can require a full unwind.
        at = time.monotonic_ns()
        if before_deadline and all(exposure):
            large = int(exposure[1] > exposure[0])
            rules = tuple(self.legs.values())[large].rules
            lots = excess_lots(exposure[large], exposure[1 - large], rules)
            if lots >= rules.min_lots:
                trim = tuple(lots * rules.base_atoms_per_lot if i == large else 0 for i in range(2))
                outputs, _ = self.reductions(cycle["portfolio"], positions, trim, at)
                if outputs:
                    return outputs
        outputs, residual = self.reductions(cycle["portfolio"], positions, exposure, at)
        return outputs or self.wait("untradeable_residual" if residual else "exit_liquidity_unavailable")

    def reductions(self, portfolio, positions, exposure, at):
        members = []
        residual = False
        for index, ((instrument, leg), position, base) in enumerate(zip(self.legs.items(), positions, exposure)):
            rules = leg.rules
            observation = self.books.get(instrument)
            lots = base // rules.base_atoms_per_lot
            if base and lots < rules.min_lots:
                residual = True
            if observation is None or lots < rules.min_lots or position["rules_version"] != rules.version:
                continue
            side = "sell" if (index == 0) == (self.key[1] == 1) else "buy"
            if (leg.kind == "linear" and (position["position_lots"] > 0) != (side == "sell")):
                continue
            book = observation.depth
            levels = book["bids"] if side == "sell" else book["asks"]
            if not levels:
                continue
            best = levels[0][0]
            factor = 1_000_000 + (self.exit_slippage_ppm if side == "buy" else -self.exit_slippage_ppm)
            limit = (best * factor + (999_999 if side == "sell" else 0)) // 1_000_000
            if rules.notional(limit, lots) < rules.min_notional_atoms:
                residual = True
                continue
            try:
                if not sweep(book, rules, side, lots, limit, now_ns=at, max_age_ns=self.max_age).filled_lots:
                    continue
            except ValueError:
                continue
            coefficient = rules.tick_quote_atoms_per_base_atom * 10**(18 + self.base_scale - rules.quote_unit[1])
            members.append(OrderIntent(self.next_intent_sequence + len(members), portfolio, leg.account,
                                       instrument, side, "ioc", True, lots,
                                       ExactLimitPrice(limit, rules.version, int(coefficient))))
        if not members:
            return (), residual
        self.next_intent_sequence += len(members)
        self.wait("exiting")
        return (members[0] if len(members) == 1 else IntentGroup(tuple(members)),), residual

    def on_event_with_route_funds(self, event, funds):
        instrument = self.update_market(event)
        if self.opening is not None:
            if self.repeat_cycles and event.event_type == 9:
                cycle = json.loads(event.payload_bytes)
                if (cycle["barrier"] == event.sequence and not cycle["recovery"]
                        and cycle["last_closed"] == self.opening):
                    self.opening = None
                    return self.wait("cycle_closed")
            receipt = funds.opening_receipt(self.opening)
            if receipt.status == "reserved" and self.hold_ns is not None:
                return self.manage_cycle(event) if event.event_type == 9 else ()
            if receipt.status != "rejected":
                return self.wait("opening_" + receipt.status)
            self.opening = None
        if event.event_type == 7:
            if instrument is None:
                return ()
        elif event.event_type != 9:
            return ()
        route = next((route for route in funds.routes if route.opening_allowed and
                      (self.route is None or route.identity == self.route) and
                      (tuple((leg.venue, leg.account, leg.instrument) for leg in route.legs),
                       route.direction, route.mode, None) == self.key), None)
        if route is None:
            return self.wait("route_not_enabled")
        pair = self.key[0]
        observations = self.observations()
        if len(observations) != 2:
            return self.wait("waiting_for_both_books")
        for bound, leg in zip(route.legs, observations):
            rules = leg.rules
            product = "spot" if leg.kind == "spot" else "isolated_linear"
            settlement = rules.settlement[0] if rules.settlement else rules.quote_asset
            if ((bound.rules_version, bound.product, bound.base_asset, bound.settlement_asset,
                 bound.settlement_scale) != (rules.version, product, rules.base_asset, settlement,
                                            rules.settlement_unit[1])
                    or bound.tick_atoms != rules.tick_quote_atoms_per_base_atom * rules.settlement_factor * 10**self.base_scale
                    or Fraction(bound.quantity_numerator, bound.quantity_denominator) * 10**self.base_scale
                    != rules.base_atoms_per_lot):
                return self.wait("route_rules_changed")
        try:
            schedules = FeeSchedules(self.fee_path)
        except (OSError, ValueError):
            return self.wait("fee_schedule_unavailable")
        at = time.monotonic_ns()
        if self.trial is not None:
            return self.trial_opening(route, observations, schedules, at)
        self.inputs.fees = schedules
        plans, failures, _ = self.inputs.build(
            observations, at_ns=at, max_age_ns=self.max_age, max_skew_ns=self.max_skew,
            bindings={}, pairs=(pair,), candidate_key=self.key,
            live_funds=dict(zip(pair, (leg.available_atoms for leg in route.legs))), remember=False)
        if not plans:
            reason = failures.get(candidate_id(*self.key), "evaluation_pair_missing")
            return self.wait(reason["reason"] if isinstance(reason, dict) else reason)
        selected = None
        reason = "route_funds_insufficient"
        decoded_books = _DecodedBooks() if len(plans) > 1 else None
        for plan in plans:
            try:
                result = plan.evaluate_economics(_decoded_books=decoded_books)
            except (ValueError, OverflowError, ZeroDivisionError) as error:
                reason = str(error)
                continue
            if not result.allowed:
                reason = result.reason
                continue
            members = self.opening_members(route, plan.entry_orders)
            fees = tuple(self.inputs.fees.rule(leg, version=plan.fee_version) for leg in observations)
            charges = {(leg.account, leg.rules.instrument): (fee.fee_asset, fee.taker_ppm)
                       for leg, fee in zip(observations, fees)}
            if any(member.limit_price is None for member in members) or not route.affords(members, charges):
                continue
            rank = plan.quantity_rank(result.plan_atoms)
            if selected is None or rank < selected[0]:
                age = min(self.max_age, plan.policy.max_book_age_ns)
                valid_until = min(plan.valid_until_ns, plan.policy.deadline_ns,
                                  *(leg.depth["visible_at_ns"] + age for leg in observations))
                selected = rank, FeeCheckedIntentGroup(members, plan.fee_version), valid_until
        if selected is None:
            return self.wait(reason)
        return self.emit_opening(selected[1], selected[2])
