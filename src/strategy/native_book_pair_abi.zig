//! Values shared with the versioned native_book_pair C ABI.
const pair = @import("native_book_pair.zig");
const InstrumentPrice = @import("../model/canonical_event.zig").InstrumentPrice;

const Leg = extern struct {
    instrument_low: u64,
    instrument_high: u64,
    rules_version: u64,
    limit_ticks: i64,
    quantity_lots: i64,

    fn encode(leg: pair.Leg) Leg {
        return .{
            .instrument_low = @truncate(leg.instrument),
            .instrument_high = @truncate(leg.instrument >> 64),
            .rules_version = leg.rules_version,
            .limit_ticks = leg.limit_ticks,
            .quantity_lots = leg.quantity_lots,
        };
    }

    pub fn decode(self: Leg) pair.Leg {
        return .{
            .instrument = (@as(u128, self.instrument_high) << 64) | self.instrument_low,
            .rules_version = self.rules_version,
            .limit_ticks = self.limit_ticks,
            .quantity_lots = self.quantity_lots,
        };
    }
};

pub const Config = extern struct {
    buy: Leg,
    sell: Leg,

    pub fn encode(config: pair.Config) Config {
        return .{ .buy = .encode(config.buy), .sell = .encode(config.sell) };
    }

    pub fn decode(self: Config) pair.Config {
        return .{ .buy = self.buy.decode(), .sell = self.sell.decode() };
    }
};
pub const State = extern struct {
    next_intent_sequence: u64,
    inside_limits: u64,

    pub fn encode(state: pair.State) State {
        return .{ .next_intent_sequence = state.next_intent_sequence, .inside_limits = @intFromBool(state.inside_limits) };
    }
};
pub const Price = extern struct {
    rules_version: u64,
    ticks_low: u64,
    ticks_high: i64,

    pub fn encode(price: ?InstrumentPrice) Price {
        const value = price orelse return .{ .rules_version = 0, .ticks_low = 0, .ticks_high = 0 };
        return .{ .rules_version = value.rules_version, .ticks_low = @truncate(@as(u128, @bitCast(value.ticks))), .ticks_high = @intCast(value.ticks >> 64) };
    }

    pub fn decode(self: Price, instrument: u128) ?InstrumentPrice {
        if (self.rules_version == 0) return null;
        const ticks = (@as(i128, self.ticks_high) << 64) | @as(i128, self.ticks_low);
        return .{ .instrument = instrument, .rules_version = self.rules_version, .ticks = ticks };
    }
};
