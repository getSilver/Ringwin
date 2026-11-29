const std = @import("std");
const trading = @import("../trading/trading_shard.zig");
const approvals = @import("../trading/pair_trading_authorization.zig");
const occupancy = @import("../trading/cycle_occupancy.zig");

pub const capacity = 384 * 1024;

const Route = struct {
    identity: u128,
    portfolio: u128,
    direction: i8,
    mode: approvals.Mode,
    legs: [2]trading.TradingShard.RouteLegFunds,
};

pub fn encode(shard: *const trading.TradingShard, strategy: u128, cursor: u64, storage: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(storage);
    var json: std.json.Stringify = .{ .writer = &writer };
    try json.beginObject();
    try json.objectField("cursor");
    try json.write(cursor);
    try json.objectField("routes");
    try json.beginArray();
    if (shard.authoritativeBarrier() == cursor and !shard.oms.blocksNewSend()) {
        for (0..shard.pair_authorizations.count) |index| {
            const approval = (shard.effectivePairAuthorization(strategy, index) orelse continue).request;
            const members: [2]occupancy.Member = .{
                .{ .account = approval.legs[0].account, .instrument = approval.legs[0].instrument },
                .{ .account = approval.legs[1].account, .instrument = approval.legs[1].instrument },
            };
            shard.cycles.checkAvailableForPortfolio(&members, approval.portfolio) catch continue;
            const first = (try shard.routeLegFunds(strategy, approval.portfolio, approval.legs[0], if (approval.direction == 1) .buy else .sell)) orelse continue;
            const second = (try shard.routeLegFunds(strategy, approval.portfolio, approval.legs[1], if (approval.direction == 1) .sell else .buy)) orelse continue;
            try json.write(Route{
                .identity = approval.identity,
                .portfolio = approval.portfolio,
                .direction = approval.direction,
                .mode = approval.mode,
                .legs = .{ first, second },
            });
        }
    }
    try json.endArray();
    try json.endObject();
    return writer.buffered();
}
