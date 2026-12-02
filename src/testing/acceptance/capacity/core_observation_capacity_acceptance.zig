//! Ticket 04: offline seam fixtures; these four routes do not qualify online protocols.
const std = @import("std");
const trading = @import("../../../trading/trading_shard.zig");
const decision_writer = @import("../../../runtime/decision_writer.zig");
const durable = @import("../../../persistence/durable_store.zig");
const canonical = @import("../../../model/canonical_event.zig");
const market = @import("../../../market/market_feed_adapter.zig");
const venue = @import("../../../execution/venue_adapter.zig");
const execution = @import("../../../execution/execution_gateway.zig");
const fixture = @import("../../support/trading_shard_fixture.zig");
const assets = @import("../../../trading/asset_registry.zig");
const host = @import("../../../strategy/strategy_host_gateway.zig");
pub const venues = [_]canonical.VenueIdentity{ 1, 21, 42, 84 };
const cash: i128 = 25_000_000_000;

// Keep the large in-memory archive initializer outside the acceptance frame.
noinline fn initializeStore(store: *durable.MemoryAdapter) void {
    store.* = .init();
}

pub fn instrument(route: usize, index: usize) u128 {
    return (@as(u128, venues[route]) << 64) | (@as(u128, if (index < 75) 1 else 2) << 32) | (1000 + index % 75);
}
pub fn selected(index: usize) bool {
    return index < 9 or (index >= 75 and index < 91);
}
fn tick(index: usize) i128 {
    return @intCast(100 + index);
}
fn askTicks(index: usize) i128 {
    return @as(i128, @intCast(2 + index)) * priceStep(index);
}
fn priceStep(index: usize) i128 {
    return if (index < 75) 100_000_000 else 10_000;
}
pub fn product(index: usize) canonical.Product {
    return if (index < 75) .spot else .isolated_linear;
}

const Source = struct {
    venue_identity: canonical.VenueIdentity,
    account: u128 = 0,
    stream: u128,
    sequence: u64 = 0,
    pending: ?canonical.AdapterOutputBatch = null,
    fn emit(self: *Source, payload: canonical.Payload, target: u128) !void {
        if (self.pending != null) return error.OutputPending;
        self.sequence += 1;
        var record = fixture.canonicalAt(self.sequence, self.sequence, payload).venue;
        record.envelope.venue = self.venue_identity;
        record.envelope.exchange_account = if (self.account == 0) null else self.account;
        record.envelope.scope = if (self.account == 0) .instrument else .account;
        record.envelope.instrument = if (target == 0) null else target;
        record.envelope.identity.stream = self.stream;
        record.envelope.source_stream = self.stream;
        record.envelope.raw_evidence.stream = self.stream;
        var batch: canonical.AdapterOutputBatch = .{};
        try batch.append(record);
        self.pending = batch;
    }
    fn take(self: *Source) ?canonical.AdapterOutputBatch {
        const batch = self.pending;
        self.pending = null;
        return batch;
    }
};

pub const OfflineFeed = struct {
    source: Source,
    started: bool = false,
    pub fn adapter(self: *@This()) market.MarketFeedAdapter {
        return .{ .ptr = self, .vtable = &.{ .start = start, .try_drain = drain, .stop = stop } };
    }
    fn start(ptr: *anyopaque, config: market.Config) market.StartError!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (self.started) return error.AlreadyStarted;
        if (config.venue != self.source.venue_identity or config.environment != .simulation) return error.InvalidConfig;
        self.started = true;
    }
    fn drain(ptr: *anyopaque) market.DrainError!?canonical.AdapterOutputBatch {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (!self.started) return error.NotStarted;
        return self.source.take();
    }
    fn stop(ptr: *anyopaque, _: market.DrainDeadline) market.StopError!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (self.source.pending != null) return error.OutputPending;
        self.started = false;
    }
};

pub const RestingVenue = struct {
    source: Source,
    sends: usize = 0,
    started: bool = false,
    order_clients: [64]canonical.ClientOrderId = undefined,
    order_count: u8 = 0,
    pub fn adapter(self: *@This()) venue.VenueAdapter {
        return .{ .ptr = self, .vtable = &.{ .start = start, .try_send = send, .try_drain = drain, .stop = stop } };
    }
    fn start(ptr: *anyopaque, config: venue.VenueConfig) venue.StartError!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (self.started) return error.AlreadyStarted;
        if (config.venue != self.source.venue_identity or config.exchange_account != self.source.account or config.environment != .simulation) return error.InvalidConfig;
        self.started = true;
    }
    fn send(ptr: *anyopaque, request: canonical.AdapterRequest) venue.SendError!venue.SendResult {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (!self.started) return error.NotStarted;
        if (request != .order_command or self.source.pending != null) return error.InvalidRequest;
        const command = request.order_command;
        if (command.exchange_account != self.source.account) return error.InvalidRequest;
        const order = if (command.operation == .place) value: {
            if (self.order_count == self.order_clients.len) return error.InvalidRequest;
            self.order_clients[self.order_count] = command.client_order_id;
            self.order_count += 1;
            break :value self.order_count;
        } else value: {
            for (self.order_clients[0..self.order_count], 0..) |client, index|
                if (std.meta.eql(client, command.client_order_id)) break :value @as(u8, @intCast(index + 1));
            return error.InvalidRequest;
        };
        const qty = command.quantity orelse if (command.operation == .cancel)
            canonical.InstrumentQuantity{ .instrument = command.instrument, .rules_version = command.rules_version, .lots = 0 }
        else
            return error.InvalidRequest;
        self.source.emit(.{ .execution_report = .{
            .identity = self.source.sequence + 1,
            .order = order,
            .client_order_id = command.client_order_id,
            .instrument = command.instrument,
            .exchange_account = command.exchange_account,
            .revision = command.revision,
            .side = command.side,
            .status = if (command.operation == .cancel) .canceled else .accepted,
            .cumulative_quantity = .{ .instrument = command.instrument, .rules_version = command.rules_version, .lots = 0 },
            .remaining_quantity = .{ .instrument = command.instrument, .rules_version = command.rules_version, .lots = if (command.operation == .cancel) 0 else qty.lots },
        } }, command.instrument) catch return error.InvalidRequest;
        self.sends += 1;
        return .accepted;
    }
    fn drain(ptr: *anyopaque) venue.DrainError!?canonical.AdapterOutputBatch {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (!self.started) return error.NotStarted;
        return self.source.take();
    }
    fn stop(ptr: *anyopaque, _: venue.DrainDeadline) venue.StopError!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (self.source.pending != null) return error.OutputPending;
        self.started = false;
    }
};

fn maintain(owner: *decision_writer.Owner) !void {
    if (owner.ready and owner.shard.trace.len >= 216) try owner.checkpoint();
}
fn apply(owner: *decision_writer.Owner, payload: trading.CorePayload, identity: u64) !?trading.OrderCommand {
    try maintain(owner);
    return owner.apply(.{ .core = .{ .identity = identity, .monotonic_time = 2, .time_presence = .{ .monotonic = true }, .payload = payload } });
}
fn public(owner: *decision_writer.Owner, feed: *OfflineFeed, payload: canonical.Payload, target: u128) !void {
    try maintain(owner);
    try feed.source.emit(payload, target);
    try owner.applyAdapterBatch((try feed.adapter().tryDrain()).?);
}
fn private(owner: *decision_writer.Owner, adapter: *RestingVenue, payload: canonical.Payload) !void {
    try maintain(owner);
    try adapter.source.emit(payload, 0);
    try owner.applyAdapterBatch((try adapter.adapter().tryDrain()).?);
}
fn snapshot(owner: *decision_writer.Owner, feed: *OfflineFeed, route: usize, index: usize, sequence: u64) !void {
    const id = instrument(route, index);
    try public(owner, feed, .{ .l2_book_snapshot = .{
        .instrument = id,
        .sequence = sequence,
        .best_bid = .{ .instrument = id, .rules_version = 1, .ticks = askTicks(index) - priceStep(index) },
        .best_ask = .{ .instrument = id, .rules_version = 1, .ticks = askTicks(index) },
        .best_bid_quantity = .{ .instrument = id, .rules_version = 1, .lots = 1000 + index },
        .best_ask_quantity = .{ .instrument = id, .rules_version = 1, .lots = 2000 + index },
    } }, id);
}
fn capability(route: usize, index: usize) @import("../../../trading/trading_shard_event.zig").CapabilityProfileActivation {
    return .{ .exchange_account = 100 + route, .instrument = instrument(route, index), .venue = venues[route], .environment = .simulation, .product = product(index), .version = 1, .rules_version = 1, .config_version = 1, .adapter_session = 1, .max_dispatch_age_ns = 1_000_000, .supports_place = true, .supports_cancel = true, .supports_native_amend = false, .supports_venue_reduce_only = true, .supports_post_only = false, .supports_market_protection = false };
}
fn intent(owner: *const decision_writer.Owner, route: usize, index: usize, sequence: u64) host.OrderIntent {
    // Funding: spot0 long / perpetual75 short, with the same base quantity.
    // Cross-Venue: perpetual76 long on route0 / short on route1.
    // Remaining selected instruments carry synthetic resting quotes.
    return .{ .strategy_identity = 1, .intent_sequence = sequence, .strategy_cursor = owner.shard.authoritativeBarrier(), .config_version = 1, .activation_identity = 1, .portfolio_identity = 1, .exchange_account_identity = 100 + route, .instrument_identity = instrument(route, index), .side = if (index == 75 or (route == 1 and index == 76)) .sell else .buy, .order_type = .limit, .time_in_force = .good_til_canceled, .portfolio_reduce_only = false, .quantity = if (index == 0) 1_000_000 else 100, .limit_price_micros = @intCast(askTicks(index) * tick(index)) };
}
fn toggle(owner: *decision_writer.Owner, route: usize, index: usize, enabled: bool, identity: u64) !void {
    _ = try apply(owner, .{ .instrument_trading_authorization = .{
        .exchange_account = 100 + route,
        .instrument = instrument(route, index),
        .strategy_activation_identity = 1,
        .config_version = 1,
        .expected_version = owner.shard.instrument_registry.get(instrument(route, index)).?.trading_version,
        .enabled = enabled,
    } }, identity);
}
fn require(ok: bool) !void {
    if (!ok) return error.ObservationInvariant;
}
fn checkEqual(expected: anytype, actual: anytype) !void {
    const T = @TypeOf(expected, actual);
    if (!std.meta.eql(@as(T, expected), @as(T, actual))) return error.ObservationInvariant;
}
fn checkEqualSlices(comptime T: type, expected: []const T, actual: []const T) !void {
    if (!std.mem.eql(T, expected, actual)) return error.ObservationInvariant;
}
fn checkError(expected: anyerror, result: anytype) !void {
    if (result) |_| return error.ObservationExpectedError else |err| if (err != expected) return err;
}

fn dispatch(owner: *decision_writer.Owner, gateway: *execution.Gateway, adapter: *RestingVenue, command: trading.OrderCommand) !void {
    const pos = owner.shard.currentNetExchangePosition(command.instrument) orelse return error.MissingAccountPosition;
    try gateway.observeAuthorityFromShard(try owner.source(), .{ .account = owner.shard.exchange_account_identity, .effective_trading_authority = owner.shard.operational_state.effectiveTradingAuthority(), .reservation_identity = command.reservation_identity, .reservation = command.reservation, .primary_lease_expires_at_monotonic_ns = std.math.maxInt(u64), .fencing_token = 1, .exchange_position = pos, .authority_barrier = owner.shard.authoritativeBarrier() });
    const result = gateway.sendFromShard(try owner.source(), command.command_id, 2) catch |err| {
        std.debug.print("observation_dispatch: instrument={d} command={d} operation={s} error={s}\n", .{ command.instrument, command.command_id, @tagName(command.operation), @errorName(err) });
        return err;
    };
    try checkEqual(venue.SendResult.accepted, result);
    try maintain(owner);
    try owner.applyAdapterBatch((try adapter.adapter().tryDrain()).?);
}

fn partialFill(owner: *decision_writer.Owner, adapter: *RestingVenue, command: trading.OrderCommand, route: usize, index: usize) !void {
    var reference: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&reference, "observation-{d}", .{index});
    const fill: canonical.Payload = .{ .fill = .{
        .identity = adapter.source.sequence + 1,
        .order = command.order_id,
        .client_order_id = command.client_order_id,
        .venue_order = try canonical.VenueOrderRef.init(venues[route], text),
        .venue_trade = try canonical.VenueTradeRef.init(venues[route], text),
        .instrument = command.instrument,
        .exchange_account = 100 + route,
        .side = if (command.side == .buy) .buy else .sell,
        .quantity = .{ .instrument = command.instrument, .rules_version = 1, .lots = if (index == 0) 100_000 else 10 },
        .price = .{ .instrument = command.instrument, .rules_version = 1, .ticks = askTicks(index) },
        .fee = if (index == 1) .{ .asset = 1000, .atoms = 1 } else .{ .asset = 1, .atoms = 0 },
        .liquidity = .taker,
    } };
    try private(owner, adapter, fill);
    const economic = &owner.shard.economic_projection;
    const expected_quantity: i64 = if (index == 0) 100_000 else if (index == 75 or (route == 1 and index == 76)) -10 else 10;
    try checkEqual(expected_quantity, economic.portfolio.positionForInstrument(command.instrument).quantity);
    try checkEqual(expected_quantity, economic.exchange.positionForInstrument(command.instrument).quantity);
    if (index < 75) try checkEqual(@as(i128, if (index == 0) 100_000 else 10 * (1 + index % 3)), economic.portfolio.spotInventoryAtoms(1000 + index));
    if (index == 1) {
        try checkEqual(@as(i128, 99_999), economic.portfolio.spotInventoryAtoms(1000));
        try checkEqual(@as(i128, 99_999), economic.exchange.spotInventoryAtoms(1000));
        const transactions = economic.ledger_count;
        try private(owner, adapter, fill);
        try checkEqual(transactions, owner.shard.economic_projection.ledger_count);
        try checkEqual(@as(i128, 99_999), owner.shard.economic_projection.portfolio.spotInventoryAtoms(1000));
        try checkEqual(@as(i64, 10), owner.shard.economic_projection.portfolio.positionForInstrument(command.instrument).quantity);
    }
}

pub fn initializeRoute(owner: *decision_writer.Owner, feed: *OfflineFeed, adapter: *RestingVenue, gateway: *execution.Gateway, route: usize) !void {
    try feed.adapter().start(.{ .venue = venues[route], .environment = .simulation, .subscription_set = 1, .config_version = 1, .session = 1, .output_capacity = 1 });
    try adapter.adapter().start(.{ .venue = venues[route], .environment = .simulation, .exchange_account = 100 + route, .adapter_session = 1, .request_capacity = 1, .output_capacity = 1 });
    // Bootstrap admission is sealed early; subsequent configuration uses the same live Owner.
    _ = try apply(owner, .{ .instrument_rules_activated = .{
        .version = 1,
        .instrument_identity = instrument(route, 0),
        .quantity_denominator = 100_000_000,
        .reservation_model = .cash,
        .product = .spot,
        .venue = venues[route],
        .base_asset = 1000,
    } }, 1);
    try owner.sealBootstrap();
    for (0..76) |index| {
        var definition = assets.testDefinitions(6, 8)[if (index == 0) 0 else 1];
        definition.asset = if (index == 0) 1 else 999 + index;
        definition.source_identity = definition.asset;
        definition.code_bindings = @splat(.{});
        definition.code_binding_count = 4;
        var code_buffer: [16]u8 = undefined;
        const code = if (index == 0) "USDT" else try std.fmt.bufPrint(&code_buffer, "BASE{d}", .{index});
        for (venues, 0..) |venue_id, binding| definition.code_bindings[binding] = try canonical.AssetCodeBinding.init(venue_id, code);
        _ = try apply(owner, .{ .asset_definition_activated = definition }, index + 1);
    }
    for (0..125) |index| {
        const id = instrument(route, index);
        if (index != 0) _ = try apply(owner, .{ .instrument_rules_activated = .{
            .version = 1,
            .instrument_identity = id,
            .quantity_denominator = if (index < 75) 100_000_000 else 10_000,
            .quantity_numerator = @intCast(1 + index % 3),
            .reservation_model = if (index < 75) .cash else .leveraged,
            .product = product(index),
            .venue = venues[route],
            .base_asset = 1000 + index % 75,
        } }, 1000 + index);
        _ = try apply(owner, .{ .margin_rules_activated = .{ .version = 1, .instrument = id, .native_settlement_atoms = true, .price_tick_atoms = tick(index) } }, 2000 + index);
        try snapshot(owner, feed, route, index, 1);
        try public(owner, feed, .{ .reference_price = .{ .instrument = id, .kind = .mark, .price = .{ .instrument = id, .rules_version = 1, .ticks = askTicks(index) - priceStep(index) } } }, id);
    }
    for (fixture.genesisEvents(.{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 1 }, .cash)) |original| {
        var event = original.core;
        switch (event.payload) {
            .instrument_rules_activated, .margin_rules_activated, .asset_definition_activated, .mark_price, .instrument_trading_authorization => continue,
            .account_configuration => |*value| value.exchange_account_identity = 100 + route,
            else => {},
        }
        _ = try apply(owner, event.payload, event.identity);
    }
    var bootstrap: canonical.AccountBootstrapSnapshot = .{ .identity = 1, .exchange_account = 100 + route, .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true }, .source_stream = adapter.source.stream, .source_sequence = adapter.source.sequence + 1, .balance_count = 1, .position_count = 0, .margin_count = 0 };
    const amount: canonical.AssetAmount = .{ .asset = 1, .atoms = cash };
    const zero: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 };
    bootstrap.balances[0] = .{ .asset = 1, .total = amount, .available = amount, .held = zero, .cash_balance = amount, .liability = zero, .isolated_liability = zero, .cross_liability = zero };
    try private(owner, adapter, .{ .account_bootstrap_snapshot = bootstrap });
    for (0..75) |index| {
        const native_zero: canonical.AssetAmount = .{ .asset = 1000 + index, .atoms = 0 };
        try private(owner, adapter, .{ .account_observed = .{
            .identity = adapter.source.sequence + 1,
            .exchange_account = 100 + route,
            .bootstrap = 1,
            .source_stream = adapter.source.stream,
            .source_sequence = adapter.source.sequence + 1,
            .value = .{ .balance = .{ .asset = native_zero.asset, .value = .{
                .asset = native_zero.asset,
                .total = native_zero,
                .available = native_zero,
                .held = native_zero,
                .cash_balance = native_zero,
                .liability = native_zero,
                .isolated_liability = native_zero,
                .cross_liability = native_zero,
            } } },
        } });
    }
    for (0..125) |index| try private(owner, adapter, .{ .account_observed = .{
        .identity = adapter.source.sequence + 1,
        .exchange_account = 100 + route,
        .bootstrap = 1,
        .source_stream = adapter.source.stream,
        .source_sequence = adapter.source.sequence + 1,
        .value = .{ .position = .{ .instrument = instrument(route, index), .side = .net, .value = .{
            .instrument = instrument(route, index),
            .side = .net,
            .quantity = .{ .instrument = instrument(route, index), .rules_version = 1, .lots = 0 },
        } } },
    } });
    for (75..125) |index| try private(owner, adapter, .{ .account_observed = .{
        .identity = adapter.source.sequence + 1,
        .exchange_account = 100 + route,
        .bootstrap = 1,
        .source_stream = adapter.source.stream,
        .source_sequence = adapter.source.sequence + 1,
        .value = .{ .margin = .{ .instrument = instrument(route, index), .value = .{
            .instrument = instrument(route, index),
            .amount = zero,
            .adjusted_equity = amount,
            .initial_margin = zero,
            .maintenance_margin = zero,
            .isolated_equity = amount,
        } } },
    } });
    try checkEqual(@as(u8, 76), owner.shard.canonical_account.balance_count);
    try checkEqual(@as(u8, 125), owner.shard.canonical_account.position_count);
    try checkEqual(@as(u8, 50), owner.shard.canonical_account.margin_count);
    try checkEqual(@as(u8, 0), owner.shard.oms.order_count);
    for (0..125) |index| if (selected(index)) {
        _ = try apply(owner, .{ .capability_profile_activation = capability(route, index) }, 3000 + index);
        const authorization: trading.CorePayload = .{ .instrument_trading_authorization = .{
            .exchange_account = 100 + route,
            .instrument = instrument(route, index),
            .strategy_activation_identity = 1,
            .config_version = 1,
            .expected_version = owner.shard.instrument_registry.get(instrument(route, index)).?.trading_version,
            .enabled = true,
        } };
        _ = try apply(owner, authorization, 3500 + index);
        if (index == 0) {
            const authorized_barrier = owner.shard.authoritativeBarrier();
            const authorized_digest = owner.shard.canonicalStateDigest();
            _ = try apply(owner, authorization, 3500 + index);
            try checkEqual(authorized_barrier, owner.shard.authoritativeBarrier());
            try checkEqualSlices(u8, &authorized_digest, &owner.shard.canonicalStateDigest());
        }
    };
    const barrier = owner.shard.authoritativeBarrier();
    const digest = owner.shard.canonicalStateDigest();
    _ = try apply(owner, .{ .host_activated = .{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .session = .{ .fencing = 1, .shard = @intCast(route), .generation = 1 }, .activation_barrier = barrier, .state_digest = digest } }, 4000);
    try gateway.add(.{ .account = 100 + route, .adapter = adapter.adapter(), .venue_identity = venues[route], .environment = .simulation, .supported_products = 3, .capability = .{ .version = 1, .rules_version = 1, .config_version = 1, .session = 1, .supports_venue_reduce_only = true } });
    try gateway.bootstrapDurableDispatch(owner.store, owner.io, .{ .domain = .control, .id = 400 + route });
}

pub fn placeSelected(owner: *decision_writer.Owner, feed: *OfflineFeed, adapter: *RestingVenue, gateway: *execution.Gateway, route: usize) !void {
    // A strategy intent must observe a fact after its activation. The memory
    // scenario also has intervening book rounds; a fresh File scenario enters
    // here directly from activation and needs the same public observation seam.
    try public(owner, feed, .{ .reference_price = .{ .instrument = instrument(route, 0), .kind = .mark, .price = .{ .instrument = instrument(route, 0), .rules_version = 1, .ticks = askTicks(0) - priceStep(0) } } }, instrument(route, 0));
    for (0..125) |index| if (selected(index)) {
        const sequence = 10_000 + index;
        const command = (try apply(owner, .{ .external_order_intent = intent(owner, route, index, sequence) }, sequence)) orelse {
            std.debug.print("observation_selected_rejected route={d} index={d} reason={s} trace={d} barrier={d}\n", .{ route, index, @tagName(owner.shard.last_reject_reason), owner.shard.trace.len, owner.shard.authoritativeBarrier() });
            return error.MissingSelectedOrder;
        };
        // Funding entry is long spot / short perpetual; the other
        // perpetual pair is long route 0 / short route 1. Each leg must
        // carry its own account, Venue and risk qualification.
        if (index == 75 or (route == 1 and index == 76)) try checkEqual(trading.oms.Side.sell, command.side);
        try checkEqual(@as(u128, 100 + route), command.authority.exchange_account);
        try require(command.authority.complete());
        try require(command.reservation.atoms > 0);
        try checkEqual(instrument(route, index), command.instrument);
        if (index == 90) {
            try dispatch(owner, gateway, adapter, command);
            try toggle(owner, route, index, false, 20_000);
            try checkError(error.NotSent, gateway.sendFromShard(&owner.shard, command.command_id, 2));
            try require((try apply(owner, .{ .external_order_intent = intent(owner, route, index, 20_001) }, 20_001)) == null);
            try snapshot(owner, feed, route, index, 10);
            try checkEqual(canonical.MarketDataHealth.healthy, owner.shard.canonical_market.get(command.instrument).?.health);
            var group: trading.oms.IntentGroup = .{ .first_intent_sequence = 20_002, .count = 1 };
            group.members[0] = .{ .intent_sequence = 20_002, .operation = .cancel, .instrument = command.instrument, .target_order_id = command.order_id, .expected_revision = command.revision };
            _ = try apply(owner, .{ .oms_intent_group = group }, 20_002);
            const cancellation = owner.shard.oms.emitted()[0];
            try dispatch(owner, gateway, adapter, cancellation);
            try toggle(owner, route, index, true, 20_003);
            try checkEqual(@as(u64, 1), owner.shard.instrument_registry.get(command.instrument).?.capability.?.version);
            const fresh = (try apply(owner, .{ .external_order_intent = intent(owner, route, index, 20_004) }, 20_004)) orelse return error.MissingResumedOrder;
            try dispatch(owner, gateway, adapter, fresh);
            continue;
        }
        try dispatch(owner, gateway, adapter, command);
        if (index == 0 or index == 1 or index == 75 or index == 76)
            try partialFill(owner, adapter, command, route, index);
    };
    try checkEqual(@as(u8, 26), owner.shard.oms.order_count);
    try checkEqual(@as(usize, 27), adapter.sends);
    var live_orders: usize = 0;
    for (owner.shard.oms.orders[0..owner.shard.oms.order_count]) |order| {
        if (order.state == .live) live_orders += 1 else try checkEqual(trading.oms.OrderState.canceled, order.state);
    }
    try checkEqual(@as(usize, 25), live_orders);
}

test "Observation capacity public fifth instrument configuration precedes 500 combination acceptance" {
    const allocator = std.testing.allocator;
    const shard = try allocator.create(trading.TradingShard);
    defer allocator.destroy(shard);
    shard.* = .{};
    for (0..5) |index| _ = try shard.apply(.{ .core = .{ .identity = index + 1, .payload = .{ .instrument_rules_activated = .{
        .version = 1,
        .instrument_identity = instrument(0, index),
        .quantity_denominator = 100_000_000,
        .reservation_model = .cash,
        .product = .spot,
        .venue = 1,
        .base_asset = 1000 + index,
    } } } });
    try std.testing.expectEqual(@as(u8, 5), shard.instrument_registry.count);
}

test "Observation capacity account Venue scope rejects fresh and duplicate public facts without mutation" {
    const allocator = std.testing.allocator;
    const run = try allocator.create(fixture.LiveRun);
    defer allocator.destroy(run);
    run.* = try fixture.startScenario();
    const amount: canonical.AssetAmount = .{ .asset = 1, .atoms = cash };
    const zero: canonical.AssetAmount = .{ .asset = 1, .atoms = 0 };
    var bootstrap: canonical.AccountBootstrapSnapshot = .{
        .identity = 1,
        .exchange_account = 2,
        .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true },
        .source_stream = 1,
        .source_sequence = 1,
        .balance_count = 1,
        .position_count = 0,
        .margin_count = 0,
    };
    bootstrap.balances[0] = .{ .asset = 1, .total = amount, .available = amount, .held = zero };
    const accepted = fixture.canonicalAt(20, 1, .{ .account_bootstrap_snapshot = bootstrap });
    _ = try run.shard.apply(accepted);
    const updated: canonical.AssetAmount = .{ .asset = 1, .atoms = cash - 1 };
    var balance_update = fixture.canonicalAt(21, 2, .{ .account_observed = .{
        .identity = 2,
        .exchange_account = 2,
        .bootstrap = 1,
        .source_stream = 1,
        .source_sequence = 2,
        .value = .{ .balance = .{ .asset = 1, .value = .{
            .asset = 1,
            .total = updated,
            .available = updated,
            .held = zero,
        } } },
    } });
    balance_update.venue.envelope.scope = .asset;
    balance_update.venue.envelope.asset = 1;
    _ = try run.shard.apply(balance_update);
    var position_update = fixture.canonicalAt(22, 3, .{ .account_observed = .{
        .identity = 3,
        .exchange_account = 2,
        .bootstrap = 1,
        .source_stream = 1,
        .source_sequence = 3,
        .value = .{ .position = .{ .instrument = fixture.swap_instrument, .side = .net, .value = .{
            .instrument = fixture.swap_instrument,
            .side = .net,
            .quantity = .{ .instrument = fixture.swap_instrument, .rules_version = 1, .lots = 7 },
        } } },
    } });
    position_update.venue.envelope.scope = .instrument;
    position_update.venue.envelope.instrument = fixture.swap_instrument;
    _ = try run.shard.apply(position_update);
    var margin_update = fixture.canonicalAt(23, 4, .{ .account_observed = .{
        .identity = 4,
        .exchange_account = 2,
        .bootstrap = 1,
        .source_stream = 1,
        .source_sequence = 4,
        .value = .{ .margin = .{ .instrument = fixture.swap_instrument, .value = .{
            .instrument = fixture.swap_instrument,
            .amount = zero,
            .adjusted_equity = amount,
            .initial_margin = zero,
            .maintenance_margin = zero,
            .isolated_equity = amount,
        } } },
    } });
    margin_update.venue.envelope.scope = .instrument;
    margin_update.venue.envelope.instrument = fixture.swap_instrument;
    _ = try run.shard.apply(margin_update);
    try std.testing.expectEqual(cash - 1, run.shard.canonical_account.balances[0].total.atoms);
    try std.testing.expectEqual(@as(i128, 7), run.shard.canonical_account.positions[0].quantity.lots);
    const barrier = run.shard.authoritativeBarrier();
    const digest = run.shard.canonicalStateDigest();

    var next_balance = balance_update.venue.event.account_observed;
    next_balance.identity = 5;
    next_balance.source_sequence = 5;
    const next = fixture.canonicalAt(24, 5, .{ .account_observed = next_balance });
    var foreign_observation = next;
    foreign_observation.venue.envelope.venue = 21;
    bootstrap.identity = 2;
    bootstrap.source_sequence = 5;
    var foreign_bootstrap = fixture.canonicalAt(24, 5, .{ .account_bootstrap_snapshot = bootstrap });
    foreign_bootstrap.venue.envelope.venue = 21;
    var foreign_duplicate = accepted;
    foreign_duplicate.venue.envelope.venue = 21;
    var invalid_scope = next;
    invalid_scope.venue.envelope.scope = .venue;
    var wrong_asset = next;
    wrong_asset.venue.envelope.scope = .asset;
    wrong_asset.venue.envelope.asset = 0x425443;
    var next_position = position_update.venue.event.account_observed;
    next_position.identity = 5;
    next_position.source_sequence = 5;
    var wrong_instrument = fixture.canonicalAt(24, 5, .{ .account_observed = next_position });
    wrong_instrument.venue.envelope.scope = .instrument;
    wrong_instrument.venue.envelope.instrument = fixture.spot_instrument;
    var wrong_payload_scope = next;
    wrong_payload_scope.venue.envelope.scope = .instrument;
    wrong_payload_scope.venue.envelope.instrument = fixture.swap_instrument;
    for ([_]trading.CanonicalEvent{ foreign_observation, foreign_bootstrap, foreign_duplicate, invalid_scope, wrong_asset, wrong_instrument, wrong_payload_scope }) |event| {
        try std.testing.expectError(error.CanonicalScopeMismatch, run.shard.apply(event));
        try std.testing.expectEqual(barrier, run.shard.authoritativeBarrier());
        try std.testing.expectEqualSlices(u8, &digest, &run.shard.canonicalStateDigest());
        try std.testing.expectEqual(@as(u8, 1), run.shard.canonical_account.balance_count);
        try std.testing.expectEqual(@as(u8, 1), run.shard.canonical_account.position_count);
        try std.testing.expectEqual(@as(u8, 1), run.shard.canonical_account.margin_count);
    }
}

test "Observation capacity 500 combinations four continuous Owners retain 100 selected resting orders" {
    const allocator = std.testing.allocator;
    const owners = try allocator.alloc(decision_writer.Owner, 4);
    defer allocator.free(owners);
    const stores = try allocator.alloc(durable.MemoryAdapter, 4);
    defer allocator.free(stores);
    const gateways = try allocator.alloc(execution.Gateway, 4);
    defer allocator.free(gateways);
    var feeds: [4]OfflineFeed = undefined;
    var adapters: [4]RestingVenue = undefined;
    const snapshot_bytes = try allocator.alloc(u8, durable.max_snapshot_bytes);
    defer allocator.free(snapshot_bytes);
    var max_encoded: usize = 0;
    for (0..4) |route| {
        initializeStore(&stores[route]);
        try decision_writer.Owner.bootstrapInto(&owners[route], stores[route].interface(), undefined, .{ .domain = .decision_log, .id = 100 + route });
        gateways[route] = .{};
        feeds[route] = .{ .source = .{ .venue_identity = venues[route], .stream = 200 + route } };
        adapters[route] = .{ .source = .{ .venue_identity = venues[route], .account = 100 + route, .stream = 300 + route } };
    }
    defer for (stores) |*store| store.deinit();
    for (0..4) |route| try initializeRoute(&owners[route], &feeds[route], &adapters[route], &gateways[route], route);
    // Continuous zero-order observation traverses many resident windows without resetting any source sequence.
    for (2..10) |round| for (0..4) |route| {
        for (0..125) |index| try snapshot(&owners[route], &feeds[route], route, index, round);
        try std.testing.expectEqual(@as(u8, 0), owners[route].shard.oms.order_count);
        try std.testing.expectEqual(@as(usize, 0), adapters[route].sends);
    };
    for (0..4) |route| {
        const owner = &owners[route];
        // Healthy B cannot clear A's gap or grant A a send permission.
        const a = instrument(route, 0);
        try public(owner, &feeds[route], .{ .market_data_health_changed = .{ .instrument = a, .health = .gap } }, a);
        try snapshot(owner, &feeds[route], route, 1, 10);
        try std.testing.expectEqual(canonical.MarketDataHealth.gap, owner.shard.canonical_market.get(a).?.health);
        try std.testing.expect((try apply(owner, .{ .external_order_intent = intent(owner, route, 0, 9000) }, 9000)) == null);
        try std.testing.expectEqual(@as(u8, 0), owner.shard.oms.order_count);
        try snapshot(owner, &feeds[route], route, 0, 10);
        for (0..125) |index| {
            const entry = owner.shard.instrument_registry.get(instrument(route, index)).?;
            try std.testing.expectEqual(selected(index), entry.trading_enabled);
            if (!selected(index)) try std.testing.expect(entry.capability == null);
            try std.testing.expectEqual(canonical.MarketDataHealth.healthy, owner.shard.canonical_market.get(entry.instrument).?.health);
        }
        try placeSelected(owner, &feeds[route], &adapters[route], &gateways[route], route);
        try owner.checkpoint();
        const encoded = try owner.committedSnapshot(snapshot_bytes);
        max_encoded = @max(max_encoded, encoded.len);
        const restored = try allocator.create(decision_writer.Owner);
        defer allocator.destroy(restored);
        try decision_writer.Owner.recoverInto(restored, stores[route].interface(), undefined, owner.stream);
        try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &restored.shard.canonicalStateDigest());
        try std.testing.expectEqual(@as(u8, 125), restored.shard.instrument_registry.count);
        try std.testing.expectEqual(@as(u8, 76), restored.shard.canonical_account.balance_count);
        try std.testing.expectEqual(@as(u8, 125), restored.shard.canonical_account.position_count);
        try std.testing.expectEqual(@as(u8, 50), restored.shard.canonical_account.margin_count);
        try std.testing.expectEqual(@as(u8, 26), restored.shard.oms.order_count);
        for ([_]usize{ 0, 1, 75, 76 }) |index| {
            const expected_quantity: i64 = if (index == 0) 100_000 else if (index == 75 or (route == 1 and index == 76)) -10 else 10;
            try std.testing.expectEqual(expected_quantity, restored.shard.economic_projection.portfolio.positionForInstrument(instrument(route, index)).quantity);
        }
        try std.testing.expectEqual(@as(i128, 99_999), restored.shard.economic_projection.portfolio.spotInventoryAtoms(1000));
        try std.testing.expectEqual(@as(i128, 99_999), restored.shard.economic_projection.exchange.spotInventoryAtoms(1000));
        try std.testing.expectError(error.NotSent, gateways[route].sendFromShard(&restored.shard, restored.shard.oms.command_history[0].command_id, 2));
        try std.testing.expect(feeds[route].source.sequence > 1000);
        var foreign = fixture.canonicalAt(40_000, feeds[route].source.sequence + 1, .{ .market_data_health_changed = .{
            .instrument = instrument(route, 0),
            .health = .gap,
        } });
        foreign.venue.envelope.venue = venues[(route + 1) % venues.len];
        foreign.venue.envelope.exchange_account = null;
        const before_scope = restored.shard.canonicalStateDigest();
        try std.testing.expectError(error.CanonicalScopeMismatch, restored.shard.apply(foreign));
        foreign.venue.envelope.venue = venues[route];
        foreign.venue.envelope.exchange_account = 100 + (route + 1) % venues.len;
        try std.testing.expectError(error.CanonicalScopeMismatch, restored.shard.apply(foreign));
        try std.testing.expectEqualSlices(u8, &before_scope, &restored.shard.canonicalStateDigest());
        // The 126th configuration fails before changing authoritative state.
        const before_overflow = restored.shard.canonicalStateDigest();
        try std.testing.expectError(error.InstrumentRegistryFull, restored.shard.apply(.{ .core = .{ .identity = 30_000, .payload = .{ .instrument_rules_activated = .{
            .version = 1,
            .instrument_identity = instrument(route, 125),
            .quantity_denominator = 10_000,
            .reservation_model = .leveraged,
            .product = .isolated_linear,
            .venue = venues[route],
            .base_asset = 1050,
        } } } }));
        try std.testing.expectEqualSlices(u8, &before_overflow, &restored.shard.canonicalStateDigest());
    }
    // Both compositions are real partially filled orders on independent
    // public admission and dispatch paths, not atomic exchange transactions.
    for (owners, 0..) |*owner, route| {
        const spot = owner.shard.instrument_registry.get(instrument(route, 0)).?;
        const swap = owner.shard.instrument_registry.get(instrument(route, 75)).?;
        try std.testing.expectEqual(@import("../../../risk/risk.zig").Product.spot, spot.product);
        try std.testing.expectEqual(@import("../../../risk/risk.zig").Product.isolated_linear, swap.product);
        try std.testing.expectEqual(spot.rules.base_asset, swap.rules.base_asset);
        try std.testing.expectEqual(@as(i128, 100_000) * spot.rules.quantity_numerator * swap.rules.quantity_denominator, @as(i128, 10) * swap.rules.quantity_numerator * spot.rules.quantity_denominator);
        try std.testing.expectEqual(venues[route], adapters[route].source.venue_identity);
        try std.testing.expectEqual(@as(u128, 100 + route), adapters[route].source.account);
    }
    const long = owners[0].shard.instrument_registry.get(instrument(0, 76)).?;
    const short = owners[1].shard.instrument_registry.get(instrument(1, 76)).?;
    try std.testing.expect(long.venue != short.venue);
    try std.testing.expectEqual(long.rules.base_asset, short.rules.base_asset);
    try std.testing.expectEqual(@as(i128, long.rules.quantity_numerator) * short.rules.quantity_denominator, @as(i128, short.rules.quantity_numerator) * long.rules.quantity_denominator);
    try std.testing.expectEqual(@as(i64, 10), owners[0].shard.economic_projection.portfolio.positionForInstrument(long.instrument).quantity);
    try std.testing.expectEqual(@as(i64, -10), owners[1].shard.economic_projection.portfolio.positionForInstrument(short.instrument).quantity);
    std.debug.print("continuous classes selected_quotes=true funding_spot_perpetual_pairs=4 cross_venue_pairs=1 independent_risk=true matched_base_quantity=true\n", .{});
    std.debug.print("observation_capacity: combinations=500 selected_live=100 owners=4 max_snapshot_bytes={d} shard_bytes={d}\n", .{ max_encoded, @sizeOf(trading.TradingShard) });
}
