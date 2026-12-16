//! Read-only active cycle view at a committed Writer barrier.
const std = @import("std");
const trading = @import("../trading/trading_shard.zig");
const Writer = @import("decision_writer.zig").Owner;
const journal = @import("../persistence/journal.zig");
const canonical = trading.canonical;

pub const Order = struct {
    intent_sequence: u64,
    order_id: u64,
    account: u128,
    instrument: u128,
    revision: u32,
    state: trading.oms.OrderState,
    quantity: i64,
    reported_lots: i64,
    applied_lots: i64,
    possible_lots: i64,
    reserved_atoms: i128,
    reservation_asset: trading.canonical.AssetIdentity,
    queryable: bool,
};

pub fn orderView(shard: *const trading.TradingShard, order: trading.oms.Order) !Order {
    const account = shard.accountState(order.exchange_account) orelse return error.UnknownCycleAccount;
    const applied = try account.economic_projection.appliedCanonicalFillQuantity(order.id);
    const terminal = switch (order.state) {
        .filled, .canceled, .rejected => true,
        else => false,
    };
    const possible = @max(0, (if (terminal) order.cumulative_quantity else @max(order.quantity, order.confirmed_quantity)) - applied);
    return .{
        .intent_sequence = order.intent_sequence,
        .order_id = order.id,
        .account = order.exchange_account,
        .instrument = order.instrument,
        .revision = order.revision,
        .state = order.state,
        .quantity = order.quantity,
        .reported_lots = order.cumulative_quantity,
        .applied_lots = applied,
        .possible_lots = possible,
        .reserved_atoms = if (order.reservation_active) order.reservation.atoms else 0,
        .reservation_asset = order.reservation.asset,
        .queryable = if (terminal) applied != order.cumulative_quantity else order.state != .pending_submit,
    };
}

pub fn shadowOrder(gpa: std.mem.Allocator, owner: *const Writer, id: u64) ![]u8 {
    const shard = try owner.source();
    const run = @import("../model/shadow_stream.zig").decisionRun(shard.decision_stream_identity) orelse return error.ShadowRunRequired;
    const order = shard.oms.orderById(id) orelse return error.UnknownOrder;
    const account = shard.accountState(order.exchange_account) orelse return error.UnknownCycleAccount;
    const projection = &account.economic_projection;
    const portfolio = projection.portfolioLayer(order.portfolio) orelse return error.UnknownCyclePortfolio;
    const economics = @import("../portfolio/economics.zig");
    var fills: std.ArrayList(trading.canonical.Fill) = .empty;
    defer fills.deinit(gpa);
    const LedgerEntry = struct {
        fill_identity: u64,
        layer: economics.LedgerLayer,
        postings: []const economics.LedgerPosting,
    };
    var ledger: std.ArrayList(LedgerEntry) = .empty;
    defer ledger.deinit(gpa);
    const FundingEvidence = struct {
        settlement: canonical.FundingSettlement,
        raw: canonical.RawEvidenceRef,
    };
    var funding_evidence: std.ArrayList(FundingEvidence) = .empty;
    defer funding_evidence.deinit(gpa);
    for (projection.applied_fundings[0..projection.applied_funding_count]) |funding| {
        const settlement = funding.source.canonical_funding orelse continue;
        if (settlement.instrument != order.instrument) continue;
        try funding_evidence.append(gpa, .{
            .settlement = settlement,
            .raw = funding.source.canonical_envelope.?.raw_evidence,
        });
    }
    for (projection.applied_fills[0..projection.applied_fill_count]) |fill| {
        const canonical_fill = fill.source.canonical_fill orelse continue;
        if (fill.fill.order_id != id) continue;
        try fills.append(gpa, canonical_fill);
        for (projection.ledger[0..projection.ledger_count]) |*transaction| {
            if (transaction.kind != .fill or transaction.source_identity != fill.fill.identity) continue;
            try ledger.append(gpa, .{
                .fill_identity = fill.fill.identity,
                .layer = transaction.layer,
                .postings = transaction.postings[0..transaction.posting_count],
            });
        }
    }
    var evidence: OrderEvidence = .{ .gpa = gpa, .order = order, .receipt_barrier = shard.authoritativeBarrier() };
    defer evidence.receipts.deinit(gpa);
    for (shard.oms.command_history[0..shard.oms.command_history_count]) |command| {
        if (command.order_id == id and command.operation == .place) {
            evidence.command = command.command_id;
            evidence.cycle_first_sequence = std.math.cast(u64, command.authority.cycle.identity);
            break;
        }
    }
    try owner.replayCommittedSegments(.{ .ptr = &evidence, .consume_fn = OrderEvidence.consume });
    if (evidence.strategy_cursor != null or evidence.receipts.items.len != 0)
        try owner.replayCommittedSegments(.{ .ptr = &evidence, .consume_fn = OrderEvidence.marketEvidence });
    return std.json.Stringify.valueAlloc(gpa, .{
        .barrier = shard.authoritativeBarrier(),
        .simulation_run_identity = run,
        .decision_stream = shard.decision_stream_identity,
        .fact_origin = "simulated_venue",
        .portfolio = order.portfolio,
        .order = try orderView(shard, order),
        .side = order.side,
        .limit_price = order.limit_price,
        .order_command = evidence.command,
        .cycle_first_sequence = evidence.cycle_first_sequence,
        .cycle_closed_barrier = if (evidence.cycle_first_sequence) |sequence|
            if (shard.cycles.completed(order.strategy_instance, sequence)) |closed| closed.fact_sequence else null
        else
            null,
        .strategy_cursor = evidence.strategy_cursor,
        .strategy_book = evidence.strategy_book,
        .receipts = evidence.receipts.items,
        .fills = fills.items,
        .ledger = ledger.items,
        .position_lots = portfolio.positionForInstrument(order.instrument).quantity,
        .spot_inventory_atoms = if (portfolio.instrumentPosition(order.instrument)) |position| position.spot_asset_atoms else 0,
        .realized_pnl_atoms = portfolio.realized_pnl_atoms,
        .fee_atoms = portfolio.fee_atoms,
        .base_fee_atoms = if (portfolio.instrumentPosition(order.instrument)) |position| position.base_fee_atoms else 0,
        .rebate_atoms = portfolio.rebate_atoms,
        .funding_atoms = portfolio.funding_atoms,
        .funding_settlements = funding_evidence.items,
        .settlement_asset = projection.settlement_asset,
        .settlement_balance_atoms = portfolio.settlement_balance_atoms,
    }, .{ .emit_nonportable_numbers_as_strings = true });
}

const OrderEvidence = struct {
    const BookEvidence = struct {
        barrier: u64,
        identity: canonical.EventIdentity,
        raw: canonical.RawEvidenceRef,
    };

    const Receipt = struct {
        input_sequence: u64,
        barrier: u64,
        fill: ?u128 = null,
        report: ?canonical.ExecutionReportStatus = null,
        dispatch: ?canonical.DispatchState = null,
        reject_reason: ?canonical.CanonicalRejectReason = null,
        book_sequence: ?u64 = null,
        market_book: ?BookEvidence = null,
        arrival: canonical.Times,
    };

    gpa: std.mem.Allocator,
    order: trading.oms.Order,
    receipt_barrier: u64,
    open_receipt: ?usize = null,
    command: ?u64 = null,
    cycle_first_sequence: ?u64 = null,
    strategy_cursor: ?u64 = null,
    strategy_book: ?BookEvidence = null,
    receipts: std.ArrayList(Receipt) = .empty,

    fn consume(context: *anyopaque, bytes: []const u8) !void {
        const self: *OrderEvidence = @ptrCast(@alignCast(context));
        var reader = try journal.Reader.init(bytes);
        while (true) {
            const record = switch (try reader.next()) {
                .end => return,
                .record => |record| record,
            };
            if (record.flags & journal.input_flag == 0) continue;
            if (self.open_receipt) |index| {
                self.receipts.items[index].barrier = record.sequence - 1;
                self.open_receipt = null;
            }
            if (record.flags != journal.input_flag) continue;
            var input = try trading.decodeStableInput(record);
            if (input == .core and input.core.payload == .history_candidate_started)
                input = try trading.decodeStableInput(input.core.payload.history_candidate_started.originalRecord());
            if (input == .core and self.strategy_cursor == null) {
                switch (input.core.payload) {
                    .external_order_intent => |intent| self.observeIntent(intent),
                    .external_intent_group => |candidate| {
                        if (candidate.rejection != null or candidate.isCycleCancel()) continue;
                        const group = try @import("../strategy/strategy_host_gateway.zig").decodeIntentGroup(candidate.frame());
                        for (group.members[0..group.count]) |intent| self.observeIntent(intent);
                    },
                    else => {},
                }
            }
            if (input != .venue or input.venue.envelope.exchange_account != self.order.exchange_account) continue;
            const envelope = input.venue.envelope;
            var receipt: Receipt = .{ .input_sequence = record.sequence, .barrier = self.receipt_barrier, .arrival = envelope.times };
            switch (input.venue.event) {
                .order_dispatch_result => |result| {
                    if (result.command != (self.command orelse continue)) continue;
                    receipt.dispatch = result.state;
                    receipt.reject_reason = result.reason;
                },
                .fill => |fill| {
                    if (fill.order != self.order.id) continue;
                    receipt.fill = fill.identity;
                },
                .execution_report => |report| {
                    if (report.order != self.order.id) continue;
                    receipt.report = report.status;
                    receipt.reject_reason = report.reject_reason;
                },
                else => continue,
            }
            receipt.book_sequence = envelope.source_cross_sequence;
            try self.receipts.append(self.gpa, receipt);
            self.open_receipt = self.receipts.items.len - 1;
        }
    }

    fn marketEvidence(context: *anyopaque, bytes: []const u8) !void {
        const self: *OrderEvidence = @ptrCast(@alignCast(context));
        var reader = try journal.Reader.init(bytes);
        while (true) {
            const record = switch (try reader.next()) {
                .end => return,
                .record => |record| record,
            };
            if (record.flags & journal.input_flag == 0) continue;
            const input = try trading.decodeStableInput(record);
            if (input != .venue or input.venue.envelope.instrument != self.order.instrument) continue;
            const envelope = input.venue.envelope;
            if (record.sequence <= (self.strategy_cursor orelse 0) and input.venue.event == .market_data_health_changed and
                input.venue.event.market_data_health_changed.health != .healthy) self.strategy_book = null;
            if (input.venue.event != .l2_book_snapshot and input.venue.event != .l2_book_delta) continue;
            const book: BookEvidence = .{ .barrier = record.sequence, .identity = envelope.identity, .raw = envelope.raw_evidence };
            if (record.sequence <= (self.strategy_cursor orelse 0)) self.strategy_book = book;
            for (self.receipts.items) |*receipt| {
                if (receipt.book_sequence == envelope.identity.sequence) receipt.market_book = book;
            }
        }
    }

    fn observeIntent(self: *OrderEvidence, intent: @import("../strategy/strategy_host_gateway.zig").OrderIntent) void {
        if (intent.strategy_identity == self.order.strategy_instance and intent.intent_sequence == self.order.intent_sequence)
            self.strategy_cursor = intent.strategy_cursor;
    }
};

const Leg = struct {
    account: u128,
    instrument: u128,
    rules_version: u32,
    position_lots: i128,
    spot_inventory_atoms: i128,
    economics_available: bool,
};

const Cycle = struct {
    first_sequence: u64,
    portfolio: u128,
    legs: []const Leg,
    orders: []const Order,
    opened_at_utc_ns: u64,
};

pub fn encode(shard: *const trading.TradingShard, strategy: u128, recovery: bool, storage: []u8) !?[]const u8 {
    const occupancy = @import("../trading/cycle_occupancy.zig");
    var cycles: [occupancy.max_cycles]Cycle = undefined;
    var legs: [occupancy.max_cycles][occupancy.max_members]Leg = undefined;
    var orders: [trading.oms.max_orders]Order = undefined;
    var cycle_count: usize = 0;
    var order_count: usize = 0;
    for (shard.cycles.records[0..shard.cycles.count]) |cycle| {
        if (cycle.strategy != strategy) continue;
        const first = order_count;
        var opened_at_utc_ns: u64 = 0;
        for (shard.oms.command_history[0..shard.oms.command_history_count]) |command| {
            if (command.operation != .place or command.strategy_instance != strategy or
                command.authority.cycle.identity != cycle.first_sequence or command.authority.cycle.barrier != cycle.fact_sequence) continue;
            const order = shard.oms.orderById(command.order_id) orelse return error.MissingActiveCycleOrder;
            if (!order.portfolio_reduce_only)
                opened_at_utc_ns = @max(opened_at_utc_ns, order.terminal_observed_at_utc_ns);
            if (order_count == orders.len) return error.CycleProjectionCapacity;
            orders[order_count] = try orderView(shard, order);
            order_count += 1;
        }
        for (cycle.members[0..cycle.count], legs[cycle_count][0..cycle.count]) |member, *leg| {
            const account = shard.accountState(member.account) orelse return error.UnknownCycleAccount;
            const portfolio = account.economic_projection.portfolioLayer(cycle.portfolio) orelse return error.UnknownCyclePortfolio;
            const instrument = shard.pairInstrument(member.account, member.instrument) orelse return error.UnknownCycleInstrument;
            leg.* = .{
                .account = member.account,
                .instrument = member.instrument,
                .rules_version = instrument.rules.version,
                .position_lots = portfolio.positionForInstrument(member.instrument).quantity,
                .spot_inventory_atoms = if (portfolio.instrumentPosition(member.instrument)) |position| position.spot_asset_atoms else 0,
                .economics_available = account.economic_fault_count == 0 and
                    !account.economic_projection.reconciliation_break and account.open_economic_unknown_time_count == 0,
            };
        }
        cycles[cycle_count] = .{
            .first_sequence = cycle.first_sequence,
            .portfolio = cycle.portfolio,
            .legs = legs[cycle_count][0..cycle.count],
            .orders = orders[first..order_count],
            .opened_at_utc_ns = opened_at_utc_ns,
        };
        cycle_count += 1;
    }
    const shadow = @import("../model/shadow_stream.zig").decisionRun(shard.decision_stream_identity) != null;
    if (cycle_count == 0 and !shadow) return null;
    var last_closed: ?u64 = null;
    if (shadow) for (shard.cycles.closed[0..shard.cycles.closed_count]) |closed| {
        if (closed.record.strategy == strategy)
            last_closed = @max(last_closed orelse 0, closed.record.first_sequence);
    };
    var writer = std.Io.Writer.fixed(storage);
    try std.json.Stringify.value(.{
        .barrier = shard.authoritativeBarrier(),
        .recovery = recovery,
        .cycles = cycles[0..cycle_count],
        .next_intent = if (shadow) nextIntentSequence(shard, strategy) else null,
        .last_closed = last_closed,
        .trading_enabled = shard.operational_state.effectiveTradingAuthority(),
    }, .{}, &writer);
    return writer.buffered();
}

pub fn nextIntentSequence(shard: *const trading.TradingShard, strategy: u128) u64 {
    var next: u64 = 1;
    for (shard.oms.intent_history[0..shard.oms.intent_history_count]) |intent| {
        if (intent.strategy_instance == strategy)
            next = @max(next, intent.intent_sequence + 1);
    }
    return next;
}
