"""Manual, persistent account/product/native-asset fee schedules (no clock TTL)."""
import copy
import json
import re
from fractions import Fraction
from functools import lru_cache
from pathlib import Path
from threading import RLock

from opportunity_scanner.scanner_config import atomic_json, _object, uint_text
from strategies.cross_venue.arbitrage_economics import FeeRule

MAX_BYTES = 2 * 1024 * 1024
SCHEMA = "manual_fee_schedules_v1"


def percent_ppm(value):
    if type(value) is not str or re.fullmatch(r"-?\d+(?:\.\d+)?", value) is None or len(value) > 64:
        raise ValueError("fee percentage must be decimal text")
    rate = Fraction(value) * 10000
    if not -1_000_000 <= rate <= 1_000_000:
        raise ValueError("fee percentage outside capacity")
    return rate


def validate(row):
    if type(row) is not dict or set(row) != {"venue", "account", "product", "fee_asset", "maker_percent", "taker_percent"}:
        raise ValueError("fee schedule fields")
    for key in ("venue", "account", "fee_asset"):
        uint_text(row[key], minimum=1)
    if row["product"] not in ("spot", "linear"):
        raise ValueError("fee schedule product")
    for key in ("maker_percent", "taker_percent"):
        percent_ppm(row[key])
    return tuple(row[k] for k in ("venue", "account", "product", "fee_asset"))


class FeeSchedules:
    def __init__(self, path):
        self.path, self.lock = Path(path), RLock()
        try:
            with self.path.open("rb") as stream:
                raw = stream.read(MAX_BYTES + 1)
        except FileNotFoundError:
            self._document = dict(schema=SCHEMA, version="0", revisions=[])
            self._current = {}
        else:
            if len(raw) > MAX_BYTES:
                raise ValueError("fee schedule capacity")
            self._document, self._current = self._decode(raw)

    @staticmethod
    @lru_cache(maxsize=1)
    def _decode(raw):
        # Each reader opens the file independently. Only byte-identical
        # contents share validation, and save copies before editing.
        doc = json.loads(raw, object_pairs_hook=_object)
        if type(doc) is not dict or set(doc) != {"schema", "version", "revisions"} or doc["schema"] != SCHEMA:
            raise ValueError("fee schedule schema")
        if type(doc["revisions"]) is not list or uint_text(doc["version"]) != len(doc["revisions"]):
            raise ValueError("fee schedule version")
        for rows in doc["revisions"]:
            FeeSchedules._validate_rows(rows)
        return doc, FeeSchedules._index_current(doc)

    @staticmethod
    def _payment(row):
        # Admission never banks on an unconfirmed rebate.
        return (int(row["fee_asset"]), max(0, percent_ppm(row["maker_percent"])),
                max(0, percent_ppm(row["taker_percent"])))

    @staticmethod
    def _index_current(doc):
        revisions = doc["revisions"]
        return {(row["venue"], row["account"], row["product"]): FeeSchedules._payment(row)
                for row in (revisions[-1] if revisions else ())}

    @staticmethod
    def _validate_rows(rows):
        if type(rows) is not list or len(rows) > 256:
            raise ValueError("fee schedule capacity")
        keys = [validate(row) for row in rows]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate fee schedule")
        # One payment asset per account/product; never guess between currencies.
        if len({key[:3] for key in keys}) != len(keys):
            raise ValueError("ambiguous fee asset")

    @property
    def version(self):
        with self.lock:
            return self._document["version"]

    def view(self):
        with self.lock:
            revisions = self._document["revisions"]
            return dict(version=self._document["version"], rows=copy.deepcopy(revisions[-1] if revisions else []))

    def save(self, request):
        with self.lock:
            if type(request) is not dict or set(request) != {"expected_version", "rows"}:
                raise ValueError("fee schedule request fields")
            if request["expected_version"] != self._document["version"]:
                raise ValueError("fee schedule version conflict")
            self._validate_rows(request["rows"])
            def rates(rows):
                return {validate(row): (percent_ppm(row["maker_percent"]), percent_ppm(row["taker_percent"]))
                        for row in rows}

            if rates(self.view()["rows"]) == rates(request["rows"]):
                return self.view()
            doc = copy.deepcopy(self._document)
            doc["revisions"].append(copy.deepcopy(request["rows"]))
            doc["version"] = str(len(doc["revisions"]))
            atomic_json(self.path, doc, MAX_BYTES)
            self._document = doc
            self._current = self._index_current(doc)
            return self.view()

    def rule(self, observation, *, version=None):
        with self.lock:
            version = self._document["version"] if version is None else version
            if version == "0":
                raise ValueError("fees_missing_leg:" + ":".join(map(str, observation.identity)))
            index = uint_text(version, minimum=1)
            if index > len(self._document["revisions"]):
                raise ValueError("unknown fee version")
            scope = str(observation.venue), str(observation.account), observation.kind
            if version == self._document["version"]:
                payment = self._current.get(scope)
            else:
                payment = next((self._payment(row) for row in self._document["revisions"][index-1]
                                if (row["venue"], row["account"], row["product"]) == scope), None)
            if payment is None:
                raise ValueError("fees_missing_leg:" + ":".join(map(str, observation.identity)))
            asset, maker, taker = payment
            return FeeRule(observation.rules.instrument, observation.rules.version, asset, taker, maker, 0, (1 << 127)-1)

    def require_current(self, version):
        with self.lock:
            if version != self._document["version"]:
                raise ValueError("fees_version_changed")

    def opening_snapshot(self):
        """Read one published revision set for the entire opening decision."""
        try:
            return FeeSchedules(self.path)
        except (OSError, ValueError) as error:
            raise ValueError("fees_source_unavailable") from error

    def require_opening(self, version, legs):
        if version == "0":
            raise ValueError("fees_version_missing")
        with self.lock:
            self.require_current(version)
            payments = []
            for (venue, account, instrument), product in legs:
                payment = self._current.get((str(venue), str(account), product))
                if payment is None:
                    raise ValueError(f"fees_missing_leg:{venue}:{account}:{instrument}")
                payments.append(payment)
            return tuple(payments)
