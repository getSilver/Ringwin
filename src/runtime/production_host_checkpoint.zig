//! Committed StrategyHost and Writer snapshots at the same acknowledged cursor.
const std = @import("std");
const durable = @import("../persistence/durable_store.zig");
const codec = @import("../strategy/strategy_host_recovery.zig");
const cycles = @import("production_cycle_projection.zig");
const Owner = @import("decision_writer.zig").Owner;
const TradingShard = @import("../trading/trading_shard.zig").TradingShard;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const content_limit = 8 * 1024 * 1024 + 192;
const header_len = 80;

pub const Scope = struct {
    files: durable.HostCheckpointFiles,
    deployment: u128,
};

pub const Publication = struct {
    files: durable.HostCheckpointFiles,
    binding: [32]u8,
    slot: u1 = 0,

    pub fn init(scope: Scope, request: []const u8, initial_digest: [32]u8) Publication {
        var deployment: [16]u8 = undefined;
        std.mem.writeInt(u128, &deployment, scope.deployment, .little);
        var hash = Sha256.init(.{});
        hash.update(&deployment);
        hash.update(&initial_digest);
        hash.update(request);
        return .{ .files = scope.files, .binding = hash.finalResult() };
    }

    pub fn restore(self: *Publication, init_process: std.process.Init, owner: *const Owner, metadata: *codec.Metadata, shard: *TradingShard, scratch: *TradingShard) !?[]const u8 {
        var selected: ?[]const u8 = null;
        errdefer if (selected) |bytes| init_process.gpa.free(bytes);
        const current = try owner.source();
        for ([_]u1{ 0, 1 }) |slot| {
            const bundle = self.files.read(init_process.io, init_process.gpa, slot, header_len + content_limit + durable.max_snapshot_bytes + 32) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    std.log.warn("strategy_host_checkpoint_read: slot={d} error={s}", .{ slot, @errorName(err) });
                    continue;
                },
            };
            defer init_process.gpa.free(bundle);
            if (bundle.len < header_len + 192 + 32 or !std.mem.eql(u8, bundle[0..8], "RWHSNAP1") or
                !std.mem.eql(u8, bundle[8..40], &self.binding)) continue;
            const end = bundle.len - 32;
            var digest: [32]u8 = undefined;
            Sha256.hash(bundle[0..end], &digest, .{});
            if (!std.mem.eql(u8, bundle[end..], &digest)) continue;
            const size = std.mem.readInt(u64, bundle[72..80], .little);
            if (size < 192 or size > content_limit or size >= end - header_len) continue;
            const content = bundle[header_len..][0..@intCast(size)];
            var expected = metadata.*;
            expected.strategy_cursor = std.mem.readInt(u64, content[96..104], .little);
            expected.next_intent_sequence = std.mem.readInt(u64, content[104..112], .little);
            if (expected.strategy_cursor <= metadata.strategy_cursor or
                expected.strategy_cursor > current.authoritativeBarrier() or
                expected.next_intent_sequence < metadata.next_intent_sequence) continue;
            _ = codec.decodePayloadCheckpoint(content, expected) catch continue;
            const snapshot_barrier = TradingShard.restoreSnapshotInto(scratch, bundle[header_len + @as(usize, @intCast(size)) .. end]) catch continue;
            if (snapshot_barrier != expected.strategy_cursor or
                scratch.decision_stream_identity != current.decision_stream_identity or
                expected.next_intent_sequence < cycles.nextIntentSequence(scratch, expected.strategy_instance)) continue;
            if (!try owner.verifySnapshotArchive(scratch) or
                !std.mem.eql(u8, bundle[40..72], &try owner.committedBoundaryDigest(snapshot_barrier))) continue;
            const saved = try init_process.gpa.dupe(u8, content);
            if (selected) |bytes| init_process.gpa.free(bytes);
            selected = saved;
            @memcpy(std.mem.asBytes(shard), std.mem.asBytes(scratch));
            metadata.* = expected;
            self.slot = slot ^ 1;
        }
        return selected;
    }

    pub fn publish(self: Publication, io: std.Io, allocator: std.mem.Allocator, content: []const u8, snapshot: []const u8, boundary: [32]u8) !void {
        const end = header_len + content.len + snapshot.len;
        const bundle = try allocator.alloc(u8, end + 32);
        defer allocator.free(bundle);
        @memcpy(bundle[0..8], "RWHSNAP1");
        @memcpy(bundle[8..40], &self.binding);
        @memcpy(bundle[40..72], &boundary);
        std.mem.writeInt(u64, bundle[72..80], content.len, .little);
        @memcpy(bundle[header_len..][0..content.len], content);
        @memcpy(bundle[header_len + content.len .. end], snapshot);
        Sha256.hash(bundle[0..end], bundle[end..][0..32], .{});
        try self.files.publish(io, self.slot, bundle);
    }
};
