const std = @import("std");

const Sample = struct {
    stage: []const u8,
    start: i96,
    end: i96,
    value: u64,
};

const Trace = struct {
    samples: [512]Sample = undefined,
    len: usize = 0,
    dropped: usize = 0,
};

threadlocal var trace: ?*Trace = null;

pub fn begin(init: std.process.Init) void {
    if (std.mem.eql(u8, init.environ_map.get("RINGWIN_HOT_PATH_BASELINE") orelse "", "1")) {
        trace = init.gpa.create(Trace) catch return;
        trace.?.* = .{};
    }
}

pub fn stamp(io: std.Io) ?i96 {
    return if (trace != null) std.Io.Clock.awake.now(io).nanoseconds else null;
}

pub fn record(io: std.Io, stage: []const u8, start: ?i96, value: u64) void {
    const from = start orelse return;
    const active = trace.?;
    if (active.len == active.samples.len) {
        active.dropped += 1;
        return;
    }
    active.samples[active.len] = .{ .stage = stage, .start = from, .end = std.Io.Clock.awake.now(io).nanoseconds, .value = value };
    active.len += 1;
}

pub fn finish(init: std.process.Init) void {
    const active = trace orelse return;
    defer init.gpa.destroy(active);
    trace = null;
    for (active.samples[0..active.len]) |sample| {
        std.debug.print("hot_path {s} {d} {d} {d}\n", .{ sample.stage, sample.start, sample.end, sample.value });
    }
    std.debug.print("hot_path_dropped {d}\n", .{active.dropped});
}
