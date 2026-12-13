const std = @import("std");
const trading = @import("../trading/trading_shard.zig");
const approvals = @import("../trading/pair_trading_authorization.zig");
const occupancy = @import("../trading/cycle_occupancy.zig");

pub const capacity = 640 * 1024;

const Route = struct {
    identity: u128,
    portfolio: u128,
    direction: i8,
    mode: approvals.Mode,
    opening_allowed: bool,
    legs: [2]trading.TradingShard.RouteLegFunds,
};

pub fn encode(shard: *const trading.TradingShard, strategy: u128, cursor: u64, opening_receipts: bool, storage: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(storage);
    var json: std.json.Stringify = .{ .writer = &writer };
    try json.beginObject();
    try json.objectField("cursor");
    try json.write(cursor);
    try json.objectField("routes");
    try json.beginArray();
    const current = shard.authoritativeBarrier() == cursor;
    if (current) {
        const can_send = shard.operational_state.effectiveTradingAuthority() and !shard.oms.blocksNewSend();
        for (0..shard.pair_authorizations.count) |index| {
            const approval = (shard.effectivePairAuthorization(strategy, index) orelse continue).request;
            const members: [2]occupancy.Member = .{
                .{ .account = approval.legs[0].account, .instrument = approval.legs[0].instrument },
                .{ .account = approval.legs[1].account, .instrument = approval.legs[1].instrument },
            };
            const first = (try shard.routeLegFunds(strategy, approval.portfolio, approval.legs[0], if (approval.direction == 1) .buy else .sell)) orelse continue;
            const second = (try shard.routeLegFunds(strategy, approval.portfolio, approval.legs[1], if (approval.direction == 1) .sell else .buy)) orelse continue;
            const cycle_available = if (shard.cycles.checkAvailableForPortfolio(&members, approval.portfolio)) true else |_| false;
            try json.write(Route{
                .identity = approval.identity,
                .portfolio = approval.portfolio,
                .direction = approval.direction,
                .mode = approval.mode,
                .opening_allowed = can_send and cycle_available and !first.fills_pending and !second.fills_pending,
                .legs = .{ first, second },
            });
        }
    }
    try json.endArray();
    if (current and opening_receipts) try writeReceipts(&json, shard, strategy);
    try json.endObject();
    return writer.buffered();
}

fn writeReceipts(json: *std.json.Stringify, shard: *const trading.TradingShard, strategy: u128) !void {
    try json.objectField("known_groups");
    try json.beginArray();
    for (shard.oms.intent_history[0..shard.oms.intent_history_count]) |intent| {
        if (intent.strategy_instance == strategy and intent.intent_sequence == intent.group)
            try json.write(intent.group);
    }
    try json.endArray();
    try json.objectField("reserved_cycles");
    try json.beginObject();
    for (shard.cycles.records[0..shard.cycles.count]) |cycle| {
        if (cycle.strategy == strategy) try writeCycleReceipt(json, cycle);
    }
    for (shard.cycles.closed[0..shard.cycles.closed_count]) |closed| {
        if (closed.record.strategy == strategy) try writeCycleReceipt(json, closed.record);
    }
    try json.endObject();
}

fn writeCycleReceipt(json: *std.json.Stringify, cycle: occupancy.Record) !void {
    var key: [20]u8 = undefined;
    try json.objectField(try std.fmt.bufPrint(&key, "{d}", .{cycle.first_sequence}));
    try json.write(cycle.fact_sequence);
}
