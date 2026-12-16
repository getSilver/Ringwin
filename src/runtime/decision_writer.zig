//! Shared decision log transactions, checkpoints, and recovery.

const std = @import("std");
const trace = @import("hot_path_trace.zig");
const durable = @import("../persistence/durable_store.zig");
const native = @import("../strategy/native_instance.zig");
const host_gateway = @import("../strategy/strategy_host_gateway.zig");
const journal = @import("../persistence/journal.zig");
const trading = @import("../trading/trading_shard.zig");
const canonical = @import("../model/canonical_event.zig");
const execution = @import("../execution/execution_gateway.zig");
const shard_event = @import("../trading/trading_shard_event.zig");
const raw_ingress = @import("../persistence/raw_ingress.zig");
const history = @import("../persistence/business_history.zig");
const snapshot_codec = @import("../persistence/snapshot_codec.zig");
const safety_journal_budget = @import("../trading/cold_business_candidate.zig").max_encoded_size +
    17 * (snapshot_codec.maxBareSize(history.LookupProof) + 64) + 20 * (journal.record_header_size + 41) + journal.footer_size;
const safety_snapshot_reserve = 1024 * 1024;

// Capacity of the opaque seed in a persisted private checkpoint bundle.
pub const max_private_resume_bytes = 192 * 1024;
const assets = @import("../trading/asset_registry.zig");
const LiveBook = @import("../adapters/simulated/simulated_venue.zig").LiveBook;
pub const SimulationDispatchEvidence = struct {
    source: execution.CommittedCommand,
    assets: [assets.max_entries]?assets.Entry,
    venue: canonical.VenueIdentity,
    ingress_sequence: u64,
    book: ?LiveBook = null,
};
pub const DispatchGroup = struct {
    stream: u64,
    domain: u128,
    deployment: u128,
    deployment_digest: [32]u8,
    barrier: u64,
    members: [canonical.max_order_commands_per_batch]?struct {
        command_id: u64,
        evidence: ?SimulationDispatchEvidence,
    } = @splat(null),
};
pub const max_dispatch_handoff_bytes = snapshot_codec.maxBareSize(DispatchGroup);

pub const SimulationOrderQuery = struct {
    order: execution.CommittedCycleOrder,
    capability: shard_event.CapabilityProfileActivation,
    identity: u64,
    ingress_sequence: u64,
    venue_order: ?canonical.VenueOrderRef,
};

pub const SimulationOrderConfirmation = struct {
    order: execution.CommittedCycleOrder,
    reconciliation: execution.OrderReconciliation,
};

pub const max_order_query_handoff_bytes = @max(
    snapshot_codec.maxBareSize(SimulationOrderQuery),
    snapshot_codec.maxBareSize(SimulationOrderConfirmation),
);

pub const PrivateRecoveryBoundary = struct {
    schema: u16 = 1,
    decision_stream: u64,
    decision_barrier: u64,
    core_digest: [32]u8,
    raw_stream: durable.StreamIdentity,
    raw_sequence: u64,
    raw_digest: [32]u8,
    raw_archive_root: [32]u8,
    adapter_session: u64,
    canonical_stream: u128,
    canonical_sequence: u64,
    seed_digest: [32]u8,
};

pub const PrivateCheckpointView = struct {
    core_snapshot: []const u8,
    boundary: ?PrivateRecoveryBoundary = null,
    seed: []const u8 = &.{},
};

const private_bundle_magic = "RWPRV001";

fn validatePrivateBoundary(boundary: PrivateRecoveryBoundary) !void {
    if (boundary.schema != 1 or boundary.decision_stream == 0 or boundary.decision_barrier == 0 or
        boundary.raw_stream.domain != .raw_ingress or boundary.raw_stream.id == 0 or boundary.raw_sequence == 0 or
        boundary.adapter_session == 0 or boundary.canonical_stream == 0 or boundary.canonical_sequence == 0 or
        boundary.canonical_stream != @as(u128, boundary.adapter_session) or boundary.canonical_sequence == std.math.maxInt(u64) or boundary.raw_sequence == std.math.maxInt(u64) or
        std.mem.allEqual(u8, &boundary.raw_archive_root, 0) or std.mem.allEqual(u8, &boundary.raw_digest, 0))
        return error.InvalidPrivateResumeCheckpoint;
}

pub fn privateCheckpointView(encoded: []const u8) !PrivateCheckpointView {
    if (!std.mem.startsWith(u8, encoded, private_bundle_magic)) return .{ .core_snapshot = encoded };
    if (encoded.len < 20) return error.InvalidPrivateResumeCheckpoint;
    const metadata_len = std.mem.readInt(u32, encoded[8..12], .little);
    const core_len = std.mem.readInt(u32, encoded[12..16], .little);
    const seed_len = std.mem.readInt(u32, encoded[16..20], .little);
    if (seed_len == 0 or seed_len > max_private_resume_bytes or core_len == 0 or
        @as(u64, 20) + metadata_len + core_len + seed_len != encoded.len) return error.InvalidPrivateResumeCheckpoint;
    const boundary = try @import("../persistence/snapshot_codec.zig").decodeBare(encoded[20..][0..metadata_len], PrivateRecoveryBoundary);
    try validatePrivateBoundary(boundary);
    const seed = encoded[20 + metadata_len + core_len ..];
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(seed, &digest, .{});
    if (!std.mem.eql(u8, &digest, &boundary.seed_digest)) return error.InvalidPrivateResumeCheckpoint;
    return .{ .core_snapshot = encoded[20 + metadata_len ..][0..core_len], .boundary = boundary, .seed = seed };
}

pub const PrivateRecoveryHistory = struct {
    barrier: u64,
    checkpoint: PrivateCheckpointView,
};

/// Read the physical committed prefix and its private decoder checkpoint.
pub fn recoverPrivateHistory(store: durable.Store, io: std.Io, stream: durable.StreamIdentity) !PrivateRecoveryHistory {
    if (stream.domain != .decision_log or !store.supportsSegmentReplay() or store.safetyGate() != .open)
        return error.PrivateRecoveryHistoryUnavailable;
    const recovered = try store.recover(io, stream);
    if (recovered.status != .ready or recovered.gate != .open or recovered.committed_barrier == 0 or
        recovered.last_sequence != recovered.committed_barrier)
        return error.PrivateRecoveryHistoryUnavailable;
    const view = try privateCheckpointView(recovered.snapshot);
    if (view.boundary) |boundary| if (boundary.decision_stream != stream.id or boundary.decision_barrier > recovered.snapshot_barrier)
        return error.InvalidPrivateResumeCheckpoint;
    return .{ .barrier = recovered.committed_barrier, .checkpoint = view };
}

pub const Owner = struct {
    committing_domain_binding: bool = false,
    deployment_anchor: ?[32]u8 = null,
    store: durable.Store,
    io: std.Io,
    stream: durable.StreamIdentity,
    shard: trading.TradingShard = .{},
    // Single-writer transaction scratch avoids nesting a full shard on the production stack.
    transaction_scratch: trading.TradingShard = undefined,
    decision_journal: journal.Journal = journal.Journal.init(),
    ready: bool = false,
    closed: bool = false,
    checkpoint_pending: bool = false,
    recovery_ingress_verified: bool = false,
    committing_checkpoint: bool = false,
    committing_order_archive: bool = false,
    committing_history_candidate: bool = false,
    recovery_ingress: ?durable.StreamIdentity = null,
    recovery_ingress_store: ?durable.Store = null,
    private_boundary: ?PrivateRecoveryBoundary = null,
    private_resume: [max_private_resume_bytes]u8 = undefined,
    private_resume_len: usize = 0,
    private_seed_restored: bool = false,
    native_book_pair: ?native.BookPair = null,
    committed_observer: ?struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque, *const trading.TradingShard, *const trading.CanonicalEvent) void,
    } = null,

    fn verifyRecoveredCursor(store: durable.Store, io: std.Io, root: history.Root, state: *const trading.AccountState) !void {
        const cursor = state.reconciliation_cursor orelse return;
        const committed = state.reconciliation_archive orelse return error.DecisionLogUnavailable;
        const request: history.LookupRequest = .{
            .pending_id = cursor.identity,
            .key = try history.scopedKey(root.origin, .{ .reconciliation_window = cursor.identity }, state.exchange_account_identity),
            .candidate_payload_digest = @splat(0),
            .original_input_digest = committed.qualification_digest,
            .root_digest = root.root_digest,
            .epoch = root.epoch,
            .barrier = root.barrier,
        };
        const result = store.queryOrderHistory(io, request) catch return error.DecisionLogUnavailable;
        const verdict = history.verifyResult(request, &result.proof, root) catch return error.DecisionLogUnavailable;
        if (verdict != .same and verdict != .conflict) return error.DecisionLogUnavailable;
        history.validateRecord(&result) catch return error.DecisionLogUnavailable;
        const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], trading.ReconciliationWindowArchiveQualification) catch return error.DecisionLogUnavailable;
        if (!std.mem.eql(u8, &qualification.digest(), &committed.qualification_digest) or
            qualification.window.identity != cursor.identity or qualification.window.economic_fact_count != cursor.closed_economic_fact_count or
            qualification.window.original.envelope.exchange_account != state.exchange_account_identity) return error.DecisionLogUnavailable;
        const evidence = qualification.window.original.event.account_reconciliation_result.account_economics orelse return error.DecisionLogUnavailable;
        if (evidence.exchange_account != state.exchange_account_identity or cursor.through_utc_ns != evidence.through_utc_ns or
            cursor.balance_count != evidence.balance_count or !std.meta.eql(cursor.balances, evidence.balances)) return error.DecisionLogUnavailable;
    }

    /// The caller is the trusted configuration owner, outside strategy IPC.
    /// Recovery must bind this again; a persisted digest is not a send permit.
    pub fn pinDeploymentDigest(self: *Owner, expected: [32]u8) !void {
        if (self.closed or std.mem.allEqual(u8, &expected, 0)) return error.InvalidDeploymentAnchor;
        if (self.deployment_anchor) |known| if (!std.mem.eql(u8, &known, &expected)) return error.ImmutableDeploymentConfiguration;
        if (self.shard.deployment.header) |header| if (!std.mem.eql(u8, &header.expected_digest, &expected)) return error.DeploymentDigestMismatch;
        self.deployment_anchor = expected;
    }

    pub fn installDeployment(self: *Owner, configuration: *const @import("../trading/deployment_allocation.zig").Configuration) !void {
        try configuration.validateComplete();
        const header = configuration.header.?;
        const anchor = self.deployment_anchor orelse return error.DeploymentAnchorRequired;
        if (!std.mem.eql(u8, &anchor, &header.expected_digest) or !std.mem.eql(u8, &anchor, &configuration.contentDigest())) return error.DeploymentDigestMismatch;
        if (self.closed) return error.DecisionLogUnavailable;
        if (self.shard.deployment.header) |existing| {
            if (!std.meta.eql(existing, header)) return error.ImmutableDeploymentConfiguration;
        } else _ = try self.apply(.{ .core = .{ .identity = try std.math.add(u64, self.shard.authoritativeBarrier(), 1), .payload = .{ .deployment_configuration = .{ .begin = header } } } });
        inline for (.{ .{ "domains", "domain_count", "domain" }, .{ "accounts", "account_count", "account" }, .{ "asset_limits", "asset_count", "asset_limit" }, .{ "account_limits", "account_limit_count", "account_limit" }, .{ "ownerships", "ownership_count", "ownership" }, .{ "slices", "slice_count", "slice" }, .{ "portfolios", "portfolio_count", "portfolio" }, .{ "portfolio_slices", "portfolio_slice_count", "portfolio_slice" } }) |fields| {
            const existing_count = @field(self.shard.deployment, fields[1]);
            const expected_count = @field(configuration, fields[1]);
            if (existing_count > expected_count) return error.ImmutableDeploymentConfiguration;
            for (@field(self.shard.deployment, fields[0])[0..existing_count], @field(configuration, fields[0])[0..existing_count]) |existing, expected|
                if (!std.meta.eql(existing, expected)) return error.ImmutableDeploymentConfiguration;
            for (@field(configuration, fields[0])[existing_count..expected_count]) |row|
                _ = try self.apply(.{ .core = .{ .identity = try std.math.add(u64, self.shard.authoritativeBarrier(), 1), .payload = .{ .deployment_configuration = @unionInit(@import("../trading/deployment_allocation.zig").Input, fields[2], row) } } });
        }
        if (!self.shard.deployment.sealed) _ = try self.apply(.{ .core = .{ .identity = try std.math.add(u64, self.shard.authoritativeBarrier(), 1), .payload = .{ .deployment_configuration = .seal } } });
    }

    /// Caller must supply an operator-owned virgin identity. A missing file is
    /// never interpreted as permission to create a new authority history.
    pub fn bootstrapInto(owner: *Owner, store: durable.Store, io: std.Io, stream: durable.StreamIdentity) !void {
        errdefer {
            owner.ready = false;
            owner.closed = true;
        }
        if (stream.domain != .decision_log or stream.id == 0 or store.safetyGate() != .open)
            return error.DecisionLogUnavailable;
        owner.* = .{ .store = store, .io = io, .stream = stream };
    }

    /// Caller publishes this destination only after complete recovery succeeds.
    pub fn recoverInto(owner: *Owner, store: durable.Store, io: std.Io, stream: durable.StreamIdentity) !void {
        errdefer {
            owner.ready = false;
            owner.closed = true;
        }
        owner.* = .{ .store = store, .io = io, .stream = stream, .shard = undefined };
        if (stream.domain != .decision_log or stream.id == 0 or store.safetyGate() != .open)
            return error.DecisionLogUnavailable;
        const recovered = store.recover(io, stream) catch return error.DecisionLogUnavailable;
        if (recovered.status != .ready or recovered.gate != .open or
            recovered.committed_barrier == 0 or recovered.last_sequence < recovered.committed_barrier or
            recovered.snapshot_barrier > recovered.committed_barrier)
            return error.DecisionLogUnavailable;
        const checkpoint_view = privateCheckpointView(recovered.snapshot) catch return error.DecisionLogUnavailable;
        const recovered_shard = &owner.shard;
        if (recovered.tail_count == 0 and recovered.tail.len == 0) {
            _ = trading.TradingShard.restoreSnapshotInto(recovered_shard, checkpoint_view.core_snapshot) catch return error.DecisionLogUnavailable;
        } else {
            const tails = if (recovered.tail_count != 0) recovered.tail_segments[0..recovered.tail_count] else &.{recovered.tail};
            // Store verifies continuity; replay publishes only complete verified fact groups.
            _ = trading.TradingShard.restoreSegmentsWithScratchInto(recovered_shard, checkpoint_view.core_snapshot, tails, &owner.transaction_scratch) catch return error.DecisionLogUnavailable;
        }
        if (recovered_shard.authoritativeBarrier() != recovered.committed_barrier) return error.DecisionLogUnavailable;
        if (recovered_shard.decision_stream_identity != 0 and recovered_shard.decision_stream_identity != stream.id) return error.DecisionLogUnavailable;
        if (recovered_shard.checkpoint) |receipt| if (receipt.stream != stream.id) return error.DecisionLogUnavailable;
        if (recovered_shard.checkpointGeneration() != 0 and
            !(store.verifyArchiveReceipt(io, stream, recovered_shard.checkpointArchiveBarrier(), recovered_shard.checkpointArchiveRoot()) catch return error.DecisionLogUnavailable))
            return error.DecisionLogUnavailable;
        if (recovered_shard.business_history_root) |root| {
            const kind = recovered_shard.last_business_archive_kind orelse return error.DecisionLogUnavailable;
            const archive_id: u128 = switch (kind) {
                .deployment => recovered_shard.deployment.header.?.identity,
                .order => (recovered_shard.last_order_archive orelse return error.DecisionLogUnavailable).order_id,
                .fill => (recovered_shard.last_fill_archive orelse return error.DecisionLogUnavailable).fill_id,
                .forced => (recovered_shard.last_forced_archive orelse return error.DecisionLogUnavailable).forced_id,
                .control => (recovered_shard.last_control_archive orelse return error.DecisionLogUnavailable).receipt.root.barrier,
                .funding => (recovered_shard.last_funding_archive orelse return error.DecisionLogUnavailable).funding_id,
                .reconciliation => (recovered_shard.last_reconciliation_archive orelse return error.DecisionLogUnavailable).window_id,
            };
            const qualification_digest = switch (kind) {
                .deployment => (recovered_shard.deployment.bindingRecord(recovered_shard.decision_domain_identity, recovered_shard.decision_stream_identity) catch return error.DecisionLogUnavailable).digest(),
                .order => recovered_shard.last_order_archive.?.qualification_digest,
                .fill => recovered_shard.last_fill_archive.?.qualification_digest,
                .forced => recovered_shard.last_forced_archive.?.qualification_digest,
                .control => recovered_shard.last_control_archive.?.qualification_digest,
                .funding => recovered_shard.last_funding_archive.?.qualification_digest,
                .reconciliation => recovered_shard.last_reconciliation_archive.?.qualification_digest,
            };
            const request: history.LookupRequest = .{
                .pending_id = archive_id,
                .key = try history.scopedKey(root.origin, switch (kind) {
                    .deployment => .{ .deployment_configuration = archive_id },
                    .order => .{ .order = @intCast(archive_id) },
                    .fill => .{ .fill_detail = @intCast(archive_id) },
                    .forced => .{ .forced_detail = archive_id },
                    .control => .{ .control_archive = @intCast(archive_id) },
                    .funding => .{ .funding_detail = @intCast(archive_id) },
                    .reconciliation => .{ .reconciliation_window = archive_id },
                }, if (recovered_shard.decision_domain_identity != 0) recovered_shard.last_business_archive_account else recovered_shard.exchange_account_identity),
                .candidate_payload_digest = @splat(0),
                .original_input_digest = qualification_digest,
                .root_digest = root.root_digest,
                .epoch = root.epoch,
                .barrier = root.barrier,
            };
            const result = store.queryOrderHistory(io, request) catch return error.DecisionLogUnavailable;
            const verdict = history.verifyResult(request, &result.proof, root) catch return error.DecisionLogUnavailable;
            if (verdict != .same and verdict != .conflict) return error.DecisionLogUnavailable;
            history.validateRecord(&result) catch return error.DecisionLogUnavailable;
            const recovered_qualification_digest = switch (kind) {
                .deployment => (snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../trading/deployment_allocation.zig").BindingRecord) catch return error.DecisionLogUnavailable).digest(),
                .control => (snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../trading/control_history_batch.zig").Qualification) catch return error.DecisionLogUnavailable).digest(),
                .forced => (snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../portfolio/economics.zig").ForcedArchiveQualification) catch return error.DecisionLogUnavailable).digest(),
                .order => blk: {
                    const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], trading.oms.OrderArchiveQualification) catch return error.DecisionLogUnavailable;
                    break :blk qualification.digest();
                },
                .fill => blk: {
                    const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../portfolio/economics.zig").FillArchiveQualification) catch return error.DecisionLogUnavailable;
                    break :blk qualification.digest();
                },
                .funding => blk: {
                    const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../portfolio/economics.zig").FundingArchiveQualification) catch return error.DecisionLogUnavailable;
                    break :blk qualification.digest();
                },
                .reconciliation => blk: {
                    const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], trading.ReconciliationWindowArchiveQualification) catch return error.DecisionLogUnavailable;
                    break :blk qualification.digest();
                },
            };
            if (!std.mem.eql(u8, &recovered_qualification_digest, &qualification_digest)) return error.DecisionLogUnavailable;
            if (recovered_shard.decision_domain_identity == 0) {
                const state = recovered_shard.accountState(recovered_shard.exchange_account_identity).?;
                try verifyRecoveredCursor(store, io, root, &state);
            } else for (recovered_shard.deployment.accounts[0..recovered_shard.deployment.account_count]) |account| {
                const state = recovered_shard.accountState(account.identity) orelse continue;
                try verifyRecoveredCursor(store, io, root, &state);
            }
        }
        // A committed decision prefix may precede durable private facts. Every
        // restart re-arms admission, independent of the saved snapshot flag.
        recovered_shard.recovery_admission_pending = true;
        const next_sequence = std.math.add(u64, recovered.committed_barrier, 1) catch return error.DecisionLogUnavailable;
        var recovered_journal = journal.Journal.initAt(next_sequence);
        const physical_active = if (recovered.active_segment.len != 0) recovered.active_segment else recovered.tail;
        const active_segment = if (physical_active.len != 0) durable.committedJournalPrefix(physical_active, recovered.committed_barrier) catch return error.DecisionLogUnavailable else physical_active;
        if (active_segment.len != 0) {
            var reader = journal.Reader.init(active_segment) catch return error.DecisionLogUnavailable;
            recovered_journal = journal.Journal.initAt(reader.next_sequence);
            while (true) switch (reader.next() catch return error.DecisionLogUnavailable) {
                .record => |record| recovered_journal.append(record) catch return error.DecisionLogUnavailable,
                .end => break,
            };
            if (recovered.segment_sealed) recovered_journal.seal() catch return error.DecisionLogUnavailable;
        }
        owner.decision_journal = recovered_journal;
        owner.checkpoint_pending = recovered.segment_sealed or (recovered.archived_barrier == recovered_shard.authoritativeBarrier() and !std.mem.eql(u8, &recovered.archive_root, &recovered_shard.checkpointArchiveRoot()));
        // Quarantine the suffix; startup never truncates or reuses its identities.
        owner.closed = recovered.last_sequence > recovered.committed_barrier or active_segment.len != physical_active.len;
        if (checkpoint_view.boundary) |boundary| {
            if (boundary.decision_stream != stream.id or boundary.decision_barrier > recovered.snapshot_barrier)
                return error.DecisionLogUnavailable;
            owner.private_boundary = boundary;
            @memcpy(owner.private_resume[0..checkpoint_view.seed.len], checkpoint_view.seed);
            owner.private_resume_len = checkpoint_view.seed.len;
        }
        owner.ready = true;
    }

    /// Bind the configured durable ingress identity explicitly. Decision-only
    /// recovery remains read-only for new-risk admission; a caller cannot infer
    /// a raw Store stream from canonical source-session identities.
    ///
    /// Restore into unpublished caller-owned storage. A failed restore may
    /// modify the destination; publish it only after recovery and binding succeed.
    pub fn recoverWithIngressInto(owner: *Owner, store: durable.Store, io: std.Io, stream: durable.StreamIdentity, ingress: durable.StreamIdentity) !void {
        try recoverInto(owner, store, io, stream);
        try owner.bindRecoveryIngress(store, ingress);
    }

    /// Explicitly bind an execution-owned Store through its read-only public
    /// seam. The caller owns its lifetime until the synchronous sweep returns.
    pub fn bindRecoveryIngress(self: *Owner, store: durable.Store, ingress: durable.StreamIdentity) !void {
        if (!self.ready or self.closed or !self.shard.recovery_admission_pending or self.recovery_ingress != null)
            return error.DecisionLogUnavailable;
        if (ingress.domain != .raw_ingress or ingress.id == 0) return error.DecisionLogUnavailable;
        const raw = store.recover(self.io, ingress) catch return error.DecisionLogUnavailable;
        if (raw.gate != .open or raw.last_sequence == 0 or raw.last_sequence != raw.committed_barrier)
            return error.DecisionLogUnavailable;
        if (self.private_boundary) |boundary| {
            if (!std.meta.eql(boundary.raw_stream, ingress) or
                !(store.verifyArchiveReceipt(self.io, ingress, boundary.raw_sequence, boundary.raw_archive_root) catch return error.DecisionLogUnavailable))
                return error.PrivateRecoveryBoundaryUnavailable;
        }
        self.recovery_ingress = ingress;
        self.recovery_ingress_store = store;
    }

    /// Apply to a candidate and publish only after every record and the
    /// barrier have been committed. A fault closes this owner permanently.
    pub fn apply(self: *Owner, input: trading.CanonicalEvent) anyerror!?trading.OrderCommand {
        if (self.closed) return error.DecisionLogUnavailable;
        if (input == .core and input.core.payload == .decision_domain_bound and !self.committing_domain_binding) {
            if (input.core.payload.decision_domain_bound.receipt != null or input.core.payload.decision_domain_bound.proof != null) return error.DomainHistoryBindingRequired;
            return self.bindDecisionDomain(input.core);
        }
        if (input == .core and input.core.payload == .deployment_configuration) {
            const anchor = self.deployment_anchor orelse return error.DeploymentAnchorRequired;
            const configuration = input.core.payload.deployment_configuration;
            if (configuration == .begin and !std.mem.eql(u8, &configuration.begin.expected_digest, &anchor)) return error.DeploymentDigestMismatch;
            if (self.shard.trace.len >= 192) try self.checkpointCommitted(null);
        }
        if (input == .core and input.core.payload == .decision_domain_bound and input.core.payload.decision_domain_bound.stream != self.stream.id) return error.InvalidDecisionDomain;
        if (self.shard.deployment.sealed and !trading.TradingShard.historySafetyInput(input)) {
            const anchor = self.deployment_anchor orelse return error.DeploymentAnchorRequired;
            if (!std.mem.eql(u8, &anchor, &self.shard.deployment.header.?.expected_digest)) return error.DeploymentDigestMismatch;
        }
        const checkpoint_maintenance = input == .core and input.core.payload == .checkpoint_committed;
        if (input == .venue) try self.shard.validateFactOrigin(input.venue.envelope);
        const archive_maintenance = input == .core and (input.core.payload == .order_archive_committed or input.core.payload == .fill_archive_committed or input.core.payload == .funding_archive_committed or input.core.payload == .reconciliation_archive_committed or input.core.payload == .control_archive_committed or input.core.payload == .forced_archive_committed);
        const history_maintenance = input == .core and (input.core.payload == .history_candidate_started or input.core.payload == .history_candidate_verified or input.core.payload == .history_safety_candidate_verified or input.core.payload == .version_activation_history_verified);
        if ((checkpoint_maintenance and !self.committing_checkpoint) or
            (archive_maintenance and !self.committing_order_archive) or
            (history_maintenance and !self.committing_history_candidate) or
            (self.checkpoint_pending and !checkpoint_maintenance)) return error.DecisionLogUnavailable;
        if (self.closed or self.store.safetyGate() != .open) {
            self.closeAdmission();
            return error.DecisionLogUnavailable;
        }
        if (!checkpoint_maintenance and !archive_maintenance and !history_maintenance and input == .core and input.core.payload == .version_activation and self.shard.business_history_root != null) {
            errdefer self.closeAdmission();
            const request = try self.shard.versionActivationHistoryRequest(input.core);
            const result = try self.store.queryOrderHistory(self.io, request);
            const verdict = try history.verifyResult(request, &result.proof, self.shard.business_history_root.?);
            if (verdict == .same or verdict == .conflict) try history.validateRecord(&result);
            var wrapped = input.core;
            wrapped.payload = .{ .version_activation_history_verified = .{ .activation = input.core.payload.version_activation, .proof = result.proof } };
            self.committing_history_candidate = true;
            defer self.committing_history_candidate = false;
            return self.apply(.{ .core = wrapped });
        }
        if (!checkpoint_maintenance and !archive_maintenance and !history_maintenance) {
            if (self.shard.decision_domain_identity != 0 and !trading.TradingShard.historySafetyInput(input)) {
                const members: usize = switch (input.core.payload) {
                    .oms_intent_group => |group| group.count,
                    .external_intent_group => |candidate| blk: {
                        if (candidate.len > candidate.bytes.len) return error.InvalidIntentGroup;
                        break :blk (try @import("../strategy/strategy_host_gateway.zig").decodeIntentGroup(candidate.frame())).count;
                    },
                    else => 1,
                };
                const proofs = if (members > 1) members + 1 else 1;
                const facts = if (members == 2) 10 else proofs + 2;
                const joint_journal_budget = @import("../trading/cold_business_candidate.zig").max_encoded_size +
                    proofs * (snapshot_codec.maxBareSize(history.LookupProof) + 64) + facts * (journal.record_header_size + 41) + journal.footer_size;
                if (@as(usize, self.shard.trace.len) + facts > self.shard.trace.events.len - 64 or
                    @as(usize, self.shard.trace.pinned_len) + facts > self.shard.trace.pinned.len - 64 or
                    @as(usize, self.shard.oms.intent_history_count) + members > trading.oms.max_intent_history - 64 or
                    @as(usize, self.shard.oms.command_history_count) + members > trading.oms.max_command_history - 64 or
                    self.decision_journal.len + joint_journal_budget + safety_journal_budget > self.decision_journal.storage.len or
                    try self.shard.snapshotEncodedSize() + 4 * journal.max_payload_size > durable.max_snapshot_bytes - safety_snapshot_reserve)
                    return error.AdmissionCapacity;
            }
            const recovery_maintenance = input == .core and (input.core.payload == .recovery_completed);
            if ((self.shard.pending_history_candidate != null or self.shard.pending_safety_history_candidate != null or self.shard.deferred_history_admission_count != 0) and
                !trading.TradingShard.historySafetyInput(input)) return error.HistoryLookupDeferred;
            const cold_candidate = if (recovery_maintenance) null else lookup: {
                break :lookup self.shard.historyCandidateFor(input) catch |err| {
                    if (err == error.HistorySafetyCapacity and input == .venue) {
                        if (try self.applySynchronousSafetyFill(input)) return null;
                        break :lookup null;
                    }
                    if (err != error.HistorySafetyCapacity and err != error.HistoryLookupPending) self.closeAdmission();
                    return err;
                };
            };
            if (cold_candidate) |pending| {
                self.committing_history_candidate = true;
                defer self.committing_history_candidate = false;
                _ = try self.apply(.{ .core = .{ .identity = std.math.cast(u64, pending.request.pending_id) orelse return error.HistoryPendingIdentityCapacity, .payload = .{ .history_candidate_started = pending } } });
                return self.resolveHistoryCandidate(pending.request.pending_id);
            }
        }
        if (self.private_boundary) |boundary| if (self.shard.authoritativeBarrier() - boundary.decision_barrier >= 1024) {
            self.closeAdmission();
            return error.PrivateRecoveryCapacity;
        };
        const before = self.shard.authoritativeBarrier();
        const result = self.applyCommittedCandidate(input);
        if (self.shard.authoritativeBarrier() != before) {
            if (self.committed_observer) |observer| observer.notify(observer.context, &self.shard, &input);
        }
        if (self.shard.authoritativeBarrier() != before and self.native_book_pair != null) {
            self.advanceNativeBookPair(input) catch |err| {
                self.native_book_pair.?.activation = 0;
                std.log.err("native Book pair at decision barrier {d}: {s}", .{ self.shard.authoritativeBarrier(), @errorName(err) });
            };
        }
        return result;
    }

    fn advanceNativeBookPair(self: *Owner, input: trading.CanonicalEvent) !void {
        const instance = &self.native_book_pair.?;
        const signal = (try instance.advance(&self.shard, input)) orelse return;
        const payload = (try instance.candidate(&self.shard, signal)) orelse return;
        try self.submitNativeCandidate(payload, input.venue.envelope.times);
    }

    pub fn submitNativeCandidate(self: *Owner, payload: trading.CorePayload, times: canonical.Times) !void {
        if (times.monotonic_ns == null) return;
        _ = try self.apply(.{ .core = .{
            .identity = self.shard.authoritativeBarrier() + 1,
            .source_time = times.source_utc_ns orelse 0,
            .receive_time = times.receive_utc_ns orelse 0,
            .monotonic_time = times.monotonic_ns.?,
            .wall_time = times.audit_utc_ns orelse 0,
            .time_presence = .{
                .source = times.source_utc_ns != null,
                .receive = times.receive_utc_ns != null,
                .monotonic = true,
                .wall = times.audit_utc_ns != null,
            },
            .payload = payload,
        } });
    }

    fn bindDecisionDomain(self: *Owner, event: trading.CoreEvent) anyerror!?trading.OrderCommand {
        const binding = event.payload.decision_domain_bound;
        if (event.account_scope != null or binding.stream != self.stream.id or self.store.safetyGate() != .open) return error.InvalidDecisionDomain;
        const anchor = self.deployment_anchor orelse return error.DeploymentAnchorRequired;
        const record = try self.shard.deployment.bindingRecord(binding.domain, binding.stream);
        if (!std.mem.eql(u8, &anchor, &record.configuration_digest)) return error.DeploymentDigestMismatch;
        if (self.shard.decision_domain_identity != 0) {
            if (self.shard.decision_domain_identity != binding.domain or self.shard.decision_stream_identity != binding.stream) return error.ImmutableDeploymentConfiguration;
            return null;
        }
        errdefer self.closeAdmission();
        const origin = record.origin();
        var bytes: [256]u8 = undefined;
        const encoded = try snapshot_codec.encodeBare(&bytes, record);
        const records = [_]history.Record{.{ .bytes = encoded, .payload_digest = record.digest() }};
        const entries = [_]history.Entry{.{ .key = .{ .origin = origin, .identity = .{ .deployment_configuration = record.deployment } }, .record_index = 0 }};
        const existing: ?history.Receipt = self.store.recoverOrderHistory(self.io, origin) catch |err| switch (err) {
            error.OrderHistoryUnavailable => null,
            else => return err,
        };
        const receipt = existing orelse try self.store.publishOrderHistory(self.io, .{ .origin = origin, .barrier = self.shard.authoritativeBarrier(), .epoch = record.epoch, .qualification_digest = record.digest(), .records = &records, .entries = &entries });
        const request: history.LookupRequest = .{ .pending_id = 1, .key = entries[0].key, .candidate_payload_digest = record.digest(), .original_input_digest = record.digest(), .root_digest = receipt.root.root_digest, .epoch = receipt.root.epoch, .barrier = receipt.root.barrier };
        const result = try self.store.queryOrderHistory(self.io, request);
        try history.validateRecord(&result);
        var committed = event;
        committed.payload.decision_domain_bound.receipt = receipt;
        committed.payload.decision_domain_bound.proof = result.proof;
        self.committing_domain_binding = true;
        defer self.committing_domain_binding = false;
        return self.apply(.{ .core = committed });
    }

    // History staging finishes before this single-writer scratch is reused.
    noinline fn applyCommittedCandidate(self: *Owner, input: trading.CanonicalEvent) !?trading.OrderCommand {
        const copy_start = trace.stamp(self.io);
        const candidate = &self.transaction_scratch;
        @memcpy(std.mem.asBytes(candidate), std.mem.asBytes(&self.shard));
        var candidate_journal = self.decision_journal;
        trace.record(self.io, "writer_candidate_copy", copy_start, 0);
        const before = candidate_journal.last_sequence;
        var rejected: ?anyerror = null;
        const command = trading.applyStableOnCandidate(candidate, &self.shard, &candidate_journal, input) catch |err| blk: {
            if (err == error.RecoveryAdmissionPending) return err;
            rejected = err;
            break :blk null;
        };
        if (candidate_journal.last_sequence == before) {
            if (rejected == null) return null;
            if (rejected.? == error.HistorySafetyCapacity or rejected.? == error.HistoryLookupPending or rejected.? == error.AdmissionCapacity) return rejected.?;
            self.closeAdmission();
            return rejected.?;
        }
        if (self.private_boundary) |boundary| if (candidate.authoritativeBarrier() - boundary.decision_barrier > 1024) {
            self.closeAdmission();
            return error.PrivateRecoveryCapacity;
        };
        const scan_start = trace.stamp(self.io);
        var reader = journal.Reader.init(candidate_journal.bytes()) catch {
            self.closeAdmission();
            return error.DecisionLogUnavailable;
        };
        while (true) switch (reader.next() catch {
            self.closeAdmission();
            return error.DecisionLogUnavailable;
        }) {
            .end => break,
            .record => |record| if (record.sequence > before) {
                self.store.append(self.io, .{ .stream = self.stream, .record = record }) catch {
                    self.closeAdmission();
                    return error.DecisionLogUnavailable;
                };
            },
        };
        trace.record(self.io, "writer_scan_append", scan_start, candidate_journal.last_sequence - before);
        const commit_start = trace.stamp(self.io);
        self.store.commit(self.io, self.stream, candidate_journal.last_sequence) catch {
            self.closeAdmission();
            return error.DecisionLogUnavailable;
        };
        trace.record(self.io, "writer_sync_commit", commit_start, 0);
        @memcpy(std.mem.asBytes(&self.shard), std.mem.asBytes(candidate));
        self.decision_journal = candidate_journal;
        if (rejected) |err| return err;
        return command;
    }

    pub fn applyAdapterBatch(self: *Owner, batch: canonical.AdapterOutputBatch) !void {
        var deferred = false;
        for (batch.slice()) |record| {
            _ = self.apply(.{ .venue = record }) catch |err| switch (err) {
                error.HistoryLookupDeferred, error.HistorySafetyCapacity => {
                    // The caller retains this batch for retry; later known safety facts can progress.
                    deferred = true;
                    continue;
                },
                else => return err,
            };
        }
        if (deferred) return error.HistoryLookupDeferred;
    }

    fn applySynchronousSafetyFill(self: *Owner, input: trading.CanonicalEvent) anyerror!bool {
        const pending = (try self.shard.historySafetyCandidateFor(input)) orelse return false;
        const result = self.store.queryOrderHistory(self.io, pending.request) catch {
            if (self.store.safetyGate() != .open) {
                self.closeAdmission();
                return error.DecisionLogUnavailable;
            }
            return false;
        };
        const root = self.shard.business_history_root orelse return error.DecisionLogUnavailable;
        const verdict = pending.finalize(&result.proof, root) catch {
            self.closeAdmission();
            return error.InvalidHistoryProof;
        };
        if (verdict == .same or verdict == .conflict) history.validateRecord(&result) catch {
            self.closeAdmission();
            return error.InvalidHistoryProof;
        };
        self.committing_history_candidate = true;
        defer self.committing_history_candidate = false;
        _ = try self.apply(.{ .core = .{ .identity = std.math.cast(u64, pending.request.pending_id) orelse return error.HistoryPendingIdentityCapacity, .payload = .{ .history_safety_candidate_verified = .{ .pending = pending, .proof = result.proof } } } });
        return true;
    }

    /// A missing or unavailable answer leaves the original candidate durable.
    /// Only a verified answer is admitted back to the pure Core transition.
    pub fn resolveColdCandidate(self: *Owner) !?trading.OrderCommand {
        const pending = self.shard.pending_safety_history_candidate orelse self.shard.pending_history_candidate orelse return null;
        return self.resolveHistoryCandidate(pending.request.pending_id);
    }

    fn pendingHistoryCandidate(self: *const Owner, pending_id: u128) ?@import("../trading/cold_business_candidate.zig").PendingCandidate {
        if (self.shard.pending_safety_history_candidate) |pending| if (pending.request.pending_id == pending_id) return pending;
        if (self.shard.pending_history_candidate) |pending| if (pending.request.pending_id == pending_id) return pending;
        return null;
    }

    fn resolveHistoryCandidate(self: *Owner, pending_id: u128) !?trading.OrderCommand {
        if (self.closed) return error.DecisionLogUnavailable;
        const pending = self.pendingHistoryCandidate(pending_id) orelse return null;
        if (!self.ready) {
            const original = try trading.decodeStableInput(pending.originalRecord());
            if (self.shard.domain_binding_receipt == null or !trading.TradingShard.historySafetyInput(original)) return error.DecisionLogUnavailable;
        }
        const root = self.shard.business_history_root orelse return error.DecisionLogUnavailable;
        const result = self.store.queryOrderHistory(self.io, pending.request) catch {
            if (self.store.safetyGate() != .open) self.closeAdmission();
            return error.HistoryLookupDeferred;
        };
        const verdict = pending.finalize(&result.proof, root) catch {
            self.closeAdmission();
            return error.InvalidHistoryProof;
        };
        if (verdict == .same or verdict == .conflict) history.validateRecord(&result) catch {
            self.closeAdmission();
            return error.InvalidHistoryProof;
        };
        self.committing_history_candidate = true;
        defer self.committing_history_candidate = false;
        const command = try self.apply(.{ .core = .{ .identity = std.math.cast(u64, pending.request.pending_id) orelse return error.HistoryPendingIdentityCapacity, .payload = .{ .history_candidate_verified = result.proof } } });
        if (self.pendingHistoryCandidate(pending_id)) |remaining|
            if (!std.meta.eql(remaining.request, pending.request)) return self.resolveHistoryCandidate(pending_id);
        return command;
    }

    /// Archive evidence first, commit its root in the decision stream, then
    /// release the execution cache. Any interrupted publication retains the
    /// old hot order or the durable root needed to finish cache reclamation.
    pub noinline fn archiveTerminalOrder(self: *Owner, order_id: u64, gateway: *execution.Gateway) !history.Root {
        if (self.shard.cyclePinsOrder(order_id)) return error.OrderArchivePinned;
        if (!self.ready or self.closed or self.checkpoint_pending or self.committing_order_archive)
            return error.DecisionLogUnavailable;
        if (self.shard.pending_history_candidate != null or self.shard.pending_safety_history_candidate != null) return error.HistoryLookupDeferred;
        const order = self.shard.oms.orderById(order_id) orelse return error.UnknownOrder;
        const account = if (self.shard.decision_domain_identity != 0) order.exchange_account else self.shard.exchange_account_identity;
        const account_view = &self.transaction_scratch;
        const archive_shard: *const trading.TradingShard = if (account != self.shard.exchange_account_identity) blk: {
            try self.shard.copyAccountViewInto(account_view, account);
            break :blk account_view;
        } else &self.shard;
        gateway.completePreviousOrderArchive(&self.shard) catch |err| {
            self.closeAdmission();
            return err;
        };
        if (self.shard.last_business_archive_kind != null and self.shard.last_business_archive_kind != .order) try gateway.acknowledgeEconomicHistory(&self.shard);
        const origin = try self.shard.businessOrigin();
        var builder = try @import("../execution/order_history_batch.zig").build(archive_shard, order_id, origin);
        var evidence_buffer: [64]execution.DispatchEvidence = undefined;
        const dispatches = try gateway.exportOrderDispatchEvidence(archive_shard, order_id, &evidence_buffer);
        if (builder.qualification.order.dispatch_submitted and dispatches.len == 0) return error.DispatchArchiveEvidenceMissing;
        for (dispatches) |dispatch| {
            if (dispatch.proof.command.client_order_id.len == 0) return error.DispatchArchiveEvidenceMissing;
            try builder.add(.{ .dispatch_command = dispatch.proof.command.command_id }, dispatch);
            var first_for_client = true;
            for (dispatches) |other| if (std.meta.eql(other.proof.command.client_order_id, dispatch.proof.command.client_order_id) and
                other.proof.command.command_id < dispatch.proof.command.command_id)
            {
                first_for_client = false;
                break;
            };
            if (first_for_client) try builder.add(.{ .client_order_id = dispatch.proof.command.client_order_id }, dispatch);
        }
        const previous = self.shard.business_history_root;
        var view = try builder.batch(previous, self.shard.authoritativeBarrier(), if (previous) |root| root.epoch else 1);
        const qualification_digest = builder.qualification.digest();
        self.committing_order_archive = true;
        defer self.committing_order_archive = false;
        errdefer self.closeAdmission();
        const receipt = try self.store.publishOrderHistory(self.io, view.value());
        _ = try history.verifyReceipt(receipt, origin, qualification_digest, previous);
        _ = try self.apply(.{ .core = .{ .identity = order_id, .account_scope = if (self.shard.decision_domain_identity != 0) account else null, .payload = .{ .order_archive_committed = .{
            .order_id = order_id,
            .applied_fill_quantity = builder.qualification.applied_fill_quantity,
            .qualification_digest = qualification_digest,
            .receipt = receipt,
        } } } });
        try gateway.reclaimOrderDispatchEvidence(&self.shard, order_id);
        return receipt.root;
    }

    pub fn resumeOrderArchive(self: *Owner, gateway: *execution.Gateway) !void {
        const shard = try self.source();
        const archived = shard.last_order_archive orelse return error.OrderArchiveNotCommitted;
        try gateway.reclaimOrderDispatchEvidence(shard, archived.order_id);
    }

    pub fn archiveFillHistory(self: *Owner, fill_id: u64, gateway: *execution.Gateway) !history.Root {
        return self.archiveFillHistoryForAccount(self.shard.exchange_account_identity, fill_id, gateway);
    }

    pub noinline fn archiveFillHistoryForAccount(self: *Owner, account: u128, fill_id: u64, gateway: *execution.Gateway) !history.Root {
        const account_view = &self.transaction_scratch;
        if (self.shard.decision_domain_identity != 0) try self.shard.copyAccountViewInto(account_view, account) else {
            if (account != self.shard.exchange_account_identity) return error.CanonicalScopeMismatch;
            @memcpy(std.mem.asBytes(account_view), std.mem.asBytes(&self.shard));
        }
        if (!self.ready or self.closed or self.checkpoint_pending or self.committing_order_archive) return error.DecisionLogUnavailable;
        if (self.shard.pending_history_candidate != null or self.shard.pending_safety_history_candidate != null or self.shard.deferred_history_admission_count != 0) return error.HistoryLookupDeferred;
        gateway.completePreviousOrderArchive(&self.shard) catch |err| {
            self.closeAdmission();
            return err;
        };
        if (self.shard.last_business_archive_kind != null and self.shard.last_business_archive_kind != .order) try gateway.acknowledgeEconomicHistory(&self.shard);
        const origin = try self.shard.businessOrigin();
        var builder = try @import("../portfolio/fill_history_batch.zig").build(&account_view.economic_projection, fill_id, origin, self.shard.authoritativeBarrier());
        if (self.shard.decision_domain_identity != 0 and self.shard.cyclePinsOrder(builder.qualification.record.applied.fill.order_id)) return error.FillArchivePinned;
        const previous = self.shard.business_history_root;
        var view = try builder.batch(previous, if (previous) |root| root.epoch else 1);
        const qualification_digest = builder.qualification.digest();
        self.committing_order_archive = true;
        defer self.committing_order_archive = false;
        errdefer self.closeAdmission();
        const receipt = try self.store.publishOrderHistory(self.io, view.value());
        _ = try history.verifyReceipt(receipt, origin, qualification_digest, previous);
        _ = try self.apply(.{ .core = .{ .identity = fill_id, .account_scope = if (self.shard.decision_domain_identity != 0) account else null, .payload = .{ .fill_archive_committed = .{ .fill_id = fill_id, .qualification_digest = qualification_digest, .receipt = receipt } } } });
        try gateway.acknowledgeEconomicHistory(&self.shard);
        return receipt.root;
    }

    pub fn resumeFillArchive(self: *Owner, gateway: *execution.Gateway) !void {
        try gateway.acknowledgeEconomicHistory(try self.source());
    }

    /// Immutable account control-stream configuration, committed before any forced fact.
    pub fn bindAccountCoordinator(self: *Owner, coordinator: *const @import("../portfolio/account_coordinator.zig").CoordinatorOwner) !void {
        if (coordinator.closed or (self.shard.decision_domain_identity == 0 and coordinator.coordinator.exchange_account != self.shard.exchange_account_identity) or
            (self.shard.decision_domain_identity != 0 and self.shard.accountState(coordinator.coordinator.exchange_account) == null)) return error.InvalidCoordinatorBinding;
        _ = try self.apply(.{ .core = .{ .identity = coordinator.stream.id, .account_scope = if (self.shard.decision_domain_identity != 0) coordinator.coordinator.exchange_account else null, .payload = .{ .account_coordinator_bound = .{ .account = coordinator.coordinator.exchange_account, .stream = coordinator.stream } } } });
    }

    pub noinline fn archiveForcedExecutionHistory(self: *Owner, forced_id: u64, coordinator: *const @import("../portfolio/account_coordinator.zig").CoordinatorOwner, gateway: *execution.Gateway) !history.Root {
        if (!self.ready or self.closed or self.checkpoint_pending or self.committing_order_archive or coordinator.closed) return error.DecisionLogUnavailable;
        const account = coordinator.coordinator.exchange_account;
        const account_view = &self.transaction_scratch;
        const archive_shard: *const trading.TradingShard = if (account != self.shard.exchange_account_identity) blk: {
            try self.shard.copyAccountViewInto(account_view, account);
            break :blk account_view;
        } else &self.shard;
        const expected_origin = archive_shard.coordinator_history_origin orelse return error.ForcedArchivePinned;
        if (!std.meta.eql(expected_origin, history.Origin{ .account = coordinator.coordinator.exchange_account, .stream = coordinator.stream })) return error.InvalidCoordinatorBinding;
        try gateway.completePreviousOrderArchive(&self.shard);
        if (self.shard.last_business_archive_kind != null and self.shard.last_business_archive_kind != .order) try gateway.acknowledgeEconomicHistory(&self.shard);
        var source_identity: u128 = 0;
        for (archive_shard.economic_projection.applied_forced_executions[0..archive_shard.economic_projection.applied_forced_execution_count]) |known|
            if (known.forced.identity == forced_id) {
                source_identity = known.forced.source_identity;
            };
        const root = coordinator.coordinator.history_root orelse return error.ForcedArchivePinned;
        const request: history.LookupRequest = .{ .pending_id = forced_id, .key = .{ .origin = root.origin, .identity = .{ .coordinator_forced_source = source_identity } }, .candidate_payload_digest = @splat(0), .original_input_digest = @splat(0), .root_digest = root.root_digest, .epoch = root.epoch, .barrier = root.barrier };
        errdefer self.closeAdmission();
        const result = try coordinator.store.queryOrderHistory(coordinator.io, request);
        try history.validateRecord(&result);
        const source_history = try @import("../persistence/snapshot_codec.zig").decodeBare(result.record_bytes[0..result.record_len], @import("../portfolio/account_coordinator.zig").ForcedSourceHistory);
        var evidence: @import("../portfolio/forced_archive_proof.zig").Evidence = .{ .proof = result.proof, .source = source_history };
        // Requery exact full-record digest; the first lookup discovers immutable bytes only.
        var exact = request;
        exact.candidate_payload_digest = history.hash(result.record_bytes[0..result.record_len]);
        const verified = try coordinator.store.queryOrderHistory(coordinator.io, exact);
        evidence.proof = verified.proof;
        const origin = try self.shard.businessOrigin();
        const qualification = try archive_shard.prepareForcedArchive(forced_id, origin, &evidence);
        var builder = try @import("../portfolio/forced_history_batch.zig").build(&archive_shard.economic_projection, forced_id, origin, self.shard.authoritativeBarrier(), qualification.closure);
        var view = try builder.batch(self.shard.business_history_root, if (self.shard.business_history_root) |previous| previous.epoch else 1);
        self.committing_order_archive = true;
        defer self.committing_order_archive = false;
        const receipt = try self.store.publishOrderHistory(self.io, view.value());
        _ = try self.apply(.{ .core = .{ .identity = forced_id, .account_scope = if (self.shard.decision_domain_identity != 0) account else null, .payload = .{ .forced_archive_committed = .{ .forced_id = forced_id, .qualification_digest = qualification.digest(), .receipt = receipt, .evidence = evidence } } } });
        try gateway.acknowledgeEconomicHistory(&self.shard);
        return receipt.root;
    }

    pub fn archiveControlHistory(self: *Owner, gateway: *execution.Gateway) !history.Root {
        if (!self.ready or self.closed or self.checkpoint_pending or self.committing_order_archive) return error.DecisionLogUnavailable;
        try gateway.completePreviousOrderArchive(&self.shard);
        if (self.shard.last_business_archive_kind != null and self.shard.last_business_archive_kind != .order) try gateway.acknowledgeEconomicHistory(&self.shard);
        const origin = try self.shard.businessOrigin();
        var builder: @import("../trading/control_history_batch.zig").Builder = undefined;
        try builder.init(&self.shard, origin);
        const digest = builder.qualification.digest();
        const previous = self.shard.business_history_root;
        self.committing_order_archive = true;
        defer self.committing_order_archive = false;
        errdefer self.closeAdmission();
        const receipt = try self.store.publishOrderHistory(self.io, builder.batch(previous));
        _ = try history.verifyReceipt(receipt, origin, digest, previous);
        _ = try self.apply(.{ .core = .{ .identity = try std.math.add(u64, builder.qualification.barrier, 1), .payload = .{ .control_archive_committed = .{ .qualification_digest = digest, .receipt = receipt } } } });
        try gateway.acknowledgeEconomicHistory(&self.shard);
        return receipt.root;
    }

    pub fn archiveFundingHistory(self: *Owner, funding_id: u64, gateway: *execution.Gateway) !history.Root {
        return self.archiveFundingHistoryForAccount(self.shard.exchange_account_identity, funding_id, gateway);
    }

    pub noinline fn archiveFundingHistoryForAccount(self: *Owner, account: u128, funding_id: u64, gateway: *execution.Gateway) !history.Root {
        const account_view = &self.transaction_scratch;
        if (self.shard.decision_domain_identity != 0) try self.shard.copyAccountViewInto(account_view, account) else {
            if (account != self.shard.exchange_account_identity) return error.CanonicalScopeMismatch;
            @memcpy(std.mem.asBytes(account_view), std.mem.asBytes(&self.shard));
        }

        if (!self.ready or self.closed or self.checkpoint_pending or self.committing_order_archive) return error.DecisionLogUnavailable;
        if (self.shard.pending_history_candidate != null or self.shard.pending_safety_history_candidate != null or self.shard.deferred_history_admission_count != 0) return error.HistoryLookupDeferred;
        gateway.completePreviousOrderArchive(&self.shard) catch |err| {
            self.closeAdmission();
            return err;
        };
        if (self.shard.last_business_archive_kind != null and self.shard.last_business_archive_kind != .order) try gateway.acknowledgeEconomicHistory(&self.shard);
        const origin = try self.shard.businessOrigin();
        _ = try account_view.prepareFundingArchive(funding_id, origin, self.shard.authoritativeBarrier());
        var builder = try @import("../portfolio/funding_history_batch.zig").build(&account_view.economic_projection, funding_id, origin, self.shard.authoritativeBarrier());
        const previous = self.shard.business_history_root;
        var view = try builder.batch(previous, if (previous) |root| root.epoch else 1);
        const qualification_digest = builder.qualification.digest();
        self.committing_order_archive = true;
        defer self.committing_order_archive = false;
        errdefer self.closeAdmission();
        const receipt = try self.store.publishOrderHistory(self.io, view.value());
        _ = try history.verifyReceipt(receipt, origin, qualification_digest, previous);
        _ = try self.apply(.{ .core = .{ .account_scope = if (self.shard.decision_domain_identity != 0) account else null, .identity = std.math.cast(u64, funding_id) orelse return error.HistoryPendingIdentityCapacity, .payload = .{ .funding_archive_committed = .{ .funding_id = funding_id, .qualification_digest = qualification_digest, .receipt = receipt } } } });
        try gateway.acknowledgeEconomicHistory(&self.shard);
        return receipt.root;
    }

    pub fn resumeFundingArchive(self: *Owner, gateway: *execution.Gateway) !void {
        try gateway.acknowledgeEconomicHistory(try self.source());
    }

    pub fn archiveReconciliationWindowHistory(self: *Owner, window_id: u128, gateway: *execution.Gateway) !history.Root {
        return self.archiveReconciliationWindowHistoryForAccount(self.shard.exchange_account_identity, window_id, gateway);
    }

    pub noinline fn archiveReconciliationWindowHistoryForAccount(self: *Owner, account: u128, window_id: u128, gateway: *execution.Gateway) !history.Root {
        const account_view = &self.transaction_scratch;
        if (self.shard.decision_domain_identity != 0) try self.shard.copyAccountViewInto(account_view, account) else {
            if (account != self.shard.exchange_account_identity) return error.CanonicalScopeMismatch;
            @memcpy(std.mem.asBytes(account_view), std.mem.asBytes(&self.shard));
        }

        if (!self.ready or self.closed or self.checkpoint_pending or self.committing_order_archive) return error.DecisionLogUnavailable;
        if (self.shard.pending_history_candidate != null or self.shard.pending_safety_history_candidate != null or self.shard.deferred_history_admission_count != 0) return error.HistoryLookupDeferred;
        gateway.completePreviousOrderArchive(&self.shard) catch |err| {
            self.closeAdmission();
            return err;
        };
        if (self.shard.last_business_archive_kind != null and self.shard.last_business_archive_kind != .order) try gateway.acknowledgeEconomicHistory(&self.shard);
        const origin = try self.shard.businessOrigin();
        var builder = try @import("../portfolio/reconciliation_history_batch.zig").build(account_view, window_id, origin, self.shard.authoritativeBarrier());
        const previous = self.shard.business_history_root;
        var view = try builder.batch(previous, if (previous) |root| root.epoch else 1);
        const qualification_digest = builder.qualification.digest();
        self.committing_order_archive = true;
        defer self.committing_order_archive = false;
        errdefer self.closeAdmission();
        const receipt = try self.store.publishOrderHistory(self.io, view.value());
        _ = try history.verifyReceipt(receipt, origin, qualification_digest, previous);
        _ = try self.apply(.{ .core = .{ .account_scope = if (self.shard.decision_domain_identity != 0) account else null, .identity = try std.math.add(u64, self.shard.authoritativeBarrier(), 1), .payload = .{ .reconciliation_archive_committed = .{ .window_id = window_id, .qualification_digest = qualification_digest, .receipt = receipt } } } });
        try gateway.acknowledgeEconomicHistory(&self.shard);
        return receipt.root;
    }

    pub fn resumeReconciliationWindowArchive(self: *Owner, gateway: *execution.Gateway) !void {
        try gateway.acknowledgeEconomicHistory(try self.source());
    }

    pub fn closeAdmission(self: *Owner) void {
        self.closed = true;
        self.shard.recovery_admission_pending = true;
    }

    /// Recovery owns the exhaustive durable ingress sweep. The trusted Venue
    /// consumer must drain/apply every newly decoded fact before returning.
    /// A fault or incomplete sweep leaves admission closed; successful replay
    /// never clears the shard's durable economic/OMS safety latches.
    pub fn replayCommittedIngress(self: *Owner, stream: durable.StreamIdentity, consumer: raw_ingress.ReplayConsumer) !void {
        const bound = self.recovery_ingress orelse return error.DecisionLogUnavailable;
        const ingress_store = self.recovery_ingress_store orelse return error.DecisionLogUnavailable;
        if (!self.ready or self.closed or !self.shard.recovery_admission_pending or
            self.store.safetyGate() != .open or !std.meta.eql(stream, bound))
            return error.DecisionLogUnavailable;
        if (self.private_boundary != null and !self.private_seed_restored) return error.PrivateRecoveryBoundaryUnavailable;
        const before = try ingress_store.recover(self.io, stream);
        if (self.private_boundary) |boundary|
            try raw_ingress.replayCommittedAfter(ingress_store, self.io, stream, boundary.raw_sequence, 2 * 1024 * 1024, consumer)
        else
            try raw_ingress.replayCommitted(ingress_store, self.io, stream, consumer);
        const after = try ingress_store.recover(self.io, stream);
        if (self.closed or self.store.safetyGate() != .open or after.gate != .open or
            after.last_sequence != before.last_sequence or after.committed_barrier != before.committed_barrier)
            return error.DecisionLogUnavailable;
        try self.completeIngressRecovery();
        self.recovery_ingress_store = null;
    }

    /// Call after the complete ingress replay has been verified by its owner.
    pub fn completeIngressRecovery(self: *Owner) !void {
        _ = try self.source();
        if (self.private_boundary != null and !self.private_seed_restored)
            return error.PrivateRecoveryBoundaryUnavailable;
        self.recovery_ingress_verified = true;
        self.shard.recovery_admission_pending = self.checkpoint_pending;
    }

    /// Seal a genuinely ingested bootstrap before allowing dispatch.
    pub fn sealBootstrap(self: *Owner) !void {
        if (self.ready or self.shard.recovery_admission_pending)
            return error.DecisionLogUnavailable;
        self.checkpointCommitted(null) catch return error.DecisionLogUnavailable;
        self.ready = true;
    }

    /// Publish a complete old barrier before its verified continuation can
    /// reclaim the resident trace. No candidate becomes sendable before commit.
    pub fn checkpoint(self: *Owner) !void {
        if (!self.ready) return error.DecisionLogUnavailable;
        if (self.checkpoint_pending and self.decision_journal.records == 0) return self.completeCheckpoint();
        self.checkpointCommitted(null) catch return error.DecisionLogUnavailable;
    }

    /// Scratch belongs to the caller and may be reused after this synchronous call.
    /// It is never part of authoritative state, a digest, or a durable snapshot.
    pub fn checkpointWithScratch(self: *Owner, scratch: []u8) !void {
        if (!self.ready) return error.DecisionLogUnavailable;
        if (self.checkpoint_pending and self.decision_journal.records == 0) return self.completeCheckpoint();
        self.checkpointCommitted(scratch) catch return error.DecisionLogUnavailable;
    }

    pub fn checkpointPrivate(self: *Owner, boundary: PrivateRecoveryBoundary, seed: []const u8) !void {
        errdefer self.closeAdmission();
        try validatePrivateBoundary(boundary);
        if (!self.ready or self.closed or self.checkpoint_pending or seed.len == 0 or seed.len > self.private_resume.len or
            boundary.schema != 1 or boundary.decision_stream != self.stream.id or
            boundary.decision_barrier != self.shard.authoritativeBarrier() or
            !std.mem.eql(u8, &boundary.core_digest, &self.shard.canonicalStateDigest()))
            return error.PrivateRecoveryBoundaryUnavailable;
        var seed_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(seed, &seed_digest, .{});
        if (!std.mem.eql(u8, &seed_digest, &boundary.seed_digest)) return error.InvalidPrivateResumeCheckpoint;
        self.private_boundary = boundary;
        @memcpy(self.private_resume[0..seed.len], seed);
        self.private_resume_len = seed.len;
        try self.checkpoint();
    }

    fn durableSnapshot(self: *const Owner, core_snapshot: []const u8, destination: []u8) ![]const u8 {
        const boundary = self.private_boundary orelse return core_snapshot;
        if (destination.len < 20) return error.SnapshotTooLarge;
        const metadata = try @import("../persistence/snapshot_codec.zig").encodeBare(destination[20..], boundary);
        const len = 20 + metadata.len + core_snapshot.len + self.private_resume_len;
        if (len > destination.len) return error.SnapshotTooLarge;
        @memcpy(destination[0..8], private_bundle_magic);
        std.mem.writeInt(u32, destination[8..12], @intCast(metadata.len), .little);
        std.mem.writeInt(u32, destination[12..16], @intCast(core_snapshot.len), .little);
        std.mem.writeInt(u32, destination[16..20], @intCast(self.private_resume_len), .little);
        @memcpy(destination[20 + metadata.len ..][0..core_snapshot.len], core_snapshot);
        @memcpy(destination[20 + metadata.len + core_snapshot.len ..][0..self.private_resume_len], self.private_resume[0..self.private_resume_len]);
        return destination[0..len];
    }

    /// Resume an already durable rotation; recovery itself never writes or sends.
    pub fn completeCheckpoint(self: *Owner) !void {
        errdefer self.closeAdmission();
        if (!self.ready or self.closed or !self.checkpoint_pending or self.decision_journal.records != 0 or self.store.safetyGate() != .open)
            return error.DecisionLogUnavailable;
        const barrier = self.shard.authoritativeBarrier();
        const generation = try std.math.add(u64, self.shard.checkpointGeneration(), 1);
        const archive = try self.store.archiveReceipt(self.io, self.stream);
        if (!std.meta.eql(archive.stream, self.stream) or archive.covered_first != 1 or archive.covered_last != barrier or
            archive.segment_count != generation or !try self.store.verifyArchiveReceipt(self.io, self.stream, barrier, archive.ordered_root))
            return error.DecisionLogUnavailable;
        const receipt = try self.shard.checkpointReceipt(self.stream.id, generation, archive.ordered_root);
        try self.commitCheckpointReceipt(receipt);
    }
    fn checkpointCommitted(self: *Owner, scratch: ?[]u8) !void {
        errdefer self.closeAdmission();
        if (self.closed or self.store.safetyGate() != .open or self.shard.authoritativeBarrier() == 0 or
            self.shard.authoritativeBarrier() != self.decision_journal.last_sequence or self.decision_journal.records == 0)
            return error.DecisionLogUnavailable;
        const barrier = self.shard.authoritativeBarrier();
        const generation = try std.math.add(u64, self.shard.checkpointGeneration(), 1);
        var sealed = self.decision_journal;
        if (!sealed.sealed) try sealed.seal();
        // A recovered seal may already have published this exact barrier.
        // Reuse its committed snapshot: the restart admission fence is runtime
        // state and must not create a conflicting snapshot object at that barrier.
        var already_published = false;
        if (self.checkpoint_pending and self.decision_journal.sealed) {
            const published = try self.store.recover(self.io, self.stream);
            if (published.snapshot_barrier == barrier and published.snapshot.len != 0) {
                const view = try privateCheckpointView(published.snapshot);
                const restored = try std.heap.page_allocator.create(trading.TradingShard);
                defer std.heap.page_allocator.destroy(restored);
                const restored_barrier = try trading.TradingShard.restoreSnapshotInto(restored, view.core_snapshot);
                if (restored_barrier != barrier or !std.mem.eql(u8, &restored.canonicalStateDigest(), &self.shard.canonicalStateDigest()))
                    return error.DecisionLogUnavailable;
                already_published = true;
            }
        }
        if (!already_published) {
            if (scratch) |storage| {
                if (storage.len < durable.max_snapshot_bytes) return error.SnapshotTooLarge;
                const owner_start = @intFromPtr(self);
                const scratch_start = @intFromPtr(storage.ptr);
                const owner_end = try std.math.add(usize, owner_start, @sizeOf(Owner));
                const scratch_end = try std.math.add(usize, scratch_start, storage.len);
                if (scratch_start < owner_end and owner_start < scratch_end) return error.CheckpointScratchAliasesOwner;
            }
            const snapshot_buffer = scratch orelse try std.heap.page_allocator.alloc(u8, durable.max_snapshot_bytes);
            defer if (scratch == null) std.heap.page_allocator.free(snapshot_buffer);
            const core_snapshot = try self.shard.snapshot(&sealed, barrier, snapshot_buffer);
            const bundle_buffer: []u8 = if (self.private_boundary != null) try std.heap.page_allocator.alloc(u8, durable.max_snapshot_bytes) else snapshot_buffer[0..0];
            defer if (self.private_boundary != null) std.heap.page_allocator.free(bundle_buffer);
            const snapshot = try self.durableSnapshot(core_snapshot, bundle_buffer);
            if (!self.decision_journal.sealed) try self.store.seal(self.io, self.stream);
            try self.store.publishSnapshot(self.io, self.stream, barrier, snapshot);
        }
        try self.store.rotate(self.io, self.stream);
        const archive = try self.store.archiveReceipt(self.io, self.stream);
        var payload_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(sealed.bytes(), &payload_digest, .{});
        if (!std.meta.eql(archive.stream, self.stream) or archive.covered_first != 1 or archive.covered_last != barrier or
            archive.segment_count != generation or archive.latest_first_sequence != barrier - sealed.records + 1 or
            archive.latest_last_sequence != barrier or archive.latest_byte_len != sealed.bytes().len or
            !std.mem.eql(u8, &archive.latest_payload_digest, &payload_digest))
            return error.DecisionLogUnavailable;
        const receipt = try self.shard.checkpointReceipt(self.stream.id, generation, archive.ordered_root);
        const next_sequence = try std.math.add(u64, barrier, 1);
        self.decision_journal = journal.Journal.initAt(next_sequence);
        try self.commitCheckpointReceipt(receipt);
    }

    fn commitCheckpointReceipt(self: *Owner, receipt: trading.CheckpointReceipt) !void {
        self.committing_checkpoint = true;
        defer self.committing_checkpoint = false;
        _ = try self.apply(.{ .core = .{ .identity = receipt.generation, .payload = .{ .checkpoint_committed = receipt } } });
        self.checkpoint_pending = false;
        if (self.recovery_ingress_verified) self.shard.recovery_admission_pending = false;
    }

    pub fn source(self: *const Owner) !*const trading.TradingShard {
        if (!self.ready or self.closed or self.store.safetyGate() != .open)
            return error.DecisionLogUnavailable;
        return &self.shard;
    }

    pub fn committedCutoverPause(self: *Owner, operation: u128) !bool {
        const shard = try self.source();
        const state = &shard.operational_state;
        for (state.command_history[0..state.command_count]) |entry| {
            const command = entry.command;
            if (command.command_identity == operation)
                return command.kind == .trading_pause and command.content_hash == operation;
        }
        if (shard.pending_history_candidate) |*pending| {
            const key = pending.request.key.identity;
            if (key == .operational_command and key.operational_command == operation)
                return error.CutoverEvidenceUnavailable;
        }
        const root = shard.business_history_root orelse return false;
        errdefer self.closeAdmission();
        const request: history.LookupRequest = .{
            .pending_id = operation,
            .key = .{ .origin = root.origin, .identity = .{ .operational_command = operation } },
            .candidate_payload_digest = @splat(0),
            .original_input_digest = @splat(0),
            .root_digest = root.root_digest,
            .epoch = root.epoch,
            .barrier = root.barrier,
        };
        const result = try self.store.queryOrderHistory(self.io, request);
        switch (try history.verifyResult(request, &result.proof, root)) {
            .proven_first => return false,
            .same, .conflict => {
                try history.validateRecord(&result);
                const command = try snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], trading.operational.ControlCommand);
                return command.kind == .trading_pause and command.content_hash == operation;
            },
            else => return error.CutoverEvidenceUnavailable,
        }
    }

    /// Whether the Writer still needs to seal its bootstrap.
    pub fn isBootstrapping(self: *const Owner) bool {
        return !self.ready;
    }

    /// Read bootstrap facts for configuration and activation before admission.
    pub fn bootstrapSource(self: *const Owner) !*const trading.TradingShard {
        if (!self.isBootstrapping() or self.closed or self.store.safetyGate() != .open)
            return error.DecisionLogUnavailable;
        return &self.shard;
    }

    /// Private recovery exports a durable bootstrap barrier before Host activation.
    pub fn bootstrapSnapshot(self: *const Owner, destination: []u8) !CommittedSnapshot {
        const shard = try self.bootstrapSource();
        const barrier = shard.authoritativeBarrier();
        if (barrier != self.decision_journal.last_sequence) return error.DecisionLogUnavailable;
        const committed = try self.store.recover(self.io, self.stream);
        if (committed.committed_barrier != barrier or committed.last_sequence != barrier)
            return error.DecisionLogUnavailable;
        return self.snapshotEvidence(shard, destination);
    }

    /// Export the selected outbox rows and their current source facts from one
    /// durable cutoff. The transaction scratch is idle during this Writer turn.
    pub fn committedSimulationDispatch(self: *Owner, ids: []const u64, books: [2]?LiveBook, destination: []u8) ![]const u8 {
        const shard = try self.simulationHandoffSource();
        var group: DispatchGroup = .{
            .stream = self.stream.id,
            .domain = shard.decision_domain_identity,
            .deployment = shard.deployment.header.?.identity,
            .deployment_digest = shard.deployment.header.?.expected_digest,
            .barrier = shard.authoritativeBarrier(),
        };
        if (ids.len == 0 or ids.len > group.members.len) return error.InvalidDispatchBatch;
        var liquidity: CommittedLiquidity = .{};
        if (books[0] != null and books[1] != null) {
            for (&liquidity.books, books) |*slot, book| {
                slot.* = book;
                if (slot.*) |*value| value.available = value.snapshot.depth;
            }
            try self.replayCommittedSegments(.{ .ptr = &liquidity, .consume_fn = CommittedLiquidity.consume });
        }
        for (ids, 0..) |id, index| {
            if (id == 0 or std.mem.indexOfScalar(u64, ids[0..index], id) != null) return error.InvalidDispatchBatch;
            group.members[index] = .{ .command_id = id, .evidence = self.simulatedCommandEvidence(shard, id) };
            if (group.members[index].?.evidence) |*evidence| {
                for (liquidity.books) |entry| {
                    const book = entry orelse continue;
                    if (book.snapshot.instrument == evidence.source.command.instrument and book.envelope.venue == evidence.venue)
                        evidence.book = book;
                }
            }
        }
        const encode_start = trace.stamp(self.io);
        const bytes = try snapshot_codec.encodeBare(destination, &group);
        trace.record(self.io, "dispatch_evidence_codec_encode", encode_start, bytes.len);
        return bytes;
    }

    fn simulationHandoffSource(self: *const Owner) !*const trading.TradingShard {
        const shard = try self.source();
        if (self.hasPendingCheckpoint() or self.ingressRecoveryPending() or !shard.deployment.sealed or
            shard.authoritativeBarrier() != self.decision_journal.last_sequence or shard.decision_stream_identity != self.stream.id)
            return error.DecisionLogUnavailable;
        return shard;
    }

    fn simulationCycleOrder(
        self: *const Owner,
        shard: *const trading.TradingShard,
        command: trading.oms.Command,
        cursor: u64,
    ) !struct { order: trading.oms.Order, source: execution.CommittedCycleOrder, capability: shard_event.CapabilityProfileActivation } {
        const barrier = shard.authoritativeBarrier();
        if (cursor == 0 or cursor > barrier) return error.InvalidQueryCursor;
        const order = shard.oms.orderById(command.order_id) orelse return error.UnknownOrder;
        const account = shard.deployment.account(order.exchange_account) orelse return error.UnknownAccount;
        const instrument = shard.pairInstrument(order.exchange_account, order.instrument) orelse return error.UnknownOmsInstrument;
        const capability = instrument.capability orelse return error.InvalidOrderQueryEvidence;
        if (account.environment != .simulation or capability.environment != .simulation or capability.venue != account.venue or
            capability.exchange_account != order.exchange_account or capability.instrument != order.instrument or
            shard.deployment.owner(order.exchange_account, order.instrument) != shard.decision_domain_identity or
            !shard.deployment.ownsPortfolio(shard.decision_domain_identity, order.portfolio) or
            command.authority.exchange_account != order.exchange_account or command.authority.virtual_portfolio != order.portfolio or
            command.instrument != order.instrument or command.strategy_instance != order.strategy_instance or
            !std.meta.eql(command.client_order_id, order.client_order_id))
            return error.InvalidOrderQueryEvidence;
        var wire_client_order_id: ?canonical.ClientOrderId = null;
        for (shard.dispatch_ingress_history[0..shard.dispatch_ingress_history_count]) |receipt| {
            const body = receipt.body;
            if (body.command != command.command_id or body.account != order.exchange_account or body.venue != account.venue or
                body.state == .not_sent or body.client_order_id.len == 0) continue;
            if (wire_client_order_id) |earlier|
                if (!std.meta.eql(earlier, body.client_order_id)) return error.InvalidOrderQueryEvidence;
            wire_client_order_id = body.client_order_id;
        }
        return .{
            .order = order,
            .capability = capability,
            .source = .{
                .origin = .{ .decision_stream = self.stream.id, .account = order.exchange_account, .portfolio = order.portfolio },
                .barrier = barrier,
                .cursor = cursor,
                .command = command,
                .wire_client_order_id = wire_client_order_id,
                .venue = account.venue,
                .session = capability.adapter_session,
            },
        };
    }

    pub fn committedSimulationOrderQuery(self: *const Owner, query: host_gateway.OrderQuery) !?SimulationOrderQuery {
        const shard = try self.simulationHandoffSource();
        const command = shard.cycleOrderCommand(query.strategy, query.first_sequence, query.intent_sequence) catch return null;
        const cycle = try self.simulationCycleOrder(shard, command, query.cursor);
        if (!(try @import("production_cycle_projection.zig").orderView(shard, cycle.order)).queryable) return null;
        return .{
            .order = cycle.source,
            .capability = cycle.capability,
            .identity = @max(query.cursor, try std.math.add(u64, cycle.order.last_reconciliation_id, 1)),
            .ingress_sequence = simulationIngressSequence(shard, cycle.source.venue, cycle.order.exchange_account),
            .venue_order = try execution.Gateway.cycleVenueOrder(shard, cycle.order, cycle.source.venue),
        };
    }

    pub fn committedSimulationOrderConfirmation(self: *const Owner, query: host_gateway.OrderQuery) !?SimulationOrderConfirmation {
        const shard = try self.simulationHandoffSource();
        // The strategy can close its cycle before the Gateway receives the Writer's confirmation.
        const command = for (shard.oms.command_history[0..shard.oms.command_history_count]) |original| {
            if (original.operation == .place and original.strategy_instance == query.strategy and
                original.intent_sequence == query.intent_sequence and original.authority.cycle.identity == query.first_sequence)
                break original;
        } else return null;
        const cycle = try self.simulationCycleOrder(shard, command, query.cursor);
        const result = execution.OrderReconciliation.fromOrder(cycle.order);
        if (result.status == .unresolved) return null;
        return .{ .order = cycle.source, .reconciliation = result };
    }

    fn simulationIngressSequence(shard: *const trading.TradingShard, venue: canonical.VenueIdentity, account: u128) u64 {
        const stream = shard.deployment.shadowFactStream(shard.decision_stream_identity, account) orelse 1;
        var sequence: u64 = 0;
        for (shard.canonical_ingress_cursors[0..shard.canonical_ingress_cursor_count]) |cursor| {
            if (cursor.scope.venue == venue and cursor.scope.account == account and cursor.identity.stream == stream)
                sequence = @max(sequence, cursor.identity.sequence);
        }
        return sequence;
    }

    fn simulatedCommandEvidence(self: *Owner, shard: *const trading.TradingShard, id: u64) ?SimulationDispatchEvidence {
        const outbox_command = shard.oms.findCommand(id) orelse return null;
        const account = outbox_command.authority.exchange_account;
        const deployed = shard.deployment.account(account) orelse return null;
        if (deployed.environment != .simulation or
            shard.deployment.owner(account, outbox_command.instrument) != shard.decision_domain_identity)
            return null;
        const account_view = if (account == shard.primary_account_identity) shard else view: {
            shard.copyAccountViewInto(&self.transaction_scratch, account) catch return null;
            break :view &self.transaction_scratch;
        };
        const evidence = execution.CommittedCommand.fromAccount(account_view, outbox_command, true) catch return null;
        if (evidence.origin.decision_stream != self.stream.id or evidence.history_origin.decision_stream != self.stream.id)
            return null;
        const registry = account_view.activatedAssets();
        var result: SimulationDispatchEvidence = .{
            .source = evidence,
            .assets = @splat(null),
            .venue = deployed.venue,
            .ingress_sequence = simulationIngressSequence(shard, deployed.venue, account),
        };
        for (registry.entries[0..registry.count], 0..) |entry, index| result.assets[index] = entry;
        return result;
    }

    /// A read-only, schema-checked copy for the execution role. The source
    /// remains the committed decision owner; this copy grants no send ability.
    pub fn committedSnapshot(self: *const Owner, destination: []u8) ![]const u8 {
        _ = try self.source();
        return self.encodeSnapshot(destination);
    }

    /// Export the snapshot together with the committed identity for role handoff.
    pub fn committedSnapshotEvidence(self: *const Owner, destination: []u8) !CommittedSnapshot {
        return self.snapshotEvidence(try self.source(), destination);
    }

    fn snapshotEvidence(self: *const Owner, shard: *const trading.TradingShard, destination: []u8) !CommittedSnapshot {
        return .{
            .bytes = try self.encodeSnapshot(destination),
            .barrier = shard.authoritativeBarrier(),
            .digest = shard.canonicalStateDigest(),
        };
    }

    fn encodeSnapshot(self: *const Owner, destination: []u8) ![]const u8 {
        var sealed = self.decision_journal;
        if (!sealed.sealed) try sealed.seal();
        return self.shard.snapshot(&sealed, self.shard.authoritativeBarrier(), destination);
    }

    pub fn hasPendingCheckpoint(self: *const Owner) bool {
        return self.checkpoint_pending;
    }

    pub fn ingressRecoveryPending(self: *const Owner) bool {
        return self.shard.recovery_admission_pending;
    }

    /// Return the private checkpoint boundary installed on this Writer.
    pub fn privateRecoveryBoundary(self: *const Owner) ?PrivateRecoveryBoundary {
        return self.private_boundary;
    }

    /// Bind decoder recovery to this Writer's checkpoint and raw archive.
    pub fn verifyPrivateRecoveryBoundary(self: *const Owner, boundary: PrivateRecoveryBoundary) !void {
        const expected = self.private_boundary orelse return error.PrivateRecoveryBoundaryUnavailable;
        const store = self.recovery_ingress_store orelse return error.PrivateRecoveryBoundaryUnavailable;
        const stream = self.recovery_ingress orelse return error.PrivateRecoveryBoundaryUnavailable;
        if (!std.meta.eql(boundary, expected) or !std.meta.eql(boundary.raw_stream, stream) or
            !try store.verifyArchiveReceipt(self.io, stream, boundary.raw_sequence, boundary.raw_archive_root))
            return error.PrivateRecoveryBoundaryUnavailable;
    }

    /// Confirm restoration after verifying the boundary and matching the decoded seed.
    pub fn confirmPrivateSeedRestored(self: *Owner) void {
        self.private_seed_restored = true;
    }

    /// Require a complete recovery at the current committed deployment.
    pub fn requireStableRecovery(self: *const Owner) !void {
        const shard = self.source() catch return error.CoreRecoveryIncomplete;
        if (self.ingressRecoveryPending() or self.decision_journal.last_sequence != shard.authoritativeBarrier())
            return error.CoreRecoveryIncomplete;
        if (shard.deployment.sealed) {
            const anchor = self.deployment_anchor orelse return error.DeploymentAnchorRequired;
            if (!std.mem.eql(u8, &anchor, &shard.deployment.header.?.expected_digest)) return error.DeploymentDigestMismatch;
        }
    }

    /// UTC evidence from the current committed tail. Continuity requires
    /// every fact since the supplied barrier to still be in that tail.
    pub fn committedTailUtc(self: *const Owner, continuity: ?struct { barrier: u64, utc_ns: u64 }) !?u64 {
        _ = try self.source();
        var reader = try journal.Reader.init(self.decision_journal.bytes());
        if (continuity) |previous| {
            if (reader.next_sequence - 1 > previous.barrier) return error.RecoveryClockUnavailable;
        }
        var latest: ?u64 = null;
        var previous_utc = if (continuity) |previous| previous.utc_ns else 0;
        while (true) switch (try reader.next()) {
            .record => |record| {
                if (record.flags & journal.input_flag == 0 or !record.time_presence.wall) continue;
                if (continuity) |previous| {
                    if (record.sequence > previous.barrier) {
                        if (record.wall_time < previous_utc) return error.RecoveryClockUnavailable;
                        previous_utc = record.wall_time;
                    }
                }
                latest = @max(latest orelse 0, record.wall_time);
            },
            .end => return latest,
        };
    }

    pub fn checkpointCommittedTail(self: *Owner) !void {
        if (self.decision_journal.records != 0) try self.checkpoint();
    }

    pub fn replayCommittedSegments(self: *const Owner, consumer: durable.SegmentConsumer) !void {
        _ = try self.source();
        try self.store.replaySegments(self.io, self.stream, consumer);
    }

    /// Read the checkpoint and barrier for a private ingress sweep.
    pub fn privateRecoveryHistory(self: *const Owner) !PrivateRecoveryHistory {
        const shard = self.source() catch return error.PrivateRecoveryHistoryUnavailable;
        const recovered = try recoverPrivateHistory(self.store, self.io, self.stream);
        if (recovered.barrier != shard.authoritativeBarrier()) return error.PrivateRecoveryHistoryUnavailable;
        return recovered;
    }

    /// Borrow the committed resident tail for synchronous strategy catch-up.
    pub fn committedTail(self: *const Owner) !*const journal.Journal {
        const shard = if (self.isBootstrapping()) try self.bootstrapSource() else try self.source();
        if (self.decision_journal.last_sequence != shard.authoritativeBarrier()) return error.DecisionLogUnavailable;
        return &self.decision_journal;
    }

    pub fn verifySnapshotArchive(self: *const Owner, snapshot: *const trading.TradingShard) !bool {
        if (snapshot.checkpointGeneration() == 0) return true;
        return self.store.verifyArchiveReceipt(self.io, self.stream, snapshot.checkpointArchiveBarrier(), snapshot.checkpointArchiveRoot());
    }

    /// Identify the stable segment prefix at a StrategyHost snapshot boundary.
    pub fn committedBoundaryDigest(self: *const Owner, barrier: u64) ![32]u8 {
        const current = (try self.source()).authoritativeBarrier();
        if (barrier == 0 or barrier > current) return error.InvalidReplayBarrier;
        const Search = struct {
            barrier: u64,
            digest: ?[32]u8 = null,

            fn segment(context: *anyopaque, bytes: []const u8) !void {
                const search: *@This() = @ptrCast(@alignCast(context));
                var reader = try journal.Reader.init(bytes);
                while (true) {
                    switch (try reader.next()) {
                        .end => return,
                        .record => |record| if (record.sequence == search.barrier) {
                            var result: [32]u8 = undefined;
                            std.crypto.hash.sha2.Sha256.hash(bytes[0..reader.offset], &result, .{});
                            search.digest = result;
                            return error.CommittedRecordFound;
                        },
                    }
                }
            }
        };
        var search: Search = .{ .barrier = barrier };
        self.replayCommittedSegmentsAfter(barrier - 1, std.math.maxInt(usize), .{
            .ptr = &search,
            .consume_fn = Search.segment,
        }) catch |err| switch (err) {
            error.CommittedRecordFound => return search.digest.?,
            else => return err,
        };
        return error.CommittedSequenceGap;
    }

    pub fn openCommittedReplay(self: *const Owner, allocator: std.mem.Allocator, after: u64, through: u64) !?durable.ReplayCursor {
        if (through > (try self.source()).authoritativeBarrier()) return error.InvalidReplayBarrier;
        return self.store.openReplay(self.io, allocator, self.stream, after, through, std.math.maxInt(usize));
    }

    pub fn replayCommittedSegmentsAfter(self: *const Owner, after: u64, byte_budget: usize, consumer: durable.SegmentConsumer) !void {
        _ = try self.source();
        try self.store.replaySegmentsAfter(self.io, self.stream, after, byte_budget, consumer);
    }

    pub fn appliedHostActivation(self: *const Owner, strategy: u128) !host_gateway.AppliedActivation {
        const shard = try self.source();
        return shard.appliedHostActivationForStrategy(&self.decision_journal, strategy);
    }

    pub fn activateHostGateway(self: *const Owner, gateway: *host_gateway.Gateway) !void {
        try gateway.activate(try self.source(), &self.decision_journal);
    }

    /// Preserve the full decision sequence, including cold proof and derived facts.
    pub fn nextCommittedRecord(self: *const Owner, after: u64, buffer: []u8) !CommittedRecord {
        const barrier = (try self.source()).authoritativeBarrier();
        if (after > barrier) return error.CursorAheadOfCommit;
        if (after == barrier) return .{ .cursor = barrier };
        const Search = struct {
            after: u64,
            through: u64,
            buffer: []u8,
            result: ?journal.Record = null,

            fn segment(context: *anyopaque, bytes: []const u8) !void {
                const search: *@This() = @ptrCast(@alignCast(context));
                var reader = try journal.Reader.init(bytes);
                while (true) switch (try reader.next()) {
                    .end => return,
                    .record => |record| {
                        if (record.sequence <= search.after) continue;
                        if (record.sequence > search.through or record.sequence != search.after + 1)
                            return error.CommittedSequenceGap;
                        if (record.payload.len > search.buffer.len) return error.CommittedRecordBufferTooSmall;
                        const payload = search.buffer[0..record.payload.len];
                        @memcpy(payload, record.payload);
                        search.result = record;
                        search.result.?.payload = payload;
                        return error.CommittedRecordFound;
                    },
                };
            }
        };
        var search: Search = .{ .after = after, .through = barrier, .buffer = buffer };
        self.replayCommittedSegmentsAfter(after, std.math.maxInt(usize), .{
            .ptr = &search,
            .consume_fn = Search.segment,
        }) catch |err| switch (err) {
            error.CommittedRecordFound => return .{ .cursor = search.result.?.sequence, .record = search.result.? },
            else => return err,
        };
        return error.CommittedSequenceGap;
    }
};

const CommittedLiquidity = struct {
    books: [2]?LiveBook = @splat(null),

    fn consume(context: *anyopaque, bytes: []const u8) !void {
        const self: *CommittedLiquidity = @ptrCast(@alignCast(context));
        var reader = try journal.Reader.init(bytes);
        while (true) {
            const record = switch (try reader.next()) {
                .end => return,
                .record => |record| record,
            };
            if (record.flags != journal.input_flag) continue;
            var input = try trading.decodeStableInput(record);
            if (input == .core and input.core.payload == .history_candidate_started)
                input = try trading.decodeStableInput(input.core.payload.history_candidate_started.originalRecord());
            if (input != .venue or input.venue.event != .fill or input.venue.envelope.source_cross_sequence == null) continue;
            const fill = input.venue.event.fill;
            for (&self.books) |*slot| {
                const book = if (slot.*) |*value| value else continue;
                if (book.envelope.venue != input.venue.envelope.venue or book.snapshot.instrument != fill.instrument or
                    book.snapshot.best_bid.rules_version != fill.price.rules_version) continue;
                const depth = &book.available.?;
                const levels = if (fill.side == .buy) depth.asks[0..depth.ask_count] else depth.bids[0..depth.bid_count];
                for (levels) |*level| {
                    if (level.ticks != fill.price.ticks or level.lots == null) continue;
                    level.lots = @max(0, level.lots.? - fill.quantity.lots);
                    break;
                }
            }
        }
    }
};

pub const CommittedSnapshot = struct {
    bytes: []const u8,
    barrier: u64,
    digest: [32]u8,
};

pub const CommittedRecord = struct {
    cursor: u64,
    record: ?journal.Record = null,
};

test "Demo owner closes persistence faults at their last proven barrier" {
    const fixture = @import("../testing/support/trading_shard_fixture.zig");
    const host = @import("../strategy/strategy_host_gateway.zig");
    const authorization: host.Authorization = .{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 1 };
    const genesis = fixture.genesisEvents(authorization, .cash);
    const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 93 };
    const Case = struct { point: durable.FaultPoint, seal: bool, expected_last: u64, expected_barrier: u64 };
    const cases = [_]Case{
        .{ .point = .append, .seal = false, .expected_last = 0, .expected_barrier = 0 },
        .{ .point = .commit, .seal = false, .expected_last = 1, .expected_barrier = 0 },
        .{ .point = .publish, .seal = true, .expected_last = 1, .expected_barrier = 1 },
    };
    for (cases) |case| {
        var memory = durable.MemoryAdapter.init();
        defer memory.deinit();
        const owner = try std.testing.allocator.create(Owner);
        defer std.testing.allocator.destroy(owner);
        try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
        if (case.seal) {
            _ = try owner.apply(genesis[0]);
            memory.injectFaultAt(.eio, case.point);
            try std.testing.expectError(error.DecisionLogUnavailable, owner.sealBootstrap());
        } else {
            memory.injectFaultAt(.eio, case.point);
            try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(genesis[0]));
        }
        const recovered = try memory.interface().recover(undefined, stream);
        try std.testing.expectEqual(durable.GateState.closed, memory.interface().safetyGate());
        try std.testing.expectEqual(case.expected_last, recovered.last_sequence);
        try std.testing.expectEqual(case.expected_barrier, recovered.committed_barrier);
        try std.testing.expectError(error.DecisionLogUnavailable, Owner.recoverInto(owner, memory.interface(), undefined, stream));
    }
}

test "optimization checkpoint scratch rejects short storage and owner alias before publication" {
    const allocator = std.testing.allocator;
    const fixture = @import("../testing/support/trading_shard_fixture.zig");
    for (0..2) |case| {
        const memory = try allocator.create(durable.MemoryAdapter);
        defer allocator.destroy(memory);
        memory.* = .initWithAllocator(allocator);
        defer memory.deinit();
        const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 908 };
        const Storage = struct { owner: Owner, padding: [durable.max_snapshot_bytes]u8 };
        const storage = try allocator.create(Storage);
        defer allocator.destroy(storage);
        const owner = &storage.owner;
        try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
        for (fixture.genesisEvents(.{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 0 }, .leveraged)) |event|
            _ = try owner.apply(event);
        try owner.sealBootstrap();
        const before = try memory.interface().recover(undefined, stream);
        const scratch = if (case == 0) @as([]u8, &.{}) else std.mem.asBytes(storage)[0..durable.max_snapshot_bytes];
        try std.testing.expectError(error.DecisionLogUnavailable, owner.checkpointWithScratch(scratch));
        try std.testing.expect(owner.closed);
        const after = try memory.interface().recover(undefined, stream);
        try std.testing.expectEqual(before.snapshot_barrier, after.snapshot_barrier);
        try std.testing.expectEqualSlices(u8, before.snapshot, after.snapshot);
    }
}

test "caller owned virgin bootstrap retains validation and leaves failed destination closed" {
    const allocator = std.testing.allocator;
    const memory = try allocator.create(durable.MemoryAdapter);
    defer allocator.destroy(memory);
    memory.* = .initWithAllocator(allocator);
    defer memory.deinit();
    const owner = try allocator.create(Owner);
    defer allocator.destroy(owner);
    const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 910 };
    try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
    try std.testing.expect(!owner.ready and !owner.closed);
    try std.testing.expectEqual(@as(u64, 0), owner.shard.authoritativeBarrier());
    try std.testing.expectEqualDeep(stream, owner.stream);
    try std.testing.expectError(error.DecisionLogUnavailable, Owner.bootstrapInto(owner, memory.interface(), undefined, .{ .domain = .control, .id = stream.id }));
    try std.testing.expect(!owner.ready and owner.closed);
    try std.testing.expectError(error.DecisionLogUnavailable, Owner.bootstrapInto(owner, memory.interface(), undefined, .{ .domain = .decision_log, .id = 0 }));
    memory.gate = .closed;
    try std.testing.expectError(error.DecisionLogUnavailable, Owner.bootstrapInto(owner, memory.interface(), undefined, stream));
    try std.testing.expect(!owner.ready and owner.closed);
}
