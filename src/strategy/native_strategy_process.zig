//! A native StrategyInstance rebuilds in its own process. Only observations
//! and bounded replies cross the pipes. The child has no Writer handle.
const std = @import("std");
const abi = @import("native_book_pair_abi.zig");
const native = @import("native_instance.zig");
const trading = @import("../trading/trading_shard.zig");
const durable = @import("../persistence/durable_store.zig");
const market = @import("../model/canonical_event.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

const Observation = extern struct {
    first: u64,
    last: u64,
    observe: u64,
    prices: [2]abi.Price,
};
const Reply = extern struct { cursor: u64, candidate_sequence: u64 };
const Startup = enum(u8) { ready, library_unavailable, library_mismatch, abi_mismatch, initialization_failed };

pub const Process = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    history: durable.LinuxFileAdapter.CommittedReplay,
    instance: native.BookPair,
    portfolio: u128,
    definition: u128,
    config_version: u64,
    package_digest: [64]u8,
    library_digest: [64]u8,
    library_path: []const u8,
    barrier: u64,
    thread: std.Thread = undefined,
    child: ?std.process.Child = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    phase: std.atomic.Value(Phase) = .init(.Recovering),
    failure: anyerror = undefined,
    cursor: u64 = 0,
    observations: u64 = 0,
    suppressed_candidates: u64 = 0,

    const Phase = enum(u8) { Recovering, Ready, Stopped };

    pub fn start(process: *Process) !void {
        process.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, rebuild, .{process});
    }

    pub fn close(process: *Process) void {
        process.cancelled.store(true, .release);
        process.thread.join();
        if (process.child) |*child| child.kill(process.io);
        process.gpa.free(process.library_path);
        process.gpa.destroy(process);
    }

    fn rebuild(process: *Process) void {
        process.rebuildThrough() catch |err| {
            if (process.child) |*child| child.kill(process.io);
            process.child = null;
            process.failure = err;
            process.phase.store(.Stopped, .release);
            return;
        };
        process.phase.store(.Ready, .release);
    }

    fn rebuildThrough(process: *Process) !void {
        var env = std.process.Environ.Map.init(process.gpa);
        defer env.deinit();
        process.child = try std.process.spawn(process.io, .{
            .argv = &.{ "/proc/self/exe", "--native-strategy-process", process.library_path, &process.library_digest },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .environ_map = &env,
        });
        try process.send(abi.Config.encode(process.instance.config));
        var startup: u8 = undefined;
        try process.receive(std.mem.asBytes(&startup));
        switch (std.enums.fromInt(Startup, startup) orelse return error.InvalidNativeReply) {
            .ready => {},
            .library_unavailable => return error.NativeLibraryUnavailable,
            .library_mismatch => return error.NativeLibraryDigestMismatch,
            .abi_mismatch => return error.NativeLibraryAbiMismatch,
            .initialization_failed => return error.NativeLibraryInitializationFailed,
        }
        const replay = try process.gpa.create(native.Replay);
        defer process.gpa.destroy(replay);
        replay.* = .{ .instance = process.instance, .observe = deliver, .context = process };
        process.history.replay(process.io, process.gpa, .{ .ptr = replay, .consume_fn = native.Replay.segment }) catch |err| switch (err) {
            error.FileNotFound => return error.NativeRecoveryLogUnavailable,
            else => return err,
        };
        if (process.cursor != process.barrier) return error.NativeRecoveryLogUnavailable;
    }

    fn deliver(context: *anyopaque, shard: *const trading.TradingShard, input: trading.CanonicalEvent) !void {
        const process: *Process = @ptrCast(@alignCast(context));
        if (process.cancelled.load(.acquire)) return error.NativeRebuildCancelled;
        const config = process.instance.config;
        const observed = if (native.bookInstrument(input)) |instrument|
            instrument == config.buy.instrument or instrument == config.sell.instrument
        else
            false;
        const last = shard.authoritativeBarrier();
        if (!observed and last != process.barrier) return;
        const prices = if (observed) native.BookPair.bookPrices(config, shard) else [2]?market.InstrumentPrice{ null, null };
        try process.send(Observation{
            .first = process.cursor + 1,
            .last = last,
            .observe = @intFromBool(observed),
            .prices = .{ .encode(prices[0]), .encode(prices[1]) },
        });
        var reply: Reply = undefined;
        try process.receive(std.mem.asBytes(&reply));
        if (reply.cursor != last) return error.InvalidNativeReply;
        process.cursor = last;
        process.observations += @intFromBool(observed);
        process.suppressed_candidates += @intFromBool(reply.candidate_sequence != 0);
    }

    fn send(process: *Process, value: anytype) !void {
        if (process.cancelled.load(.acquire)) return error.NativeRebuildCancelled;
        try process.child.?.stdin.?.writeStreamingAll(process.io, std.mem.asBytes(&value));
    }

    fn receive(process: *Process, bytes: []u8) !void {
        const deadline = std.Io.Clock.awake.now(process.io).nanoseconds + 30 * std.time.ns_per_s;
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (process.cancelled.load(.acquire)) return error.NativeRebuildCancelled;
            if (std.Io.Clock.awake.now(process.io).nanoseconds >= deadline) return error.NativeRebuildTimeout;
            const fd = process.child.?.stdout.?.handle;
            var poll = [_]std.posix.pollfd{.{ .fd = fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&poll, 25) == 0) continue;
            const n = try std.posix.read(fd, bytes[offset..]);
            if (n == 0) return error.NativeStrategyProcessExited;
            offset += n;
        }
    }

    pub fn status(process: *Process) !Phase {
        const phase = process.phase.load(.acquire);
        if (phase != .Ready) return phase;
        var poll = [_]std.posix.pollfd{.{ .fd = process.child.?.stdout.?.handle, .events = 0, .revents = 0 }};
        if (try std.posix.poll(&poll, 0) != 0) {
            process.child.?.kill(process.io);
            process.child = null;
            process.failure = error.NativeStrategyProcessExited;
            process.phase.store(.Stopped, .release);
            return .Stopped;
        }
        return .Ready;
    }

    pub fn view(process: *Process, gpa: std.mem.Allocator) ![]u8 {
        const phase = try process.status();
        return std.json.Stringify.valueAlloc(gpa, .{
            .status = @tagName(phase),
            .reason = if (phase == .Stopped) @errorName(process.failure) else "",
            .cursor = if (phase != .Recovering and process.cursor == process.barrier) process.cursor else 0,
            .barrier = process.barrier,
            .observations = if (phase == .Ready) process.observations else 0,
            .suppressed_candidates = if (phase == .Ready) process.suppressed_candidates else 0,
            .pid = if (phase == .Ready) process.child.?.id else null,
            .trading_authorized = false,
        }, .{ .emit_nonportable_numbers_as_strings = true });
    }
};

fn openVerified(init: std.process.Init, path: []const u8, digest: []const u8) !std.DynLib {
    var expected: [Sha256.digest_length]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, digest);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(64 * 1024 * 1024));
    defer init.gpa.free(bytes);
    var actual: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &actual, .{});
    if (!std.mem.eql(u8, &actual, &expected)) return error.NativeLibraryDigestMismatch;

    // Load the verified copy, even if the installed path changes after hashing.
    var nonce: [16]u8 = undefined;
    try std.Io.randomSecure(init.io, &nonce);
    var name: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&name, "/tmp/ringwin-native-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    try std.Io.Dir.createDirAbsolute(init.io, dir, @enumFromInt(0o700));
    defer std.Io.Dir.deleteDirAbsolute(init.io, dir) catch {};
    var file_name: [80]u8 = undefined;
    const file = try std.fmt.bufPrint(&file_name, "{s}/strategy.so", .{dir});
    defer std.Io.Dir.deleteFileAbsolute(init.io, file) catch {};
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = file, .data = bytes, .flags = .{ .exclusive = true, .permissions = @enumFromInt(0o500) } });
    return std.DynLib.open(file) catch error.NativeLibraryAbiMismatch;
}

pub fn runChild(init: std.process.Init, path: []const u8, digest: []const u8) !void {
    const output = std.Io.File.stdout();
    var storage: [256]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(init.io, &storage);
    var config: abi.Config = undefined;
    try reader.interface.readSliceAll(std.mem.asBytes(&config));

    var library = openVerified(init, path, digest) catch |err| {
        const startup: Startup = switch (err) {
            error.NativeLibraryDigestMismatch => .library_mismatch,
            error.NativeLibraryAbiMismatch => .abi_mismatch,
            else => .library_unavailable,
        };
        try output.writeStreamingAll(init.io, &.{@intFromEnum(startup)});
        return;
    };
    defer library.close();
    const version = library.lookup(*const fn () callconv(.c) u32, "ringwin_native_book_pair_abi_version");
    const create = library.lookup(*const fn (*const abi.Config, *abi.State) callconv(.c) i32, "ringwin_native_book_pair_create");
    const on_book = library.lookup(*const fn (*const abi.Config, *abi.State, *const [2]abi.Price, *u64) callconv(.c) i32, "ringwin_native_book_pair_on_book");
    if (version == null or version.?() != 1 or create == null or on_book == null) {
        try output.writeStreamingAll(init.io, &.{@intFromEnum(Startup.abi_mismatch)});
        return;
    }
    var state: abi.State = undefined;
    if (create.?(&config, &state) != 0) {
        try output.writeStreamingAll(init.io, &.{@intFromEnum(Startup.initialization_failed)});
        return;
    }
    try output.writeStreamingAll(init.io, &.{@intFromEnum(Startup.ready)});
    var cursor: u64 = 0;
    while (true) {
        var observation: Observation = undefined;
        reader.interface.readSliceAll(std.mem.asBytes(&observation)) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (observation.first != cursor + 1 or observation.last < observation.first) return error.NativeObservationGap;
        var candidate: u64 = 0;
        if (observation.observe != 0 and on_book.?(&config, &state, &observation.prices, &candidate) != 0)
            return error.NativeLibraryObservationFailed;
        cursor = observation.last;
        try output.writeStreamingAll(init.io, std.mem.asBytes(&Reply{ .cursor = cursor, .candidate_sequence = candidate }));
    }
}
