const std = @import("std");
const trading = @import("../../../trading/trading_shard.zig");
const allocation = @import("../../../trading/deployment_allocation.zig");
const decision_writer = @import("../../../runtime/decision_writer.zig");
const durable = @import("../../../persistence/durable_store.zig");
const history = @import("../../../persistence/business_history.zig");
const fixture = @import("../../support/trading_shard_fixture.zig");

pub fn configurationRows() ![14]allocation.Input {
    var rows: [14]allocation.Input = .{
        .{ .begin = .{ .identity = 7, .epoch = 1, .domain_count = 1, .account_count = 2, .asset_count = 1, .account_limit_count = 2, .ownership_count = 4, .slice_count = 2, .expected_digest = @splat(1) } },
        .{ .domain = .{ .identity = 1, .stream = 91, .portfolio = 10 } },
        .{ .account = .{ .identity = 20, .venue = 1 } },
        .{ .account = .{ .identity = 30, .venue = 21 } },
        .{ .asset_limit = .{ .asset = 1, .atoms = 100 } },
        .{ .account_limit = .{ .account = 20, .asset = 1, .atoms = 60 } },
        .{ .account_limit = .{ .account = 30, .asset = 1, .atoms = 40 } },
        .{ .ownership = .{ .account = 20, .instrument = 101, .domain = 1 } },
        .{ .ownership = .{ .account = 30, .instrument = 102, .domain = 1 } },
        .{ .slice = .{ .account = 20, .asset = 1, .domain = 1, .atoms = 60 } },
        .{ .slice = .{ .account = 30, .asset = 1, .domain = 1, .atoms = 40 } },
        .{ .ownership = .{ .account = 20, .instrument = 103, .domain = 1 } },
        .{ .ownership = .{ .account = 30, .instrument = 104, .domain = 1 } },
        .seal,
    };
    var configuration: allocation.Configuration = .{};
    for (rows[0 .. rows.len - 1]) |row| try configuration.apply(row);
    rows[0].begin.expected_digest = configuration.contentDigest();
    return rows;
}

test "05a account scoped public inputs keep two economic owners through snapshot restore" {
    try exerciseAccountRecovery(.single);
}

test "05b complete domain group commits both accounts through snapshot restore" {
    try exerciseAccountRecovery(.joint);
}

test "09a zero residual closure releases both members and survives durable recovery" {
    try exerciseAccountRecovery(.cycle_closure);
}

test "09a committed closure survives file store close and reopen" {
    try exerciseAccountRecovery(.cycle_closure_file);
}

test "09a complete account reconciliation cannot release a perpetual residual" {
    try exerciseAccountRecovery(.cycle_residual);
}

test "09a spot round trip releases exact zero but retains a one atom base rebate" {
    try exerciseAccountRecovery(.cycle_spot_zero);
    try exerciseAccountRecovery(.cycle_spot_residual);
}

test "09a fee adjustment after archived Fill and closed cycle authenticates original ownership" {
    try exerciseAccountRecovery(.cycle_fee_cold);
}

test "09a fee adjustment applies independent canonical evidence and closes" {
    try exerciseAccountRecovery(.cycle_fee_adjustment);
}

test "09a conflicting fee correction keeps original economics and blocks closure" {
    try exerciseAccountRecovery(.cycle_fee_conflict);
}

test "09a residual snapshot authenticates consumption source and amount" {
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const owner = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(owner);
    try decision_writer.Owner.bootstrapInto(owner, memory.interface(), undefined, .{ .domain = .decision_log, .id = 91 });
    try initializeResidualEconomicsOwner(owner);
    var event = feeEvent(owner, 1);
    event.venue.event.fee_adjustment.new_fee = .{ .asset = 0x425443, .atoms = 1 };
    event.venue.event.fee_adjustment.effective_time_utc_ns = fixture.atGroup(62, .{ .identity = 0, .payload = .recovery_completed }).core.source_time;
    event.venue.envelope.times.source_utc_ns = event.venue.event.fee_adjustment.effective_time_utc_ns;
    try applyAdapterInput(owner, event);
    try std.testing.expectEqual(@as(u16, 1), owner.shard.cycles.residual_lifecycle.receipt_count);
    try owner.checkpoint();
    try owner.decision_journal.seal();
    const damaged = try allocator.create(trading.TradingShard);
    defer allocator.destroy(damaged);
    const restored = try allocator.create(trading.TradingShard);
    defer allocator.destroy(restored);
    const bytes = try allocator.alloc(u8, 32 * 1024 * 1024);
    defer allocator.free(bytes);
    for (0..2) |cut| {
        damaged.* = owner.shard;
        if (cut == 0) damaged.cycles.residual_lifecycle.receipts[0].source.digest[0] ^= 1 else {
            damaged.cycles.residual_lifecycle.receipts[0].allocations[0] = 0;
            damaged.cycles.residual_lifecycle.live[0].remaining = 1;
        }
        const snapshot = try damaged.snapshot(&owner.decision_journal, owner.decision_journal.last_sequence, bytes);
        try std.testing.expectError(error.InvalidSnapshotState, trading.TradingShard.restoreSnapshotInto(restored, snapshot));
    }
}

test "09a owned residual manual freeze release persists without expiry" {
    try exerciseManualFreeze(false, false);
}
test "09a manual residual freeze Owner append and commit faults retain old state" {
    try exerciseManualFreeze(true, false);
    try exerciseManualFreeze(false, true);
}
fn exerciseManualFreeze(append_fault: bool, commit_fault: bool) !void {
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const owner = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(owner);
    try decision_writer.Owner.bootstrapInto(owner, memory.interface(), undefined, .{ .domain = .decision_log, .id = 91 });
    try initializeResidualEconomicsOwner(owner);
    try std.testing.expectEqual(@as(i128, 0), try owner.shard.cycles.reservedAtoms(20, 10, 0x425443));
    const live = owner.shard.cycles.residual_lifecycle.find(9, 3, 0).?;
    var command: trading.operational.ControlCommand = .{
        .command_identity = 83001,
        .content_hash = 83001,
        .target_identity = owner.shard.operational_state.target_identity,
        .expected_version = owner.shard.operational_state.version,
        .expires_at = std.math.maxInt(u64),
        .kind = .freeze_residual,
        .residual = .{ .strategy = 9, .first_sequence = 3, .member = 0, .expected_version = live.version, .original_fact = live.original_fact, .atoms = 1 },
    };
    const freeze = fixture.atGroup(62, .{ .identity = 83001, .payload = .{ .control_command = command } });
    if (append_fault or commit_fault) {
        var failing = memory.interface().vtable.*;
        if (append_fault) failing.append = failNthAppend else failing.commit = failNthCommit;
        fault_remaining = 1;
        owner.store = .{ .context = memory, .vtable = &failing };
        try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(freeze));
        const recovered_fault = try allocator.create(decision_writer.Owner);
        defer allocator.destroy(recovered_fault);
        try decision_writer.Owner.recoverInto(recovered_fault, memory.interface(), undefined, owner.stream);
        try std.testing.expectEqual(@as(i128, 0), try recovered_fault.shard.cycles.reservedAtoms(20, 10, 0x425443));
        try std.testing.expectEqual(@as(i128, 1), try recovered_fault.shard.cycles.outstandingAtoms(20, 10, 0x425443));
        return;
    }
    _ = try owner.apply(freeze);
    const before = owner.shard.canonicalStateDigest();
    _ = try owner.apply(freeze);
    try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
    var conflict = freeze;
    conflict.core.payload.control_command.residual.?.atoms = 2;
    try std.testing.expectError(error.ControlCommandIdentityConflict, owner.shard.apply(conflict));
    try std.testing.expectEqual(@as(i128, 1), try owner.shard.cycles.reservedAtoms(20, 10, 0x425443));
    try owner.checkpoint();
    const gateway = try allocator.create(@import("../../../execution/execution_gateway.zig").Gateway);
    defer allocator.destroy(gateway);
    gateway.init();
    try gateway.attachRecoveredDurableDispatch(owner.store, owner.io, .{ .domain = .control, .id = 92 });
    _ = try owner.archiveControlHistory(gateway);
    for (owner.shard.operational_state.command_history[0..owner.shard.operational_state.command_count]) |record| try std.testing.expect(record.command.command_identity != command.command_identity);
    _ = try owner.apply(freeze);
    try std.testing.expectEqual(@as(i128, 1), try owner.shard.cycles.reservedAtoms(20, 10, 0x425443));
    try owner.checkpoint();
    const recovered = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(recovered);
    try decision_writer.Owner.recoverInto(recovered, memory.interface(), undefined, owner.stream);
    try std.testing.expectEqual(@as(i128, 1), try recovered.shard.cycles.reservedAtoms(20, 10, 0x425443));
    command.command_identity += 1;
    command.content_hash += 1;
    command.expected_version = owner.shard.operational_state.version;
    command.kind = .unfreeze_residual;
    command.residual.?.expected_version = owner.shard.cycles.residual_lifecycle.find(9, 3, 0).?.version;
    _ = try owner.apply(fixture.atGroup(2_000_000, .{ .identity = 83002, .payload = .{ .control_command = command } }));
    try std.testing.expectEqual(@as(i128, 0), try owner.shard.cycles.reservedAtoms(20, 10, 0x425443));
    try std.testing.expectEqual(@as(i128, 1), try owner.shard.cycles.outstandingAtoms(20, 10, 0x425443));
    var sell: trading.oms.IntentGroup = .{ .first_intent_sequence = 84001, .count = 2 };
    sell.members[0] = .{ .intent_sequence = 84001, .strategy_instance = 9, .portfolio = 10, .exchange_account = 20, .instrument = 103, .side = .sell, .quantity = 1, .operation = .place, .limit_price = .{ .instrument = 103, .rules_version = 1, .ticks = 100000000 } };
    sell.members[1] = .{ .intent_sequence = 84002, .strategy_instance = 9, .portfolio = 10, .exchange_account = 30, .instrument = 102, .side = .buy, .quantity = 10000, .operation = .place, .limit_price = .{ .instrument = 102, .rules_version = 1, .ticks = 10 } };
    _ = try owner.apply(fixture.atGroup(2_000_001, .{ .identity = 84001, .payload = .{ .oms_intent_group = sell } }));
    try std.testing.expectEqual(@as(u16, 6), owner.shard.oms.order_count);
    command.command_identity += 1;
    command.content_hash += 1;
    command.expected_version = owner.shard.operational_state.version;
    command.kind = .freeze_residual;
    command.residual.?.expected_version = owner.shard.cycles.residual_lifecycle.find(9, 3, 0).?.version;
    try std.testing.expectError(error.ResidualFreezeInFlight, owner.apply(fixture.atGroup(2_000_002, .{ .identity = 83003, .payload = .{ .control_command = command } })));
}

test "09a explicit spot dust carry preserves ownership and survives durable recovery" {
    try exerciseAccountRecovery(.cycle_spot_carry);
}

test "09a retired residual fee increase and return keep ownership without automatic freezes" {
    try exerciseAccountRecovery(.cycle_spot_carry_increase);
    try exerciseAccountRecovery(.cycle_spot_carry_return);
}

test "09a real base fee consuming unfrozen carried inventory records normal owned consumption" {
    try exerciseAccountRecovery(.cycle_spot_carry_fee);
}

test "09a spot dust carry is atomic at every Owner append commit and publication boundary" {
    for (1..2) |index| {
        fault_remaining = index;
        try exerciseAccountRecovery(.cycle_spot_carry_append);
    }
    fault_remaining = 1;
    try exerciseAccountRecovery(.cycle_spot_carry_commit);
    try exerciseAccountRecovery(.cycle_spot_carry_publish);
    try exerciseAccountRecovery(.cycle_spot_carry_file);
}

test "09a every closure append and commit fault retains the complete old occupancy" {
    for (1..2) |index| {
        fault_remaining = index;
        try exerciseAccountRecovery(.cycle_closure_append);
    }
    fault_remaining = 1;
    try exerciseAccountRecovery(.cycle_closure_commit);
}

test "09a checkpoint publication failure recovers the complete committed closure" {
    try exerciseAccountRecovery(.cycle_closure_publish);
}

test "05b shared account budget rejects 60 plus 50 and 70 plus 40 but accepts 70 plus 30" {
    try exerciseAccountRecovery(.shared_budget);
}

const Scenario = enum { single, joint, shared_budget, fault_append, fault_commit, publish_fault, file_restore, safety_cancel, domain_history, shared_mark, reverse_competition, single_rejected, four_accounts, safety_reduce, capacity_load, unknown, cycle_closure, cycle_closure_file, cycle_closure_append, cycle_closure_commit, cycle_closure_publish, cycle_residual, cycle_spot_zero, cycle_spot_residual, cycle_spot_carry, cycle_spot_carry_return, cycle_spot_carry_increase, cycle_spot_carry_fee, cycle_spot_carry_append, cycle_spot_carry_commit, cycle_spot_carry_publish, cycle_spot_carry_file, cycle_fee_conflict, cycle_fee_adjustment, cycle_fee_cold };
fn carrying(scenario: Scenario) bool {
    return switch (scenario) {
        .cycle_spot_carry, .cycle_spot_carry_return, .cycle_spot_carry_increase, .cycle_spot_carry_fee, .cycle_spot_carry_append, .cycle_spot_carry_commit, .cycle_spot_carry_publish, .cycle_spot_carry_file => true,
        else => false,
    };
}
var fault_remaining: usize = 0;

test "05b Unknown commands retain both occupied members through Owner recovery without resend" {
    try exerciseAccountRecovery(.unknown);
}

test "05a canonical maximum snapshot encoding fits the unchanged Store byte ceiling" {
    const codec = @import("../../../persistence/snapshot_codec.zig");
    const maximum = codec.header_len + codec.maxBareSize(trading.TradingShard);
    std.debug.print("05a all-fields encoding upper_bound_bytes={d} store_ceiling_bytes={d}\n", .{ maximum, durable.max_snapshot_bytes });
    try std.testing.expect(maximum < durable.max_snapshot_bytes - 1024 * 1024);
}

test "05a reachable economic and rejection capacity retains safety fills and a measured snapshot" {
    try exerciseAccountRecovery(.capacity_load);
}

test "05b existing cycle reductions cannot exceed holdings through concurrent orders" {
    try exerciseAccountRecovery(.safety_reduce);
}

test "05a four account partitions route a competing third account and retain one writer" {
    try exerciseAccountRecovery(.four_accounts);
}

test "05b single member cannot open a domain cycle" {
    try exerciseAccountRecovery(.single_rejected);
}

test "05b AC arriving before AB keeps the shared member uniquely occupied" {
    try exerciseAccountRecovery(.reverse_competition);
}

test "05a one public mark updates both accounts owning the same venue instrument" {
    try exerciseAccountRecovery(.shared_mark);
}

test "05a domain funding and retired control history continue across both accounts" {
    try exerciseAccountRecovery(.domain_history);
}

test "05b safety cancellation reuses both occupied members without opening a cycle" {
    try exerciseAccountRecovery(.safety_cancel);
}

test "05a two account domain root and orders survive file store close and reopen" {
    try exerciseAccountRecovery(.file_restore);
}

test "05b checkpoint publication fault retains committed group and account economics" {
    try exerciseAccountRecovery(.publish_fault);
}

test "05b every joint append and commit fault recovers no half group" {
    for (1..11) |index| {
        fault_remaining = index;
        try exerciseAccountRecovery(.fault_append);
    }
    for (1..5) |index| {
        fault_remaining = index;
        try exerciseAccountRecovery(.fault_commit);
    }
}

fn exerciseAccountRecovery(scenario: Scenario) !void {
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    var store = memory.interface();
    const io: std.Io = if (scenario == .file_restore or scenario == .cycle_closure_file or scenario == .cycle_spot_carry_file) std.testing.io else undefined;
    var temp: ?std.testing.TmpDir = null;
    defer if (temp) |*directory| directory.cleanup();
    var path_buffer: [1024]u8 = undefined;
    var path: []const u8 = &.{};
    var file: ?*durable.LinuxFileAdapter = null;
    defer if (file) |adapter| {
        adapter.close(io);
        allocator.destroy(adapter);
    };
    if (scenario == .file_restore or scenario == .cycle_closure_file or scenario == .cycle_spot_carry_file) {
        temp = std.testing.tmpDir(.{});
        path = path_buffer[0..try temp.?.dir.realPath(io, &path_buffer)];
        const adapter = try allocator.create(durable.LinuxFileAdapter);
        @memset(std.mem.asBytes(adapter), 0);
        if (@import("builtin").os.tag == .linux) try adapter.initLinux(io, path) else try adapter.initWindowsVerification(io, path);
        file = adapter;
        store = adapter.interface();
    }
    const owner = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(owner);
    try decision_writer.Owner.bootstrapInto(owner, store, io, .{ .domain = .decision_log, .id = 91 });
    const shard = &owner.shard;
    const log = &owner.decision_journal;
    try initializeForScenario(owner, scenario);
    try exercisePartitionOrders(owner, scenario);
    if (carrying(scenario)) {
        try prepareCycleClosure(owner, scenario);
        try std.testing.expectError(error.CycleResidual, shard.qualifyCycleClosure(9, 3));
        const accepted_at = fixture.atGroup(61, .{ .identity = 0, .payload = .recovery_completed }).core.source_time;
        try std.testing.expectError(error.ResidualDisabled, shard.qualifyCycleResidualClosure(9, 3, accepted_at));
        var rule_input = fixture.atGroup(60, .{ .identity = 19999, .payload = .{ .spot_residual_rule = .{ .asset = 0x425443, .asset_version = 1, .version = 1, .max_atoms = 1, .max_total_atoms = 1 } } });
        var invalid_rule = rule_input;
        invalid_rule.core.payload.spot_residual_rule.max_atoms = 0;
        try std.testing.expectError(error.InvalidResidualRule, shard.apply(invalid_rule));
        invalid_rule = rule_input;
        invalid_rule.core.payload.spot_residual_rule.asset_version = 2;
        try std.testing.expectError(error.InvalidResidualRule, shard.apply(invalid_rule));
        invalid_rule = rule_input;
        invalid_rule.core.account_scope = 20;
        try std.testing.expectError(error.CanonicalScopeMismatch, shard.apply(invalid_rule));
        _ = try owner.apply(rule_input);
        const rule_digest = shard.canonicalStateDigest();
        _ = try owner.apply(rule_input);
        try std.testing.expectEqualSlices(u8, &rule_digest, &shard.canonicalStateDigest());
        try std.testing.expectError(error.ResidualLimit, shard.qualifyCycleResidualClosure(9, 3, fixture.atGroup(61, .{ .identity = 0, .payload = .recovery_completed }).core.source_time));
        rule_input.core.payload.spot_residual_rule.max_total_atoms = 2;
        try std.testing.expectError(error.ResidualRuleConflict, shard.apply(rule_input));
        rule_input.core.payload.spot_residual_rule.version = 2;
        _ = try owner.apply(rule_input);
        const proof = try shard.qualifyCycleResidualClosure(9, 3, fixture.atGroup(61, .{ .identity = 0, .payload = .recovery_completed }).core.source_time);
        try std.testing.expectEqual(@as(i128, 1), proof.residuals[0].?.atoms);
        try std.testing.expectEqual(@as(u128, 20), proof.residuals[0].?.account);
        const before = shard.economic_projection.semanticDigest();
        const closure = fixture.atGroup(61, .{ .identity = 20000, .payload = .{ .cycle_closed = proof } });
        var stale = closure;
        stale.core.source_time += 1;
        try std.testing.expectError(error.ConflictingCycleClosure, shard.apply(stale));
        stale = closure;
        stale.core.time_presence.source = false;
        try std.testing.expectError(error.ResidualClockUnavailable, shard.apply(stale));
        if (scenario == .cycle_spot_carry_append or scenario == .cycle_spot_carry_commit) {
            const old = shard.canonicalStateDigest();
            var failing = store.vtable.*;
            if (scenario == .cycle_spot_carry_append) failing.append = failNthAppend else failing.commit = failNthCommit;
            owner.store = .{ .context = store.context, .vtable = &failing };
            try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(closure));
            owner.store = store;
            try std.testing.expectEqualSlices(u8, &old, &shard.canonicalStateDigest());
            const recovered = try allocator.create(decision_writer.Owner);
            defer allocator.destroy(recovered);
            try decision_writer.Owner.recoverInto(recovered, store, io, owner.stream);
            try std.testing.expectEqualSlices(u8, &old, &recovered.shard.canonicalStateDigest());
            try std.testing.expectEqual(@as(i128, 0), try recovered.shard.cycles.outstandingAtoms(20, 10, 0x425443));
            try std.testing.expectEqual(@as(u8, 1), recovered.shard.cycles.count);
            return;
        }
        _ = try owner.apply(closure);
        const closed_digest = shard.canonicalStateDigest();
        _ = try owner.apply(closure);
        try std.testing.expectEqualSlices(u8, &closed_digest, &shard.canonicalStateDigest());
        try std.testing.expectEqualSlices(u8, &before, &shard.economic_projection.semanticDigest());
        try std.testing.expectEqual(@as(i128, 1), try shard.cycles.outstandingAtoms(20, 10, 0x425443));
        try std.testing.expectEqual(@as(u8, 0), shard.cycles.count);
        if (scenario == .cycle_spot_carry_return or scenario == .cycle_spot_carry_increase) {
            var event = feeEvent(owner, 1);
            event.venue.event.fee_adjustment.original = shard.economic_projection.feeOrigin(1);
            event.venue.event.fee_adjustment.new_fee = .{ .asset = 0x425443, .atoms = if (scenario == .cycle_spot_carry_return) 0 else 1 };
            event.venue.event.fee_adjustment.effective_time_utc_ns = fixture.atGroup(62, .{ .identity = 0, .payload = .recovery_completed }).core.source_time;
            event.venue.envelope.times.source_utc_ns = event.venue.event.fee_adjustment.effective_time_utc_ns;
            const original = shard.cycles.closed[0];
            try applyAdapterInput(owner, event);
            try std.testing.expectEqual(@as(i128, if (scenario == .cycle_spot_carry_return) 2 else 0), shard.economic_projection.portfolio.spotInventoryAtoms(0x425443));
            try std.testing.expect(std.meta.eql(original, shard.cycles.closed[0]));
            try std.testing.expectEqual(@as(u64, 3), shard.economic_projection.fee_revisions[0].adjustment.cycle_first_sequence);
            try std.testing.expect(!shard.oms.recovery_only);
        }
        if (scenario == .cycle_spot_carry or scenario == .cycle_spot_carry_fee) try exerciseCarriedCycle(owner, scenario == .cycle_spot_carry_fee);
    }
    if (scenario == .cycle_fee_conflict) {
        var correction = fixture.canonicalAt(47, 9, .{ .fill = owner.shard.economic_projection.applied_fills[0].source.canonical_fill.? });
        correction.venue.envelope.exchange_account = 20;
        correction.venue.event.fill.fee.?.atoms = 1;
        const before = owner.shard.economic_projection.semanticDigest();
        try std.testing.expectError(error.ConflictingFillIdentity, applyAdapterInput(owner, correction));
        try std.testing.expectEqualSlices(u8, &before, &owner.shard.economic_projection.semanticDigest());
        try std.testing.expectEqual(@as(u64, 1), owner.shard.economic_fault_count);
        try std.testing.expect(owner.shard.oms.recovery_only);
        try std.testing.expectError(error.CycleNotClosed, owner.shard.qualifyCycleClosure(9, 3));
        try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
    }
    const closing = scenario == .cycle_fee_cold or scenario == .cycle_fee_adjustment or scenario == .cycle_closure or scenario == .cycle_closure_file or scenario == .cycle_closure_append or scenario == .cycle_closure_commit or scenario == .cycle_closure_publish or scenario == .cycle_spot_zero;
    if (scenario == .cycle_spot_residual) {
        try prepareCycleClosure(owner, scenario);
        try std.testing.expectError(error.CycleResidual, owner.shard.qualifyCycleClosure(9, 3));
        try std.testing.expectEqual(@as(i64, 0), owner.shard.accountState(20).?.economic_projection.portfolio.positionForInstrument(101).quantity);
        try std.testing.expectEqual(@as(i128, 1), owner.shard.accountState(20).?.economic_projection.portfolio.spotInventoryAtoms(0x425443));
        try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
    }
    if (closing) {
        try prepareCycleClosure(owner, scenario);
        const proof = try owner.shard.qualifyCycleClosure(9, 3);
        const closure = fixture.atGroup(61, .{ .identity = 20000, .payload = .{ .cycle_closed = proof } });
        if (scenario == .cycle_closure_append or scenario == .cycle_closure_commit) {
            const before = owner.shard.canonicalStateDigest();
            var failing = store.vtable.*;
            if (scenario == .cycle_closure_append) failing.append = failNthAppend else failing.commit = failNthCommit;
            owner.store = .{ .context = store.context, .vtable = &failing };
            try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(closure));
            owner.store = store;
            try std.testing.expect(owner.closed);
            try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
            const recovered = try allocator.create(decision_writer.Owner);
            defer allocator.destroy(recovered);
            try decision_writer.Owner.recoverInto(recovered, store, io, owner.stream);
            try std.testing.expectEqualSlices(u8, &before, &recovered.shard.canonicalStateDigest());
            try std.testing.expectEqual(@as(u8, 1), recovered.shard.cycles.count);
            try std.testing.expectEqual(@as(u8, 0), recovered.shard.cycles.closed_count);
            return;
        }
        var conflicting = closure;
        conflicting.core.payload.cycle_closed.content_digest[0] ^= 1;
        const before = owner.shard.canonicalStateDigest();
        try std.testing.expectError(error.ConflictingCycleClosure, owner.shard.apply(conflicting));
        try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
        _ = try owner.apply(closure);
        try std.testing.expectEqual(@as(u8, 0), owner.shard.cycles.count);
        try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.closed_count);
        _ = try owner.apply(closure);
        try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.closed_count);
        try std.testing.expectError(error.ConflictingCycleClosure, owner.shard.apply(conflicting));
        try std.testing.expect(!owner.shard.cyclePinsOrder(1));
        try std.testing.expect(!owner.shard.cyclePinsOrder(2));
        try exerciseDispatch(owner, 1);
        if (scenario == .cycle_fee_cold) {
            var event = feeEvent(owner, 1);
            const original = event.venue.event.fee_adjustment.original.?;
            const gateway = try allocator.create(@import("../../../execution/execution_gateway.zig").Gateway);
            defer allocator.destroy(gateway);
            gateway.init();
            try gateway.attachRecoveredDurableDispatch(store, io, .{ .domain = .control, .id = 92 });
            _ = try owner.archiveFillHistory(1, gateway);
            try std.testing.expect(owner.shard.economic_projection.feeOrigin(1) == null);
            event.venue.event.fee_adjustment.original = original;
            event.venue.event.fee_adjustment.effective_time_utc_ns = fixture.atGroup(62, .{ .identity = 0, .payload = .recovery_completed }).core.source_time;
            event.venue.envelope.times = fixture.canonicalAt(62, 1, event.venue.event).venue.envelope.times;
            try applyAdapterInput(owner, event);
            try std.testing.expectEqual(@as(i128, 2), owner.shard.economic_projection.portfolio.fee_atoms);
            try std.testing.expectEqual(@as(u8, 1), owner.shard.economic_projection.fee_revision_count);
            try std.testing.expectEqual(@as(u64, 3), owner.shard.economic_projection.fee_origins[0].cycle_first_sequence);
            try std.testing.expectEqual(@as(u8, 0), owner.shard.cycles.count);
            try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.closed_count);
        }
        if (scenario == .cycle_closure) {
            try exerciseClosedHistory(owner);
            try owner.checkpoint();
            var next: trading.oms.IntentGroup = .{ .first_intent_sequence = 20001, .count = 2 };
            for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| next.members[index] = .{
                .intent_sequence = 20001 + index,
                .strategy_instance = 9,
                .portfolio = 10,
                .exchange_account = account,
                .operation = .place,
                .instrument = instrument,
                .quantity = 10000,
                .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
            };
            _ = try owner.apply(fixture.atGroup(62, .{ .identity = 20001, .payload = .{ .oms_intent_group = next } }));
            try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
            try std.testing.expectEqual(@as(u16, 6), owner.shard.oms.order_count);
            try std.testing.expect(!owner.shard.cyclePinsOrder(1));
            try std.testing.expect(owner.shard.cyclePinsOrder(5));
            for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| {
                const order = owner.shard.oms.orderById(5 + index).?;
                var terminal = fixture.canonicalAt(63, 6, .{ .execution_report = .{
                    .identity = 6,
                    .order = order.id,
                    .client_order_id = order.client_order_id,
                    .instrument = instrument,
                    .exchange_account = account,
                    .revision = 1,
                    .status = .rejected,
                    .cumulative_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 0 },
                    .remaining_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 10000 },
                } });
                terminal.venue.envelope.exchange_account = account;
                terminal.venue.envelope.venue = if (account == 20) 1 else 21;
                try applyAdapterInput(owner, terminal);
            }
            const gateway = try allocator.create(@import("../../../execution/execution_gateway.zig").Gateway);
            defer allocator.destroy(gateway);
            gateway.init();
            try gateway.attachRecoveredDurableDispatch(store, io, .{ .domain = .control, .id = 92 });
            for ([_]u128{ 20, 30 }) |account| try reconcileDomainAccount(owner, account, gateway);
            const prepared = try owner.shard.qualifyCycleClosure(9, 20001);
            var late: trading.oms.DispatchBatch = .{ .count = 1 };
            late.items[0] = .{ .command_id = 1, .state = .unknown };
            _ = try owner.apply(fixture.atGroup(71, .{ .identity = 20005, .account_scope = 20, .payload = .{ .oms_dispatch_batch = late } }));
            const before_unknown = owner.shard.canonicalStateDigest();
            try std.testing.expectError(error.CycleNotClosed, owner.shard.apply(fixture.atGroup(71, .{ .identity = 20004, .payload = .{ .cycle_closed = prepared } })));
            try std.testing.expectEqualSlices(u8, &before_unknown, &owner.shard.canonicalStateDigest());
            try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
            var evidence = fixture.reconciliationEvidence(71, 7, 1, 101, 1);
            evidence.scope.exchange_account = 20;
            evidence.scope.from_utc_ns = owner.shard.oms.orderById(1).?.created_at_utc_ns;
            var resolved = fixture.canonicalAt(71, 7, .{ .order_reconciliation_result = .{
                .identity = 7,
                .order = 1,
                .revision = 1,
                .complete = true,
                .status = .found_terminal,
                .terminal_status = .filled,
                .rules_version = 1,
                .evidence = evidence,
                .cumulative_quantity = .{ .instrument = 101, .rules_version = 1, .lots = 10000 },
                .remaining_quantity = .{ .instrument = 101, .rules_version = 1, .lots = 0 },
            } });
            resolved.venue.envelope.exchange_account = 20;
            resolved.venue.envelope.raw_evidence = evidence.source;
            try applyAdapterInput(owner, resolved);
            try std.testing.expectEqual(trading.oms.OrderState.filled, owner.shard.oms.orderById(1).?.state);
            try reconcileDomainAccount(owner, 20, gateway);
            _ = try owner.apply(fixture.atGroup(81, .{ .identity = 20004, .payload = .{ .cycle_closed = try owner.shard.qualifyCycleClosure(9, 20001) } }));
            try std.testing.expectEqual(@as(u8, 0), owner.shard.cycles.count);
            try std.testing.expectEqual(@as(u8, 2), owner.shard.cycles.closed_count);
        }
    }
    if (scenario == .cycle_residual) {
        const gateway = try allocator.create(@import("../../../execution/execution_gateway.zig").Gateway);
        defer allocator.destroy(gateway);
        gateway.init();
        try gateway.bootstrapDurableDispatch(store, io, .{ .domain = .control, .id = 92 });
        for ([_]u128{ 20, 30 }) |account| try reconcileDomainAccount(owner, account, gateway);
        const before = owner.shard.canonicalStateDigest();
        try std.testing.expectError(error.CycleResidual, owner.shard.qualifyCycleClosure(9, 3));
        try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
        try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
    }
    if (scenario == .fault_append or scenario == .fault_commit) return;
    if (scenario == .publish_fault or scenario == .cycle_closure_publish or scenario == .cycle_spot_carry_publish) {
        var failing = store.vtable.*;
        failing.publish = failPublish;
        owner.store = .{ .context = store.context, .vtable = &failing };
        try std.testing.expectError(error.DecisionLogUnavailable, owner.checkpoint());
        owner.store = store;
        try std.testing.expect(owner.closed);
    } else try owner.checkpoint();
    if (file) |adapter| {
        adapter.close(io);
        @memset(std.mem.asBytes(adapter), 0);
        if (@import("builtin").os.tag == .linux) try adapter.initLinux(io, path) else try adapter.initWindowsVerification(io, path);
        store = adapter.interface();
    }
    const recovered_owner = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(recovered_owner);
    try decision_writer.Owner.recoverInto(recovered_owner, store, io, owner.stream);
    try std.testing.expectEqualSlices(u8, &shard.canonicalStateDigest(), &recovered_owner.shard.canonicalStateDigest());
    if (scenario == .unknown) {
        try std.testing.expectError(error.CycleNotClosed, owner.shard.qualifyCycleClosure(9, 3));
        try std.testing.expectEqual(@as(u8, 1), recovered_owner.shard.cycles.count);
        for ([_]u64{ 1, 2 }) |id| try std.testing.expectEqual(trading.oms.OrderState.unknown, recovered_owner.shard.oms.orderById(id).?.state);
        try exerciseDispatch(recovered_owner, 1);
    }
    try log.seal();
    const bytes = try allocator.alloc(u8, 32 * 1024 * 1024);
    defer allocator.free(bytes);
    const recovered = try allocator.create(trading.TradingShard);
    defer allocator.destroy(recovered);
    const encoded_snapshot = try shard.snapshot(log, log.last_sequence, bytes);
    try std.testing.expectEqual(encoded_snapshot.len, try shard.snapshotEncodedSize());
    _ = try trading.TradingShard.restoreSnapshotInto(recovered, encoded_snapshot);
    try std.testing.expectEqualSlices(u8, &shard.canonicalStateDigest(), &recovered.canonicalStateDigest());
    try std.testing.expectEqual(@as(i128, if (scenario == .domain_history or (closing and scenario != .cycle_spot_zero)) 605 else 600), recovered.accountState(30).?.economic_projection.portfolio.settlement_balance_atoms);
    if (scenario == .cycle_spot_carry_increase) try std.testing.expect(!recovered.oms.recovery_only);
    if (carrying(scenario)) {
        try std.testing.expectEqual(@as(i128, if (scenario == .cycle_spot_carry_increase or scenario == .cycle_spot_carry_fee) 0 else if (scenario == .cycle_spot_carry_return) 2 else 1), try recovered.cycles.outstandingAtoms(20, 10, 0x425443));
        const damaged = try allocator.create(trading.TradingShard);
        defer allocator.destroy(damaged);
        damaged.* = shard.*;
        damaged.cycles.closed[0].proof.residuals[0].?.atoms = damaged.cycles.closed[0].proof.residuals[0].?.base_atoms_per_lot;
        const invalid = try damaged.snapshot(log, log.last_sequence, bytes);
        try std.testing.expectError(error.InvalidCycle, trading.TradingShard.restoreSnapshotInto(recovered, invalid));
        damaged.* = shard.*;
        damaged.cycles.residual_lifecycle.live[0].credited_atoms += 1;
        const over_limit = try damaged.snapshot(log, log.last_sequence, bytes);
        try std.testing.expectError(error.InvalidResidual, trading.TradingShard.restoreSnapshotInto(recovered, over_limit));
    }
}

pub fn initializeResidualEconomicsOwner(owner: *decision_writer.Owner) !void {
    try initializeResidualOwnerScenario(owner, .cycle_spot_carry);
}
pub fn initializeResidualCreditEconomicsOwner(owner: *decision_writer.Owner) !void {
    try initializeResidualOwnerScenario(owner, .cycle_spot_carry_return);
}
fn initializeResidualOwnerScenario(owner: *decision_writer.Owner, scenario: Scenario) !void {
    try initializeForScenario(owner, scenario);
    try exercisePartitionOrders(owner, scenario);
    try prepareCycleClosure(owner, scenario);
    _ = try owner.apply(fixture.atGroup(60, .{ .identity = 19999, .payload = .{ .spot_residual_rule = .{
        .asset = 0x425443,
        .asset_version = 1,
        .version = 1,
        .max_atoms = 1,
        .max_total_atoms = 2,
    } } }));
    const proof = try owner.shard.qualifyCycleResidualClosure(9, 3, fixture.atGroup(61, .{ .identity = 0, .payload = .recovery_completed }).core.source_time);
    _ = try owner.apply(fixture.atGroup(61, .{ .identity = 20000, .payload = .{ .cycle_closed = proof } }));
    try owner.checkpoint();
}

pub fn initializePythonOwnerWithSettlement(owner: *decision_writer.Owner, settlement: u64) !void {
    if (settlement != 1 and settlement != 3) return error.UnsupportedFixtureAsset;
    try initializeWithSettlement(owner, .joint, null, settlement, false, false);
    try prepareTradingForScenario(owner, .joint);
}

pub fn initializeSpotLinearOwnerWithSettlement(owner: *decision_writer.Owner, settlement: u64) !void {
    if (settlement != 1 and settlement != 3) return error.UnsupportedFixtureAsset;
    try initializeWithSettlement(owner, .joint, null, settlement, true, false);
    try prepareTradingWithSpot(owner, .joint, true, false);
}

pub fn initializeMixedStablecoinOwner(owner: *decision_writer.Owner) !void {
    try initializeMixedStablecoinOwnerForConfiguration(owner, null);
}

pub fn initializeMixedStablecoinOwnerForConfiguration(owner: *decision_writer.Owner, manifest: ?*const allocation.Configuration) !void {
    try initializeWithSettlement(owner, .joint, manifest, 1, false, true);
    try prepareTradingWithSpot(owner, .joint, false, true);
}

pub fn initializePythonOwner(owner: *decision_writer.Owner) !void {
    try initializeForScenario(owner, .joint);
    try prepareTradingForScenario(owner, .joint);
}

fn exerciseCarriedCycle(owner: *decision_writer.Owner, fee_deficit: bool) !void {
    const shard = &owner.shard;
    var next: trading.oms.IntentGroup = .{ .first_intent_sequence = 20001, .count = 2 };
    for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| next.members[index] = .{
        .intent_sequence = 20001 + index,
        .strategy_instance = 9,
        .portfolio = 10,
        .exchange_account = account,
        .operation = .place,
        .instrument = instrument,
        .side = .sell,
        .quantity = 1,
        .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 10 },
    };
    _ = try owner.apply(fixture.atGroup(62, .{ .identity = 20001, .payload = .{ .oms_intent_group = next } }));
    try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.insufficient_spot_asset, shard.last_reject_reason);
    try std.testing.expectEqual(@as(u8, 0), shard.cycles.count);
    try owner.checkpoint();
    next.first_intent_sequence = 20003;
    for (next.members[0..2], 0..) |*member, index| {
        member.intent_sequence = 20003 + index;
        member.side = .buy;
        member.quantity = 10000;
    }
    _ = try owner.apply(fixture.atGroup(62, .{ .identity = 20003, .payload = .{ .oms_intent_group = next } }));
    try std.testing.expectEqual(@as(u8, 1), shard.cycles.count);
    try std.testing.expectEqual(@as(u16, 6), shard.oms.order_count);
    try std.testing.expectEqual(@as(i128, 1), try shard.cycles.outstandingAtoms(20, 10, 0x425443));
    if (fee_deficit) {
        const order = shard.oms.orderById(5).?;
        const entry = shard.registryInstrument(101).?;
        const asset = shard.asset_registry.get(0x425443).?;
        const lot_atoms = try (trading.canonical.Decimal{ .coefficient = entry.rules.quantity_numerator, .scale = 0 }).exactAtoms(asset.definition.atomic_scale);
        const unit_atoms = @divExact(lot_atoms, entry.rules.quantity_denominator);
        var fill = fixture.canonicalAt(63, 6, .{ .fill = .{
            .identity = 5,
            .order = order.id,
            .client_order_id = order.client_order_id,
            .venue_order = try trading.canonical.VenueOrderRef.init(1, "domain-next"),
            .venue_trade = try trading.canonical.VenueTradeRef.init(1, "domain-next-fee"),
            .instrument = 101,
            .exchange_account = 20,
            .side = .buy,
            .quantity = .{ .instrument = 101, .rules_version = 1, .lots = 10000 },
            .price = .{ .instrument = 101, .rules_version = 1, .ticks = 10 },
            .fee = .{ .asset = 0x425443, .atoms = unit_atoms * 10000 + 1 },
            .liquidity = .taker,
            .venue_fill_time_utc_ns = fixture.atGroup(63, .{ .identity = 0, .payload = .recovery_completed }).core.source_time,
        } });
        fill.venue.envelope.exchange_account = 20;
        try applyAdapterInput(owner, fill);
        try std.testing.expectEqual(@as(i128, 0), shard.economic_projection.portfolio.spotInventoryAtoms(0x425443));
        try std.testing.expectEqual(@as(i64, 10000), try shard.economic_projection.appliedCanonicalFillQuantity(5));
        try std.testing.expectEqual(@as(i128, 0), try shard.cycles.outstandingAtoms(20, 10, 0x425443));
        try std.testing.expect(!shard.oms.recovery_only);
        try std.testing.expectError(error.CycleNotClosed, shard.qualifyCycleClosure(9, 20003));
        return;
    }
    for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| {
        const order = shard.oms.orderById(5 + index).?;
        var terminal = fixture.canonicalAt(63, 6, .{ .execution_report = .{
            .identity = 6,
            .order = order.id,
            .client_order_id = order.client_order_id,
            .instrument = instrument,
            .exchange_account = account,
            .revision = 1,
            .status = .rejected,
            .cumulative_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 0 },
            .remaining_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 10000 },
        } });
        terminal.venue.envelope.exchange_account = account;
        terminal.venue.envelope.venue = if (account == 20) 1 else 21;
        try applyAdapterInput(owner, terminal);
    }
    const allocator = std.testing.allocator;
    const gateway = try allocator.create(@import("../../../execution/execution_gateway.zig").Gateway);
    defer allocator.destroy(gateway);
    gateway.init();
    try gateway.attachRecoveredDurableDispatch(owner.store, owner.io, .{ .domain = .control, .id = 92 });
    for ([_]u128{ 20, 30 }) |account| try reconcileDomainAccount(owner, account, gateway);
    const zero = try shard.qualifyCycleClosure(9, 20003);
    try std.testing.expect(zero.residuals[0] == null and zero.residuals[1] == null);
    _ = try owner.apply(fixture.atGroup(71, .{ .identity = 20005, .payload = .{ .cycle_closed = zero } }));
    try std.testing.expectEqual(@as(u8, 0), shard.cycles.count);
    try std.testing.expectEqual(@as(u8, 2), shard.cycles.closed_count);
    try owner.checkpoint();
    // Rule updates do not create an expiry; a later cycle may reuse owned inventory.
    var rule = shard.cycles.residualRule(0x425443).?;
    rule.version += 1;
    _ = try owner.apply(fixture.atGroup(71, .{ .identity = 20006, .payload = .{ .spot_residual_rule = rule } }));
    const now = fixture.atGroup(71, .{ .identity = 0, .payload = .recovery_completed }).core.source_time;
    _ = now;
    next.first_intent_sequence = 20007;
    for (next.members[0..2], 0..) |*member, index| member.intent_sequence = 20007 + index;
    _ = try owner.apply(fixture.atGroup(71, .{ .identity = 20007, .payload = .{ .oms_intent_group = next } }));
    try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.none, shard.last_reject_reason);
    try std.testing.expectEqual(@as(u8, 1), shard.cycles.count);
    try std.testing.expectEqual(@as(i128, 1), shard.economic_projection.portfolio.spotInventoryAtoms(0x425443));
}

pub fn initializePythonOwnerForConfiguration(owner: *decision_writer.Owner, manifest: *const allocation.Configuration) !void {
    try initializeForScenarioWithConfiguration(owner, .joint, manifest);
    try prepareTradingForScenario(owner, .joint);
}

pub fn initializeSpotOwnerForConfiguration(owner: *decision_writer.Owner, manifest: *const allocation.Configuration) !void {
    try initializeForScenarioWithConfiguration(owner, .cycle_spot_zero, manifest);
    try prepareTradingForScenario(owner, .cycle_spot_zero);
}

fn initializeForScenario(owner: *decision_writer.Owner, scenario: Scenario) !void {
    return initializeForScenarioWithConfiguration(owner, scenario, null);
}

fn initializeForScenarioWithConfiguration(owner: *decision_writer.Owner, scenario: Scenario, manifest: ?*const allocation.Configuration) !void {
    return initializeWithSettlement(owner, scenario, manifest, 1, false, false);
}

fn initializeWithSettlement(owner: *decision_writer.Owner, scenario: Scenario, manifest: ?*const allocation.Configuration, settlement: u64, first_spot: bool, mixed: bool) !void {
    const spot = scenario == .cycle_spot_zero or scenario == .cycle_spot_residual or carrying(scenario);
    const shard = &owner.shard;
    var rows = try configurationRows();
    if (scenario == .shared_budget) {
        rows[4].asset_limit.atoms = 200;
        for ([_]usize{ 5, 6 }) |index| rows[index].account_limit.atoms = 100;
        for ([_]usize{ 9, 10 }) |index| rows[index].slice.atoms = 100;
        var configuration: allocation.Configuration = .{};
        for (rows[0 .. rows.len - 1]) |row| try configuration.apply(row);
        rows[0].begin.expected_digest = configuration.contentDigest();
    }
    if (scenario == .shared_mark) {
        rows[3].account.venue = 1;
        rows[8].ownership.instrument = 101;
        rows[12].ownership.instrument = 103;
        var configuration: allocation.Configuration = .{};
        for (rows[0 .. rows.len - 1]) |row| try configuration.apply(row);
        rows[0].begin.expected_digest = configuration.contentDigest();
    }
    if (settlement != 1) {
        for (&rows) |*row| switch (row.*) {
            .asset_limit => |*value| value.asset = settlement,
            .account_limit => |*value| value.asset = settlement,
            .slice => |*value| value.asset = settlement,
            else => {},
        };
        var configured: allocation.Configuration = .{};
        for (rows[0 .. rows.len - 1]) |row| try configured.apply(row);
        rows[0].begin.expected_digest = configured.contentDigest();
    }
    var mixed_configuration: allocation.Configuration = .{};
    if (mixed) {
        rows[0].begin.asset_count = 2;
        rows[6].account_limit.asset = 3;
        rows[10].slice.asset = 3;
        for (rows[0 .. rows.len - 1]) |row| try mixed_configuration.apply(row);
        try mixed_configuration.apply(.{ .asset_limit = .{ .asset = 3, .atoms = 100 } });
        rows[0].begin.expected_digest = mixed_configuration.contentDigest();
        mixed_configuration.header.?.expected_digest = rows[0].begin.expected_digest;
        try mixed_configuration.apply(.seal);
    }
    const installed = manifest orelse if (mixed) &mixed_configuration else null;
    if (installed) |configured| rows[0].begin.expected_digest = configured.header.?.expected_digest;
    if (scenario != .four_accounts) try owner.pinDeploymentDigest(rows[0].begin.expected_digest);
    var identity: u64 = 1;
    if (installed) |configured| {
        try owner.installDeployment(configured);
        identity = owner.shard.authoritativeBarrier() + 1;
    } else if (scenario == .four_accounts) {
        rows[0].begin.account_count = 4;
        rows[0].begin.account_limit_count = 4;
        rows[0].begin.slice_count = 4;
        rows[0].begin.ownership_count = 5;
        rows[4].asset_limit.atoms = 140;
        rows[11].ownership.account = 40;
        var configuration: allocation.Configuration = .{};
        for (rows[0 .. rows.len - 1]) |row| try configuration.apply(row);
        for ([_]u128{ 40, 50 }, [_]u64{ 1, 21 }) |account, venue| {
            try configuration.apply(.{ .account = .{ .identity = account, .venue = venue } });
            try configuration.apply(.{ .account_limit = .{ .account = account, .asset = settlement, .atoms = 20 } });
            try configuration.apply(.{ .slice = .{ .account = account, .asset = settlement, .domain = 1, .atoms = 20 } });
        }
        try configuration.apply(.{ .ownership = .{ .account = 50, .instrument = 105, .domain = 1 } });
        rows[0].begin.expected_digest = configuration.contentDigest();
        configuration.header.?.expected_digest = rows[0].begin.expected_digest;
        try configuration.apply(.seal);
        // Pin the externally selected complete configuration before installing any row.
        try owner.pinDeploymentDigest(configuration.header.?.expected_digest);
        try owner.installDeployment(&configuration);
        identity = owner.shard.authoritativeBarrier() + 1;
    } else {
        for (rows) |row| {
            _ = try owner.apply(.{ .core = .{ .identity = identity, .payload = .{ .deployment_configuration = row } } });
            identity += 1;
        }
    }
    _ = try owner.apply(.{ .core = .{ .identity = identity, .payload = .{ .decision_domain_bound = .{ .domain = 1, .stream = owner.stream.id } } } });
    identity += 1;
    var definitions = @import("../../../trading/asset_registry.zig").testDefinitions(6, 8);
    if (settlement != 1) {
        definitions[0].asset = settlement;
        for (definitions[0].code_bindings[0..definitions[0].code_binding_count]) |*binding| binding.* = try trading.canonical.AssetCodeBinding.init(binding.venue, "USDC");
    }
    if (mixed) {
        var usdc = definitions[0];
        usdc.asset = 3;
        for (usdc.code_bindings[0..usdc.code_binding_count]) |*binding| binding.* = try trading.canonical.AssetCodeBinding.init(binding.venue, "USDC");
        _ = try owner.apply(.{ .core = .{ .identity = identity, .payload = .{ .asset_definition_activated = usdc } } });
        identity += 1;
    }
    for (definitions) |definition| {
        _ = try owner.apply(.{ .core = .{ .identity = identity, .payload = .{ .asset_definition_activated = definition } } });
        identity += 1;
    }
    const account_count: usize = if (scenario == .four_accounts) 4 else 2;
    const accounts = [_]u128{ 20, 30, 40, 50 };
    const instruments = [_]u128{ 101, if (scenario == .shared_mark) 101 else 102, 103, 105 };
    const venues = [_]u64{ 1, if (scenario == .shared_mark) 1 else 21, 1, 21 };
    const balances = [_]i128{ 1000, 2000, 3000, 4000 };
    const transfers = [_]i128{ 400, 600, 800, 1000 };
    for (accounts[0..account_count], instruments[0..account_count], venues[0..account_count], balances[0..account_count], transfers[0..account_count]) |account, instrument, venue, balance, transfer| {
        const native_asset = if (mixed and account == 30) 3 else settlement;
        const cash = spot or (first_spot and instrument == 101);
        const payloads = [_]trading.CorePayload{
            .{ .instrument_rules_activated = .{ .version = 1, .instrument_identity = instrument, .quantity_denominator = 10000, .reservation_model = if (cash) .cash else .leveraged, .product = if (cash) .spot else .isolated_linear, .venue = venue, .settlement_asset = native_asset, .base_asset = if (cash) 0x425443 else 0 } },
            .{ .margin_rules_activated = .{ .version = 1, .instrument = instrument, .native_settlement_atoms = mixed or native_asset != 1 } },
            .{ .account_configuration = .{ .exchange_account_identity = account, .settlement_asset = native_asset } },
            .{ .exchange_balance = .{ .cash_atoms = balance } },
            .exchange_positions,
            .{ .opening_balance = .{ .cash_atoms = balance } },
            .{ .virtual_portfolio_activated = .{ .portfolio_identity = 10 } },
            .{ .portfolio_transfer = .{ .portfolio_identity = 10, .amount_atoms = transfer } },
        };
        for (payloads) |payload| {
            _ = try owner.apply(fixture.atGroup(10, .{ .identity = identity, .account_scope = account, .payload = payload }));
            identity += 1;
        }
    }
    try std.testing.expectEqual(@as(i128, 400), shard.accountState(20).?.economic_projection.portfolio.settlement_balance_atoms);
    try std.testing.expectEqual(@as(i128, 600), shard.accountState(30).?.economic_projection.portfolio.settlement_balance_atoms);
    try std.testing.expectEqual(@as(i128, 1000), shard.accountState(20).?.economic_projection.exchange.settlement_balance_atoms);
    try std.testing.expectEqual(@as(i128, 2000), shard.accountState(30).?.economic_projection.exchange.settlement_balance_atoms);
    try std.testing.expectEqual(@as(u8, 0), shard.account_view);
    _ = try owner.apply(.{ .core = .{ .identity = identity, .payload = .{ .strategy_activated = .{ .strategy_identity = 9, .config_version = 1, .activation_identity = 1 } } } });
    identity += 1;
    _ = try owner.apply(.{ .core = .{ .identity = identity, .payload = .{ .primary_lease_granted = .{ .fencing_token = 1 } } } });
    identity += 1;
    const limits = if (scenario == .shared_budget) [_]i128{ 100, 100, 20, 20 } else [_]i128{ 60, 40, 20, 20 };
    for (accounts[0..account_count], limits[0..account_count]) |account, limit| {
        const before = shard.canonicalStateDigest();
        var grant: trading.CoreEvent = .{ .identity = identity, .account_scope = account, .payload = .{ .risk_lease_granted = .{ .amount_atoms = limit } } };
        try std.testing.expectError(error.UnverifiedRiskLeaseAllocation, shard.apply(.{ .core = grant }));
        try std.testing.expectEqualSlices(u8, &before, &shard.canonicalStateDigest());
        grant.payload.risk_lease_granted.allocation = .{ .configuration_digest = rows[0].begin.expected_digest, .account = account, .asset = if (mixed and account == 30) 3 else settlement, .domain = 1, .stream = owner.stream.id };
        grant.payload.risk_lease_granted.amount_atoms = limit + 1;
        try std.testing.expectError(error.RiskLeaseOversubscribed, shard.apply(.{ .core = grant }));
        grant.payload.risk_lease_granted.amount_atoms = limit;
        _ = try owner.apply(.{ .core = grant });
        identity += 1;
    }
    for (accounts[0..account_count], instruments[0..account_count], venues[0..account_count], balances[0..account_count]) |account, instrument, venue, balance| {
        const fact_stream = shard.deployment.shadowFactStream(owner.stream.id, account) orelse 1;
        var bootstrap: trading.canonical.AccountBootstrapSnapshot = .{
            .identity = account,
            .exchange_account = account,
            .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true },
            .source_stream = fact_stream,
            .source_sequence = 1,
            .balance_count = 1,
            .position_count = 0,
            .margin_count = if (account <= 30) 2 else 1,
        };
        const native_asset = if (mixed and account == 30) 3 else settlement;
        const zero: trading.canonical.AssetAmount = .{ .asset = native_asset, .atoms = 0 };
        const amount: trading.canonical.AssetAmount = .{ .asset = native_asset, .atoms = balance };
        bootstrap.balances[0] = .{ .asset = native_asset, .total = amount, .available = amount, .held = zero, .cash_balance = amount, .liability = zero, .isolated_liability = zero, .cross_liability = zero };
        bootstrap.margins[0] = .{ .instrument = instrument, .amount = zero, .initial_margin = zero, .maintenance_margin = zero, .isolated_equity = zero };
        bootstrap.margins[1] = bootstrap.margins[0];
        bootstrap.margins[1].instrument = if (account == 20) 103 else 104;
        var event = @import("../../support/trading_shard_fixture.zig").canonicalAt(40, 1, .{ .account_bootstrap_snapshot = bootstrap });
        event.venue.envelope.exchange_account = account;
        event.venue.envelope.venue = venue;
        event.venue.envelope.identity.stream = fact_stream;
        event.venue.envelope.source_stream = fact_stream;
        event.venue.envelope.raw_evidence.stream = fact_stream;
        _ = try owner.apply(event);
    }
    try std.testing.expectEqual(@as(?u128, 20), shard.accountState(20).?.canonical_account.exchange_account);
    try std.testing.expectEqual(@as(?u128, 30), shard.accountState(30).?.canonical_account.exchange_account);
    if (scenario == .four_accounts) {
        try std.testing.expectEqual(@as(u8, 3), shard.secondary_account_count);
        try std.testing.expectEqual(@as(i128, 3000), shard.accountState(40).?.economic_projection.exchange.settlement_balance_atoms);
        try std.testing.expectEqual(@as(i128, 4000), shard.accountState(50).?.economic_projection.exchange.settlement_balance_atoms);
    }
    try owner.sealBootstrap();
}

fn prepareTradingForScenario(owner: *decision_writer.Owner, scenario: Scenario) !void {
    return prepareTradingWithSpot(owner, scenario, false, false);
}

fn prepareTradingWithSpot(owner: *decision_writer.Owner, scenario: Scenario, first_spot: bool, mixed: bool) !void {
    const spot = scenario == .cycle_spot_zero or scenario == .cycle_spot_residual or carrying(scenario);
    const controls = [_]trading.CorePayload{
        .{ .control_command = .{ .command_identity = 900, .content_hash = 900, .target_identity = 1, .expected_version = 0, .expires_at = std.math.maxInt(u64), .kind = .start_recovery } },
        .recovery_completed,
        .{ .control_command = .{ .command_identity = 901, .content_hash = 901, .target_identity = 1, .expected_version = 2, .expires_at = std.math.maxInt(u64), .kind = .enable_trading } },
    };
    for (controls, 0..) |payload, index| _ = try owner.apply(fixture.atGroup(41, .{ .identity = index + 900, .payload = payload }));
    const configured_accounts = [_]u128{ 20, 30, if (scenario == .four_accounts) 40 else 20, 30, 50 };
    const configured_instruments = [_]u128{ 101, if (scenario == .shared_mark) 101 else 102, 103, 104, 105 };
    const configured_venues = [_]u64{ 1, if (scenario == .shared_mark) 1 else 21, 1, 21, 21 };
    const configured_count: usize = if (scenario == .four_accounts) 5 else 4;
    for (configured_accounts[0..configured_count], configured_instruments[0..configured_count], configured_venues[0..configured_count]) |account, instrument, venue| {
        const settlement = owner.shard.accountState(account).?.economic_projection.settlement_asset;
        if (instrument >= 103 and (scenario == .domain_history or scenario == .shared_mark)) continue;
        if (instrument >= 103 and !(scenario == .four_accounts and instrument != 104)) {
            _ = try owner.apply(fixture.atGroup(42, .{ .identity = @intCast(950 + instrument), .account_scope = account, .payload = .{ .instrument_rules_activated = .{
                .version = 1,
                .instrument_identity = instrument,
                .quantity_denominator = if (scenario == .cycle_spot_carry and instrument == 103) 100000000 else 10000,
                .reservation_model = if (scenario == .cycle_spot_carry and instrument == 103) .cash else .leveraged,
                .product = if (scenario == .cycle_spot_carry and instrument == 103) .spot else .isolated_linear,
                .base_asset = if (scenario == .cycle_spot_carry and instrument == 103) 0x425443 else 0,
                .venue = venue,
                .settlement_asset = settlement,
            } } }));
            _ = try owner.apply(fixture.atGroup(42, .{ .identity = @intCast(960 + instrument), .account_scope = account, .payload = .{ .margin_rules_activated = .{ .version = 1, .instrument = instrument, .native_settlement_atoms = mixed or settlement != 1 } } }));
        }
        _ = try owner.apply(fixture.atGroup(42, .{ .identity = @intCast(1000 + instrument), .account_scope = account, .payload = .{ .capability_profile_activation = .{
            .exchange_account = account,
            .instrument = instrument,
            .venue = venue,
            .environment = @enumFromInt(@intFromEnum(owner.shard.deployment.account(account).?.environment)),
            .product = if ((spot and instrument <= 102) or (first_spot and instrument == 101) or (scenario == .cycle_spot_carry and instrument == 103)) .spot else .isolated_linear,
            .version = 1,
            .rules_version = 1,
            .config_version = 1,
            .adapter_session = 1,
            .max_dispatch_age_ns = std.time.ns_per_s,
            .supports_place = true,
            .supports_cancel = true,
            .supports_native_amend = false,
            .supports_venue_reduce_only = false,
            .supports_post_only = false,
            .supports_market_protection = false,
        } } }));
        var book = fixture.canonicalAt(43, 1, .{ .l2_book_snapshot = .{
            .instrument = instrument,
            .sequence = 1,
            .best_bid = .{ .instrument = instrument, .rules_version = 1, .ticks = if (spot and instrument <= 102) 9 else 99 },
            .best_ask = .{ .instrument = instrument, .rules_version = 1, .ticks = if (spot and instrument <= 102) 10 else 100 },
            .best_bid_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 100000 },
            .best_ask_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 100000 },
        } });
        book.venue.envelope.scope = .instrument;
        book.venue.envelope.exchange_account = null;
        book.venue.envelope.instrument = instrument;
        book.venue.envelope.venue = venue;
        book.venue.envelope.identity.stream = 1000 + instrument;
        book.venue.envelope.source_stream = @intCast(1000 + instrument);
        _ = try owner.apply(book);
        _ = try owner.apply(fixture.atGroup(44, .{ .identity = @intCast(1100 + instrument), .account_scope = account, .payload = .{ .mark_price = .{ .instrument = instrument, .price_atoms = if (spot and instrument <= 102) 10 else 100 } } }));
    }
}

fn exercisePartitionOrders(owner: *decision_writer.Owner, scenario: Scenario) !void {
    const spot = scenario == .cycle_spot_zero or scenario == .cycle_spot_residual or carrying(scenario);
    const joint = scenario != .single and scenario != .shared_budget;
    try prepareTradingForScenario(owner, scenario);
    if (scenario == .shared_mark) {
        var mark = fixture.canonicalAt(47, 1, .{ .reference_price = .{ .instrument = 101, .kind = .mark, .price = .{ .instrument = 101, .rules_version = 1, .ticks = 111 } } });
        mark.venue.envelope.scope = .instrument;
        mark.venue.envelope.exchange_account = null;
        mark.venue.envelope.instrument = 101;
        mark.venue.envelope.venue = 1;
        mark.venue.envelope.identity.stream = 9000;
        mark.venue.envelope.source_stream = 9000;
        _ = try owner.apply(mark);
        for ([_]u128{ 20, 30 }) |account| {
            const state = owner.shard.accountState(account).?;
            try std.testing.expectEqual(@as(i128, 111), state.economic_projection.portfolio.instrumentPosition(101).?.mark_price_atoms);
            try std.testing.expectEqual(@as(i128, 111), state.economic_projection.exchange.instrumentPosition(101).?.mark_price_atoms);
        }
        return;
    }
    if (scenario == .single_rejected) {
        var group: trading.oms.IntentGroup = .{ .first_intent_sequence = 1, .count = 1 };
        group.members[0] = .{ .intent_sequence = 1, .strategy_instance = 9, .portfolio = 10, .exchange_account = 20, .operation = .place, .instrument = 101, .quantity = 10000, .limit_price = .{ .instrument = 101, .rules_version = 1, .ticks = 100 } };
        _ = try owner.apply(fixture.atGroup(45, .{ .identity = 1199, .account_scope = 20, .payload = .{ .oms_intent_group = group } }));
        try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.invalid_scope, owner.shard.last_reject_reason);
        try std.testing.expectEqual(@as(u16, 0), owner.shard.oms.order_count);
        try std.testing.expectEqual(@as(u8, 0), owner.shard.cycles.count);
        return;
    }
    if (scenario == .shared_budget) return exerciseSharedBudget(owner);
    if (joint) {
        const host = @import("../../../strategy/strategy_host_gateway.zig");
        if (scenario != .domain_history and scenario != .four_accounts) {
            // Both members fit the slice separately; their shared reservation does not.
            var excessive: trading.oms.IntentGroup = .{ .first_intent_sequence = 1, .count = 2 };
            for ([_]u128{ 101, 103 }, 0..) |instrument, index| excessive.members[index] = .{
                .intent_sequence = index + 1,
                .strategy_instance = 9,
                .portfolio = 10,
                .exchange_account = 20,
                .operation = .place,
                .instrument = instrument,
                .quantity = 200000,
                .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
            };
            _ = try owner.apply(fixture.atGroup(45, .{ .identity = 1190, .account_scope = 20, .payload = .{ .oms_intent_group = excessive } }));
            try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.strategy_limit_exceeded, owner.shard.last_reject_reason);
            try std.testing.expectEqual(@as(u16, 0), owner.shard.oms.order_count);
            try std.testing.expectEqual(@as(u8, 0), owner.shard.cycles.count);
            try std.testing.expectEqual(@as(i128, 0), (try owner.shard.oms.reservationsForAccount(1, 20)).atoms);
        }
        const barrier = owner.shard.authoritativeBarrier();
        const config: host.Config = .{ .schema_registry = trading.schema_registry_identity, .decision_domain = 1, .session = .{ .fencing = 1, .shard = 1, .generation = 1 }, .authorization = .{ .strategy_identity = 9, .config_version = 1, .activation_identity = 1, .activation_barrier = barrier } };
        _ = try owner.apply(fixture.atGroup(45, .{ .identity = 1199, .payload = .{ .host_activated = .{
            .strategy_identity = 9,
            .config_version = 1,
            .activation_identity = 1,
            .activation_barrier = barrier,
            .session = config.session,
            .state_digest = owner.shard.canonicalStateDigest(),
        } } }));
        const orders = [_]host.OutputOrder{
            .{ .portfolio_identity = 10, .exchange_account_identity = 20, .instrument_identity = 101, .quantity = 10000, .limit_price_micros = if (spot) 10 else 100 },
            .{ .portfolio_identity = 10, .exchange_account_identity = 30, .instrument_identity = if (scenario == .reverse_competition) 104 else 102, .quantity = 10000, .limit_price_micros = if (spot) 10 else 100 },
        };
        var storage: [host.max_group_frame_len]u8 = undefined;
        const frame = try host.encodeOutputGroupFrame(&storage, config, 1, owner.shard.authoritativeBarrier() + 1, 3, &orders);
        var candidate: host.GroupCandidate = .{ .len = @intCast(frame.len) };
        @memcpy(candidate.bytes[0..frame.len], frame);
        const input = fixture.atGroup(45, .{ .identity = 1200, .payload = .{ .external_intent_group = candidate } });
        if (scenario == .fault_append or scenario == .fault_commit) return exerciseFailedGroup(owner, input, scenario == .fault_commit);
        _ = try owner.apply(input);
        try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.none, owner.shard.last_reject_reason);
        try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
        const before = owner.shard.canonicalStateDigest();
        _ = try owner.apply(input);
        try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
        try exerciseDispatch(owner, 1);
        for (if (scenario == .reverse_competition) [_][2]u128{ .{ 101, 102 }, .{ 103, 104 } } else [_][2]u128{ .{ 101, 104 }, .{ 103, 102 } }, 0..) |instruments, attempt| {
            var competing: trading.oms.IntentGroup = .{ .first_intent_sequence = 5 + 2 * attempt, .count = 2 };
            for ([_]u128{ if (scenario == .four_accounts and attempt == 1) 40 else 20, 30 }, instruments, 0..) |account, instrument, index| competing.members[index] = .{
                .intent_sequence = competing.first_intent_sequence + index,
                .strategy_instance = 9,
                .portfolio = 10,
                .exchange_account = account,
                .operation = .place,
                .instrument = instrument,
                .quantity = 10000,
                .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
            };
            _ = try owner.apply(fixture.atGroup(45, .{ .identity = 1201 + attempt, .payload = .{ .oms_intent_group = competing } }));
            try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.instrument_occupied, owner.shard.last_reject_reason);
            try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
            try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
        }
    }
    if (scenario == .four_accounts) {
        try verifyScopeRejections(&owner.shard);
        try std.testing.expectEqual(@as(i128, 0), (try owner.shard.oms.reservationsForAccount(1, 40)).atoms);
        var cd: trading.oms.IntentGroup = .{ .first_intent_sequence = 1001, .count = 2 };
        for ([_]u128{ 40, 50 }, [_]u128{ 103, 105 }, 0..) |account, instrument, index| cd.members[index] = .{
            .intent_sequence = 1001 + index,
            .strategy_instance = 9,
            .portfolio = 10,
            .exchange_account = account,
            .operation = .place,
            .instrument = instrument,
            .quantity = 10000,
            .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
        };
        _ = try owner.apply(fixture.atGroup(46, .{ .identity = 1300, .payload = .{ .oms_intent_group = cd } }));
        try std.testing.expectEqual(@as(u16, 4), owner.shard.oms.order_count);
        try std.testing.expectEqual(@as(u8, 2), owner.shard.cycles.count);
        try exerciseDispatch(owner, 3);
        return;
    }
    if (scenario == .reverse_competition) return;
    if (scenario == .unknown) {
        for ([_]u128{ 20, 30 }, 0..) |account, index| {
            var batch: trading.oms.DispatchBatch = .{ .count = 1 };
            batch.items[0] = .{ .command_id = index + 1, .state = .unknown };
            _ = try owner.apply(fixture.atGroup(46, .{ .identity = 1400 + index, .account_scope = account, .payload = .{ .oms_dispatch_batch = batch } }));
            try std.testing.expectEqual(trading.oms.OrderState.unknown, owner.shard.oms.orderById(index + 1).?.state);
            try std.testing.expect((try owner.shard.oms.reservationsForAccount(1, account)).atoms > 0);
        }
        try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
        try exerciseDispatch(owner, 1);
        return;
    }
    if (scenario == .safety_cancel) {
        var cancellation: trading.oms.IntentGroup = .{ .first_intent_sequence = 10001, .count = 2 };
        for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, [_]u64{ 1, 21 }, 0..) |account, instrument, venue, index| {
            const order = owner.shard.oms.orderById(index + 1).?;
            var report = fixture.canonicalAt(46, 2, .{ .execution_report = .{
                .identity = 1,
                .order = order.id,
                .client_order_id = order.client_order_id,
                .instrument = instrument,
                .exchange_account = account,
                .revision = 1,
                .status = .accepted,
                .cumulative_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 0 },
                .remaining_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 10000 },
            } });
            report.venue.envelope.exchange_account = account;
            report.venue.envelope.venue = venue;
            _ = try owner.apply(report);
            cancellation.members[index] = .{ .intent_sequence = 10001 + index, .strategy_instance = 9, .portfolio = 10, .exchange_account = account, .operation = .cancel, .instrument = instrument, .target_order_id = order.id, .expected_revision = 1 };
        }
        try owner.checkpoint();
        var rejected: usize = 0;
        while (rejected < 128) : (rejected += 1) {
            var risk_group: trading.oms.IntentGroup = .{ .first_intent_sequence = 101 + 2 * rejected, .count = 2 };
            for ([_]u128{ 20, 30 }, [_]u128{ 103, 104 }, 0..) |account, instrument, index| risk_group.members[index] = .{
                .intent_sequence = risk_group.first_intent_sequence + index,
                .strategy_instance = 9,
                .portfolio = 10,
                .exchange_account = account,
                .operation = .place,
                .instrument = instrument,
                .quantity = 200000,
                .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
            };
            const before = owner.shard.canonicalStateDigest();
            _ = owner.apply(fixture.atGroup(47, .{ .identity = 3000 + rejected, .payload = .{ .oms_intent_group = risk_group } })) catch |err| {
                try std.testing.expectEqual(error.AdmissionCapacity, err);
                try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
                break;
            };
            try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
        }
        try std.testing.expect(rejected > 0 and rejected < 128);
        try std.testing.expect(!owner.closed);
        _ = try owner.apply(fixture.atGroup(47, .{ .identity = 1299, .payload = .{ .oms_intent_group = cancellation } }));
        try std.testing.expectEqual(@as(u16, 4), owner.shard.oms.command_history_count);
        try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
        try std.testing.expectEqual(trading.oms.OrderState.pending_cancel, owner.shard.oms.orderById(1).?.state);
        try std.testing.expectEqual(trading.oms.OrderState.pending_cancel, owner.shard.oms.orderById(2).?.state);
        try exerciseDispatch(owner, 3);
        return;
    }
    if (!joint) {
        var group: trading.oms.IntentGroup = .{ .first_intent_sequence = 1, .count = 2 };
        for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| group.members[index] = .{
            .intent_sequence = index + 1,
            .strategy_instance = 9,
            .portfolio = 10,
            .exchange_account = account,
            .operation = .place,
            .instrument = instrument,
            .quantity = 10000,
            .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
        };
        _ = try owner.apply(fixture.atGroup(45, .{ .identity = 1200, .payload = .{ .oms_intent_group = group } }));
        try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
    }
    if (scenario == .capacity_load) {
        for ([_]u128{ 20, 30 }) |account| {
            const account_index: usize = if (account == 20) 0 else 1;
            const instrument: u128 = if (account == 20) 101 else 102;
            const venue: u64 = if (account == 20) 1 else 21;
            const order = owner.shard.oms.orderById(account_index + 1).?;
            var partial = fixture.canonicalAt(46, 2, .{ .fill = .{
                .identity = 10,
                .order = order.id,
                .client_order_id = order.client_order_id,
                .venue_order = try trading.canonical.VenueOrderRef.init(venue, "domain-order"),
                .venue_trade = try trading.canonical.VenueTradeRef.init(venue, "domain-partial"),
                .instrument = instrument,
                .exchange_account = account,
                .side = .buy,
                .quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 5000 },
                .price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
                .fee = .{ .asset = 1, .atoms = 0 },
                .venue_fill_time_utc_ns = fixture.atGroup(46, .{ .identity = 0, .payload = .recovery_completed }).core.source_time,
                .liquidity = .taker,
            } });
            partial.venue.envelope.exchange_account = account;
            partial.venue.envelope.venue = venue;
            _ = try owner.apply(partial);
            // Retain the account's economic frontier while half of its order is outstanding.
            for (0..14) |index| {
                _ = try owner.apply(fixture.atGroup(46, .{ .identity = 5000 + index, .account_scope = account, .payload = .{ .funding_settlement = .{ .settlement_id = index + 1, .amount_atoms = 0, .instrument = instrument } } }));
                if (index % 5 == 4) try owner.checkpoint();
            }
        }
        var candidate: trading.oms.IntentGroup = .{ .first_intent_sequence = 5001, .count = 2 };
        for ([_]u128{ 20, 30 }, [_]u128{ 103, 104 }, 0..) |account, instrument, index| candidate.members[index] = .{
            .intent_sequence = 5001 + index,
            .strategy_instance = 9,
            .portfolio = 10,
            .exchange_account = account,
            .instrument = instrument,
            .operation = .place,
            .quantity = 10000,
            .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
        };
        _ = try owner.apply(fixture.atGroup(46, .{ .identity = 6000, .payload = .{ .oms_intent_group = candidate } }));
        try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.admission_capacity_exhausted, owner.shard.last_reject_reason);
        try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
        try std.testing.expectEqual(@as(i128, 0), (try owner.shard.oms.reservationsForAccount(1, 20)).atoms - owner.shard.oms.orderById(1).?.reservation.atoms);
        try owner.checkpoint();
    }
    for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, [_]u64{ 1, 21 }, 0..) |account, instrument, venue, account_index| {
        const order = owner.shard.oms.orderById(account_index + 1).?;
        try std.testing.expectEqual(account, order.exchange_account);
        const fill: trading.canonical.Payload = .{ .fill = .{
            .identity = 1,
            .order = order.id,
            .client_order_id = order.client_order_id,
            .venue_order = try trading.canonical.VenueOrderRef.init(venue, "domain-order"),
            .venue_trade = try trading.canonical.VenueTradeRef.init(venue, "domain-fill"),
            .instrument = instrument,
            .exchange_account = account,
            .side = .buy,
            .quantity = .{ .instrument = instrument, .rules_version = 1, .lots = if (scenario == .capacity_load) 5000 else 10000 },
            .price = .{ .instrument = instrument, .rules_version = 1, .ticks = if (spot) 10 else 100 },
            .fee = if (scenario == .cycle_spot_carry_return and account == 20) .{ .asset = 0x425443, .atoms = 1 } else .{ .asset = 1, .atoms = 0 },
            .rebate = if (scenario == .cycle_spot_carry_return and account == 20) .{ .asset = 0x425443, .atoms = 1 } else null,
            .venue_fill_time_utc_ns = fixture.atGroup(46, .{ .identity = 0, .payload = .recovery_completed }).core.source_time,
            .liquidity = .taker,
        } };
        const report: trading.canonical.Payload = .{ .execution_report = .{ .identity = 2, .order = order.id, .client_order_id = order.client_order_id, .instrument = instrument, .exchange_account = account, .revision = 1, .status = .filled, .cumulative_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 10000 }, .remaining_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 0 } } };
        const events: [2]trading.canonical.Payload = if (account_index == 0) .{ fill, report } else .{ report, fill };
        for (events, 0..) |payload, index| {
            var event = fixture.canonicalAt(46, index + (if (scenario == .capacity_load) @as(usize, 3) else 2), payload);
            event.venue.envelope.exchange_account = account;
            event.venue.envelope.venue = venue;
            try applyAdapterInput(owner, event);
        }
        const state = owner.shard.accountState(account).?;
        try std.testing.expectEqual(@as(i64, 10000), try state.economic_projection.appliedCanonicalFillQuantity(order.id));
        try std.testing.expectEqual(@as(i64, 10000), state.economic_projection.portfolio.positionForInstrument(instrument).quantity);
    }
    try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
    try owner.checkpoint();
    var reopened: trading.oms.IntentGroup = .{ .first_intent_sequence = 99, .count = 2 };
    reopened.members[0] = .{ .intent_sequence = 99, .strategy_instance = 9, .portfolio = 10, .exchange_account = 20, .operation = .place, .instrument = 101, .quantity = 10000, .limit_price = .{ .instrument = 101, .rules_version = 1, .ticks = 100 } };
    reopened.members[1] = reopened.members[0];
    reopened.members[1].intent_sequence = 100;
    reopened.members[1].exchange_account = 30;
    reopened.members[1].instrument = 102;
    reopened.members[1].limit_price.instrument = 102;
    _ = try owner.apply(fixture.atGroup(47, .{ .identity = 1299, .payload = .{ .oms_intent_group = reopened } }));
    try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.instrument_occupied, owner.shard.last_reject_reason);
    try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
    if (scenario == .domain_history) try exerciseDomainHistory(owner);
    if (scenario == .capacity_load) {
        for ([_]u128{ 20, 30 }) |account| {
            const state = owner.shard.accountState(account).?;
            try std.testing.expectEqual(@as(u64, 16), state.open_economic_fact_count);
            try std.testing.expectEqual(@as(u8, 16), state.economic_projection.seen_count);
        }
        var reduction: trading.oms.IntentGroup = .{ .first_intent_sequence = 5901, .count = 2 };
        for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| reduction.members[index] = .{
            .intent_sequence = 5901 + index,
            .strategy_instance = 9,
            .portfolio = 10,
            .exchange_account = account,
            .instrument = instrument,
            .operation = .place,
            .side = .sell,
            .portfolio_reduce_only = true,
            .quantity = 1,
            .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
        };
        _ = try owner.apply(fixture.atGroup(47, .{ .identity = 6900, .payload = .{ .oms_intent_group = reduction } }));
        try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.admission_capacity_exhausted, owner.shard.last_reject_reason);
        try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
        try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.command_history_count);
        try owner.checkpoint();
        var rejected: usize = 0;
        while (rejected < 128) : (rejected += 1) {
            var group: trading.oms.IntentGroup = .{ .first_intent_sequence = 6001 + 2 * rejected, .count = 2 };
            for ([_]u128{ 20, 30 }, [_]u128{ 103, 104 }, 0..) |account, instrument, index| group.members[index] = .{
                .intent_sequence = group.first_intent_sequence + index,
                .strategy_instance = 9,
                .portfolio = 10,
                .exchange_account = account,
                .instrument = instrument,
                .operation = .place,
                .quantity = 10000,
                .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
            };
            const before = owner.shard.canonicalStateDigest();
            _ = owner.apply(fixture.atGroup(47, .{ .identity = 7000 + rejected, .payload = .{ .oms_intent_group = group } })) catch |err| {
                try std.testing.expectEqual(error.AdmissionCapacity, err);
                try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
                break;
            };
        }
        try std.testing.expect(rejected > 0 and rejected < 128);
        try owner.checkpoint();
        const persisted = try owner.store.recover(owner.io, owner.stream);
        std.debug.print("05a operational-frontier snapshot_bytes={d} rejected_groups={d} orders={d} commands={d} pinned={d}\n", .{
            persisted.snapshot.len, rejected, owner.shard.oms.order_count, owner.shard.oms.command_history_count, owner.shard.trace.pinned_len,
        });
    }
    if (scenario == .safety_reduce) try exerciseReductions(owner);
}

fn exerciseReductions(owner: *decision_writer.Owner) !void {
    var group: trading.oms.IntentGroup = .{ .first_intent_sequence = 1001, .count = 2 };
    for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| group.members[index] = .{
        .intent_sequence = 1001 + index,
        .strategy_instance = 9,
        .portfolio = 10,
        .exchange_account = account,
        .operation = .place,
        .instrument = instrument,
        .side = .sell,
        .portfolio_reduce_only = true,
        .quantity = 6000,
        .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
    };
    _ = try owner.apply(fixture.atGroup(48, .{ .identity = 5000, .payload = .{ .oms_intent_group = group } }));
    try std.testing.expectEqual(@as(u16, 4), owner.shard.oms.order_count);
    try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
    group.first_intent_sequence = 1003;
    group.members[0].intent_sequence = 1003;
    group.members[1].intent_sequence = 1004;
    group.members[0].quantity = 5000;
    group.members[1].quantity = 4000;
    _ = try owner.apply(fixture.atGroup(48, .{ .identity = 5001, .payload = .{ .oms_intent_group = group } }));
    try std.testing.expectEqual(@import("../../../trading/trading_shard_event.zig").RejectReason.portfolio_reduce_only_violation, owner.shard.last_reject_reason);
    try std.testing.expectEqual(@as(u16, 4), owner.shard.oms.order_count);
    group.first_intent_sequence = 1005;
    group.members[0].intent_sequence = 1005;
    group.members[1].intent_sequence = 1006;
    group.members[0].quantity = 4000;
    _ = try owner.apply(fixture.atGroup(48, .{ .identity = 5002, .payload = .{ .oms_intent_group = group } }));
    try std.testing.expectEqual(@as(u16, 6), owner.shard.oms.order_count);
    try std.testing.expectEqual(@as(u8, 1), owner.shard.cycles.count);
}

test "09a fee adjustment reverses currency independently and preserves original Fill" {
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const owner = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(owner);
    try decision_writer.Owner.bootstrapInto(owner, memory.interface(), undefined, .{ .domain = .decision_log, .id = 91 });
    try initializeForScenario(owner, .cycle_spot_zero);
    try exercisePartitionOrders(owner, .cycle_spot_zero);
    var event = feeEvent(owner, 1);
    const original = owner.shard.economic_projection.applied_fills[0];
    const cash = owner.shard.economic_projection.portfolio.settlement_balance_atoms;
    const base = owner.shard.economic_projection.portfolio.spotInventoryAtoms(0x425443);
    try applyAdapterInput(owner, event);
    event.venue.envelope.identity.sequence = 2;
    event.venue.event.fee_adjustment.identity = 9901;
    event.venue.event.fee_adjustment.source_version = 2;
    event.venue.event.fee_adjustment.previous_fee_version = 1;
    event.venue.event.fee_adjustment.new_fee = .{ .asset = 0x425443, .atoms = 1 };
    event.venue.event.fee_adjustment.source.sequence = 2;
    event.venue.event.fee_adjustment.source.digest = history.hash("base fee correction");
    event.venue.envelope.raw_evidence = event.venue.event.fee_adjustment.source;
    try applyAdapterInput(owner, event);
    try std.testing.expectEqual(cash, owner.shard.economic_projection.portfolio.settlement_balance_atoms);
    try std.testing.expectEqual(@as(i128, 0), owner.shard.economic_projection.portfolio.fee_atoms);
    try std.testing.expectEqual(base - 1, owner.shard.economic_projection.portfolio.spotInventoryAtoms(0x425443));
    try std.testing.expectEqual(@as(i128, 1), owner.shard.economic_projection.portfolio.base_fee_atoms);
    try std.testing.expectEqualDeep(original, owner.shard.economic_projection.applied_fills[0]);
    try owner.checkpoint();
    const recovered = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(recovered);
    try decision_writer.Owner.recoverInto(recovered, memory.interface(), undefined, owner.stream);
    try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &recovered.shard.canonicalStateDigest());
}

test "09a fee adjustment every append commit and checkpoint failure recovers complete economics" {
    const allocator = std.testing.allocator;
    // One fee fact plus one open-economics commitment; each record append is injected separately.
    for (0..4) |cut| {
        const memory = try allocator.create(durable.MemoryAdapter);
        defer allocator.destroy(memory);
        memory.* = .init();
        defer memory.deinit();
        const owner = try allocator.create(decision_writer.Owner);
        defer allocator.destroy(owner);
        const store = memory.interface();
        try decision_writer.Owner.bootstrapInto(owner, store, undefined, .{ .domain = .decision_log, .id = 91 });
        try initializeForScenario(owner, .joint);
        try exercisePartitionOrders(owner, .joint);
        try owner.checkpoint();
        const before = owner.shard.canonicalStateDigest();
        var failing = store.vtable.*;
        fault_remaining = if (cut < 2) cut + 1 else 1;
        if (cut < 2) failing.append = failNthAppend else if (cut == 2) failing.commit = failNthCommit else failing.publish = failPublish;
        if (cut == 3) {
            const barrier = owner.shard.authoritativeBarrier();
            try applyAdapterInput(owner, feeEvent(owner, 1));
            try std.testing.expectEqual(@as(u64, 2), owner.shard.authoritativeBarrier() - barrier);
        }
        owner.store = .{ .context = store.context, .vtable = &failing };
        if (cut == 3) try std.testing.expectError(error.DecisionLogUnavailable, owner.checkpoint()) else try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(feeEvent(owner, 1)));
        owner.store = store;
        try std.testing.expect(owner.closed);
        if (cut != 3) try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
        const recovered = try allocator.create(decision_writer.Owner);
        defer allocator.destroy(recovered);
        try decision_writer.Owner.recoverInto(recovered, store, undefined, owner.stream);
        try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &recovered.shard.canonicalStateDigest());
        try std.testing.expectEqual(@as(u8, if (cut == 3) 1 else 0), recovered.shard.economic_projection.fee_revision_count);
        try std.testing.expectEqual(@as(i128, if (cut == 3) 2 else 0), recovered.shard.economic_projection.portfolio.fee_atoms);
    }
}

fn feeEvent(owner: *decision_writer.Owner, sequence: u64) trading.CanonicalEvent {
    const adjustment: trading.canonical.Payload = .{ .fee_adjustment = .{
        .original = owner.shard.economic_projection.feeOrigin(1),
        .identity = 9900,
        .fill_identity = 1,
        .exchange_account = 20,
        .portfolio = 10,
        .strategy = 9,
        .cycle_first_sequence = 3,
        .source_version = 1,
        .previous_fee_version = 0,
        .new_fee = .{ .asset = 1, .atoms = 2 },
        .source = .{ .stream = 99, .sequence = 1, .digest = history.hash("fee adjustment evidence") },
        .effective_time_utc_ns = fixture.atGroup(47, .{ .identity = 0, .payload = .recovery_completed }).core.source_time,
    } };
    var event = fixture.canonicalAt(47, sequence, adjustment);
    event.venue.envelope.exchange_account = 20;
    event.venue.envelope.raw_evidence = adjustment.fee_adjustment.source;
    event.venue.envelope.identity.stream = 99;
    event.venue.envelope.source_stream = 99;
    return event;
}

fn exerciseFeeRevisions(owner: *decision_writer.Owner) !void {
    var event = feeEvent(owner, 1);
    const original_fill = owner.shard.economic_projection.applied_fills[0];
    const account_b = owner.shard.accountState(30).?.economic_projection.semanticDigest();
    const original_oms_quantity = owner.shard.oms.orderById(1).?.cumulative_quantity;
    const isolated = try std.testing.allocator.create(trading.TradingShard);
    defer std.testing.allocator.destroy(isolated);
    // Missing predecessors, ownership and source evidence each fail closed without changing money.
    for (0..7) |variant| {
        isolated.* = owner.shard;
        var invalid = event;
        switch (variant) {
            0 => invalid.venue.event.fee_adjustment.source_version = 2,
            1 => invalid.venue.event.fee_adjustment.previous_fee_version = 1,
            2 => invalid.venue.event.fee_adjustment.new_fee.atoms = -1,
            3 => invalid.venue.event.fee_adjustment.portfolio = 11,
            4 => invalid.venue.event.fee_adjustment.exchange_account = 30,
            5 => invalid.venue.envelope.raw_evidence.digest = history.hash("wrong raw source"),
            6 => invalid.venue.event.fee_adjustment.fill_identity = 999,
            else => unreachable,
        }
        const before = isolated.economic_projection.semanticDigest();
        var failed = false;
        _ = isolated.apply(invalid) catch {
            failed = true;
        };
        try std.testing.expect(failed);
        try std.testing.expectEqualSlices(u8, &before, &isolated.economic_projection.semanticDigest());
        try std.testing.expectEqual(@as(u64, 1), isolated.economic_fault_count);
        try std.testing.expect(isolated.oms.recovery_only);
    }
    // A valid revision is no authority to clear an already persisted economic fault.
    var after_fault = event;
    after_fault.venue.envelope.identity.sequence = 2;
    _ = try isolated.apply(after_fault);
    try std.testing.expectEqual(@as(u64, 1), isolated.economic_fault_count);
    try std.testing.expect(isolated.oms.recovery_only);
    try applyAdapterInput(owner, event);
    try std.testing.expectEqual(@as(i128, 2), owner.shard.economic_projection.portfolio.fee_atoms);
    const first = event;
    event.venue.envelope.identity.sequence = 2;
    event.venue.event.fee_adjustment.identity = 9901;
    event.venue.event.fee_adjustment.source_version = 2;
    event.venue.event.fee_adjustment.previous_fee_version = 1;
    event.venue.event.fee_adjustment.new_fee.atoms = 1;
    event.venue.event.fee_adjustment.source.sequence = 2;
    event.venue.event.fee_adjustment.source.digest = history.hash("fee revision two");
    event.venue.envelope.raw_evidence = event.venue.event.fee_adjustment.source;
    try applyAdapterInput(owner, event);
    const corrected = owner.shard.economic_projection.semanticDigest();
    var duplicate = first;
    duplicate.venue.envelope.identity.sequence = 3;
    try applyAdapterInput(owner, duplicate);
    try std.testing.expectEqualSlices(u8, &corrected, &owner.shard.economic_projection.semanticDigest());
    var original = fixture.canonicalAt(46, 2, .{ .fill = original_fill.source.canonical_fill.? });
    original.venue.envelope.exchange_account = 20;
    try applyAdapterInput(owner, original);
    try std.testing.expectEqualSlices(u8, &corrected, &owner.shard.economic_projection.semanticDigest());
    try std.testing.expectEqual(@as(i128, 1), owner.shard.economic_projection.portfolio.fee_atoms);
    try std.testing.expectEqualDeep(original_fill, owner.shard.economic_projection.applied_fills[0]);
    try std.testing.expectEqual(@as(i64, 10000), try owner.shard.economic_projection.appliedCanonicalFillQuantity(1));
    try std.testing.expectEqual(original_oms_quantity, owner.shard.oms.orderById(1).?.cumulative_quantity);
    try std.testing.expectEqualSlices(u8, &account_b, &owner.shard.accountState(30).?.economic_projection.semanticDigest());
    for (0..3) |variant| {
        isolated.* = owner.shard;
        var conflict = event;
        conflict.venue.envelope.identity.sequence = 4;
        switch (variant) {
            0 => conflict.venue.event.fee_adjustment.new_fee.atoms = 3,
            1 => {
                conflict.venue.event.fee_adjustment.identity = 9902;
                conflict.venue.event.fee_adjustment.fill_identity = 3;
            },
            2 => {
                conflict.venue.event.fee_adjustment.identity = 9902;
                conflict.venue.event.fee_adjustment.source_version = 1;
                conflict.venue.event.fee_adjustment.source.sequence = 3;
                conflict.venue.envelope.raw_evidence = conflict.venue.event.fee_adjustment.source;
            },
            else => unreachable,
        }
        var failed = false;
        _ = isolated.apply(conflict) catch {
            failed = true;
        };
        try std.testing.expect(failed);
        try std.testing.expectEqualSlices(u8, &corrected, &isolated.economic_projection.semanticDigest());
        try std.testing.expectEqual(@as(u64, 1), isolated.economic_fault_count);
    }
}

fn prepareCycleClosure(owner: *decision_writer.Owner, scenario: Scenario) !void {
    if (scenario == .cycle_spot_zero) {
        var correction = feeEvent(owner, 1);
        correction.venue.event.fee_adjustment.new_fee = .{ .asset = 0x425443, .atoms = 1 };
        try applyAdapterInput(owner, correction);
        correction.venue.envelope.identity.sequence = 2;
        correction.venue.event.fee_adjustment.identity += 1;
        correction.venue.event.fee_adjustment.source_version = 2;
        correction.venue.event.fee_adjustment.previous_fee_version = 1;
        correction.venue.event.fee_adjustment.new_fee.atoms = 0;
        correction.venue.event.fee_adjustment.source.sequence = 2;
        correction.venue.event.fee_adjustment.source.digest = history.hash("base fee refund before exit");
        correction.venue.envelope.raw_evidence = correction.venue.event.fee_adjustment.source;
        try applyAdapterInput(owner, correction);
    }
    if (scenario == .cycle_fee_adjustment) try exerciseFeeRevisions(owner);
    const spot = scenario == .cycle_spot_zero or scenario == .cycle_spot_residual or carrying(scenario);
    if (!spot) for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }) |account, instrument| {
        _ = try owner.apply(fixture.atGroup(47, .{ .identity = 9000, .account_scope = account, .payload = .{ .funding_settlement = .{ .settlement_id = 9000, .amount_atoms = 5, .instrument = instrument } } }));
    };
    try std.testing.expectError(error.CycleNotClosed, owner.shard.qualifyCycleClosure(9, 3));
    var reduction: trading.oms.IntentGroup = .{ .first_intent_sequence = 1001, .count = 2 };
    for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, 0..) |account, instrument, index| reduction.members[index] = .{
        .intent_sequence = 1001 + index,
        .strategy_instance = 9,
        .portfolio = 10,
        .exchange_account = account,
        .operation = .place,
        .instrument = instrument,
        .side = .sell,
        .portfolio_reduce_only = true,
        .quantity = 10000,
        .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = if (spot) 10 else 100 },
    };
    _ = try owner.apply(fixture.atGroup(48, .{ .identity = 5000, .payload = .{ .oms_intent_group = reduction } }));
    try std.testing.expectEqual(@as(u16, 4), owner.shard.oms.order_count);
    for ([_]u128{ 20, 30 }, [_]u128{ 101, 102 }, [_]u64{ 1, 21 }, 0..) |account, instrument, venue, index| {
        const order = owner.shard.oms.orderById(3 + index).?;
        const fill: trading.canonical.Payload = .{ .fill = .{
            .identity = 3,
            .order = order.id,
            .client_order_id = order.client_order_id,
            .venue_order = try trading.canonical.VenueOrderRef.init(venue, "domain-exit"),
            .venue_trade = try trading.canonical.VenueTradeRef.init(venue, "domain-exit-fill"),
            .instrument = instrument,
            .exchange_account = account,
            .side = .sell,
            .quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 10000 },
            .price = .{ .instrument = instrument, .rules_version = 1, .ticks = if (spot) 10 else 100 },
            .fee = .{ .asset = 1, .atoms = 0 },
            .liquidity = .taker,
            .rebate = if (scenario == .cycle_spot_residual or carrying(scenario)) .{ .asset = 0x425443, .atoms = 1 } else null,
            .venue_fill_time_utc_ns = fixture.atGroup(49, .{ .identity = 0, .payload = .recovery_completed }).core.source_time,
        } };
        const report: trading.canonical.Payload = .{ .execution_report = .{
            .identity = 4,
            .order = order.id,
            .client_order_id = order.client_order_id,
            .instrument = instrument,
            .exchange_account = account,
            .revision = 1,
            .status = .filled,
            .cumulative_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 10000 },
            .remaining_quantity = .{ .instrument = instrument, .rules_version = 1, .lots = 0 },
        } };
        const events: [2]trading.canonical.Payload = if (index == 0) .{ report, fill } else .{ fill, report };
        for (events, 0..) |payload, offset| {
            var event = fixture.canonicalAt(49, 4 + offset, payload);
            event.venue.envelope.exchange_account = account;
            event.venue.envelope.venue = venue;
            try applyAdapterInput(owner, event);
        }
    }
    try std.testing.expectError(error.CycleNotClosed, owner.shard.qualifyCycleClosure(9, 3));
    const gateway = try std.testing.allocator.create(@import("../../../execution/execution_gateway.zig").Gateway);
    defer std.testing.allocator.destroy(gateway);
    gateway.init();
    try gateway.bootstrapDurableDispatch(owner.store, owner.io, .{ .domain = .control, .id = 92 });
    for ([_]u128{ 20, 30 }) |account| try reconcileDomainAccount(owner, account, gateway);
}

fn exerciseClosedHistory(owner: *decision_writer.Owner) !void {
    const allocator = std.testing.allocator;
    const gateway = try allocator.create(@import("../../../execution/execution_gateway.zig").Gateway);
    defer allocator.destroy(gateway);
    gateway.init();
    try gateway.attachRecoveredDurableDispatch(owner.store, owner.io, .{ .domain = .control, .id = 92 });
    const fill = owner.shard.economic_projection.applied_fills[0].source.canonical_fill.?;
    const portfolio = owner.shard.economic_projection.portfolio;
    const exchange = owner.shard.economic_projection.exchange;
    _ = try owner.archiveFillHistory(1, gateway);
    try std.testing.expect(std.meta.eql(portfolio, owner.shard.economic_projection.portfolio));
    try std.testing.expect(std.meta.eql(exchange, owner.shard.economic_projection.exchange));
    const before = owner.shard.economic_projection.semanticDigest();
    var duplicate = fixture.canonicalAt(46, 2, .{ .fill = fill });
    duplicate.venue.envelope.exchange_account = 20;
    _ = try owner.apply(duplicate);
    try std.testing.expectEqualSlices(u8, &before, &owner.shard.economic_projection.semanticDigest());
    try std.testing.expectEqual(@as(i64, 10000), try owner.shard.economic_projection.appliedCanonicalFillQuantity(1));
}

fn verifyScopeRejections(shard: *trading.TradingShard) !void {
    const before = shard.canonicalStateDigest();
    const wrong_venue: trading.CorePayload = .{ .instrument_rules_activated = .{ .version = 1, .instrument_identity = 101, .quantity_denominator = 10000, .reservation_model = .leveraged, .product = .isolated_linear, .venue = 21 } };
    try std.testing.expectError(error.CanonicalScopeMismatch, shard.apply(fixture.atGroup(45, .{ .identity = 2000, .account_scope = 20, .payload = wrong_venue })));
    try std.testing.expectError(error.CanonicalScopeMismatch, shard.apply(fixture.atGroup(45, .{ .identity = 2001, .account_scope = 30, .payload = wrong_venue })));
    try std.testing.expectError(error.CanonicalScopeMismatch, shard.apply(fixture.atGroup(45, .{ .identity = 2002, .payload = .{ .mark_price = .{ .instrument = 101, .price_atoms = 100 } } })));
    try std.testing.expectError(error.InvalidVirtualPortfolio, shard.apply(fixture.atGroup(45, .{ .identity = 2003, .account_scope = 20, .payload = .{ .virtual_portfolio_activated = .{ .portfolio_identity = 11 } } })));
    var capability = shard.registryInstrument(101).?.capability.?;
    capability.environment = .demo;
    try std.testing.expectError(error.CanonicalScopeMismatch, shard.apply(fixture.atGroup(45, .{ .identity = 2004, .account_scope = 20, .payload = .{ .capability_profile_activation = capability } })));
    try std.testing.expectEqualSlices(u8, &before, &shard.canonicalStateDigest());
}

fn exerciseDomainHistory(owner: *decision_writer.Owner) !void {
    const gateway_module = @import("../../../execution/execution_gateway.zig");
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const gateway = try allocator.create(gateway_module.Gateway);
    defer allocator.destroy(gateway);
    gateway.init();
    try gateway.bootstrapDurableDispatch(memory.interface(), undefined, .{ .domain = .control, .id = 92 });
    const pinned = owner.shard.canonicalStateDigest();
    for ([_]u64{ 1, 2 }) |order_id| try std.testing.expectError(error.OrderArchivePinned, owner.archiveTerminalOrder(order_id, gateway));
    try std.testing.expectError(error.FillArchivePinned, owner.archiveFillHistory(1, gateway));
    try std.testing.expectEqualSlices(u8, &pinned, &owner.shard.canonicalStateDigest());
    for ([_]u128{ 20, 30 }) |account| {
        const funding = fixture.atGroup(45, .{ .identity = 2001, .account_scope = account, .payload = .{ .funding_settlement = .{ .settlement_id = 1, .amount_atoms = 5 } } });
        _ = try owner.apply(funding);
        _ = try owner.archiveFundingHistoryForAccount(account, 1, gateway);
        const before = owner.shard.accountState(account).?.economic_projection.digest();
        _ = try owner.apply(funding);
        try std.testing.expectEqualSlices(u8, &before, &owner.shard.accountState(account).?.economic_projection.digest());
        try std.testing.expectEqual(@as(u8, 0), owner.shard.accountState(account).?.economic_projection.applied_funding_count);
        try reconcileDomainAccount(owner, account, gateway);
        try owner.checkpoint();
    }
    try std.testing.expectEqual(@as(i128, 405), owner.shard.accountState(20).?.economic_projection.portfolio.settlement_balance_atoms);
    try std.testing.expectEqual(@as(i128, 605), owner.shard.accountState(30).?.economic_projection.portfolio.settlement_balance_atoms);
    const root = owner.shard.business_history_root.?;
    try std.testing.expectEqual(@as(std.meta.Tag(history.OriginScope), .decision_domain), std.meta.activeTag(root.origin.scope));
    _ = try owner.archiveControlHistory(gateway);
    try std.testing.expect(owner.shard.business_history_root.?.generation > root.generation);
}

pub fn reconcileDomainAccount(owner: *decision_writer.Owner, account: u128, gateway: *@import("../../../execution/execution_gateway.zig").Gateway) !void {
    if (account == owner.shard.exchange_account_identity) return reconcileAccountView(owner, account, gateway, &owner.shard);
    for (owner.shard.secondary_accounts[0..owner.shard.secondary_account_count]) |*partition| {
        if (partition.identity == account) return reconcileAccountView(owner, account, gateway, &partition.state);
    }
    return error.InvalidAccountView;
}

noinline fn reconcileAccountView(owner: *decision_writer.Owner, account: u128, gateway: *@import("../../../execution/execution_gateway.zig").Gateway, state: anytype) !void {
    const cursor = state.reconciliation_cursor;
    const window_id: u128 = if (cursor) |prior| prior.identity + 1 else 10000;
    const round: u64 = @intCast(window_id - 10000);
    const source_sequence = 10 + round * 3;
    var evidence: trading.canonical.AccountEconomicEvidence = .{
        .exchange_account = account,
        .scope = .spot_and_isolated_linear,
        .from_utc_ns = if (cursor) |prior| prior.through_utc_ns else state.economic_baseline_utc_ns,
        .through_utc_ns = 1,
        .source = .{ .stream = 7, .sequence = source_sequence, .digest = history.hash("complete account after") },
        .before_source = .{ .stream = 7, .sequence = source_sequence - 2, .digest = history.hash("complete account before") },
        .balance_count = if (cursor) |prior| prior.balance_count else state.economic_baseline_balance_count,
        .before_balance_count = if (cursor) |prior| prior.balance_count else state.economic_baseline_balance_count,
        .before_balances = if (cursor) |prior| prior.balances else state.economic_baseline_balances,
        .covered_economic_fact_count = @intCast(state.open_economic_fact_count),
        .query_count = 1,
        .bills_complete = true,
        .bill_chain_digest = history.hash("all bills in exact interval"),
    };
    for (evidence.before_balances[0..evidence.before_balance_count], 0..) |balance, index| {
        evidence.balances[index] = .{ .asset = balance.asset, .atoms = if (balance.asset == state.economic_projection.settlement_asset) state.economic_projection.exchange.settlement_balance_atoms else if (state.economic_projection.exchange.nativeAsset(balance.asset)) |native| native.balance_atoms else 0 };
        evidence.asset_versions[index] = 1;
    }
    if (state.economic_projection.base_asset != 0 and cursor == null) {
        const base = state.economic_projection.base_asset;
        const index = evidence.balance_count;
        evidence.before_balances[index] = .{ .asset = base, .atoms = 0 };
        evidence.balances[index] = .{ .asset = base, .atoms = state.economic_projection.exchange.spotInventoryAtoms(base) };
        evidence.asset_versions[index] = 1;
        evidence.balance_count += 1;
        evidence.before_balance_count += 1;
    }
    for (state.open_economic_facts[0..@intCast(state.open_economic_fact_count)], 0..) |fact, index|
        evidence.facts[index] = .{ .identity = fact.identity, .kind = fact.kind, .digest = fact.digest, .fee_confirmed = true };
    evidence.query_sources[0] = .{ .stream = 7, .sequence = source_sequence - 1, .digest = history.hash("complete account bills") };
    var window = fixture.canonicalAt(60 + round * 10, source_sequence, .{ .account_reconciliation_result = .{ .identity = window_id, .complete = true, .account_economics = evidence } });
    window.venue.envelope.identity.stream = 7;
    window.venue.envelope.source_stream = 7;
    window.venue.envelope.exchange_account = account;
    window.venue.envelope.venue = if (account == 20) 1 else 21;
    window.venue.envelope.raw_evidence = evidence.source;
    for (owner.shard.oms.orders[0..owner.shard.oms.order_count]) |order| {
        if (order.exchange_account == account and order.terminal_observed_at_utc_ns > window.venue.envelope.times.source_utc_ns.?) {
            window.venue.envelope.times.source_utc_ns = order.terminal_observed_at_utc_ns;
            window.venue.envelope.times.receive_utc_ns = order.terminal_observed_at_utc_ns;
            window.venue.envelope.times.audit_utc_ns = order.terminal_observed_at_utc_ns;
        }
    }
    window.venue.event.account_reconciliation_result.account_economics.?.through_utc_ns = window.venue.envelope.times.source_utc_ns.?;
    try applyAdapterInput(owner, window);
    const after = state;
    try std.testing.expectEqual(@as(u64, 0), after.economic_fault_count);
    try std.testing.expect(after.pending_reconciliation_window != null);
    try std.testing.expect(!owner.shard.history_conflict_latched);
    try std.testing.expectEqual(@as(u64, 0), after.open_economic_unknown_time_count);
    _ = try owner.archiveReconciliationWindowHistoryForAccount(account, window_id, gateway);
    try std.testing.expectEqual(@as(u64, 0), state.open_economic_fact_count);
}

fn failNthAppend(context: *anyopaque, io: std.Io, request: durable.Append) anyerror!void {
    if (fault_remaining == 1) return error.InjectedEio;
    fault_remaining -= 1;
    const memory: *durable.MemoryAdapter = @ptrCast(@alignCast(context));
    try memory.interface().append(io, request);
}
fn failNthCommit(context: *anyopaque, io: std.Io, stream: durable.StreamIdentity, barrier: u64) anyerror!void {
    if (fault_remaining == 1) return error.InjectedEio;
    fault_remaining -= 1;
    const memory: *durable.MemoryAdapter = @ptrCast(@alignCast(context));
    try memory.interface().commit(io, stream, barrier);
}
fn exerciseFailedGroup(owner: *decision_writer.Owner, input: trading.CanonicalEvent, at_commit: bool) !void {
    const store = owner.store;
    var failing = store.vtable.*;
    if (at_commit) failing.commit = failNthCommit else failing.append = failNthAppend;
    owner.store = .{ .context = store.context, .vtable = &failing };
    defer owner.store = store;
    try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(input));
    try std.testing.expect(owner.closed);
    try std.testing.expectEqual(@as(u16, 0), owner.shard.oms.order_count);
    try std.testing.expectEqual(@as(u8, 0), owner.shard.cycles.count);
    const recovered = try std.testing.allocator.create(decision_writer.Owner);
    defer std.testing.allocator.destroy(recovered);
    try decision_writer.Owner.recoverInto(recovered, store, undefined, owner.stream);
    try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &recovered.shard.canonicalStateDigest());
    try std.testing.expectEqual(@as(u16, 0), recovered.shard.oms.command_history_count);
    try std.testing.expectEqual(@as(i128, 0), (try recovered.shard.oms.reservationsForAccount(1, 20)).atoms);
    try std.testing.expectEqual(@as(i128, 0), (try recovered.shard.oms.reservationsForAccount(1, 30)).atoms);
    const physical = try store.recover(undefined, owner.stream);
    if (physical.last_sequence > physical.committed_barrier) try std.testing.expect(recovered.closed);
}

const CountingAdapter = struct {
    sends: usize = 0,
    account: u128,
    pending: ?trading.canonical.AdapterOutputBatch = null,
    fn adapter(self: *@This()) @import("../../../execution/venue_adapter.zig").VenueAdapter {
        return .{ .ptr = self, .vtable = &.{ .start = start, .try_send = send, .try_drain = drain, .stop = stop } };
    }
    fn start(_: *anyopaque, _: @import("../../../execution/venue_adapter.zig").VenueConfig) @import("../../../execution/venue_adapter.zig").StartError!void {}
    fn send(ptr: *anyopaque, request: trading.canonical.AdapterRequest) @import("../../../execution/venue_adapter.zig").SendError!@import("../../../execution/venue_adapter.zig").SendResult {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        std.debug.assert(request.order_command.exchange_account == self.account);
        self.sends += 1;
        return .accepted;
    }
    fn drain(ptr: *anyopaque) @import("../../../execution/venue_adapter.zig").DrainError!?trading.canonical.AdapterOutputBatch {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        const output = self.pending;
        self.pending = null;
        return output;
    }
    fn stop(_: *anyopaque, _: @import("../../../execution/venue_adapter.zig").DrainDeadline) @import("../../../execution/venue_adapter.zig").StopError!void {}
};

fn applyAdapterInput(owner: *decision_writer.Owner, input: trading.CanonicalEvent) !void {
    var batch: trading.canonical.AdapterOutputBatch = .{};
    try batch.append(input.venue);
    var implementation: CountingAdapter = .{ .account = input.venue.envelope.exchange_account.?, .pending = batch };
    var adapter = implementation.adapter();
    try owner.applyAdapterBatch((try adapter.tryDrain()).?);
    try std.testing.expect((try adapter.tryDrain()) == null);
}

fn exerciseDispatch(owner: *decision_writer.Owner, first_command: u64) !void {
    const gateway_module = @import("../../../execution/execution_gateway.zig");
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const gateway = try allocator.create(gateway_module.Gateway);
    defer allocator.destroy(gateway);
    gateway.init();
    try gateway.bootstrapDurableDispatch(memory.interface(), undefined, .{ .domain = .control, .id = 92 });
    var adapters = [_]CountingAdapter{ .{ .account = 20 }, .{ .account = 30 }, .{ .account = 40 }, .{ .account = 50 } };
    const selected_accounts = owner.shard.deployment.accounts[0..owner.shard.deployment.account_count];
    for (adapters[0..selected_accounts.len], selected_accounts) |*adapter, configured| try gateway.add(.{
        .account = adapter.account,
        .adapter = adapter.adapter(),
        .venue_identity = configured.venue,
        .capability = .{ .version = 1, .rules_version = 1, .config_version = 1, .session = 1 },
        .supported_products = gateway_module.productMask(.isolated_linear) | gateway_module.productMask(.spot),
    });
    const view = try allocator.create(trading.TradingShard);
    defer allocator.destroy(view);
    for (owner.shard.oms.command_history[0..owner.shard.oms.command_history_count]) |command| {
        try owner.shard.copyAccountViewInto(view, command.authority.exchange_account);
        try gateway.observeAuthorityFromShard(&owner.shard, .{
            .account = command.authority.exchange_account,
            .effective_trading_authority = view.operational_state.effectiveTradingAuthority(),
            .reservation_identity = command.reservation_identity,
            .reservation = command.reservation,
            .primary_lease_expires_at_monotonic_ns = 100 * std.time.ns_per_s,
            .fencing_token = 1,
            .exchange_position = view.currentNetExchangePosition(command.instrument).?,
            .authority_barrier = owner.shard.authoritativeBarrier(),
        });
    }
    const now = owner.shard.oms.findCommand(first_command).?.authority.dispatch_deadline_monotonic_ns - std.time.ns_per_s;
    const original = owner.shard.oms.findCommand(first_command).?;
    const closed_cycle = owner.shard.cycles.completed(original.strategy_instance, @intCast(original.authority.cycle.identity)) != null;
    try std.testing.expectError(error.NotSent, gateway.sendFromShard(&owner.shard, first_command, now));
    try gateway.pinDeploymentDigest(owner.shard.deployment.header.?.expected_digest);
    try std.testing.expectError(error.ImmutableDeploymentConfiguration, gateway.pinDeploymentDigest(@splat(99)));
    for ([_]u64{ first_command, first_command + 1 }) |command_id| {
        if (closed_cycle or owner.shard.oms.orderById(owner.shard.oms.findCommand(command_id).?.order_id).?.state == .unknown) {
            try std.testing.expectError(error.NotSent, gateway.sendFromShard(&owner.shard, command_id, now));
        } else {
            try std.testing.expectEqual(@import("../../../execution/venue_adapter.zig").SendResult.accepted, try gateway.sendFromShard(&owner.shard, command_id, now));
            try std.testing.expect(gateway.acceptedClientOrderIdFromShard(&owner.shard, command_id) != null);
        }
    }
    for (adapters[0..selected_accounts.len]) |adapter| {
        var expected: usize = 0;
        for ([_]u64{ first_command, first_command + 1 }) |command_id|
            if (!closed_cycle and owner.shard.oms.findCommand(command_id).?.authority.exchange_account == adapter.account and owner.shard.oms.orderById(owner.shard.oms.findCommand(command_id).?.order_id).?.state != .unknown) {
                expected += 1;
            };
        try std.testing.expectEqual(expected, adapter.sends);
    }
}

fn exerciseSharedBudget(owner: *decision_writer.Owner) !void {
    const reasons = @import("../../../trading/trading_shard_event.zig").RejectReason;
    for ([_]u128{ 101, 103 }) |instrument| {
        _ = try owner.apply(fixture.atGroup(45, .{ .identity = @intCast(1300 + instrument), .account_scope = 20, .payload = .{ .margin_rules_activated = .{
            .version = 2,
            .instrument = instrument,
            .venue_initial_margin_ppm = 1_000_000,
            .internal_initial_margin_ppm = 1_000_000,
            .internal_maintenance_margin_ppm = 1,
            .fee_ppm = 0,
        } } }));
    }
    var group: trading.oms.IntentGroup = .{ .first_intent_sequence = 1, .count = 2 };
    for ([_]u128{ 101, 103 }, [_]i64{ 6000, 5000 }, 0..) |instrument, quantity, index| group.members[index] = .{
        .intent_sequence = index + 1,
        .strategy_instance = 9,
        .portfolio = 10,
        .exchange_account = 20,
        .operation = .place,
        .instrument = instrument,
        .quantity = quantity,
        .limit_price = .{ .instrument = instrument, .rules_version = 1, .ticks = 100 },
    };
    _ = try owner.apply(fixture.atGroup(46, .{ .identity = 1500, .account_scope = 20, .payload = .{ .oms_intent_group = group } }));
    try std.testing.expectEqual(reasons.strategy_limit_exceeded, owner.shard.last_reject_reason);
    try std.testing.expectEqual(@as(u16, 0), owner.shard.oms.order_count);
    try std.testing.expectEqual(@as(u8, 0), owner.shard.cycles.count);
    group.members[1] = group.members[0];
    group.members[1].intent_sequence = 4;
    group.members[1].exchange_account = 30;
    group.members[1].instrument = 102;
    group.members[1].limit_price.instrument = 102;
    group.members[1].quantity = 1;
    group.first_intent_sequence = 3;
    group.members[0].intent_sequence = 3;
    group.members[0].quantity = 7000;
    _ = try owner.apply(fixture.atGroup(46, .{ .identity = 1501, .payload = .{ .oms_intent_group = group } }));
    try std.testing.expectEqual(@as(i128, 70), (try owner.shard.oms.reservationsForAccount(1, 20)).atoms);
    group.first_intent_sequence = 5;
    group.members[0].intent_sequence = 5;
    group.members[1].intent_sequence = 6;
    group.members[1].instrument = 104;
    group.members[1].limit_price.instrument = 104;
    group.members[0].instrument = 103;
    group.members[0].limit_price.instrument = 103;
    group.members[0].quantity = 4000;
    _ = try owner.apply(fixture.atGroup(46, .{ .identity = 1502, .payload = .{ .oms_intent_group = group } }));
    try std.testing.expectEqual(reasons.strategy_limit_exceeded, owner.shard.last_reject_reason);
    try std.testing.expectEqual(@as(u16, 2), owner.shard.oms.order_count);
    try std.testing.expectEqual(@as(i128, 70), (try owner.shard.oms.reservationsForAccount(1, 20)).atoms);
    group.first_intent_sequence = 7;
    group.members[0].intent_sequence = 7;
    group.members[1].intent_sequence = 8;
    group.members[0].quantity = 3000;
    _ = try owner.apply(fixture.atGroup(46, .{ .identity = 1503, .payload = .{ .oms_intent_group = group } }));
    try std.testing.expectEqual(@as(u16, 4), owner.shard.oms.order_count);
    try std.testing.expectEqual(@as(i128, 100), (try owner.shard.oms.reservationsForAccount(1, 20)).atoms);
    try std.testing.expectEqual(@as(i128, 4), (try owner.shard.oms.reservationsForAccount(1, 30)).atoms);
}

test "05a domain history distinguishes equal command identities by account and configuration" {
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const origin: history.Origin = .{ .stream = .{ .domain = .decision_log, .id = 91 }, .account = 0, .scope = .{ .decision_domain = .{ .identity = 1, .deployment = 7, .epoch = 1, .configuration_digest = @splat(1) } } };
    const records = [_]history.Record{ .{ .bytes = "account A", .payload_digest = history.hash("account A") }, .{ .bytes = "account B", .payload_digest = history.hash("account B") } };
    const entries = [_]history.Entry{ .{ .key = .{ .origin = origin, .account = 20, .identity = .{ .command = 1 } }, .record_index = 0 }, .{ .key = .{ .origin = origin, .account = 30, .identity = .{ .command = 1 } }, .record_index = 1 } };
    const receipt = try memory.interface().publishOrderHistory(undefined, .{ .origin = origin, .barrier = 1, .epoch = 1, .qualification_digest = @splat(2), .records = &records, .entries = &entries });
    for (entries, records) |entry, record| {
        const request: history.LookupRequest = .{ .pending_id = 1, .key = entry.key, .candidate_payload_digest = record.payload_digest, .original_input_digest = @splat(3), .root_digest = receipt.root.root_digest, .epoch = 1, .barrier = 1 };
        const result = try memory.interface().queryOrderHistory(undefined, request);
        try std.testing.expectEqual(history.Verdict.same, try history.verifyResult(request, &result.proof, receipt.root));
        var wrong = request;
        wrong.key.account = if (entry.key.account == 20) 30 else 20;
        try std.testing.expectError(error.InvalidHistoryProof, history.verifyResult(wrong, &result.proof, receipt.root));
        wrong = request;
        wrong.key.origin.scope.decision_domain.configuration_digest = @splat(4);
        try std.testing.expectError(error.InvalidHistoryProof, history.verifyResult(wrong, &result.proof, receipt.root));
    }
    try std.testing.expectError(error.InvalidHistoryKey, history.encodeKey(.{ .origin = origin, .identity = .{ .command = 1 } }));
    _ = try history.encodeKey(.{ .origin = origin, .identity = .{ .group = .{ .strategy = 9, .first_sequence = 1 } } });
}

test "05a complete global budgets survive public stable snapshot and replay" {
    const allocator = std.testing.allocator;
    const shard = try allocator.create(trading.TradingShard);
    defer allocator.destroy(shard);
    shard.* = .{};
    const log = try allocator.create(trading.journal.Journal);
    defer allocator.destroy(log);
    log.* = trading.journal.Journal.init();
    const rows = try configurationRows();
    for (rows, 0..) |row, index| _ = try trading.applyStable(shard, log, .{ .core = .{ .identity = index + 1, .payload = .{ .deployment_configuration = row } } });
    try std.testing.expect(shard.deployment.sealed);
    try std.testing.expectEqual(@as(?i128, 60), shard.deployment.sliceLimit(20, 1, 1));
    try std.testing.expectEqual(@as(?i128, 40), shard.deployment.sliceLimit(30, 1, 1));
    const recovered = try allocator.create(trading.TradingShard);
    defer allocator.destroy(recovered);
    const bytes = try allocator.alloc(u8, 32 * 1024 * 1024);
    defer allocator.free(bytes);
    try log.seal();
    _ = try trading.TradingShard.restoreSnapshotInto(recovered, try shard.snapshot(log, log.last_sequence, bytes));
    try std.testing.expectEqualSlices(u8, &shard.canonicalStateDigest(), &recovered.canonicalStateDigest());
}

test "05a global over-allocation and duplicate account instrument owners fail atomically" {
    const allocator = std.testing.allocator;
    const shard = try allocator.create(trading.TradingShard);
    defer allocator.destroy(shard);
    const cases = [_]anyerror{ error.GlobalBudgetOversubscribed, error.ConflictingDeploymentOwnership, error.AccountBudgetOversubscribed, error.DeploymentDigestMismatch, error.Overflow, error.ConflictingDeploymentOwnership };
    for (cases, 0..) |expected, variant| {
        shard.* = .{};
        var rows = try configurationRows();
        switch (variant) {
            0 => rows[6].account_limit.atoms = 41,
            1 => rows[8].ownership = rows[7].ownership,
            2 => rows[10].slice.atoms = 41,
            3 => rows[0].begin.expected_digest = @splat(2),
            4 => {
                rows[4].asset_limit.atoms = std.math.maxInt(i128);
                rows[5].account_limit.atoms = std.math.maxInt(i128);
                rows[6].account_limit.atoms = 1;
            },
            5 => {
                rows[0].begin.domain_count = 2;
                rows[8].ownership = .{ .account = 20, .instrument = 101, .domain = 2 };
            },
            else => unreachable,
        }
        for (rows[0 .. rows.len - 1], 0..) |row, index| _ = try shard.apply(.{ .core = .{ .identity = index + 1, .payload = .{ .deployment_configuration = row } } });
        if (variant == 5) _ = try shard.apply(.{ .core = .{ .identity = 100, .payload = .{ .deployment_configuration = .{ .domain = .{ .identity = 2, .stream = 92, .portfolio = 11 } } } } });
        const before = shard.canonicalStateDigest();
        try std.testing.expectError(expected, shard.apply(.{ .core = .{ .identity = 12, .payload = .{ .deployment_configuration = .seal } } }));
        try std.testing.expect(!shard.deployment.sealed);
        try std.testing.expectEqualSlices(u8, &before, &shard.canonicalStateDigest());
    }
}

test "05a incomplete deployment cannot publish a budget or admit legacy account configuration" {
    const shard = try std.testing.allocator.create(trading.TradingShard);
    defer std.testing.allocator.destroy(shard);
    shard.* = .{};
    _ = try shard.apply(.{ .core = .{ .identity = 1, .payload = .{ .deployment_configuration = .{ .begin = .{
        .identity = 7,
        .epoch = 1,
        .domain_count = 1,
        .account_count = 2,
        .asset_count = 1,
        .account_limit_count = 2,
        .ownership_count = 2,
        .slice_count = 2,
        .expected_digest = @splat(1),
    } } } } });
    try std.testing.expect(!shard.deployment.sealed);
    const before = shard.canonicalStateDigest();
    try std.testing.expectError(error.IncompleteDeploymentConfiguration, shard.apply(.{ .core = .{ .identity = 2, .payload = .{ .deployment_configuration = .seal } } }));
    try std.testing.expectEqualSlices(u8, &before, &shard.canonicalStateDigest());
    try std.testing.expectError(error.DeploymentConfigurationRequired, shard.apply(.{ .core = .{ .identity = 3, .payload = .{ .account_configuration = .{ .exchange_account_identity = 2 } } } }));
}

test "05a Owner requires an independently pinned complete deployment digest before commit" {
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const owner = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(owner);
    try decision_writer.Owner.bootstrapInto(owner, memory.interface(), undefined, .{ .domain = .decision_log, .id = 91 });
    const rows = try configurationRows();
    const begin: trading.CanonicalEvent = .{ .core = .{ .identity = 1, .payload = .{ .deployment_configuration = rows[0] } } };
    try std.testing.expectError(error.DeploymentAnchorRequired, owner.apply(begin));
    try std.testing.expectEqual(@as(u64, 0), owner.shard.authoritativeBarrier());
    try owner.pinDeploymentDigest(rows[0].begin.expected_digest);
    for (rows, 0..) |row, index| _ = try owner.apply(.{ .core = .{ .identity = index + 1, .payload = .{ .deployment_configuration = row } } });
    try std.testing.expect(owner.shard.deployment.sealed);
    try std.testing.expectError(error.ImmutableDeploymentConfiguration, owner.pinDeploymentDigest(@splat(2)));
    try std.testing.expectError(error.InvalidDecisionDomain, owner.apply(.{ .core = .{ .identity = 13, .payload = .{ .decision_domain_bound = .{ .domain = 1, .stream = 92 } } } }));
    try owner.sealBootstrap();
    const recovered = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(recovered);
    try decision_writer.Owner.recoverInto(recovered, memory.interface(), undefined, owner.stream);
    try std.testing.expect(recovered.shard.deployment.sealed);
    try std.testing.expect(recovered.deployment_anchor == null);
    try recovered.pinDeploymentDigest(rows[0].begin.expected_digest);
    try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &recovered.shard.canonicalStateDigest());
}

fn failPublish(_: *anyopaque, _: std.Io, _: durable.StreamIdentity, _: u64, _: []const u8) anyerror!void {
    return error.InjectedEio;
}
fn failAppend(_: *anyopaque, _: std.Io, _: durable.Append) anyerror!void {
    return error.InjectedEio;
}
fn failCommit(_: *anyopaque, _: std.Io, _: durable.StreamIdentity, _: u64) anyerror!void {
    return error.InjectedEio;
}

test "05a uncommitted deployment seal never publishes and orphan tail remains closed" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |at_commit| {
        const memory = try allocator.create(durable.MemoryAdapter);
        defer allocator.destroy(memory);
        memory.* = .init();
        defer memory.deinit();
        const owner = try allocator.create(decision_writer.Owner);
        defer allocator.destroy(owner);
        const store = memory.interface();
        try decision_writer.Owner.bootstrapInto(owner, store, undefined, .{ .domain = .decision_log, .id = 91 });
        const rows = try configurationRows();
        try owner.pinDeploymentDigest(rows[0].begin.expected_digest);
        for (rows[0 .. rows.len - 1], 0..) |row, index| _ = try owner.apply(.{ .core = .{ .identity = index + 1, .payload = .{ .deployment_configuration = row } } });
        try owner.sealBootstrap();
        const before = owner.shard.canonicalStateDigest();
        var failing = store.vtable.*;
        if (at_commit) failing.commit = failCommit else failing.append = failAppend;
        owner.store = .{ .context = store.context, .vtable = &failing };
        try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(.{ .core = .{ .identity = 99, .payload = .{ .deployment_configuration = .seal } } }));
        try std.testing.expect(owner.closed);
        try std.testing.expect(!owner.shard.deployment.sealed);
        try std.testing.expectEqualSlices(u8, &before, &owner.shard.canonicalStateDigest());
        const recovered = try allocator.create(decision_writer.Owner);
        defer allocator.destroy(recovered);
        try decision_writer.Owner.recoverInto(recovered, store, undefined, owner.stream);
        try std.testing.expectEqualSlices(u8, &before, &recovered.shard.canonicalStateDigest());
        try std.testing.expect(!recovered.shard.deployment.sealed);
        try std.testing.expectEqual(at_commit, recovered.closed);
        const physical = try store.recover(undefined, owner.stream);
        try std.testing.expectEqual(at_commit, physical.last_sequence > physical.committed_barrier);
        if (at_commit) try std.testing.expectError(error.DecisionLogUnavailable, recovered.apply(.{ .core = .{ .identity = 100, .payload = .{ .deployment_configuration = .seal } } }));
    }
}

test "05a maximum complete deployment installs across checkpoints and is immutable after recovery" {
    const allocator = std.testing.allocator;
    const configuration = try allocator.create(allocation.Configuration);
    defer allocator.destroy(configuration);
    configuration.* = .{};
    try configuration.apply(.{ .begin = .{ .identity = 77, .epoch = 1, .domain_count = 4, .account_count = 4, .asset_count = 128, .account_limit_count = 512, .ownership_count = 500, .slice_count = 2048, .expected_digest = @splat(1) } });
    for (0..4) |index| {
        try configuration.apply(.{ .domain = .{ .identity = index + 1, .stream = 91 + index, .portfolio = 10 + index } });
        try configuration.apply(.{ .account = .{ .identity = 20 + index, .venue = 1 } });
    }
    for (0..128) |index| try configuration.apply(.{ .asset_limit = .{ .asset = index + 1, .atoms = 16 } });
    for (0..4) |account| for (0..128) |asset| {
        try configuration.apply(.{ .account_limit = .{ .account = 20 + account, .asset = asset + 1, .atoms = 4 } });
        for (0..4) |domain| try configuration.apply(.{ .slice = .{ .account = 20 + account, .asset = asset + 1, .domain = domain + 1, .atoms = 1 } });
    };
    for (0..500) |index| try configuration.apply(.{ .ownership = .{ .account = 20 + index / 125, .instrument = 1000 + index, .domain = index % 4 + 1 } });
    configuration.header.?.expected_digest = configuration.contentDigest();
    try configuration.apply(.seal);
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const owner = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(owner);
    try decision_writer.Owner.bootstrapInto(owner, memory.interface(), undefined, .{ .domain = .decision_log, .id = 91 });
    try owner.pinDeploymentDigest(configuration.header.?.expected_digest);
    try owner.installDeployment(configuration);
    try std.testing.expect(owner.shard.deployment.sealed);
    try std.testing.expectEqual(@as(?i128, 1), owner.shard.deployment.sliceLimit(23, 128, 4));
    const barrier = owner.shard.authoritativeBarrier();
    try owner.installDeployment(configuration);
    try std.testing.expectEqual(barrier, owner.shard.authoritativeBarrier());
    try owner.sealBootstrap();
    const persisted = try memory.interface().recover(undefined, owner.stream);
    std.debug.print("05a maximum-manifest snapshot_bytes={d} checkpoint_generation={d}\n", .{ persisted.snapshot.len, owner.shard.checkpointGeneration() });
    try std.testing.expect(persisted.snapshot.len < durable.max_snapshot_bytes);
    const recovered = try allocator.create(decision_writer.Owner);
    defer allocator.destroy(recovered);
    try decision_writer.Owner.recoverInto(recovered, memory.interface(), undefined, owner.stream);
    try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &recovered.shard.canonicalStateDigest());
    try recovered.pinDeploymentDigest(configuration.header.?.expected_digest);
    try recovered.installDeployment(configuration);
    try std.testing.expectEqual(owner.shard.authoritativeBarrier(), recovered.shard.authoritativeBarrier());
}
