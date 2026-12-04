//! C ABI v1 for native_book_pair. The strategy process owns these values.
const pair = @import("native_book_pair.zig");
const InstrumentPrice = @import("../model/canonical_event.zig").InstrumentPrice;

const Leg = extern struct {
    instrument_low: u64,
    instrument_high: u64,
    rules_version: u64,
    limit_ticks: i64,
    quantity_lots: i64,

    fn decode(self: Leg) pair.Leg {
        return .{
            .instrument = (@as(u128, self.instrument_high) << 64) | self.instrument_low,
            .rules_version = self.rules_version,
            .limit_ticks = self.limit_ticks,
            .quantity_lots = self.quantity_lots,
        };
    }
};

const Config = extern struct {
    buy: Leg,
    sell: Leg,

    fn decode(self: Config) pair.Config {
        return .{ .buy = self.buy.decode(), .sell = self.sell.decode() };
    }
};
const State = extern struct {
    next_intent_sequence: u64,
    inside_limits: u64,

    fn encode(state: pair.State) State {
        return .{ .next_intent_sequence = state.next_intent_sequence, .inside_limits = @intFromBool(state.inside_limits) };
    }
};
const Price = extern struct {
    rules_version: u64,
    ticks_low: u64,
    ticks_high: i64,

    fn decode(self: Price, instrument: u128) ?InstrumentPrice {
        if (self.rules_version == 0) return null;
        const ticks = (@as(i128, self.ticks_high) << 64) | @as(i128, self.ticks_low);
        return .{ .instrument = instrument, .rules_version = self.rules_version, .ticks = ticks };
    }
};

export fn ringwin_native_book_pair_abi_version() u32 {
    return 1;
}

export fn ringwin_native_book_pair_create(config: *const Config, state: *State) i32 {
    state.* = .encode(pair.create(config.decode()) catch return -1);
    return 0;
}

export fn ringwin_native_book_pair_on_book(config: *const Config, state: *State, prices: *const [2]Price, sequence: *u64) i32 {
    const decoded = config.decode();
    var private: pair.State = .{
        .next_intent_sequence = state.next_intent_sequence,
        .inside_limits = state.inside_limits == 1,
    };
    const signal = pair.onBook(decoded, &private, .{
        prices[0].decode(decoded.buy.instrument), prices[1].decode(decoded.sell.instrument),
    }) catch return -1;
    state.* = .encode(private);
    sequence.* = if (signal) |s| s.sequence else 0;
    return 0;
}
