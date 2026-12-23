"""Immediate two-leg simulation against captured public depth."""

from fractions import Fraction
from math import gcd, lcm

from strategies.cross_venue import arbitrage_economics as economics
from strategy_host import decode_depth_snapshot


def execute(legs, budget_atoms, *, now, max_age_ns):
    books = [decode_depth_snapshot(leg.book) for leg in legs]
    sides = ("buy", "sell")
    levels = books[0]["asks"], books[1]["bids"]
    lot_sizes = [Fraction(leg.rules.base_atoms_per_lot) for leg in legs]
    step = Fraction(lcm(*(lot.numerator for lot in lot_sizes)), gcd(*(lot.denominator for lot in lot_sizes)))
    limits = [side[-1][0] for side in levels]
    max_base = budget_atoms / (limits[0] * legs[0].rules.tick_quote_atoms_per_base_atom)
    # A null quantity ends proven depth, even if later levels are populated.
    for side, lot in zip(levels, lot_sizes):
        proven_lots = 0
        for _, count in side:
            if count is None:
                break
            proven_lots += count
        max_base = min(max_base, proven_lots * lot)
    base = (max_base // step) * step
    orders = []
    for leg, book, side, size, limit in zip(legs, books, sides, lot_sizes, limits):
        lots = int(base / size)
        if lots < leg.rules.min_lots:
            raise ValueError("shadow budget or proven depth is below a common minimum lot")
        fill = economics.sweep(book, leg.rules, side, lots, limit, now_ns=now, max_age_ns=max_age_ns)
        if fill.remaining_lots:
            raise ValueError("shadow order exceeds proven depth")
        orders.append(dict(side=side, time_in_force="IOC", limit_ticks=str(limit), lots=str(lots),
                           state="filled", base_atoms=economics.ratio(fill.base_atoms),
                           quote_atoms=economics.ratio(fill.quote_atoms),
                           fills=[dict(ticks=str(tick), lots=str(count)) for tick, count in fill.fills],
                           rules_version=str(leg.rules.version),
                           book_sequence=str(book["sequence"]), book_visible_at_ns=str(book["visible_at_ns"])))
    return orders
