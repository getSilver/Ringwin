//! A native StrategyInstance runs in its own process. Only observations
//! and bounded replies cross the pipes. The child has no Writer handle.
const std = @import("std");
const abi = @import("native_book_pair_abi.zig");
const native = @import("native_instance.zig");
const trading = @import("../trading/trading_shard.zig");
const durable = @import("../persistence/durable_store.zig");
const market = @import("../model/canonical_event.zig");
const gateway = @import("strategy_host_gateway.zig");
const Session = @import("strategy_host_ipc.zig").Session;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Observation = extern struct {
    first: u64,
    last: u64,
    observe: u64,
    prices: [2]abi.Price,
};
const Reply = extern struct { cursor: u64, candidate_sequence: u64, state: abi.State };
const Startup = enum(u8) { ready, library_unavailable, library_mismatch, abi_mismatch, initialization_failed };

const Delivery = struct {
    cursor: u64,
    prices: [2]?market.InstrumentPrice = @splat(null),
    times: ?market.Times = null,
    published_ns: i96 = 0,
};
const Completion = struct { delivery: Delivery, sequence: u64, state: abi.State };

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
    session: Session,
    release: u64 = 0,
    schema: u32 = 0,
    predecessor: ?u128 = null,
    cutover_draining: bool = false,
    cutover_barrier: ?u64 = null,
    restoring_binding: bool = false,
    activation: ?gateway.AppliedActivation = null,
    backlog_full: bool = false,
    input_storage: [128]Delivery = undefined,
    output_storage: [1]Completion = undefined,
    input: std.Io.Queue(Delivery) = undefined,
    output: std.Io.Queue(Completion) = undefined,
    thread: std.Thread = undefined,
    child: ?std.process.Child = null,
    pid: ?std.process.Child.Id = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    phase: std.atomic.Value(Phase) = .init(.Recovering),
    failure: anyerror = undefined,
    cursor: u64 = 0,
    queued_cursor: u64 = 0,
    state: abi.State = .{ .next_intent_sequence = 1, .inside_limits = 0 },
    observations: u64 = 0,
    suppressed_candidates: u64 = 0,

    pub const Phase = enum(u8) {
        Recovering,
        Ready,
        Stopping,
        Stopped,

        fn failed(phase: Phase) bool {
            return phase == .Stopping or phase == .Stopped;
        }
    };

    pub fn start(process: *Process) !void {
        process.input = .init(&process.input_storage);
        process.output = .init(&process.output_storage);
        process.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, run, .{process});
    }

    pub fn close(process: *Process) void {
        process.cancel();
        process.thread.join();
        process.gpa.free(process.library_path);
        process.gpa.destroy(process);
    }

    pub fn cancel(process: *Process) void {
        process.cancelled.store(true, .release);
        process.output.close(process.io);
    }

    fn run(process: *Process) void {
        process.runThrough() catch |err| {
            process.failure = err;
        };
        process.phase.store(.Stopping, .release);
        if (process.child) |*child| {
            // Child.kill sends SIGTERM and waits, even if the strategy is stopped.
            std.posix.kill(child.id.?, .KILL) catch {};
            child.kill(process.io);
        }
        process.phase.store(.Stopped, .release);
    }

    fn runThrough(process: *Process) !void {
        try process.rebuildThrough();
        var cursor = process.cursor;
        var next_sequence = process.state.next_intent_sequence;
        process.pid = process.child.?.id;
        process.phase.store(.Ready, .release);
        while (!process.cancelled.load(.acquire)) {
            var deliveries: [1]Delivery = undefined;
            if (try process.input.get(process.io, &deliveries, 0) == 0) {
                var poll = [_]std.posix.pollfd{.{ .fd = process.child.?.stdout.?.handle, .events = std.os.linux.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&poll, 5) != 0)
                    return if (poll[0].revents & std.os.linux.POLL.IN != 0) error.InvalidNativeReply else error.NativeStrategyProcessExited;
                continue;
            }
            const delivery = deliveries[0];
            const reply = try process.exchange(cursor, delivery.cursor, delivery.times != null, delivery.prices, next_sequence);
            next_sequence = reply.state.next_intent_sequence;
            cursor = delivery.cursor;
            try process.output.putOne(process.io, .{ .delivery = delivery, .sequence = reply.candidate_sequence, .state = reply.state });
        }
        return error.NativeStrategyCancelled;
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
        // A child can exit between deliveries. Keep EPIPE local to this worker.
        var signals = std.posix.sigemptyset();
        std.posix.sigaddset(&signals, .PIPE);
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &signals, null);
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
        const observed = process.observes(input);
        const last = shard.authoritativeBarrier();
        if (!observed and last != process.barrier) return;
        const prices = if (observed) native.BookPair.bookPrices(process.instance.config, shard) else [2]?market.InstrumentPrice{ null, null };
        const reply = try process.exchange(process.cursor, last, observed, prices, process.state.next_intent_sequence);
        process.state = reply.state;
        process.cursor = last;
        process.observations += @intFromBool(observed);
        process.suppressed_candidates += @intFromBool(reply.candidate_sequence != 0);
    }

    fn exchange(process: *Process, previous: u64, last: u64, observed: bool, prices: [2]?market.InstrumentPrice, next_sequence: u64) !Reply {
        try process.send(Observation{
            .first = previous + 1,
            .last = last,
            .observe = @intFromBool(observed),
            .prices = .{ .encode(prices[0]), .encode(prices[1]) },
        });
        var reply: Reply = undefined;
        try process.receive(std.mem.asBytes(&reply));
        if (reply.cursor != last or reply.state.inside_limits > 1) return error.InvalidNativeReply;
        var expected_next = next_sequence;
        if (reply.candidate_sequence != 0) {
            if (!observed or reply.candidate_sequence != next_sequence or prices[0] == null or prices[1] == null)
                return error.InvalidNativeReply;
            expected_next = try std.math.add(u64, next_sequence, 2);
        }
        if (reply.state.next_intent_sequence != expected_next) return error.InvalidNativeReply;
        return reply;
    }

    fn observes(process: *const Process, input: trading.CanonicalEvent) bool {
        const instrument = native.bookInstrument(input) orelse return false;
        return instrument == process.instance.config.buy.instrument or instrument == process.instance.config.sell.instrument;
    }

    pub fn observe(process: *Process, shard: *const trading.TradingShard, input: *const trading.CanonicalEvent) void {
        if (!process.observes(input.*)) return;
        const times: market.Times = if (input.* == .venue) input.venue.envelope.times else .{};
        process.enqueue(.{
            .cursor = shard.authoritativeBarrier(),
            .prices = native.BookPair.bookPrices(process.instance.config, shard),
            .times = times,
            .published_ns = std.Io.Clock.awake.now(process.io).nanoseconds,
        });
    }

    pub fn enqueue(process: *Process, delivery: Delivery) void {
        if (process.failed() or delivery.cursor <= process.queued_cursor) return;
        const count = process.input.put(process.io, &.{delivery}, 0) catch unreachable;
        if (count == 0) {
            process.backlog_full = true;
            process.cancelled.store(true, .release);
            process.output.close(process.io);
        } else process.queued_cursor = delivery.cursor;
    }

    pub fn take(process: *Process) ?Completion {
        var completed: [1]Completion = undefined;
        if ((process.output.get(process.io, &completed, 0) catch 0) == 0) return null;
        const result = completed[0];
        process.cursor = result.delivery.cursor;
        process.state = result.state;
        process.observations += @intFromBool(result.delivery.times != null);
        return result;
    }

    fn send(process: *Process, value: anytype) !void {
        if (process.cancelled.load(.acquire)) return error.NativeRebuildCancelled;
        process.child.?.stdin.?.writeStreamingAll(process.io, std.mem.asBytes(&value)) catch |err| switch (err) {
            error.BrokenPipe => return error.NativeStrategyProcessExited,
            else => return err,
        };
    }

    fn receive(process: *Process, bytes: []u8) !void {
        const deadline = std.Io.Clock.awake.now(process.io).nanoseconds + 30 * std.time.ns_per_s;
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (process.cancelled.load(.acquire)) return error.NativeRebuildCancelled;
            const fd = process.child.?.stdout.?.handle;
            var poll = [_]std.posix.pollfd{.{ .fd = fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
            const ready = try std.posix.poll(&poll, 25);
            if (std.Io.Clock.awake.now(process.io).nanoseconds >= deadline) return error.NativeStrategyResponseTimeout;
            if (ready == 0) continue;
            const n = try std.posix.read(fd, bytes[offset..]);
            if (n == 0) return error.NativeStrategyProcessExited;
            offset += n;
        }
    }

    pub fn status(process: *const Process) Phase {
        return process.phase.load(.acquire);
    }

    pub fn failed(process: *const Process) bool {
        return process.cancelled.load(.acquire) or process.status().failed();
    }

    fn stateDigest(process: *const Process) [64]u8 {
        var hash = Sha256.init(.{});
        hash.update(&process.package_digest);
        var encoded: [24]u8 = undefined;
        std.mem.writeInt(u64, encoded[0..8], process.config_version, .little);
        std.mem.writeInt(u64, encoded[8..16], process.state.next_intent_sequence, .little);
        std.mem.writeInt(u64, encoded[16..24], process.state.inside_limits, .little);
        hash.update(&encoded);
        return std.fmt.bytesToHex(hash.finalResult(), .lower);
    }

    pub fn view(process: *const Process, gpa: std.mem.Allocator, shard: *const trading.TradingShard) ![]u8 {
        const phase = process.status();
        const failed_process = process.failed();
        const activation = if (failed_process) null else process.activation;
        const authorized = phase == .Ready and activation != null and
            process.cursor >= activation.?.fact_sequence and shard.operational_state.effectiveTradingAuthority();
        return std.json.Stringify.valueAlloc(gpa, .{
            .status = if (failed_process) "Stopped" else if (authorized) "Trading" else if (activation != null) "Activating" else if (process.cursor < (process.cutover_barrier orelse 0)) "Recovering" else @tagName(phase),
            .reason = if (process.backlog_full) "NativeObservationBacklogFull" else if (phase.failed()) @errorName(process.failure) else "",
            .cursor = if (phase != .Recovering and process.cursor >= process.barrier) process.cursor else 0,
            .barrier = process.barrier,
            .cutover_draining = process.cutover_draining,
            .cutover_barrier = process.cutover_barrier,
            .session = process.session,
            .recovery_incomplete = phase.failed() and process.restoring_binding and process.cursor < process.barrier,
            .state_digest = if (!failed_process and phase == .Ready) process.stateDigest() else null,
            .next_intent_sequence = if (!failed_process and phase == .Ready) process.state.next_intent_sequence else null,
            .activation_barrier = if (activation) |fact| fact.authorization.activation_barrier else null,
            .activation_fact_sequence = if (activation) |fact| fact.fact_sequence else null,
            .activation_identity = if (activation) |fact| fact.authorization.activation_identity else null,
            .operational_version = shard.operational_state.version,
            .observations = if (phase == .Ready) process.observations else 0,
            .suppressed_candidates = if (phase == .Ready) process.suppressed_candidates else 0,
            .pid = if (phase == .Ready) process.pid else null,
            .trading_authorized = authorized,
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
        try output.writeStreamingAll(init.io, std.mem.asBytes(&Reply{ .cursor = cursor, .candidate_sequence = candidate, .state = state }));
    }
}
