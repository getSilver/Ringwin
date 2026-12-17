//! Typed in-node execution of the static entrypoints.
const std = @import("std");
const builtin = @import("builtin");
const registry = @import("native_registry.zig");
const contract = @import("native_definition.zig");
const pair = @import("native_book_pair.zig");
const gateway = @import("strategy_host_gateway.zig");
const canonical = @import("../model/canonical_event.zig");
const observer = @import("native_observer.zig");
const trading = @import("../trading/trading_shard.zig");

pub fn bookInstrument(input: trading.CanonicalEvent) ?u128 {
    return switch (input) {
        .core => |core| switch (core.payload) {
            .instrument_rules_activated => |rules| rules.instrument_identity,
            else => null,
        },
        .venue => |venue| switch (venue.event) {
            .l2_book_snapshot => |book| book.instrument,
            .l2_book_delta => |delta| delta.instrument,
            .market_data_health_changed => |health| health.instrument,
            else => null,
        },
    };
}

pub const Build = struct {
    format_version: u32,
    runtime: []const u8,
    zig_version: []const u8,
    target: []const u8,
    optimize: []const u8,
    binary_path: []const u8,
    definitions: []const contract.Definition,
};

pub fn verifyBuild(gpa: std.mem.Allocator, bytes: []const u8) !void {
    const parsed = try std.json.parseFromSlice(Build, gpa, bytes, .{});
    defer parsed.deinit();
    const build = parsed.value;
    const target = try builtin.target.zigTriple(gpa);
    defer gpa.free(target);
    if (build.format_version != 1 or !std.mem.eql(u8, build.runtime, "native_static") or
        !std.mem.eql(u8, build.zig_version, builtin.zig_version_string) or
        !std.mem.eql(u8, build.target, target) or !std.mem.eql(u8, build.optimize, @tagName(builtin.mode)) or
        !std.mem.eql(u8, build.binary_path, if (builtin.os.tag == .windows) "bin/ringwin.exe" else "bin/ringwin") or
        build.definitions.len != registry.registrations.len) return error.NativeBuildMismatch;
    inline for (registry.registrations, 0..) |registration, index| {
        const actual = try std.json.Stringify.valueAlloc(gpa, registration.definition, .{});
        defer gpa.free(actual);
        const expected = try std.json.Stringify.valueAlloc(gpa, build.definitions[index], .{});
        defer gpa.free(expected);
        if (!std.mem.eql(u8, actual, expected)) return error.NativeBuildMismatch;
    }
}

pub const Observer = struct {
    definition: u128,
    config: observer.Config,
    state: observer.State,
    cursor: u64 = 0,

    pub fn create(gpa: std.mem.Allocator, definition: u128, config_json: []const u8) !Observer {
        @setEvalBranchQuota(10_000);
        inline for (registry.registrations) |registration| {
            if (definition == comptime (contract.identity(registration.definition.definition_identity) catch unreachable)) {
                if (comptime registration.implementation == observer) {
                    const config = try std.json.parseFromSlice(observer.Config, gpa, config_json, .{});
                    defer config.deinit();
                    const state = try observer.create(config.value);
                    try observer.validate(config.value, state);
                    return .{ .definition = definition, .config = config.value, .state = state };
                }
            }
        }
        return error.NativeDefinitionNotRegistered;
    }

    pub fn catchUp(self: *Observer, journal: *const trading.journal.Journal, barrier: u64) !void {
        var candidate = self.*;
        var reader = try trading.journal.Reader.init(journal.bytes());
        // Without a supported native checkpoint, a complete journal is required.
        if (reader.next_sequence != 1) return error.NativeRecoveryLogUnavailable;
        while (true) switch (try reader.next()) {
            .record => |record| {
                if (record.sequence <= candidate.cursor or record.sequence > barrier or
                    record.flags & trading.journal.input_flag == 0 or record.flags >> 8 != 0) continue;
                const input = try trading.decodeStableInput(record);
                if (input == .venue and input.venue.event == .reference_price) {
                    const price = input.venue.event.reference_price;
                    if (price.instrument == candidate.config.instrument)
                        try observer.onReferencePrice(candidate.config, &candidate.state, record.sequence, price);
                }
            },
            .end => |status| {
                if ((status != .clean and reader.offset != journal.bytes().len) or reader.last_sequence < barrier) return error.NativeRecoveryLogUnavailable;
                break;
            },
        };
        try observer.validate(candidate.config, candidate.state);
        candidate.cursor = barrier;
        self.* = candidate;
    }
};

pub const BookPair = struct {
    strategy: u128,
    config: pair.Config,
    accounts: [2]u128,
    state: pair.State,
    cursor: u64 = 0,
    activation: u128 = 0,

    pub fn advance(self: *BookPair, shard: *const trading.TradingShard, input: trading.CanonicalEvent) !?pair.Signal {
        self.cursor = shard.authoritativeBarrier();
        if (input != .venue) return null;
        const instrument = switch (input.venue.event) {
            .l2_book_snapshot => |book| book.instrument,
            .l2_book_delta => |delta| delta.instrument,
            else => return null,
        };
        if (instrument != self.config.buy.instrument and instrument != self.config.sell.instrument) return null;
        return pair.onBook(self.config, &self.state, bookPrices(self.config, shard));
    }

    pub fn bookPrices(config: pair.Config, shard: *const trading.TradingShard) [2]?canonical.InstrumentPrice {
        var prices: [2]?canonical.InstrumentPrice = .{ null, null };
        for ([_]pair.Leg{ config.buy, config.sell }, 0..) |leg, index| {
            const projection = shard.canonical_market.get(leg.instrument) orelse continue;
            if (projection.health != .healthy) continue;
            const book = projection.last_book orelse continue;
            prices[index] = if (index == 0) book.best_ask else book.best_bid;
        }
        return prices;
    }

    pub fn candidate(self: BookPair, shard: *const trading.TradingShard, signal: pair.Signal) !?trading.CorePayload {
        const authority = shard.strategyAuthority(self.strategy);
        if (self.activation == 0 or self.activation != authority.host_activation_identity or
            !authority.strategy_active or !shard.operational_state.effectiveTradingAuthority() or
            shard.recovery_admission_pending or !shard.pairTradingScopeBound(self.strategy) or
            self.cursor <= authority.host_activation_fact_sequence) return null;
        var orders: [2]gateway.OutputOrder = undefined;
        for ([_]pair.Leg{ self.config.buy, self.config.sell }, self.accounts, signal.prices, &orders, 0..) |leg, account, price, *order, index| {
            const entry = shard.pairInstrument(account, leg.instrument) orelse return null;
            if (entry.rules.version != price.rules_version or !entry.margin_configured) return null;
            const asset = shard.asset_registry.get(entry.rules.settlement_asset) orelse return null;
            const tick: canonical.Decimal = .{ .coefficient = entry.margin.price_tick_atoms, .scale = asset.definition.atomic_scale };
            order.* = .{
                .portfolio_identity = authority.portfolio_identity,
                .exchange_account_identity = account,
                .instrument_identity = leg.instrument,
                .side = if (index == 0) .buy else .sell,
                .time_in_force = .immediate_or_cancel,
                .quantity = leg.quantity_lots,
                .exact_limit_price = .{
                    .ticks = std.math.cast(i64, price.ticks) orelse return error.Overflow,
                    .rules_version = price.rules_version,
                    .tick_coefficient = try tick.exactAtoms(gateway.ExactLimitPrice.tick_scale),
                },
            };
        }
        var group: gateway.GroupCandidate = .{ .len = 0 };
        const frame = try gateway.encodeOutputGroupFrame(&group.bytes, .{
            .schema_registry = @import("../runtime/production_contract.zig").schema_registry_identity,
            .decision_domain = shard.decision_domain_identity,
            .session = authority.host_activation_session,
            .authorization = .{
                .strategy_identity = self.strategy,
                .config_version = authority.strategy_config_version,
                .activation_identity = self.activation,
                .activation_barrier = authority.host_activation_barrier,
            },
        }, 1, self.cursor, signal.sequence, &orders);
        group.len = @intCast(frame.len);
        return .{ .external_intent_group = group };
    }
};

pub const Replay = struct {
    shard: trading.TradingShard = .{},
    scratch: trading.TradingShard = undefined,
    instance: BookPair,
    activation: ?@import("../trading/trading_shard_event.zig").VersionActivationEvent = null,
    observe: ?*const fn (*anyopaque, *const trading.TradingShard, trading.CanonicalEvent) anyerror!void = null,
    context: *anyopaque = undefined,

    pub fn segment(context: *anyopaque, segment_reader: trading.journal.Reader) !void {
        const self: *Replay = @ptrCast(@alignCast(context));
        var reader = segment_reader;
        while (true) {
            const record = switch (try reader.next()) {
                .end => {
                    if (reader.offset != reader.bytes.len) return error.NativeRecoveryLogUnavailable;
                    return;
                },
                .record => |record| record,
            };
            if (record.sequence != self.instance.cursor + 1 or record.flags & 0xff != trading.journal.input_flag)
                return error.NativeRecoveryLogUnavailable;
            const input = try trading.decodeStableInput(record);
            if (try trading.replayFactGroup(&reader, &self.shard, &self.scratch, record, input) != null)
                return error.NativeRecoveryLogUnavailable;
            if (self.observe) |observe| {
                try observe(self.context, &self.shard, input);
                self.instance.cursor = self.shard.authoritativeBarrier();
            } else {
                _ = try self.instance.advance(&self.shard, input);
            }
            if (input == .core) switch (input.core.payload) {
                .version_activation => |activation| self.activation = activation,
                .version_activation_history_verified => |verified| self.activation = verified.activation,
                else => {},
            };
        }
    }
};
