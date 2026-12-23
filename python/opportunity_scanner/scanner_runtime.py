"""Public market transport -> native MarketFeedAdapter -> canonical depth -> scanner.

Public protocol transport is replaceable; asset bindings come from node-owned
activated-registry projection. No credentials or execution capability.
"""
from concurrent.futures import FIRST_COMPLETED, Future, ThreadPoolExecutor, wait
from dataclasses import replace
from fractions import Fraction
import hashlib
import copy
import json
import os
from pathlib import Path
import secrets
import subprocess
import threading
import time
from typing import NamedTuple, Optional
import urllib.request
from urllib.parse import urlsplit
from uuid import UUID

from strategies.cross_venue import arbitrage_economics as economics
from strategies.cross_venue import virtual_execution
from strategies.cross_venue.arbitrage_admission import trial_ioc
from strategies.cross_venue.arbitrage_fx_archive import read_fx_sample
from opportunity_scanner.arbitrage_scanner import Observation, compatible_pairs
from opportunity_scanner.scanner_console import CanonicalSource, CatalogueEntry, ScannerConsole
from opportunity_scanner.scanner_config import atomic_json, uint_text, _object
from opportunity_scanner.scanner_history import History
from opportunity_scanner.scanner_segments import CaptureSegments, CaptureStorageError
from opportunity_scanner.scanner_assets import AssetBindings
from opportunity_scanner.scanner_evaluation import EvaluationInputs, system_evaluation_clock_id as _system_evaluation_clock_id
from opportunity_scanner.scanner_stream import DepthStream, Subscription
from strategy_instance import NativeAuthority

ROOT = Path(__file__).resolve().parents[2]
MAX_FRAME = 120 * 1024
MAX_CATALOGUE = 8192
MAX_DISCOVERY_BYTES = 4 * 1024 * 1024
MAX_HL_METADATA_BYTES = 1024 * 1024
ACTIVE_BOOKS = 16
QUOTE_PRIORITY_ROUTES = ACTIVE_BOOKS // 2
DEPTH_SUBSCRIPTIONS_PER_SOURCE = 4
QUOTE_REFRESH_NS = 2_000_000_000
VENUE_CONCURRENCY = 2
SCAN_MAINTENANCE_SECONDS = .5
SCAN_PUBLICATION_NS = 1_000_000_000
DISPLAY_PAIRS = 42  # Six candidate variants per pair, below the snapshot limit.
CATALOGUE_REFRESH_NS = 30_000_000_000
CATALOGUE_TTL_NS = 90_000_000_000
METADATA_REUSE_NS = 5_000_000_000
METADATA_REFRESH_NS = 30_000_000_000
# Stable historical identities, never an admission list or a worker configuration.
OKX_LEGACY_IDENTITIES = {"BTC-USDT": 0x4f4b5800000001, "BTC-USDT-SWAP": 0x4f4b5800000002,
                         "BTC-USDC": 0x4f4b5800000003}


class MetadataScope(NamedTuple):
    source: tuple[int, str, str]
    product: str
    symbol: Optional[str]


class NativeScannerAdapter:
    """Public requests and native worker binding for one registered Venue."""

    executable = ROOT/"zig-out/bin"/("ringwin-scanner-market.exe" if os.name == "nt" else "ringwin-scanner-market")
    metadata_limit = MAX_FRAME
    channel_capacity = 256*1024
    settlement_code = None
    batch_quotes = False
    shared_metadata = False
    depth_streams = {}

    def settings(self):
        return dict(type=self.kind, label=self.label, venue=str(self.venue),
                    environments=list(self.routes), products=list(self.products))

    def validate_saved_binding(self, row, assets):
        raise NotImplementedError

    def request(self, transport, operation, environment, product, symbol=""):
        if product not in self.products or environment not in self.routes:
            raise ValueError("unsupported public market source")
        endpoint, _ = self.routes[environment]
        return self.request_public(transport, endpoint, operation, product, symbol)


class OkxScannerAdapter(NativeScannerAdapter):
    kind, label, venue = "okx", "OKX", 1
    products = ("spot", "linear")
    batch_quotes = True
    depth_streams = dict.fromkeys(("production", "demo"), "wss://ws.okx.com/ws/v5/public")
    routes = {"production": ("https://www.okx.com", "production"),
              "demo": ("https://www.okx.com", "production")}

    def request_public(self, transport, endpoint, operation, product, symbol):
        if operation == "book":
            return transport.request(endpoint + "/api/v5/market/books?instId=" + symbol + "&sz=5")
        kind = "SPOT" if product == "spot" else "SWAP"
        url = endpoint + "/api/v5/public/instruments?instType=" + kind
        if operation == "catalogue":
            return transport.request(url, max_bytes=MAX_DISCOVERY_BYTES)
        return transport.request(url + "&instId=" + symbol)

    def quotes(self, transport, endpoint, product):
        kind = "SPOT" if product == "spot" else "SWAP"
        value = json.loads(transport.request(endpoint + "/api/v5/market/tickers?instType=" + kind,
                                             max_bytes=MAX_DISCOVERY_BYTES))
        if value["code"] != "0":
            raise ValueError("OKX ticker batch rejected")
        return {row["instId"]: (row.get("bidPx"), row.get("askPx"), row.get("ts") or "")
                for row in value["data"]}

    def validate_saved_binding(self, row, assets):
        if "okx_binding" not in row:
            raise ValueError("missing discovered OKX binding")
        if not row.get("asset_associations"):
            base, quote = row["symbol"].split("-")[:2]
            if (assets[int(row["base_asset"])]["code"], assets[int(row["quote_asset"])]["code"]) != (base, quote):
                raise ValueError("OKX asset identity mismatch")
        lot = Fraction(row["lot_wire"])
        if row["product"] == "linear":
            lot *= Fraction(row["contract_value"])
        if Fraction(row["lot_base"]) != lot:
            raise ValueError("OKX quantity units mismatch")

    def worker_config(self, row, discovery):
        config = dict(contract_value=row.get("contract_value"))
        if not discovery:
            config.update(okx_binding=row["okx_binding"], okx_specification=row["specification"])
        return config

    @staticmethod
    def rule_binding(item):
        symbol = item["symbol"]
        instrument = OKX_LEGACY_IDENTITIES.get(symbol, ScannerRuntime._stable_id("okx-instrument-v1", symbol))
        version = ScannerRuntime._stable_id("okx-rules-v1", json.dumps(item, sort_keys=True, separators=(",", ":"))) & ((1<<53)-1) or 1
        return instrument, version, dict(symbol=symbol, instrument=instrument, product=item["product"],
                                         base=item["base"], quote=item["quote"])

    def discovery_row(self, runtime, setting, product, item, assets):
        if item["product"] != product:
            raise ValueError("OKX catalogue product mismatch")
        base = runtime._asset(setting, item["base"], assets)
        quote = runtime._asset(setting, item["quote"], assets)
        instrument, version, binding = self.rule_binding(item)
        lot_base = Fraction(item["lot"]) * Fraction(item["contract_value"] or "1")
        if (lot_base * 10**18).denominator != 1:
            return None
        venue = int(setting["venue"])
        key = setting["venue"] + ":" + setting["environment"]
        previous = next((r for r in runtime.bindings.values() if (r["venue"], r["environment"], r["symbol"]) ==
                         (venue, setting["environment"], item["symbol"])), None)
        observation_identity = previous["observation_identity"] if previous else str(runtime._stable_id("scanner-source-v1", key))
        return dict(venue=venue, environment=setting["environment"], symbol=item["symbol"], product=product,
            instrument=str(instrument), observation_identity=observation_identity, rules_version=version,
            base_asset=base, quote_asset=quote,
            asset_associations=runtime._associations(setting, base=item["base"], quote=item["quote"]),
            tick=item["tick"], lot_wire=item["lot"], lot_base=str(lot_base), minimum_size=item["minimum_size"], contract_value=item["contract_value"], specification=item,
            okx_binding=binding)


class HyperliquidScannerAdapter(NativeScannerAdapter):
    kind, label, venue = "hyperliquid", "Hyperliquid", 21
    products = ("linear",)
    batch_quotes = True
    depth_streams = {"production": "wss://api.hyperliquid.xyz/ws",
                     "testnet": "wss://api.hyperliquid-testnet.xyz/ws"}
    routes = {"production": ("https://api.hyperliquid.xyz", "production"),
              "testnet": ("https://api.hyperliquid-testnet.xyz", "testnet")}
    metadata_limit = MAX_HL_METADATA_BYTES
    channel_capacity = 5*1024*1024

    def request_public(self, transport, endpoint, operation, product, symbol):
        if operation == "book":
            return transport.request(endpoint + "/info", {"type": "l2Book", "coin": symbol})
        return transport.request(endpoint + "/info", {"type": "meta"}, max_bytes=self.metadata_limit)

    def quotes(self, transport, endpoint, product):
        values = json.loads(transport.request(endpoint + "/info", {"type": "allMids"}))
        return {symbol: (mid, mid, None) for symbol, mid in values.items()}

    settlement_code = "USDC"
    shared_metadata = True

    def validate_saved_binding(self, row, assets):
        binding = row["binding"]
        if not row.get("hl_discovered") or row["symbol"] != binding["coin"]:
            raise ValueError("missing discovered Hyperliquid binding")
        if not row.get("asset_associations") and (
                assets[int(row["base_asset"])]["code"] != row["symbol"]
                or assets[int(row["quote_asset"])]["code"] != row["specification"]["quote"]):
            raise ValueError("Hyperliquid asset identity mismatch")
        if (int(row["instrument"]) != binding["instrument"] or row["rules_version"] != binding["rules_version"]
                or binding["product"] != "isolated_linear"
                or Fraction(row["tick"]) != Fraction(binding["tick_atoms"], 10**binding["price_scale"])
                or Fraction(row["lot_base"]) != Fraction(binding["lot_atoms"], 10**binding["quantity_scale"])):
            raise ValueError("Hyperliquid binding units mismatch")
        if binding.get("quote_token", 0) != 0:
            raise ValueError("Hyperliquid collateral binding mismatch")
        settlement = assets.get(int(row["settlement_asset"]))
        if settlement is None or not row.get("asset_associations") and settlement["code"] != self.settlement_code:
            raise ValueError("Hyperliquid settlement asset mismatch")

    def worker_config(self, row, discovery):
        return {} if discovery else dict(binding=row["binding"])

    @staticmethod
    def rule_binding(item, environment):
        coin = item["coin"]
        instrument = ScannerRuntime._stable_id("hyperliquid-standard-perp-v1", "21:" + environment + ":" + coin)
        version = ScannerRuntime._stable_id("hyperliquid-rules-v1", json.dumps(item, sort_keys=True, separators=(",", ":"))) & ((1<<53)-1) or 1
        size = item["size_decimals"]
        tick = "0."+"0"*(5-size)+"1" if size < 6 else "1"
        lot = "0."+"0"*(size-1)+"1" if size else "1"
        binding = dict(instrument=instrument, coin=coin, product="isolated_linear", universe_index=item["universe_index"],
            size_decimals=size, rules_version=version, expected_metadata_digest=item["metadata_digest"],
            price_scale=6-size, tick_atoms=1, quantity_scale=size, lot_atoms=1)
        return instrument, version, tick, lot, binding

    def discovery_row(self, runtime, setting, product, item, assets):
        key = "21:" + setting["environment"]
        coin = item["coin"]
        # Protocol coin identity is scoped to the standard perp namespace and environment.
        base = runtime._asset(setting, coin, assets)
        quote = runtime._asset(setting, item["price_quote"], assets)
        settlement = runtime._asset(setting, "USDC", assets)
        instrument, version, tick, lot, binding = self.rule_binding(item, setting["environment"])
        return dict(venue=21, environment=setting["environment"], symbol=coin, product="linear", instrument=str(instrument),
            observation_identity=str(runtime._stable_id("scanner-source-v1", key)), rules_version=version,
            base_asset=base, quote_asset=quote, settlement_asset=settlement, tick=tick, lot_wire=lot, lot_base=lot,
            asset_associations=runtime._associations(setting, base=coin, quote=item["price_quote"], settlement="USDC"),
            specification=dict(item, product="linear", quote=item["price_quote"], settlement="USDC", collateral_token=0,
                underlying_binding=runtime.asset_bindings.resolve(21, setting["environment"], coin),
                max_significant_digits=5, integer_price_exception=True), binding=binding, hl_discovered=True)


DEFAULT_SCANNER_ADAPTERS = (OkxScannerAdapter(), HyperliquidScannerAdapter())


class BookRequestDeferred(Exception):
    """A competing public request took the paired book window."""


class PublicBookError(Exception):
    """The actual public source failed to deliver a usable book."""


class PublicTransport:
    @staticmethod
    def open_depth_stream(endpoint):
        from websockets.sync.client import connect

        return connect(endpoint, open_timeout=5, close_timeout=1, max_size=MAX_FRAME, max_queue=16)

    def __init__(self, adapters=DEFAULT_SCANNER_ADAPTERS):
        self.adapters = {adapter.venue: adapter for adapter in adapters}
        self._request_lock = threading.Lock()
        self._request_after = {}
        self._send_after = {}
        self._retry_after = {}
        self._backoff = {}
        self._paired_request = threading.local()
        self._request_slots = {}

    @staticmethod
    def _budget(endpoint):
        if endpoint in ("api.hyperliquid.xyz", "api.hyperliquid-testnet.xyz"):
            return "hyperliquid"
        return "okx" if endpoint.endswith(".okx.com") else endpoint

    def _retry_deadline(self, endpoint, budget):
        return max(self._retry_after.get(endpoint, 0), self._retry_after.get(budget, 0))

    def _request_deadline(self, sources):
        return max(max(self._request_after.get(budget, 0), self._retry_deadline(endpoint, budget))
                   for endpoint, budget in sources)

    def request_delay(self, urls):
        """Seconds until all sources can make a request, using the transport clock."""
        with self._request_lock:
            return max(0, self._request_deadline(self._sources(urls)) - time.monotonic())

    def backing_off(self, urls):
        with self._request_lock:
            now = time.monotonic()
            return any(now < self._retry_deadline(endpoint, budget) for endpoint, budget in self._sources(urls))

    def _sources(self, urls):
        endpoints = (urlsplit(url).netloc for url in urls)
        return tuple((endpoint, self._budget(endpoint)) for endpoint in endpoints)

    @staticmethod
    def _spacing(budget, *, light):
        if budget != "hyperliquid":
            return .10
        return .12 if light else 1.20

    def paired_book_admission(self, urls):
        sources = self._sources(urls)
        start_at = None

        def admit():
            nonlocal start_at
            with self._request_lock:
                if start_at is None:
                    now = time.monotonic()
                    earliest = max(now, self._request_deadline(sources))
                    # A second book batch can use the next book interval. Yield
                    # to metadata spacing and Retry-After in the next scan step.
                    backing_off = any(now < self._retry_deadline(endpoint, budget)
                                      for endpoint, budget in sources)
                    if backing_off or earliest > now + .12:
                        start_at = -1
                    else:
                        start_at = earliest
                        for _, budget in sources:
                            spacing = self._spacing(budget, light=True)
                            self._request_after[budget] = start_at + spacing
            if start_at < 0:
                raise BookRequestDeferred
            delay = start_at - time.monotonic()
            if delay > 0:
                time.sleep(delay)
            with self._request_lock:
                now = time.monotonic()
                if any(now < self._retry_deadline(endpoint, budget) for endpoint, budget in sources):
                    raise BookRequestDeferred

        return admit

    def paired_book(self, binding, admit):
        self._paired_request.admit = admit
        try:
            return self.book(binding)
        finally:
            del self._paired_request.admit

    def request(self, url, body=None, *, max_bytes=MAX_FRAME):
        endpoint = urlsplit(url).netloc
        budget = self._budget(endpoint)
        with self._request_lock:
            if budget not in self._request_slots:
                self._request_slots[budget] = threading.BoundedSemaphore(VENUE_CONCURRENCY)
            slots = self._request_slots[budget]
        with slots:
            return self._request(url, body, max_bytes, endpoint, budget)

    def _request(self, url, body, max_bytes, endpoint, budget):
        data = None if body is None else json.dumps(body, separators=(",", ":")).encode()
        request = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
        # urllib's default client signature is rejected by the OKX public gateway.
        opener = urllib.request.build_opener()
        opener.addheaders = []
        admit = getattr(self._paired_request, "admit", None)
        if admit is not None:
            admit()
        light = body and body.get("type") in ("l2Book", "allMids")
        spacing = self._spacing(budget, light=light)
        while True:
            with self._request_lock:
                now = time.monotonic()
                if now < self._retry_deadline(endpoint, budget):
                    if admit is not None:
                        raise BookRequestDeferred
                    raise OSError("public source temporarily backing off")
                # A paired leg skips its reservation, but still spaces its actual send.
                deadline = self._send_after if admit is not None else self._request_after
                delay = deadline.get(budget, 0) - now
                if delay <= 0:
                    self._send_after[budget] = now + spacing
                    self._request_after[budget] = max(self._request_after.get(budget, 0), now + spacing)
                    break
            time.sleep(delay)
        try:
            with opener.open(request, timeout=3) as response:
                payload = response.read(max_bytes + 1)
        except OSError as error:
            with self._request_lock:
                retry_key = budget if getattr(error, "code", None) == 429 else endpoint
                delay = min(30, 2 * self._backoff.get(retry_key, .25))
                retry = getattr(error, "headers", None)
                seconds = retry.get("Retry-After", "") if retry else ""
                if len(seconds) <= 6 and seconds.isdecimal():
                    delay = max(delay, min(300, int(seconds)))
                self._backoff[retry_key] = min(delay, 30)
                self._retry_after[retry_key] = max(self._retry_after.get(retry_key, 0), time.monotonic() + delay)
            raise
        with self._request_lock:
            for key in (endpoint, budget):
                if time.monotonic() >= self._retry_after.get(key, 0):
                    self._backoff.pop(key, None)
        if len(payload) > max_bytes:
            raise ValueError("public transport capacity exceeded")
        return payload.decode("utf-8")

    def quote_batch(self, source):
        venue, endpoint, product = source
        return self.adapters[venue].quotes(self, endpoint, product)

    def catalogue(self, setting, product):
        return self.adapters[int(setting["venue"])].request(self, "catalogue", setting["environment"], product)

    def metadata(self, binding):
        return self.adapters[binding["venue"]].request(self, "metadata", binding["environment"], binding["product"], binding["symbol"])

    def book(self, binding):
        return self.adapters[binding["venue"]].request(self, "book", binding["environment"], binding["product"], binding["symbol"])


class ScannerRuntime:
    def __init__(self, directory, *, transport=None, clock=time.monotonic_ns,
                 utc_clock=time.time_ns, automatic=True, asset_provider=None, adapters=DEFAULT_SCANNER_ADAPTERS,
                 evaluation_clock_id=None, depth_subscriptions_per_source=DEPTH_SUBSCRIPTIONS_PER_SOURCE,
                 shadow_enabled=False):
        if type(depth_subscriptions_per_source) is not int or depth_subscriptions_per_source < 0:
            raise ValueError("depth subscription limit must be a nonnegative integer")
        self.depth_subscriptions_per_source = depth_subscriptions_per_source
        self.shadow_enabled = shadow_enabled
        configuration = dict(schema=1, assets=[], bindings=[])
        bindings = []
        self.directory = Path(directory).resolve()
        self.directory.mkdir(parents=True, exist_ok=True)
        adapters = tuple(adapters)
        self.adapters = {adapter.venue: adapter for adapter in adapters}
        if len(self.adapters) != len(adapters) or len({adapter.kind for adapter in adapters}) != len(adapters):
            raise ValueError("duplicate scanner adapter")
        self.segments = CaptureSegments(self.directory, self.adapters)
        self.clock, self.utc_clock, self.transport = clock, utc_clock, transport or PublicTransport(adapters)
        self.asset_provider = asset_provider or (lambda: dict(schema=1, bindings=[]))
        self.asset_bindings = AssetBindings(dict(schema=1, bindings=[]))
        self.asset_binding_digest = None
        from opportunity_scanner.fee_schedules import FeeSchedules
        self.fees = FeeSchedules(self.directory/"manual-fees.json")
        trial_path = self.directory/"scanner-trial.json"
        self.trial = json.loads(trial_path.read_bytes()) if trial_path.is_file() else None
        if self.trial is not None:
            if set(self.trial) != {"max_quote", "minimum_edge_bp"}:
                raise ValueError("scanner trial requires max_quote and minimum_edge_bp")
            economics.integer(self.trial["max_quote"], 1)
            economics.integer(self.trial["minimum_edge_bp"])
        clock_id = evaluation_clock_id
        if clock_id is None and clock is time.monotonic_ns:
            clock_id = _system_evaluation_clock_id()
        self.evaluation = EvaluationInputs(self.directory/"scanner-evaluation.json", clock_id or secrets.token_hex(16),
            fees=self.fees, synthetic=getattr(self.transport, "input_kind", "venue_public") == "synthetic_protocol_fixture")
        self.lock = threading.RLock()
        self.poll_lock = threading.Lock()
        self.bindings, entries = {}, []
        self.discovery_status, self.discovery_threads = {}, []
        self.discovery_lock = threading.Lock()
        self.discovery_settings, self.next_discovery, self.discovery_success = {}, {}, {}
        self.discovery_inflight, self.source_generations = {}, {}
        self.catalogue_venue = None
        cache = self.directory / "scanner-discovery.json"
        if cache.is_file():
            if cache.stat().st_size > MAX_DISCOVERY_BYTES:
                raise ValueError("saved discovery capacity")
            saved = json.loads(cache.read_text(encoding="utf-8"), object_pairs_hook=_object)
            if saved.get("schema") != 1 or set(saved) != {"schema", "assets", "bindings", "sources"}:
                raise ValueError("saved discovery schema")
            configuration = saved
            bindings = saved["bindings"]
            self.discovery_status = saved["sources"]
            if len(bindings) > MAX_CATALOGUE:
                raise ValueError("saved discovery binding capacity")
        assets = {int(a["identity"]): a for a in configuration["assets"]}
        for row in bindings:
            venue, environment = row["venue"], row["environment"]
            adapter = self.adapters.get(venue)
            if adapter is None or environment not in adapter.routes or row["product"] not in adapter.products:
                raise ValueError("unsupported saved market source")
            self._validate_associations(row, adapter)
            if any(int(row[field]) not in assets for field in ("base_asset", "quote_asset")):
                raise ValueError("missing trusted asset definition")
            adapter.validate_saved_binding(row, assets)
            entry = self._entry(row, assets)
            if entry.identity in self.bindings:
                raise ValueError("duplicate scanner binding")
            self.bindings[entry.identity] = dict(row)
            if "okx_binding" in row or row.get("hl_discovered"):
                key = str(row["venue"]) + ":" + row["environment"]
                self.discovery_status.setdefault(key, dict(state="unloaded", error=""))
            entries.append(entry)
        self.source = CanonicalSource(entries, subscribe=self.acquire, unsubscribe=self.release, assets=configuration["assets"])
        self.source.runtime_status = self.status
        self.source.require_current_books = self._require_current_books
        self.source.replay_raw_book = self.segments.replay
        self.workers, self.observations, self.evidence, self.failures = {}, {}, {}, {}
        self.pending, self.generations, self.touched = {}, {}, {}
        self.quotes, self.quote_pending = {}, {}
        self.quote_focus = ()
        self.depth_streams, self.stream_markets = {}, {}
        self.metadata_requests = {}
        self.coverage_key = None
        self.coverage_routes, self.attempted = {}, {}
        self.skew_retried = set()
        self.paired_markets = set()
        self.diagnostic_markets = set()
        self.round_remaining = set()
        self.round_started_ns = self.round_duration_ns = None
        self.round_started_dispatch = 0
        self.completed_rounds = 0
        self.executor = ThreadPoolExecutor(max_workers=ACTIVE_BOOKS, thread_name_prefix="scanner-market")
        self.cursor = self.dispatch = 0
        wall_clock = lambda: self.utc_clock() // 1_000_000
        history = History(clock=wall_clock, event_path=self.directory/"scanner-history.sqlite3")
        self.console = ScannerConsole(self.source, history, clock=clock, wall_clock=wall_clock,
            config_path=self.directory/"scanner-config.json")
        self.console.fee_schedules = self.fees
        self.closing = threading.Event()
        self.wake = threading.Event()
        self.next_request_at = None
        self.next_publication_ns = 0
        self.thread = None
        if automatic:
            self.thread = threading.Thread(target=self._run, daemon=True, name="public-scanner-feeds")
            self.thread.start()

    @staticmethod
    def _entry(row, assets):
        base, quote = int(row["base_asset"]), int(row["quote_asset"])
        associations = row.get("asset_associations", {})
        def stable_unit(role, scale):
            binding = associations.get(role)
            if binding and binding["code"] in economics.STABLECOINS:
                return binding["code"], scale if scale is not None else binding["atomic_scale"]
            return None
        quote_unit = stable_unit("quote", assets[quote]["atomic_scale"])
        settlement_unit = stable_unit("settlement", None)
        base_binding = associations.get("base")
        registered_base = (int(base_binding["asset"]), assets[base]["atomic_scale"]) if base_binding and quote_unit else None
        settlement_id = int(row.get("settlement_asset", quote))
        settlement = ((settlement_id, *settlement_unit)
                      if settlement_id != quote and quote_unit and settlement_unit else None)
        tick, lot = Fraction(row["tick"]), Fraction(row["lot_base"])
        minimum = Fraction(row.get("minimum_size", row["lot_wire"])) / Fraction(row["lot_wire"])
        rules = economics.InstrumentRules(int(row["instrument"]), row["rules_version"], base, quote,
            tick * Fraction(10**assets[quote]["atomic_scale"], 10**assets[base]["atomic_scale"]),
            lot * 10**assets[base]["atomic_scale"], -(-minimum.numerator // minimum.denominator), 0, 0, (1<<64)-1,
            quote_unit=quote_unit, settlement=settlement, registered_base=registered_base)
        return CatalogueEntry(row["venue"], int(row["observation_identity"]), row["product"], rules, row["environment"], row.get("specification"))

    def _fx_rate(self, at_ns):
        rate = read_fx_sample(self.directory/"stablecoin-fx.json")
        if rate is not None:
            age = self.utc_clock() - rate.at_ns
            if 0 <= age < self.console.max_age_ns and age <= at_ns:
                return replace(rate, at_ns=at_ns-age, market_at_ns=rate.at_ns)
        return None

    def _setting_adapter(self, setting):
        adapter = self.adapters.get(int(setting["venue"]))
        if adapter is None or setting["type"] != adapter.kind or setting["environment"] not in adapter.routes:
            raise ValueError("unsupported discovery setting")
        return adapter

    def request_discovery(self, setting, *, refresh=False):
        self._setting_adapter(setting)
        key = setting["venue"] + ":" + setting["environment"]
        with self.lock:
            self.discovery_settings[key] = dict(setting)
            status = self.discovery_status.get(key, {})
            if key in self.discovery_inflight or (not refresh and (
                status.get("state") == "loading" or
                status.get("state") == "ready" and status.get("count", 0) > 0
            )):
                return
            generation = self.source_generations.get(key, 0)
            self.discovery_inflight[key] = generation
            self.discovery_status[key] = dict(state="loading", error="")
            thread = threading.Thread(target=self._discover_requested, args=(dict(setting), key, generation), daemon=True, name=setting["type"]+"-catalogue")
            self.discovery_threads = [t for t in self.discovery_threads if t.is_alive()]
            self.discovery_threads.append(thread)
            thread.start()

    def _discover_requested(self, setting, key, generation):
        try:
            self.discover(setting, generation=generation)
        finally:
            with self.lock:
                if self.discovery_inflight.get(key) == generation:
                    self.discovery_inflight.pop(key, None)

    def _current_setting(self, setting, generation):
        key = setting["venue"]+":"+setting["environment"]
        if self.source_generations.get(key, 0) != generation:
            return False
        store = self.console.exchange_settings
        return store is None or any((s["identity"], s["venue"], s["environment"]) ==
            (setting["identity"], setting["venue"], setting["environment"]) for s in store.view()["exchanges"])

    def settings_changed(self, before, after):
        """Caller holds the console lock; other consumers retain their workers."""
        with self.source.lock, self.lock:
            for old in before:
                if any((s["identity"], s["venue"], s["environment"]) == (old["identity"], old["venue"], old["environment"]) for s in after):
                    continue
                key = old["venue"]+":"+old["environment"]
                self.source_generations[key] = self.source_generations.get(key, 0)+1
                self.discovery_inflight.pop(key, None)
                self.discovery_settings.pop(key, None)
                self.discovery_status.pop(key, None)
                self.next_discovery.pop(key, None)
                self.discovery_success.pop(key, None)
                self._invalidate_metadata_source(int(old["venue"]), old["environment"])
            for setting in after:
                changed = not any((s["identity"], s["venue"], s["environment"]) == (setting["identity"], setting["venue"], setting["environment"]) for s in before)
                pending = setting["venue"]+":"+setting["environment"] in self.console.config.get("pending_catalogues", [])
                # A persisted ready cache cannot prove this process reconciled its scopes.
                self.request_discovery(setting, refresh=changed or pending or
                    setting["venue"]+":"+setting["environment"] not in self.discovery_success)

    def discover(self, setting, *, generation=None):
        """Replace one source snapshot and reconcile its existing consumer scopes."""
        key = setting["venue"] + ":" + setting["environment"]
        adapter = self._setting_adapter(setting)
        with self.discovery_lock:
            with self.lock:
                generation = self.source_generations.get(key, 0) if generation is None else generation
                if not self._current_setting(setting, generation):
                    return
                self.discovery_settings[key] = dict(setting)
                self.next_discovery[key] = self.clock() + CATALOGUE_REFRESH_NS
                self.discovery_status[key] = dict(state="loading", error="")
            try:
                rows, rejected, evidence = [], [], []
                try:
                    registry = AssetBindings(self.asset_provider(),
                        allow_fixture=getattr(self.transport, "input_kind", "venue_public") == "synthetic_protocol_fixture")
                except (OSError, ValueError, KeyError, TypeError) as error:
                    self._invalidate_asset_bindings(key, "core asset projection: " + str(error)[:2048])
                    self.asset_binding_digest = None
                    return
                if self.asset_binding_digest != registry.digest:
                    self._invalidate_asset_bindings(key)
                    self.asset_bindings, self.asset_binding_digest = registry, registry.digest
                assets_by_id = {a["identity"]: a for a in self.source.assets}
                venue = int(setting["venue"])
                with self.lock:
                    # Reserve a slot before waiting so sampling cannot take it.
                    self.catalogue_venue = venue
                    busy = [future for identity, (_, future, _) in self.pending.items()
                            if identity[0] == venue and not future.done()]
                    busy.extend(future for source, future in self.quote_pending.items()
                                if source[0] == venue and not future.done())
                if len(busy) == VENUE_CONCURRENCY:
                    wait(busy, return_when=FIRST_COMPLETED)
                for product in adapter.products:
                    if self.closing.is_set():
                        return
                    row = dict(venue=int(setting["venue"]), product=product, environment=setting["environment"], symbol="",
                        instrument=str(self._stable_id("scanner-catalogue-v1", key)),
                        rules_version=1, tick="1", lot_wire="1")
                    worker = self._open(None, row=row, discovery=True)
                    capture = dict(raw_path=worker[3], requested_environment=setting["environment"],
                        actual_environment=adapter.routes[setting["environment"]][1], product=product)
                    evidence.append(capture)
                    try:
                        result = self._input(worker, "discover", self.transport.catalogue(setting, product))
                        if result.get("failure"):
                            raise ValueError(result["failure"])
                        audit = self._input(worker, "audit", "")
                        capture.update(raw_sha256=result["raw_sha256"], raw_sequence=result["raw_sequence"], captures=audit["captures"])
                        self.segments.report_capture(row["venue"], row["environment"], row["instrument"])
                    finally:
                        self._close_worker(worker)
                    for result_row in result["items"]:
                        if result_row["failure"]:
                            rejected.append(dict(symbol=result_row["symbol"], reason=result_row["failure"]))
                            continue
                        item = result_row["item"]
                        binding = adapter.discovery_row(self, setting, product, item, assets_by_id)
                        if binding is None:
                            rejected.append(dict(symbol=result_row["symbol"], reason="UnsupportedDecimalUnits"))
                        else:
                            rows.append(binding)
                assets = list(assets_by_id.values())
                asset_definitions = {int(a["identity"]): a for a in assets}
                entries = [self._entry(row, asset_definitions) for row in rows]
                if len({e.identity for e in entries}) != len(entries):
                    raise ValueError("duplicate catalogue identity")
                if not entries and rejected:
                    raise ValueError("catalogue has no usable instruments: " + str(rejected[:8]))
                with self.poll_lock, self.console.lock, self.source.lock, self.lock:
                    if self.closing.is_set() or not self._current_setting(setting, generation):
                        return
                    incoming = {e.identity for e in entries}
                    source_identities = {i for i,r in self.bindings.items() if (r["venue"], r["environment"]) ==
                                         (int(setting["venue"]), setting["environment"])}
                    affected = source_identities
                    updated = {i:r for i,r in self.bindings.items() if i not in affected}
                    updated.update((entry.identity, row) for entry, row in zip(entries, rows))
                    if len(updated) > MAX_CATALOGUE:
                        raise ValueError("scanner catalogue capacity")
                    state = dict(state="ready", error="", rejected=rejected, evidence=evidence,
                                 count=len(entries), complete=True, refresh_ns=str(CATALOGUE_REFRESH_NS), ttl_ns=str(CATALOGUE_TTL_NS),
                                 asset_binding_digest=registry.digest,
                                 asset_binding_gaps=[dict(symbol=r["symbol"], codes=self._asset_codes(r, adapter), missing=[role for role, binding in r["asset_associations"].items() if binding is None])
                                     for r in rows if any(binding is None for binding in r["asset_associations"].values())])
                    sources = {k:v for k,v in self.discovery_status.items() if v["state"] == "ready"}
                    sources[key] = state
                    missing = source_identities - incoming
                    changed = missing | (incoming - source_identities) | {i for i in affected if i not in updated or self.bindings[i] != updated[i]}
                    changed_products = {rows_by_id[i]["product"] for rows_by_id in (self.bindings, updated)
                                        for i in changed if i in rows_by_id}
                    changed.update(i for i in incoming if i not in self.workers and any(
                        i in identities for identities in self.source.owners.values()))
                    # A switched scope admits its first complete directory, then resumes
                    # the saved new-instrument policy for subsequent refreshes.
                    console = self.console
                    candidate = None
                    codes = {a["identity"]:a["code"] for a in assets}
                    # Keep each source's original code when a registered Asset has aliases.
                    for old in self.bindings.values():
                        if (old["venue"], old["environment"]) == (int(setting["venue"]), setting["environment"]):
                            spec = old["specification"]
                            codes[old["base_asset"]] = spec.get("base", old["symbol"])
                            codes[old["quote_asset"]] = spec.get("quote", spec.get("price_quote"))
                    base_ids = {r["specification"].get("base", r["symbol"]):r["base_asset"] for r in rows}
                    quote_ids = {r["specification"].get("quote", r["specification"].get("price_quote")):r["quote_asset"] for r in rows}
                    def rebind(identity, identities, role):
                        if identity in identities.values():
                            return identity
                        code = codes.get(identity)
                        if code is None:
                            return identity
                        if code not in identities:
                            # A missing instrument must still retain its filter in the target namespace.
                            identities[code] = self._asset(setting, code, assets_by_id)
                        return identities[code]
                    scopes = []
                    for scope in console.config["scopes"]:
                        if (scope["venue"], scope["environment"]) == (setting["venue"], setting["environment"]):
                            scope = dict(scope,
                                include_assets=[rebind(i, base_ids, "perp") for i in scope["include_assets"]],
                                exclude_assets=[rebind(i, base_ids, "perp") for i in scope["exclude_assets"]],
                                quote_asset=rebind(scope["quote_asset"], quote_ids, "price-denomination"))
                        scopes.append(scope)
                    pending = key in console.config.get("pending_catalogues", [])
                    if pending or scopes != console.config["scopes"]:
                        candidate = dict(console.config, version=str(int(console.config["version"])+1),
                            scopes=scopes)
                        if pending:
                            candidate["registered"] = [list(map(str, i)) for i in sorted(
                                {tuple(map(int, i)) for i in console.config["registered"]} | incoming)]
                        candidate["pending_catalogues"] = [k for k in console.config.get("pending_catalogues", []) if k != key]
                        if not candidate["pending_catalogues"]:
                            candidate.pop("pending_catalogues")
                        assets = list(assets_by_id.values())
                    atomic_json(self.directory/"scanner-discovery.json", dict(schema=1, assets=assets,
                        bindings=list(updated.values()), sources=sources), MAX_DISCOVERY_BYTES)
                    if candidate is not None:
                        if console.config_store is not None:
                            console.config_store.save(candidate)
                        console.config = candidate
                    self.source.registered = {i:e for i,e in self.source.registered.items() if i not in affected}
                    self.source.register(entries)
                    self.bindings, self.source.assets = updated, assets
                    self.source.unavailable.difference_update(source_identities)
                    self.discovery_success[key] = self.clock()
                    self.discovery_status[key] = state
                    if changed_products:
                        self._invalidate_metadata_source(int(setting["venue"]), setting["environment"], changed_products)
                    self._catalogue_changed(changed)
            except (OSError, ValueError, KeyError, TypeError) as error:
                with self.poll_lock, self.console.lock, self.source.lock, self.lock:
                    if not self._current_setting(setting, generation):
                        return
                    affected = {i for i,r in self.bindings.items() if (r["venue"], r["environment"]) ==
                                (int(setting["venue"]), setting["environment"])}
                    self.source.unavailable.update(affected)
                    self._invalidate_metadata_source(int(setting["venue"]), setting["environment"])
                    self._catalogue_changed(affected, restore=False)
                    self.discovery_status[key] = dict(state="failed", error=str(error)[:2048], evidence=evidence,
                                                     rejected=rejected, complete=False)
            finally:
                with self.lock:
                    self.catalogue_venue = None
                self.wake.set()

    def _invalidate_asset_bindings(self, current_key, error=None):
        with self.poll_lock, self.console.lock, self.source.lock, self.lock:
            affected = set(self.bindings)
            self.source.unavailable.update(affected)
            self.metadata_requests.clear()
            self._catalogue_changed(affected, restore=False)
            self.discovery_success.clear()
            for key in self.discovery_status:
                if error is not None:
                    self.discovery_status[key] = dict(state="failed", error=error, complete=False)
                elif key != current_key:
                    self.discovery_status[key] = dict(state="loading", error="", complete=False)
                if error is None and key != current_key:
                    self.next_discovery[key] = 0

    def _catalogue_changed(self, changed, *, restore=True):
        # Caller serializes polling and holds console/source/runtime locks.
        for identity in changed:
            owned = any(identity in identities for identities in self.source.owners.values())
            self.release(identity)
            if restore and owned and identity in self.bindings:
                self.acquire(identity)
        console = self.console
        console.snapshot["candidates"] = [r for r in console.snapshot["candidates"]
            if not any(tuple(map(int, leg)) in changed for leg in r["pair"])]
        if console.desired == "running":
            before = set(self.source.owners.get(console.session, ()))
            selected = console._selected()
            self.source.acquire(console.session, selected)
            console.warming.intersection_update(selected)
            console.warming.update((selected - before) | (selected & changed))
            console.phase = "Warming" if console.warming or console.config.get("pending_catalogues") else "Running"

    def _refresh_catalogues(self):
        settings = (self.console.exchange_settings.view()["exchanges"] if self.console.exchange_settings is not None
                    else tuple(self.discovery_settings.values()))
        with self.console.lock, self.source.lock:
            selected = {(r["venue"], r["environment"]) for r in self.console.config["scopes"]} if self.console.desired == "running" else set()
            selected.update((str(self.bindings[i]["venue"]), self.bindings[i]["environment"])
                            for identities in self.source.owners.values() for i in identities if i in self.bindings)
        for setting in settings:
            key = setting["venue"] + ":" + setting["environment"]
            if key not in self.discovery_status or (setting["venue"], setting["environment"]) not in selected:
                continue
            if key not in self.discovery_success or self.clock() - self.discovery_success[key] >= CATALOGUE_TTL_NS:
                with self.poll_lock, self.console.lock, self.source.lock, self.lock:
                    if key not in self.discovery_success or self.clock() - self.discovery_success[key] >= CATALOGUE_TTL_NS:
                        affected = {i for i,r in self.bindings.items() if (r["venue"], r["environment"]) ==
                                    (int(setting["venue"]), setting["environment"])}
                        if not affected <= self.source.unavailable:
                            self.source.unavailable.update(affected)
                            self._invalidate_metadata_source(int(setting["venue"]), setting["environment"])
                            self._catalogue_changed(affected)
                            self.discovery_status[key].update(state="failed", error="catalogue TTL expired", complete=False)
            if self.clock() >= self.next_discovery.get(key, 0):
                self.request_discovery(setting, refresh=True)

    @staticmethod
    def _asset_codes(row, adapter):
        spec = row.get("specification", {})
        codes = dict(base=spec.get("base", row["symbol"]),
                     quote=spec.get("quote", spec.get("price_quote")))
        if adapter.settlement_code is not None:
            codes["settlement"] = adapter.settlement_code
        return codes

    def _asset_basis(self, row):
        associations = row.get("asset_associations", {})
        codes = self._asset_codes(row, self.adapters[row["venue"]])
        specification = row["specification"]
        order_limits = {name: str(Fraction(value["coefficient"], 10**value["scale"]))
                        for name in ("maximum_limit_size", "maximum_market_size", "maximum_limit_notional", "maximum_market_notional")
                        if (value := specification.get(name)) is not None}
        return dict(symbol=row["symbol"], bindings=dict(associations, settlement=associations.get("settlement", associations.get("quote"))),
                    codes=dict(codes, settlement=codes.get("settlement", codes["quote"])),
                    rules_version=str(row["rules_version"]), tick=row["tick"], lot_wire=row["lot_wire"],
                    minimum_size=row.get("minimum_size", row["lot_wire"]), base_units_per_lot=row["lot_base"],
                    base_units_per_wire_unit=row.get("contract_value") or "1", order_limits=order_limits)

    def _asset(self, setting, code, assets):
        binding = self.asset_bindings.resolve(setting["venue"], setting["environment"], code)
        if binding is None:
            identity = str(self._stable_id("scanner-source-asset-v2",
                setting["venue"]+":"+setting["environment"]+":"+code))
            label = code
        else:
            identity = str(self._stable_id("scanner-registered-asset-v1",
                setting["environment"]+":"+binding["asset"]))
            label = self.asset_bindings.label(binding)
        # Scanner quantities use independent fixed observation units, never ledger atoms.
        assets[identity] = dict(identity=identity, code=label, atomic_scale=18)
        return identity

    @classmethod
    def _validate_associations(cls, row, adapter):
        associations = row.get("asset_associations")
        if associations is None:  # Old caches must still undergo fresh discovery before use.
            return
        spec = row["specification"]
        codes = cls._asset_codes(row, adapter)
        if type(associations) is not dict or set(associations) != set(codes):
            raise ValueError("saved asset associations")
        registry = AssetBindings(dict(schema=1, bindings=[r for r in associations.values() if r is not None]), allow_fixture=True)
        for role, code in codes.items():
            binding = registry.resolve(row["venue"], row["environment"], code)
            if binding != associations[role]:
                raise ValueError("saved asset association scope")
            namespace, value = (("scanner-registered-asset-v1", row["environment"]+":"+binding["asset"])
                if binding else ("scanner-source-asset-v2", str(row["venue"])+":"+row["environment"]+":"+code))
            if row[role+"_asset"] != str(cls._stable_id(namespace, value)):
                raise ValueError("saved asset association identity")

    def _associations(self, setting, **codes):
        return {role: self.asset_bindings.resolve(setting["venue"], setting["environment"], code)
                for role, code in codes.items()}

    @staticmethod
    def _stable_id(namespace, value):
        return int.from_bytes(hashlib.sha256((namespace+"\0"+value).encode()).digest()[:15], "big") or 1

    def acquire(self, identity):
        # Source owns subscription serialization. Network work occurs outside its lock.
        with self.lock:
            if identity not in self.workers:
                self.workers[identity] = None
                self.generations[identity] = object()

    def release(self, identity):
        with self.lock:
            self.segments.forget_capture(identity[0], identity[2])
            worker = self.workers.pop(identity, None)
            generation = self.generations.pop(identity, None)
            self.touched.pop(identity, None)
            pending = self.pending.get(identity)
            if pending and pending[0] is generation:
                worker = None  # The in-flight job owns the worker until it returns.
            self.observations.pop(identity, None)
            self.evaluation.books.pop(identity, None)
            self.evidence.pop(identity, None)
            self.failures.pop(identity, None)
        if worker:
            self._close_worker(worker)

    def _close_worker(self, worker):
        process, channel, _, path = worker
        if process.poll() is None:
            process.kill()
        process.wait(timeout=5)
        channel.pipes.close()
        self.segments.retire(path)

    def _open(self, identity, *, row=None, discovery=False):
        row = self.bindings[identity] if row is None else row
        session = secrets.randbelow((1<<53)-1)+1
        self.segments.check_space(row["venue"], row["environment"], row["instrument"])
        path = self.segments.hot_path(row["venue"], row["environment"], session)
        adapter = self.adapters[row["venue"]]
        process = subprocess.Popen([str(adapter.executable), str(path)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        # Full Hyperliquid metadata also travels inside the JSON request envelope.
        channel = NativeAuthority(process, timeout=15 if discovery else 5,
            max_frame_bytes=5*1024*1024 if discovery else adapter.channel_capacity)
        config = dict(schema=1, discovery=discovery, requested_environment=row["environment"], session=session, venue=row["venue"], environment=adapter.routes[row["environment"]][1],
            instrument=int(row["instrument"]), rules_version=row["rules_version"], tick=row["tick"], lot=row["lot_wire"])
        config["minimum_size"] = row.get("minimum_size")
        if discovery:
            config["discovery_product"] = row["product"]
        config["raw_budget_bytes"] = row.get("raw_budget_bytes", 4*1024*1024)
        config.update(adapter.worker_config(row, discovery))
        try:
            channel.request(config)
        except Exception:
            self._close_worker((process, channel, None, str(path)))
            raise
        return process, channel, dict(session=session, sequence=0, epoch=0, next_metadata_ns=0, venue=row["venue"],
            environment=row["environment"], instrument=row["instrument"], budget=config["raw_budget_bytes"],
            capture_bytes=0, sampled=False), str(path)

    def _input(self, worker, operation, payload, *, received=None):
        _, channel, state, _ = worker
        limit = MAX_DISCOVERY_BYTES if operation == "discover" else self.adapters[state["venue"]].metadata_limit if operation == "metadata" else MAX_FRAME
        if len(payload.encode()) > limit:
            raise ValueError("public frame capacity")
        state["sequence"] += 1
        monotonic_ns, utc_ns = received or (self.clock(), self.utc_clock())
        request = dict(schema=1, session=state["session"], sequence=state["sequence"], epoch=state["epoch"], operation=operation, payload=payload,
                       monotonic_ns=monotonic_ns, utc_ns=utc_ns)
        result = channel.request(request)
        if (result.get("schema"), result.get("session"), result.get("sequence")) != (1, state["session"], state["sequence"]):
            raise ValueError("native market response identity")
        if result.get("capture_failed"):
            error = "RawIngress write Unavailable"
            self.segments.report_capture(state["venue"], state["environment"], state["instrument"], error)
            raise CaptureStorageError(error)
        if result.get("capture_full"):
            if not state["sampled"]:
                self.segments.report_capture(state["venue"], state["environment"], state["instrument"],
                                             "RawIngress segment budget Unavailable")
            else:
                raise CaptureStorageError("RawIngress segment full")
        state["capture_bytes"] = result.get("capture_bytes", state["capture_bytes"])
        return result

    def audit(self):
        """Read and validate committed RawIngress through the native replay interface."""
        with self.poll_lock:
            return {str(identity): self._input(worker, "audit", "")
                    for identity, worker in tuple(self.workers.items()) if worker is not None and identity not in self.pending}

    def step(self, *, blocking=True):
        """Advance scheduling. The service publishes without waiting on network jobs."""
        self.segments.retry()
        self._refresh_catalogues()
        with self.poll_lock:
            _, invalidated = self._collect_samples()
            futures = self._schedule_samples()
        if not blocking:
            for future in futures:
                future.add_done_callback(self._request_completed)
        if blocking and futures:
            wait(futures)
            with self.poll_lock:
                warmed, _ = self._collect_samples()
                futures = self._schedule_samples(warmed=warmed) if warmed else ()
            if futures:
                wait(futures)
        with self.poll_lock:
            _, just_invalidated = self._collect_samples()
            now = self.clock()
            if blocking or invalidated or just_invalidated or now >= self.next_publication_ns:
                self.next_publication_ns = now + SCAN_PUBLICATION_NS
                self._publish()

    def _request_completed(self, _future):
        self.wake.set()

    def _request_ready(self, endpoints):
        """Record the next wake deadline if these sources are still rate limited."""
        request_delay = getattr(self.transport, "request_delay", None)
        if request_delay is None:
            return True
        delay = request_delay(endpoints)
        if not delay:
            return True
        deadline = time.monotonic() + delay
        if self.next_request_at is None or deadline < self.next_request_at:
            self.next_request_at = deadline
        return False

    def _quote_source(self, row):
        return row["venue"], self.adapters[row["venue"]].routes[row["environment"]][0], row["product"]

    def _book_source(self, identity):
        row = self.bindings[identity]
        return (*self._metadata_source(row["venue"], row["environment"]), identity[2])

    def _metadata_source(self, venue, environment):
        endpoint, actual = self.adapters[venue].routes[environment]
        return venue, endpoint, actual

    def _invalidate_metadata_source(self, venue, environment, products=None):
        # Called under the runtime lock when catalogue authority changes.
        source = self._metadata_source(venue, environment)
        for key in tuple(self.metadata_requests):
            if key.source == source and (products is None or key.product in products):
                del self.metadata_requests[key]

    def _invalidate_metadata(self, key, request):
        with self.lock:
            if self.metadata_requests.get(key) is request:
                self.metadata_requests.pop(key, None)

    def _metadata_key(self, row):
        venue = row["venue"]
        adapter = self.adapters[venue]
        symbol = None if adapter.shared_metadata else row["symbol"]
        return MetadataScope(self._metadata_source(venue, row["environment"]), row["product"], symbol)

    def _metadata(self, row, key):
        with self.lock:
            request = self.metadata_requests.get(key)
            owner = request is None or (key.symbol is None and request.done()
                and self.clock() - request.result()[1] >= METADATA_REUSE_NS)
            if owner:
                request = self.metadata_requests[key] = Future()
        if owner:
            try:
                payload = self.transport.metadata(row)
                fetched_at = self.clock()
                with self.lock:
                    if self.metadata_requests.get(key) is not request:
                        raise ValueError("public metadata invalidated during refresh")
                    request.set_result((payload, fetched_at))
            except Exception as error:
                self._invalidate_metadata(key, request)
                request.set_exception(error)
        payload, fetched_at = request.result()
        return payload, fetched_at, request

    def _validate_worker_metadata(self, worker, row, key):
        payload, fetched_at, request = self._metadata(row, key)
        result = self._input(worker, "metadata", payload)
        if result["failure"]:
            self._invalidate_metadata(key, request)
            raise ValueError(result["failure"])
        worker[2]["metadata"] = dict(capture_segment=Path(worker[3]).name,
                                     raw_sequence=result["raw_sequence"], raw_sha256=result["raw_sha256"])
        worker[2]["next_metadata_ns"] = fetched_at + METADATA_REFRESH_NS
        return request

    @staticmethod
    def _needs_rotation(worker):
        state = worker[2]
        reserve = min(MAX_FRAME + 8192, state["budget"] // 4)
        return state["sampled"] and state["budget"] - state["capture_bytes"] < reserve

    def _warm(self, identity, row, worker):
        try:
            if worker is not None and self._needs_rotation(worker):
                retired, worker = worker, None
                self._close_worker(retired)
            opening = worker is None
            if opening:
                worker = self._open(identity, row=row)
            self._validate_worker_metadata(worker, row, self._metadata_key(row))
            if opening:
                worker[2]["epoch"] += 1
                result = self._input(worker, "subscribe", json.dumps({"event":"polling_started"}))
                if result["failure"]:
                    raise ValueError(result["failure"])
            return worker, None, None
        except Exception as error:
            return worker, None, error

    def _sample(self, identity, row, worker, admit):
        try:
            metadata_key = self._metadata_key(row)
            with self.lock:
                metadata_request = self.metadata_requests.get(metadata_key)
            try:
                payload = self.transport.paired_book(row, admit) if admit else self.transport.book(row)
            except BookRequestDeferred:
                return worker, None, None
            except (OSError, ValueError) as error:
                if isinstance(error, OSError):
                    self._invalidate_metadata(metadata_key, metadata_request)
                raise PublicBookError(str(error)) from error
            received = self.clock(), self.utc_clock()
            result = self._input(worker, "book", payload, received=received)
            if result["failure"]:
                self._invalidate_metadata(metadata_key, metadata_request)
                raise PublicBookError(result["failure"])
            worker[2]["sampled"] = True
            self.segments.report_capture(row["venue"], row["environment"], row["instrument"])
            return worker, result, None
        except Exception as error:
            return worker, None, error

    def _fetch_quotes(self, source):
        try:
            values = self.transport.quote_batch(source)
        except (OSError, ValueError, KeyError, TypeError):
            values = {}
        return self.clock(), self.utc_clock(), values

    def _collect_samples(self):
        warmed = set()
        invalidated = False
        with self.lock:
            for source, future in tuple(self.quote_pending.items()):
                if not future.done():
                    continue
                self.quote_pending.pop(source)
                self.quotes[source] = future.result()
            for identity, (generation, future, stage) in tuple(self.pending.items()):
                if not future.done():
                    continue
                self.pending.pop(identity)
                worker, result, error = future.result()
                if self.generations.get(identity) is not generation:
                    self.segments.forget_capture(identity[0], identity[2])
                    if worker:
                        self._close_worker(worker)
                    continue
                if stage == "retired":
                    if worker:
                        self._close_worker(worker)
                    self.workers[identity] = None
                    continue
                if isinstance(error, PublicBookError) or (result is not None and not result["healthy"]):
                    source = self._book_source(identity)
                    for alias, observation in self.observations.items():
                        if (alias != identity and alias not in self.stream_markets
                                and observation.continuous and self._book_source(alias) == source):
                            self._invalidate_book(alias)
                            invalidated = True
                old = self.observations.get(identity)
                if old and old.continuous and (error is not None or result is not None and not result["healthy"]):
                    invalidated = True
                if error is not None:
                    self._invalidate_book(identity)
                    self.failures[identity] = (str(error) or type(error).__name__)[:2048]
                    if stage == "warm":
                        self.dispatch += 1
                        for pair in self.coverage_routes:
                            if identity in pair:
                                self.attempted[pair] = self.dispatch
                    if worker:
                        self._close_worker(worker)
                    self.workers[identity] = None
                    continue
                self.workers[identity] = worker
                if result is None:
                    if stage == "warm":
                        warmed.add(identity)
                    continue
                depth = bytes.fromhex(result["depth"]) if result["depth"] is not None else None
                self._record_book(identity, worker, result, depth)

        return warmed, invalidated

    def _record_book(self, identity, worker, result, depth, *, endpoint=None, source_expires_ns=None):
        row = self.bindings[identity]
        if not result["healthy"]:
            self._invalidate_book(identity)
        if depth is not None:
            previous = self.observations.get(identity)
            current = self._observation(identity, endpoint=endpoint)
            if previous and previous.rules != current.rules:
                self.evaluation.books.pop(identity, None)
            if (previous and previous.continuous and result["healthy"] and previous.rules == current.rules
                    and (previous.book == depth or
                    self.evidence[identity]["raw_sha256"] == result["raw_sha256"])):
                # Preserve the canonical time and archive evidence of duplicate snapshots.
                self.failures.pop(identity, None)
                return
            self.observations[identity] = replace(current, book=depth, continuous=result["healthy"])
        captured_environment = worker[2]["environment"]
        self.evidence[identity] = dict(result, venue=str(row["venue"]), instrument=row["instrument"],
            raw_path=worker[3], requested_environment=captured_environment,
            actual_environment=self.adapters[row["venue"]].routes[captured_environment][1],
            depth_source="stream" if endpoint is not None else "polling",
            metadata=worker[2]["metadata"],
            input_kind=getattr(self.transport, "input_kind", "venue_public"), asset_basis=self._asset_basis(row))
        if source_expires_ns is not None:
            self.evidence[identity]["source_expires_ns"] = source_expires_ns
        self.failures.pop(identity, None)

    def _invalidate_book(self, identity):
        self.evaluation.books.pop(identity, None)
        old = self.observations.get(identity)
        if old is not None and old.continuous:
            self.observations[identity] = old.with_market_status(continuous=False, market_error=old.market_error)

    def _stream_result(self, market, result=None, *, error=None, source_expires_ns=None):
        self._stream_results({market: (market.worker, result, error, source_expires_ns)})

    def _stream_results(self, updates):
        # Serialize market invalidation with serving and approving the cached evaluation.
        with self.console.lock:
            with self.source.lock, self.lock:
                now = self.clock()
                members = set()
                for identity, (generation, subscription) in self.stream_markets.items():
                    if subscription not in updates or self.generations.get(identity) is not generation:
                        continue
                    worker, result, error, source_expires_ns = updates[subscription]
                    if worker is not subscription.worker:
                        continue
                    if source_expires_ns is not None and now >= source_expires_ns:
                        error = ValueError("StaleSourceTime")
                    members.add(identity)
                    previous = self.observations.get(identity)
                    if error is not None:
                        self._invalidate_book(identity)
                        self.failures[identity] = (str(error) or type(error).__name__)[:2048]
                    else:
                        endpoint = self.adapters[identity[0]].depth_streams[subscription.row["environment"]]
                        depth = bytes.fromhex(result["depth"]) if result["depth"] is not None else None
                        self._record_book(identity, worker, result, depth, endpoint=endpoint,
                                          source_expires_ns=source_expires_ns)
                    current = self.observations.get(identity)
                    if error is not None or bool(current and current.continuous) != bool(previous and previous.continuous):
                        self.wake.set()
                now = self.clock()
                invalid = False
                for row in self.console.snapshot["candidates"]:
                    if not members or (row["status"] not in ("evaluated", "rejected") and not row.get("fixed_notional")):
                        continue
                    pair = tuple(tuple(map(int, leg)) for leg in row["pair"])
                    if members.intersection(pair) and self._book_issue(pair, now):
                        invalid = True
                        break
            if invalid:
                self._publish()

    def _sync_depth_streams(self, focus):
        if not getattr(self.transport, "supports_depth_streams",
                       hasattr(self.transport, "open_depth_stream")
                       and getattr(self.transport, "input_kind", "") != "synthetic_protocol_fixture"):
            return
        wanted = {}
        for pair in focus:
            for identity in pair:
                if self.bindings[identity]["environment"] in self.adapters[identity[0]].depth_streams:
                    wanted.setdefault(self._book_source(identity), set()).add(identity)
        previous = {}
        for _, market in self.stream_markets.values():
            row = market.row
            key = (*self._metadata_source(row["venue"], row["environment"]), int(row["instrument"]))
            previous[key] = market
        groups = {}
        members = {}
        for key, identities in wanted.items():
            market = previous.get(key)
            owner = min(identities)
            if market is None or not any(self.bindings[i]["rules_version"] == market.row["rules_version"] for i in identities):
                market = Subscription(owner, self.bindings[owner])
            row = market.row
            endpoint = self.adapters[row["venue"]].depth_streams[row["environment"]]
            source = (row["venue"], endpoint)
            targets = groups.get(source, {})
            if len(targets) >= self.depth_subscriptions_per_source:
                continue
            groups.setdefault(source, targets)[row["symbol"]] = market
            for identity in identities:
                if self.bindings[identity]["rules_version"] == row["rules_version"]:
                    members[identity] = self.generations[identity], market
        for identity in self.stream_markets.keys() | members.keys():
            if self.stream_markets.get(identity) == members.get(identity):
                continue
            self._invalidate_book(identity)
            self.failures.pop(identity, None)
            if identity not in members:
                continue
            worker = self.workers[identity]
            if identity in self.pending:
                generation, future, _ = self.pending[identity]
                self.pending[identity] = generation, future, "retired"
            elif worker is not None:
                self._close_worker(worker)
                self.workers[identity] = None
        self.stream_markets = members
        for venue, endpoint in groups:
            if (venue, endpoint) not in self.depth_streams:
                self.depth_streams[venue, endpoint] = DepthStream(self, venue, endpoint, self.depth_subscriptions_per_source)
        for source, stream in self.depth_streams.items():
            stream.update(groups.get(source, {}))

    def _require_current_books(self, pair):
        identities = tuple(tuple(map(int, leg)) for leg in pair)
        with self.source.lock, self.lock:
            issue = self._book_issue(identities, self.clock())
        if issue:
            raise ValueError(f"current evaluated candidate required: {issue}")

    def _shadow_pair(self, selected):
        legs = {}
        for identity in selected:
            row = self.bindings[identity]
            if row["environment"] != "production":
                continue
            if (row["venue"], row["product"], row["symbol"]) in (
                    (1, "spot", "BTC-USDT"), (21, "linear", "BTC")):
                codes = self._asset_codes(row, self.adapters[row["venue"]])
                if (codes["base"], codes["quote"]) == ("BTC", "USDT"):
                    legs[row["venue"]] = identity
        return (legs[1], legs[21]) if len(legs) == 2 else ()

    def _shadow_status(self, now):
        if self.console.desired != "running" or self.console.settings_pending:
            return dict(state="stopped")
        pair = self._shadow_pair(self.console._selected())
        issue = self._book_issue(pair, now) if pair else "scope_missing"
        if issue:
            return dict(state="pending", reason=issue)
        buy, sell = (self.observations[i] for i in pair)
        ask = buy.depth["asks"][0][0] * buy.rules.tick_quote_atoms_per_base_atom
        bid = sell.depth["bids"][0][0] * sell.rules.tick_quote_atoms_per_base_atom
        return dict(state="ready", pair=[list(map(str, leg)) for leg in pair],
                    gross_edge_bp=economics.ratio(economics.edge_bp(bid - ask, ask)),
                    positive_gross_edge=bid > ask, trading_qualified=False)

    def execute_shadow(self, request):
        if (type(request) is not dict or request.keys() != {"request_id", "budget_usdt"}
                or type(request["request_id"]) is not str):
            raise ValueError("shadow request requires request_id and budget_usdt")
        identity = UUID(request["request_id"]).hex
        budget = uint_text(request["budget_usdt"], minimum=1, maximum=5000)
        path = self.directory / "scanner-shadow" / (identity + ".json")
        with self.console.lock:
            if path.is_file():
                result = json.loads(path.read_bytes())
                if result["budget_usdt"] != str(budget):
                    raise ValueError("shadow request identity conflict")
                return result
            if self.console.desired != "running" or self.console.settings_pending:
                raise ValueError("start the scanner before submitting a shadow order")
            with self.source.lock, self.lock:
                pair = self._shadow_pair(self.console._selected())
                if not pair:
                    raise ValueError("select OKX BTC-USDT spot and Hyperliquid BTC perpetual")
                now = self.clock()
                issue = self._book_issue(pair, now)
                if issue:
                    raise ValueError(f"shadow depth unavailable: {issue}")
                observations = tuple(self.observations[i] for i in pair)
                if any(o.market_source[2] != "venue_public" or o.market_source[0] != "production"
                       for o in observations):
                    raise ValueError("shadow execution requires live production public depth")
                orders = virtual_execution.execute(observations, budget * 10**18, now=now,
                                                    max_age_ns=self.console.max_age_ns)
                for index, (book_id, order) in enumerate(zip(pair, orders), 1):
                    fact = self.evidence[book_id]
                    order.update(order_id=f"{identity}-{index}", venue=str(book_id[0]),
                                 instrument=str(book_id[2]), symbol=self.bindings[book_id]["symbol"],
                                 capture_segment=Path(fact["raw_path"]).name,
                                 raw_sequence=fact["raw_sequence"], raw_sha256=fact["raw_sha256"],
                                 market_source=list(observations[index-1].market_source))
            result = dict(schema="scanner_shadow_execution_v1", request_id=identity,
                          budget_usdt=str(budget), quote_atomic_scale=18, base_atomic_scale=18,
                          simulated=True, trading_qualified=False, at_utc_ns=str(self.utc_clock()), orders=orders)
            atomic_json(path, result, 32768)
            return result

    def _book_issue(self, identities, now):
        if any(i not in self.observations or not self._book_healthy(i, now) for i in identities):
            return "data_gap"
        times = [self.observations[i].depth["visible_at_ns"] for i in identities]
        if not all(0 <= now - at < self.console.max_age_ns for at in times):
            return "expired"
        if abs(times[0] - times[1]) > self.console.max_skew_ns:
            return "data_skew"
        return None

    def _observation(self, identity, *, endpoint=None):
        entry = self.source.registered[identity]
        binding = self.bindings[identity]
        rest_endpoint, actual = self.adapters[entry.venue].routes[entry.environment]
        associations = binding.get("asset_associations", {})
        assets = tuple(associations.get(role) for role in ("base", "quote"))
        registered_assets = (tuple((int(asset["asset"]), asset["atomic_scale"]) for asset in assets)
                             if all(assets) else None)
        return Observation(entry.venue, entry.account, entry.kind, entry.rules, None, False, entry.environment,
            market_source=(actual, endpoint or rest_endpoint, getattr(self.transport, "input_kind", "venue_public")),
            registered_assets=registered_assets)

    def _market_quote(self, identity, now):
        row = self.bindings[identity]
        if identity in self.source.unavailable:
            return None, "market_unavailable"
        batch = self.quotes.get(self._quote_source(row))
        if batch is None or row["symbol"] not in batch[2]:
            return None, "quote_missing"
        at, utc, values = batch
        try:
            bid, ask, source_ms = values[row["symbol"]]
            bid, ask = Fraction(bid), Fraction(ask)
            source_age = utc - int(source_ms)*1_000_000 if source_ms is not None else 0
        except (ValueError, TypeError, ZeroDivisionError):
            return None, "quote_invalid"
        if not 0 < bid <= ask or source_age < 0:
            return None, "quote_invalid"
        expires = at - source_age + self.console.max_age_ns
        if not at <= now < expires:
            return None, "quote_stale"
        return (bid, ask, expires), ""

    def _quote_priorities(self, now):
        if not self.quotes:
            return {}, {}, ()
        markets = {i: self._market_quote(i, now) for i in self.paired_markets}
        signals, reasons = {}, {}
        for pair in self.coverage_routes:
            a, z = (self.source.registered[i] for i in pair)
            legs = tuple(markets[i] for i in pair)
            issues = [(leg + 1, reason) for leg, (_, reason) in enumerate(legs) if reason]
            if issues:
                reasons[pair] = ", ".join(f"leg_{leg}_{reason}" for leg, reason in issues)
            elif not economics.compatible_quotes(a.rules, z.rules):
                reasons[pair] = "quote_units_incompatible"
            else:
                (bid, ask, expires), (other_bid, other_ask, other_expires) = (quote for quote, _ in legs)
                edges = [(other_bid/ask - 1, 1)] if z.kind != "spot" else []
                if a.kind != "spot":
                    edges.append((bid/other_ask - 1, -1))
                edge, direction = max(edges, default=(0, 1))
                if edge > 0:
                    signals[pair] = (direction, edge, min(expires, other_expires))
                else:
                    reasons[pair] = "no_positive_quote_edge"
        focus = tuple(sorted(signals, key=lambda pair: (-signals[pair][1], pair))[:QUOTE_PRIORITY_ROUTES])
        return signals, reasons, focus

    def _record_quote_focus(self, signals, reasons, focus):
        before, after = (dict(zip(pairs, range(1, len(pairs)+1))) for pairs in (self.quote_focus, focus))
        if before == after:
            return
        changes = []
        for pair in dict.fromkeys((*focus, *self.quote_focus)):
            old, new = before.get(pair), after.get(pair)
            if old == new:
                continue
            reason = (reasons.get(pair, "outside_priority_budget" if pair in signals else "route_left_scope")
                      if new is None else "positive_quote_edge" if old is None else "quote_edge_rank_changed")
            changes.append(dict(pair=pair, before=old, after=new, reason=reason))
        self.console._record("operations", secrets.token_hex(16), dict(action="quote_priority_changed",
            at_ns=str(self.clock()), before=self.quote_focus, after=focus, changes=changes))
        self.quote_focus = focus

    def _refresh_coverage_scope(self, selected, now):
        console = self.console
        key = (console.session, console.config["version"], frozenset(selected),
               tuple((identity, self.generations.get(identity)) for identity in sorted(selected)))
        if key == self.coverage_key:
            return
        previous = dict(self.coverage_key[3]) if self.coverage_key and self.coverage_key[0] == console.session else {}
        if not self.coverage_key or self.coverage_key[0] != console.session:
            self.quote_focus = ()
        self.coverage_key = key
        self.coverage_routes = {
            pair: self.coverage_routes.get(pair)
            if all(i in previous and previous[i] is self.generations.get(i) for i in pair) else None
            for pair in compatible_pairs(self._observation(i) for i in selected)
        }
        self.paired_markets = {identity for pair in self.coverage_routes for identity in pair}
        # Keep small one-Venue diagnostic scopes usable.
        self.diagnostic_markets = (set(selected) if len(selected) <= ACTIVE_BOOKS
                                   and len({i[0] for i in selected}) == 1 else set())
        if self.shadow_enabled:
            self.diagnostic_markets.update(self._shadow_pair(selected))
        self.attempted = {}
        self.skew_retried.clear()
        self.round_remaining = set(self.coverage_routes)
        self.round_started_ns = now
        self.round_started_dispatch = self.dispatch
        self.round_duration_ns = None
        self.completed_rounds = 0

    def _source_book_fresh(self, identity, now):
        expires = self.evidence.get(identity, {}).get("source_expires_ns")
        return expires is None or now < expires

    def _book_healthy(self, identity, now):
        observation = self.observations[identity]
        return (observation.continuous and identity not in self.failures and identity not in self.source.unavailable
                and observation.rules.valid_from_ns <= now < observation.rules.valid_until_ns
                and self._source_book_fresh(identity, now))

    def _reusable_book(self, pair, now, times, shared):
        cutoff = self.coverage_routes[pair]
        candidates = []
        for identity in pair:
            if identity in self.failures:
                continue
            rules = self.source.registered[identity].rules
            if not rules.valid_from_ns <= now < rules.valid_until_ns:
                continue
            for owner in shared.get(self._book_source(identity), ()):
                at = times[owner]
                # The companion still needs a request, so both age and skew
                # must have time left. Coverage checks the completed pair.
                if (0 <= now-at < self.console.max_age_ns and now-at < self.console.max_skew_ns
                        and (cutoff is None or at > cutoff) and (identity not in times or at >= times[identity])
                        and self.observations[owner].rules.version == rules.version):
                    candidates.append((at, owner == identity, identity, owner))
        if candidates:
            _, _, identity, owner = max(candidates)
            return identity, owner

    def _schedule_samples(self, *, warmed=None):
        with self.console.lock, self.source.lock, self.lock:
            self.next_request_at = None
            console = self.console
            selected = console._selected(include_unavailable=True) if console.desired == "running" else set()
            now = self.clock()
            self._refresh_coverage_scope(selected, now)
            external = {identity for owner, identities in self.source.owners.items() if owner != console.session for identity in identities}
            for key, request in tuple(self.metadata_requests.items()):
                if key.symbol is not None and request.done():
                    del self.metadata_requests[key]
            wanted_markets = self.paired_markets | self.diagnostic_markets | external
            for identity in self.workers.keys() - wanted_markets - self.pending.keys():
                worker = self.workers[identity]
                if worker is not None:
                    self._close_worker(worker)
                    self.workers[identity] = None
            inflight = {} if self.catalogue_venue is None else {self.catalogue_venue: 1}
            for venue, *_ in (*self.pending, *self.quote_pending):
                inflight[venue] = inflight.get(venue, 0) + 1
            futures = []
            paired_book_admission = getattr(self.transport, "paired_book_admission", None)
            backing_off = getattr(self.transport, "backing_off", None)
            if warmed is None and getattr(self.transport, "supports_batch_quotes",
                    hasattr(self.transport, "quote_batch")
                    and getattr(self.transport, "input_kind", "") != "synthetic_protocol_fixture"):
                quote_sources = {self._quote_source(self.bindings[i]) for i in self.paired_markets
                                 if self.adapters[i[0]].batch_quotes}
                for source in sorted(quote_sources - self.quote_pending.keys(),
                                     key=lambda s: (self.quotes.get(s, (-QUOTE_REFRESH_NS,))[0], s)):
                    if (sum(inflight.values()) < ACTIVE_BOOKS
                            and inflight.get(source[0], 0) < VENUE_CONCURRENCY
                            and now - self.quotes.get(source, (-QUOTE_REFRESH_NS,))[0] >= QUOTE_REFRESH_NS
                            and self._request_ready((source[1],))):
                        future = self.executor.submit(self._fetch_quotes, source)
                        self.quote_pending[source] = future
                        inflight[source[0]] = inflight.get(source[0], 0) + 1
                        futures.append(future)
            _, quote_reasons, focus = self._quote_priorities(now)
            self._sync_depth_streams(focus)
            ranks = {pair: rank for rank, pair in enumerate(focus)}
            wide = len(self.paired_markets) > ACTIVE_BOOKS
            times = {i: o.depth["visible_at_ns"] for i, o in self.observations.items()
                     if self._book_healthy(i, now)}
            route_uses = {}
            for pair in self.coverage_routes:
                for identity in pair:
                    source = self._book_source(identity)
                    route_uses[source] = route_uses.get(source, 0) + 1
            shared = {}
            for identity in times:
                source = self._book_source(identity)
                # Stream disconnects invalidate only that subscription's members.
                if route_uses.get(source, 0) > 1 and self.evidence[identity]["depth_source"] == "polling":
                    shared.setdefault(source, []).append(identity)
            sampling = {self._book_source(i) for i, (_, _, stage) in self.pending.items()
                        if stage == "book" and i in self.bindings}
            # A single paired retry can repair skew introduced by a slow book response.
            # Subsequent attempts resume their normal position in the rotation.
            retries = {pair for pair in self.round_remaining - self.skew_retried
                       if pair in self.attempted
                       and all(self.workers.get(i) is not None and i not in self.pending
                               and i in self.observations and self.observations[i].continuous for i in pair)
                       and abs(self.observations[pair[0]].depth["visible_at_ns"]
                               - self.observations[pair[1]].depth["visible_at_ns"]) > console.max_skew_ns}
            routes = [pair for pair, sampled in self.coverage_routes.items()
                      if not wide or pair in self.round_remaining or sampled is None
                      or now-sampled >= console.max_age_ns//2
                      or quote_reasons.get(pair) != "no_positive_quote_edge"]
            # Give each route its first attempt in the round before prioritizing repeats.
            routes.sort(key=lambda pair: (max(self.attempted.get(pair, 0), self.round_started_dispatch),
                                         ranks.get(pair, len(ranks)), pair))
            active = set(self.pending) | {i for i, worker in self.workers.items() if worker is not None}
            protected = set()
            singles = sorted((self.diagnostic_markets | external) - self.paired_markets,
                             key=lambda i: (self.touched.get(i, -1), i))
            for pair in (*routes, *((i,) for i in singles)):
                if warmed is not None and warmed.isdisjoint(pair):
                    continue
                if any(i not in self.workers or i in self.source.unavailable for i in pair):
                    continue
                if any(i in self.pending for i in pair):
                    protected.update(pair)
                    continue
                reused = (self._reusable_book(pair, now, times, shared)
                          if len(pair) == 2 and pair not in retries
                          and self.stream_markets.keys().isdisjoint(pair) else None)
                sampled_legs = tuple(i for i in pair if i not in self.stream_markets
                                     and (reused is None or i != reused[0]))
                if not sampled_legs:
                    continue
                warming = [i for i in sampled_legs if self.workers[i] is None
                           or self._needs_rotation(self.workers[i])
                           or now >= self.workers[i][2]["next_metadata_ns"]]
                if warming and warmed is not None:
                    continue
                if self.thread is not None and any(i in self.failures and
                        now - self.touched[i] < SCAN_MAINTENANCE_SECONDS * 1_000_000_000 for i in warming):
                    continue
                wanted = warming or sampled_legs
                sources = {self._book_source(i) for i in pair}
                if not warming and sources & sampling:
                    continue
                endpoints = tuple(self._quote_source(self.bindings[i])[1] for i in sampled_legs)
                if sum(inflight.values()) + len(wanted) > ACTIVE_BOOKS or any(
                        inflight.get(i[0], 0) >= VENUE_CONCURRENCY for i in wanted):
                    if not warming:
                        protected.update(sampled_legs)
                    continue
                if wide and any(self._quote_source(self.bindings[i]) in self.quote_pending
                                and self._quote_source(self.bindings[i]) not in self.quotes for i in pair):
                    continue
                idle = active - self.pending.keys() - protected - set(sampled_legs)
                # Leave room for the legs that need workers while either leg is warming.
                needed = max(0, len(active.union(sampled_legs)) - ACTIVE_BOOKS)
                if needed > len(idle):
                    continue
                if not self._request_ready(endpoints):
                    # Keep a ready route's workers through ordinary request pacing.
                    if not warming and backing_off and not backing_off(endpoints):
                        protected.update(sampled_legs)
                    continue
                for victim in sorted(idle, key=lambda i: (self.touched.get(i, 0), i))[:needed]:
                    self._close_worker(self.workers[victim])
                    self.workers[victim] = None
                    active.remove(victim)
                protected.update(pair)
                admit = (paired_book_admission(endpoints)
                         if not warming and len(wanted) == 2 and paired_book_admission else None)
                if not warming:
                    sampling.update(self._book_source(i) for i in wanted)
                    if reused is not None:
                        identity, owner = reused
                        if owner != identity:
                            self.observations[identity] = replace(self._observation(identity),
                                book=self.observations[owner].book, continuous=True,
                                market_source=self.observations[owner].market_source)
                            self.evidence[identity] = dict(self.evidence[owner],
                                asset_basis=self._asset_basis(self.bindings[identity]))
                    if len(pair) == 2:
                        # Rewarming a recovered leg does not move its route to the back.
                        self.dispatch += 1
                        self.attempted[pair] = self.dispatch
                        if pair in retries:
                            self.skew_retried.add(pair)
                for identity in wanted:
                    active.add(identity)
                    self.touched[identity] = now
                    inflight[identity[0]] = inflight.get(identity[0], 0) + 1
                    args = identity, self.bindings[identity], self.workers[identity]
                    future = (self.executor.submit(self._warm, *args) if warming
                              else self.executor.submit(self._sample, *args, admit))
                    self.pending[identity] = self.generations[identity], future, "warm" if warming else "book"
                    futures.append(future)
            return futures

    def _coverage(self, now, signals, focus, *, advance=False):
        selected = self.coverage_key[2] if self.coverage_key else ()
        routes = self.coverage_routes
        times = {i: o.depth["visible_at_ns"] for i, o in self.observations.items()}
        counts = dict(pending=0, pending_depth=0, fresh=0, expired=0, unevaluable=0)
        depth_modes = dict(stream=0, mixed=0, polling=0, missing_depth=0)
        recent = []
        for pair, sampled in routes.items():
            a, z = (times.get(i) for i in pair)
            books = (a, z) if a is not None and z is not None and all(
                self.observations[i].continuous for i in pair) else None
            aligned = (books is not None and all(self._book_healthy(i, now) for i in pair)
                       and abs(a-z) <= self.console.max_skew_ns and 0 <= now-min(a, z) < self.console.max_age_ns)
            if aligned:
                cutoff = min(a, z)
                if sampled is None or cutoff > sampled:
                    sampled = cutoff
                    if advance:
                        routes[pair] = cutoff
                        if cutoff >= self.round_started_ns:
                            self.round_remaining.discard(pair)
            if any(i in self.failures or i in self.source.unavailable or
                   (i in self.observations and not self.observations[i].continuous) for i in pair):
                state = "unevaluable"
            elif aligned and min(a, z) == sampled:
                state = "fresh"
            elif pair in signals:
                state = "pending_depth"
            elif sampled is not None:
                state = "expired"
            elif a is not None and z is not None:
                state = "unevaluable"
            else:
                state = "pending"
            counts[state] += 1
            mode = "missing_depth"
            if aligned:
                a_source, z_source = (self.evidence[i]["depth_source"] for i in pair)
                mode = a_source if a_source == z_source else "mixed"
            depth_modes[mode] += 1
            recent.append((pair, sampled, state, books, mode))
        if advance and routes and not self.round_remaining:
            self.round_duration_ns = now-self.round_started_ns
            self.completed_rounds += 1
            self.round_started_ns = now
            self.round_started_dispatch = self.dispatch
            self.round_remaining = set(routes)
            self.skew_retried.clear()
        ranks = {pair: rank for rank, pair in enumerate(focus)}
        recent.sort(key=lambda item: (ranks.get(item[0], len(ranks)), item[2] != "fresh",
                                      -(item[1] or 0), item[0]))
        metrics = dict(selected=len(selected), discovered=len(routes),
            unpaired_markets=len(set(selected) - self.paired_markets),
            backlog=len(self.round_remaining), active=len(self.pending),
            completed_rounds=self.completed_rounds,
            full_round_ns=str(self.round_duration_ns) if self.round_duration_ns is not None else None,
            depth_modes=depth_modes,
            **counts)
        return metrics, recent[:256]

    def _publish(self):
        # Scope changes and publication serialize on the console lock.
        with self.console.lock:
            if self.console.shutdown.is_set():
                return
            self.console.history.maintain()
            if self.console.desired == "running" and not self.console.settings_pending:
                session = self.console.session
                selected_ids = self.console._selected()
                with self.source.lock, self.lock:
                    at_ns = self.clock()
                    self._refresh_coverage_scope(self.console._selected(include_unavailable=True), at_ns)
                    signals, reasons, focus = self._quote_priorities(at_ns)
                    self._sync_depth_streams(focus)
                    _, recent = self._coverage(at_ns, signals, focus, advance=True)
                    route_count = len(self.coverage_routes)
                    unpaired_markets = bool(self.coverage_key[2] - self.paired_markets)
                    routes = [(pair, state) for pair, _, state, _, _ in recent]
                    approved = sorted(pair for pair in self.console.approved_observation_pairs()
                                      if set(pair) <= selected_ids and self._book_issue(pair, at_ns) is None)
                    if approved:
                        offset = self.cursor % len(approved)
                        routes[:0] = [(pair, "fresh") for pair in approved[offset:] + approved[:offset]]
                    pairs, ids, quote_candidates = {}, set(), []
                    for pair, state in routes:
                        if pair not in pairs and set(pair) <= selected_ids and len(ids.union(pair)) <= 64:
                            pairs[pair] = None
                            ids.update(pair)
                            if state == "pending_depth":
                                quote_candidates.append((pair, *signals[pair]))
                        if len(pairs) == DISPLAY_PAIRS:
                            break
                    pairs = tuple(pairs)
                    observations = []
                    for identity in sorted(ids):
                        observation = self.observations.get(identity) or self._observation(identity)
                        observations.append(observation.with_market_status(
                            continuous=observation.continuous and self._source_book_fresh(identity, at_ns),
                            market_error=self.failures.get(identity)))
                    selected_observations = tuple(observations)
                    fresh_ids = (selected_ids - self.paired_markets - self.diagnostic_markets) | {
                        i for i, o in self.observations.items() if o.continuous and self._source_book_fresh(i, at_ns) and
                        0 <= at_ns-o.depth["visible_at_ns"] < self.console.max_age_ns}
                    # Archive only evidence for pairs represented by the snapshot.
                    evidence = {str(i): self.evidence[i] for i in sorted(ids) if i in self.evidence}
                    for i in ids:
                        evidence.setdefault(str(i), dict(asset_basis=self._asset_basis(self.bindings[i])))
                    plans, failures, versions = self.evaluation.build(
                        tuple(o for o in selected_observations if o.book is not None), at_ns=at_ns,
                        max_age_ns=self.console.max_age_ns, max_skew_ns=self.console.max_skew_ns,
                        bindings=self.bindings, pairs=pairs)
                plans = tuple(replace(plan, valid_until_ns=min(plan.valid_until_ns, *(
                    evidence[str(identity)].get("source_expires_ns", plan.valid_until_ns)
                    for identity in plan.pair))) for plan in plans)
                evidence["evaluation"] = dict(self.evaluation.state, input_versions=versions)
                if self.trial is not None:
                    version = self.fees.version
                    by_identity = {observation.identity: observation for observation in selected_observations}
                    evidence["trial"] = [
                        dict(pair=[list(map(str, identity)) for identity in pair],
                             decisions=[self._trial_view(tuple(by_identity[identity] for identity in pair),
                                                         direction, version, at_ns)
                                        for direction in (1, -1)])
                        for pair in pairs
                    ]
                self.cursor += 1
                self.console.publish(session, self.cursor, selected_observations, plans, at_ns=at_ns,
                    evidence=evidence, plan_failures=failures, input_versions=versions, fx_rate=self._fx_rate(at_ns),
                    pairs=pairs, fresh_ids=fresh_ids, quote_candidates=tuple(quote_candidates),
                    route_count=route_count, unpaired_markets=unpaired_markets, return_view=False)
                self._record_quote_focus(signals, reasons, focus)
            else:
                with self.source.lock, self.lock:
                    self._sync_depth_streams(())

    def _trial_view(self, legs, direction, version, now):
        view = dict(direction=direction, fee_version=version)
        buy = legs[0 if direction == 1 else 1]
        sell = legs[1 if direction == 1 else 0]
        if ((buy.venue, buy.kind), (sell.venue, sell.kind)) != ((1, "spot"), (21, "linear")):
            return dict(view, reason="trial_execution_unsupported")
        if buy.rules.quote_unit is None:
            return dict(view, reason="trial_quote_unit_missing")
        try:
            fees = tuple(self.fees.rule(leg, version=version) for leg in legs)
            orders, edge = trial_ioc(
                legs, fees, direction=direction, at_ns=now,
                max_quote_atoms=self.trial["max_quote"] * 10**buy.rules.quote_unit[1],
                minimum_edge_bp=self.trial["minimum_edge_bp"],
                max_age_ns=self.console.max_age_ns, max_skew_ns=self.console.max_skew_ns)
        except ValueError as error:
            return dict(view, reason=str(error))
        return dict(view, orders=[dict(lots=str(lots), limit_ticks=str(ticks)) for lots, ticks in orders],
                    edge_bp=economics.ratio(edge))

    def status(self):
        observations = []
        with self.console.lock, self.source.lock, self.lock:
            now = self.clock()
            shadow = self._shadow_status(now) if self.shadow_enabled else None
            coverage = None
            scope_admission = []
            if self.console.desired == "running" and not self.console.settings_pending:
                self._refresh_coverage_scope(self.console._selected(include_unavailable=True), now)
                signals, reasons, focus = self._quote_priorities(now)
                coverage, recent = self._coverage(now, signals, focus)
                ranks = {pair: rank for rank, pair in enumerate(focus, 1)}
                coverage["quote_priority"] = [[list(map(str, leg)) for leg in pair] for pair in focus]
                coverage["routes"] = [dict(pair=[list(map(str, i)) for i in pair], status=state,
                    depth_mode=mode,
                    quote_priority_rank=ranks.get(pair),
                    quote_priority_reason=reasons.get(pair, "positive_quote_edge" if pair in ranks else
                                                      "outside_priority_budget" if pair in signals else "quote_missing"),
                    book_times_ns=list(map(str, books)) if books is not None else None,
                    sampled_at_ns=str(sampled) if sampled is not None else None,
                    sample_age_ms=(now-sampled)//1_000_000 if sampled is not None else None)
                    for pair, sampled, state, books, mode in recent]
                if self.trial is not None:
                    version = self.fees.version
                    for row, (pair, _, state, _, _) in zip(coverage["routes"], recent):
                        if state != "fresh" or self._book_issue(pair, now) is not None:
                            continue
                        legs = tuple(self.observations[identity] for identity in pair)
                        row["trial"] = [self._trial_view(legs, direction, version, now)
                                        for direction in (1, -1)]
                coverage["depth_streams"] = [dict(venue=str(venue), endpoint=endpoint,
                    limit=stream.limit, targets=len(stream.targets))
                    for (venue, endpoint), stream in sorted(self.depth_streams.items())]
                for index, scope in enumerate(self.console.config["scopes"]):
                    selected = self.console._selected(include_unavailable=True, scope_index=index)
                    available = selected - self.source.unavailable
                    admitted = available & (self.paired_markets | self.diagnostic_markets)
                    entered_assets = {str(self.source.registered[identity].rules.exposure_asset)
                                      for identity in admitted}
                    scope_admission.append(dict(venue=scope["venue"], environment=scope["environment"],
                        product=scope["product"], selected=len(selected), admitted=len(admitted),
                        unavailable=len(selected - available), unpaired=len(available - admitted),
                        missing_assets=[asset for asset in scope["include_assets"] if asset not in entered_assets],
                        blocked=[dict(symbol=self.bindings[identity]["symbol"], instrument=str(identity[2]),
                                      reason="catalogue_unavailable" if identity in self.source.unavailable else "no_route")
                                 for identity in sorted(selected - admitted, key=lambda i: self.bindings[i]["symbol"])]))
            scales = {int(a["identity"]): a["atomic_scale"] for a in self.source.assets}
            bases = {identity: row.get("asset_basis") for identity, row in self.evidence.items()}
            active = {i for i, worker in self.workers.items() if worker is not None} | self.pending.keys() | self.stream_markets.keys()
            visible = sorted(active)
            books = [(i, self.observations[i], self.evidence.get(i, {}).get("source_expires_ns"))
                     for i in visible if i in self.observations]
            evidence = [self.evidence[i] for i in visible if i in self.evidence]
            failures = {str(k): v for k, v in self.failures.items()}
        for identity, o, source_expires_ns in books:
            book = o.depth
            ratio = lambda value: [str(value.numerator), str(value.denominator)]
            scale = scales[o.rules.base_asset]
            now = self.clock()
            healthy = (o.continuous and now-book["visible_at_ns"] < self.console.max_age_ns
                       and (source_expires_ns is None or now < source_expires_ns))
            observations.append(dict(venue=str(o.venue), account=str(o.account), instrument=str(o.rules.instrument), environment=o.environment,
                base_asset=str(o.rules.base_asset), quote_asset=str(o.rules.quote_asset), continuous=healthy,
                asset_basis=bases.get(identity),
                bid_quote_atoms=ratio(book["bids"][0][0]*o.rules.tick_quote_atoms_per_base_atom*10**scale),
                ask_quote_atoms=ratio(book["asks"][0][0]*o.rules.tick_quote_atoms_per_base_atom*10**scale),
                bid_depth_atoms=ratio(sum(o.rules.notional(t,l) for t,l in book["bids"])) if all(l is not None for _,l in book["bids"]) else None,
                ask_depth_atoms=ratio(sum(o.rules.notional(t,l) for t,l in book["asks"])) if all(l is not None for _,l in book["asks"]) else None,
                bid_levels=len(book["bids"]), ask_levels=len(book["asks"]),
                truncated=book["bids_truncated"] or book["asks_truncated"],
                visible_at_ns=str(book["visible_at_ns"]), rules_version=str(o.rules.version)))
        return dict(discovery=copy.deepcopy(self.discovery_status), active_subscriptions=len(active), coverage=coverage,
                    scope_admission=scope_admission,
                    **({"shadow": shadow} if self.shadow_enabled else {}), routes=[
                        dict(venue=str(adapter.venue), requested_environment=environment, actual_environment=actual,
                             endpoint=url, products=list(adapter.products))
                        for adapter in self.adapters.values() for environment, (url, actual) in adapter.routes.items()],
                    failures=failures, observations=observations,
                    evidence=evidence, trading_qualified=False,
                    capture_storage=self.segments.status(),
                    evaluation=copy.deepcopy(self.evaluation.state),
                    missing_evaluation=list(self.evaluation.state["missing"]))

    def _run(self):
        while not self.closing.is_set() and not self.console.shutdown.is_set():
            # Consume notifications before collecting; completions during this pass
            # remain pending for the next pass.
            self.wake.clear()
            try:
                self.step(blocking=False)
            except Exception as error:
                self.next_request_at = None
                with self.console.lock:
                    self.console.stop()
                    self.console.errors.append(str(error)[:2048])
                    self.console.errors[:] = self.console.errors[-64:]
                    self.console.phase = "Faulted"
            # Keep the maintenance cadence for expiry, catalogue refresh and
            # changes to inputs that have no request completion to wake us.
            timeout = SCAN_MAINTENANCE_SECONDS
            if self.next_request_at is not None:
                timeout = min(timeout, max(0, self.next_request_at - time.monotonic()))
            if not self.closing.is_set():
                self.wake.wait(timeout)

    def close(self):
        self.closing.set()
        self.wake.set()
        self.console.close()
        for thread in self.discovery_threads:
            thread.join(timeout=30)
        if self.thread:
            self.thread.join(timeout=20)
            if self.thread.is_alive():
                raise OSError("public scanner worker did not stop")
        for stream in self.depth_streams.values():
            stream.changed.set()
        for stream in self.depth_streams.values():
            stream.thread.join()
        self.executor.shutdown(wait=True)
        with self.poll_lock:
            self._collect_samples()
            for identity in tuple(self.workers):
                self.release(identity)
        self.segments.close()
