"""Map a retained public observation to the Writer's sealed shadow run."""
from fractions import Fraction
from math import ceil

from opportunity_scanner.approved_evaluation import pair_mode


def resolve(event, target, selection):
    payload = event["payload"]
    row = payload["candidate"]
    if pair_mode(row) != "taker_taker":
        raise ValueError("ShadowGatewayRequiresDualIoc")
    captures = payload.get("leg_evidence")
    if not captures or len(captures) != 2 or not all(captures):
        raise ValueError("ShadowObservationEvidenceMissing")
    legs = []
    for index, (leg, capture) in enumerate(zip(row["legs"], captures), 1):
        prefix = f"观察腿 {index}"
        if (leg["requested_environment"], leg["actual_environment"], leg["market_input_kind"]) != (
                "production", "production", "venue_public"):
            raise ValueError(f"{prefix}：需要生产公共行情")
        basis = capture["asset_basis"]
        if basis["rules_version"] != leg.get("rules_version"):
            raise ValueError(f"{prefix}：观察规则版本不一致")
        venue = int(leg["venue"])
        bindings = [basis["bindings"].get(unit) for unit in ("base", "quote", "settlement")]
        if not all(binding and binding["source_kind"] == "venue_economic_fields" and
                   binding["environment"] == "production" and int(binding["venue"]) == venue
                   for binding in bindings):
            raise ValueError(f"{prefix}：缺少正式资产定义")
        base, quote, settlement = bindings
        if quote["asset"] != settlement["asset"]:
            raise ValueError(f"{prefix}：影子 Gateway 要求计价和结算资产一致")
        book = next((book for book in target["books"] if book["venue"] == venue
                     and book["symbol"] == basis["symbol"]), None)
        if book is None:
            raise ValueError(f"{prefix}：品种不在仿真部署的公共盘口范围内")
        lot = Fraction(basis["base_units_per_lot"])
        minimum_lots = ceil(Fraction(basis["minimum_size"]) / Fraction(basis["lot_wire"]))
        if (Fraction(basis["tick"]), lot, minimum_lots) != (
                Fraction(book["tick"]), Fraction(book["lot"]), int(book["minimum_lots"])):
            raise ValueError(f"{prefix}：价格档、每手敞口或最小手数不同")
        instrument = str(book["instrument"])
        accounts = [account for account in target["accounts"] if account["venue"] == venue
                    and str(account["settlement_asset"]) == settlement["asset"]
                    and any(str(rule["instrument"]) == instrument and rule["version"] == book["version"]
                            for rule in account["rules"])]
        if len(accounts) != 1:
            raise ValueError(f"{prefix}：找不到唯一的虚拟交易账户与规则")
        account, = accounts
        legs.append(dict(venue=venue, environment="simulation", instrument=instrument,
                         account=str(account["identity"]), product="isolated_linear" if leg["product"] == "linear" else leg["product"],
                         base_asset=base["asset"], settlement_asset=settlement["asset"],
                         base_scale=base["atomic_scale"], settlement_scale=settlement["atomic_scale"],
                         rules_version=book["version"]))
    return dict(operation="approve_pair", identity=selection["identity"], strategy=selection["strategy_identity"],
                portfolio=selection["portfolio_identity"], expected_version=selection["expected_core_version"],
                legs=legs, direction=row["direction"], mode=pair_mode(row),
                shadow={key: target[key] for key in ("run", "deployment", "config_version")})
