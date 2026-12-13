const std = @import("std");
const canonical = @import("../model/canonical_event.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const history = @import("../persistence/business_history.zig");
const codec = @import("../persistence/snapshot_codec.zig");
const oms = @import("../execution/oms.zig");

test "third native fees and rebates preserve explicit opening ownership and incomplete valuation" {
    var projection: Projection = .{};
    try projection.openNativeBalances(&.{.{ .asset = 99, .atoms = 10_000 }});
    try projection.apply(.{ .fill = .{
        .identity = 1,
        .side = .buy,
        .product = .spot,
        .quantity = fixtureQuantity(1),
        .price = fixturePrice(100),
        .price_tick_value = fixtureAmount(1),
        .quantity_denominator = 1,
        .base_atom_value = .{ .asset = 2, .atoms = 1 },
        .native_fee = .{ .asset = 99, .atoms = 100 },
        .native_rebate = .{ .asset = 99, .atoms = 50 },
    } });
    try std.testing.expectEqual(@as(i128, -50), projection.portfolio.nativeAsset(99).?.balance_atoms);
    try std.testing.expectEqual(@as(i128, 9_950), projection.exchange.nativeAsset(99).?.balance_atoms);
    try std.testing.expectEqual(@as(i128, 100), projection.portfolio.nativeAsset(99).?.fee_atoms);
    try std.testing.expectEqual(@as(i128, 50), projection.portfolio.nativeAsset(99).?.rebate_atoms);
    try std.testing.expectEqual(@as(i128, 10_000), projection.treasury_native_assets[0].atoms);
    try std.testing.expect(!projection.reportingValuationComplete());
    try projection.assertClosed();
}

pub const max_facts = 32;
pub const max_ledger_transactions = 64;

pub const Instrument = canonical.InstrumentIdentity;
const settlement_asset: canonical.AssetIdentity = 1;
pub const Side = enum(u8) { buy, sell };
pub const FactKind = enum(u8) { fill, funding, forced_execution, account_snapshot, fee_adjustment };
pub const LedgerLayer = enum(u8) { portfolio, exchange };
pub const LedgerUnit = enum(u8) { settlement_atoms, base_atoms, swap_quantity, native_asset_atoms };
pub const LedgerAccount = enum(u8) { cash, spot_asset, swap_position, trade, fee_expense, rebate_income, funding_pnl, penalty_expense };
pub const max_postings = 4;

pub const Position = struct {
    quantity: i64 = 0,
    open_cost_atoms: i128 = 0,
};

pub const max_instrument_positions = canonical.max_instrument_definitions;
pub const InstrumentPosition = struct {
    instrument: Instrument = 0,
    product: canonical.Product = .spot,
    rules_version: u64 = 0,
    quantity_denominator: i64 = 0,
    quantity_numerator: i64 = 1,
    price_tick_atoms: i128 = 0,
    base_asset: canonical.AssetIdentity = 0,
    base_atoms_per_lot: i128 = 0,
    position: Position = .{},
    mark_price_atoms: i128 = 0,
    margin_ppm: i64 = 0,
    margin_rounding_atoms: i128 = 1,
    margin_atoms: i128 = 0,
    spot_asset_atoms: i128 = 0,
    base_fee_atoms: i128 = 0,
    base_rebate_atoms: i128 = 0,
};

pub const max_native_assets = canonical.max_asset_definitions;
pub const NativeAssetState = struct {
    asset: canonical.AssetIdentity = 0,
    balance_atoms: i128 = 0,
    fee_atoms: i128 = 0,
    rebate_atoms: i128 = 0,
};

pub const Layer = struct {
    active: bool = false,
    funded: bool = false,
    instrument_positions: [max_instrument_positions]InstrumentPosition = @splat(std.mem.zeroes(InstrumentPosition)),
    instrument_position_count: u8 = 0,
    native_assets: [max_native_assets]NativeAssetState = @splat(.{}),
    native_asset_count: u8 = 0,
    settlement_balance_atoms: i128 = 0,
    spot_asset_atoms: i128 = 0,
    spot: Position = .{},
    swap: Position = .{},
    margin_atoms: i128 = 0,
    base_fee_atoms: i128 = 0,
    base_rebate_atoms: i128 = 0,
    fee_atoms: i128 = 0,
    rebate_atoms: i128 = 0,
    funding_atoms: i128 = 0,
    penalty_atoms: i128 = 0,
    realized_pnl_atoms: i128 = 0,
    unrealized_pnl_atoms: i128 = 0,

    pub fn instrumentPosition(self: *const Layer, instrument: Instrument) ?InstrumentPosition {
        for (self.instrument_positions[0..self.instrument_position_count]) |entry|
            if (entry.instrument == instrument) return entry;
        return null;
    }

    pub fn positionForInstrument(self: *const Layer, instrument: Instrument) Position {
        return if (self.instrumentPosition(instrument)) |entry| entry.position else .{};
    }

    pub fn spotInventoryAtoms(self: *const Layer, asset: canonical.AssetIdentity) i128 {
        return if (self.nativeAsset(asset)) |entry| entry.balance_atoms else 0;
    }

    fn instrumentMutable(self: *Layer, instrument: Instrument, product: canonical.Product) !*InstrumentPosition {
        if (instrument == 0) return error.InvalidEconomicFact;
        for (self.instrument_positions[0..self.instrument_position_count]) |*entry| if (entry.instrument == instrument) {
            if (entry.product != product) return error.InvalidEconomicFact;
            return entry;
        };
        if (self.instrument_position_count == max_instrument_positions) return error.InstrumentPositionCapacityExceeded;
        const index = self.instrument_position_count;
        self.instrument_position_count += 1;
        self.instrument_positions[index] = .{ .instrument = instrument, .product = product };
        return &self.instrument_positions[index];
    }

    fn refreshPositions(self: *Layer) !void {
        self.margin_atoms = 0;
        self.unrealized_pnl_atoms = 0;
        var spot_seen = false;
        var swap_seen = false;
        for (self.instrument_positions[0..self.instrument_position_count]) |entry| {
            self.margin_atoms = try std.math.add(i128, self.margin_atoms, entry.margin_atoms);
            if (entry.mark_price_atoms != 0)
                self.unrealized_pnl_atoms = try std.math.add(i128, self.unrealized_pnl_atoms, try unrealized(entry.position, try std.math.mul(i128, entry.mark_price_atoms, entry.quantity_numerator), entry.quantity_denominator));
            if (entry.product == .spot and !spot_seen) {
                spot_seen = true;
                self.spot = entry.position;
                self.spot_asset_atoms = self.spotInventoryAtoms(entry.base_asset);
                self.base_fee_atoms = entry.base_fee_atoms;
                self.base_rebate_atoms = entry.base_rebate_atoms;
            } else if (entry.product == .isolated_linear and !swap_seen) {
                swap_seen = true;
                self.swap = entry.position;
            }
        }
    }

    pub fn nativeAsset(self: *const Layer, asset: canonical.AssetIdentity) ?NativeAssetState {
        for (self.native_assets[0..self.native_asset_count]) |entry| if (entry.asset == asset) return entry;
        return null;
    }

    fn nativeAssetMutable(self: *Layer, asset: canonical.AssetIdentity) !*NativeAssetState {
        if (asset == 0) return error.InvalidEconomicFact;
        for (self.native_assets[0..self.native_asset_count]) |*entry| if (entry.asset == asset) return entry;
        if (self.native_asset_count == max_native_assets) return error.NativeAssetCapacityExceeded;
        self.native_assets[self.native_asset_count] = .{ .asset = asset };
        self.native_asset_count += 1;
        return &self.native_assets[self.native_asset_count - 1];
    }
};

pub const LedgerTransaction = struct {
    portfolio: u128 = 0,
    source_identity: u64,
    kind: FactKind,
    layer: LedgerLayer,
    postings: [max_postings]LedgerPosting = undefined,
    posting_count: u8,
};

pub const LedgerPosting = struct { account: LedgerAccount, unit: LedgerUnit, asset: canonical.AssetIdentity = 0, amount: i128 };

/// Lifecycle ledger facts that are not represented by a market transaction
/// posting. Kept inside the economic projection so TradingShard has no second
/// ledger state to synchronize.
pub const LedgerSummary = struct {
    transaction_count: u64 = 0,
    portfolio_transfer_count: u64 = 0,
    portfolio_debits_atoms: i128 = 0,
    portfolio_credits_atoms: i128 = 0,
    exchange_debits_atoms: i128 = 0,
    exchange_credits_atoms: i128 = 0,
    projections_complete: bool = false,
};

pub const Fill = struct {
    /// Derived by TradingShard only after authenticated owned-residual consumption.
    inventory_only_lots: i64 = 0,
    identity: u64,
    order_id: u64 = 0,
    side: Side,
    quantity: canonical.InstrumentQuantity,
    price: canonical.InstrumentPrice,
    price_tick_value: canonical.AssetAmount,
    quantity_denominator: i64,
    quantity_numerator: i64 = 1,
    fee: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 },
    rebate: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 },
    base_atom_value: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 },
    base_fee: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 },
    base_rebate: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 },
    native_fee: ?canonical.AssetAmount = null,
    native_rebate: ?canonical.AssetAmount = null,
    portfolio_margin_ppm: i64 = 0,
    exchange_margin_ppm: i64 = 0,
    margin_rounding_atoms: i128 = 1,
    product: canonical.Product,
};

pub const FundingSettlement = struct {
    identity: u64,
    amount: canonical.AssetAmount,
    canonical_digest: ?[32]u8 = null,
    portfolio_ownership_proven: bool = false,
};

pub const VenueForcedExecution = struct {
    identity: u64,
    source_identity: u128 = 0,
    side: Side,
    quantity: canonical.InstrumentQuantity,
    price: canonical.InstrumentPrice,
    price_tick_value: canonical.AssetAmount,
    quantity_denominator: i64,
    quantity_numerator: i64 = 1,
    fee: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 },
    penalty: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 },
    expected_realized_pnl_atoms: ?i128 = null,
    portfolio_margin_ppm: i64 = 0,
    exchange_margin_ppm: i64 = 0,
    margin_rounding_atoms: i128 = 1,
    product: canonical.Product,
};

pub const MarkPrice = struct {
    instrument: Instrument = 0,
    product: canonical.Product,
    quantity_numerator: i64 = 1,
    price_atoms: i128,
    quantity_denominator: i64,
};

pub const AccountSnapshot = struct {
    identity: u64,
    balance: canonical.AssetAmount,
    spot_asset_atoms: i128,
    swap_position_quantity: i64,
    margin: canonical.AssetAmount,
};

pub const Event = union(enum) {
    fill: Fill,
    funding_settlement: FundingSettlement,
    venue_forced_execution: VenueForcedExecution,
    account_snapshot: AccountSnapshot,
    mark_price: MarkPrice,
};

const SeenFact = struct {
    identity: u64,
    kind: FactKind,
    fingerprint: u64,
    canonical_digest: ?[32]u8 = null,
};

pub const CanonicalFactEvidence = struct {
    identity: u64,
    order_id: u64,
    quantity: i64,
    digest: [Sha256.digest_length]u8,
};

pub const FeeOrigin = canonical.FeeOrigin;
pub const FeeRevision = struct { adjustment: canonical.FeeAdjustment, digest: history.Digest };

pub const FillSource = struct {
    cycle_first_sequence: u64 = 0,
    canonical_fill: ?canonical.Fill = null,
    core_payload_len: u16 = 0,
    core_payload_bytes: [256]u8 = @splat(0),
    exchange_account: u128 = 0,
    portfolio: u128 = 0,
    strategy: u128 = 0,
};
pub const AppliedFill = struct {
    fill: Fill,
    source: FillSource = .{},
    payload_digest: history.Digest,
    canonical_accounted: bool = false,
};
pub const OrderFillTotal = struct { order_id: u64, quantity: i64, archived_quantity: i64 = 0 };
pub const FillArchiveRecord = struct {
    applied: AppliedFill,
    ledger: [max_ledger_transactions]LedgerTransaction = undefined,
    ledger_count: u8 = 0,
};
pub const FillArchiveQualification = struct {
    origin: history.Origin,
    barrier: u64,
    projection_digest: history.Digest,
    record: FillArchiveRecord,

    pub fn digest(self: *const @This()) history.Digest {
        var bytes: [history.max_record_bytes]u8 = undefined;
        return history.hash(codec.encodeBare(&bytes, self.*) catch unreachable);
    }
};

pub const FundingCoreTimes = struct {
    source: u64,
    receive: u64,
    monotonic: u64,
    wall: u64,
    presence: @import("../persistence/journal.zig").TimePresence,
};
pub const FundingOwnership = struct {
    binding: @import("../trading/deployment_allocation.zig").BindingRecord,
    account: u128,
    instrument: u128,
    source_identity: u128,
    source_digest: [32]u8,
};
pub const FundingSource = struct {
    ownership: ?FundingOwnership = null,
    canonical_funding: ?canonical.FundingSettlement = null,
    canonical_envelope: ?canonical.EventEnvelope = null,
    core_event_identity: u64 = 0,
    core_times: ?FundingCoreTimes = null,
    audit_time_utc_ns: ?u64 = null,
    core_payload_len: u16 = 0,
    core_payload_bytes: [256]u8 = @splat(0),
    exchange_account: u128 = 0,
    portfolio: u128 = 0,
    strategy: u128 = 0,
    instrument: canonical.InstrumentIdentity = 0,
    rules_version: u64 = 0,
    exchange_time_utc_ns: ?u64 = null,
    received_time_utc_ns: u64 = 0,
    received_monotonic_ns: u64 = 0,
};
pub const AppliedFunding = struct {
    funding: FundingSettlement,
    portfolio_applied: bool,
    source: FundingSource = .{},
    source_digest: history.Digest,
    payload_digest: history.Digest,
};
pub const FundingArchiveRecord = struct {
    applied: AppliedFunding,
    ledger: [max_ledger_transactions]LedgerTransaction = undefined,
    ledger_count: u8 = 0,
};
pub const FundingArchiveQualification = struct {
    origin: history.Origin,
    barrier: u64,
    projection_digest: history.Digest,
    record: FundingArchiveRecord,

    pub fn digest(self: *const @This()) history.Digest {
        var bytes: [history.max_record_bytes]u8 = undefined;
        return history.hash(codec.encodeBare(&bytes, self.*) catch unreachable);
    }
};

pub const ForcedSource = struct {
    core_event_identity: u64 = 0,
    core_times: ?FundingCoreTimes = null,
    core_payload_len: u16 = 0,
    core_payload_bytes: [2048]u8 = @splat(0),
    accepted_input_digest: history.Digest = @splat(0),
    exchange_account: u128 = 0,
    portfolio: u128 = 0,
    strategy: u128 = 0,
    instrument: canonical.InstrumentIdentity = 0,
    rules_version: u64 = 0,
};
pub const ForcedLayerState = struct {
    instrument_position: ?InstrumentPosition,
    balance_atoms: i128,
    margin_atoms: i128,
    realized_pnl_atoms: i128,
    unrealized_pnl_atoms: i128,
    fee_atoms: i128,
    penalty_atoms: i128,
};
pub const AppliedForcedExecution = struct {
    forced: VenueForcedExecution,
    portfolio_applied: bool,
    source: ForcedSource = .{},
    source_digest: history.Digest,
    payload_digest: history.Digest,
    before: [2]ForcedLayerState,
    after: [2]ForcedLayerState,
    ledger_digest: history.Digest,
    ledger_count: u8,
};
/// The Owner independently authenticates the complete coordinator source record,
/// exact allocation slice and every durable acknowledgement before supplying
/// this binding. A root supplied by an arbitrary caller is not closure proof.
pub const ForcedArchiveClosure = struct {
    source_identity: u128,
    coordinator_root: history.Root,
    source_record_digest: history.Digest,
};
pub const ForcedArchiveRecord = struct {
    applied: AppliedForcedExecution,
    ledger: [max_ledger_transactions]LedgerTransaction = undefined,
    ledger_count: u8 = 0,
};
pub const ForcedArchiveQualification = struct {
    origin: history.Origin,
    barrier: u64,
    projection_digest: history.Digest,
    closure: ForcedArchiveClosure,
    record: ForcedArchiveRecord,

    pub fn digest(self: *const @This()) history.Digest {
        var bytes: [history.max_record_bytes]u8 = undefined;
        return history.hash(codec.encodeBare(&bytes, self.*) catch unreachable);
    }
};

test "multiple portfolio fills retain opposing ownership" {
    var projection: Projection = .{};
    try projection.registerPortfolio(11);
    try projection.registerPortfolio(22);
    projection.portfolio.settlement_balance_atoms = 1000;
    projection.extra_portfolios[0].layer.settlement_balance_atoms = 1000;
    projection.exchange.settlement_balance_atoms = 2000;
    const a: Fill = .{ .identity = 1, .order_id = 1, .side = .buy, .quantity = fixtureQuantity(3), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .product = .isolated_linear, .fee = fixtureAmount(2) };
    var b = a;
    b.identity = 2;
    b.order_id = 2;
    b.side = .sell;
    b.quantity = fixtureQuantity(1);
    _ = try projection.applyCanonicalFillWithSource(a, coreFillDigest(a), .{ .portfolio = 11 });
    _ = try projection.applyCanonicalFillWithSource(b, coreFillDigest(b), .{ .portfolio = 22 });
    try std.testing.expectEqual(@as(i64, 3), projection.portfolioLayer(11).?.swap.quantity);
    try std.testing.expectEqual(@as(i64, -1), projection.portfolioLayer(22).?.swap.quantity);
    try std.testing.expectEqual(@as(i64, 2), projection.exchange.swap.quantity);
    try std.testing.expectEqual(@as(i128, 2), projection.portfolioLayer(22).?.fee_atoms);
    try projection.assertClosed();
    var c = b;
    c.identity = 3;
    c.order_id = 3;
    c.price = fixturePrice(120);
    const treasury = projection.treasury_settlement_atoms;
    _ = try projection.applyCanonicalFillWithSource(c, coreFillDigest(c), .{ .portfolio = 22 });
    try std.testing.expectEqual(treasury, projection.treasury_settlement_atoms);
    try std.testing.expectEqual(@as(i128, 20), projection.netting_settlement_atoms);
    try projection.apply(.{ .mark_price = .{ .instrument = c.quantity.instrument, .product = .isolated_linear, .price_atoms = 120, .quantity_denominator = 1 } });
    const owned_equity = projection.portfolio.settlement_balance_atoms + projection.portfolio.unrealized_pnl_atoms + projection.extra_portfolios[0].layer.settlement_balance_atoms + projection.extra_portfolios[0].layer.unrealized_pnl_atoms;
    try std.testing.expectEqual(owned_equity + projection.treasury_settlement_atoms, projection.exchange.settlement_balance_atoms + projection.exchange.unrealized_pnl_atoms);
    const stable = projection.digest();
    var corrupt = projection;
    corrupt.extra_portfolios[0].layer.settlement_balance_atoms += 1;
    corrupt.netting_settlement_atoms -= 1;
    try std.testing.expectError(error.EconomicLayerMismatch, corrupt.assertClosed());
    try std.testing.expect(!try projection.applyCanonicalFillWithSource(c, coreFillDigest(c), .{ .portfolio = 22 }));
    try std.testing.expectError(error.ConflictingEconomicIdentity, projection.applyCanonicalFillWithSource(c, coreFillDigest(c), .{ .portfolio = 11 }));
    try std.testing.expectEqualSlices(u8, &stable, &projection.digest());
    for (projection.ledger[0..projection.ledger_count]) |entry| if (entry.layer == .portfolio) {
        try std.testing.expectEqual(if (entry.source_identity == 1) @as(u128, 11) else @as(u128, 22), entry.portfolio);
    };
}

pub const PortfolioLayer = struct { identity: u128 = 0, layer: Layer = .{} };
pub const Projection = struct {
    primary_portfolio_identity: u128 = 0,
    extra_portfolios: [3]PortfolioLayer = @splat(.{}),
    extra_portfolio_count: u8 = 0,

    treasury_native_assets: [max_native_assets]canonical.AssetAmount = @splat(.{ .asset = 0, .atoms = 0 }),
    treasury_native_asset_count: u8 = 0,
    suspense_native_assets: [max_native_assets]canonical.AssetAmount = @splat(.{ .asset = 0, .atoms = 0 }),
    suspense_native_asset_count: u8 = 0,
    settlement_asset: canonical.AssetIdentity = settlement_asset,
    base_asset: canonical.AssetIdentity = 0,
    portfolio: Layer = .{},
    exchange: Layer = .{},
    treasury_settlement_atoms: i128 = 0,
    netting_settlement_atoms: i128 = 0,
    suspense_settlement_atoms: i128 = 0,
    reconciliation_break: bool = false,
    reconciliation_break_identity: u64 = 0,
    reconciliation_break_identities: [max_facts]u64 = undefined,
    reconciliation_break_count: u8 = 0,
    seen: [max_facts]SeenFact = undefined,
    seen_count: u8 = 0,
    // shortcut: adjusted Fill provenance and revisions remain resident; add authenticated retirement before 32 revisions.
    fee_origins: [max_facts]FeeOrigin = @splat(std.mem.zeroes(FeeOrigin)),
    fee_origin_count: u8 = 0,
    fee_revisions: [max_facts]FeeRevision = @splat(std.mem.zeroes(FeeRevision)),
    fee_revision_count: u8 = 0,
    canonical_fill_evidence: [max_facts]CanonicalFactEvidence = undefined,
    canonical_fill_evidence_count: u8 = 0,
    ledger: [max_ledger_transactions]LedgerTransaction = undefined,
    ledger_count: u8 = 0,
    ledger_summary: LedgerSummary = .{},
    applied_fills: [max_facts]AppliedFill = undefined,
    applied_fill_count: u8 = 0,
    applied_fill_totals: [oms.max_orders]OrderFillTotal = undefined,
    applied_fill_total_count: u16 = 0,
    archived_fill_count: u64 = 0,
    applied_fundings: [max_facts]AppliedFunding = undefined,
    applied_funding_count: u8 = 0,
    archived_funding_count: u64 = 0,
    cumulative_funding_absolute_atoms: i128 = 0,
    archived_funding_absolute_atoms: i128 = 0,
    applied_forced_executions: [max_facts]AppliedForcedExecution = undefined,
    applied_forced_execution_count: u8 = 0,
    cumulative_forced_count: u64 = 0,
    archived_forced_count: u64 = 0,
    spot_mark_price_atoms: i128 = 0,
    swap_mark_price_atoms: i128 = 0,
    spot_quantity_denominator: i64 = 0,
    spot_quantity_numerator: i64 = 1,
    swap_quantity_denominator: i64 = 0,
    swap_quantity_numerator: i64 = 1,

    pub fn apply(self: *Projection, event: Event) !void {
        _ = try self.applyChanged(event);
    }

    pub fn registerPortfolio(self: *Projection, identity: u128) !void {
        if (identity == 0) return error.InvalidEconomicFact;
        if (self.primary_portfolio_identity == 0) {
            self.primary_portfolio_identity = identity;
            return;
        }
        if (self.portfolioLayer(identity) != null) return;
        if (self.extra_portfolio_count == self.extra_portfolios.len) return error.EconomicFactCapacityExceeded;
        var index: usize = self.extra_portfolio_count;
        while (index > 0 and self.extra_portfolios[index - 1].identity > identity) : (index -= 1) {
            self.extra_portfolios[index] = self.extra_portfolios[index - 1];
        }
        self.extra_portfolios[index] = .{ .identity = identity };
        self.extra_portfolio_count += 1;
    }

    pub fn portfolioLayer(self: *const Projection, identity: u128) ?*const Layer {
        if (identity == self.primary_portfolio_identity or self.primary_portfolio_identity == 0) return &self.portfolio;
        for (self.extra_portfolios[0..self.extra_portfolio_count]) |*entry| if (entry.identity == identity) return &entry.layer;
        return null;
    }

    pub fn portfolioLayerMutable(self: *Projection, identity: u128) !*Layer {
        if (identity == self.primary_portfolio_identity or self.primary_portfolio_identity == 0) return &self.portfolio;
        for (self.extra_portfolios[0..self.extra_portfolio_count]) |*entry| if (entry.identity == identity) return &entry.layer;
        return error.UnknownPortfolio;
    }

    fn attributeLedger(self: *Projection, start: usize, portfolio: u128) void {
        for (self.ledger[start..self.ledger_count]) |*entry| if (entry.layer == .portfolio) {
            entry.portfolio = portfolio;
        };
    }

    pub fn transferForPortfolio(self: *Projection, identity: u128, amount: i128) !void {
        if (amount <= 0 or amount > self.treasury_settlement_atoms) return error.InvalidEconomicFact;
        const layer = try self.portfolioLayerMutable(identity);
        layer.settlement_balance_atoms = try std.math.add(i128, layer.settlement_balance_atoms, amount);
        self.treasury_settlement_atoms -= amount;
    }

    pub fn openNativeBalances(self: *Projection, balances: []const canonical.AssetAmount) !void {
        if (balances.len > max_native_assets or self.treasury_native_asset_count != 0 or self.exchange.native_asset_count != 0)
            return error.InvalidOpeningBalance;
        var candidate = self.*;
        for (balances, 0..) |balance, index| {
            if (balance.asset == 0 or balance.asset == self.settlement_asset or balance.asset == self.base_asset or balance.atoms < 0)
                return error.InvalidOpeningBalance;
            for (balances[0..index]) |prior| if (prior.asset == balance.asset) return error.InvalidOpeningBalance;
            (try candidate.exchange.nativeAssetMutable(balance.asset)).balance_atoms = balance.atoms;
            _ = try candidate.portfolio.nativeAssetMutable(balance.asset);
            candidate.treasury_native_assets[index] = balance;
        }
        candidate.treasury_native_asset_count = @intCast(balances.len);
        try candidate.assertClosed();
        self.* = candidate;
    }

    pub fn reportingValuationComplete(self: *const Projection) bool {
        for (self.exchange.native_assets[0..self.exchange.native_asset_count]) |entry| {
            var spot_asset = false;
            for (self.exchange.instrument_positions[0..self.exchange.instrument_position_count]) |position|
                if (position.product == .spot and position.base_asset == entry.asset) {
                    spot_asset = true;
                };
            if (!spot_asset and (entry.balance_atoms != 0 or entry.fee_atoms != 0 or entry.rebate_atoms != 0)) return false;
        }
        return true;
    }

    pub fn applyChanged(self: *Projection, event: Event) !bool {
        const before = self.digest();
        var candidate = self.*;
        try candidate.applyEvent(event);
        try candidate.assertClosed();
        self.* = candidate;
        return !std.mem.eql(u8, &before, &self.digest());
    }

    pub const CanonicalFillIdentity = enum { unknown, duplicate };

    /// Canonical fill identity lives in this projection. TradingShard must not
    /// keep a second last-fill scalar, and duplicate identity is independent of
    /// later OMS remaining quantity.
    pub fn lookupCanonicalFill(
        self: *const Projection,
        identity: u64,
        payload_digest: [Sha256.digest_length]u8,
    ) !CanonicalFillIdentity {
        for (self.canonical_fill_evidence[0..self.canonical_fill_evidence_count]) |known| {
            if (known.identity != identity) continue;
            if (!std.mem.eql(u8, &known.digest, &payload_digest)) return error.ConflictingEconomicIdentity;
            return .duplicate;
        }
        return .unknown;
    }

    pub fn feeOrigin(self: *const Projection, identity: u128) ?FeeOrigin {
        for (self.applied_fills[0..self.applied_fill_count]) |applied| if (applied.source.canonical_fill) |original| {
            if (original.identity == identity) return .{ .original = original, .portfolio = applied.source.portfolio, .strategy = applied.source.strategy, .cycle_first_sequence = applied.source.cycle_first_sequence };
        };
        for (self.fee_origins[0..self.fee_origin_count]) |origin| if (origin.original.identity == identity) return origin;
        return null;
    }

    pub fn lookupFeeRevision(self: *const Projection, identity: u128, digest_value: history.Digest) !bool {
        for (self.fee_revisions[0..self.fee_revision_count]) |revision| if (revision.adjustment.identity == identity) {
            if (!std.mem.eql(u8, &revision.digest, &digest_value)) return error.ConflictingEconomicIdentity;
            return true;
        };
        return false;
    }

    pub fn applyFeeAdjustment(self: *Projection, adjustment: canonical.FeeAdjustment, digest_value: history.Digest) !bool {
        var candidate = self.*;
        const changed = try candidate.applyFeeAdjustmentInner(adjustment, digest_value);
        self.* = candidate;
        return changed;
    }

    fn applyFeeAdjustmentInner(self: *Projection, adjustment: canonical.FeeAdjustment, digest_value: history.Digest) !bool {
        if (try self.lookupFeeRevision(adjustment.identity, digest_value)) return false;
        for (self.fee_revisions[0..self.fee_revision_count]) |revision| if (revision.adjustment.source.stream == adjustment.source.stream and revision.adjustment.source.sequence == adjustment.source.sequence) return error.ConflictingEconomicIdentity;
        const origin = self.feeOrigin(adjustment.fill_identity) orelse return error.MissingFeeOrigin;
        if (adjustment.identity == 0 or adjustment.source_version == 0 or adjustment.new_fee.atoms < 0 or
            adjustment.new_fee.asset == 0 or adjustment.exchange_account != origin.original.exchange_account or
            adjustment.portfolio != origin.portfolio or adjustment.strategy != origin.strategy or
            adjustment.cycle_first_sequence != origin.cycle_first_sequence) return error.InvalidEconomicFact;
        var version: u64 = 0;
        var previous_fee = origin.original.fee orelse return error.MissingFillFee;
        for (self.fee_revisions[0..self.fee_revision_count]) |revision| if (revision.adjustment.fill_identity == adjustment.fill_identity) {
            version = revision.adjustment.source_version;
            previous_fee = revision.adjustment.new_fee;
        };
        if (adjustment.previous_fee_version != version or adjustment.source_version != try std.math.add(u64, version, 1)) return error.InvalidFeeVersion;
        if (self.fee_revision_count == max_facts) return error.EconomicFactCapacityExceeded;
        var retained = false;
        for (self.fee_origins[0..self.fee_origin_count]) |known| if (known.original.identity == origin.original.identity) {
            retained = true;
        };
        if (!retained) {
            if (self.fee_origin_count == max_facts) return error.EconomicFactCapacityExceeded;
            self.fee_origins[self.fee_origin_count] = origin;
            self.fee_origin_count += 1;
        }
        const identity = std.math.cast(u64, adjustment.identity) orelse return error.IdentityOutOfRange;
        try self.adjustFeeCharge(identity, origin.portfolio, origin.original.instrument, previous_fee, false);
        try self.adjustFeeCharge(identity, origin.portfolio, origin.original.instrument, adjustment.new_fee, true);
        self.fee_revisions[self.fee_revision_count] = .{ .adjustment = adjustment, .digest = digest_value };
        self.fee_revision_count += 1;
        try self.assertClosed();
        return true;
    }

    fn adjustFeeCharge(self: *Projection, identity: u64, portfolio: u128, instrument: Instrument, amount: canonical.AssetAmount, debit: bool) !void {
        if (amount.atoms == 0) return;
        const expense = if (debit) amount.atoms else try std.math.sub(i128, 0, amount.atoms);
        const delta = try std.math.sub(i128, 0, expense);
        const owned = try self.portfolioLayerMutable(portfolio);
        const start = self.ledger_count;
        for ([_]*Layer{ owned, &self.exchange }, [_]LedgerLayer{ .portfolio, .exchange }) |layer, label| {
            if (amount.asset == self.settlement_asset) {
                layer.settlement_balance_atoms = try std.math.add(i128, layer.settlement_balance_atoms, delta);
                layer.fee_atoms = try std.math.add(i128, layer.fee_atoms, expense);
                try self.appendLedger(identity, .fee_adjustment, label, .fee_expense, delta);
            } else {
                const native = try layer.nativeAssetMutable(amount.asset);
                native.balance_atoms = try std.math.add(i128, native.balance_atoms, delta);
                var base = false;
                for (layer.instrument_positions[0..layer.instrument_position_count]) |*position| if (position.instrument == instrument and position.product == .spot and position.base_asset == amount.asset) {
                    position.spot_asset_atoms = try std.math.add(i128, position.spot_asset_atoms, delta);
                    position.base_fee_atoms = try std.math.add(i128, position.base_fee_atoms, expense);
                    base = true;
                };
                if (base) try self.appendSpotChargeLedger(identity, .fee_adjustment, label, .fee_expense, amount.asset, delta) else {
                    native.fee_atoms = try std.math.add(i128, native.fee_atoms, expense);
                    try self.appendNativeChargeLedger(identity, .fee_adjustment, label, .fee_expense, amount.asset, delta);
                }
            }
            try layer.refreshPositions();
        }
        self.attributeLedger(start, portfolio);
    }

    pub fn appliedCanonicalFillQuantity(self: *const Projection, order_id: u64) !i64 {
        for (self.applied_fill_totals[0..self.applied_fill_total_count]) |known|
            if (known.order_id == order_id) return known.quantity;
        return 0;
    }

    /// Reattributes existing owned inventory; native balances and historical fills do not change.
    pub fn transferSpotInventory(self: *Projection, from: Instrument, to: ?Instrument, asset: u64, atoms: i128) !void {
        return self.transferSpotInventoryForPortfolio(self.primary_portfolio_identity, from, to, asset, atoms);
    }

    pub fn transferSpotInventoryForPortfolio(self: *Projection, portfolio: u128, from: Instrument, to: ?Instrument, asset: u64, atoms: i128) !void {
        if (atoms == 0 or (to != null and to.? == from)) return;
        const owned = try self.portfolioLayerMutable(portfolio);
        for ([_]*Layer{ owned, &self.exchange }) |layer| {
            const source = try layer.instrumentMutable(from, .spot);
            if (source.base_asset != asset) return error.InvalidEconomicFact;
            source.spot_asset_atoms = try std.math.sub(i128, source.spot_asset_atoms, atoms);
            if (to) |target| {
                const destination = try layer.instrumentMutable(target, .spot);
                if (destination.base_asset != 0 and destination.base_asset != asset) return error.InvalidEconomicFact;
                destination.spot_asset_atoms = try std.math.add(i128, destination.spot_asset_atoms, atoms);
            }
            try layer.refreshPositions();
        }
    }

    pub fn applyCanonicalFill(self: *Projection, fill: Fill, payload_digest: [Sha256.digest_length]u8) !bool {
        return self.applyCanonicalFillWithSource(fill, payload_digest, .{});
    }

    pub fn applyCanonicalFillWithSource(self: *Projection, fill: Fill, payload_digest: history.Digest, source: FillSource) !bool {
        return self.applyCanonicalFillForRun(fill, payload_digest, source, false);
    }

    pub fn applyCanonicalFillForRun(self: *Projection, fill: Fill, payload_digest: history.Digest, source: FillSource, shadow: bool) !bool {
        if (source.core_payload_len > source.core_payload_bytes.len or
            !std.mem.allEqual(u8, source.core_payload_bytes[source.core_payload_len..], 0) or
            (source.canonical_fill != null and source.core_payload_len != 0)) return error.InvalidEconomicFact;
        if (source.canonical_fill) |original| {
            var bytes: [4096]u8 = undefined;
            const encoded = try @import("../persistence/canonical_event_codec.zig").encodePayload(&bytes, .{ .fill = original });
            if (original.identity != fill.identity or original.order != fill.order_id or
                original.exchange_account != source.exchange_account or original.instrument != fill.quantity.instrument or
                !std.meta.eql(original.quantity, fill.quantity) or !std.meta.eql(original.price, fill.price) or
                @intFromEnum(original.side) != @intFromEnum(fill.side) or !std.mem.eql(u8, &history.hash(encoded), &payload_digest)) return error.InvalidEconomicFact;
        }
        switch (try self.lookupCanonicalFill(fill.identity, payload_digest)) {
            .duplicate => {
                for (self.applied_fills[0..self.applied_fill_count]) |applied| if (applied.fill.identity == fill.identity and !std.meta.eql(applied.source, source)) return error.ConflictingEconomicIdentity;
                return false;
            },
            .unknown => {},
        }
        var candidate = self.*;
        if (candidate.canonical_fill_evidence_count == candidate.canonical_fill_evidence.len)
            return error.EconomicFactCapacityExceeded;
        const before = candidate.digest();
        const ledger_start = candidate.ledger_count;
        try candidate.applyMirroredFillForPortfolio(fill, .fill, source.portfolio, shadow);
        candidate.attributeLedger(ledger_start, source.portfolio);
        const changed = !std.mem.eql(u8, &before, &candidate.digest());
        const quantity = std.math.cast(i64, fill.quantity.lots) orelse return error.Overflow;
        if (fill.order_id == 0 or quantity <= 0) return error.InvalidEconomicFact;
        candidate.canonical_fill_evidence[candidate.canonical_fill_evidence_count] = .{
            .identity = fill.identity,
            .order_id = fill.order_id,
            .quantity = quantity,
            .digest = payload_digest,
        };
        candidate.canonical_fill_evidence_count += 1;
        var found = false;
        for (candidate.applied_fill_totals[0..candidate.applied_fill_total_count]) |*known| {
            if (known.order_id != fill.order_id) continue;
            known.quantity = try std.math.add(i64, known.quantity, quantity);
            found = true;
            break;
        }
        if (!found) {
            if (candidate.applied_fill_total_count == candidate.applied_fill_totals.len) return error.EconomicFactCapacityExceeded;
            candidate.applied_fill_totals[candidate.applied_fill_total_count] = .{ .order_id = fill.order_id, .quantity = quantity };
            candidate.applied_fill_total_count += 1;
        }
        for (candidate.applied_fills[0..candidate.applied_fill_count]) |*applied| if (applied.fill.identity == fill.identity) {
            applied.source = source;
            applied.payload_digest = payload_digest;
            applied.canonical_accounted = true;
            break;
        };
        try candidate.assertClosed();
        self.* = candidate;
        return changed;
    }

    pub fn prepareFillArchive(self: *const Projection, identity: u64, origin: history.Origin, barrier: u64) !FillArchiveQualification {
        if (identity == 0 or barrier == 0 or !history.validOrigin(origin) or origin.stream.domain != .decision_log or origin.stream.id == 0 or
            self.reconciliation_break or self.suspense_settlement_atoms != 0 or self.suspense_native_asset_count != 0) return error.FillArchivePinned;
        var applied: ?AppliedFill = null;
        for (self.applied_fills[0..self.applied_fill_count]) |known| if (known.fill.identity == identity) {
            applied = known;
            break;
        };
        const known = applied orelse return error.UnknownEconomicFill;
        if ((origin.scope == .account and known.source.exchange_account != 0 and known.source.exchange_account != origin.account) or
            (origin.scope == .decision_domain and known.source.exchange_account == 0)) return error.InvalidFillArchiveOrigin;
        var result: FillArchiveQualification = .{ .origin = origin, .barrier = barrier, .projection_digest = self.digest(), .record = .{ .applied = known } };
        // Zero unused entries because the bare record codec includes the full bounded array.
        result.record.ledger = std.mem.zeroes(@TypeOf(result.record.ledger));
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind == .fill and transaction.source_identity == identity) {
            result.record.ledger[result.record.ledger_count] = transaction;
            result.record.ledger_count += 1;
        };
        if (result.record.ledger_count == 0) return error.IncompleteFillArchive;
        for (result.record.ledger[0..result.record.ledger_count]) |*transaction|
            @memset(transaction.postings[transaction.posting_count..], std.mem.zeroes(LedgerPosting));
        return result;
    }

    pub fn commitFillArchive(self: *Projection, qualification: FillArchiveQualification, receipt: history.Receipt, previous_root: ?history.Root) !void {
        const current = try self.prepareFillArchive(qualification.record.applied.fill.identity, qualification.origin, qualification.barrier);
        if (!std.mem.eql(u8, &current.digest(), &qualification.digest()) or receipt.root.barrier != qualification.barrier) return error.InvalidFillArchiveCommit;
        _ = try history.verifyReceipt(receipt, qualification.origin, qualification.digest(), previous_root);
        const archived_count = try std.math.add(u64, self.archived_fill_count, 1);
        const identity = qualification.record.applied.fill.identity;
        if (qualification.record.applied.canonical_accounted) {
            for (self.applied_fill_totals[0..self.applied_fill_total_count]) |*total| if (total.order_id == qualification.record.applied.fill.order_id) {
                total.archived_quantity = try std.math.add(i64, total.archived_quantity, std.math.cast(i64, qualification.record.applied.fill.quantity.lots) orelse return error.Overflow);
                break;
            };
        }
        var kept: u8 = 0;
        for (self.applied_fills[0..self.applied_fill_count]) |known| if (known.fill.identity != identity) {
            self.applied_fills[kept] = known;
            kept += 1;
        };
        self.applied_fill_count = kept;
        kept = 0;
        for (self.canonical_fill_evidence[0..self.canonical_fill_evidence_count]) |known| if (known.identity != identity) {
            self.canonical_fill_evidence[kept] = known;
            kept += 1;
        };
        self.canonical_fill_evidence_count = kept;
        kept = 0;
        for (self.seen[0..self.seen_count]) |known| if (known.kind != .fill or known.identity != identity) {
            self.seen[kept] = known;
            kept += 1;
        };
        self.seen_count = kept;
        kept = 0;
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind != .fill or transaction.source_identity != identity) {
            self.ledger[kept] = transaction;
            kept += 1;
        };
        self.ledger_count = kept;
        self.archived_fill_count = archived_count;
    }

    pub fn applyFundingWithSource(self: *Projection, funding: FundingSettlement, source: FundingSource) !bool {
        try validateFundingSource(funding, source);
        var candidate = self.*;
        const before_count = candidate.applied_funding_count;
        const owned = if (source.ownership == null) &candidate.portfolio else try candidate.portfolioLayerMutable(source.portfolio);
        const selected_extra = owned != &candidate.portfolio;
        if (selected_extra) std.mem.swap(Layer, &candidate.portfolio, owned);
        const ledger_start = candidate.ledger_count;
        try candidate.applyFunding(funding, source.ownership != null);
        if (selected_extra) std.mem.swap(Layer, &candidate.portfolio, owned);
        candidate.attributeLedger(ledger_start, source.portfolio);
        if (candidate.applied_funding_count == before_count) {
            for (candidate.applied_fundings[0..candidate.applied_funding_count]) |known| if (known.funding.identity == funding.identity) {
                if (!std.meta.eql(known.source, source)) return error.ConflictingEconomicIdentity;
            };
            return false;
        }
        var applied = &candidate.applied_fundings[candidate.applied_funding_count - 1];
        applied.source = source;
        applied.source_digest = try fundingSourceDigest(funding, source);
        try candidate.assertClosed();
        self.* = candidate;
        return true;
    }

    pub fn prepareFundingArchive(self: *const Projection, identity: u64, origin: history.Origin, barrier: u64) !FundingArchiveQualification {
        if (identity == 0 or barrier == 0 or !history.validOrigin(origin) or origin.stream.domain != .decision_log or origin.stream.id == 0 or
            self.reconciliation_break or self.suspense_settlement_atoms != 0 or self.suspense_native_asset_count != 0) return error.FundingArchivePinned;
        var applied: ?AppliedFunding = null;
        for (self.applied_fundings[0..self.applied_funding_count]) |known| if (known.funding.identity == identity) {
            applied = known;
            break;
        };
        const known = applied orelse return error.UnknownEconomicFunding;
        if (!known.funding.portfolio_ownership_proven or !known.portfolio_applied or known.source.received_time_utc_ns == 0 or known.source.received_monotonic_ns == 0 or known.source.exchange_time_utc_ns == null or known.source.exchange_time_utc_ns.? == 0 or
            known.source.exchange_account == 0 or known.source.portfolio == 0 or (known.source.strategy == 0 and known.source.ownership == null) or known.source.instrument == 0 or known.source.rules_version == 0 or
            (known.source.canonical_funding == null and known.source.core_payload_len == 0)) return error.FundingArchivePinned;
        if (known.source.canonical_funding == null and (known.source.core_event_identity == 0 or known.source.core_times == null)) return error.FundingArchivePinned;
        if ((origin.scope == .account and known.source.exchange_account != origin.account) or known.source.exchange_account == 0) return error.InvalidFundingArchiveOrigin;
        try self.assertClosed();
        var result: FundingArchiveQualification = .{ .origin = origin, .barrier = barrier, .projection_digest = self.digest(), .record = .{ .applied = known } };
        result.record.ledger = std.mem.zeroes(@TypeOf(result.record.ledger));
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind == .funding and transaction.source_identity == identity) {
            result.record.ledger[result.record.ledger_count] = transaction;
            result.record.ledger_count += 1;
        };
        if (result.record.ledger_count != (if (known.funding.amount.atoms == 0) @as(u8, 0) else @as(u8, 2))) return error.IncompleteFundingArchive;
        for (result.record.ledger[0..result.record.ledger_count]) |*transaction|
            @memset(transaction.postings[transaction.posting_count..], std.mem.zeroes(LedgerPosting));
        return result;
    }

    pub fn commitFundingArchive(self: *Projection, qualification: FundingArchiveQualification, receipt: history.Receipt, previous_root: ?history.Root) !void {
        const current = try self.prepareFundingArchive(qualification.record.applied.funding.identity, qualification.origin, qualification.barrier);
        if (!std.mem.eql(u8, &current.digest(), &qualification.digest()) or receipt.root.barrier != qualification.barrier) return error.InvalidFundingArchiveCommit;
        _ = try history.verifyReceipt(receipt, qualification.origin, qualification.digest(), previous_root);
        const archived_count = try std.math.add(u64, self.archived_funding_count, 1);
        const identity = qualification.record.applied.funding.identity;
        var kept: u8 = 0;
        for (self.applied_fundings[0..self.applied_funding_count]) |known| if (known.funding.identity != identity) {
            self.applied_fundings[kept] = known;
            kept += 1;
        };
        self.applied_funding_count = kept;
        kept = 0;
        for (self.seen[0..self.seen_count]) |known| if (known.kind != .funding or known.identity != identity) {
            self.seen[kept] = known;
            kept += 1;
        };
        self.seen_count = kept;
        kept = 0;
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind != .funding or transaction.source_identity != identity) {
            self.ledger[kept] = transaction;
            kept += 1;
        };
        self.ledger_count = kept;
        self.archived_funding_count = archived_count;
        self.archived_funding_absolute_atoms = try std.math.add(i128, self.archived_funding_absolute_atoms, try fundingAbsoluteAmount(qualification.record.applied.funding));
    }

    pub fn applyForcedWithSource(self: *Projection, forced: VenueForcedExecution, source: ForcedSource) !bool {
        try validateForcedSource(forced, source);
        var candidate = self.*;
        const before_count = candidate.applied_forced_execution_count;
        const owned = try candidate.portfolioLayerMutable(source.portfolio);
        const selected_extra = owned != &candidate.portfolio;
        if (selected_extra) std.mem.swap(Layer, &candidate.portfolio, owned);
        const ledger_start = candidate.ledger_count;
        try candidate.applyForced(forced);
        if (selected_extra) std.mem.swap(Layer, &candidate.portfolio, owned);
        candidate.attributeLedger(ledger_start, source.portfolio);
        if (candidate.applied_forced_execution_count == before_count) {
            for (candidate.applied_forced_executions[0..before_count]) |known| if (known.forced.identity == forced.identity) {
                if (!std.meta.eql(known.source, source)) return error.ConflictingEconomicIdentity;
            };
            return false;
        }
        const applied = &candidate.applied_forced_executions[candidate.applied_forced_execution_count - 1];
        applied.source = source;
        applied.source_digest = forcedSourceDigest(forced, source);
        const ledger = try forcedLedgerDigest(&candidate, forced.identity);
        applied.ledger_digest = ledger.digest;
        applied.payload_digest = forcedEconomicDigest(applied.*);
        try candidate.assertClosed();
        self.* = candidate;
        return true;
    }

    pub fn prepareForcedArchive(self: *const Projection, identity: u64, origin: history.Origin, barrier: u64, closure: ForcedArchiveClosure) !ForcedArchiveQualification {
        if (identity == 0 or barrier == 0 or !history.validOrigin(origin) or origin.stream.domain != .decision_log or origin.stream.id == 0 or
            self.reconciliation_break or self.suspense_settlement_atoms != 0 or self.suspense_native_asset_count != 0) return error.ForcedArchivePinned;
        var applied: ?AppliedForcedExecution = null;
        for (self.applied_forced_executions[0..self.applied_forced_execution_count]) |known| if (known.forced.identity == identity) {
            applied = known;
            break;
        };
        const known = applied orelse return error.UnknownEconomicForcedExecution;
        const source = known.source;
        const times = source.core_times orelse return error.ForcedArchivePinned;
        if (!known.portfolio_applied or known.forced.source_identity == 0 or closure.source_identity != known.forced.source_identity or
            source.core_event_identity == 0 or source.core_payload_len == 0 or std.mem.allEqual(u8, &source.accepted_input_digest, 0) or
            !times.presence.source or !times.presence.receive or !times.presence.monotonic or times.source == 0 or times.receive == 0 or times.monotonic == 0 or
            source.exchange_account == 0 or (origin.scope == .account and source.exchange_account != origin.account) or source.portfolio == 0 or source.instrument == 0 or source.rules_version == 0 or
            closure.coordinator_root.origin.account != source.exchange_account or std.mem.allEqual(u8, &closure.source_record_digest, 0)) return error.ForcedArchivePinned;
        try history.validateRoot(closure.coordinator_root);
        if (closure.coordinator_root.retired) return error.ForcedArchivePinned;
        try self.assertClosed();
        var result: ForcedArchiveQualification = .{ .origin = origin, .barrier = barrier, .projection_digest = self.digest(), .closure = closure, .record = .{ .applied = known } };
        result.record.ledger = std.mem.zeroes(@TypeOf(result.record.ledger));
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind == .forced_execution and transaction.source_identity == identity) {
            result.record.ledger[result.record.ledger_count] = transaction;
            result.record.ledger_count += 1;
        };
        if (result.record.ledger_count != known.ledger_count or result.record.ledger_count == 0) return error.IncompleteForcedArchive;
        for (result.record.ledger[0..result.record.ledger_count]) |*transaction|
            @memset(transaction.postings[transaction.posting_count..], std.mem.zeroes(LedgerPosting));
        return result;
    }

    pub fn commitForcedArchive(self: *Projection, qualification: ForcedArchiveQualification, receipt: history.Receipt, previous_root: ?history.Root) !void {
        const current = try self.prepareForcedArchive(qualification.record.applied.forced.identity, qualification.origin, qualification.barrier, qualification.closure);
        if (!std.mem.eql(u8, &current.digest(), &qualification.digest()) or receipt.root.barrier != qualification.barrier) return error.InvalidForcedArchiveCommit;
        _ = try history.verifyReceipt(receipt, qualification.origin, qualification.digest(), previous_root);
        const archived_count = try std.math.add(u64, self.archived_forced_count, 1);
        const identity = qualification.record.applied.forced.identity;
        var kept: u8 = 0;
        for (self.applied_forced_executions[0..self.applied_forced_execution_count]) |known| if (known.forced.identity != identity) {
            self.applied_forced_executions[kept] = known;
            kept += 1;
        };
        self.applied_forced_execution_count = kept;
        kept = 0;
        for (self.seen[0..self.seen_count]) |known| if (known.kind != .forced_execution or known.identity != identity) {
            self.seen[kept] = known;
            kept += 1;
        };
        self.seen_count = kept;
        kept = 0;
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind != .forced_execution or transaction.source_identity != identity) {
            self.ledger[kept] = transaction;
            kept += 1;
        };
        self.ledger_count = kept;
        self.archived_forced_count = archived_count;
    }

    pub fn releaseOrderFillTotal(self: *Projection, qualification: oms.OrderArchiveQualification, receipt: history.Receipt, previous_root: ?history.Root) !void {
        _ = try history.verifyReceipt(receipt, receipt.root.origin, qualification.digest(), previous_root);
        if ((receipt.root.origin.scope == .account and receipt.root.origin.account != qualification.exchange_account) or
            try self.appliedCanonicalFillQuantity(qualification.order.id) != qualification.applied_fill_quantity) return error.InvalidFillArchiveCommit;
        for (self.applied_fills[0..self.applied_fill_count]) |known| if (known.fill.order_id == qualification.order.id) return error.FillArchivePinned;
        var kept: u16 = 0;
        for (self.applied_fill_totals[0..self.applied_fill_total_count]) |known| if (known.order_id != qualification.order.id) {
            self.applied_fill_totals[kept] = known;
            kept += 1;
        };
        self.applied_fill_total_count = kept;
    }

    pub fn digest(self: *const Projection) [Sha256.digest_length]u8 {
        var hasher = Sha256.init(.{});
        hashInt(&hasher, canonical.AssetIdentity, self.settlement_asset);
        hashInt(&hasher, canonical.AssetIdentity, self.base_asset);
        hashLayer(&hasher, self.portfolio);
        hashInt(&hasher, u128, self.primary_portfolio_identity);
        hashInt(&hasher, u8, self.extra_portfolio_count);
        for (self.extra_portfolios[0..self.extra_portfolio_count]) |entry| {
            hashInt(&hasher, u128, entry.identity);
            hashLayer(&hasher, entry.layer);
        }
        hashLayer(&hasher, self.exchange);
        hashInt(&hasher, i128, self.treasury_settlement_atoms);
        hashInt(&hasher, i128, self.netting_settlement_atoms);
        hashInt(&hasher, i128, self.suspense_settlement_atoms);
        hashNativeBalances(&hasher, self.treasury_native_assets[0..self.treasury_native_asset_count]);
        hashNativeBalances(&hasher, self.suspense_native_assets[0..self.suspense_native_asset_count]);
        hashInt(&hasher, u8, @intFromBool(self.reconciliation_break));
        hashInt(&hasher, u64, self.reconciliation_break_identity);
        hashInt(&hasher, u8, self.reconciliation_break_count);
        for (self.reconciliation_break_identities[0..self.reconciliation_break_count]) |identity| hashInt(&hasher, u64, identity);
        hashInt(&hasher, u8, self.fee_origin_count);
        for (self.fee_origins[0..self.fee_origin_count]) |origin| {
            var bytes: [4096]u8 = undefined;
            hasher.update(codec.encodeBare(&bytes, origin) catch unreachable);
        }
        hashInt(&hasher, u8, self.fee_revision_count);
        for (self.fee_revisions[0..self.fee_revision_count]) |revision| {
            var bytes: [4096]u8 = undefined;
            hasher.update(codec.encodeBare(&bytes, revision) catch unreachable);
        }
        hashInt(&hasher, u8, self.seen_count);
        for (self.seen[0..self.seen_count]) |seen| {
            hashInt(&hasher, u64, seen.identity);
            hashInt(&hasher, u8, @intFromEnum(seen.kind));
            hashInt(&hasher, u64, seen.fingerprint);
            hashInt(&hasher, u8, @intFromBool(seen.canonical_digest != null));
            if (seen.canonical_digest) |digest_value| hasher.update(&digest_value);
        }
        hashInt(&hasher, u8, self.canonical_fill_evidence_count);
        for (self.canonical_fill_evidence[0..self.canonical_fill_evidence_count]) |known| {
            hashInt(&hasher, u64, known.identity);
            hashInt(&hasher, u64, known.order_id);
            hashInt(&hasher, i64, known.quantity);
            hasher.update(&known.digest);
        }
        hashInt(&hasher, u16, self.applied_fill_total_count);
        for (self.applied_fill_totals[0..self.applied_fill_total_count]) |known| {
            hashInt(&hasher, u64, known.order_id);
            hashInt(&hasher, i64, known.quantity);
            hashInt(&hasher, i64, known.archived_quantity);
        }
        hashInt(&hasher, u64, self.archived_fill_count);
        hashInt(&hasher, u8, self.applied_fill_count);
        var fill_bytes: [4096]u8 = undefined;
        for (self.applied_fills[0..self.applied_fill_count]) |known|
            hasher.update(codec.encodeBare(&fill_bytes, known) catch unreachable);
        hashInt(&hasher, u64, self.archived_funding_count);
        hashInt(&hasher, i128, self.cumulative_funding_absolute_atoms);
        hashInt(&hasher, i128, self.archived_funding_absolute_atoms);
        hashInt(&hasher, u8, self.applied_funding_count);
        for (self.applied_fundings[0..self.applied_funding_count]) |known|
            hasher.update(codec.encodeBare(&fill_bytes, known) catch unreachable);
        hashInt(&hasher, u64, self.cumulative_forced_count);
        hashInt(&hasher, u64, self.archived_forced_count);
        hashInt(&hasher, u8, self.applied_forced_execution_count);
        for (self.applied_forced_executions[0..self.applied_forced_execution_count]) |known|
            hasher.update(codec.encodeBare(&fill_bytes, known) catch unreachable);
        hashInt(&hasher, u8, self.ledger_count);
        for (self.ledger[0..self.ledger_count]) |transaction| {
            hashInt(&hasher, u64, transaction.source_identity);
            hashInt(&hasher, u128, transaction.portfolio);
            hashInt(&hasher, u8, @intFromEnum(transaction.kind));
            hashInt(&hasher, u8, @intFromEnum(transaction.layer));
            hashInt(&hasher, u8, transaction.posting_count);
            for (transaction.postings[0..transaction.posting_count]) |posting| {
                hashInt(&hasher, u8, @intFromEnum(posting.account));
                hashInt(&hasher, u8, @intFromEnum(posting.unit));
                hashInt(&hasher, canonical.AssetIdentity, posting.asset);
                hashInt(&hasher, i128, posting.amount);
            }
        }
        hashInt(&hasher, i128, self.spot_mark_price_atoms);
        hashInt(&hasher, i128, self.swap_mark_price_atoms);
        hashInt(&hasher, i64, self.spot_quantity_denominator);
        hashInt(&hasher, i64, self.spot_quantity_numerator);
        hashInt(&hasher, i64, self.swap_quantity_denominator);
        hashInt(&hasher, i64, self.swap_quantity_numerator);
        var result: [Sha256.digest_length]u8 = undefined;
        hasher.final(&result);
        return result;
    }

    /// Compares the business result of independently identified facts. It is
    /// deliberately not a snapshot or audit digest: arrival order stays in
    /// `digest` and in TradingShard's CanonicalStateDigest.
    pub fn semanticDigest(self: *const Projection) [Sha256.digest_length]u8 {
        return self.normalizedForSemanticDigest().digest();
    }

    pub fn normalizedForSemanticDigest(self: *const Projection) Projection {
        var normalized = self.*;
        std.mem.sort(FeeOrigin, normalized.fee_origins[0..normalized.fee_origin_count], {}, struct {
            fn less(_: void, a: FeeOrigin, b: FeeOrigin) bool {
                return a.original.identity < b.original.identity;
            }
        }.less);
        std.mem.sort(FeeRevision, normalized.fee_revisions[0..normalized.fee_revision_count], {}, struct {
            fn less(_: void, a: FeeRevision, b: FeeRevision) bool {
                return if (a.adjustment.fill_identity == b.adjustment.fill_identity) a.adjustment.source_version < b.adjustment.source_version else a.adjustment.fill_identity < b.adjustment.fill_identity;
            }
        }.less);
        sortCanonicalEvidence(normalized.canonical_fill_evidence[0..normalized.canonical_fill_evidence_count]);
        sortLedger(normalized.ledger[0..normalized.ledger_count]);
        std.mem.sort(OrderFillTotal, normalized.applied_fill_totals[0..normalized.applied_fill_total_count], {}, struct {
            fn less(_: void, a: OrderFillTotal, b: OrderFillTotal) bool {
                return a.order_id < b.order_id;
            }
        }.less);
        std.mem.sort(AppliedFill, normalized.applied_fills[0..normalized.applied_fill_count], {}, struct {
            fn less(_: void, a: AppliedFill, b: AppliedFill) bool {
                return a.fill.identity < b.fill.identity;
            }
        }.less);
        std.mem.sort(AppliedFunding, normalized.applied_fundings[0..normalized.applied_funding_count], {}, struct {
            fn less(_: void, a: AppliedFunding, b: AppliedFunding) bool {
                return a.funding.identity < b.funding.identity;
            }
        }.less);
        std.mem.sort(AppliedForcedExecution, normalized.applied_forced_executions[0..normalized.applied_forced_execution_count], {}, struct {
            fn less(_: void, a: AppliedForcedExecution, b: AppliedForcedExecution) bool {
                return a.forced.identity < b.forced.identity;
            }
        }.less);
        return normalized;
    }

    fn applyEvent(self: *Projection, event: Event) !void {
        switch (event) {
            .fill => |fill| try self.applyMirroredFill(fill, .fill),
            .funding_settlement => |funding| try self.applyFunding(funding, false),
            .venue_forced_execution => |forced| try self.applyForced(forced),
            .account_snapshot => |snapshot| try self.reconcile(snapshot),
            .mark_price => |price| try self.valueAt(price),
        }
    }

    pub fn assertClosed(self: *const Projection) !void {
        if (self.extra_portfolio_count > self.extra_portfolios.len) return error.InvalidEconomicFact;
        if (self.extra_portfolio_count != 0 and self.primary_portfolio_identity == 0) return error.InvalidEconomicFact;
        for (self.extra_portfolios[0..self.extra_portfolio_count], 0..) |entry, index| {
            if (entry.identity == 0 or entry.identity == self.primary_portfolio_identity) return error.InvalidEconomicFact;
            for (self.extra_portfolios[0..index]) |prior| if (entry.identity == prior.identity) return error.InvalidEconomicFact;
        }
        if (self.seen_count > self.seen.len or self.ledger_count > self.ledger.len or self.applied_forced_execution_count > self.applied_forced_executions.len) return error.InvalidEconomicFact;
        if (self.cumulative_forced_count != try std.math.add(u64, self.archived_forced_count, self.applied_forced_execution_count)) return error.InvalidEconomicFact;
        for (self.applied_forced_executions[0..self.applied_forced_execution_count], 0..) |applied, index| {
            for (self.applied_forced_executions[0..index]) |known| if (known.forced.identity == applied.forced.identity) return error.InvalidEconomicFact;
            try validateForcedSource(applied.forced, applied.source);
            if (!std.mem.eql(u8, &applied.source_digest, &forcedSourceDigest(applied.forced, applied.source)) or
                !std.mem.eql(u8, &applied.payload_digest, &forcedEconomicDigest(applied))) return error.InvalidEconomicFact;
            var seen = false;
            for (self.seen[0..self.seen_count]) |known| if (known.kind == .forced_execution and known.identity == applied.forced.identity) {
                if (known.fingerprint != fingerprintForced(applied.forced)) return error.InvalidEconomicFact;
                seen = true;
            };
            if (!seen) return error.InvalidEconomicFact;
            const ledger = try forcedLedgerDigest(self, applied.forced.identity);
            if (ledger.count != applied.ledger_count or !std.mem.eql(u8, &ledger.digest, &applied.ledger_digest)) return error.InvalidEconomicFact;
        }
        for (self.seen[0..self.seen_count]) |known| if (known.kind == .forced_execution) {
            var found = false;
            for (self.applied_forced_executions[0..self.applied_forced_execution_count]) |applied| if (applied.forced.identity == known.identity) {
                found = true;
            };
            if (!found) return error.InvalidEconomicFact;
        };
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind == .forced_execution) {
            var found = false;
            for (self.applied_forced_executions[0..self.applied_forced_execution_count]) |applied| if (applied.forced.identity == transaction.source_identity) {
                found = true;
            };
            if (!found) return error.InvalidEconomicFact;
        };
        if (self.applied_fill_count > self.applied_fills.len or self.applied_fill_total_count > self.applied_fill_totals.len or self.canonical_fill_evidence_count > self.canonical_fill_evidence.len) return error.InvalidEconomicFact;
        if (self.fee_origin_count > max_facts or self.fee_revision_count > max_facts) return error.InvalidEconomicFact;
        for (self.fee_origins[0..self.fee_origin_count], 0..) |origin, index| {
            if (origin.original.identity == 0 or origin.original.fee == null or origin.original.fee.?.atoms < 0) return error.InvalidEconomicFact;
            for (self.fee_origins[0..index]) |prior| if (prior.original.identity == origin.original.identity) return error.InvalidEconomicFact;
            var revised = false;
            for (self.fee_revisions[0..self.fee_revision_count]) |revision| if (revision.adjustment.fill_identity == origin.original.identity) {
                revised = true;
            };
            if (!revised) return error.InvalidEconomicFact;
            for (self.applied_fills[0..self.applied_fill_count]) |applied| if (applied.source.canonical_fill) |original| {
                if (original.identity == origin.original.identity and (!std.meta.eql(original, origin.original) or applied.source.portfolio != origin.portfolio or applied.source.strategy != origin.strategy or applied.source.cycle_first_sequence != origin.cycle_first_sequence)) return error.InvalidEconomicFact;
            };
        }
        for (self.fee_revisions[0..self.fee_revision_count], 0..) |revision, index| {
            const adjustment = revision.adjustment;
            const origin = self.feeOrigin(adjustment.fill_identity) orelse return error.InvalidEconomicFact;
            if (adjustment.original == null or !std.meta.eql(adjustment.original.?, origin)) return error.InvalidEconomicFact;
            if (adjustment.identity == 0 or adjustment.new_fee.atoms < 0 or adjustment.new_fee.asset == 0 or
                adjustment.exchange_account != origin.original.exchange_account or adjustment.portfolio != origin.portfolio or
                adjustment.strategy != origin.strategy or adjustment.cycle_first_sequence != origin.cycle_first_sequence or
                adjustment.source.stream == 0 or adjustment.source.sequence == 0 or std.mem.allEqual(u8, &adjustment.source.digest, 0) or adjustment.effective_time_utc_ns == 0) return error.InvalidEconomicFact;
            var version: u64 = 0;
            for (self.fee_revisions[0..index]) |prior| {
                if (prior.adjustment.identity == adjustment.identity or (prior.adjustment.source.stream == adjustment.source.stream and prior.adjustment.source.sequence == adjustment.source.sequence)) return error.InvalidEconomicFact;
                if (prior.adjustment.fill_identity == adjustment.fill_identity) version = prior.adjustment.source_version;
            }
            if (adjustment.previous_fee_version != version or adjustment.source_version != try std.math.add(u64, version, 1)) return error.InvalidEconomicFact;
            var bytes: [4096]u8 = undefined;
            const payload = try @import("../persistence/canonical_event_codec.zig").encodePayload(&bytes, .{ .fee_adjustment = adjustment });
            if (!std.mem.eql(u8, &history.hash(payload), &revision.digest)) return error.InvalidEconomicFact;
        }
        if (self.applied_funding_count > self.applied_fundings.len) return error.InvalidEconomicFact;
        var resident_funding_absolute_atoms: i128 = 0;
        for (self.applied_fundings[0..self.applied_funding_count], 0..) |applied, index| {
            resident_funding_absolute_atoms = try std.math.add(i128, resident_funding_absolute_atoms, try fundingAbsoluteAmount(applied.funding));
            try validateFundingSource(applied.funding, applied.source);
            if (applied.funding.amount.asset != self.settlement_asset or !std.mem.eql(u8, &applied.payload_digest, &fundingEconomicDigest(applied.funding, applied.portfolio_applied)) or
                !std.mem.eql(u8, &applied.source_digest, &try fundingSourceDigest(applied.funding, applied.source))) return error.InvalidEconomicFact;
            for (self.applied_fundings[0..index]) |known| if (known.funding.identity == applied.funding.identity) return error.InvalidEconomicFact;
            var found = false;
            for (self.seen[0..self.seen_count]) |known| if (known.kind == .funding and known.identity == applied.funding.identity) {
                if (!std.meta.eql(known.canonical_digest, applied.funding.canonical_digest) or known.fingerprint != fingerprintFunding(applied.funding)) return error.InvalidEconomicFact;
                found = true;
            };
            if (!found) return error.InvalidEconomicFact;
            if (applied.portfolio_applied and !applied.funding.portfolio_ownership_proven) return error.InvalidEconomicFact;
            var layers = [_]bool{ false, false };
            var ledger_count: u8 = 0;
            for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind == .funding and transaction.source_identity == applied.funding.identity) {
                const layer_index: usize = @intFromEnum(transaction.layer);
                if (layers[layer_index] or (!applied.portfolio_applied and transaction.layer == .portfolio) or
                    transaction.posting_count != 2 or transaction.postings[0].account != .cash or transaction.postings[1].account != .funding_pnl or
                    transaction.postings[0].unit != .settlement_atoms or transaction.postings[1].unit != .settlement_atoms or
                    transaction.postings[0].asset != self.settlement_asset or transaction.postings[1].asset != self.settlement_asset or
                    transaction.postings[0].amount != applied.funding.amount.atoms or transaction.postings[1].amount != try std.math.sub(i128, 0, applied.funding.amount.atoms)) return error.InvalidEconomicFact;
                layers[layer_index] = true;
                ledger_count += 1;
            };
            const expected_count: u8 = if (applied.funding.amount.atoms == 0) 0 else if (applied.portfolio_applied) 2 else 1;
            if (ledger_count != expected_count) return error.InvalidEconomicFact;
        }
        for (self.ledger[0..self.ledger_count]) |transaction| if (transaction.kind == .funding) {
            var found = false;
            for (self.applied_fundings[0..self.applied_funding_count]) |applied| if (applied.funding.identity == transaction.source_identity) {
                found = true;
            };
            if (!found) return error.InvalidEconomicFact;
        };
        if (self.archived_funding_absolute_atoms < 0 or self.cumulative_funding_absolute_atoms != try std.math.add(i128, self.archived_funding_absolute_atoms, resident_funding_absolute_atoms)) return error.InvalidEconomicFact;
        for (self.seen[0..self.seen_count]) |known| if (known.kind == .funding) {
            var found = false;
            for (self.applied_fundings[0..self.applied_funding_count]) |applied| if (applied.funding.identity == known.identity) {
                found = true;
            };
            if (!found) return error.InvalidEconomicFact;
        };
        for (self.applied_fill_totals[0..self.applied_fill_total_count], 0..) |total, index| {
            if (total.order_id == 0 or total.quantity <= 0 or total.archived_quantity < 0) return error.InvalidEconomicFact;
            for (self.applied_fill_totals[0..index]) |known| if (known.order_id == total.order_id) return error.InvalidEconomicFact;
            var resident_quantity: i64 = 0;
            for (self.canonical_fill_evidence[0..self.canonical_fill_evidence_count]) |known| if (known.order_id == total.order_id) {
                resident_quantity = try std.math.add(i64, resident_quantity, known.quantity);
            };
            if (total.quantity != try std.math.add(i64, total.archived_quantity, resident_quantity)) return error.InvalidEconomicFact;
        }
        for (self.applied_fills[0..self.applied_fill_count], 0..) |applied, index| {
            if (applied.fill.identity == 0 or applied.source.core_payload_len > applied.source.core_payload_bytes.len or
                !std.mem.allEqual(u8, applied.source.core_payload_bytes[applied.source.core_payload_len..], 0) or
                (applied.source.canonical_fill != null and applied.source.core_payload_len != 0)) return error.InvalidEconomicFact;
            for (self.applied_fills[0..index]) |known| if (known.fill.identity == applied.fill.identity) return error.InvalidEconomicFact;
            if (applied.canonical_accounted) {
                var matched = false;
                for (self.canonical_fill_evidence[0..self.canonical_fill_evidence_count]) |evidence| if (evidence.identity == applied.fill.identity) {
                    if (evidence.order_id != applied.fill.order_id or evidence.quantity != applied.fill.quantity.lots or
                        !std.mem.eql(u8, &evidence.digest, &applied.payload_digest)) return error.InvalidEconomicFact;
                    matched = true;
                };
                if (!matched) return error.InvalidEconomicFact;
                if (applied.source.canonical_fill) |original| {
                    var bytes: [4096]u8 = undefined;
                    const encoded = try @import("../persistence/canonical_event_codec.zig").encodePayload(&bytes, .{ .fill = original });
                    if (original.identity != applied.fill.identity or original.order != applied.fill.order_id or
                        original.exchange_account != applied.source.exchange_account or original.instrument != applied.fill.quantity.instrument or
                        @intFromEnum(original.side) != @intFromEnum(applied.fill.side) or !std.meta.eql(original.quantity, applied.fill.quantity) or
                        !std.meta.eql(original.price, applied.fill.price) or !std.mem.eql(u8, &history.hash(encoded), &applied.payload_digest)) return error.InvalidEconomicFact;
                }
                if (applied.source.core_payload_len != 0) {
                    const original = try codec.decodeBare(applied.source.core_payload_bytes[0..applied.source.core_payload_len], @import("../trading/trading_shard_event.zig").EconomicFill);
                    if (original.fill_id != applied.fill.identity or original.order_id != applied.fill.order_id or original.quantity != applied.fill.quantity.lots or
                        original.price_ticks != applied.fill.price.ticks or original.fee_atoms != applied.fill.fee.atoms or original.rebate_atoms != applied.fill.rebate.atoms or
                        !std.mem.eql(u8, &coreFillDigest(applied.fill), &applied.payload_digest)) return error.InvalidEconomicFact;
                }
            }
        }
        for (self.canonical_fill_evidence[0..self.canonical_fill_evidence_count], 0..) |evidence, index| {
            if (evidence.identity == 0 or evidence.order_id == 0 or evidence.quantity <= 0) return error.InvalidEconomicFact;
            for (self.canonical_fill_evidence[0..index]) |known| if (known.identity == evidence.identity) return error.InvalidEconomicFact;
            var matched = false;
            for (self.applied_fills[0..self.applied_fill_count]) |applied| if (applied.canonical_accounted and applied.fill.identity == evidence.identity) {
                matched = true;
            };
            if (!matched) return error.InvalidEconomicFact;
            var resident_quantity: i64 = 0;
            for (self.canonical_fill_evidence[0..self.canonical_fill_evidence_count]) |known| if (known.order_id == evidence.order_id) {
                resident_quantity = try std.math.add(i64, resident_quantity, known.quantity);
            };
            if (try self.appliedCanonicalFillQuantity(evidence.order_id) < resident_quantity) return error.InvalidEconomicFact;
        }
        if (self.portfolio.native_asset_count > max_native_assets or self.exchange.native_asset_count > max_native_assets or
            self.treasury_native_asset_count > max_native_assets or self.suspense_native_asset_count > max_native_assets)
            return error.InvalidEconomicFact;
        for ([_][]const canonical.AssetAmount{
            self.treasury_native_assets[0..self.treasury_native_asset_count],
            self.suspense_native_assets[0..self.suspense_native_asset_count],
        }, 0..) |balances, owner| {
            for (balances, 0..) |balance, index| {
                if (balance.asset == 0 or self.exchange.nativeAsset(balance.asset) == null) return error.InvalidEconomicFact;
                if ((owner == 0 and balance.atoms < 0) or (owner == 1 and balance.atoms != 0 and !self.reconciliation_break)) return error.InvalidEconomicFact;
                for (balances[0..index]) |prior| if (prior.asset == balance.asset) return error.InvalidEconomicFact;
            }
        }
        for (self.exchange.native_assets[0..self.exchange.native_asset_count], 0..) |entry, index| {
            if (entry.asset == 0 or entry.asset == self.settlement_asset or
                entry.balance_atoms < 0 or entry.fee_atoms < 0 or entry.rebate_atoms < 0) return error.InvalidEconomicFact;
            for (self.exchange.native_assets[0..index]) |prior| if (prior.asset == entry.asset) return error.InvalidEconomicFact;
            var portfolio = self.portfolio.nativeAsset(entry.asset) orelse std.mem.zeroes(NativeAssetState);
            for (self.extra_portfolios[0..self.extra_portfolio_count]) |owned| if (owned.layer.nativeAsset(entry.asset)) |native| {
                portfolio.balance_atoms = try std.math.add(i128, portfolio.balance_atoms, native.balance_atoms);
                portfolio.fee_atoms = try std.math.add(i128, portfolio.fee_atoms, native.fee_atoms);
                portfolio.rebate_atoms = try std.math.add(i128, portfolio.rebate_atoms, native.rebate_atoms);
            };
            if (portfolio.fee_atoms != entry.fee_atoms or portfolio.rebate_atoms != entry.rebate_atoms or
                try std.math.add(i128, portfolio.balance_atoms, try std.math.add(i128, nativeBalance(self.treasury_native_assets[0..self.treasury_native_asset_count], entry.asset), nativeBalance(self.suspense_native_assets[0..self.suspense_native_asset_count], entry.asset))) != entry.balance_atoms)
                return error.EconomicLayerMismatch;
        }
        if (self.extra_portfolio_count == 0 and self.portfolio.native_asset_count != self.exchange.native_asset_count) return error.EconomicLayerMismatch;
        var layers: [5]*const Layer = undefined;
        layers[0] = &self.portfolio;
        layers[1] = &self.exchange;
        for (self.extra_portfolios[0..self.extra_portfolio_count], 2..) |*owned, index| layers[index] = &owned.layer;
        for (layers[0 .. 2 + self.extra_portfolio_count]) |layer_ptr| {
            const layer = layer_ptr.*;
            if (layer.instrument_position_count > max_instrument_positions) return error.InvalidEconomicFact;
            var margin: i128 = 0;
            var pnl: i128 = 0;
            for (layer.instrument_positions[0..layer.instrument_position_count], 0..) |entry, index| {
                if (entry.instrument == 0 or entry.quantity_denominator <= 0 or entry.quantity_numerator <= 0 or
                    entry.mark_price_atoms < 0 or entry.price_tick_atoms < 0 or entry.margin_ppm < 0 or entry.margin_rounding_atoms <= 0 or entry.margin_atoms < 0 or
                    entry.position.open_cost_atoms < 0 or entry.base_fee_atoms < 0 or entry.base_rebate_atoms < 0 or
                    (entry.rules_version == 0 and (entry.position.quantity != 0 or entry.position.open_cost_atoms != 0)) or
                    (entry.product == .spot and entry.rules_version != 0 and (entry.base_asset == 0 or entry.base_atoms_per_lot <= 0)))
                    return error.InvalidEconomicFact;
                if (entry.margin_atoms != (if (entry.product == .spot) @as(i128, 0) else try rateAtoms(entry.position.open_cost_atoms, entry.margin_ppm, entry.margin_rounding_atoms))) return error.InvalidEconomicFact;
                for (layer.instrument_positions[0..index]) |known| if (known.instrument == entry.instrument) return error.InvalidEconomicFact;
                margin = try std.math.add(i128, margin, entry.margin_atoms);
                if (entry.mark_price_atoms != 0) pnl = try std.math.add(i128, pnl, try unrealized(entry.position, try std.math.mul(i128, entry.mark_price_atoms, entry.quantity_numerator), entry.quantity_denominator));
            }
            if (layer.instrument_position_count != 0 and (layer.margin_atoms != margin or layer.unrealized_pnl_atoms != pnl)) return error.InvalidEconomicFact;
            var checked_spot = false;
            var checked_swap = false;
            for (layer.instrument_positions[0..layer.instrument_position_count]) |entry| {
                if (entry.product == .spot and !checked_spot) {
                    checked_spot = true;
                    if (!std.meta.eql(layer.spot, entry.position) or layer.spot_asset_atoms != layer.spotInventoryAtoms(entry.base_asset) or
                        layer.base_fee_atoms != entry.base_fee_atoms or layer.base_rebate_atoms != entry.base_rebate_atoms) return error.InvalidEconomicFact;
                } else if (entry.product == .isolated_linear and !checked_swap) {
                    checked_swap = true;
                    if (!std.meta.eql(layer.swap, entry.position)) return error.InvalidEconomicFact;
                }
            }
            if (layer.spot_asset_atoms < 0 or layer.base_fee_atoms < 0 or layer.base_rebate_atoms < 0 or
                (self.base_asset == 0 and (layer.spot_asset_atoms != 0 or layer.base_fee_atoms != 0 or layer.base_rebate_atoms != 0)))
                return error.InvalidEconomicFact;
        }
        for (self.ledger[0..self.ledger_count]) |transaction| {
            var balances: [4]i128 = .{ 0, 0, 0, 0 };
            if (transaction.layer == .portfolio and self.primary_portfolio_identity != 0 and self.portfolioLayer(transaction.portfolio) == null) return error.InvalidEconomicFact;
            var native_asset: ?canonical.AssetIdentity = null;
            for (transaction.postings[0..transaction.posting_count]) |posting| {
                const expected_asset: canonical.AssetIdentity = switch (posting.unit) {
                    .settlement_atoms => self.settlement_asset,
                    .base_atoms => blk: {
                        if (posting.asset == 0 or self.exchange.nativeAsset(posting.asset) == null) return error.UnbalancedLedgerTransaction;
                        if (native_asset) |asset| {
                            if (asset != posting.asset) return error.UnbalancedLedgerTransaction;
                        } else native_asset = posting.asset;
                        break :blk posting.asset;
                    },
                    .swap_quantity => 0,
                    .native_asset_atoms => blk: {
                        if (posting.asset == 0 or self.exchange.nativeAsset(posting.asset) == null) return error.UnbalancedLedgerTransaction;
                        if (native_asset) |asset| {
                            if (asset != posting.asset) return error.UnbalancedLedgerTransaction;
                        } else native_asset = posting.asset;
                        break :blk posting.asset;
                    },
                };
                if (posting.asset != expected_asset) return error.UnbalancedLedgerTransaction;
                const index: usize = @intFromEnum(posting.unit);
                balances[index] = try std.math.add(i128, balances[index], posting.amount);
            }
            for (balances) |balance| if (balance != 0) return error.UnbalancedLedgerTransaction;
        }
        var balance = self.portfolio.settlement_balance_atoms;
        var settlement_basis: i128 = 0;
        if (!self.reconciliation_break) {
            for (self.exchange.instrument_positions[0..self.exchange.instrument_position_count]) |position| {
                if (position.product != .isolated_linear) continue;
                settlement_basis = try std.math.add(i128, settlement_basis, if (position.position.quantity < 0) -position.position.open_cost_atoms else position.position.open_cost_atoms);
            }
            for (layers[0 .. 2 + self.extra_portfolio_count], 0..) |layer, index| {
                if (index == 1) continue;
                for (layer.instrument_positions[0..layer.instrument_position_count]) |position| {
                    const exchange_position = self.exchange.instrumentPosition(position.instrument) orelse return error.EconomicLayerMismatch;
                    if (position.product != exchange_position.product) return error.EconomicLayerMismatch;
                    if (position.product != .isolated_linear) continue;
                    settlement_basis = try std.math.sub(i128, settlement_basis, if (position.position.quantity < 0) -position.position.open_cost_atoms else position.position.open_cost_atoms);
                }
            }
            if (settlement_basis != self.netting_settlement_atoms) return error.EconomicLayerMismatch;
        }
        if (self.extra_portfolio_count != 0 and !self.reconciliation_break) {
            inline for (.{ "fee_atoms", "rebate_atoms", "funding_atoms", "penalty_atoms", "base_fee_atoms", "base_rebate_atoms" }) |field| {
                var total = @field(self.portfolio, field);
                for (self.extra_portfolios[0..self.extra_portfolio_count]) |entry| total = try std.math.add(i128, total, @field(entry.layer, field));
                if (total != @field(self.exchange, field)) return error.EconomicLayerMismatch;
            }
        }
        for (self.exchange.instrument_positions[0..self.exchange.instrument_position_count]) |position| {
            var quantity: i128 = self.portfolio.positionForInstrument(position.instrument).quantity;
            for (self.extra_portfolios[0..self.extra_portfolio_count]) |entry| quantity = try std.math.add(i128, quantity, entry.layer.positionForInstrument(position.instrument).quantity);
            if (!self.reconciliation_break and quantity != position.position.quantity) return error.EconomicLayerMismatch;
        }
        for (self.extra_portfolios[0..self.extra_portfolio_count]) |entry| balance = try std.math.add(i128, balance, entry.layer.settlement_balance_atoms);
        if (try std.math.add(i128, try std.math.add(i128, balance, self.netting_settlement_atoms), try std.math.add(i128, self.treasury_settlement_atoms, self.suspense_settlement_atoms)) != self.exchange.settlement_balance_atoms or
            (self.extra_portfolio_count == 0 and (self.portfolio.spot_asset_atoms != self.exchange.spot_asset_atoms or
                (!self.reconciliation_break and !sameAttributedEconomics(self.portfolio, self.exchange)))))
            return error.EconomicLayerMismatch;
    }

    fn applyMirroredFill(self: *Projection, fill: Fill, kind: FactKind) !void {
        return self.applyMirroredFillForPortfolio(fill, kind, self.primary_portfolio_identity, false);
    }

    fn applyMirroredFillForPortfolio(self: *Projection, fill: Fill, kind: FactKind, identity: u128, shadow: bool) !void {
        const owned = try self.portfolioLayerMutable(identity);
        if (fill.inventory_only_lots < 0 or fill.inventory_only_lots > fill.quantity.lots or
            (fill.inventory_only_lots != 0 and (fill.product != .spot or fill.side != .sell)) or
            fill.quantity.instrument == 0 or fill.quantity.lots <= 0 or fill.price.ticks <= 0 or fill.quantity.instrument != fill.price.instrument or
            fill.price_tick_value.asset != self.settlement_asset or fill.price_tick_value.atoms <= 0 or
            fill.quantity.rules_version != fill.price.rules_version or fill.quantity_denominator <= 0 or
            fill.quantity_numerator <= 0 or fill.margin_rounding_atoms <= 0 or fill.portfolio_margin_ppm < 0 or fill.exchange_margin_ppm < 0 or
            (fill.fee.atoms != 0 and fill.fee.asset != self.settlement_asset) or
            (fill.rebate.atoms != 0 and fill.rebate.asset != self.settlement_asset) or
            fill.fee.atoms < 0 or fill.rebate.atoms < 0 or fill.base_fee.atoms < 0 or
            fill.base_rebate.atoms < 0 or (if (fill.native_fee) |fee| fee.atoms < 0 else false) or
            (if (fill.native_rebate) |rebate| rebate.atoms < 0 else false) or
            (fill.product != .spot and (fill.base_fee.atoms != 0 or fill.base_rebate.atoms != 0)))
            return error.InvalidEconomicFact;
        if (fill.product == .spot) {
            if (fill.base_atom_value.asset == 0 or fill.base_atom_value.atoms <= 0 or
                (fill.base_fee.atoms != 0 and fill.base_fee.asset != fill.base_atom_value.asset) or
                (fill.base_rebate.atoms != 0 and fill.base_rebate.asset != fill.base_atom_value.asset))
                return error.InvalidEconomicFact;
            if (self.firstInstrument(.spot) == 0 or self.firstInstrument(.spot) == fill.quantity.instrument)
                self.base_asset = fill.base_atom_value.asset;
        }
        const fingerprint = fingerprintFill(fill);
        if (try self.remember(fill.identity, kind, fingerprint)) return;
        if (kind == .fill) {
            if (self.applied_fill_count == self.applied_fills.len) return error.EconomicFactCapacityExceeded;
            self.applied_fills[self.applied_fill_count] = .{ .fill = fill, .payload_digest = coreFillDigest(fill) };
            self.applied_fill_count += 1;
        }
        var portfolio = owned.*;
        var exchange = self.exchange;
        const portfolio_movement = try applyFillToLayer(&portfolio, fill, fill.portfolio_margin_ppm, shadow);
        const exchange_movement = try applyFillToLayer(&exchange, fill, fill.exchange_margin_ppm, shadow);
        if (self.extra_portfolio_count == 0 and portfolio_movement != exchange_movement) return error.EconomicLayerMismatch;
        self.netting_settlement_atoms = try std.math.add(i128, self.netting_settlement_atoms, try std.math.sub(i128, exchange_movement, portfolio_movement));
        for ([_]struct { amount: ?canonical.AssetAmount, account: LedgerAccount }{
            .{ .amount = fill.native_fee, .account = .fee_expense },
            .{ .amount = fill.native_rebate, .account = .rebate_income },
        }) |charge| {
            const amount = charge.amount orelse continue;
            if (amount.atoms == 0) continue;
            if (amount.asset == 0 or amount.asset == self.settlement_asset or
                (fill.product == .spot and amount.asset == fill.base_atom_value.asset))
                return error.InvalidEconomicFact;
            const delta = if (charge.account == .fee_expense) try std.math.sub(i128, 0, amount.atoms) else amount.atoms;
            for ([_]*Layer{ &portfolio, &exchange }) |layer| {
                const entry = try layer.nativeAssetMutable(amount.asset);
                entry.balance_atoms = try std.math.add(i128, entry.balance_atoms, delta);
                if (charge.account == .fee_expense) entry.fee_atoms = try std.math.add(i128, entry.fee_atoms, amount.atoms) else entry.rebate_atoms = try std.math.add(i128, entry.rebate_atoms, amount.atoms);
            }
            try self.appendNativeChargeLedger(fill.identity, kind, .portfolio, charge.account, amount.asset, delta);
            try self.appendNativeChargeLedger(fill.identity, kind, .exchange, charge.account, amount.asset, delta);
        }
        try portfolio.refreshPositions();
        try exchange.refreshPositions();
        const position_delta: i64 = if (fill.side == .buy) std.math.cast(i64, fill.quantity.lots) orelse return error.Overflow else -(std.math.cast(i64, fill.quantity.lots) orelse return error.Overflow);
        const traded_amount = if (fill.product == .spot) try std.math.mul(i128, position_delta, fill.base_atom_value.atoms) else position_delta;
        try self.appendPositionLedger(fill.identity, kind, .portfolio, fill.product, fill.base_atom_value.asset, traded_amount);
        try self.appendPositionLedger(fill.identity, kind, .exchange, fill.product, fill.base_atom_value.asset, traded_amount);
        if (fill.base_fee.atoms != 0) {
            try self.appendSpotChargeLedger(fill.identity, kind, .portfolio, .fee_expense, fill.base_atom_value.asset, -fill.base_fee.atoms);
            try self.appendSpotChargeLedger(fill.identity, kind, .exchange, .fee_expense, fill.base_atom_value.asset, -fill.base_fee.atoms);
        }
        if (fill.base_rebate.atoms != 0) {
            try self.appendSpotChargeLedger(fill.identity, kind, .portfolio, .rebate_income, fill.base_atom_value.asset, fill.base_rebate.atoms);
            try self.appendSpotChargeLedger(fill.identity, kind, .exchange, .rebate_income, fill.base_atom_value.asset, fill.base_rebate.atoms);
        }
        try self.appendLedger(fill.identity, kind, .portfolio, .trade, portfolio_movement);
        try self.appendLedger(fill.identity, kind, .exchange, .trade, exchange_movement);
        if (fill.fee.atoms > 0) {
            const fee = fill.fee.atoms;
            try self.appendLedger(fill.identity, kind, .portfolio, .fee_expense, -fee);
            try self.appendLedger(fill.identity, kind, .exchange, .fee_expense, -fee);
        }
        if (fill.rebate.atoms > 0) {
            const rebate = fill.rebate.atoms;
            try self.appendLedger(fill.identity, kind, .portfolio, .rebate_income, rebate);
            try self.appendLedger(fill.identity, kind, .exchange, .rebate_income, rebate);
        }
        owned.* = portfolio;
        self.exchange = exchange;
        if (self.firstInstrument(fill.product) == fill.quantity.instrument)
            self.setDenominator(fill.product, fill.quantity_denominator, fill.quantity_numerator);
        const legacy_mark = if (fill.product == .spot) self.spot_mark_price_atoms else self.swap_mark_price_atoms;
        if (self.firstInstrument(fill.product) == fill.quantity.instrument and legacy_mark != 0 and self.exchange.instrumentPosition(fill.quantity.instrument).?.mark_price_atoms == 0)
            try self.valueAt(.{ .instrument = fill.quantity.instrument, .product = fill.product, .price_atoms = legacy_mark, .quantity_denominator = fill.quantity_denominator, .quantity_numerator = fill.quantity_numerator });
    }

    pub fn lookupCanonicalFunding(self: *const Projection, identity: u64, digest_value: [32]u8) !bool {
        return self.lookupCanonicalFact(identity, .funding, digest_value);
    }

    pub fn lookupCanonicalFact(self: *const Projection, identity: u64, kind: FactKind, digest_value: [32]u8) !bool {
        for (self.seen[0..self.seen_count]) |known| {
            if (known.kind != kind or known.identity != identity) continue;
            if (known.canonical_digest == null or !std.mem.eql(u8, &known.canonical_digest.?, &digest_value))
                return error.ConflictingEconomicIdentity;
            return true;
        }
        return false;
    }

    pub fn retainCanonicalSnapshot(self: *Projection, identity: u64, digest_value: [32]u8) !bool {
        if (try self.lookupCanonicalFact(identity, .account_snapshot, digest_value)) return false;
        _ = try self.remember(identity, .account_snapshot, std.mem.readInt(u64, digest_value[0..8], .little));
        self.seen[self.seen_count - 1].canonical_digest = digest_value;
        return true;
    }

    pub fn reconcileNative(self: *Projection, identity: u64, balances: []const canonical.AssetAmount, digest_value: [32]u8, facts_match: bool) !bool {
        if (try self.lookupCanonicalFact(identity, .account_snapshot, digest_value)) return false;
        var candidate = self.*;
        _ = try candidate.retainCanonicalSnapshot(identity, digest_value);
        var differs = !facts_match;
        var settlement_found = false;
        for (balances, 0..) |balance, index| {
            if (balance.asset == 0) return error.InvalidEconomicFact;
            for (balances[0..index]) |prior| if (prior.asset == balance.asset) return error.InvalidEconomicFact;
            const expected = if (balance.asset == candidate.settlement_asset) blk: {
                settlement_found = true;
                break :blk candidate.exchange.settlement_balance_atoms;
            } else if (balance.asset == candidate.base_asset)
                candidate.exchange.spot_asset_atoms
            else if (candidate.exchange.nativeAsset(balance.asset)) |entry|
                entry.balance_atoms
            else
                0;
            if (balance.atoms != expected) differs = true;
        }
        if (!settlement_found) return error.IncompleteReconciliationEvidence;
        for (candidate.exchange.native_assets[0..candidate.exchange.native_asset_count]) |entry| {
            var found = false;
            for (balances) |balance| if (balance.asset == entry.asset) {
                found = true;
            };
            if (!found and entry.balance_atoms != 0) return error.IncompleteReconciliationEvidence;
        }
        if (candidate.exchange.spot_asset_atoms != 0) {
            var found = false;
            for (balances) |balance| if (balance.asset == candidate.base_asset) {
                found = true;
            };
            if (!found) return error.IncompleteReconciliationEvidence;
        }
        if (differs) try candidate.openBreak(identity);
        try candidate.assertClosed();
        self.* = candidate;
        return true;
    }

    fn applyFunding(self: *Projection, funding: FundingSettlement, deployment_owned: bool) !void {
        if (funding.amount.asset != self.settlement_asset) return error.InvalidEconomicFact;
        if (funding.canonical_digest) |digest_value| if (try self.lookupCanonicalFunding(funding.identity, digest_value)) return;
        const amount = funding.amount.atoms;
        const fingerprint = fingerprintFunding(funding);
        if (try self.remember(funding.identity, .funding, fingerprint)) return;
        self.seen[self.seen_count - 1].canonical_digest = funding.canonical_digest;
        if (self.applied_funding_count == self.applied_fundings.len) return error.EconomicFactCapacityExceeded;
        // A proven historical bill remains owned after the position has closed.
        const portfolio_applied = funding.portfolio_ownership_proven and (deployment_owned or self.portfolio.swap.quantity != 0);
        self.applied_fundings[self.applied_funding_count] = .{ .funding = funding, .portfolio_applied = portfolio_applied, .source_digest = try fundingSourceDigest(funding, .{}), .payload_digest = fundingEconomicDigest(funding, portfolio_applied) };
        self.applied_funding_count += 1;
        self.cumulative_funding_absolute_atoms = try std.math.add(i128, self.cumulative_funding_absolute_atoms, try fundingAbsoluteAmount(funding));
        if (!portfolio_applied) {
            self.exchange.settlement_balance_atoms = try std.math.add(i128, self.exchange.settlement_balance_atoms, amount);
            self.exchange.funding_atoms = try std.math.add(i128, self.exchange.funding_atoms, amount);
            self.suspense_settlement_atoms = try std.math.add(i128, self.suspense_settlement_atoms, amount);
            try self.openBreak(funding.identity);
            try self.appendLedger(funding.identity, .funding, .exchange, .funding_pnl, amount);
            return;
        }
        self.portfolio.settlement_balance_atoms = try std.math.add(i128, self.portfolio.settlement_balance_atoms, amount);
        self.exchange.settlement_balance_atoms = try std.math.add(i128, self.exchange.settlement_balance_atoms, amount);
        self.portfolio.funding_atoms = try std.math.add(i128, self.portfolio.funding_atoms, amount);
        self.exchange.funding_atoms = try std.math.add(i128, self.exchange.funding_atoms, amount);
        try self.appendLedger(funding.identity, .funding, .portfolio, .funding_pnl, amount);
        try self.appendLedger(funding.identity, .funding, .exchange, .funding_pnl, amount);
    }

    fn applyForced(self: *Projection, forced: VenueForcedExecution) !void {
        if (forced.quantity.lots <= 0 or forced.price.ticks <= 0 or
            forced.price_tick_value.asset != self.settlement_asset or forced.price_tick_value.atoms <= 0 or
            forced.quantity.instrument != forced.price.instrument or
            forced.quantity.rules_version != forced.price.rules_version or
            forced.product != .isolated_linear or
            (forced.fee.atoms != 0 and forced.fee.asset != self.settlement_asset) or
            (forced.penalty.atoms != 0 and forced.penalty.asset != self.settlement_asset) or
            forced.margin_rounding_atoms <= 0 or forced.fee.atoms < 0 or forced.penalty.atoms < 0)
            return error.InvalidEconomicFact;
        const quantity = std.math.cast(i64, forced.quantity.lots) orelse return error.Overflow;
        const fee = forced.fee.atoms;
        const penalty = forced.penalty.atoms;
        const fill: Fill = .{
            .identity = forced.identity,
            .side = forced.side,
            .quantity = forced.quantity,
            .price = forced.price,
            .price_tick_value = forced.price_tick_value,
            .quantity_denominator = forced.quantity_denominator,
            .quantity_numerator = forced.quantity_numerator,
            .fee = forced.fee,
            .portfolio_margin_ppm = forced.portfolio_margin_ppm,
            .exchange_margin_ppm = forced.exchange_margin_ppm,
            .margin_rounding_atoms = forced.margin_rounding_atoms,
            .product = forced.product,
        };
        const fingerprint = fingerprintForced(forced);
        for (self.seen[0..self.seen_count]) |known| {
            if (known.identity == forced.identity and known.kind == .forced_execution) {
                if (known.fingerprint != fingerprint) return error.ConflictingEconomicIdentity;
                return;
            }
        }
        const owned_position = self.portfolio.positionForInstrument(forced.quantity.instrument);
        const before = [2]ForcedLayerState{ forcedLayerState(&self.portfolio, forced.quantity.instrument), forcedLayerState(&self.exchange, forced.quantity.instrument) };
        const closes_portfolio = owned_position.quantity != 0 and
            ((owned_position.quantity > 0 and forced.side == .sell) or (owned_position.quantity < 0 and forced.side == .buy)) and
            quantity <= abs(owned_position.quantity);
        if (closes_portfolio) {
            if (self.seen_count == max_facts) return error.EconomicFactCapacityExceeded;
            self.seen[self.seen_count] = .{ .identity = forced.identity, .kind = .forced_execution, .fingerprint = fingerprint };
            self.seen_count += 1;
            var portfolio = self.portfolio;
            var exchange = self.exchange;
            const portfolio_movement = try applyFillToLayer(&portfolio, fill, fill.portfolio_margin_ppm, false);
            const exchange_movement = try applyFillToLayer(&exchange, fill, fill.exchange_margin_ppm, false);
            self.netting_settlement_atoms = try std.math.add(i128, self.netting_settlement_atoms, try std.math.sub(i128, exchange_movement, portfolio_movement));
            if (forced.expected_realized_pnl_atoms) |expected| {
                if (try std.math.sub(i128, exchange.realized_pnl_atoms, self.exchange.realized_pnl_atoms) != expected)
                    return error.ForcedExecutionPnlMismatch;
            }
            const position_delta: i64 = if (forced.side == .buy) quantity else -quantity;
            try self.appendPositionLedger(forced.identity, .forced_execution, .portfolio, .isolated_linear, 0, position_delta);
            try self.appendPositionLedger(forced.identity, .forced_execution, .exchange, .isolated_linear, 0, position_delta);
            try self.appendLedger(forced.identity, .forced_execution, .portfolio, .trade, portfolio_movement);
            try self.appendLedger(forced.identity, .forced_execution, .exchange, .trade, exchange_movement);
            if (fee > 0) {
                try self.appendLedger(forced.identity, .forced_execution, .portfolio, .fee_expense, -fee);
                try self.appendLedger(forced.identity, .forced_execution, .exchange, .fee_expense, -fee);
            }
            self.portfolio = portfolio;
            self.exchange = exchange;
            if (self.firstInstrument(forced.product) == forced.quantity.instrument)
                self.setDenominator(forced.product, forced.quantity_denominator, forced.quantity_numerator);
            self.portfolio.penalty_atoms = try std.math.add(i128, self.portfolio.penalty_atoms, penalty);
            self.exchange.penalty_atoms = try std.math.add(i128, self.exchange.penalty_atoms, penalty);
            self.portfolio.settlement_balance_atoms = try std.math.sub(i128, self.portfolio.settlement_balance_atoms, penalty);
            self.exchange.settlement_balance_atoms = try std.math.sub(i128, self.exchange.settlement_balance_atoms, penalty);
            if (penalty > 0) {
                try self.appendLedger(forced.identity, .forced_execution, .portfolio, .penalty_expense, -penalty);
                try self.appendLedger(forced.identity, .forced_execution, .exchange, .penalty_expense, -penalty);
            }
            try self.rememberForcedExecution(forced, true, before);
            return;
        }
        if (self.seen_count == max_facts) return error.EconomicFactCapacityExceeded;
        if (forced.expected_realized_pnl_atoms != null) return error.ForcedExecutionOwnerMismatch;
        self.seen[self.seen_count] = .{ .identity = forced.identity, .kind = .forced_execution, .fingerprint = fingerprint };
        self.seen_count += 1;
        var exchange = self.exchange;
        const movement = try applyFillToLayer(&exchange, fill, fill.exchange_margin_ppm, false);
        exchange.penalty_atoms = try std.math.add(i128, exchange.penalty_atoms, penalty);
        exchange.settlement_balance_atoms = try std.math.sub(i128, exchange.settlement_balance_atoms, penalty);
        const cash_change = try std.math.sub(i128, exchange.settlement_balance_atoms, self.exchange.settlement_balance_atoms);
        const position_delta: i64 = if (forced.side == .buy) quantity else -quantity;
        try self.appendPositionLedger(forced.identity, .forced_execution, .exchange, .isolated_linear, 0, position_delta);
        try self.appendLedger(forced.identity, .forced_execution, .exchange, .trade, movement);
        if (fee > 0) try self.appendLedger(forced.identity, .forced_execution, .exchange, .fee_expense, -fee);
        if (penalty > 0) try self.appendLedger(forced.identity, .forced_execution, .exchange, .penalty_expense, -penalty);
        self.suspense_settlement_atoms = try std.math.add(i128, self.suspense_settlement_atoms, cash_change);
        self.exchange = exchange;
        if (self.firstInstrument(forced.product) == forced.quantity.instrument)
            self.setDenominator(forced.product, forced.quantity_denominator, forced.quantity_numerator);
        try self.openBreak(forced.identity);
        try self.rememberForcedExecution(forced, false, before);
    }

    fn rememberForcedExecution(self: *Projection, forced: VenueForcedExecution, portfolio_applied: bool, before: [2]ForcedLayerState) !void {
        if (self.applied_forced_execution_count == self.applied_forced_executions.len) return error.EconomicFactCapacityExceeded;
        const cumulative = try std.math.add(u64, self.cumulative_forced_count, 1);
        const ledger = try forcedLedgerDigest(self, forced.identity);
        var applied: AppliedForcedExecution = .{
            .forced = forced,
            .portfolio_applied = portfolio_applied,
            .source_digest = forcedSourceDigest(forced, .{}),
            .payload_digest = undefined,
            .before = before,
            .after = .{ forcedLayerState(&self.portfolio, forced.quantity.instrument), forcedLayerState(&self.exchange, forced.quantity.instrument) },
            .ledger_digest = ledger.digest,
            .ledger_count = ledger.count,
        };
        applied.payload_digest = forcedEconomicDigest(applied);
        self.applied_forced_executions[self.applied_forced_execution_count] = applied;
        self.applied_forced_execution_count += 1;
        self.cumulative_forced_count = cumulative;
    }

    fn reconcile(self: *Projection, snapshot: AccountSnapshot) !void {
        if (snapshot.balance.asset != self.settlement_asset or snapshot.margin.asset != self.settlement_asset)
            return error.InvalidEconomicFact;
        const balance = snapshot.balance.atoms;
        const margin = snapshot.margin.atoms;
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.asBytes(&snapshot.identity));
        hash.update(std.mem.asBytes(&snapshot.balance.asset));
        hash.update(std.mem.asBytes(&snapshot.balance.atoms));
        hash.update(std.mem.asBytes(&snapshot.spot_asset_atoms));
        hash.update(std.mem.asBytes(&snapshot.swap_position_quantity));
        hash.update(std.mem.asBytes(&snapshot.margin.asset));
        hash.update(std.mem.asBytes(&snapshot.margin.atoms));
        if (try self.remember(snapshot.identity, .account_snapshot, hash.final())) return;
        const differs = balance != self.exchange.settlement_balance_atoms or
            snapshot.spot_asset_atoms != self.exchange.spot_asset_atoms or
            snapshot.swap_position_quantity != self.exchange.swap.quantity or
            margin != self.exchange.margin_atoms;
        if (differs) {
            try self.openBreak(snapshot.identity);
        }
    }

    /// Recompute model requirements from the committed rule activation; cash and historical fills stay unchanged.
    pub fn repriceMargin(self: *Projection, instrument: Instrument, portfolio_ppm: i64, exchange_ppm: i64, quantum: i128) !void {
        for (self.extra_portfolios[0..self.extra_portfolio_count]) |*owned| {
            for (owned.layer.instrument_positions[0..owned.layer.instrument_position_count]) |*entry| {
                if (entry.instrument != instrument or entry.product != .isolated_linear) continue;
                entry.margin_atoms = try rateAtoms(entry.position.open_cost_atoms, portfolio_ppm, quantum);
                entry.margin_ppm = portfolio_ppm;
                entry.margin_rounding_atoms = quantum;
            }
            try owned.layer.refreshPositions();
        }
        for ([_]*Layer{ &self.portfolio, &self.exchange }, [_]i64{ portfolio_ppm, exchange_ppm }) |layer, ppm| {
            for (layer.instrument_positions[0..layer.instrument_position_count]) |*entry| {
                if (entry.instrument != instrument or entry.product != .isolated_linear) continue;
                entry.margin_atoms = try rateAtoms(entry.position.open_cost_atoms, ppm, quantum);
                entry.margin_ppm = ppm;
                entry.margin_rounding_atoms = quantum;
            }
            try layer.refreshPositions();
        }
    }

    fn valueAt(self: *Projection, mark: MarkPrice) !void {
        if (mark.price_atoms <= 0 or mark.quantity_denominator <= 0 or mark.quantity_numerator <= 0) return error.InvalidEconomicFact;
        const instrument = if (mark.instrument != 0) mark.instrument else self.firstInstrument(mark.product);
        for (self.extra_portfolios[0..self.extra_portfolio_count]) |*owned| {
            for (owned.layer.instrument_positions[0..owned.layer.instrument_position_count]) |*entry| {
                if (entry.instrument != instrument) continue;
                if (entry.quantity_denominator != mark.quantity_denominator or entry.quantity_numerator != mark.quantity_numerator) return error.InconsistentQuantityDenominator;
                entry.mark_price_atoms = mark.price_atoms;
            }
            try owned.layer.refreshPositions();
        }
        if (mark.instrument == 0 and instrument != 0) {
            for (self.exchange.instrument_positions[0..self.exchange.instrument_position_count]) |entry|
                if (entry.product == mark.product and entry.instrument != instrument) return error.InvalidEconomicFact;
        }
        if (instrument != 0) {
            for ([_]*Layer{ &self.portfolio, &self.exchange }) |layer| {
                const entry = try layer.instrumentMutable(instrument, mark.product);
                if (entry.quantity_denominator != 0 and (entry.quantity_denominator != mark.quantity_denominator or entry.quantity_numerator != mark.quantity_numerator))
                    return error.InconsistentQuantityDenominator;
                entry.quantity_denominator = mark.quantity_denominator;
                entry.quantity_numerator = mark.quantity_numerator;
                entry.mark_price_atoms = mark.price_atoms;
                try layer.refreshPositions();
            }
            if (self.firstInstrument(mark.product) != instrument) return;
        } else if (self.denominator(mark.product) != 0 and (self.denominator(mark.product) != mark.quantity_denominator or
            (if (mark.product == .spot) self.spot_quantity_numerator else self.swap_quantity_numerator) != mark.quantity_numerator))
            return error.InconsistentQuantityDenominator;
        switch (mark.product) {
            .spot => {
                self.spot_mark_price_atoms = mark.price_atoms;
                self.spot_quantity_denominator = mark.quantity_denominator;
                self.spot_quantity_numerator = mark.quantity_numerator;
            },
            .isolated_linear => {
                self.swap_mark_price_atoms = mark.price_atoms;
                self.swap_quantity_denominator = mark.quantity_denominator;
                self.swap_quantity_numerator = mark.quantity_numerator;
            },
        }
        if (instrument == 0) {
            self.portfolio.unrealized_pnl_atoms = try std.math.add(i128, try self.unrealizedAt(.spot, self.portfolio.spot), try self.unrealizedAt(.isolated_linear, self.portfolio.swap));
            self.exchange.unrealized_pnl_atoms = try std.math.add(i128, try self.unrealizedAt(.spot, self.exchange.spot), try self.unrealizedAt(.isolated_linear, self.exchange.swap));
        }
    }

    fn firstInstrument(self: *const Projection, product: canonical.Product) Instrument {
        for (self.exchange.instrument_positions[0..self.exchange.instrument_position_count]) |entry|
            if (entry.product == product) return entry.instrument;
        return 0;
    }

    fn denominator(self: *const Projection, product: canonical.Product) i64 {
        return if (product == .spot) self.spot_quantity_denominator else self.swap_quantity_denominator;
    }

    fn setDenominator(self: *Projection, product: canonical.Product, value: i64, numerator: i64) void {
        if (product == .spot) {
            self.spot_quantity_denominator = value;
            self.spot_quantity_numerator = numerator;
        } else {
            self.swap_quantity_denominator = value;
            self.swap_quantity_numerator = numerator;
        }
    }

    fn unrealizedAt(self: *const Projection, product: canonical.Product, position: Position) !i128 {
        const price = if (product == .spot) self.spot_mark_price_atoms else self.swap_mark_price_atoms;
        if (price == 0) return 0;
        return unrealized(position, try std.math.mul(i128, price, if (product == .spot) self.spot_quantity_numerator else self.swap_quantity_numerator), self.denominator(product));
    }

    fn remember(self: *Projection, identity: u64, kind: FactKind, fingerprint: u64) !bool {
        for (self.seen[0..self.seen_count]) |known| {
            if (known.identity == identity and known.kind == kind) {
                if (known.fingerprint != fingerprint) return error.ConflictingEconomicIdentity;
                return true;
            }
        }
        if (self.seen_count == max_facts) return error.EconomicFactCapacityExceeded;
        self.seen[self.seen_count] = .{ .identity = identity, .kind = kind, .fingerprint = fingerprint };
        self.seen_count += 1;
        return false;
    }

    fn appendLedger(self: *Projection, identity: u64, kind: FactKind, layer: LedgerLayer, account: LedgerAccount, cash_delta: i128) !void {
        if (cash_delta == 0) return;
        if (self.ledger_count == max_ledger_transactions) return error.LedgerCapacityExceeded;
        self.ledger[self.ledger_count] = .{
            .source_identity = identity,
            .kind = kind,
            .layer = layer,
            .posting_count = 2,
            .postings = .{ .{ .account = .cash, .unit = .settlement_atoms, .asset = self.settlement_asset, .amount = cash_delta }, .{ .account = account, .unit = .settlement_atoms, .asset = self.settlement_asset, .amount = try std.math.sub(i128, 0, cash_delta) }, undefined, undefined },
        };
        self.ledger_count += 1;
    }

    fn appendPositionLedger(self: *Projection, identity: u64, kind: FactKind, layer: LedgerLayer, product: canonical.Product, base_asset: canonical.AssetIdentity, quantity_delta: i128) !void {
        if (quantity_delta == 0) return;
        if (self.ledger_count == max_ledger_transactions) return error.LedgerCapacityExceeded;
        const unit: LedgerUnit = if (product == .spot) .base_atoms else .swap_quantity;
        const account: LedgerAccount = if (product == .spot) .spot_asset else .swap_position;
        const asset: canonical.AssetIdentity = if (product == .spot) base_asset else 0;
        self.ledger[self.ledger_count] = .{
            .source_identity = identity,
            .kind = kind,
            .layer = layer,
            .posting_count = 2,
            .postings = .{ .{ .account = account, .unit = unit, .asset = asset, .amount = quantity_delta }, .{ .account = .trade, .unit = unit, .asset = asset, .amount = try std.math.sub(i128, 0, quantity_delta) }, undefined, undefined },
        };
        self.ledger_count += 1;
    }

    fn appendSpotChargeLedger(self: *Projection, identity: u64, kind: FactKind, layer: LedgerLayer, account: LedgerAccount, asset: canonical.AssetIdentity, quantity_delta: i128) !void {
        if (self.ledger_count == max_ledger_transactions) return error.LedgerCapacityExceeded;
        self.ledger[self.ledger_count] = .{
            .source_identity = identity,
            .kind = kind,
            .layer = layer,
            .posting_count = 2,
            .postings = .{ .{ .account = .spot_asset, .unit = .base_atoms, .asset = asset, .amount = quantity_delta }, .{ .account = account, .unit = .base_atoms, .asset = asset, .amount = try std.math.sub(i128, 0, quantity_delta) }, undefined, undefined },
        };
        self.ledger_count += 1;
    }

    fn appendNativeChargeLedger(self: *Projection, identity: u64, kind: FactKind, layer: LedgerLayer, account: LedgerAccount, asset: canonical.AssetIdentity, delta: i128) !void {
        if (self.ledger_count == max_ledger_transactions) return error.LedgerCapacityExceeded;
        self.ledger[self.ledger_count] = .{
            .source_identity = identity,
            .kind = kind,
            .layer = layer,
            .posting_count = 2,
            .postings = .{ .{ .account = .cash, .unit = .native_asset_atoms, .asset = asset, .amount = delta }, .{ .account = account, .unit = .native_asset_atoms, .asset = asset, .amount = try std.math.sub(i128, 0, delta) }, undefined, undefined },
        };
        self.ledger_count += 1;
    }

    fn openBreak(self: *Projection, identity: u64) !void {
        for (self.reconciliation_break_identities[0..self.reconciliation_break_count]) |known| if (known == identity) return;
        if (self.reconciliation_break_count == max_facts) return error.ReconciliationBreakCapacityExceeded;
        self.reconciliation_break_identities[self.reconciliation_break_count] = identity;
        self.reconciliation_break_count += 1;
        self.reconciliation_break = true;
        self.reconciliation_break_identity = identity;
    }
};

fn sortCanonicalEvidence(values: []CanonicalFactEvidence) void {
    var index: usize = 1;
    while (index < values.len) : (index += 1) {
        var cursor = index;
        while (cursor > 0 and values[cursor].identity < values[cursor - 1].identity) : (cursor -= 1)
            std.mem.swap(CanonicalFactEvidence, &values[cursor], &values[cursor - 1]);
    }
}

fn ledgerLessThan(left: LedgerTransaction, right: LedgerTransaction) bool {
    if (left.source_identity != right.source_identity) return left.source_identity < right.source_identity;
    if (left.kind != right.kind) return @intFromEnum(left.kind) < @intFromEnum(right.kind);
    if (left.layer != right.layer) return @intFromEnum(left.layer) < @intFromEnum(right.layer);
    var index: usize = 0;
    while (index < left.posting_count) : (index += 1) {
        const a = left.postings[index];
        const b = right.postings[index];
        if (a.account != b.account) return @intFromEnum(a.account) < @intFromEnum(b.account);
        if (a.unit != b.unit) return @intFromEnum(a.unit) < @intFromEnum(b.unit);
        if (a.asset != b.asset) return a.asset < b.asset;
        if (a.amount != b.amount) return a.amount < b.amount;
    }
    return left.posting_count < right.posting_count;
}

fn sortLedger(values: []LedgerTransaction) void {
    var index: usize = 1;
    while (index < values.len) : (index += 1) {
        var cursor = index;
        while (cursor > 0 and ledgerLessThan(values[cursor], values[cursor - 1])) : (cursor -= 1)
            std.mem.swap(LedgerTransaction, &values[cursor], &values[cursor - 1]);
    }
}

fn hashLayer(hasher: *Sha256, layer: Layer) void {
    hashInt(hasher, u8, @intFromBool(layer.active));
    hashInt(hasher, u8, @intFromBool(layer.funded));
    hashInt(hasher, u8, layer.instrument_position_count);
    var previous_instrument: Instrument = 0;
    for (0..layer.instrument_position_count) |_| {
        var next: ?InstrumentPosition = null;
        for (layer.instrument_positions[0..layer.instrument_position_count]) |entry|
            if (entry.instrument > previous_instrument and (next == null or entry.instrument < next.?.instrument)) {
                next = entry;
            };
        const entry = next orelse unreachable;
        hashInt(hasher, Instrument, entry.instrument);
        hashInt(hasher, u8, @intFromEnum(entry.product));
        hashInt(hasher, u64, entry.rules_version);
        hashInt(hasher, i64, entry.quantity_denominator);
        hashInt(hasher, i64, entry.quantity_numerator);
        hashInt(hasher, i128, entry.price_tick_atoms);
        hashInt(hasher, canonical.AssetIdentity, entry.base_asset);
        hashInt(hasher, i128, entry.base_atoms_per_lot);
        hashInt(hasher, i64, entry.position.quantity);
        hashInt(hasher, i128, entry.position.open_cost_atoms);
        hashInt(hasher, i128, entry.mark_price_atoms);
        hashInt(hasher, i64, entry.margin_ppm);
        hashInt(hasher, i128, entry.margin_rounding_atoms);
        hashInt(hasher, i128, entry.margin_atoms);
        hashInt(hasher, i128, entry.spot_asset_atoms);
        hashInt(hasher, i128, entry.base_fee_atoms);
        hashInt(hasher, i128, entry.base_rebate_atoms);
        previous_instrument = entry.instrument;
    }
    hashInt(hasher, u8, layer.native_asset_count);
    var previous: canonical.AssetIdentity = 0;
    for (0..layer.native_asset_count) |_| {
        var next: ?NativeAssetState = null;
        for (layer.native_assets[0..layer.native_asset_count]) |entry| {
            if (entry.asset > previous and (next == null or entry.asset < next.?.asset)) next = entry;
        }
        const entry = next orelse unreachable;
        hashInt(hasher, canonical.AssetIdentity, entry.asset);
        hashInt(hasher, i128, entry.balance_atoms);
        hashInt(hasher, i128, entry.fee_atoms);
        hashInt(hasher, i128, entry.rebate_atoms);
        previous = entry.asset;
    }
    hashInt(hasher, i128, layer.settlement_balance_atoms);
    hashInt(hasher, i128, layer.spot_asset_atoms);
    hashInt(hasher, i128, layer.base_fee_atoms);
    hashInt(hasher, i128, layer.base_rebate_atoms);
    hashInt(hasher, i64, layer.spot.quantity);
    hashInt(hasher, i128, layer.spot.open_cost_atoms);
    hashInt(hasher, i64, layer.swap.quantity);
    hashInt(hasher, i128, layer.swap.open_cost_atoms);
    hashInt(hasher, i128, layer.margin_atoms);
    hashInt(hasher, i128, layer.fee_atoms);
    hashInt(hasher, i128, layer.rebate_atoms);
    hashInt(hasher, i128, layer.funding_atoms);
    hashInt(hasher, i128, layer.penalty_atoms);
    hashInt(hasher, i128, layer.realized_pnl_atoms);
    hashInt(hasher, i128, layer.unrealized_pnl_atoms);
}

fn nativeBalance(balances: []const canonical.AssetAmount, asset: canonical.AssetIdentity) i128 {
    for (balances) |balance| if (balance.asset == asset) return balance.atoms;
    return 0;
}

fn hashNativeBalances(hasher: *Sha256, balances: []const canonical.AssetAmount) void {
    hashInt(hasher, u8, @intCast(balances.len));
    var previous: canonical.AssetIdentity = 0;
    for (balances) |_| {
        var next: ?canonical.AssetAmount = null;
        for (balances) |balance| {
            if (balance.asset > previous and (next == null or balance.asset < next.?.asset)) next = balance;
        }
        const balance = next orelse unreachable;
        hashInt(hasher, canonical.AssetIdentity, balance.asset);
        hashInt(hasher, i128, balance.atoms);
        previous = balance.asset;
    }
}

fn hashInt(hasher: *Sha256, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    hasher.update(&bytes);
}

fn sameAttributedEconomics(portfolio: Layer, exchange: Layer) bool {
    if (portfolio.instrument_position_count != exchange.instrument_position_count) return false;
    for (portfolio.instrument_positions[0..portfolio.instrument_position_count]) |entry| {
        const other = exchange.instrumentPosition(entry.instrument) orelse return false;
        var normalized = other;
        normalized.margin_ppm = entry.margin_ppm;
        normalized.margin_rounding_atoms = entry.margin_rounding_atoms;
        normalized.margin_atoms = entry.margin_atoms;
        if (!std.meta.eql(entry, normalized)) return false;
    }
    return portfolio.spot_asset_atoms == exchange.spot_asset_atoms and
        portfolio.base_fee_atoms == exchange.base_fee_atoms and portfolio.base_rebate_atoms == exchange.base_rebate_atoms and
        std.meta.eql(portfolio.spot, exchange.spot) and
        std.meta.eql(portfolio.swap, exchange.swap) and
        portfolio.fee_atoms == exchange.fee_atoms and
        portfolio.rebate_atoms == exchange.rebate_atoms and
        portfolio.funding_atoms == exchange.funding_atoms and
        portfolio.penalty_atoms == exchange.penalty_atoms and
        portfolio.realized_pnl_atoms == exchange.realized_pnl_atoms and
        portfolio.unrealized_pnl_atoms == exchange.unrealized_pnl_atoms;
}

fn applyFillToLayer(layer: *Layer, fill: Fill, margin_ppm: i64, shadow: bool) !i128 {
    const quantity = std.math.cast(i64, fill.quantity.lots) orelse return error.Overflow;
    if (fill.price_tick_value.atoms <= 0 or fill.quantity_denominator <= 0)
        return error.InvalidEconomicFact;
    const fee = fill.fee.atoms;
    const rebate = fill.rebate.atoms;
    const price = try std.math.mul(i128, fill.price.ticks, fill.price_tick_value.atoms);
    const numerator = try std.math.mul(i128, try std.math.mul(i128, quantity, price), fill.quantity_numerator);
    if (@rem(numerator, fill.quantity_denominator) != 0) return error.InexactEconomicAmount;
    const notional = @divExact(numerator, fill.quantity_denominator);
    const entry = try layer.instrumentMutable(fill.quantity.instrument, fill.product);
    if (entry.quantity_denominator != 0 and (entry.quantity_denominator != fill.quantity_denominator or entry.quantity_numerator != fill.quantity_numerator))
        return error.InconsistentQuantityDenominator;
    if ((entry.rules_version != 0 and entry.rules_version != fill.quantity.rules_version) or
        (entry.price_tick_atoms != 0 and entry.price_tick_atoms != fill.price_tick_value.atoms) or
        (fill.product == .spot and entry.base_asset != 0 and (entry.base_asset != fill.base_atom_value.asset or entry.base_atoms_per_lot != fill.base_atom_value.atoms)))
        return error.InvalidEconomicFact;
    entry.rules_version = fill.quantity.rules_version;
    entry.quantity_denominator = fill.quantity_denominator;
    entry.quantity_numerator = fill.quantity_numerator;
    entry.price_tick_atoms = fill.price_tick_value.atoms;
    const net_fee = try std.math.sub(i128, fee, rebate);
    layer.fee_atoms = try std.math.add(i128, layer.fee_atoms, fee);
    layer.rebate_atoms = try std.math.add(i128, layer.rebate_atoms, rebate);
    if (fill.product == .spot) {
        const direction: i64 = if (fill.side == .buy) 1 else -1;
        const traded_delta = try std.math.mul(i64, direction, quantity);
        const native_delta = try std.math.mul(i128, traded_delta, fill.base_atom_value.atoms);
        const inventory = try layer.nativeAssetMutable(fill.base_atom_value.asset);
        const delta = try std.math.add(i128, native_delta, try std.math.sub(i128, fill.base_rebate.atoms, fill.base_fee.atoms));
        const next_asset = try std.math.add(i128, inventory.balance_atoms, delta);
        if (next_asset < 0) return error.InsufficientSpotAsset;
        const gross_quantity = try std.math.sub(i64, quantity, fill.inventory_only_lots);
        // The integer tail belongs to inventory-only proceeds, preserving the exact total price.
        const gross_notional = @divFloor(try std.math.mul(i128, notional, gross_quantity), quantity);
        const realized_gross = if (gross_quantity == 0) @as(i128, 0) else try updatePosition(&entry.position, direction, gross_quantity, gross_notional);
        var realized = try std.math.add(i128, realized_gross, try std.math.sub(i128, notional, gross_notional));
        inventory.balance_atoms = next_asset;
        entry.base_asset = fill.base_atom_value.asset;
        entry.base_atoms_per_lot = fill.base_atom_value.atoms;
        entry.spot_asset_atoms = try std.math.add(i128, entry.spot_asset_atoms, delta);
        entry.base_fee_atoms = try std.math.add(i128, entry.base_fee_atoms, fill.base_fee.atoms);
        entry.base_rebate_atoms = try std.math.add(i128, entry.base_rebate_atoms, fill.base_rebate.atoms);
        // A base-asset fee is a ledger debit, so it need not have a sale
        // behind it. Release the remaining acquisition cost when the last
        // sellable inventory leaves this instrument.
        if (shadow and fill.side == .sell and entry.spot_asset_atoms == 0 and entry.position.quantity > 0) {
            realized = try std.math.sub(i128, realized, entry.position.open_cost_atoms);
            entry.position = .{};
        }
        const trade_cash_delta = if (fill.side == .buy) -notional else notional;
        layer.settlement_balance_atoms = try std.math.add(i128, layer.settlement_balance_atoms, try std.math.sub(i128, trade_cash_delta, net_fee));
        layer.realized_pnl_atoms = try std.math.add(i128, layer.realized_pnl_atoms, realized);
        try layer.refreshPositions();
        return trade_cash_delta;
    } else if (fill.product == .isolated_linear) {
        const direction: i64 = if (fill.side == .buy) 1 else -1;
        const realized = try updatePosition(&entry.position, direction, quantity, notional);
        entry.margin_ppm = margin_ppm;
        entry.margin_rounding_atoms = fill.margin_rounding_atoms;
        entry.margin_atoms = try rateAtoms(entry.position.open_cost_atoms, margin_ppm, fill.margin_rounding_atoms);
        layer.settlement_balance_atoms = try std.math.add(i128, layer.settlement_balance_atoms, try std.math.sub(i128, realized, net_fee));
        layer.realized_pnl_atoms = try std.math.add(i128, layer.realized_pnl_atoms, realized);
        try layer.refreshPositions();
        return realized;
    } else return error.UnknownInstrument;
}

fn updatePosition(position: *Position, direction: i64, quantity: i64, notional: i128) !i128 {
    const signed_quantity = try std.math.mul(i64, direction, quantity);
    if (position.quantity == 0 or (position.quantity > 0) == (signed_quantity > 0)) {
        position.quantity = try std.math.add(i64, position.quantity, signed_quantity);
        position.open_cost_atoms = try std.math.add(i128, position.open_cost_atoms, notional);
        return 0;
    }
    const closing = @min(abs(position.quantity), quantity);
    const released_cost = @divFloor(try std.math.mul(i128, position.open_cost_atoms, closing), abs(position.quantity));
    const closing_notional = @divFloor(try std.math.mul(i128, notional, closing), quantity);
    const realized = if (position.quantity > 0) try std.math.sub(i128, closing_notional, released_cost) else try std.math.sub(i128, released_cost, closing_notional);
    const next = try std.math.add(i64, position.quantity, signed_quantity);
    if (next == 0) {
        position.* = .{};
    } else if ((next > 0) == (position.quantity > 0)) {
        position.quantity = next;
        position.open_cost_atoms = try std.math.sub(i128, position.open_cost_atoms, released_cost);
    } else {
        position.quantity = next;
        position.open_cost_atoms = try std.math.sub(i128, notional, closing_notional);
    }
    return realized;
}

fn unrealized(position: Position, price: i128, denominator: i64) !i128 {
    if (position.quantity == 0) return 0;
    const value = try ceilPositive(try std.math.mul(i128, abs(position.quantity), price), denominator);
    return if (position.quantity > 0) try std.math.sub(i128, value, position.open_cost_atoms) else try std.math.sub(i128, position.open_cost_atoms, value);
}

fn fingerprintFunding(funding: FundingSettlement) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&funding.amount.asset));
    hasher.update(std.mem.asBytes(&funding.amount.atoms));
    hasher.update(&.{@intFromBool(funding.portfolio_ownership_proven)});
    return hasher.final();
}

fn fundingAbsoluteAmount(funding: FundingSettlement) !i128 {
    return if (funding.amount.atoms < 0) try std.math.sub(i128, 0, funding.amount.atoms) else funding.amount.atoms;
}

pub fn coreFundingDigest(funding: FundingSettlement) history.Digest {
    var economic = funding;
    economic.canonical_digest = null;
    var bytes: [256]u8 = undefined;
    return history.hash(codec.encodeBare(&bytes, economic) catch unreachable);
}

pub fn fundingEconomicDigest(funding: FundingSettlement, portfolio_applied: bool) history.Digest {
    const Result = struct { identity: u64, asset: canonical.AssetIdentity, exchange_delta: i128, portfolio_delta: i128, suspense_delta: i128, portfolio_applied: bool };
    const result: Result = .{ .identity = funding.identity, .asset = funding.amount.asset, .exchange_delta = funding.amount.atoms, .portfolio_delta = if (portfolio_applied) funding.amount.atoms else 0, .suspense_delta = if (portfolio_applied) 0 else funding.amount.atoms, .portfolio_applied = portfolio_applied };
    var bytes: [256]u8 = undefined;
    return history.hash(codec.encodeBare(&bytes, result) catch unreachable);
}

fn forcedLayerState(layer: *const Layer, instrument: Instrument) ForcedLayerState {
    return .{ .instrument_position = layer.instrumentPosition(instrument), .balance_atoms = layer.settlement_balance_atoms, .margin_atoms = layer.margin_atoms, .realized_pnl_atoms = layer.realized_pnl_atoms, .unrealized_pnl_atoms = layer.unrealized_pnl_atoms, .fee_atoms = layer.fee_atoms, .penalty_atoms = layer.penalty_atoms };
}

pub fn forcedSourceDigest(forced: VenueForcedExecution, source: ForcedSource) history.Digest {
    if (source.core_payload_len != 0) return history.hash(source.core_payload_bytes[0..source.core_payload_len]);
    var bytes: [512]u8 = undefined;
    return history.hash(codec.encodeBare(&bytes, forced) catch unreachable);
}

pub fn forcedEconomicDigest(applied: AppliedForcedExecution) history.Digest {
    const Result = struct { forced: VenueForcedExecution, portfolio_applied: bool, before: [2]ForcedLayerState, after: [2]ForcedLayerState, ledger_digest: history.Digest, ledger_count: u8 };
    var bytes: [4096]u8 = undefined;
    return history.hash(codec.encodeBare(&bytes, Result{ .forced = applied.forced, .portfolio_applied = applied.portfolio_applied, .before = applied.before, .after = applied.after, .ledger_digest = applied.ledger_digest, .ledger_count = applied.ledger_count }) catch unreachable);
}

fn forcedLedgerDigest(projection: *const Projection, identity: u64) !struct { digest: history.Digest, count: u8 } {
    var hasher = Sha256.init(.{});
    hasher.update("ForcedLedgerV1\x00");
    var count: u8 = 0;
    for (projection.ledger[0..projection.ledger_count]) |transaction| if (transaction.kind == .forced_execution and transaction.source_identity == identity) {
        if (transaction.posting_count > transaction.postings.len) return error.InvalidEconomicFact;
        var normalized = transaction;
        @memset(normalized.postings[normalized.posting_count..], std.mem.zeroes(LedgerPosting));
        var bytes: [1024]u8 = undefined;
        hasher.update(try codec.encodeBare(&bytes, normalized));
        count = try std.math.add(u8, count, 1);
    };
    hashInt(&hasher, u8, count);
    var digest: history.Digest = undefined;
    hasher.final(&digest);
    return .{ .digest = digest, .count = count };
}

fn validateForcedSource(forced: VenueForcedExecution, source: ForcedSource) !void {
    if (forced.identity == 0 or source.core_payload_len > source.core_payload_bytes.len or !std.mem.allEqual(u8, source.core_payload_bytes[source.core_payload_len..], 0)) return error.InvalidEconomicFact;
    if (source.core_times) |times| if (times.presence.reserved != 0 or source.core_event_identity == 0 or source.core_payload_len == 0) return error.InvalidEconomicFact;
    if (source.instrument != 0 and (source.instrument != forced.quantity.instrument or source.rules_version != forced.quantity.rules_version)) return error.InvalidEconomicFact;
    if (source.core_payload_len != 0) {
        const original = try codec.decodeBare(source.core_payload_bytes[0..source.core_payload_len], @import("../trading/trading_shard_event.zig").VenueForcedExecution);
        if (original.portfolio_identity != 0 and original.portfolio_identity != source.portfolio) return error.InvalidEconomicFact;
        if (original.canonical_source) |origin| {
            try origin.validate();
            const execution = origin.execution;
            if (execution.identity != forced.source_identity or execution.exchange_account != source.exchange_account or
                execution.instrument != source.instrument or execution.rules_version != source.rules_version or
                execution.quantity.lots < forced.quantity.lots or execution.price.ticks != forced.price.ticks or
                @intFromEnum(execution.side) != @intFromEnum(forced.side) or
                execution.fee == null or execution.penalty == null or execution.realized_pnl == null or
                execution.fee.?.asset != forced.fee.asset or execution.penalty.?.asset != forced.penalty.asset or
                execution.realized_pnl.?.asset != forced.fee.asset or
                execution.fee.?.atoms < forced.fee.atoms or execution.penalty.?.atoms < forced.penalty.atoms) return error.InvalidEconomicFact;
        }
        if ((original.instrument != 0 and (original.instrument != forced.quantity.instrument or original.rules_version != forced.quantity.rules_version)) or original.execution_id != forced.identity or original.source_identity != forced.source_identity or
            @intFromEnum(original.side) != @intFromEnum(forced.side) or original.quantity != forced.quantity.lots or original.price_ticks != forced.price.ticks or
            original.fee_atoms != forced.fee.atoms or original.penalty_atoms != forced.penalty.atoms or !std.meta.eql(original.expected_realized_pnl_atoms, forced.expected_realized_pnl_atoms)) return error.InvalidEconomicFact;
    }
}

pub fn fundingSourceDigest(funding: FundingSettlement, source: FundingSource) !history.Digest {
    if (source.canonical_funding) |original| {
        var bytes: [4096]u8 = undefined;
        return history.hash(try @import("../persistence/canonical_event_codec.zig").encodePayload(&bytes, .{ .funding_settlement = original }));
    }
    if (source.core_payload_len != 0) return history.hash(source.core_payload_bytes[0..source.core_payload_len]);
    return funding.canonical_digest orelse coreFundingDigest(funding);
}

fn validateFundingSource(funding: FundingSettlement, source: FundingSource) !void {
    if (source.core_times) |times| {
        if (source.canonical_funding != null or source.core_event_identity == 0 or source.core_payload_len == 0 or times.presence.reserved != 0 or
            !std.meta.eql(source.exchange_time_utc_ns, if (times.presence.source) @as(?u64, times.source) else null) or
            source.received_time_utc_ns != (if (times.presence.receive) times.receive else 0) or
            source.received_monotonic_ns != (if (times.presence.monotonic) times.monotonic else 0) or
            !std.meta.eql(source.audit_time_utc_ns, if (times.presence.wall) @as(?u64, times.wall) else null)) return error.InvalidEconomicFact;
    }
    if (source.canonical_envelope) |envelope| {
        if (source.canonical_funding == null or envelope.exchange_account != source.exchange_account or
            envelope.instrument != source.instrument or envelope.asset != funding.amount.asset or
            (envelope.times.receive_utc_ns orelse 0) != source.received_time_utc_ns or (envelope.times.monotonic_ns orelse 0) != source.received_monotonic_ns or
            !std.meta.eql(envelope.times.audit_utc_ns, source.audit_time_utc_ns)) return error.InvalidEconomicFact;
    }
    if (funding.identity == 0 or source.core_payload_len > source.core_payload_bytes.len or
        !std.mem.allEqual(u8, source.core_payload_bytes[source.core_payload_len..], 0) or
        (source.canonical_funding != null and source.core_payload_len != 0)) return error.InvalidEconomicFact;
    if (source.canonical_funding) |original| {
        if (original.identity != funding.identity or original.exchange_account != source.exchange_account or
            original.instrument != source.instrument or original.rules_version != source.rules_version or
            source.exchange_time_utc_ns != original.settlement_time_utc_ns or
            !std.meta.eql(original.amount, funding.amount) or funding.canonical_digest == null or
            (funding.portfolio_ownership_proven != (source.ownership != null)) or !std.mem.eql(u8, &funding.canonical_digest.?, &try fundingSourceDigest(funding, source))) return error.InvalidEconomicFact;
    }
    if (source.ownership) |proof| {
        if (source.canonical_funding == null or proof.account != source.exchange_account or proof.instrument != source.instrument or
            proof.source_identity != funding.identity or proof.binding.portfolio == 0 or proof.binding.portfolio != source.portfolio or
            proof.binding.domain == 0 or proof.binding.stream == 0 or proof.binding.deployment == 0 or proof.binding.epoch == 0 or
            !std.mem.eql(u8, &proof.source_digest, &try fundingSourceDigest(funding, source))) return error.InvalidEconomicFact;
    }
    if (source.core_payload_len != 0) {
        const original = try codec.decodeBare(source.core_payload_bytes[0..source.core_payload_len], @import("../trading/trading_shard_event.zig").FundingSettlement);
        if (original.settlement_id != funding.identity or original.amount_atoms != funding.amount.atoms or funding.canonical_digest != null) return error.InvalidEconomicFact;
    }
}

pub fn coreFillDigest(fill: Fill) [Sha256.digest_length]u8 {
    var hash = Sha256.init(.{});
    hashFill(&hash, fill);
    return hash.finalResult();
}

fn fingerprintFill(fill: Fill) u64 {
    var hash = std.hash.Wyhash.init(0);
    hashFill(&hash, fill);
    return hash.final();
}

fn hashFill(hash: anytype, fill: Fill) void {
    hash.update(std.mem.asBytes(&fill.inventory_only_lots));
    hash.update(std.mem.asBytes(&fill.identity));
    hash.update(std.mem.asBytes(&fill.order_id));
    hash.update(std.mem.asBytes(&fill.quantity.instrument));
    hash.update(std.mem.asBytes(&fill.quantity.rules_version));
    hash.update(&.{@intFromEnum(fill.side)});
    hash.update(std.mem.asBytes(&fill.quantity.lots));
    hash.update(std.mem.asBytes(&fill.price.ticks));
    hash.update(std.mem.asBytes(&fill.price_tick_value.asset));
    hash.update(std.mem.asBytes(&fill.price_tick_value.atoms));
    hash.update(std.mem.asBytes(&fill.quantity_denominator));
    hash.update(std.mem.asBytes(&fill.fee.asset));
    hash.update(std.mem.asBytes(&fill.fee.atoms));
    hash.update(std.mem.asBytes(&fill.rebate.asset));
    hash.update(std.mem.asBytes(&fill.rebate.atoms));
    hash.update(std.mem.asBytes(&fill.base_atom_value.asset));
    hash.update(std.mem.asBytes(&fill.base_atom_value.atoms));
    hash.update(std.mem.asBytes(&fill.quantity_numerator));
    hash.update(std.mem.asBytes(&fill.base_fee.asset));
    hash.update(std.mem.asBytes(&fill.base_fee.atoms));
    hash.update(std.mem.asBytes(&fill.base_rebate.asset));
    hash.update(std.mem.asBytes(&fill.base_rebate.atoms));
    for ([_]?canonical.AssetAmount{ fill.native_fee, fill.native_rebate }) |amount| {
        hash.update(&.{@intFromBool(amount != null)});
        if (amount) |value| {
            hash.update(std.mem.asBytes(&value.asset));
            hash.update(std.mem.asBytes(&value.atoms));
        }
    }
    hash.update(std.mem.asBytes(&fill.portfolio_margin_ppm));
    hash.update(std.mem.asBytes(&fill.exchange_margin_ppm));
    hash.update(std.mem.asBytes(&fill.margin_rounding_atoms));
    hash.update(&.{@intFromEnum(fill.product)});
}

fn fingerprintForced(forced: VenueForcedExecution) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(std.mem.asBytes(&forced.identity));
    hash.update(std.mem.asBytes(&forced.source_identity));
    hash.update(&.{@intFromEnum(forced.side)});
    hash.update(std.mem.asBytes(&forced.quantity.instrument));
    hash.update(std.mem.asBytes(&forced.quantity.rules_version));
    hash.update(std.mem.asBytes(&forced.quantity.lots));
    hash.update(std.mem.asBytes(&forced.price.ticks));
    hash.update(std.mem.asBytes(&forced.price_tick_value.asset));
    hash.update(std.mem.asBytes(&forced.price_tick_value.atoms));
    hash.update(std.mem.asBytes(&forced.quantity_denominator));
    hash.update(std.mem.asBytes(&forced.quantity_numerator));
    hash.update(std.mem.asBytes(&forced.fee.asset));
    hash.update(std.mem.asBytes(&forced.fee.atoms));
    hash.update(std.mem.asBytes(&forced.penalty.asset));
    hash.update(std.mem.asBytes(&forced.penalty.atoms));
    hash.update(&.{@intFromBool(forced.expected_realized_pnl_atoms != null)});
    if (forced.expected_realized_pnl_atoms) |pnl| hash.update(std.mem.asBytes(&pnl));
    hash.update(std.mem.asBytes(&forced.portfolio_margin_ppm));
    hash.update(std.mem.asBytes(&forced.exchange_margin_ppm));
    hash.update(std.mem.asBytes(&forced.margin_rounding_atoms));
    hash.update(&.{@intFromEnum(forced.product)});
    return hash.final();
}

fn abs(value: i64) i64 {
    return std.math.cast(i64, if (@as(i128, value) < 0) -@as(i128, value) else @as(i128, value)) orelse std.math.maxInt(i64);
}

fn ceilPositive(numerator: i128, denominator: i128) !i128 {
    if (numerator < 0 or denominator <= 0) return error.InvalidEconomicFact;
    return std.math.add(i128, @divFloor(numerator, denominator), @as(i128, if (@rem(numerator, denominator) == 0) 0 else 1));
}

fn rateAtoms(notional: i128, ppm: i64, quantum: i128) !i128 {
    if (ppm < 0 or quantum <= 0) return error.InvalidEconomicFact;
    return std.math.mul(i128, try ceilPositive(try std.math.mul(i128, notional, ppm), try std.math.mul(i128, 1_000_000, quantum)), quantum);
}

fn fixtureQuantity(lots: i128) canonical.InstrumentQuantity {
    return .{ .instrument = 2, .rules_version = 1, .lots = lots };
}

fn fixturePrice(ticks: i128) canonical.InstrumentPrice {
    return .{ .instrument = 2, .rules_version = 1, .ticks = ticks };
}

fn fixtureAmount(atoms: i128) canonical.AssetAmount {
    return .{ .asset = settlement_asset, .atoms = atoms };
}

test "different spot and perpetual instruments retain their own units inventory and marks through replay" {
    const fills = [_]Fill{
        .{ .identity = 1, .order_id = 1, .side = .buy, .product = .spot, .quantity = .{ .instrument = 101, .rules_version = 1, .lots = 10 }, .price = .{ .instrument = 101, .rules_version = 1, .ticks = 100 }, .price_tick_value = fixtureAmount(10), .quantity_denominator = 10, .base_atom_value = .{ .asset = 2, .atoms = 100 }, .base_fee = .{ .asset = 2, .atoms = 3 }, .fee = fixtureAmount(2) },
        .{ .identity = 2, .order_id = 2, .side = .buy, .product = .spot, .quantity = .{ .instrument = 102, .rules_version = 1, .lots = 4 }, .price = .{ .instrument = 102, .rules_version = 1, .ticks = 50 }, .price_tick_value = fixtureAmount(5), .quantity_denominator = 2, .base_atom_value = .{ .asset = 3, .atoms = 10 }, .base_fee = .{ .asset = 3, .atoms = 1 }, .fee = fixtureAmount(3) },
        .{ .identity = 3, .order_id = 3, .side = .buy, .product = .isolated_linear, .quantity = .{ .instrument = 201, .rules_version = 1, .lots = 6 }, .price = .{ .instrument = 201, .rules_version = 1, .ticks = 100 }, .price_tick_value = fixtureAmount(4), .quantity_denominator = 3, .portfolio_margin_ppm = 100_000, .exchange_margin_ppm = 80_000, .fee = fixtureAmount(4) },
        .{ .identity = 4, .order_id = 4, .side = .buy, .product = .isolated_linear, .quantity = .{ .instrument = 202, .rules_version = 1, .lots = 8 }, .price = .{ .instrument = 202, .rules_version = 1, .ticks = 80 }, .price_tick_value = fixtureAmount(2), .quantity_denominator = 4, .quantity_numerator = 2, .portfolio_margin_ppm = 150_000, .exchange_margin_ppm = 100_000, .fee = fixtureAmount(5) },
    };
    const prices = [_]i128{ 1_200, 300, 500, 200 };
    var reference: ?Projection = null;
    for ([_][4]usize{ .{ 0, 1, 2, 3 }, .{ 3, 2, 1, 0 } }) |order| {
        var projection: Projection = .{};
        projection.portfolio.settlement_balance_atoms = 10_000;
        projection.exchange.settlement_balance_atoms = 10_000;
        for (fills, prices) |fill, price| try projection.apply(.{ .mark_price = .{ .instrument = fill.quantity.instrument, .product = fill.product, .price_atoms = price, .quantity_denominator = fill.quantity_denominator, .quantity_numerator = fill.quantity_numerator } });
        for (order) |index| try std.testing.expect(try projection.applyCanonicalFill(fills[index], coreFillDigest(fills[index])));
        try std.testing.expectEqual(@as(i128, 997), projection.portfolio.spotInventoryAtoms(2));
        try std.testing.expectEqual(@as(i128, 39), projection.portfolio.spotInventoryAtoms(3));
        try std.testing.expectEqual(@as(i128, 8_486), projection.portfolio.settlement_balance_atoms);
        try std.testing.expectEqual(@as(i128, 176), projection.portfolio.margin_atoms);
        try std.testing.expectEqual(@as(i128, 128), projection.exchange.margin_atoms);
        try std.testing.expectEqual(@as(i128, 660), projection.portfolio.unrealized_pnl_atoms);
        for (fills) |fill| try std.testing.expectEqual(@as(i64, @intCast(fill.quantity.lots)), projection.portfolio.positionForInstrument(fill.quantity.instrument).quantity);
        const before = projection.digest();
        for (fills) |fill| try std.testing.expect(!try projection.applyCanonicalFill(fill, coreFillDigest(fill)));
        try std.testing.expectEqualSlices(u8, &before, &projection.digest());
        if (reference) |prior| {
            for (fills) |fill| try std.testing.expectEqualDeep(prior.portfolio.instrumentPosition(fill.quantity.instrument), projection.portfolio.instrumentPosition(fill.quantity.instrument));
            for ([_]canonical.AssetIdentity{ 2, 3 }) |asset| {
                try std.testing.expectEqualDeep(prior.portfolio.nativeAsset(asset), projection.portfolio.nativeAsset(asset));
                try std.testing.expectEqualDeep(prior.exchange.nativeAsset(asset), projection.exchange.nativeAsset(asset));
            }
            try std.testing.expectEqualDeep(prior.portfolio.spot, projection.portfolio.spot);
            try std.testing.expectEqualDeep(prior.portfolio.swap, projection.portfolio.swap);
        } else reference = projection;
        const other = projection.portfolio.instrumentPosition(202).?;
        try projection.apply(.{ .mark_price = .{ .instrument = 201, .product = .isolated_linear, .price_atoms = 600, .quantity_denominator = 3 } });
        try std.testing.expectEqualDeep(other, projection.portfolio.instrumentPosition(202).?);
        try std.testing.expectEqual(@as(i128, 860), projection.portfolio.unrealized_pnl_atoms);
        var incompatible = fills[1];
        incompatible.identity = 20;
        incompatible.quantity_denominator = 1;
        const valid = projection.digest();
        try std.testing.expectError(error.InconsistentQuantityDenominator, projection.apply(.{ .fill = incompatible }));
        try std.testing.expectEqualSlices(u8, &valid, &projection.digest());
        try std.testing.expectError(error.InvalidEconomicFact, projection.apply(.{ .mark_price = .{ .product = .spot, .price_atoms = 1_300, .quantity_denominator = 10 } }));
        try std.testing.expectEqualSlices(u8, &valid, &projection.digest());
        try projection.assertClosed();
    }
}

test "sibling base fees and rebates debit native inventory once in either fill order" {
    const opening: Fill = .{ .identity = 1, .order_id = 1, .side = .buy, .product = .spot, .quantity = .{ .instrument = 101, .rules_version = 1, .lots = 10 }, .price = .{ .instrument = 101, .rules_version = 1, .ticks = 100 }, .price_tick_value = fixtureAmount(10), .quantity_denominator = 10, .base_atom_value = .{ .asset = 2, .atoms = 100 } };
    var sibling = opening;
    sibling.identity = 2;
    sibling.order_id = 2;
    sibling.quantity = .{ .instrument = 102, .rules_version = 1, .lots = 4 };
    sibling.price = .{ .instrument = 102, .rules_version = 1, .ticks = 50 };
    sibling.price_tick_value = fixtureAmount(5);
    sibling.quantity_denominator = 2;
    sibling.base_atom_value = .{ .asset = 3, .atoms = 10 };
    sibling.native_fee = .{ .asset = 2, .atoms = 25 };
    sibling.native_rebate = .{ .asset = 2, .atoms = 5 };
    var additional = opening;
    additional.identity = 3;
    additional.order_id = 3;
    additional.quantity.lots = 2;
    const fills = [_]Fill{ sibling, additional };
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
        var projection: Projection = .{};
        projection.portfolio.settlement_balance_atoms = 10_000;
        projection.exchange.settlement_balance_atoms = 10_000;
        try std.testing.expect(try projection.applyCanonicalFill(opening, coreFillDigest(opening)));
        for (order) |index| try std.testing.expect(try projection.applyCanonicalFill(fills[index], coreFillDigest(fills[index])));
        for ([_]Layer{ projection.portfolio, projection.exchange }) |layer| {
            try std.testing.expectEqual(@as(i128, 1_180), layer.spotInventoryAtoms(2));
            try std.testing.expectEqual(@as(i128, 40), layer.spotInventoryAtoms(3));
            try std.testing.expectEqual(@as(i128, 1_180), layer.spot_asset_atoms);
            try std.testing.expectEqual(@as(i128, 25), layer.nativeAsset(2).?.fee_atoms);
            try std.testing.expectEqual(@as(i128, 5), layer.nativeAsset(2).?.rebate_atoms);
            try std.testing.expectEqualDeep(Position{ .quantity = 12, .open_cost_atoms = 1_200 }, layer.positionForInstrument(101));
            try std.testing.expectEqualDeep(Position{ .quantity = 4, .open_cost_atoms = 500 }, layer.positionForInstrument(102));
            try std.testing.expectEqual(@as(i128, 8_300), layer.settlement_balance_atoms);
        }
        const before = projection.digest();
        for (fills) |fill| try std.testing.expect(!try projection.applyCanonicalFill(fill, coreFillDigest(fill)));
        try std.testing.expectEqualSlices(u8, &before, &projection.digest());
        try projection.assertClosed();
    }
}

test "instrument position bound rejects the next instrument without replacing existing marks" {
    var projection: Projection = .{};
    for (1..max_instrument_positions + 1) |identity|
        try projection.apply(.{ .mark_price = .{ .instrument = identity, .product = .isolated_linear, .price_atoms = 100 + @as(i128, @intCast(identity)), .quantity_denominator = 1 } });
    const before = projection.digest();
    try std.testing.expectError(error.InstrumentPositionCapacityExceeded, projection.apply(.{ .mark_price = .{ .instrument = max_instrument_positions + 1, .product = .spot, .price_atoms = 200, .quantity_denominator = 1 } }));
    try std.testing.expectEqualSlices(u8, &before, &projection.digest());
    try std.testing.expectEqual(@as(u8, 125), projection.exchange.instrument_position_count);
}

test "partial fills close two layers with average cost fees rebates margin and valuation" {
    var projection: Projection = .{};
    projection.portfolio.settlement_balance_atoms = 10_000_000;
    projection.exchange.settlement_balance_atoms = 10_000_000;
    try projection.apply(.{ .fill = .{ .identity = 1, .side = .buy, .quantity = fixtureQuantity(4), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(3), .rebate = fixtureAmount(1), .portfolio_margin_ppm = 100_000, .exchange_margin_ppm = 80_000, .product = .isolated_linear } });
    try projection.apply(.{ .fill = .{ .identity = 2, .side = .buy, .quantity = fixtureQuantity(6), .price = fixturePrice(110), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(4), .portfolio_margin_ppm = 100_000, .exchange_margin_ppm = 80_000, .product = .isolated_linear } });
    try projection.apply(.{ .fill = .{ .identity = 3, .side = .sell, .quantity = fixtureQuantity(5), .price = fixturePrice(120), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(2), .portfolio_margin_ppm = 100_000, .exchange_margin_ppm = 80_000, .product = .isolated_linear } });
    try projection.apply(.{ .mark_price = .{ .product = .isolated_linear, .price_atoms = 115, .quantity_denominator = 1 } });
    try std.testing.expectEqual(@as(i64, 5), projection.portfolio.swap.quantity);
    try std.testing.expectEqual(@as(i64, 530), projection.portfolio.swap.open_cost_atoms);
    try std.testing.expectEqual(@as(i64, 70), projection.portfolio.realized_pnl_atoms);
    try std.testing.expectEqual(@as(i64, 45), projection.portfolio.unrealized_pnl_atoms);
    try std.testing.expectEqual(@as(i64, 53), projection.portfolio.margin_atoms);
    try std.testing.expectEqual(@as(i64, 43), projection.exchange.margin_atoms);
    try std.testing.expectEqual(@as(i64, 9), projection.portfolio.fee_atoms);
    try std.testing.expectEqual(@as(i64, 1), projection.portfolio.rebate_atoms);
    try std.testing.expectEqual(@as(u8, 16), projection.ledger_count);
    try projection.assertClosed();
}

test "spot base-asset fee preserves gross traded lots and open cost" {
    var projection: Projection = .{};
    projection.portfolio.settlement_balance_atoms = 10_000;
    projection.exchange.settlement_balance_atoms = 10_000;
    try projection.apply(.{ .fill = .{
        .identity = 1,
        .side = .buy,
        .quantity = fixtureQuantity(10),
        .price = fixturePrice(100),
        .price_tick_value = fixtureAmount(1),
        .quantity_denominator = 1,
        .base_fee = .{ .asset = 0x425443, .atoms = 1 },
        .base_atom_value = .{ .asset = 0x425443, .atoms = 1 },
        .product = .spot,
    } });
    try std.testing.expectEqual(@as(i64, 9), projection.portfolio.spot_asset_atoms);
    try std.testing.expectEqual(@as(i64, 10), projection.portfolio.spot.quantity);
    try std.testing.expectEqual(@as(i128, 1_000), projection.portfolio.spot.open_cost_atoms);
    try std.testing.expectEqual(@as(i64, 9_000), projection.portfolio.settlement_balance_atoms);
    try std.testing.expectEqual(@as(i64, 0), projection.portfolio.fee_atoms);
    try projection.assertClosed();
}

test "funding and forced execution are idempotent and unowned facts enter suspense" {
    var projection: Projection = .{};
    projection.treasury_settlement_atoms = 1_000;
    projection.exchange.settlement_balance_atoms = 1_000;
    try projection.apply(.{ .funding_settlement = .{ .identity = 10, .portfolio_ownership_proven = true, .amount = fixtureAmount(-25) } });
    try projection.apply(.{ .funding_settlement = .{ .identity = 10, .portfolio_ownership_proven = true, .amount = fixtureAmount(-25) } });
    try std.testing.expectEqual(@as(i64, -25), projection.suspense_settlement_atoms);
    try std.testing.expect(projection.reconciliation_break);
    try std.testing.expectEqual(@as(u8, 1), projection.ledger_count);
    try std.testing.expectError(error.ConflictingEconomicIdentity, projection.apply(.{ .funding_settlement = .{ .identity = 10, .portfolio_ownership_proven = true, .amount = fixtureAmount(-26) } }));

    try projection.apply(.{ .venue_forced_execution = .{ .identity = 11, .side = .sell, .quantity = fixtureQuantity(2), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(3), .penalty = fixtureAmount(2), .product = .isolated_linear } });
    try projection.apply(.{ .venue_forced_execution = .{ .identity = 11, .side = .sell, .quantity = fixtureQuantity(2), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(3), .penalty = fixtureAmount(2), .product = .isolated_linear } });
    try std.testing.expectEqual(@as(i64, -2), projection.exchange.swap.quantity);
    try std.testing.expectEqual(@as(i64, -30), projection.suspense_settlement_atoms);
    try std.testing.expectEqual(@as(u8, 4), projection.ledger_count);
    try projection.assertClosed();
}

test "account snapshot opens a break without overwriting local economics" {
    var projection: Projection = .{};
    projection.treasury_settlement_atoms = 1_000;
    projection.exchange.settlement_balance_atoms = 1_000;
    const before = projection.exchange;
    try projection.apply(.{ .account_snapshot = .{ .identity = 20, .balance = fixtureAmount(999), .spot_asset_atoms = 0, .swap_position_quantity = 7, .margin = fixtureAmount(55) } });
    try std.testing.expect(projection.reconciliation_break);
    try std.testing.expectEqual(@as(u64, 20), projection.reconciliation_break_identity);
    try std.testing.expectEqual(@as(u8, 1), projection.reconciliation_break_count);
    try std.testing.expectEqualDeep(before, projection.exchange);
    try std.testing.expectEqual(@as(u8, 0), projection.ledger_count);
    try projection.apply(.{ .account_snapshot = .{ .identity = 21, .balance = fixtureAmount(998), .spot_asset_atoms = 0, .swap_position_quantity = 8, .margin = fixtureAmount(56) } });
    try std.testing.expectEqual(@as(u8, 2), projection.reconciliation_break_count);
    try std.testing.expectEqual(@as(u64, 20), projection.reconciliation_break_identities[0]);
    try std.testing.expectEqual(@as(u64, 21), projection.reconciliation_break_identities[1]);
}

test "duplicate attributed forced execution cannot charge penalty twice" {
    var projection: Projection = .{};
    projection.portfolio.settlement_balance_atoms = 1_000;
    projection.exchange.settlement_balance_atoms = 1_000;
    try projection.apply(.{ .fill = .{ .identity = 1, .side = .buy, .quantity = fixtureQuantity(10), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .product = .isolated_linear } });
    const forced: Event = .{ .venue_forced_execution = .{ .identity = 2, .source_identity = 7, .side = .sell, .quantity = fixtureQuantity(2), .price = fixturePrice(90), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(3), .penalty = fixtureAmount(5), .product = .isolated_linear } };
    try projection.apply(forced);
    const after = projection;
    try projection.apply(forced);
    try std.testing.expectEqualDeep(after, projection);
    try std.testing.expectError(error.ConflictingEconomicIdentity, projection.apply(.{ .venue_forced_execution = .{ .identity = 2, .side = .sell, .quantity = fixtureQuantity(2), .price = fixturePrice(90), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(3), .penalty = fixtureAmount(6), .product = .isolated_linear } }));
    try std.testing.expectError(error.ConflictingEconomicIdentity, projection.apply(.{ .venue_forced_execution = .{ .identity = 2, .source_identity = 8, .side = .sell, .quantity = fixtureQuantity(2), .price = fixturePrice(90), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(3), .penalty = fixtureAmount(5), .product = .isolated_linear } }));
}

test "negative forced penalty is rejected without changing projection" {
    var projection: Projection = .{};
    projection.treasury_settlement_atoms = 1_000;
    projection.exchange.settlement_balance_atoms = 1_000;
    const before = projection;
    try std.testing.expectError(error.InvalidEconomicFact, projection.apply(.{ .venue_forced_execution = .{ .identity = 1, .side = .sell, .quantity = fixtureQuantity(1), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .penalty = fixtureAmount(-1), .product = .isolated_linear } }));
    try std.testing.expectEqualDeep(before, projection);
}

test "allocated forced PnL must match the closed portfolio position" {
    var projection: Projection = .{};
    try projection.apply(.{ .fill = .{ .identity = 1, .side = .buy, .quantity = fixtureQuantity(1), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .product = .isolated_linear } });
    const before = projection.digest();
    try std.testing.expectError(error.ForcedExecutionPnlMismatch, projection.apply(.{ .venue_forced_execution = .{
        .identity = 2,
        .side = .sell,
        .quantity = fixtureQuantity(1),
        .price = fixturePrice(100),
        .price_tick_value = fixtureAmount(1),
        .quantity_denominator = 1,
        .expected_realized_pnl_atoms = 1,
        .product = .isolated_linear,
    } }));
    try std.testing.expectEqualSlices(u8, &before, &projection.digest());
}

test "valuation respects the contract quantity denominator" {
    var projection: Projection = .{};
    projection.portfolio.settlement_balance_atoms = 1_000;
    projection.exchange.settlement_balance_atoms = 1_000;
    try projection.apply(.{ .fill = .{ .identity = 1, .side = .buy, .quantity = fixtureQuantity(10), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 10, .product = .isolated_linear } });
    try projection.apply(.{ .mark_price = .{ .product = .isolated_linear, .price_atoms = 120, .quantity_denominator = 10 } });
    try std.testing.expectEqual(@as(i64, 20), projection.portfolio.unrealized_pnl_atoms);
}

test "ledger postings reproduce signed fee rebate and funding cash movements" {
    var projection: Projection = .{};
    projection.portfolio.settlement_balance_atoms = 1_000;
    projection.exchange.settlement_balance_atoms = 1_000;
    try projection.apply(.{ .fill = .{ .identity = 1, .side = .buy, .quantity = fixtureQuantity(1), .price = fixturePrice(100), .price_tick_value = fixtureAmount(1), .quantity_denominator = 1, .fee = fixtureAmount(3), .rebate = fixtureAmount(1), .product = .isolated_linear } });
    try projection.apply(.{ .funding_settlement = .{ .identity = 2, .portfolio_ownership_proven = true, .amount = fixtureAmount(7) } });

    try std.testing.expectEqual(@as(i64, 1_005), projection.portfolio.settlement_balance_atoms);
    try std.testing.expectEqual(@as(u8, 8), projection.ledger_count);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .swap_position, .unit = .swap_quantity, .amount = 1 }, projection.ledger[0].postings[0]);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .trade, .unit = .swap_quantity, .amount = -1 }, projection.ledger[0].postings[1]);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .cash, .unit = .settlement_atoms, .asset = 1, .amount = -3 }, projection.ledger[2].postings[0]);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .fee_expense, .unit = .settlement_atoms, .asset = 1, .amount = 3 }, projection.ledger[2].postings[1]);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .cash, .unit = .settlement_atoms, .asset = 1, .amount = 1 }, projection.ledger[4].postings[0]);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .rebate_income, .unit = .settlement_atoms, .asset = 1, .amount = -1 }, projection.ledger[4].postings[1]);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .cash, .unit = .settlement_atoms, .asset = 1, .amount = 7 }, projection.ledger[6].postings[0]);
    try std.testing.expectEqualDeep(LedgerPosting{ .account = .funding_pnl, .unit = .settlement_atoms, .asset = 1, .amount = -7 }, projection.ledger[6].postings[1]);
    try projection.assertClosed();
}

test "canonical fill evidence is idempotent and rejects a conflicting payload" {
    var projection: Projection = .{};
    projection.portfolio.settlement_balance_atoms = 1_000;
    projection.exchange.settlement_balance_atoms = 1_000;
    const fill: Fill = .{
        .identity = 7,
        .order_id = 1,
        .side = .buy,
        .quantity = fixtureQuantity(1),
        .price = fixturePrice(100),
        .price_tick_value = fixtureAmount(1),
        .quantity_denominator = 1,
        .product = .isolated_linear,
    };
    const digest_a: [Sha256.digest_length]u8 = @splat(1);
    const digest_b: [Sha256.digest_length]u8 = @splat(2);
    try std.testing.expect(try projection.applyCanonicalFill(fill, digest_a));
    try std.testing.expectEqual(Projection.CanonicalFillIdentity.duplicate, try projection.lookupCanonicalFill(7, digest_a));
    try std.testing.expect(!(try projection.applyCanonicalFill(fill, digest_a)));
    try std.testing.expectEqual(@as(i64, 1), projection.portfolio.swap.quantity);
    try std.testing.expectError(error.ConflictingEconomicIdentity, projection.lookupCanonicalFill(7, digest_b));
    try std.testing.expectError(error.ConflictingEconomicIdentity, projection.applyCanonicalFill(fill, digest_b));
    try std.testing.expectEqual(@as(i64, 1), projection.portfolio.swap.quantity);
}
