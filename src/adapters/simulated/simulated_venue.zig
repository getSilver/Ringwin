//! Deterministic implementation of the shared VenueAdapter contract.
//!
//! It has no transport capability and exists to exercise the same public seam
//! as real Venue implementations without giving replay a side-effect path.

const canonical = @import("../../model/canonical_event.zig");
const account_projection = @import("../../portfolio/account_projection.zig");
const std = @import("std");
const venue = @import("../../execution/venue_adapter.zig");
const contract = @import("../../testing/contracts/venue_adapter_contract.zig");

const State = enum { idle, running, stopped };
const Binding = struct {
    venue: canonical.VenueIdentity,
    exchange_account: canonical.ExchangeAccountIdentity,
    adapter_session: canonical.AdapterSessionIdentity,
};

pub const LiveBook = struct {
    snapshot: canonical.L2BookSnapshot,
    envelope: canonical.EventEnvelope,
    available: ?canonical.BookDepth = null,
};

pub const Liquidity = struct {
    book: LiveBook,
    depth: canonical.BookDepth,

    pub fn init(book: LiveBook) Liquidity {
        return .{ .book = book, .depth = book.available orelse book.snapshot.depth.? };
    }

    pub fn update(self: *Liquidity, book: LiveBook) void {
        var next = init(book);
        const previous = self.book.snapshot.depth.?;
        const observed = book.snapshot.depth.?;
        carryConsumption(&next.depth.bids, &observed.bids, &self.depth.bids, &previous.bids);
        carryConsumption(&next.depth.asks, &observed.asks, &self.depth.asks, &previous.asks);
        self.* = next;
    }

    fn carryConsumption(next: []canonical.DepthLevel, observed: []const canonical.DepthLevel, remaining: []const canonical.DepthLevel, previous: []const canonical.DepthLevel) void {
        for (next, observed) |*level, current| {
            const lots = level.lots orelse continue;
            for (remaining, previous) |unspent, original| {
                if (level.ticks != original.ticks) continue;
                const consumed = (original.lots orelse 0) - (unspent.lots orelse 0);
                level.lots = @min(lots, @max(0, current.lots.? - consumed));
                break;
            }
        }
    }
};

pub const SimulatedVenue = struct {
    pub const OrderObserver = struct {
        context: *anyopaque,
        observe: *const fn (*anyopaque, canonical.OrderCommand) anyerror!void,
    };

    receipt_times: canonical.Times = .{ .receive_utc_ns = 1, .monotonic_ns = 1, .audit_utc_ns = 1 },
    asset_definitions: @import("../../trading/asset_registry.zig").Registry = .{},
    native_settlement_atoms: bool = false,
    instrument_definitions: @import("../../trading/instrument_registry.zig").Registry = .{},
    state: State = .idle,
    binding: ?Binding = null,
    pending: ?canonical.AdapterOutputBatch = null,
    next_event_identity: u64 = 1,
    fact_stream: canonical.StreamIdentity = 1,
    unknown_order: ?canonical.OrderIdentity = null,
    ioc_fee_atoms: ?i128 = null,
    live_taker_ppm: ?u32 = null,
    reducing_ioc_rebate_atoms: i128 = 0,
    order_observer: ?OrderObserver = null,
    live_ioc: bool = false,
    live_clock: ?std.Io = null,
    max_book_age_ns: u64 = 0,
    liquidity: ?*Liquidity = null,
    minimum_lots: u64 = 0,
    minimum_notional_atoms: u64 = 0,

    pub fn adapter(self: *SimulatedVenue) venue.VenueAdapter {
        return .{ .ptr = self, .vtable = &.{
            .start = start,
            .try_send = send,
            .try_drain = drain,
            .stop = stop,
            .prepare_client_order_id = prepareClientOrderId,
        } };
    }

    fn prepareClientOrderId(_: *anyopaque, namespace: [16]u8, account: canonical.ExchangeAccountIdentity, order_id: u64, _: canonical.ClientOrderId) !canonical.ClientOrderId {
        if (account == 0 or order_id == 0) return error.InvalidOrderIdentity;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("Ringwin Simulated clOrdId v1");
        hash.update(&namespace);
        var identity: [64]u8 = undefined;
        hash.update(try std.fmt.bufPrint(&identity, "{x}:{x}", .{ account, order_id }));
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        var prefix: [14]u8 = undefined;
        @memcpy(&prefix, digest[0..14]);
        const hex = std.fmt.bytesToHex(prefix, .upper);
        var text: [32]u8 = undefined;
        @memcpy(text[0..4], "SIM1");
        @memcpy(text[4..], &hex);
        return canonical.ClientOrderId.init(&text);
    }

    fn start(ptr: *anyopaque, config: venue.VenueConfig) venue.StartError!void {
        const self: *SimulatedVenue = @ptrCast(@alignCast(ptr));
        if (self.state == .running) return error.AlreadyStarted;
        if (self.state == .stopped) return error.Stopped;
        if (config.environment != .simulation or config.request_capacity == 0 or config.output_capacity == 0)
            return error.InvalidConfig;
        self.asset_definitions = config.asset_definitions orelse .{};
        self.native_settlement_atoms = config.native_settlement_atoms;
        self.asset_definitions.validate() catch return error.InvalidConfig;
        self.instrument_definitions = config.instrument_definitions orelse .{};
        self.instrument_definitions.validate() catch return error.InvalidConfig;
        if (self.native_settlement_atoms and self.instrument_definitions.count == 0) return error.InvalidConfig;
        self.binding = .{
            .venue = config.venue,
            .exchange_account = config.exchange_account,
            .adapter_session = config.adapter_session,
        };
        self.state = .running;
    }

    fn send(ptr: *anyopaque, request: canonical.AdapterRequest) venue.SendError!venue.SendResult {
        const self: *SimulatedVenue = @ptrCast(@alignCast(ptr));
        if (self.state == .idle) return error.NotStarted;
        if (self.state == .stopped) return .stopped;
        if (self.pending != null) return .backpressure;
        const binding = self.binding orelse return error.InvalidRequest;
        const account = switch (request) {
            .order_command => |value| value.exchange_account,
            .order_batch => |value| blk: {
                if (value.len == 0) return error.InvalidRequest;
                for (value.slice()) |command|
                    if (command.exchange_account != binding.exchange_account or command.adapter_session != binding.adapter_session) return error.InvalidRequest;
                break :blk binding.exchange_account;
            },
            .order_reconciliation => |value| value.exchange_account,
            .account_reconciliation => |value| value.exchange_account,
        };
        if (account != binding.exchange_account) return error.InvalidRequest;
        switch (request) {
            .order_command => |value| if (value.adapter_session != binding.adapter_session) return error.InvalidRequest,
            .order_batch => {},
            .account_reconciliation => |value| if (value.expected_session != binding.adapter_session) return error.InvalidRequest,
            .order_reconciliation => {},
        }

        switch (request) {
            .order_command => |command| if (command.operation != .cancel and !self.instrument_definitions.permitsEconomicUnits(&self.asset_definitions, command.instrument)) return .backpressure,
            .order_batch => |commands| for (commands.slice()) |command| {
                if (command.operation != .cancel and !self.instrument_definitions.permitsEconomicUnits(&self.asset_definitions, command.instrument)) return .backpressure;
            },
            else => {},
        }
        var batch: canonical.AdapterOutputBatch = .{};
        switch (request) {
            .order_command => |command| self.emitOrderCommand(&batch, binding, command) catch return error.InvalidRequest,
            .order_batch => |commands| for (commands.slice()) |command| self.emitOrderCommand(&batch, binding, command) catch return error.InvalidRequest,
            .order_reconciliation => |reconciliation| {
                self.append(&batch, binding, reconciliation.identity, .{ .reconciliation_started = reconciliation.identity }) catch return error.InvalidRequest;
                self.append(&batch, binding, reconciliation.identity + 1, .{ .order_reconciliation_result = .{
                    .identity = reconciliation.identity,
                    .complete = false,
                } }) catch return error.InvalidRequest;
            },
            .account_reconciliation => |reconciliation| self.emitAccountReconciliation(&batch, binding, reconciliation) catch return error.InvalidRequest,
        }
        self.pending = batch;
        return .accepted;
    }

    fn emitAccountReconciliation(self: *SimulatedVenue, batch: *canonical.AdapterOutputBatch, binding: Binding, reconciliation: canonical.AccountReconciliationRequest) !void {
        try self.append(batch, binding, reconciliation.identity, .{ .account_reconciliation_started = reconciliation.identity });
        var snapshot: canonical.AccountBootstrapSnapshot = .{
            .identity = reconciliation.identity,
            .exchange_account = reconciliation.exchange_account,
            .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true },
            .source_stream = self.fact_stream,
            .source_sequence = 0,
            .balance_count = 1,
            .position_count = 1,
            .margin_count = 1,
        };
        snapshot.balances[0] = .{ .asset = 1, .total = .{ .asset = 1, .atoms = 100 }, .available = .{ .asset = 1, .atoms = 100 }, .held = .{ .asset = 1, .atoms = 0 } };
        snapshot.positions[0] = .{ .instrument = 1, .side = .long, .quantity = .{ .instrument = 1, .rules_version = 1, .lots = 0 } };
        snapshot.margins[0] = .{ .amount = .{ .asset = 1, .atoms = 0 } };
        try self.append(batch, binding, reconciliation.identity + 1, .{ .account_bootstrap_snapshot = snapshot });
        try self.append(batch, binding, reconciliation.identity + 2, .{ .account_observed = .{ .identity = reconciliation.identity + 2, .exchange_account = reconciliation.exchange_account, .bootstrap = snapshot.identity, .source_stream = self.fact_stream, .source_sequence = 1, .value = .{ .balance = .{ .asset = 1, .value = snapshot.balances[0] } } } });
        try self.append(batch, binding, reconciliation.identity + 3, .{ .account_observed = .{ .identity = reconciliation.identity + 3, .exchange_account = reconciliation.exchange_account, .bootstrap = snapshot.identity, .source_stream = self.fact_stream, .source_sequence = 2, .value = .{ .position = .{ .instrument = 1, .side = .long, .value = snapshot.positions[0] } } } });
        try self.append(batch, binding, reconciliation.identity + 4, .{ .account_observed = .{ .identity = reconciliation.identity + 4, .exchange_account = reconciliation.exchange_account, .bootstrap = snapshot.identity, .source_stream = self.fact_stream, .source_sequence = 3, .value = .{ .margin = .{ .value = snapshot.margins[0] } } } });
        try self.append(batch, binding, reconciliation.identity + 5, .{ .account_reconciliation_result = .{ .identity = reconciliation.identity, .complete = true } });
    }

    fn drain(ptr: *anyopaque) venue.DrainError!?canonical.AdapterOutputBatch {
        const self: *SimulatedVenue = @ptrCast(@alignCast(ptr));
        if (self.state == .idle) return error.NotStarted;
        const batch = self.pending;
        self.pending = null;
        return batch;
    }

    fn stop(ptr: *anyopaque, deadline: venue.DrainDeadline) venue.StopError!void {
        const self: *SimulatedVenue = @ptrCast(@alignCast(ptr));
        _ = deadline;
        if (self.state == .idle) return error.NotStarted;
        if (self.pending != null) return error.OutputPending;
        self.state = .stopped;
    }

    /// Replace unforwarded simulated output after an uncertain dispatch.
    pub fn unknownDispatch(self: *SimulatedVenue, first_sequence: u64, command_id: u64, client_order_id: canonical.ClientOrderId) !canonical.AdapterOutputBatch {
        return self.dispatchDisposition(first_sequence, .{
            .command = command_id,
            .client_order_id = client_order_id,
            .state = .unknown,
        });
    }

    pub fn dispatchDisposition(self: *SimulatedVenue, first_sequence: u64, result: canonical.OrderDispatchResult) !canonical.AdapterOutputBatch {
        const binding = self.binding orelse return error.NotStarted;
        self.pending = null;
        self.next_event_identity = first_sequence;
        var batch: canonical.AdapterOutputBatch = .{};
        try self.append(&batch, binding, first_sequence, .{ .order_dispatch_result = result });
        return batch;
    }

    fn emitOrderCommand(self: *SimulatedVenue, batch: *canonical.AdapterOutputBatch, binding: Binding, request: canonical.OrderCommand) !void {
        if (self.order_observer) |observer| try observer.observe(observer.context, request);
        if (self.live_clock) |io| {
            const utc: u64 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
            self.receipt_times = .{ .receive_utc_ns = utc, .source_utc_ns = utc, .audit_utc_ns = utc, .monotonic_ns = @intCast(std.Io.Clock.awake.now(io).nanoseconds) };
        }
        var command = request;
        if (request.operation == .place and request.time_in_force == .immediate_or_cancel) {
            if (self.ioc_fee_atoms) |fee| command.fee_atoms = if (request.portfolio_reduce_only) 0 else fee;
            if (request.portfolio_reduce_only and self.reducing_ioc_rebate_atoms != 0) {
                command.rebate_asset = command.fee_asset;
                command.rebate_atoms = self.reducing_ioc_rebate_atoms;
            }
        }
        const source_order_identity = self.next_event_identity;
        const dispatch_state: canonical.DispatchState = if (self.unknown_order != null and command.operation != .cancel)
            .not_sent
        else if (command.dispatch_deadline_monotonic_ns == 0)
            .unknown
        else if (command.operation != .cancel and !validOrderCommand(command))
            .not_sent
        else
            .submitted;
        try self.append(batch, binding, self.next_event_identity, .{ .order_dispatch_result = .{
            .command = command.identity,
            .client_order_id = command.client_order_id,
            .state = dispatch_state,
        } });
        if (dispatch_state == .unknown) self.unknown_order = command.orderIdentity();
        if (dispatch_state != .submitted) return;

        const zero_quantity = canonical.InstrumentQuantity{
            .instrument = command.instrument,
            .rules_version = command.rules_version,
            .lots = 0,
        };
        const quantity = command.quantity orelse zero_quantity;
        const price = command.limit_price orelse canonical.InstrumentPrice{ .instrument = command.instrument, .rules_version = command.rules_version, .ticks = 0 };
        const venue_order = command.venue_order orelse try venueOrder(binding.venue, source_order_identity);
        switch (command.operation) {
            .place => {
                if (self.live_ioc) return self.emitLiveIoc(batch, binding, command, venue_order, quantity, price);
                try self.append(batch, binding, self.next_event_identity, .{ .execution_report = .{
                    .identity = self.next_event_identity,
                    .order = command.orderIdentity(),
                    .client_order_id = command.client_order_id,
                    .venue_order = venue_order,
                    .instrument = command.instrument,
                    .exchange_account = command.exchange_account,
                    .revision = command.revision,
                    .status = .accepted,
                    .original_quantity = quantity,
                    .cumulative_quantity = zero_quantity,
                    .remaining_quantity = quantity,
                } });
                const first_quantity = @divTrunc(quantity.lots, 2);
                const split = first_quantity > 0 and first_quantity < quantity.lots;
                const first_fee = if (split) @divTrunc(command.fee_atoms, 2) else command.fee_atoms;
                const first_rebate = if (split) @divTrunc(command.rebate_atoms, 2) else command.rebate_atoms;
                const first_realized_pnl = if (split) @divTrunc(command.realized_pnl_atoms, 2) else command.realized_pnl_atoms;
                const first = canonical.InstrumentQuantity{ .instrument = quantity.instrument, .rules_version = quantity.rules_version, .lots = if (split) first_quantity else quantity.lots };
                try self.append(batch, binding, self.next_event_identity, .{ .fill = .{
                    .identity = self.next_event_identity,
                    .order = command.orderIdentity(),
                    .client_order_id = command.client_order_id,
                    .venue_order = venue_order,
                    .venue_trade = try venueTrade(binding.venue, self.next_event_identity, 1),
                    .instrument = command.instrument,
                    .exchange_account = command.exchange_account,
                    .side = command.side,
                    .quantity = first,
                    .price = price,
                    .fee = if (command.fee_asset) |asset| .{ .asset = asset, .atoms = first_fee } else null,
                    .rebate = if (command.rebate_asset) |asset| .{ .asset = asset, .atoms = first_rebate } else null,
                    .realized_pnl = if (command.realized_pnl_asset) |asset| .{ .asset = asset, .atoms = first_realized_pnl } else null,
                    .liquidity = command.liquidity,
                } });
                if (split) {
                    const remaining = canonical.InstrumentQuantity{ .instrument = quantity.instrument, .rules_version = quantity.rules_version, .lots = quantity.lots - first_quantity };
                    try self.append(batch, binding, self.next_event_identity, .{ .execution_report = .{
                        .identity = self.next_event_identity,
                        .order = command.orderIdentity(),
                        .client_order_id = command.client_order_id,
                        .venue_order = venue_order,
                        .instrument = command.instrument,
                        .exchange_account = command.exchange_account,
                        .revision = command.revision,
                        .status = .partially_filled,
                        .original_quantity = quantity,
                        .cumulative_quantity = first,
                        .remaining_quantity = remaining,
                    } });
                    try self.append(batch, binding, self.next_event_identity, .{ .fill = .{
                        .identity = self.next_event_identity,
                        .order = command.orderIdentity(),
                        .client_order_id = command.client_order_id,
                        .venue_order = venue_order,
                        .venue_trade = try venueTrade(binding.venue, self.next_event_identity, 2),
                        .instrument = command.instrument,
                        .exchange_account = command.exchange_account,
                        .side = command.side,
                        .quantity = remaining,
                        .price = price,
                        .fee = if (command.fee_asset) |asset| .{ .asset = asset, .atoms = command.fee_atoms - first_fee } else null,
                        .rebate = if (command.rebate_asset) |asset| .{ .asset = asset, .atoms = command.rebate_atoms - first_rebate } else null,
                        .realized_pnl = if (command.realized_pnl_asset) |asset| .{ .asset = asset, .atoms = command.realized_pnl_atoms - first_realized_pnl } else null,
                        .liquidity = command.liquidity,
                    } });
                }
                try self.append(batch, binding, self.next_event_identity, .{ .execution_report = .{
                    .identity = self.next_event_identity,
                    .order = command.orderIdentity(),
                    .client_order_id = command.client_order_id,
                    .venue_order = venue_order,
                    .instrument = command.instrument,
                    .exchange_account = command.exchange_account,
                    .revision = command.revision,
                    .status = .filled,
                    .original_quantity = quantity,
                    .cumulative_quantity = quantity,
                    .remaining_quantity = zero_quantity,
                } });
            },
            .amend, .cancel => try self.append(batch, binding, self.next_event_identity, .{ .execution_report = .{
                .identity = self.next_event_identity,
                .order = command.orderIdentity(),
                .client_order_id = command.client_order_id,
                .venue_order = venue_order,
                .instrument = command.instrument,
                .exchange_account = command.exchange_account,
                .revision = command.revision,
                .status = if (command.operation == .amend) .amended else .canceled,
                .cumulative_quantity = zero_quantity,
                .remaining_quantity = if (command.operation == .amend) quantity else zero_quantity,
            } }),
        }
    }

    fn emitLiveIoc(self: *SimulatedVenue, batch: *canonical.AdapterOutputBatch, binding: Binding, command: canonical.OrderCommand, venue_order: canonical.VenueOrderRef, quantity: canonical.InstrumentQuantity, limit: canonical.InstrumentPrice) !void {
        var report: canonical.ExecutionReport = .{
            .identity = self.next_event_identity,
            .order = command.orderIdentity(),
            .client_order_id = command.client_order_id,
            .venue_order = venue_order,
            .instrument = command.instrument,
            .exchange_account = command.exchange_account,
            .revision = command.revision,
            .side = command.side,
            .status = .rejected,
            .reject_reason = .venue_unavailable,
            .original_quantity = quantity,
            .cumulative_quantity = .{ .instrument = quantity.instrument, .rules_version = quantity.rules_version, .lots = 0 },
            .remaining_quantity = .{ .instrument = quantity.instrument, .rules_version = quantity.rules_version, .lots = 0 },
        };
        if (command.time_in_force != .immediate_or_cancel or command.order_type != .ioc and command.order_type != .limit) {
            report.reject_reason = .capability_unsupported;
            return self.append(batch, binding, report.identity, .{ .execution_report = report });
        }
        const liquidity = self.liquidity orelse
            return self.append(batch, binding, report.identity, .{ .execution_report = report });
        const observed = liquidity.book.envelope.times;
        const utc = self.receipt_times.receive_utc_ns.?;
        const now = self.receipt_times.monotonic_ns.?;
        if (now -| observed.monotonic_ns.? > self.max_book_age_ns or utc -| observed.source_utc_ns.? > self.max_book_age_ns)
            return self.append(batch, binding, report.identity, .{ .execution_report = report });
        const instrument = self.instrument_definitions.get(command.instrument).?;
        const order_value = @as(i512, limit.ticks) * instrument.margin.price_tick_atoms * quantity.lots * instrument.rules.quantity_numerator;
        const minimum_value = @as(i512, self.minimum_notional_atoms) * instrument.rules.quantity_denominator;
        if (quantity.lots < self.minimum_lots or order_value < minimum_value) {
            report.reject_reason = .unsupported_value;
            return self.appendMarketReceipt(batch, binding, liquidity.book.envelope.identity.sequence, .{ .execution_report = report });
        }
        const book_sequence = liquidity.book.envelope.identity.sequence;
        report.status = .accepted;
        report.reject_reason = null;
        report.remaining_quantity = quantity;
        try self.appendMarketReceipt(batch, binding, book_sequence, .{ .execution_report = report });

        const levels = if (command.side == .buy) liquidity.depth.asks[0..liquidity.depth.ask_count] else liquidity.depth.bids[0..liquidity.depth.bid_count];
        var remaining = quantity.lots;
        for (levels) |*level| {
            if (if (command.side == .buy) level.ticks > limit.ticks else level.ticks < limit.ticks) break;
            const available = level.lots orelse break;
            const lots = @min(remaining, available);
            if (lots == 0) continue;
            const before = quantity.lots - remaining;
            remaining -= lots;
            const cumulative = quantity.lots - remaining;
            const fee = if (self.live_taker_ppm) |ppm| accountFillFee: {
                const rules = instrument.rules;
                const pays_base = binding.venue == 1 and instrument.product == .spot and command.side == .buy;
                const asset = if (pays_base) rules.base_asset else rules.settlement_asset;
                const unit_atoms: i128 = if (pays_base)
                    try (canonical.Decimal{ .coefficient = 1, .scale = 0 }).exactAtoms(self.asset_definitions.get(asset).?.definition.atomic_scale)
                else
                    level.ticks * instrument.margin.price_tick_atoms;
                const numerator = @as(i512, lots) * rules.quantity_numerator * unit_atoms * ppm;
                const denominator = @as(i512, rules.quantity_denominator) * 1_000_000;
                break :accountFillFee canonical.AssetAmount{
                    .asset = asset,
                    .atoms = std.math.cast(i128, @divTrunc(numerator + denominator - 1, denominator)) orelse return error.FeeOverflow,
                };
            } else if (command.fee_asset) |asset|
                canonical.AssetAmount{
                    .asset = asset,
                    .atoms = prorate(command.fee_atoms, cumulative, quantity.lots) - prorate(command.fee_atoms, before, quantity.lots),
                }
            else
                null;
            const rebate = prorate(command.rebate_atoms, cumulative, quantity.lots) - prorate(command.rebate_atoms, before, quantity.lots);
            try self.appendMarketReceipt(batch, binding, book_sequence, .{ .fill = .{
                .identity = self.next_event_identity,
                .order = command.orderIdentity(),
                .client_order_id = command.client_order_id,
                .venue_order = venue_order,
                .venue_trade = try venueTrade(binding.venue, self.next_event_identity, 1),
                .instrument = command.instrument,
                .exchange_account = command.exchange_account,
                .side = command.side,
                .quantity = .{ .instrument = quantity.instrument, .rules_version = quantity.rules_version, .lots = lots },
                .price = .{ .instrument = limit.instrument, .rules_version = limit.rules_version, .ticks = level.ticks },
                .fee = fee,
                .rebate = if (command.rebate_asset) |asset| .{ .asset = asset, .atoms = rebate } else null,
                .liquidity = .taker,
            } });
            level.lots = available - lots;
            report.identity = self.next_event_identity;
            report.cumulative_quantity.lots = cumulative;
            report.remaining_quantity.lots = remaining;
            report.status = if (remaining == 0) .filled else .partially_filled;
            try self.appendMarketReceipt(batch, binding, book_sequence, .{ .execution_report = report });
            if (remaining == 0) return;
        }
        report.identity = self.next_event_identity;
        report.status = .canceled;
        report.remaining_quantity.lots = 0;
        try self.appendMarketReceipt(batch, binding, book_sequence, .{ .execution_report = report });
    }

    fn prorate(atoms: i128, lots: i128, total: i128) i128 {
        return @intCast(@divTrunc(@as(i256, atoms) * lots, total));
    }

    fn appendMarketReceipt(self: *SimulatedVenue, batch: *canonical.AdapterOutputBatch, binding: Binding, book_sequence: u64, event: canonical.Payload) !void {
        try self.append(batch, binding, self.next_event_identity, event);
        batch.events[batch.len - 1].envelope.source_cross_sequence = book_sequence;
    }

    fn validOrderCommand(command: canonical.OrderCommand) bool {
        return command.quantity != null and command.limit_price != null and command.quantity.?.lots > 0 and command.limit_price.?.ticks > 0;
    }

    fn append(self: *SimulatedVenue, batch: *canonical.AdapterOutputBatch, binding: Binding, source_fact_identity: u128, event: canonical.Payload) !void {
        const identity = self.next_event_identity;
        self.next_event_identity += 1;
        var event_envelope = self.envelope(binding, identity, source_fact_identity);
        event_envelope.event_type = @intFromEnum(canonical.eventType(event));
        try batch.append(.{ .envelope = event_envelope, .event = event });
    }

    fn venueOrder(venue_identity: canonical.VenueIdentity, order: canonical.OrderIdentity) !canonical.VenueOrderRef {
        var buffer: [64]u8 = undefined;
        return canonical.VenueOrderRef.init(venue_identity, try std.fmt.bufPrint(&buffer, "sim-order-{d}", .{order}));
    }

    fn venueTrade(venue_identity: canonical.VenueIdentity, order: canonical.OrderIdentity, leg: u8) !canonical.VenueTradeRef {
        var buffer: [64]u8 = undefined;
        return canonical.VenueTradeRef.init(venue_identity, try std.fmt.bufPrint(&buffer, "sim-trade-{d}-{d}", .{ order, leg }));
    }

    fn envelope(self: *const SimulatedVenue, binding: Binding, identity: u64, source_fact_identity: u128) canonical.EventEnvelope {
        return .{
            .event_type = 1,
            .schema_version = canonical.schema_version,
            .identity = .{ .stream = self.fact_stream, .sequence = identity },
            .source_fact_identity = source_fact_identity,
            .scope = .account,
            .venue = binding.venue,
            .exchange_account = binding.exchange_account,
            .source_stream = self.fact_stream,
            .source_sequence = identity,
            .adapter_session = binding.adapter_session,
            .times = self.receipt_times,
            .raw_evidence = .{ .stream = self.fact_stream, .sequence = identity, .digest = @splat(0) },
        };
    }
};

test "simulated venue returns a canonical result for every request kind" {
    var simulated: SimulatedVenue = .{ .receipt_times = .{ .receive_utc_ns = 500, .monotonic_ns = 400, .audit_utc_ns = 501 } };
    const adapter = simulated.adapter();
    try adapter.start(.{
        .venue = 1,
        .asset_definitions = try contract.activatedTestAssets(),
        .environment = .simulation,
        .exchange_account = 2,
        .adapter_session = 4,
        .request_capacity = 1,
        .output_capacity = 1,
    });

    const requests = [_]canonical.AdapterRequest{
        .{ .order_command = .{
            .identity = 1,
            .exchange_account = 2,
            .instrument = 3,
            .client_order_id = try canonical.ClientOrderId.init("simulated-1"),
            .capability_version = 1,
            .rules_version = 1,
            .config_version = 1,
            .adapter_session = 4,
            .dispatch_deadline_monotonic_ns = 5,
        } },
        .{ .order_reconciliation = .{ .identity = 6, .exchange_account = 2, .order = 1 } },
        .{ .account_reconciliation = .{ .identity = 7, .exchange_account = 2, .expected_session = 4 } },
    };
    const expected_tags = [_]std.meta.Tag(canonical.Payload){
        .order_dispatch_result,
        .reconciliation_started,
        .account_reconciliation_started,
    };
    for (requests, expected_tags) |request, expected_tag| {
        try std.testing.expectEqual(venue.SendResult.accepted, try adapter.trySend(request));
        const batch = (try adapter.tryDrain()).?;
        try std.testing.expect(batch.len >= 1);
        for (batch.events[0..batch.len]) |record| try std.testing.expectEqualDeep(simulated.receipt_times, record.envelope.times);
        try std.testing.expectEqual(expected_tag, std.meta.activeTag(batch.events[0].event));
    }
    try adapter.stop(.{ .monotonic_ns = 1 });
}

test "simulated venue rejects requests outside its fixed account session" {
    var simulated: SimulatedVenue = .{};
    const adapter = simulated.adapter();
    try adapter.start(.{
        .venue = 1,
        .asset_definitions = try contract.activatedTestAssets(),
        .environment = .simulation,
        .exchange_account = 2,
        .adapter_session = 3,
        .request_capacity = 1,
        .output_capacity = 1,
    });
    try std.testing.expectError(error.InvalidRequest, adapter.trySend(.{ .account_reconciliation = .{
        .identity = 1,
        .exchange_account = 4,
        .expected_session = 3,
    } }));
    try adapter.stop(.{ .monotonic_ns = 1 });
}

test "simulated venue emits deterministic order lifecycle facts" {
    var simulated: SimulatedVenue = .{};
    const adapter = simulated.adapter();
    try adapter.start(.{
        .venue = 1,
        .asset_definitions = try contract.activatedTestAssets(),
        .environment = .simulation,
        .exchange_account = 2,
        .adapter_session = 3,
        .request_capacity = 2,
        .output_capacity = 8,
    });
    const command: canonical.OrderCommand = .{
        .identity = 10,
        .exchange_account = 2,
        .instrument = 4,
        .client_order_id = try canonical.ClientOrderId.init("lifecycle-10"),
        .capability_version = 1,
        .rules_version = 1,
        .config_version = 1,
        .adapter_session = 3,
        .dispatch_deadline_monotonic_ns = 9,
        .quantity = .{ .instrument = 4, .rules_version = 1, .lots = 100 },
        .limit_price = .{ .instrument = 4, .rules_version = 1, .ticks = 50_100 },
        .fee_asset = 5,
        .fee_atoms = 15,
        .rebate_asset = 6,
        .rebate_atoms = 2,
        .realized_pnl_asset = 7,
        .realized_pnl_atoms = 7,
    };
    try std.testing.expectEqual(venue.SendResult.accepted, try adapter.trySend(.{ .order_command = command }));
    const batch = (try adapter.tryDrain()).?;
    try std.testing.expectEqual(@as(u8, 6), batch.len);
    try std.testing.expectEqual(canonical.DispatchState.submitted, batch.events[0].event.order_dispatch_result.state);
    try std.testing.expectEqual(canonical.ExecutionReportStatus.accepted, batch.events[1].event.execution_report.status);
    try std.testing.expectEqual(@as(i128, 7), batch.events[2].event.fill.fee.?.atoms);
    try std.testing.expectEqual(@as(canonical.AssetIdentity, 6), batch.events[2].event.fill.rebate.?.asset);
    try std.testing.expectEqual(canonical.ExecutionReportStatus.partially_filled, batch.events[3].event.execution_report.status);
    try std.testing.expectEqual(@as(i128, 8), batch.events[4].event.fill.fee.?.atoms);
    try std.testing.expectEqual(canonical.ExecutionReportStatus.filled, batch.events[5].event.execution_report.status);
    try contract.exerciseFillRecovery(batch.slice(), .{ .venue = 1, .exchange_account = 2, .adapter_session = 3 });

    var commands = canonical.OrderCommandBatch{};
    try commands.append(command);
    var amended = command;
    amended.identity = 13;
    amended.operation = .amend;
    try commands.append(amended);
    _ = try adapter.trySend(.{ .order_batch = commands });
    const command_batch = (try adapter.tryDrain()).?;
    try std.testing.expectEqual(@as(u8, 8), command_batch.len);
    try std.testing.expectEqual(canonical.DispatchState.submitted, command_batch.events[0].event.order_dispatch_result.state);
    try std.testing.expectEqual(canonical.ExecutionReportStatus.amended, command_batch.events[7].event.execution_report.status);

    var unknown = command;
    unknown.identity = 11;
    unknown.dispatch_deadline_monotonic_ns = 0;
    _ = try adapter.trySend(.{ .order_command = unknown });
    const unknown_batch = (try adapter.tryDrain()).?;
    try std.testing.expectEqual(canonical.DispatchState.unknown, unknown_batch.events[0].event.order_dispatch_result.state);

    var blocked = command;
    blocked.identity = 13;
    _ = try adapter.trySend(.{ .order_command = blocked });
    try std.testing.expectEqual(canonical.DispatchState.not_sent, (try adapter.tryDrain()).?.events[0].event.order_dispatch_result.state);
    _ = try adapter.trySend(.{ .order_reconciliation = .{ .identity = 14, .exchange_account = 2, .order = unknown.orderIdentity() } });
    try std.testing.expectEqual(canonical.ReconciliationResult{ .identity = 14, .complete = false }, (try adapter.tryDrain()).?.events[1].event.order_reconciliation_result);

    var cancel = command;
    cancel.identity = 12;
    cancel.operation = .cancel;
    _ = try adapter.trySend(.{ .order_command = cancel });
    const cancel_batch = (try adapter.tryDrain()).?;
    try std.testing.expectEqual(canonical.ExecutionReportStatus.canceled, cancel_batch.events[1].event.execution_report.status);

    _ = try adapter.trySend(.{ .order_command = blocked });
    try std.testing.expectEqual(canonical.DispatchState.not_sent, (try adapter.tryDrain()).?.events[0].event.order_dispatch_result.state);
    try adapter.stop(.{ .monotonic_ns = 1 });
}

test "account reconciliation drains replayable bootstrap facts" {
    var simulated: SimulatedVenue = .{};
    const adapter = simulated.adapter();
    try adapter.start(.{ .venue = 1, .asset_definitions = try contract.activatedTestAssets(), .environment = .simulation, .exchange_account = 2, .adapter_session = 3, .request_capacity = 1, .output_capacity = 8 });
    _ = try adapter.trySend(.{ .account_reconciliation = .{ .identity = 9, .exchange_account = 2, .expected_session = 3 } });
    const batch = (try adapter.tryDrain()).?;
    var live = account_projection.AccountProjection{};
    var replay = account_projection.AccountProjection{};
    for (batch.slice()) |record| {
        try live.apply(record.event);
        try replay.apply(record.event);
    }
    try std.testing.expect(live.valid and replay.valid);
    try std.testing.expectEqual(live.last_sequence, replay.last_sequence);
    try adapter.stop(.{ .monotonic_ns = 1 });
}

test "both reconciliation result types leave through tryDrain" {
    var simulated: SimulatedVenue = .{};
    const adapter = simulated.adapter();
    try adapter.start(.{ .venue = 1, .asset_definitions = try contract.activatedTestAssets(), .environment = .simulation, .exchange_account = 2, .adapter_session = 3, .request_capacity = 1, .output_capacity = 8 });
    _ = try adapter.trySend(.{ .order_reconciliation = .{ .identity = 7, .exchange_account = 2, .order = 1 } });
    const order_batch = (try adapter.tryDrain()).?;
    try std.testing.expectEqual(canonical.ReconciliationResult{ .identity = 7, .complete = false }, order_batch.events[1].event.order_reconciliation_result);
    _ = try adapter.trySend(.{ .account_reconciliation = .{ .identity = 8, .exchange_account = 2, .expected_session = 3 } });
    const account_batch = (try adapter.tryDrain()).?;
    try std.testing.expectEqual(canonical.ReconciliationResult{ .identity = 8, .complete = true }, account_batch.events[5].event.account_reconciliation_result);
    try adapter.stop(.{ .monotonic_ns = 1 });
}
