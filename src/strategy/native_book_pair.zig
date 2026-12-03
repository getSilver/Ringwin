//! Enter a paired IOC position when both committed top-of-book prices meet their limits.
const std = @import("std");
const canonical = @import("../model/canonical_event.zig");

pub const Leg = struct { instrument: u128, rules_version: u64, limit_ticks: i64, quantity_lots: i64 };
pub const Config = struct { buy: Leg, sell: Leg };
pub const State = struct { inside_limits: bool = false, next_intent_sequence: u64 = 1 };
pub const Signal = struct { sequence: u64, prices: [2]canonical.InstrumentPrice };
pub const Error = error{ InvalidConfig, InvalidState, Overflow };

pub fn create(config: Config) Error!State {
    if (config.buy.instrument == config.sell.instrument) return error.InvalidConfig;
    for ([_]Leg{ config.buy, config.sell }) |leg| {
        if (leg.instrument == 0 or leg.rules_version == 0 or leg.limit_ticks <= 0 or leg.quantity_lots <= 0)
            return error.InvalidConfig;
    }
    return .{};
}

pub fn validate(config: Config, state: State) Error!void {
    _ = try create(config);
    if (state.next_intent_sequence == 0 or state.next_intent_sequence % 2 == 0) return error.InvalidState;
}

pub fn onBook(config: Config, state: *State, prices: [2]?canonical.InstrumentPrice) Error!?Signal {
    const ask = prices[0] orelse return null;
    const bid = prices[1] orelse return null;
    if (ask.rules_version != config.buy.rules_version or bid.rules_version != config.sell.rules_version) return null;
    if (ask.ticks > config.buy.limit_ticks or bid.ticks < config.sell.limit_ticks) {
        state.inside_limits = false;
        return null;
    }
    if (state.inside_limits) return null;
    const sequence = state.next_intent_sequence;
    state.next_intent_sequence = try std.math.add(u64, sequence, 2);
    state.inside_limits = true;
    return .{ .sequence = sequence, .prices = .{ ask, bid } };
}
