//! C ABI v1 exports for the native_book_pair shared library.
const pair = @import("native_book_pair.zig");
const abi = @import("native_book_pair_abi.zig");

export fn ringwin_native_book_pair_abi_version() u32 {
    return 1;
}

export fn ringwin_native_book_pair_create(config: *const abi.Config, state: *abi.State) i32 {
    state.* = .encode(pair.create(config.decode()) catch return -1);
    return 0;
}

export fn ringwin_native_book_pair_on_book(config: *const abi.Config, state: *abi.State, prices: *const [2]abi.Price, sequence: *u64) i32 {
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
