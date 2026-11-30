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

    The package owns admission, evaluation, cycle, next_intent_sequence and
    their checkpoint state. on_event handles market and existing-cycle events.
    opening_opportunity(event, funds) returns an OpeningOpportunity for an entry
    trigger or None. Maker opportunities provide a function returning the
    current Market and certified quotes for the selected option.
    """

    def on_event_with_route_funds(self, event, funds):
        if funds.cursor != event.sequence:
            raise b.Rejected("route_funds_cursor")
        selection = self.admission
        if selection.pending is not None:
            sequence = self.cycle.plan.first_sequence
            receipt = funds.opening_receipt(sequence)
            if receipt.status == "unknown":
                return ()
            selection.reply(selection.pending.identity, receipt.status, cursor=receipt.cursor,
                            fact_ref=f"opening:{sequence}:{receipt.cursor}", clean=receipt.status == "rejected")
            if receipt.status == "rejected":
                self.cycle = None

        outputs = self.on_event(event)
        if outputs or self.cycle is not None or event.sequence <= selection.after_cursor:
            return outputs
        opportunity = self.opening_opportunity(event, funds)
        if opportunity is None:
            return ()
        return self.open_funded(event, funds, opportunity)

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
        request = decision.request
        if request is None:
            return ()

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
        self.cycle = cycle
        self.next_intent_sequence = cycle.next_sequence
        return outputs
