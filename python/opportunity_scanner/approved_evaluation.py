"""Private handoff of an evaluated candidate and its committed Writer receipt."""
import json
from pathlib import Path
import time

from opportunity_scanner.scanner_config import _object, uint_text

MAX_BYTES = 64 * 1024


def pair_mode(row):
    if row["mode"] == "taker_taker":
        return "taker_taker"
    return "maker_first" if row["maker_leg"] == 0 else "maker_second"


def evaluation_route(row):
    return [row["base_asset"], row["direction"], row["mode"], row["maker_leg"],
            [[leg[key] for key in ("venue", "account", "instrument", "requested_environment", "product", "base_asset", "settlement_asset")]
             for leg in row["legs"]]]


def read_approved_evaluation(path, *, strategy_identity, clock=time.monotonic_ns):
    """Return the current input for a historical approval, or None while it waits."""
    with Path(path).open("rb") as source:
        raw = source.read(MAX_BYTES + 1)
    if len(raw) > MAX_BYTES:
        raise ValueError("approved evaluation capacity")
    document = json.loads(raw, object_pairs_hook=_object)
    if document["schema"] not in ("approved_evaluation_v1", "approved_evaluation_v2"):
        raise ValueError("approved evaluation schema")
    selection, evaluation, receipt = (document[name] for name in ("selection", "evaluation", "receipt"))
    if document["schema"] == "approved_evaluation_v2" and receipt is None:
        return None
    binding = receipt["pair"]
    approval = uint_text(selection["identity"], minimum=1, maximum=(1 << 128) - 1)
    if (receipt["status"] != "accepted" or uint_text(receipt["identity"]) != approval
            or int(binding["identity"], 16) != approval
            or uint_text(selection["strategy_identity"]) != strategy_identity
            or len(binding["legs"]) != 2):
        raise ValueError("approved evaluation binding")
    if document["schema"] == "approved_evaluation_v2":
        now = clock()
        if evaluation is None or not int(evaluation["data_cutoff_ns"]) <= now < int(evaluation["valid_until_ns"]):
            return None
        if evaluation_route(evaluation) != document["route"]:
            raise ValueError("approved evaluation route")
        if (evaluation["id"] != document["candidate_id"] or evaluation["status"] != "evaluated"
                or binding["direction"] != evaluation["direction"] or binding["mode"] != pair_mode(evaluation)):
            raise ValueError("approved evaluation binding")
    elif (evaluation["id"] != selection["candidate_id"] or evaluation["status"] != "evaluated"
            or any(evaluation[key] != selection["evaluation"][key]
                   for key in ("scenario_digest", "data_cutoff_ns", "valid_until_ns"))
            or binding["direction"] != evaluation["direction"]
            or binding["mode"] != "taker_taker" or evaluation["mode"] != "taker_taker"):
        raise ValueError("approved evaluation binding")
    return uint_text(selection["portfolio_identity"], minimum=1), evaluation, binding
