"""Formal Python Host entry for one opening in a shadow IOC run."""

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
from strategies.cross_venue import arbitrage_evaluation as evaluation
from strategies.cross_venue.arbitrage_economics import InstrumentRules
from strategy_api import FeeCheckedIntentGroup, OrderIntent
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
        path = Path(config["evaluation_inputs"])
        if not self.fee_path.is_absolute() or not path.is_absolute():
            raise ValueError("shadow IOC inputs require absolute paths")
        clock_id = system_evaluation_clock_id()
        if clock_id is None:
            raise ValueError("shadow IOC evaluation clock unavailable")
        self.inputs = EvaluationInputs(path, clock_id)
        self.books = {}
        self.reason = None
        self.next_intent_sequence = 1
        self.opening = None

    def validate(self):
        baseline.uint(self.next_intent_sequence, 1)
        if self.opening is not None and self.opening + 2 != self.next_intent_sequence:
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
        self.inputs.books.clear()

    def on_event(self, event):
        if event.event_type == 7:
            book = decode_depth_snapshot(event.payload_bytes)
            leg = self.legs.get(book["instrument"])
            if leg is not None:
                if book["rules_version"] == leg.rules.version:
                    self.books[leg.rules.instrument] = event.payload_bytes
                else:
                    self.books.pop(leg.rules.instrument, None)
        elif event.event_type == 10:
            health = decode_book_health(event.payload_bytes)
            leg = self.legs.get(health["instrument"])
            if leg is not None and (not health["depth_available"] or health["rules_version"] != leg.rules.version):
                self.books.pop(leg.rules.instrument, None)
        self.inputs.remember_observations(self.observations())
        return ()

    def observations(self):
        return tuple(replace(leg, book=self.books[instrument], continuous=True)
                     for instrument, leg in self.legs.items() if instrument in self.books)

    def wait(self, reason):
        if reason != self.reason:
            print(f"shadow_live_ioc strategy_pair={self.key} {reason}", file=sys.stderr, flush=True)
            self.reason = reason
        return ()

    def on_event_with_route_funds(self, event, funds):
        self.on_event(event)
        if self.opening is not None:
            receipt = funds.opening_receipt(self.opening)
            if receipt.status != "rejected":
                return self.wait("opening_" + receipt.status)
            self.opening = None
        if event.event_type != 7 or decode_depth_snapshot(event.payload_bytes)["instrument"] not in self.legs:
            return ()
        route = next((route for route in funds.routes if route.opening_allowed and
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
            if ((bound.rules_version, bound.product, bound.base_asset, bound.settlement_asset,
                 bound.settlement_scale) != (rules.version, product, rules.base_asset, rules.quote_asset,
                                            rules.quote_unit[1])
                    or bound.tick_atoms != rules.tick_quote_atoms_per_base_atom * 10**self.base_scale
                    or Fraction(bound.quantity_numerator, bound.quantity_denominator) * 10**self.base_scale
                    != rules.base_atoms_per_lot):
                return self.wait("route_rules_changed")
        try:
            self.inputs.fees = FeeSchedules(self.fee_path)
        except (OSError, ValueError):
            return self.wait("fee_schedule_unavailable")
        at = time.monotonic_ns()
        plans, failures, _ = self.inputs.build(
            observations, at_ns=at, max_age_ns=self.max_age, max_skew_ns=self.max_skew,
            bindings={}, pairs=(pair,), candidate_key=self.key,
            live_funds=dict(zip(pair, (leg.available_atoms for leg in route.legs))))
        if not plans:
            reason = failures.get(candidate_id(*self.key), "evaluation_pair_missing")
            return self.wait(reason["reason"] if isinstance(reason, dict) else reason)
        selected = None
        reason = "route_funds_insufficient"
        for plan in plans:
            try:
                result = evaluation.evaluate(plan.scenarios, plan.policy, plan.estimator, plan.calibration,
                                             plan.simulation_error, plan.limits)
            except (ValueError, OverflowError, ZeroDivisionError) as error:
                reason = str(error)
                continue
            if not result.allowed:
                reason = result.reason
                continue
            members = tuple(OrderIntent(self.next_intent_sequence + index, route.portfolio, leg.account,
                                        leg.instrument, "buy" if (index == 0) == (route.direction == 1) else "sell",
                                        "ioc", False, lots, leg.limit_price(ticks))
                            for index, (leg, (lots, ticks)) in enumerate(zip(route.legs, plan.entry_orders)))
            fees = tuple(self.inputs.fees.rule(leg, version=plan.fee_version) for leg in observations)
            charges = {(leg.account, leg.rules.instrument): (fee.fee_asset, fee.taker_ppm)
                       for leg, fee in zip(observations, fees)}
            if any(member.limit_price is None for member in members) or not route.affords(members, charges):
                continue
            rank = (result.plan_atoms, -plan.occupied_atoms, -plan.policy.original_base)
            if selected is None or rank > selected[0]:
                age = min(self.max_age, plan.policy.max_book_age_ns)
                valid_until = min(plan.valid_until_ns, plan.policy.deadline_ns,
                                  *(decode_depth_snapshot(book)["visible_at_ns"] + age
                                    for book in self.books.values()))
                selected = rank, FeeCheckedIntentGroup(members, plan.fee_version), valid_until
        if selected is None:
            return self.wait(reason)
        if time.monotonic_ns() >= selected[2]:
            return self.wait("evaluation_expired")
        self.opening = self.next_intent_sequence
        self.next_intent_sequence += 2
        return (selected[1],)
