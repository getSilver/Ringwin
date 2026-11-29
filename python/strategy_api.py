"""Fixed StrategyPackage API v1: immutable values, no authority handles."""

from __future__ import annotations

from dataclasses import dataclass
import json
from typing import NamedTuple

from strategy_package import require, uint


class Context(NamedTuple):
    strategy_identity: str
    definition_identity: str
    config_version: int
    config_sha256: str
    package_manifest_sha256: str
    state_schema_identity: str
    state_schema_version: int


class Event(NamedTuple):
    sequence: int
    event_type: int
    schema_version: int
    payload_bytes: bytes


class ExactLimitPrice(NamedTuple):
    ticks: int
    rules_version: int
    tick_coefficient: int


class OrderIntent(NamedTuple):
    intent_sequence: int
    portfolio_identity: int
    exchange_account_identity: int
    instrument_identity: int
    side: str
    time_in_force: str
    portfolio_reduce_only: bool
    quantity: int
    limit_price: int | ExactLimitPrice


class IntentGroup(NamedTuple):
    members: tuple


class FeeCheckedIntentGroup(NamedTuple):
    members: tuple
    fee_version: str


class OrderQuery(NamedTuple):
    cycle_first_sequence: int
    intent_sequence: int


class OrderCancel(NamedTuple):
    cycle_first_sequence: int
    intent_sequence: int


class MakerIntent(NamedTuple):
    member: OrderIntent
    cycle_first_sequence: int
    peer_account: int
    peer_instrument: int
    fee_version: str



def _ceil(numerator, denominator):
    return -(-numerator // denominator)


@dataclass(frozen=True)
class LegFunds:
    venue: int
    account: int
    instrument: int
    rules_version: int
    product: str
    base_asset: int
    settlement_asset: int
    settlement_scale: int
    quantity_numerator: int
    quantity_denominator: int
    tick_atoms: int
    mark_ticks: int
    internal_margin_ppm: int
    venue_margin_ppm: int
    portfolio_lots: int
    exchange_lots: int
    fee_ppm: int
    rounding_atoms: int
    available_atoms: int
    sellable_lots: int
    portfolio_margin_atoms: int = 0
    portfolio_reserved_atoms: int = 0
    fills_pending: bool = False

    def limit_price(self, ticks):
        coefficient, remainder = divmod(self.tick_atoms * 10**18, 10**self.settlement_scale)
        if not remainder:
            return ExactLimitPrice(ticks, self.rules_version, coefficient)
        return None

    def affords(self, member, fee=None):
        price = member.limit_price
        if isinstance(price, ExactLimitPrice):
            if (price.rules_version != self.rules_version or
                    price.tick_coefficient * 10**self.settlement_scale != self.tick_atoms * 10**18):
                return False
            ticks = price.ticks
        else:
            ticks, remainder = divmod(price * 10**self.settlement_scale, self.tick_atoms * 10**6)
            if remainder:
                return False
        return self.affords_at(member.quantity, member.side, ticks, fee)

    def affords_at(self, lots, side, ticks, fee=None):
        notional = _ceil(lots * max(ticks, self.mark_ticks) * self.tick_atoms
                         * self.quantity_numerator, self.quantity_denominator)
        quantum = self.rounding_atoms
        fee_atoms = _ceil(notional * self.fee_ppm, 1_000_000 * quantum) * quantum
        if fee is not None:
            asset, rate = fee
            if asset == self.settlement_asset:
                fee_atoms = max(fee_atoms, _ceil(notional * rate.numerator, 1_000_000 * rate.denominator))
            elif rate and (self.product != "spot" or asset != self.base_asset or side != "buy"):
                return False
        if self.product == "spot":
            if side == "sell":
                return lots <= self.sellable_lots and fee_atoms <= self.available_atoms
            return notional + fee_atoms <= self.available_atoms
        delta = lots if side == "buy" else -lots
        portfolio_reduces = self.portfolio_lots * delta < 0 and abs(delta) <= abs(self.portfolio_lots)
        exchange_reduces = self.exchange_lots * delta < 0 and abs(delta) <= abs(self.exchange_lots)
        rate = max(0 if portfolio_reduces else self.internal_margin_ppm,
                   0 if exchange_reduces else self.venue_margin_ppm)
        margin = _ceil(notional * rate, 1_000_000 * quantum) * quantum
        return margin + fee_atoms <= self.available_atoms


@dataclass(frozen=True)
class RouteFunds:
    identity: int
    portfolio: int
    direction: int
    mode: str
    legs: tuple
    opening_allowed: bool = True

    def affords(self, members, fees=None):
        """Check one existing quantity tier with both proposed OrderIntent members."""
        if not self.opening_allowed or len(members) != 2:
            return False
        orders = {(m.exchange_account_identity, m.instrument_identity): m for m in members}
        for index, leg in enumerate(self.legs):
            member = orders.get((leg.account, leg.instrument))
            buy = (index == 0) == (self.direction == 1)
            maker = self.mode == ("maker_first" if index == 0 else "maker_second")
            if (member is None or member.portfolio_identity != self.portfolio or member.portfolio_reduce_only
                    or member.quantity <= 0 or member.side != ("buy" if buy else "sell")
                    or member.time_in_force != ("post-only" if maker else "ioc")
                    or not leg.affords(member, fees.get((leg.account, leg.instrument)) if fees else None)):
                return False
        return True


@dataclass(frozen=True)
class OpeningReceipt:
    first_sequence: int
    cursor: int
    status: str
    cycle_barrier: int | None = None


@dataclass(frozen=True)
class RouteFundsProjection:
    cursor: int
    routes: tuple
    known_groups: frozenset = frozenset()
    reserved_cycles: tuple = ()

    @classmethod
    def decode(cls, payload, cursor):
        if not payload:
            return None
        view = json.loads(payload)
        if view["cursor"] != cursor:
            raise ValueError("route_funds_cursor")
        routes = tuple(RouteFunds(**{**route, "legs": tuple(LegFunds(**leg) for leg in route["legs"])})
                       for route in view["routes"])
        return cls(cursor, routes, frozenset(view.get("known_groups", ())),
                   tuple((int(sequence), barrier) for sequence, barrier in view.get("reserved_cycles", {}).items()))

    def opening_receipt(self, first_sequence):
        """Look up this strategy's original opening group by its first IntentSequence."""
        for sequence, barrier in self.reserved_cycles:
            if sequence == first_sequence:
                return OpeningReceipt(sequence, self.cursor, "reserved", barrier)
        status = "rejected" if first_sequence in self.known_groups else "unknown"
        return OpeningReceipt(first_sequence, self.cursor, status)

    def affords(self, members, fees=None):
        return any(route.affords(members, fees) for route in self.routes)

    def affords_maker_opening(self, output, fees):
        member = output.member
        scope = (member.exchange_account_identity, member.instrument_identity)
        peer_scope = (output.peer_account, output.peer_instrument)
        for route in self.routes:
            if route.mode == "taker_taker":
                continue
            maker_index = 0 if route.mode == "maker_first" else 1
            maker, peer = route.legs[maker_index], route.legs[1-maker_index]
            if scope != (maker.account, maker.instrument) or peer_scope != (peer.account, peer.instrument):
                continue
            lots, remainder = divmod(member.quantity * maker.quantity_numerator * peer.quantity_denominator,
                                     maker.quantity_denominator * peer.quantity_numerator)
            if not lots or remainder:
                continue
            # Price the peer at its committed mark until the actual hedge is submitted.
            price = peer.limit_price(peer.mark_ticks)
            if price is None:
                continue
            hedge = OrderIntent(member.intent_sequence + 1, member.portfolio_identity, peer.account,
                                peer.instrument, "sell" if member.side == "buy" else "buy", "ioc",
                                False, lots, price)
            if route.affords((member, hedge), fees):
                return True
        return False


def validate_outputs(outputs, before, after, manifest, binding):
    """Check the existing 128-byte envelope / 80-byte intent codec capacities."""
    uint(before)
    uint(after)
    limits = manifest["limits"]
    require(type(outputs) is tuple and len(outputs) <= limits["max_output_frames_per_event"],
            "output type or frame capacity")
    count = 0
    scopes = {(int(s["exchange_account"], 16), int(s["instrument"], 16)) for s in binding["scopes"]}
    for output in outputs:
        if type(output) in (OrderQuery, OrderCancel):
            kind = "order_query" if type(output) is OrderQuery else "order_cancel"
            require(kind in manifest["output_kinds"] and limits["max_output_frame_bytes"] >= 144,
                    "undeclared cycle order reference or frame capacity")
            uint(output.cycle_first_sequence)
            uint(output.intent_sequence)
            require(output.intent_sequence >= output.cycle_first_sequence, "query precedes cycle")
            continue
        if type(output) is MakerIntent:
            kind, members = "maker_intent", (output.member,)
            uint(output.cycle_first_sequence)
            require(type(output.member) is OrderIntent and type(output.member.limit_price) is ExactLimitPrice
                    and output.member.intent_sequence >= output.cycle_first_sequence
                    and not output.member.portfolio_reduce_only and output.member.time_in_force in ("post-only", "ioc")
                    and (output.peer_account, output.peer_instrument) in scopes
                    and output.peer_account != output.member.exchange_account_identity
                    and output.peer_instrument != output.member.instrument_identity
                    and limits["max_output_frame_bytes"] >= 272, "invalid Maker route")
            uint(output.peer_account, 128)
            uint(output.peer_instrument, 128)
        elif type(output) is OrderIntent:
            kind, members = "order_intent", (output,)
        else:
            require(type(output) in (IntentGroup, FeeCheckedIntentGroup) and type(output.members) is tuple
                    and 2 <= len(output.members) <= 4, "expected complete group")
            kind, members = "intent_group", output.members
        if type(output) in (MakerIntent, FeeCheckedIntentGroup):
            version = output.fee_version
            require(type(version) is str and 0 < len(version) <= 20 and version.isascii()
                    and version.isdecimal() and not version.startswith("0"), "invalid fee version")
        require(kind in manifest["output_kinds"], "undeclared output kind")
        member_sizes = set()
        for member in members:
            require(type(member) is OrderIntent, "expected OrderIntent")
            uint(member.intent_sequence)
            require(member.intent_sequence == before + count, "non-contiguous IntentSequence")
            for value in member[1:4]:
                uint(value, 128)
            require(member.portfolio_identity == int(binding["portfolio_identity"], 16)
                    and (member.exchange_account_identity, member.instrument_identity) in scopes,
                    "output ownership mismatch")
            require(member.side in ("buy", "sell") and member.time_in_force in ("gtc", "ioc", "post-only")
                    and type(member.portfolio_reduce_only) is bool, "invalid order flags")
            uint(member.quantity, 63)
            price = member.limit_price
            if type(price) is ExactLimitPrice:
                uint(price.ticks, 63)
                uint(price.rules_version, 64)
                uint(price.tick_coefficient, 127)
                member_sizes.add(104)
            else:
                uint(price, 63)
                member_sizes.add(80)
            count += 1
        require(len(member_sizes) == 1 and 128 + len(members) * next(iter(member_sizes)) <=
                min(448, limits["max_output_frame_bytes"]), "output frame capacity or mixed price units")
    require(after == before + count, "next IntentSequence mismatch")
    return count
