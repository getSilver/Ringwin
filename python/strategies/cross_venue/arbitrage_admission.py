"""Offline whitelist/admission contract. Core facts and replies stay authoritative."""
from dataclasses import dataclass, fields, replace
from fractions import Fraction
import json

from strategies.cross_venue import arbitrage_baseline as b
from strategies.cross_venue import arbitrage_economics as e
from strategies.cross_venue import arbitrage_evaluation as v
from strategies.cross_venue import arbitrage_probability as p
from opportunity_scanner import arbitrage_scanner as scanner
from strategies.cross_venue.arbitrage_signals import Signal, SignalPolicy

REQUIRED_REFS = ("strategy_definition", "state_schema", "portfolio", "activation", "rules",
                 "assets", "capabilities", "execution_model", "safety", "occupancy_model",
                 "grid", "monitoring", "risk", "funding", "fees", "valuation")


def _tuples(*items):
    for item in items:
        if type(item) is not tuple:
            raise b.Rejected("immutable_input")
        e.bounded(item)


def signal_scope(pair, direction):
    return b.fingerprint("signal_scope", (pair, direction))


@dataclass(frozen=True)
class Config:
    schema: int
    version: int
    valid_from_ns: int
    valid_until_ns: int
    references: tuple
    signal: SignalPolicy
    max_quantity_candidates: int
    max_batch_candidates: int
    max_recalculations: int
    recommendation_ttl_ns: int
    max_book_age_ns: int
    max_leg_skew_ns: int
    time_floor_ns: int
    batch_window_ns: int

    def __post_init__(self):
        _tuples(self.references, *self.references)
        if type(self.schema) is not int or self.schema != 1:
            raise b.Rejected("config_schema")
        b.uint(self.version, 1)
        b.uint(self.valid_from_ns)
        b.uint(self.valid_until_ns, self.valid_from_ns+1)
        refs = dict(e.bounded(self.references))
        if len(refs) != len(self.references) or set(refs) != set(REQUIRED_REFS):
            raise b.Rejected("config_references")
        for value in refs.values():
            p.validate_hash(value)
        if not isinstance(self.signal, SignalPolicy):
            raise b.Rejected("config_signal")
        for count in (self.max_quantity_candidates, self.max_batch_candidates, self.max_recalculations):
            if not 1 <= b.uint(count, 1) <= 256:
                raise b.Rejected("config_capacity")
        for value in (self.recommendation_ttl_ns, self.max_book_age_ns, self.time_floor_ns, self.batch_window_ns):
            b.uint(value, 1)
        b.uint(self.max_leg_skew_ns)

    @property
    def content_hash(self):
        signal = [(f.name, [str(e.exact(getattr(self.signal, f.name)).numerator),
                           str(e.exact(getattr(self.signal, f.name)).denominator)]
                   if f.name in ("reset", "entry") else getattr(self.signal, f.name))
                  for f in fields(self.signal)]
        return b.fingerprint("admission_config_v1", [(f.name, signal if f.name == "signal" else
            sorted(self.references) if f.name == "references" else getattr(self, f.name)) for f in fields(self)])


def load_config(payload):
    """Strict JSON boundary; rational thresholds are [numerator, denominator]."""
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise b.Rejected("duplicate_config_key")
            result[key] = value
        return result
    if type(payload) is not str or len(payload) > 65_536:
        raise b.Rejected("config_capacity")
    try:
        values = json.loads(payload, object_pairs_hook=unique)
        signal = values.pop("signal")
        for name in ("reset", "entry"):
            numerator, denominator = signal[name]
            e.integer(numerator, -e.MAX_INTEGER)
            e.integer(denominator, 1)
            signal[name] = Fraction(numerator, denominator)
        values["signal"] = SignalPolicy(**signal)
        values["references"] = tuple(tuple(x) for x in values["references"])
        return Config(**values)
    except (TypeError, KeyError, ZeroDivisionError, AttributeError) as error:
        raise b.Rejected("config_shape") from error


@dataclass(frozen=True)
class Approval:
    key: tuple
    config_hash: str
    valid_from_ns: int
    valid_until_ns: int
    enabled: bool
    activation_ref: str
    model_hash: str
    policy_version: int
    calibration_version: int
    rules_versions: tuple
    execution_hash: str
    qualification_hash: str

    def __post_init__(self):
        if type(self.key) is not tuple or len(self.key) != 4:
            raise b.Rejected("approval_scope")
        pair, direction, mode, maker = self.key
        if (type(pair) is not tuple or len(pair) != 2 or any(type(x) is not tuple or len(x) != 3 for x in pair)
                or pair[0] >= pair[1] or type(direction) is not int or direction not in (-1, 1)):
            raise b.Rejected("approval_scope")
        for leg in pair:
            for identity in leg:
                if type(identity) is not int or not 0 < identity < 1 << 128:
                    raise b.Rejected("approval_identity")
        if not ((mode == "taker_taker" and maker is None) or
                (mode == "maker_taker" and type(maker) is int and maker in (0, 1))):
            raise b.Rejected("approval_mode")
        for value in (self.config_hash, self.model_hash, self.execution_hash, self.qualification_hash):
            p.validate_hash(value)
        p.reference(self.activation_ref)
        b.uint(self.valid_from_ns)
        b.uint(self.valid_until_ns, self.valid_from_ns+1)
        _tuples(self.rules_versions)
        if type(self.enabled) is not bool or len(self.rules_versions) != 2:
            raise b.Rejected("approval_evidence")
        for version in (self.policy_version, self.calibration_version, *self.rules_versions):
            b.uint(version, 1)


@dataclass(frozen=True)
class Option:
    plan: scanner.Plan
    lots: tuple
    account_atoms: tuple
    occupancy_ns: int
    execution_hash: str
    entry_limits: tuple = ()
    route_identity: int = 0
    portfolio_identity: int = 0

    def __post_init__(self):
        _tuples(self.lots, self.account_atoms, *self.account_atoms)
        if not isinstance(self.plan, scanner.Plan) or len(e.bounded(self.lots)) != 2:
            raise b.Rejected("quantity_plan")
        for lots in self.lots:
            e.integer(lots, 1)
        b.uint(self.occupancy_ns, 1)
        p.validate_hash(self.execution_hash)
        requirements = dict(e.bounded(self.account_atoms))
        if (len(requirements) != 2 or len(self.account_atoms) != 2
                or set(requirements) != {x[1] for x in self.plan.pair}):
            raise b.Rejected("quantity_accounts")
        for atoms in requirements.values():
            e.integer(atoms, 1)
        if e.integer(sum(requirements.values())) != self.plan.occupied_atoms:
            raise b.Rejected("quantity_capital")
        for scenario in self.plan.scenarios:
            if scenario.entry.state == "flat":
                continue
            for i, leg in enumerate(scenario.entry.legs):
                target_base = e.exact(self.lots[i]*leg.rules.base_atoms_per_lot)
                if (self.lots[i] < leg.rules.min_lots or target_base < self.plan.policy.original_base
                        or (leg.kind == "linear" and target_base != self.plan.policy.original_base)
                        or sum(t.lots for t in leg.entries) > self.lots[i]):
                    raise b.Rejected("quantity_lots")
                if any(leg.rules.notional(t.ticks, self.lots[i]) < leg.rules.min_notional_atoms for t in leg.entries):
                    raise b.Rejected("quantity_min_notional")

    @property
    def requirements(self):
        pair, policy = self.plan.pair, self.plan.policy
        account = dict(self.account_atoms)
        return (("total", self.plan.occupied_atoms),
                ("pair:"+b.fingerprint("pair", pair), self.plan.occupied_atoms),
                ("base:"+str(policy.base_asset), self.plan.occupied_atoms),
                *(("venue:"+str(x[0]), account[x[1]]) for x in pair),
                *(("account:"+str(x[1]), account[x[1]]) for x in pair))


@dataclass(frozen=True)
class Facts:
    at_ns: int
    cursor: int
    quote_asset: int
    config_hash: str
    remaining: tuple
    occupied: tuple
    opening_allowed: bool
    fact_ref: str

    def __post_init__(self):
        _tuples(self.remaining, self.occupied, *self.remaining, *self.occupied)
        b.uint(self.at_ns)
        b.uint(self.cursor, 1)
        e.integer(self.quote_asset, 1)
        p.validate_hash(self.config_hash)
        p.reference(self.fact_ref)
        remaining = dict(e.bounded(self.remaining))
        if len(remaining) != len(self.remaining) or type(self.opening_allowed) is not bool:
            raise b.Rejected("funds_evidence")
        for key, atoms in remaining.items():
            p.reference(key)
            e.integer(atoms)
        e.bounded(self.occupied)
        for account, instrument in self.occupied:
            e.integer(account, 1)
            e.integer(instrument, 1)


@dataclass(frozen=True)
class Request:
    identity: str
    scope: str
    key: tuple
    lots: tuple
    plan_atoms: int
    target_atoms: int
    config_hash: str
    cursor: int
    fact_ref: str
    scenario_digest: str
    estimator_digest: str
    valid_until_ns: int
    score: Fraction
    entry_limits: tuple = ()
    route_identity: int = 0
    portfolio_identity: int = 0


@dataclass(frozen=True)
class Decision:
    request: object = None
    query_identity: object = None
    rejections: tuple = ()


def _fill_prefix(fills, lots):
    for ticks, available in fills:
        if lots == 0:
            break
        take = min(lots, available)
        yield ticks, take
        lots -= take


def _quantity_tiers(route, legs, entry_limits, minimum_notionals, max_base, capacity, fees, at_ns, max_age_ns,
                    *, direction=None):
    """Yield paired order lots and the entry fills used to build each scenario set."""
    first, second = (Fraction(o.rules.base_atoms_per_lot) for o in legs)
    ratio = second / first
    steps = ratio.numerator, ratio.denominator
    unit = first * steps[0]
    if not e.compatible_exposure(legs[0].rules, legs[1].rules):
        raise b.Rejected("route_quantity_units")
    if route is not None:
        a, z = route.legs
        if (Fraction(a.quantity_numerator, a.quantity_denominator) * steps[0]
                != Fraction(z.quantity_numerator, z.quantity_denominator) * steps[1]):
            raise b.Rejected("route_quantity_units")
        direction = route.direction
    mode = route.mode if route is not None else "taker_taker"
    buy = 0 if direction == 1 else 1
    fee = fees[buy]
    base_rate = Fraction(0)
    if legs[buy].kind == "spot" and fee and fee.fee_asset == legs[buy].rules.base_asset:
        role = "maker_first" if buy == 0 else "maker_second"
        base_rate = Fraction(fee.maker_ppm if mode == role else fee.taker_ppm, 1_000_000)
    if base_rate:
        if base_rate >= 1:
            return
        unit = legs[1-buy].rules.base_atoms_per_lot
        steps = (1, 1)
    low, high = 1, min(int(e.positive(max_base) // unit), *((2**63-1)//step for step in steps))
    depth = []
    def spot_net(lots):
        atom_size = legs[buy].rules.base_atoms_per_lot
        return sum(n * atom_size - e.ceil_atoms(n * atom_size * base_rate)
                   for _, n in _fill_prefix(depth[buy], lots))
    for index, (o, step, limit, fee) in enumerate(zip(legs, steps, entry_limits, fees)):
        rule = o.rules
        leg = route.legs[index] if route is not None else None
        if leg is not None and (leg.rules_version, leg.base_asset, leg.settlement_asset) != (
                rule.version, rule.base_asset, rule.settlement[0] if rule.settlement else rule.quote_asset):
            raise b.Rejected("route_rules")
        if not o.continuous or not rule.valid_from_ns <= at_ns < rule.valid_until_ns:
            return
        side = "buy" if index == buy else "sell"
        maker = mode == ("maker_first" if index == 0 else "maker_second")
        book = o.depth
        if not 0 <= at_ns - book["visible_at_ns"] < max_age_ns:
            return
        min_notional = max(rule.min_notional_atoms, minimum_notionals[index])
        minimum = max(rule.min_lots, e.ceil_atoms(Fraction(min_notional, rule.notional(limit, 1))))
        maximum = high * step
        net_spot = index == buy and bool(base_rate)
        if net_spot:
            # Each of the eight published levels can round its fee up by one atom.
            maximum = min(2**63-1, e.ceil_atoms((high*unit+8) / ((1-base_rate)*rule.base_atoms_per_lot)))
        if maximum < minimum:
            return
        if maker:
            opposite = book["asks" if side == "buy" else "bids"][0][0]
            if (limit >= opposite if side == "buy" else limit <= opposite):
                return
            fills = ((limit, maximum),)
        else:
            sweep = e.sweep(book, rule, side, maximum, limit, now_ns=at_ns, max_age_ns=max_age_ns)
            fills = sweep.fills
            maximum = sweep.filled_lots
        depth.append(fills)
        charge = None if fee is None else (fee.fee_asset, fee.maker_ppm if maker else fee.taker_ppm)
        # At a fixed protected price the required cash is monotone. Reducing
        # margin exemptions can only disappear as lots increase.
        bottom = maximum
        if leg is not None:
            bottom, top = 0, maximum
            while bottom < top:
                middle = (bottom + top + 1) // 2
                if leg.affords_at(middle, side, limit, charge):
                    bottom = middle
                else:
                    top = middle - 1
        if bottom < minimum:
            return
        if net_spot:
            spot_min, spot_max = minimum, bottom
            low = max(low, e.ceil_atoms(spot_net(minimum)/unit))
            high = min(high, int(spot_net(bottom)//unit))
        else:
            low = max(low, (minimum+step-1)//step)
            high = min(high, bottom//step)
        if high < low:
            return
    candidates = {high}
    if capacity > 1:
        candidates.add(low)
    breaks = set()
    for index, (step, fills) in enumerate(zip(steps, depth)):
        cumulative = 0
        for _, lots in fills:
            cumulative += lots
            breaks.add(int(spot_net(cumulative)//unit) if index == buy and base_rate else cumulative // step)
    for count in sorted(breaks, reverse=True):
        if len(candidates) == capacity:
            break
        if low < count < high:
            candidates.add(count)
    count = high // 2
    while len(candidates) < capacity and count > low:
        candidates.add(count)
        count //= 2
    for count in sorted(candidates, reverse=True):
        lots = [count * step for step in steps]
        if base_rate:
            left, right = spot_min, spot_max
            while left < right:
                mid = (left+right)//2
                if spot_net(mid) < count*unit:
                    left = mid+1
                else:
                    right = mid
            if spot_net(left) != count*unit:
                continue
            lots[buy] = left
        yield count * unit, tuple(lots), tuple(tuple(_fill_prefix(f, n)) for f, n in zip(depth, lots))


def trial_ioc(legs, fees, *, direction, max_quote_atoms, minimum_edge_bp,
              at_ns, max_age_ns, max_skew_ns, route=None):
    """Price a two-leg IOC from visible depth, using committed funds when supplied."""
    buy = 0 if direction == 1 else 1
    sell = 1 - buy
    buy_rules, sell_rules = legs[buy].rules, legs[sell].rules
    if (legs[sell].kind == "spot" or buy_rules.quote_asset != sell_rules.quote_asset
            or not e.compatible_quotes(buy_rules, sell_rules)):
        raise b.Rejected("trial_unsupported_pair")
    if any(not leg.continuous or leg.book is None for leg in legs):
        raise b.Rejected("trial_book_missing")
    books = tuple(leg.depth for leg in legs)
    if abs(books[0]["visible_at_ns"] - books[1]["visible_at_ns"]) > max_skew_ns:
        raise b.Rejected("data_skew")
    levels = tuple(book["asks" if index == buy else "bids"] for index, book in enumerate(books))
    if not all(levels):
        raise b.Rejected("trial_book_missing")
    limits = tuple(side[0][0] for side in levels)
    buy_price = limits[buy] * buy_rules.tick_quote_atoms_per_base_atom
    max_base = max_quote_atoms / buy_price
    reason = "trial_insufficient_depth_or_funds"
    for _, lots, fills in _quantity_tiers(route, legs, limits, (0, 0), max_base, 4, fees, at_ns, max_age_ns,
                                          direction=direction):
        notionals = tuple(sum(leg.rules.notional(price, count) for price, count in levels)
                          for leg, levels in zip(legs, fills))
        costs = 0
        for index, (leg, fee, levels) in enumerate(zip(legs, fees, fills)):
            rules = leg.rules
            if index == buy and leg.kind == "spot" and fee.fee_asset == rules.base_asset:
                continue  # The quantity tier already paid the fee by buying extra spot lots.
            for price, count in levels:
                fee_budget = None
                if fee.fee_asset == (rules.settlement[0] if rules.settlement else rules.quote_asset):
                    fee_budget = (route.legs[index].available_atoms if route is not None else
                                  e.ceil_atoms(max_quote_atoms * rules.settlement_factor))
                charge = e.estimate_fee(rules, fee, ticks=price, lots=count, role="taker", now_ns=at_ns,
                                        quote_atoms_per_fee_atom=rules.fee_valuation(fee.fee_asset, price, None),
                                        available_fee_atoms=fee_budget)
                costs += charge.quote_atoms
        edge = e.edge_bp(notionals[sell] - notionals[buy] - costs, notionals[buy])
        if notionals[buy] <= max_quote_atoms and edge >= minimum_edge_bp:
            return tuple(zip(lots, limits)), edge
        reason = "trial_entry_edge"
    raise b.Rejected(reason)


class Admission:
    """One bounded deterministic batch; a new instance starts the next batch.

    propose returns a recommendation, never an OrderIntent or core reservation.
    After each response the caller must supply a newer complete core projection.
    """
    def __init__(self, config, *, fees=None):
        if not isinstance(config, Config):
            raise b.Rejected("admission_config")
        self.config = config
        self.fees = fees
        self.pending = None
        self.pending_signal = None
        self.rounds = 0
        self.after_cursor = 0
        self.last_time_ns = 0
        self.started_at_ns = None
        self.evaluated = {}
        self.reservation_revision = 0

    def propose_route(self, funds, route_identity, observations, approval, signal, facts, *,
                      max_base, entry_limits, build_option, minimum_notionals=(0, 0)):
        """Size one approved route in a formal Host's funded callback.

        build_option(base, lots, fills, fee_rules, fee_version) builds a fresh
        Option from the route's scenario model. Return None for an invalid tier.
        Fills describe full protected execution, with a hypothetical fill at
        the quoted price on the Maker leg. Queue and partial-fill scenarios
        remain inputs to the existing evaluator.
        """
        options, rejections = self.route_options(funds, route_identity, observations, approval, signal, facts,
            max_base=max_base, entry_limits=entry_limits, build_option=build_option,
            minimum_notionals=minimum_notionals)
        if rejections:
            return Decision(rejections=rejections), None
        decision = self.propose(observations, options, (approval,), (signal,), facts)
        selected = next((option for option in options if decision.request and option.lots == decision.request.lots), None)
        return decision, selected

    def route_options(self, funds, route_identity, observations, approval, signal, facts, *,
                      max_base, entry_limits, build_option, minimum_notionals=(0, 0)):
        """Build executable tiers at the current funds cursor without selecting one."""
        if funds.cursor != facts.cursor:
            raise b.Rejected("route_funds_cursor")
        route = next((route for route in funds.routes if route.identity == route_identity), None)
        if self.pending or not facts.opening_allowed or route is None or not route.opening_allowed:
            return (), ()
        pair = tuple((leg.venue, leg.account, leg.instrument) for leg in route.legs)
        maker = {"taker_taker": None, "maker_first": 0, "maker_second": 1}[route.mode]
        key = pair, route.direction, "taker_taker" if maker is None else "maker_taker", maker
        if approval.key != key:
            raise b.Rejected("route_approval")
        indexed = {o.identity: o for o in observations}
        if any(identity not in indexed for identity in pair):
            return (), ()
        legs = tuple(indexed[identity] for identity in pair)
        if tuple(o.kind for o in legs) != tuple("spot" if leg.product == "spot" else "linear" for leg in route.legs):
            raise b.Rejected("route_product")
        _tuples(entry_limits, minimum_notionals)
        if len(entry_limits) != 2 or any(not 0 < e.integer(limit, 1) < 2**63 for limit in entry_limits):
            raise b.Rejected("entry_limits")
        if len(minimum_notionals) != 2:
            raise b.Rejected("minimum_notionals")
        for minimum in minimum_notionals:
            e.integer(minimum)
        try:
            snapshot = self.fees.opening_snapshot() if self.fees is not None else None
            version = snapshot.version if snapshot is not None else None
            fees = tuple(snapshot.rule(o, version=version) for o in legs) if snapshot is not None else (None, None)
        except ValueError as error:
            signal.invalidate()
            return (), ((scanner.candidate_id(*key), str(error)),)
        cfg = self.config
        options = []
        for base, lots, fills in _quantity_tiers(route, legs, entry_limits, minimum_notionals, max_base,
                min(cfg.max_quantity_candidates, cfg.max_batch_candidates), fees, facts.at_ns, cfg.max_book_age_ns):
            try:
                option = build_option(base, lots, fills, fees, version)
            except b.Rejected:
                continue
            if option is None:
                continue
            if (option.plan.key != key or option.lots != lots or option.plan.policy.original_base != base
                    or option.plan.fee_version != version):
                raise b.Rejected("route_quantity_option")
            options.append(replace(option, entry_limits=entry_limits, route_identity=route.identity,
                                   portfolio_identity=route.portfolio))
        return tuple(options), ()

    def propose(self, observations, options, approvals, signals, facts, *, allow_receipt_cursor=False,
                _frame_evaluations=None):
        cfg = self.config
        if not isinstance(facts, Facts):
            raise b.Rejected("admission_facts")
        if self.pending:
            return Decision(query_identity=self.pending.identity)
        if (facts.cursor < self.after_cursor or (facts.cursor == self.after_cursor and not allow_receipt_cursor)
                or facts.at_ns < self.last_time_ns):
            raise b.Rejected("refresh_core_facts")
        self.last_time_ns = facts.at_ns
        if self.started_at_ns is None:
            self.started_at_ns = facts.at_ns
        if facts.at_ns-self.started_at_ns >= cfg.batch_window_ns:
            return Decision(rejections=(("batch", "batch_expired"),))
        for items in (options, approvals, signals):
            e.bounded(items)
        if (any(not isinstance(x, Option) for x in options) or
                any(not isinstance(x, Approval) for x in approvals) or
                any(not isinstance(x, Signal) for x in signals)):
            raise b.Rejected("admission_input")
        if len(options) > cfg.max_batch_candidates:
            raise b.Rejected("batch_capacity")
        by_key = {x.key: x for x in approvals}
        states = {x.scope: x for x in signals}
        if len(by_key) != len(approvals) or len(states) != len(signals):
            raise b.Rejected("duplicate_admission_scope")
        unresolved = sorted(x.pending for x in signals if x.pending is not None)
        if unresolved:
            return Decision(query_identity=unresolved[0])
        if (facts.config_hash != cfg.content_hash or not cfg.valid_from_ns <= facts.at_ns < cfg.valid_until_ns
                or not facts.opening_allowed):
            for state in signals:
                state.invalidate()
            return Decision(rejections=(("batch", "config_or_permission"),))
        if self.rounds >= cfg.max_recalculations:
            return Decision(rejections=(("batch", "recalculation_capacity"),))
        self.rounds += 1
        try:
            fees = self.fees.opening_snapshot() if self.fees is not None else None
        except ValueError as error:
            for state in signals:
                state.invalidate()
            return Decision(rejections=(("batch", str(error)),))
        approved, rejected, seen = [], [], set()
        for option in options:
            plan = option.plan
            quantity = plan.key, e.exact(plan.policy.original_base)
            if quantity in seen:
                raise b.Rejected("duplicate_quantity")
            seen.add(quantity)
            grant = by_key.get(plan.key)
            state = states.get(signal_scope(plan.pair, plan.policy.direction))
            reason = ""
            try:
                plan.require_fees(fees)
            except ValueError as error:
                rejected.append((scanner.candidate_id(*plan.key), str(error)))
                continue
            if (grant is None or not grant.enabled or grant.config_hash != cfg.content_hash
                    or not grant.valid_from_ns <= facts.at_ns < grant.valid_until_ns):
                reason = "not_approved"
            elif (grant.model_hash != plan.policy.model_hash or grant.policy_version != plan.policy.version
                    or grant.calibration_version != plan.calibration.version or grant.execution_hash != option.execution_hash
                    or grant.rules_versions != tuple(next((x.rules.version for x in observations
                        if x.identity == leg), None) for leg in plan.pair)):
                reason = "approval_version"
            elif state is None or state.policy != cfg.signal:
                reason = "signal_policy"
            elif (state.activation_ref != grant.activation_ref or
                    (state.trigger_ns is not None and state.trigger_ns < grant.valid_from_ns)):
                reason = "signal_activation"
            elif facts.quote_asset != plan.policy.quote_asset:
                reason = "quote_asset"
            if reason:
                rejected.append((scanner.candidate_id(*plan.key), reason))
            else:
                approved.append(option)
        allowed_scopes = {signal_scope(x.plan.pair, x.plan.policy.direction) for x in approved}
        for state in signals:
            if state.scope not in allowed_scopes:
                state.invalidate()
        # Count once per signal, shared by quantities, modes and maker legs.
        eligible = set()
        for scope in sorted(allowed_scopes):
            state = states[scope]
            progress = scope, state.opportunity
            if (state.last_at_ns is not None and facts.at_ns-state.last_at_ns < cfg.max_book_age_ns
                    and state.evaluate(facts.at_ns, within_batch=
                        self.evaluated.get(progress, self.reservation_revision) < self.reservation_revision)):
                eligible.add(scope)
                self.evaluated[progress] = self.reservation_revision
        for scope in allowed_scopes-eligible:
            rejected.append((scope, "signal_not_ready"))
        per_key = {}
        remaining = dict(facts.remaining)
        for option in approved:
            plan = option.plan
            scope = signal_scope(plan.pair, plan.policy.direction)
            if scope not in eligible:
                continue
            per_key.setdefault(plan.key, []).append(option)
        qualified = []
        for choices in per_key.values():
            if len(choices) > cfg.max_quantity_candidates:
                raise b.Rejected("quantity_capacity")
            evaluated = []
            decoded_books = v._DecodedBooks() if len(choices) > 1 else None
            for option in choices:
                plan = option.plan
                if any((x[1], x[2]) in facts.occupied for x in plan.pair):
                    rejected.append((plan.policy.scope, "instrument_occupied"))
                    continue
                needed = dict(option.requirements)
                if not needed.keys() <= remaining.keys() or any(needed[k] > remaining[k] for k in needed):
                    rejected.append((plan.policy.scope, "funds_or_concentration"))
                    continue
                books = tuple(observation for observation in observations if observation.identity in plan.pair)
                evaluation = scanner.evaluate_plan(plan, books, at_ns=facts.at_ns,
                    max_age_ns=cfg.max_book_age_ns, max_skew_ns=cfg.max_leg_skew_ns,
                    _frame_evaluations=_frame_evaluations, _decoded_books=decoded_books)
                if not evaluation.qualified:
                    rejected.append((plan.policy.scope, evaluation.reason))
                    continue
                evaluated.append((option, evaluation))
            if evaluated:
                option, evaluation = min(evaluated, key=lambda x: (
                    *x[0].plan.quantity_rank(x[1].outcome.plan_atoms), x[0].lots))
                score = e.exact(Fraction(evaluation.outcome.plan_atoms, e.integer(option.plan.occupied_atoms*
                    max(option.occupancy_ns, cfg.time_floor_ns), 1)))
                qualified.append((option, evaluation, score))
        if not qualified:
            return Decision(rejections=tuple(sorted(rejected)))
        option, evaluation, score = min(qualified, key=lambda x: (-x[2], x[0].plan.policy.scope))
        plan = option.plan
        outcome = evaluation.outcome
        scope = signal_scope(plan.pair, plan.policy.direction)
        state = states[scope]
        scope_binding = (option.route_identity, option.portfolio_identity, option.entry_limits) if option.route_identity else ()
        identity = b.fingerprint("admission_request", (state.opportunity, state.evaluations_used,
            cfg.content_hash, facts.cursor, plan.policy.scope, option.lots, *scope_binding))
        until = min(state.deadline_ns, b.uint(facts.at_ns+cfg.recommendation_ttl_ns),
                    evaluation.valid_until_ns, by_key[plan.key].valid_until_ns, cfg.valid_until_ns)
        request = Request(identity, scope, plan.key, option.lots, outcome.plan_atoms, outcome.entry_target_atoms,
            cfg.content_hash, facts.cursor, facts.fact_ref, outcome.scenario_digest, outcome.estimator_digest, until, score,
            option.entry_limits, option.route_identity, option.portfolio_identity)
        self.pending, self.pending_signal = request, state
        state.pending = identity
        return Decision(request=request, rejections=tuple(sorted(rejected)))

    def reply(self, identity, status, *, cursor, fact_ref, clean=False, recalculate_on_rejection=False):
        b.uint(cursor, 1)
        p.reference(fact_ref)
        if self.pending is None or identity != self.pending.identity or cursor < self.pending.cursor:
            raise b.Rejected("reservation_identity")
        if status == "unknown":
            return
        if status not in ("reserved", "rejected") or (status == "rejected" and clean is not True):
            raise b.Rejected("reservation_evidence")
        state = self.pending_signal
        if status == "reserved":
            self.reservation_revision += 1
            state.active = identity
            state.invalidate()
        elif recalculate_on_rejection:
            # This trigger has a definitive outcome. Re-evaluate the other
            # signals immediately against the fresh funded projection.
            self.reservation_revision += 1
            state.invalidate()
        self.after_cursor = cursor
        self._clear_pending()

    def withdraw_unsubmitted(self, identity):
        """Release a recommendation whose cycle produced no opening intent."""
        if self.pending is None or self.pending.identity != identity:
            raise b.Rejected("reservation_identity")
        self._clear_pending()

    def _clear_pending(self):
        self.pending_signal.pending = None
        self.pending = self.pending_signal = None
