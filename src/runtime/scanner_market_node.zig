//! Read-only public feed worker. Bounded private pipes; no execution adapter.
const std = @import("std");
const builtin = @import("builtin");
const durable = @import("../persistence/durable_store.zig");
const raw_ingress = @import("../persistence/raw_ingress.zig");
const capture = @import("../persistence/public_market_capture.zig");
const c = @import("../model/canonical_event.zig");
const market = @import("../market/market_feed_adapter.zig");
const okx = @import("../adapters/okx/okx_market_feed.zig");
const protocol = @import("../adapters/okx/okx_public_market.zig");
const hl = @import("../adapters/hyperliquid/hyperliquid_market_feed.zig");
const projection = @import("../market/market_projection.zig");
const depth = @import("../market/depth_snapshot.zig");
const codec = @import("../persistence/canonical_event_codec.zig");

const Configuration = struct {
    schema: u16,
    session: u64,
    discovery: bool = false,
    discovery_product: ?enum { spot, linear } = null,
    requested_environment: ?market.Environment = null,
    venue: u64,
    environment: market.Environment,
    instrument: u128,
    rules_version: u64,
    okx_binding: ?protocol.Binding = null,
    okx_specification: ?protocol.CatalogueItem = null,
    tick: []const u8,
    lot: []const u8,
    minimum_size: ?[]const u8 = null,
    contract_value: ?[]const u8 = null,
    binding: ?hl.Binding = null,
    raw_budget_bytes: u64 = 4 * 1024 * 1024,
    export_canonical: bool = false,
};
const Request = struct {
    schema: u16,
    session: u64,
    sequence: u64,
    operation: enum { discover, metadata, subscribe, book, context, disconnected, expired, audit },
    epoch: u64,
    monotonic_ns: u64,
    utc_ns: u64,
    payload: []const u8,
};
const Raw = struct {
    sink: capture.Sink,
    allocator: std.mem.Allocator,
    configuration: Configuration,
    fn append(self: *Raw, header: anytype, bytes: []const u8) !u64 {
        const metadata = try std.json.Stringify.valueAlloc(self.allocator, .{ .configuration = self.configuration, .record = header }, .{});
        defer self.allocator.free(metadata);
        return self.sink.append(self.allocator, metadata, .{
            .source_session = self.configuration.session,
            .receive_time_utc_ns = header.times.receive_time_utc_ns,
            .monotonic_time_ns = header.times.monotonic_time_ns,
            .wall_time_utc_ns = header.times.wall_time_utc_ns,
            .byte_len = @intCast(bytes.len),
            .sha256 = header.sha256,
        }, bytes);
    }
    fn ok(ptr: *anyopaque, header: protocol.RawIngressRecord, bytes: []const u8) protocol.RawSinkError!u64 {
        const self: *Raw = @ptrCast(@alignCast(ptr));
        const metadata = std.json.Stringify.valueAlloc(self.allocator, .{ .configuration = self.configuration, .record = header }, .{}) catch return error.Unavailable;
        defer self.allocator.free(metadata);
        return self.sink.append(self.allocator, metadata, header, bytes);
    }
    fn hyper(ptr: *anyopaque, header: hl.RawRecord, bytes: []const u8) hl.RawError!u64 {
        const self: *Raw = @ptrCast(@alignCast(ptr));
        return self.append(header, bytes) catch return error.Unavailable;
    }
};

fn validateMetadata(cfg: Configuration, allocator: std.mem.Allocator, payload: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidMetadata;
    const data = root.object.get("data") orelse return error.InvalidMetadata;
    if (data != .array or data.array.items.len != 1) return error.InvalidMetadata;
    const item = try protocol.catalogueItem(data.array.items[0]);
    if (cfg.okx_specification) |expected| {
        const observed_bytes = try std.json.Stringify.valueAlloc(allocator, item, .{});
        defer allocator.free(observed_bytes);
        const expected_bytes = try std.json.Stringify.valueAlloc(allocator, expected, .{});
        defer allocator.free(expected_bytes);
        if (!std.mem.eql(u8, observed_bytes, expected_bytes)) return error.InstrumentRulesMismatch;
    }
    const binding = cfg.okx_binding.?;
    if (!std.mem.eql(u8, item.symbol, binding.symbol) or !std.mem.eql(u8, @tagName(item.product), @tagName(binding.product)) or
        !std.mem.eql(u8, item.base, binding.base) or !std.mem.eql(u8, item.quote, binding.quote) or
        (cfg.minimum_size != null and !std.mem.eql(u8, item.minimum_size, cfg.minimum_size.?))) return error.InstrumentRulesMismatch;
}

fn isOkxIncrementalSubscription(allocator: std.mem.Allocator, payload: []const u8, symbol: []const u8) bool {
    const Ack = struct { event: []const u8, arg: struct { channel: []const u8, instId: []const u8 } };
    const ack = std.json.parseFromSlice(Ack, allocator, payload, .{ .ignore_unknown_fields = true }) catch return false;
    defer ack.deinit();
    return std.mem.eql(u8, ack.value.event, "subscribe") and
        std.mem.eql(u8, ack.value.arg.channel, "books") and
        std.mem.eql(u8, ack.value.arg.instId, symbol);
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    const raw_path = args.next() orelse return error.RawPathRequired;
    if (args.next()) |session| {
        const stream = try std.fmt.parseInt(u64, session, 10);
        const target = if (args.next()) |seq| try std.fmt.parseInt(u64, seq, 10) else null;
        return replayCapture(init, raw_path, stream, target);
    }
    const storage = try init.gpa.alloc(u8, 5 * 1024 * 1024 + 4);
    defer init.gpa.free(storage);
    var input = std.Io.File.stdin().reader(init.io, storage);
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    return serveCapture(init, raw_path, &input.interface, &output.interface, false);
}

pub fn serveCapture(init: std.process.Init, raw_root: []const u8, input: *std.Io.Reader, output: *std.Io.Writer, formal: bool) !void {
    const config_len = try input.takeInt(u32, .little);
    if (config_len == 0 or config_len > 65536) return error.ConfigurationCapacity;
    const parsed = try std.json.parseFromSlice(Configuration, init.gpa, try input.take(config_len), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const cfg = parsed.value;
    if (cfg.schema != 1 or cfg.session == 0 or cfg.instrument == 0 or cfg.rules_version == 0 or
        (cfg.venue != 1 and cfg.venue != 21) or
        (cfg.venue == 1 and cfg.environment != .production and cfg.environment != .demo) or
        (cfg.venue == 21 and cfg.environment != .production and cfg.environment != .testnet)) return error.InvalidConfiguration;
    if (cfg.raw_budget_bytes < 2048 or cfg.raw_budget_bytes > 4 * 1024 * 1024) return error.InvalidRawBudget;
    var path_storage: [std.fs.max_path_bytes]u8 = undefined;
    const raw_path = if (formal) path: {
        if (cfg.discovery or cfg.environment != .production or cfg.requested_environment != null and cfg.requested_environment != .production)
            return error.InvalidConfiguration;
        const path = try std.fmt.bufPrint(&path_storage, "{s}/{d}", .{ raw_root, cfg.session });
        try std.Io.Dir.cwd().createDir(init.io, path, .default_dir);
        break :path path;
    } else raw_root;
    const store = try init.gpa.create(durable.LinuxFileAdapter);
    defer init.gpa.destroy(store);
    store.* = .{ .dir = undefined };
    if (builtin.os.tag == .windows) try store.initWindowsVerification(init.io, raw_path) else try store.initLinux(init.io, raw_path);
    defer store.close(init.io);
    var raw: Raw = .{ .allocator = init.gpa, .configuration = cfg, .sink = .{ .durable_sink = try raw_ingress.DurableSink.init(store.interface(), init.io, .{ .domain = .raw_ingress, .id = cfg.session }), .budget = cfg.raw_budget_bytes, .max_bytes = if (cfg.discovery) 4 * 1024 * 1024 else if (cfg.venue == 21) hl.max_frame_bytes else 120 * 1024 } };
    var ofeed = okx.OkxMarketFeed.init(.{ .ptr = &raw, .append_fn = Raw.ok });
    var okx_instrument: protocol.FeedInstrument = undefined;
    if (cfg.venue == 1 and !cfg.discovery) {
        const binding = cfg.okx_binding orelse return error.MissingBinding;
        if (binding.instrument != cfg.instrument or cfg.okx_specification == null) return error.InstrumentIdentityMismatch;
        okx_instrument = try ofeed.bind(binding);
        ofeed.decoder.rest_book_instrument = okx_instrument;
    }
    var hfeed: hl.HyperliquidMarketFeed = undefined;
    if (cfg.venue == 21 and !cfg.discovery) {
        const binding = cfg.binding orelse return error.MissingBinding;
        if (binding.instrument != cfg.instrument or binding.rules_version != cfg.rules_version or
            (try (try c.Decimal.parse(cfg.tick)).exactAtoms(binding.price_scale)) != binding.tick_atoms or
            (try (try c.Decimal.parse(cfg.lot)).exactAtoms(binding.quantity_scale)) != binding.lot_atoms) return error.InstrumentRulesMismatch;
        hfeed = hl.HyperliquidMarketFeed.init(binding, .{ .ptr = &raw, .append_fn = Raw.hyper }, 0);
    }
    const adapter = if (cfg.venue == 1) ofeed.adapter() else hfeed.adapter();
    if (!cfg.discovery) try adapter.start(.{ .venue = cfg.venue, .environment = cfg.environment, .subscription_set = cfg.session, .config_version = cfg.rules_version, .session = cfg.session, .output_capacity = 32 });
    var state: projection.Projection = .{};
    var sequence: u64 = 0;
    var last_time: u64 = 0;
    var book_time: u64 = 0;
    try output.writeAll("{\"ready\":true,\"schema\":1}\n");
    try output.flush();
    while (true) {
        const len = input.takeInt(u32, .little) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (len == 0 and formal) return;
        if (len == 0 or len > 5 * 1024 * 1024) return error.RequestCapacity;
        const request = try std.json.parseFromSlice(Request, init.gpa, try input.take(len), .{});
        defer request.deinit();
        const r = request.value;
        if (r.schema != 1 or r.session != cfg.session or r.sequence != sequence + 1 or r.monotonic_ns < last_time) return error.InvalidInputIdentity;
        sequence = r.sequence;
        last_time = r.monotonic_ns;
        if (r.operation == .discover) {
            if (!cfg.discovery or r.payload.len > 4 * 1024 * 1024) return error.DiscoveryCapacity;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(r.payload, &digest, .{});
            _ = Raw.ok(&raw, .{
                .source_session = cfg.session,
                .receive_time_utc_ns = r.utc_ns,
                .monotonic_time_ns = r.monotonic_ns,
                .wall_time_utc_ns = r.utc_ns,
                .byte_len = @intCast(r.payload.len),
                .sha256 = digest,
            }, r.payload) catch |err| {
                try std.json.Stringify.value(.{ .schema = 1, .session = cfg.session, .sequence = sequence, .failure = @errorName(err), .capture_full = raw.sink.full, .capture_failed = raw.sink.failed and !raw.sink.full }, .{}, output);
                try output.writeByte('\n');
                try output.flush();
                continue;
            };
            const document = try std.json.parseFromSlice(std.json.Value, init.gpa, r.payload, .{});
            defer document.deinit();
            const root = document.value;
            if (root != .object) return error.InvalidCatalogue;
            if (cfg.venue == 21) {
                if (r.payload.len > hl.max_frame_bytes) return error.DiscoveryCapacity;
                if (cfg.discovery_product != .linear) return error.CatalogueProductMismatch;
                const universe = root.object.get("universe") orelse return error.InvalidCatalogue;
                if (universe != .array or universe.array.items.len > 4096) return error.DiscoveryCapacity;
                const Item = struct { item: ?hl.PerpetualSpecification, symbol: ?[]const u8, failure: ?[]const u8 };
                var items: std.ArrayList(Item) = .empty;
                defer items.deinit(init.gpa);
                for (universe.array.items, 0..) |value, index| {
                    const item = hl.perpetualSpecification(init.gpa, root, @intCast(index), 0) catch |err| {
                        const symbol = if (value == .object) value.object.get("name") else null;
                        try items.append(init.gpa, .{ .item = null, .symbol = if (symbol != null and symbol.? == .string) symbol.?.string else null, .failure = @errorName(err) });
                        continue;
                    };
                    if (item.coin.len > 32) {
                        try items.append(init.gpa, .{ .item = null, .symbol = item.coin, .failure = "UnsupportedAssetCode" });
                        continue;
                    }
                    try items.append(init.gpa, .{ .item = item, .symbol = item.coin, .failure = null });
                }
                try std.json.Stringify.value(.{ .schema = 1, .session = cfg.session, .sequence = sequence, .items = items.items, .raw_sequence = raw.sink.durable_sink.next_sequence - 1, .raw_sha256 = std.fmt.bytesToHex(digest, .lower) }, .{}, output);
                try output.writeByte('\n');
                try output.flush();
                continue;
            }
            const code = root.object.get("code") orelse return error.InvalidCatalogue;
            if (code != .string or !std.mem.eql(u8, code.string, "0")) return error.InvalidCatalogue;
            const data = root.object.get("data") orelse return error.InvalidCatalogue;
            if (data != .array or data.array.items.len > 4096) return error.DiscoveryCapacity;
            const Item = struct { item: ?protocol.CatalogueItem, symbol: ?[]const u8, failure: ?[]const u8 };
            var items: std.ArrayList(Item) = .empty;
            defer items.deinit(init.gpa);
            for (data.array.items) |value| {
                const item = protocol.catalogueItem(value) catch |err| {
                    const symbol = if (value == .object) value.object.get("instId") else null;
                    try items.append(init.gpa, .{ .item = null, .symbol = if (symbol != null and symbol.? == .string) symbol.?.string else null, .failure = @errorName(err) });
                    continue;
                };
                if (cfg.discovery_product) |product| {
                    if (!std.mem.eql(u8, @tagName(product), @tagName(item.product))) return error.CatalogueProductMismatch;
                }
                try items.append(init.gpa, .{ .item = item, .symbol = item.symbol, .failure = null });
            }
            try std.json.Stringify.value(.{ .schema = 1, .session = cfg.session, .sequence = sequence, .items = items.items, .raw_sequence = raw.sink.durable_sink.next_sequence - 1, .raw_sha256 = std.fmt.bytesToHex(digest, .lower) }, .{}, output);
            try output.writeByte('\n');
            try output.flush();
            continue;
        }
        if (r.operation == .audit) {
            var audit: capture.Audit = .{ .allocator = init.gpa };
            try audit.run(store.interface(), init.io, raw.sink.durable_sink.stream);
            try std.json.Stringify.value(.{ .schema = 1, .session = cfg.session, .sequence = sequence, .captures = audit.captures, .records = audit.records, .digest = std.fmt.bytesToHex(audit.last_digest, .lower) }, .{}, output);
            try output.writeByte('\n');
            try output.flush();
            continue;
        }
        if (cfg.discovery or r.payload.len > (if (cfg.venue == 21 and r.operation == .metadata) hl.max_frame_bytes else @as(usize, 120 * 1024))) return error.RequestCapacity;
        const times: hl.Times = .{ .receive_time_utc_ns = r.utc_ns, .wall_time_utc_ns = r.utc_ns, .monotonic_time_ns = r.monotonic_ns };
        var failure: ?[]const u8 = null;
        if (cfg.venue == 1) {
            const t: protocol.Times = .{ .receive_time_utc_ns = r.utc_ns, .wall_time_utc_ns = r.utc_ns, .monotonic_time_ns = r.monotonic_ns };
            if (r.operation == .subscribe or r.operation == .disconnected or r.operation == .expired) {
                ofeed.beginSubscription(okx_instrument, t, r.payload) catch |err| {
                    failure = @errorName(err);
                };
                if (failure == null and r.operation == .subscribe and
                    isOkxIncrementalSubscription(init.gpa, r.payload, cfg.okx_binding.?.symbol))
                {
                    state.beginBookSubscription(cfg.instrument) catch |err| {
                        failure = @errorName(err);
                    };
                    book_time = 0;
                }
            } else {
                ofeed.ingest(init.gpa, t, r.payload) catch |err| {
                    failure = @errorName(err);
                };
                if (ofeed.rejected) failure = "InvalidPublicFrame";
                if (r.operation == .metadata) validateMetadata(cfg, init.gpa, r.payload) catch |err| {
                    failure = @errorName(err);
                };
            }
            if (r.operation == .metadata and failure == null) {
                const rules = ofeed.rules[@intFromEnum(okx_instrument)];
                if (rules) |v| {
                    const tick = try c.Decimal.parse(cfg.tick);
                    const lot = try c.Decimal.parse(cfg.lot);
                    if (v.state != .live) failure = "InstrumentNotLive";
                    if (cfg.contract_value != null) {
                        const expected = if (cfg.contract_value) |text| try c.Decimal.parse(text) else return error.MissingContractValue;
                        if (v.contract_value == null or !std.meta.eql(expected, v.contract_value.?)) failure = "ContractValueMismatch";
                    }
                    if (!std.meta.eql(tick, v.tick_size) or !std.meta.eql(lot, v.lot_size)) failure = "InstrumentRulesMismatch";
                } else failure = "MissingInstrumentRules";
            }
        } else hfeed.ingest(init.gpa, r.epoch, switch (r.operation) {
            .metadata => .metadata,
            .subscribe => .subscribe,
            .book => .book,
            .context => .context,
            .disconnected => .disconnected,
            .expired => .expired,
            .audit, .discover => unreachable,
        }, times, r.payload) catch |err| {
            failure = @errorName(err);
        };
        // Request tags are deliberately mapped by name, not shared enum ordinals.
        const batch = try adapter.tryDrain();
        if (batch) |events| for (events.slice()) |record| {
            if (record.event == .l2_book_snapshot or record.event == .l2_book_delta) {
                const source = record.envelope.times.source_utc_ns;
                if (source == null or source.? > r.utc_ns or r.utc_ns - source.? > 5_000_000_000) {
                    failure = "StaleSourceTime";
                } else book_time = r.monotonic_ns;
            }
            state.apply(record.event) catch |err| {
                if (failure == null) failure = @errorName(err);
            };
            if (record.event == .instrument_definition_observed) state.activateRules(record.event.instrument_definition_observed.instrument, cfg.rules_version) catch |err| {
                failure = @errorName(err);
            };
        };
        if (failure != null) state.invalidateBook(cfg.instrument) catch {};
        var wire: [depth.wire_len]u8 = undefined;
        var hex: [depth.wire_len * 2]u8 = undefined;
        var payload: ?[]const u8 = null;
        var healthy = false;
        if (state.get(cfg.instrument)) |entry| {
            healthy = entry.health == .healthy and failure == null;
            if (entry.last_book) |book| {
                var snapshot = book;
                snapshot.depth.?.visible_at_ns = book_time;
                _ = try depth.encode(&wire, snapshot);
                hex = std.fmt.bytesToHex(wire, .lower);
                payload = &hex;
            }
        }
        var frame_arena = std.heap.ArenaAllocator.init(init.gpa);
        defer frame_arena.deinit();
        var frames: std.ArrayList([]const u8) = .empty;
        if (cfg.export_canonical) {
            if (batch) |events| for (events.slice()) |original| {
                var record = original;
                if (failure != null) {
                    record.event = .{ .market_data_health_changed = .{ .instrument = cfg.instrument, .health = .gap } };
                    record.envelope.event_type = @intFromEnum(c.eventType(record.event));
                }
                var bytes: [codec.max_encoded_len]u8 = undefined;
                const encoded = try codec.encode(&bytes, record);
                const hex_frame = try frame_arena.allocator().alloc(u8, encoded.len * 2);
                for (encoded, 0..) |byte, index| {
                    const digits = "0123456789abcdef";
                    hex_frame[index * 2] = digits[byte >> 4];
                    hex_frame[index * 2 + 1] = digits[byte & 15];
                }
                try frames.append(frame_arena.allocator(), hex_frame);
            };
        }
        try std.json.Stringify.value(.{ .schema = 1, .session = cfg.session, .sequence = sequence, .healthy = healthy, .depth = payload, .failure = failure, .raw_sequence = raw.sink.durable_sink.next_sequence - 1, .raw_sha256 = std.fmt.bytesToHex(raw.sink.digest, .lower), .capture_bytes = raw.sink.written, .capture_full = raw.sink.full, .capture_failed = raw.sink.failed and !raw.sink.full, .canonical_frames = frames.items }, .{}, output);
        try output.writeByte('\n');
        try output.flush();
    }
}

fn replayCapture(init: std.process.Init, path: []const u8, session: u64, target: ?u64) !void {
    const store = try init.gpa.create(durable.LinuxFileAdapter);
    defer init.gpa.destroy(store);
    store.* = .{ .dir = try std.Io.Dir.openDirAbsolute(init.io, path, .{ .iterate = builtin.os.tag == .linux }) };
    defer store.close(init.io);
    var audit: capture.Audit = .{ .allocator = init.gpa, .target = target, .allow_incomplete_tail = target == null };
    defer audit.deinit();
    try audit.run(store.interface(), init.io, .{ .domain = .raw_ingress, .id = session });
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    if (target) |sequence| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(audit.payload.items, &digest, .{});
        try std.json.Stringify.value(.{
            .raw_sequence = sequence,
            .raw_sha256 = std.fmt.bytesToHex(digest, .lower),
            .metadata = audit.metadata.items,
            .payload = audit.payload.items,
            .visible_at_ns = audit.monotonic_ns,
            .utc_ns = audit.utc_ns,
        }, .{}, &output.interface);
    } else try std.json.Stringify.value(.{ .captures = audit.captures, .records = audit.records, .incomplete_tail = audit.remaining != 0 }, .{}, &output.interface);
    try output.interface.flush();
}

test {
    _ = okx;
    _ = hl;
    _ = projection;
    _ = market;
    _ = capture;
}
