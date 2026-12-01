"""Funded StrategyHost opening for the cross-Venue strategy."""

from dataclasses import dataclass, replace

from strategies.cross_venue import arbitrage_baseline as b
from strategies.cross_venue import arbitrage_cycle as ioc
from strategies.cross_venue import arbitrage_maker as maker


@dataclass(frozen=True)
class OpeningOpportunity:
    route_identity: int
    observations: tuple
    approval: object
    signal: object
    facts: object
    max_base: object
    entry_limits: tuple
    minimum_notionals: tuple
    case_for_quantity: object
    case_until_ns: int
    occupancy_ns: int
    execution: ioc.Plan
    maker_quotes: object = None


class FundedOpening:
    """StrategyPackage callback composed with the package's market and cycle handling.

    The package owns admission, evaluation, next_intent_sequence and their
    checkpoint state. on_event handles market and existing-cycle events.
    For batch opening, the package owns a cycles mapping keyed by route identity
    and returns current candidates from opening_opportunities(event, funds).
    Single-route packages use cycle and opening_opportunity(event, funds).
    """

    cycles = None

    def apply_cycle(self, route_identity, facts, **inputs):
        """Apply lifecycle facts using the package's shared IntentSequence."""
        cycle = self.cycles[route_identity]
        previous = cycle.next_sequence
        cycle.next_sequence = self.next_intent_sequence
        action = cycle.apply(facts, **inputs)
        if action.intents:
            self.next_intent_sequence = cycle.next_sequence
        else:
            cycle.next_sequence = previous
        return action

    def on_event_with_route_funds(self, event, funds):
        if funds.cursor != event.sequence:
            raise b.Rejected("route_funds_cursor")
        selection = self.admission
        received = False
        if selection.pending is not None:
            route_identity = selection.pending.route_identity
            cycle = self.cycle if self.cycles is None else self.cycles[route_identity]
            sequence = cycle.plan.first_sequence
            receipt = funds.opening_receipt(sequence)
            if receipt.status == "unknown":
                return () if self.cycles is None else self.on_event(event)
            selection.reply(selection.pending.identity, receipt.status, cursor=receipt.cursor,
                            fact_ref=f"opening:{sequence}:{receipt.cursor}", clean=receipt.status == "rejected",
                            recalculate_on_rejection=self.cycles is not None)
            received = True
            if receipt.status == "rejected":
                if self.cycles is None:
                    self.cycle = None
                else:
                    del self.cycles[route_identity]

        outputs = self.on_event(event)
        if outputs:
            return outputs
        if self.cycles is not None:
            return self._open_funded_batch(event, funds, self.opening_opportunities(event, funds), received=received)
        if self.cycle is not None or event.sequence <= selection.after_cursor:
            return outputs
        opportunity = self.opening_opportunity(event, funds)
        if opportunity is None:
            return ()
        return self.open_funded(event, funds, opportunity)

    def _open_funded_batch(self, event, funds, opportunities, *, received):
        selection = self.admission
        candidates = sorted(opportunities, key=lambda opportunity: opportunity.route_identity)
        if not candidates:
            return ()
        facts = candidates[0].facts
        if event.sequence != funds.cursor or event.sequence != facts.cursor:
            raise b.Rejected("route_funds_cursor")
        routes, observations, approvals, signals, options = {}, {}, [], {}, []
        for opportunity in candidates:
            if opportunity.facts != facts:
                raise b.Rejected("batch_facts")
            for observation in opportunity.observations:
                if observations.setdefault(observation.identity, observation) != observation:
                    raise b.Rejected("batch_observation")
        books = tuple(observations.values())
        self.evaluation.remember_observations(books)
        for opportunity in candidates:
            route = opportunity.route_identity
            if route in self.cycles:
                continue
            build_option = self.evaluation.funded_option_builder(selection, funds, route, opportunity.observations,
                opportunity.approval, facts, entry_limits=opportunity.entry_limits,
                minimum_notionals=opportunity.minimum_notionals, case_for_quantity=opportunity.case_for_quantity,
                case_until_ns=opportunity.case_until_ns, occupancy_ns=opportunity.occupancy_ns)
            tiers, _ = selection.route_options(funds, route, opportunity.observations, opportunity.approval,
                opportunity.signal, facts, max_base=opportunity.max_base, entry_limits=opportunity.entry_limits,
                minimum_notionals=opportunity.minimum_notionals, build_option=build_option)
            if not tiers:
                continue
            routes[route] = opportunity
            options.extend(tiers)
            approvals.append(opportunity.approval)
            signals[opportunity.signal] = None
        if not options:
            return ()
        decision = selection.propose(books, tuple(options), tuple(approvals), tuple(signals), facts,
                                     allow_receipt_cursor=received)
        if decision.request is None:
            return ()
        request = decision.request
        option = next(option for option in options if option.route_identity == request.route_identity
                      and option.lots == request.lots)
        return self._start_funded(event, routes[request.route_identity], request, option)

    def open_funded(self, event, funds, opportunity):
        selection = self.admission
        if event.sequence != funds.cursor or event.sequence != opportunity.facts.cursor:
            raise b.Rejected("route_funds_cursor")
        decision, option = self.evaluation.propose_funded_route(
            selection, funds, opportunity.route_identity, opportunity.observations,
            opportunity.approval, opportunity.signal, opportunity.facts,
            max_base=opportunity.max_base, entry_limits=opportunity.entry_limits,
            minimum_notionals=opportunity.minimum_notionals, case_for_quantity=opportunity.case_for_quantity,
            case_until_ns=opportunity.case_until_ns, occupancy_ns=opportunity.occupancy_ns)
        if decision.request is None:
            return ()
        return self._start_funded(event, opportunity, decision.request, option)

    def _start_funded(self, event, opportunity, request, option):
        selection = self.admission
        template = replace(opportunity.execution, first_sequence=self.next_intent_sequence)
        cycle_type = ioc.Cycle if request.key[2] == "taker_taker" else maker.Cycle
        cycle = cycle_type.from_sized_admission(template, request, option, fees=selection.fees)
        start = dict(cursor=event.sequence, at_ns=opportunity.facts.at_ns, fees=selection.fees)
        if isinstance(cycle, maker.Cycle):
            market, quotes = opportunity.maker_quotes(option)
            start.update(market=market, quotes=quotes)
        action = cycle.start(**start)
        if not action.intents:
            selection.withdraw_unsubmitted(request.identity)
            return ()
        outputs = action.package_outputs(fee_version=option.plan.fee_version)
        if self.cycles is None:
            self.cycle = cycle
        else:
            self.cycles[request.route_identity] = cycle
        self.next_intent_sequence = cycle.next_sequence
        return outputs
