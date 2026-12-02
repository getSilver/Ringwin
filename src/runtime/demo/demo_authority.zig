//! Demo-only authoritative shard owner. Venue facts and core control facts
//! share one committed decision stream before the Gateway may observe state.

const std = @import("std");
const trace = @import("../hot_path_trace.zig");
const durable = @import("../../persistence/durable_store.zig");
const journal = @import("../../persistence/journal.zig");
const trading = @import("../../trading/trading_shard.zig");
const canonical = @import("../../model/canonical_event.zig");
const execution = @import("../../execution/execution_gateway.zig");
const venue = @import("../../execution/venue_adapter.zig");
const okx = @import("../../adapters/okx/okx_venue_adapter.zig");
const failover = @import("../failover.zig");
const raw_ingress = @import("../../persistence/raw_ingress.zig");
const history = @import("../../persistence/business_history.zig");
const snapshot_codec = @import("../../persistence/snapshot_codec.zig");
const safety_journal_budget = @import("../../trading/cold_business_candidate.zig").max_encoded_size +
    17 * (snapshot_codec.maxBareSize(history.LookupProof) + 64) + 20 * (journal.record_header_size + 41) + journal.footer_size;
const safety_snapshot_reserve = 1024 * 1024;

pub const max_private_resume_bytes = okx.max_resume_checkpoint_bytes;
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
    const boundary = try @import("../../persistence/snapshot_codec.zig").decodeBare(encoded[20..][0..metadata_len], PrivateRecoveryBoundary);
    try validatePrivateBoundary(boundary);
    const seed = encoded[20 + metadata_len + core_len ..];
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(seed, &digest, .{});
    if (!std.mem.eql(u8, &digest, &boundary.seed_digest)) return error.InvalidPrivateResumeCheckpoint;
    return .{ .core_snapshot = encoded[20 + metadata_len ..][0..core_len], .boundary = boundary, .seed = seed };
}

pub fn recoverPrivateCheckpoint(store: durable.Store, io: std.Io, stream: durable.StreamIdentity) !PrivateCheckpointView {
    const recovered = try store.recover(io, stream);
    if (recovered.status != .ready or recovered.gate != .open or recovered.last_sequence != recovered.committed_barrier)
        return error.PrivateRecoveryHistoryUnavailable;
    const view = try privateCheckpointView(recovered.snapshot);
    if (view.boundary) |boundary| if (boundary.decision_stream != stream.id or boundary.decision_barrier > recovered.snapshot_barrier)
        return error.InvalidPrivateResumeCheckpoint;
    return view;
}

/// Explicit local Demo policy. It supplies authorization limits, never an
/// account balance, lease token, Venue fact, or send proof.
pub const Policy = struct {
    pub const Startup = enum { virgin, recover };
    asset_definitions: []const canonical.AssetDefinition = &.{},
    schema: u16,
    startup: Startup,
    exchange_account: u128,
    portfolio_identity: u128,
    strategy_identity: u128,
    activation_identity: u128,
    config_version: u64,
    portfolio_allocation_atoms: i128,
    risk_limit_atoms: i128,
    price_tick_atoms: i128,
    lot_size: canonical.Decimal,
    native_settlement_atoms: bool = false,
    decision_stream_id: u64,
    dispatch_stream_id: u64,
    decision_domain: u64,
    node_identity: u64,

    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Policy) {
        const parsed = try std.json.parseFromSlice(Policy, gpa, bytes, .{});
        errdefer parsed.deinit();
        const value = parsed.value;
        if (value.schema != 3 or value.lot_size.coefficient <= 0 or value.lot_size.coefficient > std.math.maxInt(i64) or value.lot_size.scale > 18 or value.price_tick_atoms <= 0 or value.exchange_account == 0 or value.portfolio_identity == 0 or
            value.strategy_identity == 0 or value.activation_identity == 0 or value.config_version == 0 or
            value.portfolio_allocation_atoms <= 0 or value.risk_limit_atoms <= 0 or
            value.risk_limit_atoms > value.portfolio_allocation_atoms or
            value.decision_stream_id == 0 or value.dispatch_stream_id == 0 or
            value.decision_stream_id == value.dispatch_stream_id or value.decision_domain == 0 or value.node_identity == 0)
            return error.InvalidDemoPolicy;
        return parsed;
    }

    /// Must run before the first private account frame; Owner commits all units.
    pub fn activateAssets(self: Policy, owner: *Owner) !void {
        return self.activateAssetDefinitions(owner, false);
    }

    /// Only callers with transport disabled may admit explicit fixture evidence.
    pub fn activateAssetsForOfflineValidation(self: Policy, owner: *Owner) !void {
        return self.activateAssetDefinitions(owner, true);
    }

    fn activateAssetDefinitions(self: Policy, owner: *Owner, offline: bool) !void {
        if (self.asset_definitions.len == 0) {
            owner.closeAdmission();
            return error.MissingAssetDefinitions;
        }
        for (self.asset_definitions) |definition| {
            if (definition.source_kind == .test_fixture and !offline) {
                owner.closeAdmission();
                return error.TestAssetDefinitionForbidden;
            }
            _ = try owner.apply(.{ .core = .{ .identity = @intCast(try std.math.add(u64, owner.shard.authoritativeBarrier(), 1)), .payload = .{ .asset_definition_activated = definition } } });
        }
        try self.activateInstrumentConfiguration(owner);
    }

    /// Configuration is durable before private bootstrap; initialization later
    /// validates the same rules without republishing an identical fact.
    fn activateInstrumentConfiguration(self: Policy, owner: *Owner) !void {
        if (self.schema != 3 or self.lot_size.coefficient <= 0 or self.lot_size.scale > 18 or self.price_tick_atoms <= 0)
            return error.InvalidDemoPolicy;
        const numerator = std.math.cast(i64, self.lot_size.coefficient) orelse return error.InvalidDemoPolicy;
        const denominator = std.math.cast(i64, try (canonical.Decimal{ .coefficient = 1, .scale = 0 }).exactAtoms(self.lot_size.scale)) orelse return error.InvalidDemoPolicy;
        const rules: @import("../../trading/trading_shard_event.zig").InstrumentRules = .{
            .version = 1,
            .instrument_identity = okx.btc_usdt_spot,
            .quantity_denominator = denominator,
            .quantity_numerator = numerator,
            .reservation_model = .cash,
            .product = .spot,
            .venue = 1,
            .base_asset = okx.btc,
        };
        const margin: @import("../../trading/trading_shard_event.zig").MarginRules = .{
            .version = 1,
            .instrument = okx.btc_usdt_spot,
            .price_tick_atoms = self.price_tick_atoms,
            .native_settlement_atoms = self.native_settlement_atoms,
        };
        const known = owner.shard.instrument_registry.get(okx.btc_usdt_spot);
        if (known == null or !std.meta.eql(known.?.rules, rules))
            _ = try owner.apply(.{ .core = .{ .identity = @intCast(try std.math.add(u64, owner.shard.authoritativeBarrier(), 1)), .payload = .{ .instrument_rules_activated = rules } } });
        const configured = owner.shard.instrument_registry.get(okx.btc_usdt_spot).?;
        if (!configured.margin_configured or !std.meta.eql(configured.margin, margin))
            _ = try owner.apply(.{ .core = .{ .identity = @intCast(try std.math.add(u64, owner.shard.authoritativeBarrier(), 1)), .payload = .{ .margin_rules_activated = margin } } });
    }

    /// Virgin startup derives cash only from a complete private account
    /// snapshot; existing BTC/derivative exposure requires recovery instead.
    pub fn initialize(self: Policy, owner: *Owner, mark_price_atoms: i128, guard: *failover.GatewayLeaseGuard, now_ns: u64, adapter_session: u64) !void {
        try self.initializePendingHost(owner, mark_price_atoms, guard, now_ns, adapter_session);
        const barrier = owner.shard.authoritativeBarrier();
        try self.activateHost(owner, .{ .fencing = guard.lease.token, .shard = 0, .generation = 1 }, barrier, owner.shard.canonicalStateDigest());
    }

    /// The process-chain variant waits for a real ManagedHost recovery and
    /// activation handshake before sealing the decision owner as ready.
    pub fn initializePendingHost(self: Policy, owner: *Owner, mark_price_atoms: i128, guard: *failover.GatewayLeaseGuard, now_ns: u64, adapter_session: u64) !void {
        try self.activateInstrumentConfiguration(owner);
        if (!owner.shard.activatedAssets().consumerCompatible(self.native_settlement_atoms)) return error.AssetPrecisionUnsupported;
        if (owner.ready or owner.closed or owner.shard.authoritativeBarrier() == 0 or
            owner.stream.id != self.decision_stream_id or mark_price_atoms <= 0 or
            now_ns == 0 or adapter_session == 0 or
            guard.lease.key.exchange_account != self.exchange_account or
            guard.lease.key.decision_domain != self.decision_domain or
            guard.lease.node != self.node_identity or !guard.lease.valid(now_ns))
            return error.InvalidDemoBootstrap;
        guard.check(now_ns, guard.lease.token, true) catch return error.InvalidDemoLease;
        const account = &owner.shard.canonical_account;
        if (!account.valid or account.exchange_account != self.exchange_account)
            return error.InvalidDemoAccount;
        try requireSafeDemoExposure(account, false, owner.shard.activatedAssets());
        var usdt_total: ?i128 = null;
        var usdt_available: ?i128 = null;
        var opening: @import("../../trading/trading_shard_event.zig").OpeningBalance = .{ .cash_atoms = 0 };
        const base_asset = owner.shard.instrument_registry.get(okx.btc_usdt_spot).?.rules.base_asset;
        for (account.balances[0..account.balance_count]) |balance| {
            if (balance.asset != okx.usdt) {
                if (balance.asset == base_asset) continue;
                if (account.nativeAvailable(balance.asset) == null or opening.native_balance_count == opening.native_balances.len)
                    return error.InvalidDemoAccount;
                try owner.shard.activatedAssets().checkAmount(balance.total, false);
                opening.native_balances[opening.native_balance_count] = balance.total;
                opening.native_balance_count += 1;
                continue;
            }
            if (usdt_total != null or balance.total.asset != okx.usdt or balance.available.asset != okx.usdt or
                balance.total.atoms <= 0 or balance.available.atoms < self.portfolio_allocation_atoms or
                balance.available.atoms > balance.total.atoms)
                return error.InvalidDemoAccount;
            usdt_total = balance.total.atoms;
            usdt_available = balance.available.atoms;
        }
        if (usdt_total == null or usdt_available == null) return error.MissingDemoCash;
        opening.cash_atoms = usdt_total.?;
        const core = struct {
            fn put(target: *Owner, identity: u64, payload: trading.CorePayload) !void {
                if (try target.apply(.{ .core = .{ .identity = identity, .payload = payload } }) != null)
                    return error.UnexpectedDemoOrder;
            }
        }.put;
        try core(owner, 3, .{ .account_configuration = .{ .exchange_account_identity = self.exchange_account } });
        try core(owner, 4, .{ .exchange_balance = .{ .cash_atoms = usdt_total.? } });
        try core(owner, 5, .exchange_positions);
        try core(owner, 6, .{ .opening_balance = opening });
        try core(owner, 7, .{ .virtual_portfolio_activated = .{ .portfolio_identity = self.portfolio_identity } });
        try core(owner, 8, .{ .portfolio_transfer = .{ .amount_atoms = self.portfolio_allocation_atoms, .portfolio_identity = self.portfolio_identity } });
        try core(owner, 9, .{ .strategy_activated = .{
            .strategy_identity = self.strategy_identity,
            .config_version = self.config_version,
            .activation_identity = self.activation_identity,
        } });
        try core(owner, 10, .{ .primary_lease_granted = .{ .fencing_token = guard.lease.token } });
        const risk_valid_through = std.math.add(u64, owner.shard.authoritativeBarrier(), 128) catch return error.InvalidDemoBootstrap;
        try core(owner, 11, .{ .risk_lease_granted = .{
            .lease_identity = 11,
            .version = 1,
            .amount_atoms = self.risk_limit_atoms,
            .valid_through_barrier = risk_valid_through,
        } });
        try core(owner, 12, .{ .mark_price = .{ .instrument = okx.btc_usdt_spot, .price_atoms = mark_price_atoms } });
        try core(owner, 13, .{ .control_command = .{
            .command_identity = 1,
            .content_hash = 1,
            .target_identity = self.portfolio_identity,
            .expected_version = 0,
            .expires_at = std.math.maxInt(u64),
            .kind = .start_recovery,
        } });
        try core(owner, 14, .recovery_completed);
        try core(owner, 15, .{ .control_command = .{
            .command_identity = 2,
            .content_hash = 2,
            .target_identity = self.portfolio_identity,
            .expected_version = 2,
            .expires_at = std.math.maxInt(u64),
            .kind = .enable_trading,
        } });
        try core(owner, 16, .{ .capability_profile_activation = .{
            .exchange_account = self.exchange_account,
            .instrument = okx.btc_usdt_spot,
            .venue = 1,
            .environment = .demo,
            .product = .spot,
            .version = 1,
            .rules_version = 1,
            .config_version = self.config_version,
            .adapter_session = adapter_session,
            .max_dispatch_age_ns = 15 * std.time.ns_per_s,
            .supports_place = true,
            .supports_cancel = true,
            .supports_native_amend = false,
            .supports_venue_reduce_only = false,
            .supports_post_only = true,
            .supports_market_protection = true,
        } });
    }

    pub fn activateHost(self: Policy, owner: *Owner, session: @import("../../strategy/strategy_host_ipc.zig").Session, barrier: u64, digest: [32]u8) !void {
        if (owner.ready or owner.closed or barrier == 0 or barrier != owner.shard.authoritativeBarrier() or
            !std.mem.eql(u8, &digest, &owner.shard.canonicalStateDigest()) or
            owner.shard.strategy_identity != self.strategy_identity or
            owner.shard.strategy_config_version != self.config_version or
            owner.shard.strategy_activation_identity != self.activation_identity or
            session.fencing == 0 or session.fencing != owner.shard.fencing_token or session.generation == 0)
            return error.InvalidHostActivation;
        const core = struct {
            fn put(target: *Owner, identity: u64, payload: trading.CorePayload) !void {
                if (try target.apply(.{ .core = .{ .identity = identity, .payload = payload } }) != null)
                    return error.UnexpectedDemoOrder;
            }
        }.put;
        try core(owner, 17, .{ .host_activated = .{
            .strategy_identity = self.strategy_identity,
            .config_version = self.config_version,
            .activation_identity = self.activation_identity,
            .session = session,
            .activation_barrier = barrier,
            .state_digest = digest,
        } });
        try owner.sealBootstrap();
    }
};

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

    pub fn installDeployment(self: *Owner, configuration: *const @import("../../trading/deployment_allocation.zig").Configuration) !void {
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
                _ = try self.apply(.{ .core = .{ .identity = try std.math.add(u64, self.shard.authoritativeBarrier(), 1), .payload = .{ .deployment_configuration = @unionInit(@import("../../trading/deployment_allocation.zig").Input, fields[2], row) } } });
        }
        if (!self.shard.deployment.sealed) _ = try self.apply(.{ .core = .{ .identity = try std.math.add(u64, self.shard.authoritativeBarrier(), 1), .payload = .{ .deployment_configuration = .seal } } });
    }

    /// Caller must supply an operator-owned virgin identity. A missing file is
    /// never interpreted as permission to create a new authority history.
    pub fn bootstrap(store: durable.Store, io: std.Io, stream: durable.StreamIdentity) !Owner {
        var owner: Owner = undefined;
        try bootstrapInto(&owner, store, io, stream);
        return owner;
    }

    /// Caller publishes this destination only after virgin identity validation.
    pub fn bootstrapInto(owner: *Owner, store: durable.Store, io: std.Io, stream: durable.StreamIdentity) !void {
        errdefer {
            owner.ready = false;
            owner.closed = true;
        }
        if (stream.domain != .decision_log or stream.id == 0 or store.safetyGate() != .open)
            return error.DecisionLogUnavailable;
        owner.* = .{ .store = store, .io = io, .stream = stream };
    }

    pub fn recover(store: durable.Store, io: std.Io, stream: durable.StreamIdentity) !Owner {
        var owner: Owner = undefined;
        try recoverInto(&owner, store, io, stream);
        return owner;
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
                .deployment => (snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../../trading/deployment_allocation.zig").BindingRecord) catch return error.DecisionLogUnavailable).digest(),
                .control => (snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../../trading/control_history_batch.zig").Qualification) catch return error.DecisionLogUnavailable).digest(),
                .forced => (snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../../portfolio/economics.zig").ForcedArchiveQualification) catch return error.DecisionLogUnavailable).digest(),
                .order => blk: {
                    const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], trading.oms.OrderArchiveQualification) catch return error.DecisionLogUnavailable;
                    break :blk qualification.digest();
                },
                .fill => blk: {
                    const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../../portfolio/economics.zig").FillArchiveQualification) catch return error.DecisionLogUnavailable;
                    break :blk qualification.digest();
                },
                .funding => blk: {
                    const qualification = snapshot_codec.decodeBare(result.record_bytes[0..result.record_len], @import("../../portfolio/economics.zig").FundingArchiveQualification) catch return error.DecisionLogUnavailable;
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
    pub fn recoverWithIngress(store: durable.Store, io: std.Io, stream: durable.StreamIdentity, ingress: durable.StreamIdentity) !Owner {
        var owner: Owner = undefined;
        try recoverWithIngressInto(&owner, store, io, stream, ingress);
        return owner;
    }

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
                        break :blk (try @import("../../strategy/strategy_host_gateway.zig").decodeIntentGroup(candidate.frame())).count;
                    },
                    else => 1,
                };
                const proofs = if (members > 1) members + 1 else 1;
                const facts = if (members == 2) 10 else proofs + 2;
                const joint_journal_budget = @import("../../trading/cold_business_candidate.zig").max_encoded_size +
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
        return self.applyCommittedCandidate(input);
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

    fn pendingHistoryCandidate(self: *const Owner, pending_id: u128) ?@import("../../trading/cold_business_candidate.zig").PendingCandidate {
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
        var builder = try @import("../../execution/order_history_batch.zig").build(archive_shard, order_id, origin);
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
        var builder = try @import("../../portfolio/fill_history_batch.zig").build(&account_view.economic_projection, fill_id, origin, self.shard.authoritativeBarrier());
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
    pub fn bindAccountCoordinator(self: *Owner, coordinator: *const @import("../../portfolio/account_coordinator.zig").CoordinatorOwner) !void {
        if (coordinator.closed or (self.shard.decision_domain_identity == 0 and coordinator.coordinator.exchange_account != self.shard.exchange_account_identity) or
            (self.shard.decision_domain_identity != 0 and self.shard.accountState(coordinator.coordinator.exchange_account) == null)) return error.InvalidCoordinatorBinding;
        _ = try self.apply(.{ .core = .{ .identity = coordinator.stream.id, .account_scope = if (self.shard.decision_domain_identity != 0) coordinator.coordinator.exchange_account else null, .payload = .{ .account_coordinator_bound = .{ .account = coordinator.coordinator.exchange_account, .stream = coordinator.stream } } } });
    }

    pub noinline fn archiveForcedExecutionHistory(self: *Owner, forced_id: u64, coordinator: *const @import("../../portfolio/account_coordinator.zig").CoordinatorOwner, gateway: *execution.Gateway) !history.Root {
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
        const source_history = try @import("../../persistence/snapshot_codec.zig").decodeBare(result.record_bytes[0..result.record_len], @import("../../portfolio/account_coordinator.zig").ForcedSourceHistory);
        var evidence: @import("../../portfolio/forced_archive_proof.zig").Evidence = .{ .proof = result.proof, .source = source_history };
        // Requery exact full-record digest; the first lookup discovers immutable bytes only.
        var exact = request;
        exact.candidate_payload_digest = history.hash(result.record_bytes[0..result.record_len]);
        const verified = try coordinator.store.queryOrderHistory(coordinator.io, exact);
        evidence.proof = verified.proof;
        const origin = try self.shard.businessOrigin();
        const qualification = try archive_shard.prepareForcedArchive(forced_id, origin, &evidence);
        var builder = try @import("../../portfolio/forced_history_batch.zig").build(&archive_shard.economic_projection, forced_id, origin, self.shard.authoritativeBarrier(), qualification.closure);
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
        var builder: @import("../../trading/control_history_batch.zig").Builder = undefined;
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
        var builder = try @import("../../portfolio/funding_history_batch.zig").build(&account_view.economic_projection, funding_id, origin, self.shard.authoritativeBarrier());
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
        var builder = try @import("../../portfolio/reconciliation_history_batch.zig").build(account_view, window_id, origin, self.shard.authoritativeBarrier());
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

    fn closeAdmission(self: *Owner) void {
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
        const metadata = try @import("../../persistence/snapshot_codec.zig").encodeBare(destination[20..], boundary);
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

    /// A read-only, schema-checked copy for the execution role. The source
    /// remains the committed decision owner; this copy grants no send ability.
    pub fn committedSnapshot(self: *const Owner, destination: []u8) ![]const u8 {
        const shard = try self.source();
        var sealed = self.decision_journal;
        if (!sealed.sealed) try sealed.seal();
        return shard.snapshot(&sealed, shard.authoritativeBarrier(), destination);
    }

    pub fn send(self: *const Owner, gateway: *execution.Gateway, guard: *failover.GatewayLeaseGuard, command_id: u64, now_monotonic_ns: u64) !venue.SendResult {
        if (self.checkpoint_pending) return error.DecisionLogUnavailable;
        const shard = try self.source();
        return sendFromShard(shard, gateway, guard, command_id, now_monotonic_ns);
    }
};

/// The execution process accepts only a sealed decision snapshot whose barrier
/// and digest were supplied by the decision owner on the authenticated channel.
/// The lease guard and durable dispatch store still belong to the execution process.
pub fn sendFromCommittedSnapshot(
    bytes: []const u8,
    expected_barrier: u64,
    expected_digest: [32]u8,
    gateway: *execution.Gateway,
    guard: *failover.GatewayLeaseGuard,
    command_id: u64,
    now_monotonic_ns: u64,
) !venue.SendResult {
    const restored = try std.heap.page_allocator.create(trading.TradingShard);
    defer std.heap.page_allocator.destroy(restored);
    const barrier = try trading.TradingShard.restoreSnapshotInto(restored, bytes);
    if (barrier != expected_barrier or
        !std.mem.eql(u8, &restored.canonicalStateDigest(), &expected_digest))
        return error.DecisionSnapshotMismatch;
    return sendFromShard(restored, gateway, guard, command_id, now_monotonic_ns);
}

fn sendFromShard(shard: *const trading.TradingShard, gateway: *execution.Gateway, guard: *failover.GatewayLeaseGuard, command_id: u64, now_monotonic_ns: u64) !venue.SendResult {
    var command: ?trading.OrderCommand = null;
    for (shard.oms.command_history[0..shard.oms.command_history_count]) |known| {
        if (known.command_id == command_id) {
            command = known;
            break;
        }
    }
    const current = command orelse return error.NotSent;
    if (shard.recovery_admission_pending and current.operation != .cancel) return error.DecisionLogUnavailable;
    requireSafeDemoExposure(&shard.canonical_account, current.side == .sell, shard.activatedAssets()) catch return error.NotSent;
    const position = shard.currentNetExchangePosition(current.instrument) orelse return error.NotSent;
    try gateway.observeAuthorityFromShard(shard, .{
        .account = shard.exchange_account_identity,
        .effective_trading_authority = shard.operational_state.effectiveTradingAuthority(),
        .reservation_identity = current.reservation_identity,
        .reservation = current.reservation,
        .primary_lease_expires_at_monotonic_ns = guard.lease.expires_at_ns,
        .fencing_token = guard.lease.token,
        .exchange_position = position,
        .authority_barrier = shard.authoritativeBarrier(),
    });
    return gateway.sendFromShard(shard, command_id, now_monotonic_ns);
}

fn requireSafeDemoExposure(account: *const @import("../../portfolio/account_projection.zig").AccountProjection, allow_btc: bool, configured_assets: ?@import("../../trading/asset_registry.zig").Registry) !void {
    if (!account.valid or account.margin_count != 1) return error.InvalidDemoAccount;
    var saw_btc = false;
    var saw_usdt = false;
    for (account.positions[0..account.position_count]) |position|
        if (position.quantity.lots != 0) return error.NonzeroDemoBaseline;
    for (account.balances[0..account.balance_count]) |balance| {
        if (balance.asset == okx.btc) {
            if (saw_btc) return error.InvalidDemoAccount;
            saw_btc = true;
        } else if (balance.asset == okx.usdt) {
            if (saw_usdt) return error.InvalidDemoAccount;
            saw_usdt = true;
        }
        if (balance.total.asset != balance.asset or balance.available.asset != balance.asset or balance.held.asset != balance.asset or
            balance.total.atoms < 0 or balance.available.atoms < 0 or balance.held.atoms < 0 or
            balance.available.atoms > balance.total.atoms)
            return error.InvalidDemoAccount;
        if (balance.held.atoms != 0) return error.NonzeroDemoBaseline;
        if (balance.liability == null or balance.isolated_liability == null or balance.cross_liability == null)
            return error.InvalidDemoAccount;
        for ([_]?canonical.AssetAmount{ balance.liability, balance.isolated_liability, balance.cross_liability }) |debt|
            if (debt) |amount| {
                if (amount.asset != balance.asset) return error.InvalidDemoAccount;
                if (amount.atoms != 0) return error.NonzeroDemoBaseline;
            };
        if (balance.asset == okx.btc) {
            if (!allow_btc and balance.total.atoms != 0) return error.NonzeroDemoBaseline;
        } else if (balance.asset != okx.usdt and
            (balance.total.atoms != 0 or balance.available.atoms != 0 or balance.held.atoms != 0))
        {
            const assets = configured_assets orelse return error.NonzeroDemoBaseline;
            _ = assets.get(balance.asset) orelse return error.InvalidDemoAccount;
            _ = account.nativeAvailable(balance.asset) orelse return error.InvalidDemoAccount;
        }
    }
    for (account.margins[0..account.margin_count]) |margin| {
        if (margin.instrument != null) return error.NonzeroDemoBaseline;
        if (margin.amount) |amount| {
            if (amount.asset != okx.usdt or margin.initial_margin == null or
                margin.maintenance_margin == null or margin.isolated_equity == null)
                return error.InvalidDemoAccount;
            if (margin.initial_margin.?.atoms != 0 or margin.maintenance_margin.?.atoms != 0 or margin.isolated_equity.?.atoms != 0)
                return error.NonzeroDemoBaseline;
        } else {
            const observed = margin.usd_valuation orelse return error.InvalidDemoAccount;
            if (observed.initial_margin == null or observed.maintenance_margin == null or observed.isolated_equity == null)
                return error.InvalidDemoAccount;
            if (observed.initial_margin.?.coefficient != 0 or observed.maintenance_margin.?.coefficient != 0 or observed.isolated_equity.?.coefficient != 0)
                return error.NonzeroDemoBaseline;
        }
    }
    // OKX full balance snapshots list nonzero assets only; absent BTC is zero.
    if (!saw_usdt) return error.InvalidDemoAccount;
}

pub fn requireZeroDemoExposure(account: *const @import("../../portfolio/account_projection.zig").AccountProjection) !void {
    return requireSafeDemoExposure(account, false, null);
}

test "Demo owner commits before publication and recovers only a complete barrier" {
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
    const host = @import("../../strategy/strategy_host_gateway.zig");
    const authorization: host.Authorization = .{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 1 };
    const genesis = fixture.genesisEvents(authorization, .cash);
    const memory = try std.testing.allocator.create(durable.MemoryAdapter);
    defer std.testing.allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 91 };
    const owner = try std.testing.allocator.create(Owner);
    defer std.testing.allocator.destroy(owner);
    try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
    try std.testing.expectError(error.DecisionLogUnavailable, owner.source());
    const gateway = try std.testing.allocator.create(execution.Gateway);
    defer std.testing.allocator.destroy(gateway);
    gateway.init();
    var dummy_guard: failover.GatewayLeaseGuard = undefined;
    try std.testing.expectError(error.DecisionLogUnavailable, owner.send(gateway, &dummy_guard, 1, 1));
    var spot_rules = genesis[0];
    spot_rules.core.payload.instrument_rules_activated.base_asset = 0x425443;
    _ = try owner.apply(spot_rules);
    try std.testing.expectEqual(owner.shard.authoritativeBarrier(), (try memory.interface().recover(undefined, stream)).committed_barrier);
    try owner.sealBootstrap();
    const source = try owner.source();
    try std.testing.expectEqual(@as(u64, 2), source.authoritativeBarrier());
    try std.testing.expectEqual(@as(u64, 1), source.checkpointGeneration());
    const restored = try std.testing.allocator.create(Owner);
    defer std.testing.allocator.destroy(restored);
    try Owner.recoverInto(restored, memory.interface(), undefined, stream);
    try std.testing.expectEqualSlices(u8, &source.canonicalStateDigest(), &(try restored.source()).canonicalStateDigest());
    _ = try owner.apply(genesis[1]);
    _ = try owner.apply(genesis[6]);
    try @import("../../testing/contracts/venue_adapter_contract.zig").activateTestAssets(owner);
    var account_snapshot = fixture.canonicalAt(2, 1, .{ .account_bootstrap_snapshot = .{
        .identity = 1,
        .exchange_account = 2,
        .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true },
        .source_stream = 1,
        .source_sequence = 1,
        .balance_count = 1,
        .position_count = 0,
        .margin_count = 0,
    } });
    account_snapshot.venue.event.account_bootstrap_snapshot.balances[0] = .{
        .asset = 0x425443,
        .total = .{ .asset = 0x425443, .atoms = 123 },
        .available = .{ .asset = 0x425443, .atoms = 123 },
        .held = .{ .asset = 0x425443, .atoms = 0 },
    };
    var adapter_output: canonical.AdapterOutputBatch = .{};
    try adapter_output.append(account_snapshot.venue);
    try owner.applyAdapterBatch(adapter_output);
    for (0..canonical.max_account_facts + 1) |index| {
        const sequence: u64 = @intCast(index + 2);
        _ = try owner.apply(fixture.canonicalAt(3 + sequence, sequence, .{ .account_observed = .{
            .identity = 100 + index,
            .exchange_account = 2,
            .bootstrap = 1,
            .source_stream = 1,
            .source_sequence = sequence,
            .value = .{ .margin = .{ .value = .{ .amount = .{ .asset = 1, .atoms = 100 } } } },
        } }));
    }
    try Owner.recoverInto(restored, memory.interface(), undefined, stream);
    try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &(try restored.source()).canonicalStateDigest());
    const snapshot_storage = try std.testing.allocator.alloc(u8, durable.max_snapshot_bytes);
    defer std.testing.allocator.free(snapshot_storage);
    const snapshot = try owner.committedSnapshot(snapshot_storage);
    const snapshot_copy = try std.testing.allocator.create(trading.TradingShard);
    defer std.testing.allocator.destroy(snapshot_copy);
    const snapshot_barrier = try trading.TradingShard.restoreSnapshotInto(snapshot_copy, snapshot);
    try std.testing.expectEqual(owner.shard.authoritativeBarrier(), snapshot_barrier);
    try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &snapshot_copy.canonicalStateDigest());
    try std.testing.expect((try restored.source()).canonical_account.valid);
    try std.testing.expectEqual(@as(i128, 123), (try restored.source()).currentNetExchangePosition(3).?.lots);
    var invalid = fixture.canonicalAt(3, 2, .{ .account_bootstrap_snapshot = .{
        .identity = 2,
        .exchange_account = 2,
        .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true },
        .source_stream = 1,
        .source_sequence = 2,
        .balance_count = 0,
        .position_count = 0,
        .margin_count = 0,
    } });
    invalid.venue.envelope.schema_version = 99;
    try std.testing.expectError(error.UnsupportedSchema, restored.apply(invalid));
    try std.testing.expectError(error.DecisionLogUnavailable, restored.send(gateway, &dummy_guard, 1, 1));
    memory.injectFault(.eio);
    try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(genesis[2]));
    try std.testing.expectError(error.DecisionLogUnavailable, owner.source());
    try std.testing.expectError(error.DecisionLogUnavailable, owner.committedSnapshot(snapshot_storage));
}

test "Demo owner closes persistence faults at their last proven barrier" {
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
    const host = @import("../../strategy/strategy_host_gateway.zig");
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

fn setupOwnerCheckpointFixture(owner: *Owner) !trading.OrderCommand {
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
    const genesis = fixture.genesisEvents(.{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 0 }, .leveraged);
    for (genesis) |event| _ = try owner.apply(event);
    _ = try owner.apply(fixture.atGroup(11, .{ .identity = 3, .payload = .{ .host_activated = .{
        .strategy_identity = 1,
        .config_version = 1,
        .activation_identity = 1,
        .session = .{ .fencing = 1, .shard = 0, .generation = 1 },
        .activation_barrier = 0,
        .state_digest = owner.shard.canonicalStateDigest(),
    } } }));
    try owner.sealBootstrap();
    _ = try owner.apply(fixture.atGroup(12, .{ .identity = 1, .payload = .{ .mark_price = .{ .instrument = 3, .price_atoms = 50_000_000_000 } } }));
    _ = try owner.apply(fixture.canonicalAt(12, 99, .{ .instrument_definition_observed = .{ .instrument = 3, .rules_version = 1 } }));
    _ = try owner.apply(fixture.snapshotAt(13, 100));
    _ = try owner.apply(fixture.deltaAt(14, 100, 101, 49_850_000_000));
    const command = (try owner.apply(fixture.atGroup(15, .{ .identity = 1, .payload = .{ .timer = fixture.timer(fixture.happy_order_quantity) } }))) orelse return error.MissingOrderCommand;
    const facts = try fixture.happyVenueFacts(command);
    for (facts[0..4]) |event| _ = try owner.apply(event);
    // A transport uncertainty never discards already applied economics.
    _ = try owner.apply(fixture.canonicalAt(19, 106, .{ .order_dispatch_result = .{ .command = command.command_id, .state = .unknown } }));
    return command;
}

test "physical crash suffix file reopen quarantines Owner without changing economics or disk evidence" {
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
    const Evidence = struct {
        fn hash(dir: std.Io.Dir) ![32]u8 {
            var result: [32]u8 = @splat(0);
            var iterator = dir.iterate();
            while (try iterator.next(std.testing.io)) |entry| {
                const bytes = try dir.readFileAlloc(std.testing.io, entry.name, std.testing.allocator, .limited(durable.max_snapshot_bytes + 1024));
                defer std.testing.allocator.free(bytes);
                var sha = std.crypto.hash.sha2.Sha256.init(.{});
                sha.update(entry.name);
                sha.update(bytes);
                const file_hash = sha.finalResult();
                for (&result, file_hash) |*byte, part| byte.* ^= part;
            }
            return result;
        }
    };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |crash| {
        var temp = std.testing.tmpDir(.{ .iterate = true });
        defer temp.cleanup();
        const file = try allocator.create(durable.LinuxFileAdapter);
        defer allocator.destroy(file);
        file.* = .{ .dir = temp.dir };
        defer file.deinit();
        const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 908 };
        const owner = try allocator.create(Owner);
        defer allocator.destroy(owner);
        try Owner.bootstrapInto(owner, file.interface(), io, stream);
        const command = try setupOwnerCheckpointFixture(owner);
        const barrier = owner.shard.authoritativeBarrier();
        const economics = owner.shard.economicSummary();
        const digest_before = owner.shard.canonicalStateDigest();
        if (crash) {
            const facts = try fixture.happyVenueFacts(command);
            const fill = fixture.canonicalAt(30, 200, facts[4].venue.event);
            file.injectFaultAt(.eio, .root_publish);
            try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(fill));
            try std.testing.expect(owner.closed);
        }
        const disk_before = try Evidence.hash(temp.dir);
        const reopened = try allocator.create(durable.LinuxFileAdapter);
        defer allocator.destroy(reopened);
        reopened.* = .{ .dir = temp.dir };
        defer reopened.deinit();
        const physical = try reopened.interface().recover(io, stream);
        try std.testing.expectEqual(barrier, physical.committed_barrier);
        try std.testing.expectEqual(barrier + @as(u64, @intFromBool(crash)), physical.last_sequence);
        const physical_digest = physical.segment_digest;
        const recovered = try allocator.create(Owner);
        defer allocator.destroy(recovered);
        try Owner.recoverInto(recovered, reopened.interface(), io, stream);
        try std.testing.expectEqual(crash, recovered.closed);
        try std.testing.expect(recovered.shard.recovery_admission_pending);
        try std.testing.expectEqual(barrier, recovered.shard.authoritativeBarrier());
        try std.testing.expectEqualDeep(economics, recovered.shard.economicSummary());
        try std.testing.expectEqualSlices(u8, &digest_before, &recovered.shard.canonicalStateDigest());
        try std.testing.expectEqual(@as(i64, 40), try recovered.shard.economic_projection.appliedCanonicalFillQuantity(command.order_id));
        const gateway = try allocator.create(execution.Gateway);
        defer allocator.destroy(gateway);
        gateway.init();
        var simulator: @import("../../testing/acceptance/history/order_gateway_archive_acceptance.zig").CountingSimulator = .{};
        const adapter = simulator.adapter();
        try adapter.start(.{ .venue = 1, .environment = .simulation, .exchange_account = 2, .adapter_session = 1, .request_capacity = 4, .output_capacity = 4 });
        var authority = failover.authorityForTesting();
        var lease = try authority.acquire(.{ .exchange_account = 2, .decision_domain = 1 }, 1, 1);
        var guard: failover.GatewayLeaseGuard = .{ .authority = &authority, .lease = &lease };
        try gateway.add(.{ .account = 2, .adapter = adapter, .venue_identity = 1, .lease_guard = &guard, .capability = .{ .version = 1, .rules_version = 1, .config_version = 1, .session = 1 } });
        try std.testing.expectError(error.DecisionLogUnavailable, recovered.send(gateway, &guard, command.command_id, 2));
        try std.testing.expectEqual(@as(u64, 0), simulator.sends);
        if (crash) {
            try std.testing.expectError(error.DecisionLogUnavailable, recovered.apply(fixture.atGroup(30, .{ .identity = 300, .payload = .{ .timer = fixture.timer(20) } })));
            try std.testing.expectError(error.DecisionLogUnavailable, recovered.checkpoint());
        } else _ = try recovered.source();
        const retained = try reopened.interface().recover(io, stream);
        try std.testing.expectEqual(barrier + @as(u64, @intFromBool(crash)), retained.last_sequence);
        try std.testing.expectEqual(barrier, retained.committed_barrier);
        try std.testing.expectEqualSlices(u8, &physical_digest, &retained.segment_digest);
        try std.testing.expectEqualSlices(u8, &disk_before, &try Evidence.hash(temp.dir));
    }
}

fn checkOwnerCheckpointRounds(store: durable.Store, io: std.Io) ![32]u8 {
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
    const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 903 };
    const allocator = std.testing.allocator;
    const owner = try allocator.create(Owner);
    defer allocator.destroy(owner);
    try Owner.bootstrapInto(owner, store, io, stream);
    const recovered = try allocator.create(Owner);
    defer allocator.destroy(recovered);
    const restored = try allocator.create(trading.TradingShard);
    defer allocator.destroy(restored);
    const snapshot_storage = try allocator.alloc(u8, durable.max_snapshot_bytes);
    defer allocator.free(snapshot_storage);
    const command = try setupOwnerCheckpointFixture(owner);
    const initial_barrier = owner.shard.authoritativeBarrier();
    const reservation = try owner.shard.activeReservationAtoms();
    const initial_authority = try owner.shard.currentDispatchAuthorityRefs(3);
    const initial_command = owner.shard.oms.command_history[0];
    for (0..100) |round| {
        for (0..8) |offset| {
            const identity = 10_000 + round * 8 + offset;
            _ = try owner.apply(fixture.atGroup(identity, .{ .identity = identity, .payload = .{ .mark_price = .{ .instrument = 3, .price_atoms = 50_000_000_000 + @as(i128, @intCast(identity)) } } }));
        }
        try owner.checkpoint();
        try std.testing.expectEqual(@as(u64, round + 2), owner.shard.checkpointGeneration());
        try std.testing.expectEqual(trading.oms.OrderState.unknown, owner.shard.oms.orderById(command.order_id).?.state);
        try std.testing.expectEqual(@as(i64, 40), owner.shard.economicSummary().portfolio.swap.quantity);
        try std.testing.expectEqual(@as(i128, 149_700), owner.shard.economicSummary().portfolio.fee_atoms);
        try std.testing.expectEqual(reservation, try owner.shard.activeReservationAtoms());
        try std.testing.expectEqualDeep(initial_authority, try owner.shard.currentDispatchAuthorityRefs(3));
        try std.testing.expectEqualDeep(initial_command, owner.shard.oms.command_history[0]);
        try Owner.recoverInto(recovered, store, io, stream);
        try std.testing.expect(recovered.shard.recovery_admission_pending);
        try std.testing.expectEqual(owner.shard.authoritativeBarrier(), recovered.shard.authoritativeBarrier());
        try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &recovered.shard.canonicalStateDigest());
        try std.testing.expectEqual(trading.oms.OrderState.unknown, recovered.shard.oms.orderById(command.order_id).?.state);
        const snapshot = try owner.committedSnapshot(snapshot_storage);
        _ = try trading.TradingShard.restoreSnapshotInto(restored, snapshot);
        try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &restored.canonicalStateDigest());
    }
    try std.testing.expect(owner.shard.authoritativeBarrier() > initial_barrier + 3 * 256);
    return owner.shard.canonicalStateDigest();
}

fn expectCheckpointBusinessState(actual: *const trading.TradingShard, expected: *const trading.TradingShard) !void {
    try std.testing.expectEqualSlices(u8, &expected.canonicalStateDigest(), &actual.canonicalStateDigest());
    try std.testing.expectEqualDeep(expected.trace.history_head, actual.trace.history_head);
    try std.testing.expectEqualDeep(expected.trace.input_head, actual.trace.input_head);
    try std.testing.expectEqualDeep(expected.trace.pinned_root, actual.trace.pinned_root);
    try std.testing.expectEqualDeep(expected.checkpoint, actual.checkpoint);
    try std.testing.expectEqualDeep(expected.economicSummary(), actual.economicSummary());
    try std.testing.expectEqual(try expected.activeReservationAtoms(), try actual.activeReservationAtoms());
    try std.testing.expectEqualDeep(try expected.currentDispatchAuthorityRefs(3), try actual.currentDispatchAuthorityRefs(3));
    try std.testing.expectEqualDeep(expected.oms.orders[0..expected.oms.order_count], actual.oms.orders[0..actual.oms.order_count]);
    try std.testing.expectEqualDeep(expected.oms.command_history[0..expected.oms.command_history_count], actual.oms.command_history[0..actual.oms.command_history_count]);
    // These are replayed dispatch facts, not calls to a live transport.
    try std.testing.expectEqual(expected.dispatch_attempt_count, actual.dispatch_attempt_count);
    try std.testing.expectEqual(trading.oms.OrderState.unknown, actual.oms.orders[0].state);
    try std.testing.expectEqual(@as(i64, 40), actual.economicSummary().portfolio.swap.quantity);
    try std.testing.expectEqual(@as(i128, 149_700), actual.economicSummary().portfolio.fee_atoms);
}

fn expectCheckpointAdmissionClosed(owner: *const Owner) !void {
    var gateway: execution.Gateway = .{};
    var authority = failover.authorityForTesting();
    var lease = try authority.acquire(.{ .exchange_account = 2, .decision_domain = 1 }, 1, 1);
    var guard: failover.GatewayLeaseGuard = .{ .authority = &authority, .lease = &lease };
    try std.testing.expectError(error.DecisionLogUnavailable, owner.send(&gateway, &guard, owner.shard.oms.command_history[0].command_id, 2));
    try std.testing.expectEqual(@as(u64, 0), gateway.send_attempt_count);
}

fn initializeFileAdapterInto(adapter: *durable.LinuxFileAdapter, dir: std.Io.Dir) void {
    adapter.* = .{ .dir = dir };
}

test "Checkpoint owner file interruptions preserve coherent Unknown fill economics and authority" {
    const Context = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(_: *@This()) !void {
            const io = std.testing.io;
            const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 903 };
            const input = @import("../../testing/support/trading_shard_fixture.zig").atGroup(900, .{ .identity = 900, .payload = .{ .mark_price = .{ .instrument = 3, .price_atoms = 50_000_001_000 } } });
            var reference_temp = std.testing.tmpDir(.{ .iterate = true });
            defer reference_temp.cleanup();
            const reference = try std.testing.allocator.create(durable.LinuxFileAdapter);
            defer std.testing.allocator.destroy(reference);
            defer reference.deinit();
            @call(.never_inline, initializeFileAdapterInto, .{ reference, reference_temp.dir });
            const clean = try std.testing.allocator.create(Owner);
            defer std.testing.allocator.destroy(clean);
            try Owner.bootstrapInto(clean, reference.interface(), io, stream);
            _ = try setupOwnerCheckpointFixture(clean);
            try clean.checkpoint();
            const old = try std.testing.allocator.create(trading.TradingShard);
            defer std.testing.allocator.destroy(old);
            @memcpy(std.mem.asBytes(old), std.mem.asBytes(&clean.shard));
            _ = try clean.apply(input);
            const before_receipt = try std.testing.allocator.create(trading.TradingShard);
            defer std.testing.allocator.destroy(before_receipt);
            @memcpy(std.mem.asBytes(before_receipt), std.mem.asBytes(&clean.shard));
            try clean.checkpoint();
            const new = try std.testing.allocator.create(trading.TradingShard);
            defer std.testing.allocator.destroy(new);
            @memcpy(std.mem.asBytes(new), std.mem.asBytes(&clean.shard));
            const Case = struct { point: durable.FaultPoint, skip: usize = 0, apply_input: bool = false };
            const cases = [_]Case{
                .{ .point = .append, .apply_input = true },
                .{ .point = .commit, .apply_input = true },
                .{ .point = .root_publish, .apply_input = true },
                .{ .point = .root_publish, .skip = 1, .apply_input = true },
                .{ .point = .seal },
                .{ .point = .publish },
                .{ .point = .snapshot_sync },
                .{ .point = .rotate },
                .{ .point = .archive_sync },
                .{ .point = .reclaim },
                .{ .point = .reclaim, .skip = 1 },
                // seal, snapshot, rotation, receipt append and receipt commit each publish a root.
                .{ .point = .root_publish },
                .{ .point = .root_publish, .skip = 1 },
                .{ .point = .root_publish, .skip = 2 },
                .{ .point = .root_publish, .skip = 3 },
                .{ .point = .root_publish, .skip = 4 },
                .{ .point = .append },
                .{ .point = .commit },
            };
            const faults = [_]durable.Fault{ .short_write, .sync_timeout, .enospc, .eio, .corruption };
            for (faults) |fault| for (cases, 0..) |case, case_index| {
                std.debug.print("owner_file_fault: {s} case={d} point={s} skip={d}\n", .{ @tagName(fault), case_index, @tagName(case.point), case.skip });
                var temp = std.testing.tmpDir(.{ .iterate = true });
                defer temp.cleanup();
                const adapter = try std.testing.allocator.create(durable.LinuxFileAdapter);
                defer std.testing.allocator.destroy(adapter);
                defer adapter.deinit();
                @call(.never_inline, initializeFileAdapterInto, .{ adapter, temp.dir });
                const owner = try std.testing.allocator.create(Owner);
                defer std.testing.allocator.destroy(owner);
                try Owner.bootstrapInto(owner, adapter.interface(), io, stream);
                _ = try setupOwnerCheckpointFixture(owner);
                try owner.checkpoint();
                if (!case.apply_input) _ = try owner.apply(input);
                adapter.injectFaultAfter(fault, case.point, case.skip);
                if (case.apply_input) {
                    if (owner.apply(input)) |_| return error.ExpectedOwnerFault else |_| {}
                } else {
                    if (owner.checkpoint()) |_| return error.ExpectedOwnerFault else |_| {}
                }
                try std.testing.expect(owner.closed);
                try expectCheckpointAdmissionClosed(owner);
                try std.testing.expectEqual(durable.GateState.closed, adapter.interface().safetyGate());
                // A real partial temporary manifest must never supersede the published root.
                const partial = try temp.dir.createFile(io, "manifest.tmp", .{});
                try partial.writeStreamingAll(io, "partial-manifest");
                partial.close(io);
                const reopened = try std.testing.allocator.create(durable.LinuxFileAdapter);
                defer std.testing.allocator.destroy(reopened);
                defer reopened.deinit();
                @call(.never_inline, initializeFileAdapterInto, .{ reopened, temp.dir });
                const durable_state = try reopened.interface().recover(io, stream);

                const recovered = try std.testing.allocator.create(Owner);
                defer std.testing.allocator.destroy(recovered);
                try Owner.recoverInto(recovered, reopened.interface(), io, stream);
                if (durable_state.last_sequence != durable_state.committed_barrier) {
                    try std.testing.expect(recovered.closed);
                    try std.testing.expectError(error.DecisionLogUnavailable, recovered.source());
                    try expectCheckpointBusinessState(&recovered.shard, if (case.apply_input) old else before_receipt);
                    continue;
                }
                try std.testing.expect(!recovered.closed);
                try std.testing.expect(recovered.shard.recovery_admission_pending);
                try expectCheckpointAdmissionClosed(recovered);
                const expected = if (case.apply_input) old else if (recovered.shard.authoritativeBarrier() == new.authoritativeBarrier()) new else before_receipt;
                try expectCheckpointBusinessState(&recovered.shard, expected);
                if (recovered.checkpoint_pending) {
                    try recovered.checkpoint();
                    try expectCheckpointBusinessState(&recovered.shard, new);
                    try expectCheckpointAdmissionClosed(recovered);
                }
                const again = try std.testing.allocator.create(durable.LinuxFileAdapter);
                defer std.testing.allocator.destroy(again);
                defer again.deinit();
                @call(.never_inline, initializeFileAdapterInto, .{ again, temp.dir });
                const repeated = try std.testing.allocator.create(Owner);
                defer std.testing.allocator.destroy(repeated);
                try Owner.recoverInto(repeated, again.interface(), io, stream);
                try expectCheckpointBusinessState(&repeated.shard, &recovered.shard);
                try std.testing.expect(!repeated.closed);
                try expectCheckpointAdmissionClosed(repeated);
            };
        }
    };
    var context: Context = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, Context.run, .{&context});
    thread.join();
    if (context.failure) |err| return err;
}

test "Checkpoint owner explicitly resumes each durable checkpoint interruption without sending" {
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
    for (0..3) |phase| {
        const memory = try std.testing.allocator.create(durable.MemoryAdapter);
        defer std.testing.allocator.destroy(memory);
        memory.* = .init();
        memory.allocator = std.testing.allocator;
        defer memory.deinit();
        const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 904 };
        const owner = try std.testing.allocator.create(Owner);
        defer std.testing.allocator.destroy(owner);
        try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
        for (fixture.genesisEvents(.{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 0 }, .leveraged)) |event|
            _ = try owner.apply(event);
        try owner.sealBootstrap();
        const price: trading.CanonicalEvent = .{ .core = .{ .identity = 900, .payload = .{ .mark_price = .{ .instrument = fixture.swap_instrument, .price_atoms = 50_000_003 } } } };
        _ = try owner.apply(price);
        const before = owner.shard.authoritativeBarrier();
        var sealed = owner.decision_journal;
        try sealed.seal();
        try memory.interface().seal(undefined, stream);
        if (phase >= 1) {
            const bytes = try std.testing.allocator.alloc(u8, durable.max_snapshot_bytes);
            defer std.testing.allocator.free(bytes);
            try memory.interface().publishSnapshot(undefined, stream, before, try owner.shard.snapshot(&sealed, before, bytes));
        }
        if (phase == 2) try memory.interface().rotate(undefined, stream);
        const recovered = try std.testing.allocator.create(Owner);
        defer std.testing.allocator.destroy(recovered);
        try Owner.recoverInto(recovered, memory.interface(), undefined, stream);
        try std.testing.expect(recovered.checkpoint_pending);
        try std.testing.expect(recovered.shard.recovery_admission_pending);
        try std.testing.expectEqual(before, recovered.shard.authoritativeBarrier());
        try std.testing.expectError(error.DecisionLogUnavailable, recovered.apply(price));
        const scratch = try std.testing.allocator.alloc(u8, durable.max_snapshot_bytes);
        defer std.testing.allocator.free(scratch);
        if (phase == 0) try recovered.checkpoint() else try recovered.checkpointWithScratch(scratch);
        try std.testing.expect(!recovered.checkpoint_pending);
        try std.testing.expect(recovered.shard.recovery_admission_pending);
        try std.testing.expectEqual(@as(u64, 2), recovered.shard.checkpointGeneration());
        try std.testing.expectEqual(before + 1, recovered.shard.authoritativeBarrier());
        const again = try std.testing.allocator.create(Owner);
        defer std.testing.allocator.destroy(again);
        try Owner.recoverInto(again, memory.interface(), undefined, stream);
        try std.testing.expect(!again.checkpoint_pending);
        try std.testing.expectEqualSlices(u8, &recovered.shard.canonicalStateDigest(), &again.shard.canonicalStateDigest());
        try std.testing.expectEqual(@as(u64, 0), again.shard.dispatch_attempt_count);
    }
}

test "Checkpoint owner commits 100 rotations with live authority and economic state" {
    const Context = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(_: *@This()) !void {
            const memory = try std.testing.allocator.create(durable.MemoryAdapter);
            defer std.testing.allocator.destroy(memory);
            memory.* = .init();
            memory.allocator = std.testing.allocator;
            defer memory.deinit();
            _ = try checkOwnerCheckpointRounds(memory.interface(), undefined);
        }
    };
    var context: Context = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, Context.run, .{&context});
    thread.join();
    if (context.failure) |err| return err;
}

test "Checkpoint owner durable private bundle owns its seed and rejects mixed metadata" {
    const Context = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(_: *@This()) !void {
            const memory = try std.testing.allocator.create(durable.MemoryAdapter);
            defer std.testing.allocator.destroy(memory);
            memory.* = .init();
            memory.allocator = std.testing.allocator;
            defer memory.deinit();
            const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 990 };
            const owner = try std.testing.allocator.create(Owner);
            defer std.testing.allocator.destroy(owner);
            try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
            const fixture = @import("../../testing/support/trading_shard_fixture.zig");
            const genesis = fixture.genesisEvents(.{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 0 }, .leveraged);
            _ = try owner.apply(genesis[0]);
            try owner.sealBootstrap();
            var seed = [_]u8{ 1, 2, 3 };
            var seed_digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(&seed, &seed_digest, .{});
            try owner.checkpointPrivate(.{
                .decision_stream = stream.id,
                .decision_barrier = owner.shard.authoritativeBarrier(),
                .core_digest = owner.shard.canonicalStateDigest(),
                .raw_stream = .{ .domain = .raw_ingress, .id = 991 },
                .raw_sequence = 1,
                .raw_digest = @splat(1),
                .raw_archive_root = @splat(2),
                .adapter_session = 1,
                .canonical_stream = 1,
                .canonical_sequence = 1,
                .seed_digest = seed_digest,
            }, &seed);
            seed[0] = 99;
            try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, owner.private_resume[0..owner.private_resume_len]);
            const recovered = try std.testing.allocator.create(Owner);
            defer std.testing.allocator.destroy(recovered);
            try Owner.recoverInto(recovered, memory.interface(), undefined, stream);
            try std.testing.expectEqualSlices(u8, owner.private_resume[0..owner.private_resume_len], recovered.private_resume[0..recovered.private_resume_len]);
            try std.testing.expectEqualSlices(u8, &owner.shard.canonicalStateDigest(), &recovered.shard.canonicalStateDigest());
            const before = try memory.interface().archiveReceipt(undefined, stream);
            const candidate = try std.testing.allocator.create(Owner);
            defer std.testing.allocator.destroy(candidate);
            for (0..9) |field| {
                @memcpy(std.mem.asBytes(candidate), std.mem.asBytes(owner));
                var invalid = owner.private_boundary.?;
                invalid.decision_barrier = owner.shard.authoritativeBarrier();
                invalid.core_digest = owner.shard.canonicalStateDigest();
                switch (field) {
                    0 => invalid.raw_stream.domain = .control,
                    1 => invalid.raw_stream.id = 0,
                    2 => invalid.raw_sequence = 0,
                    3 => invalid.adapter_session = 0,
                    4 => invalid.canonical_stream = 0,
                    5 => invalid.canonical_sequence = 0,
                    6 => invalid.canonical_stream = 2,
                    7 => invalid.canonical_sequence = std.math.maxInt(u64),
                    8 => invalid.raw_sequence = std.math.maxInt(u64),
                    else => unreachable,
                }
                try std.testing.expectError(error.InvalidPrivateResumeCheckpoint, candidate.checkpointPrivate(invalid, owner.private_resume[0..owner.private_resume_len]));
                try std.testing.expect(candidate.closed);
                try std.testing.expectEqualDeep(before, try memory.interface().archiveReceipt(undefined, stream));
            }
            const core_buffer = try std.testing.allocator.alloc(u8, durable.max_snapshot_bytes);
            defer std.testing.allocator.free(core_buffer);
            const gateway_snapshot = try owner.committedSnapshot(core_buffer);
            try std.testing.expect(!std.mem.startsWith(u8, gateway_snapshot, private_bundle_magic));
            const raw_recovery = try memory.interface().recover(undefined, stream);
            const bundle = try std.testing.allocator.dupe(u8, raw_recovery.snapshot);
            defer std.testing.allocator.free(bundle);
            bundle[raw_recovery.snapshot.len - 1] ^= 1;
            try std.testing.expectError(error.InvalidPrivateResumeCheckpoint, privateCheckpointView(bundle[0..raw_recovery.snapshot.len]));
        }
    };
    var context: Context = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, Context.run, .{&context});
    thread.join();
    if (context.failure) |err| return err;
}

test "Checkpoint owner rejects a valid receipt bound to a foreign decision stream" {
    const Context = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(_: *@This()) !void {
            const memory = try std.testing.allocator.create(durable.MemoryAdapter);
            defer std.testing.allocator.destroy(memory);
            memory.* = .init();
            memory.allocator = std.testing.allocator;
            defer memory.deinit();
            const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 994 };
            const owner = try std.testing.allocator.create(Owner);
            defer std.testing.allocator.destroy(owner);
            try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
            const genesis = @import("../../testing/support/trading_shard_fixture.zig").genesisEvents(.{ .strategy_identity = 1, .config_version = 1, .activation_identity = 1, .activation_barrier = 0 }, .leveraged);
            _ = try owner.apply(genesis[0]);
            var sealed = owner.decision_journal;
            try sealed.seal();
            const buffer = try std.testing.allocator.alloc(u8, durable.max_snapshot_bytes);
            defer std.testing.allocator.free(buffer);
            try memory.interface().seal(undefined, stream);
            try memory.interface().publishSnapshot(undefined, stream, 1, try owner.shard.snapshot(&sealed, 1, buffer));
            try memory.interface().rotate(undefined, stream);
            const archive = try memory.interface().archiveReceipt(undefined, stream);
            const receipt = try owner.shard.checkpointReceipt(995, 1, archive.ordered_root);
            var tail = journal.Journal.initAt(2);
            _ = try trading.applyStable(&owner.shard, &tail, .{ .core = .{ .identity = 1, .payload = .{ .checkpoint_committed = receipt } } });
            var reader = try journal.Reader.init(tail.bytes());
            while (true) switch (try reader.next()) {
                .end => break,
                .record => |record| try memory.interface().append(undefined, .{ .stream = stream, .record = record }),
            };
            try memory.interface().commit(undefined, stream, 2);
            try tail.seal();
            try memory.interface().seal(undefined, stream);
            try memory.interface().publishSnapshot(undefined, stream, 2, try owner.shard.snapshot(&tail, 2, buffer));
            try std.testing.expect(try memory.interface().verifyArchiveReceipt(undefined, stream, 1, receipt.archive_root));
            const rejected = try std.testing.allocator.create(Owner);
            defer std.testing.allocator.destroy(rejected);
            try std.testing.expectError(error.DecisionLogUnavailable, Owner.recoverInto(rejected, memory.interface(), undefined, stream));
        }
    };
    var context: Context = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, Context.run, .{&context});
    thread.join();
    if (context.failure) |err| return err;
}

test "Checkpoint owner Windows file commits 100 rotations and reopens without sending" {
    if (@import("builtin").os.tag != .windows) return;
    const Context = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }
        fn check(_: *@This()) !void {
            var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var path_buffer: [260]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "C:\\Windows\\Temp\\ringwin-owner-checkpoint-{d}", .{std.Io.Clock.real.now(io).nanoseconds});
            try std.Io.Dir.createDirAbsolute(io, path, .default_dir);
            defer std.Io.Dir.cwd().deleteTree(io, path) catch {};
            var expected: [32]u8 = undefined;
            {
                const file = try std.testing.allocator.create(durable.WindowsFileAdapter);
                defer std.testing.allocator.destroy(file);
                file.* = try durable.WindowsFileAdapter.openWindowsVerification(io, path);
                defer file.close(io);
                expected = try checkOwnerCheckpointRounds(file.interface(), io);
            }
            const reopened = try std.testing.allocator.create(durable.WindowsFileAdapter);
            defer std.testing.allocator.destroy(reopened);
            reopened.* = try durable.WindowsFileAdapter.openWindowsVerification(io, path);
            defer reopened.close(io);
            const recovered = try std.testing.allocator.create(Owner);
            defer std.testing.allocator.destroy(recovered);
            try Owner.recoverInto(recovered, reopened.interface(), io, .{ .domain = .decision_log, .id = 903 });
            try std.testing.expectEqual(@as(u64, 101), recovered.shard.checkpointGeneration());
            try std.testing.expect(recovered.shard.recovery_admission_pending);
            try std.testing.expectEqualSlices(u8, &expected, &recovered.shard.canonicalStateDigest());
        }
    };
    var context: Context = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, Context.run, .{&context});
    thread.join();
    if (context.failure) |err| return err;
}

fn checkDemoPolicyGateway(fail_persistence: bool) !void {
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
    var parsed = try Policy.parse(std.testing.allocator,
        \\{"schema":3,"price_tick_atoms":100000,"lot_size":{"coefficient":1,"scale":8},"startup":"virgin","exchange_account":2,"portfolio_identity":1,"strategy_identity":40,"activation_identity":50,"config_version":1,"portfolio_allocation_atoms":20000000,"risk_limit_atoms":10000000,"decision_stream_id":91,"dispatch_stream_id":92,"decision_domain":1,"node_identity":1}
    );
    defer parsed.deinit();
    const memory = try std.testing.allocator.create(durable.MemoryAdapter);
    defer std.testing.allocator.destroy(memory);
    memory.* = .init();
    defer memory.deinit();
    const dispatch_memory = try std.testing.allocator.create(durable.MemoryAdapter);
    defer std.testing.allocator.destroy(dispatch_memory);
    dispatch_memory.* = .init();
    defer dispatch_memory.deinit();
    const stream: durable.StreamIdentity = .{ .domain = .decision_log, .id = 91 };
    const owner = try std.testing.allocator.create(Owner);
    defer std.testing.allocator.destroy(owner);
    try Owner.bootstrapInto(owner, memory.interface(), undefined, stream);
    const definitions = @import("../../trading/asset_registry.zig").testDefinitions(6, 8);
    parsed.value.asset_definitions = &definitions;
    try parsed.value.activateAssetsForOfflineValidation(owner);
    var snapshot = fixture.canonicalAt(1, 1, .{ .account_bootstrap_snapshot = .{
        .identity = 1,
        .exchange_account = 2,
        .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true },
        .source_stream = 1,
        .source_sequence = 1,
        .balance_count = 2,
        .position_count = 0,
        .margin_count = 1,
    } });
    snapshot.venue.event.account_bootstrap_snapshot.balances[0] = .{
        .asset = okx.usdt,
        .total = .{ .asset = okx.usdt, .atoms = 25_000_000 },
        .cash_balance = .{ .asset = okx.usdt, .atoms = 25_000_000 },
        .available = .{ .asset = okx.usdt, .atoms = 25_000_000 },
        .held = .{ .asset = okx.usdt, .atoms = 0 },
        .liability = .{ .asset = okx.usdt, .atoms = 0 },
        .isolated_liability = .{ .asset = okx.usdt, .atoms = 0 },
        .cross_liability = .{ .asset = okx.usdt, .atoms = 0 },
    };
    snapshot.venue.event.account_bootstrap_snapshot.balances[1] = .{
        .asset = okx.btc,
        .total = .{ .asset = okx.btc, .atoms = 0 },
        .cash_balance = .{ .asset = okx.btc, .atoms = 0 },
        .available = .{ .asset = okx.btc, .atoms = 0 },
        .held = .{ .asset = okx.btc, .atoms = 0 },
        .liability = .{ .asset = okx.btc, .atoms = 0 },
        .isolated_liability = .{ .asset = okx.btc, .atoms = 0 },
        .cross_liability = .{ .asset = okx.btc, .atoms = 0 },
    };
    snapshot.venue.event.account_bootstrap_snapshot.margins[0] = .{
        .amount = .{ .asset = okx.usdt, .atoms = 25_000_000 },
        .initial_margin = .{ .asset = okx.usdt, .atoms = 0 },
        .maintenance_margin = .{ .asset = okx.usdt, .atoms = 0 },
        .isolated_equity = .{ .asset = okx.usdt, .atoms = 0 },
    };
    snapshot.venue.event.account_bootstrap_snapshot.positions[0] = .{
        .instrument = okx.btc_usdt_spot,
        .side = .net,
        .quantity = .{ .instrument = okx.btc_usdt_spot, .rules_version = 1, .lots = 0 },
    };
    _ = try owner.apply(snapshot);
    const clean_account = owner.shard.canonical_account;
    try requireSafeDemoExposure(&clean_account, false, null);
    var missing_btc = clean_account;
    missing_btc.balance_count = 1;
    try requireSafeDemoExposure(&missing_btc, false, null);
    var btc_debt = clean_account;
    btc_debt.balances[1].liability.?.atoms = 1;
    try std.testing.expectError(error.NonzeroDemoBaseline, requireSafeDemoExposure(&btc_debt, false, null));
    var usdt_cross_debt = clean_account;
    usdt_cross_debt.balances[0].cross_liability.?.atoms = 1;
    try std.testing.expectError(error.NonzeroDemoBaseline, requireSafeDemoExposure(&usdt_cross_debt, false, null));
    var usdt_isolated_debt = clean_account;
    usdt_isolated_debt.balances[0].isolated_liability.?.atoms = 1;
    try std.testing.expectError(error.NonzeroDemoBaseline, requireSafeDemoExposure(&usdt_isolated_debt, false, null));
    var borrowed_without_field = clean_account;
    borrowed_without_field.balances[1].liability = null;
    try std.testing.expectError(error.InvalidDemoAccount, requireSafeDemoExposure(&borrowed_without_field, false, null));
    var margin_used = clean_account;
    margin_used.margins[0].initial_margin.?.atoms = 1;
    try std.testing.expectError(error.NonzeroDemoBaseline, requireSafeDemoExposure(&margin_used, false, null));
    margin_used = clean_account;
    margin_used.margins[0].maintenance_margin.?.atoms = 1;
    try std.testing.expectError(error.NonzeroDemoBaseline, requireSafeDemoExposure(&margin_used, false, null));
    margin_used = clean_account;
    margin_used.margins[0].isolated_equity.?.atoms = 1;
    try std.testing.expectError(error.NonzeroDemoBaseline, requireSafeDemoExposure(&margin_used, false, null));
    var extra_asset = clean_account;
    extra_asset.balances[2] = .{ .asset = 99, .total = .{ .asset = 99, .atoms = 1 }, .available = .{ .asset = 99, .atoms = 1 }, .held = .{ .asset = 99, .atoms = 0 }, .liability = .{ .asset = 99, .atoms = 0 }, .isolated_liability = .{ .asset = 99, .atoms = 0 }, .cross_liability = .{ .asset = 99, .atoms = 0 } };
    extra_asset.balance_count = 3;
    try std.testing.expectError(error.NonzeroDemoBaseline, requireSafeDemoExposure(&extra_asset, false, null));
    var authority = failover.authorityForTesting();
    var lease = try authority.acquire(.{ .exchange_account = 2, .decision_domain = 1 }, 1, 1);
    var guard: failover.GatewayLeaseGuard = .{ .authority = &authority, .lease = &lease };
    authority.available = false;
    try std.testing.expectError(error.InvalidDemoLease, parsed.value.initialize(owner, 50_000_000, &guard, 1, 1));
    try std.testing.expectError(error.DecisionLogUnavailable, owner.source());
    authority.available = true;
    try parsed.value.initializePendingHost(owner, 50_000_000, &guard, 1, 1);
    try std.testing.expect(owner.shard.risk_lease_valid_through_barrier >= owner.shard.authoritativeBarrier() + 100);
    try std.testing.expectEqual(@as(u64, 15 * std.time.ns_per_s), owner.shard.registryInstrument(okx.btc_usdt_spot).?.capability.?.max_dispatch_age_ns);
    try std.testing.expectError(error.DecisionLogUnavailable, owner.source());
    const activation_barrier = owner.shard.authoritativeBarrier();
    const activation_digest = owner.shard.canonicalStateDigest();
    const host_session: @import("../../strategy/strategy_host_ipc.zig").Session = .{ .fencing = lease.token, .shard = 0, .generation = 1 };
    try std.testing.expectError(error.InvalidHostActivation, parsed.value.activateHost(owner, host_session, activation_barrier + 1, activation_digest));
    try std.testing.expectError(error.InvalidHostActivation, parsed.value.activateHost(owner, .{ .fencing = lease.token, .shard = 0, .generation = 0 }, activation_barrier, activation_digest));
    try parsed.value.activateHost(owner, host_session, activation_barrier, activation_digest);
    _ = try owner.apply(fixture.canonicalAt(18, 2, .{ .instrument_definition_observed = .{ .instrument = okx.btc_usdt_spot, .rules_version = 1 } }));
    var book = fixture.snapshotAt(19, 3);
    book.venue.event.l2_book_snapshot.instrument = okx.btc_usdt_spot;
    book.venue.event.l2_book_snapshot.best_bid.instrument = okx.btc_usdt_spot;
    book.venue.event.l2_book_snapshot.best_ask.instrument = okx.btc_usdt_spot;
    book.venue.event.l2_book_snapshot.best_bid_quantity.?.instrument = okx.btc_usdt_spot;
    book.venue.event.l2_book_snapshot.best_ask_quantity.?.instrument = okx.btc_usdt_spot;
    book.venue.event.l2_book_snapshot.next_ask.?.instrument = okx.btc_usdt_spot;
    book.venue.event.l2_book_snapshot.next_ask_quantity.?.instrument = okx.btc_usdt_spot;
    _ = try owner.apply(book);
    try std.testing.expect((try owner.source()).operational_state.effectiveTradingAuthority());
    try std.testing.expectEqual(@as(i64, 10_000_000), (try owner.source()).risk_lease_atoms);
    const recovered = try std.testing.allocator.create(Owner);
    defer std.testing.allocator.destroy(recovered);
    try Owner.recoverInto(recovered, memory.interface(), undefined, stream);
    try std.testing.expectEqualSlices(u8, &(try owner.source()).canonicalStateDigest(), &(try recovered.source()).canonicalStateDigest());

    const Spy = struct {
        sends: u64 = 0,
        fn adapter(self: *@This()) venue.VenueAdapter {
            return .{ .ptr = self, .vtable = &.{ .start = start, .try_send = send, .try_drain = drain, .stop = stop } };
        }
        fn start(_: *anyopaque, config: venue.VenueConfig) venue.StartError!void {
            if (config.environment != .demo) return error.InvalidConfig;
        }
        fn send(ptr: *anyopaque, request: canonical.AdapterRequest) venue.SendError!venue.SendResult {
            switch (request) {
                .order_command => {},
                else => return error.InvalidRequest,
            }
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.sends += 1;
            return .accepted;
        }
        fn drain(_: *anyopaque) venue.DrainError!?canonical.AdapterOutputBatch {
            return null;
        }
        fn stop(_: *anyopaque, _: venue.DrainDeadline) venue.StopError!void {}
    };
    var spy: Spy = .{};
    const adapter = spy.adapter();
    try adapter.start(.{ .venue = 1, .environment = .demo, .exchange_account = 2, .adapter_session = 1, .request_capacity = 1, .output_capacity = 1 });
    const gateway = try std.testing.allocator.create(execution.Gateway);
    defer std.testing.allocator.destroy(gateway);
    gateway.init();
    try gateway.add(.{ .account = 2, .adapter = adapter, .venue_identity = 1, .environment = .demo, .lease_guard = &guard, .capability = .{
        .version = 1,
        .rules_version = 1,
        .config_version = 1,
        .session = 1,
        .supports_post_only = true,
        .supports_market_protection = true,
    } });
    try gateway.bootstrapDurableDispatch(dispatch_memory.interface(), undefined, .{ .domain = .control, .id = 92 });
    const sequence = owner.shard.authoritativeBarrier() + 1;
    const intent: @import("../../strategy/strategy_host_gateway.zig").OrderIntent = .{
        .strategy_identity = 40,
        .intent_sequence = sequence,
        .strategy_cursor = owner.shard.authoritativeBarrier(),
        .config_version = 1,
        .activation_identity = 50,
        .portfolio_identity = 1,
        .exchange_account_identity = 2,
        .instrument_identity = okx.btc_usdt_spot,
        .side = .buy,
        .order_type = .limit,
        .time_in_force = .immediate_or_cancel,
        .portfolio_reduce_only = false,
        .quantity = 20_000,
        .limit_price_micros = 50_000_000,
    };
    const maybe_command = try owner.apply(.{ .core = .{ .identity = sequence, .monotonic_time = 2, .time_presence = .{ .monotonic = true }, .payload = .{ .external_order_intent = intent } } });
    try std.testing.expectEqual(@import("../../trading/trading_shard_event.zig").RejectReason.none, owner.shard.last_reject_reason);
    const command = maybe_command orelse return error.MissingDemoCommand;
    try std.testing.expectEqual(@as(i128, 500), command.limit_price.ticks);
    const snapshot_storage = try std.testing.allocator.alloc(u8, durable.max_snapshot_bytes);
    defer std.testing.allocator.free(snapshot_storage);
    const committed = try owner.committedSnapshot(snapshot_storage);
    const digest = owner.shard.canonicalStateDigest();
    var wrong_digest = digest;
    wrong_digest[0] ^= 1;
    try std.testing.expectError(error.DecisionSnapshotMismatch, sendFromCommittedSnapshot(committed, owner.shard.authoritativeBarrier(), wrong_digest, gateway, &guard, command.command_id, 2));
    try std.testing.expectError(error.DecisionSnapshotMismatch, sendFromCommittedSnapshot(committed, owner.shard.authoritativeBarrier() + 1, digest, gateway, &guard, command.command_id, 2));
    try std.testing.expectEqual(@as(u64, 0), spy.sends);
    try std.testing.expectEqual(venue.SendResult.accepted, try sendFromCommittedSnapshot(committed, owner.shard.authoritativeBarrier(), digest, gateway, &guard, command.command_id, 2));
    try std.testing.expectEqual(@as(u64, 1), spy.sends);
    const recovering = try std.testing.allocator.create(Owner);
    defer std.testing.allocator.destroy(recovering);
    try Owner.recoverInto(recovering, memory.interface(), undefined, stream);
    // The same qualified pending-submit command was admitted immediately
    // above. Calling Gateway directly cannot bypass restart admission.
    try std.testing.expectError(error.NotSent, gateway.sendFromShard(&recovering.shard, command.command_id, 2));
    try std.testing.expectError(error.DecisionLogUnavailable, recovering.send(gateway, &guard, command.command_id, 2));
    const pending_snapshot = try recovering.committedSnapshot(snapshot_storage);
    const pending_copy = try std.testing.allocator.create(trading.TradingShard);
    defer std.testing.allocator.destroy(pending_copy);
    _ = try trading.TradingShard.restoreSnapshotInto(pending_copy, pending_snapshot);
    try std.testing.expect(pending_copy.recovery_admission_pending);
    try std.testing.expectError(error.NotSent, gateway.sendFromShard(pending_copy, command.command_id, 2));
    try std.testing.expectError(error.DecisionLogUnavailable, sendFromCommittedSnapshot(pending_snapshot, recovering.shard.authoritativeBarrier(), digest, gateway, &guard, command.command_id, 2));
    const pending_barrier = recovering.shard.authoritativeBarrier();
    try std.testing.expectError(error.RecoveryAdmissionPending, recovering.apply(.{ .core = .{ .identity = sequence, .payload = .{ .external_order_intent = intent } } }));
    try std.testing.expectError(error.RecoveryAdmissionPending, recovering.apply(.{ .core = .{ .identity = sequence, .payload = .{ .timer = .{ .side = .buy, .time_in_force = .immediate_or_cancel, .portfolio_reduce_only = true, .quantity = 1, .limit_price_micros = 50_000_000 } } } }));
    var pending_group: @import("../../execution/oms.zig").IntentGroup = .{ .first_intent_sequence = 999, .count = 1 };
    pending_group.members[0] = .{
        .intent_sequence = pending_group.first_intent_sequence,
        .operation = .place,
        .instrument = command.instrument,
        .quantity = 1,
        .limit_price = command.limit_price,
    };
    try std.testing.expectError(error.RecoveryAdmissionPending, recovering.apply(.{ .core = .{ .identity = sequence, .payload = .{ .oms_intent_group = pending_group } } }));
    pending_group.count = @intCast(pending_group.members.len + 1);
    try std.testing.expectError(error.InvalidIntentGroup, recovering.shard.apply(.{ .core = .{ .identity = sequence, .payload = .{ .oms_intent_group = pending_group } } }));
    try std.testing.expectEqual(pending_barrier, recovering.shard.authoritativeBarrier());
    try std.testing.expect(!recovering.closed);
    try std.testing.expectEqual(@as(u64, 1), spy.sends);
    const raw_stream: durable.StreamIdentity = .{ .domain = .raw_ingress, .id = 93 };
    const raw_memory = try std.testing.allocator.create(durable.MemoryAdapter);
    defer std.testing.allocator.destroy(raw_memory);
    raw_memory.* = .initWithAllocator(std.testing.allocator);
    defer raw_memory.deinit();
    var raw = try raw_ingress.DurableSink.init(raw_memory.interface(), undefined, raw_stream);
    const frame =
        \\{"event":"subscribe","arg":{"channel":"orders","instType":"ANY"}}
    ;
    var raw_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(frame, &raw_digest, .{});
    _ = try raw.interface().append(.{ .source_session = 1, .byte_len = frame.len, .sha256 = raw_digest, .receive_time_utc_ns = 1, .monotonic_time_ns = 1, .wall_time_utc_ns = 1 }, frame);
    const Sweep = struct {
        fn consume(_: *anyopaque, _: u64, _: @import("../../adapters/okx/okx_public_market.zig").RawIngressRecord, bytes: []const u8) !void {
            if (bytes.len == 0) return error.EmptyReplay;
            return error.IncompleteReplay;
        }
    };
    var context: u8 = 0;
    try std.testing.expectError(error.DecisionLogUnavailable, recovering.replayCommittedIngress(raw_stream, .{ .ptr = &context, .consume_fn = Sweep.consume }));
    try Owner.recoverInto(recovering, memory.interface(), undefined, stream);
    try recovering.bindRecoveryIngress(raw_memory.interface(), raw_stream);
    try std.testing.expectError(error.DecisionLogUnavailable, recovering.replayCommittedIngress(.{ .domain = .raw_ingress, .id = 94 }, .{ .ptr = &context, .consume_fn = Sweep.consume }));
    try std.testing.expectError(error.IncompleteReplay, recovering.replayCommittedIngress(raw_stream, .{ .ptr = &context, .consume_fn = Sweep.consume }));
    try std.testing.expectError(error.NotSent, gateway.sendFromShard(&recovering.shard, command.command_id, 2));
    try std.testing.expect(recovering.shard.recovery_admission_pending);
    try std.testing.expectEqualSlices(u8, &digest, &recovering.shard.canonicalStateDigest());
    try std.testing.expectEqual(@as(u64, 1), spy.sends);
    // The outcome is durable before canonical ingress; recovering that acceptance must not resend.
    const restored_gateway = try std.testing.allocator.create(execution.Gateway);
    defer std.testing.allocator.destroy(restored_gateway);
    restored_gateway.init();
    try restored_gateway.add(.{ .account = 2, .adapter = adapter, .venue_identity = 1, .environment = .demo, .lease_guard = &guard, .capability = .{
        .version = 1,
        .rules_version = 1,
        .config_version = 1,
        .session = 1,
        .supports_post_only = true,
        .supports_market_protection = true,
    } });
    try restored_gateway.attachRecoveredDurableDispatch(dispatch_memory.interface(), undefined, .{ .domain = .control, .id = 92 });
    try std.testing.expectEqual(venue.SendResult.accepted, try owner.send(restored_gateway, &guard, command.command_id, 2));
    try std.testing.expectEqual(@as(u64, 1), spy.sends);
    const venue_order = try canonical.VenueOrderRef.init(1, "demo-order");
    const fill_quantity: canonical.InstrumentQuantity = .{ .instrument = okx.btc_usdt_spot, .rules_version = 1, .lots = 20_000 };
    const fill_price: canonical.InstrumentPrice = .{ .instrument = okx.btc_usdt_spot, .rules_version = 1, .ticks = 500 };
    _ = try owner.apply(fixture.canonicalAt(20, 4, .{ .order_dispatch_result = .{ .command = command.command_id, .state = .submitted } }));
    const accepted_report = fixture.canonicalAt(21, 5, .{ .execution_report = .{
        .identity = 5,
        .order = command.order_id,
        .client_order_id = command.client_order_id,
        .venue_order = venue_order,
        .instrument = okx.btc_usdt_spot,
        .exchange_account = 2,
        .revision = 1,
        .status = .accepted,
        .cumulative_quantity = .{ .instrument = okx.btc_usdt_spot, .rules_version = 1, .lots = 0 },
        .remaining_quantity = fill_quantity,
    } });
    _ = try owner.apply(accepted_report);
    const accepted_fill = fixture.canonicalAt(22, 6, .{ .fill = .{
        .identity = 6,
        .order = command.order_id,
        .client_order_id = command.client_order_id,
        .venue_order = venue_order,
        .venue_trade = try canonical.VenueTradeRef.init(1, "demo-fill"),
        .instrument = okx.btc_usdt_spot,
        .exchange_account = 2,
        .side = .buy,
        .quantity = fill_quantity,
        .price = fill_price,
        .fee = .{ .asset = okx.btc, .atoms = 1 },
        .liquidity = .taker,
    } });
    _ = try owner.apply(accepted_fill);
    const duplicate_barrier = owner.shard.authoritativeBarrier();
    _ = try owner.apply(accepted_report);
    _ = try owner.apply(accepted_fill);
    try std.testing.expectEqual(duplicate_barrier, owner.shard.authoritativeBarrier());
    try std.testing.expectEqual(duplicate_barrier, (try memory.interface().recover(undefined, stream)).committed_barrier);
    try std.testing.expect(!owner.closed);
    const conflict_owner = try std.testing.allocator.create(Owner);
    defer std.testing.allocator.destroy(conflict_owner);
    @memcpy(std.mem.asBytes(conflict_owner), std.mem.asBytes(owner));
    var conflicting_report = accepted_report;
    conflicting_report.venue.event.execution_report.status = .filled;
    try std.testing.expectError(error.ConflictingReportIdentity, conflict_owner.apply(conflicting_report));
    try std.testing.expect(conflict_owner.closed);
    try std.testing.expectEqual(@as(i64, 20_000), owner.shard.economicSummary().portfolio.spot.quantity);
    try std.testing.expectEqual(@as(i128, 19_999), owner.shard.economicSummary().portfolio.spot_asset_atoms);

    _ = try owner.apply(fixture.canonicalAt(23, 7, .{ .execution_report = .{
        .identity = 7,
        .order = command.order_id,
        .client_order_id = command.client_order_id,
        .venue_order = venue_order,
        .instrument = okx.btc_usdt_spot,
        .exchange_account = 2,
        .revision = command.revision,
        .status = .filled,
        .cumulative_quantity = fill_quantity,
        .remaining_quantity = .{ .instrument = okx.btc_usdt_spot, .rules_version = 1, .lots = 0 },
    } }));
    _ = try owner.apply(fixture.canonicalAt(24, 8, .{ .account_observed = .{
        .identity = 8,
        .exchange_account = 2,
        .bootstrap = 1,
        .source_stream = 1,
        .source_sequence = 2,
        .value = .{ .balance = .{ .asset = okx.btc, .value = .{
            .asset = okx.btc,
            .total = .{ .asset = okx.btc, .atoms = 19_999 },
            .cash_balance = .{ .asset = okx.btc, .atoms = 19_999 },
            .available = .{ .asset = okx.btc, .atoms = 19_999 },
            .held = .{ .asset = okx.btc, .atoms = 0 },
            .liability = .{ .asset = okx.btc, .atoms = 0 },
            .isolated_liability = .{ .asset = okx.btc, .atoms = 0 },
            .cross_liability = .{ .asset = okx.btc, .atoms = 0 },
        } } },
    } }));
    const cleanup_sequence = owner.shard.authoritativeBarrier() + 1;
    const cleanup_intent: @import("../../strategy/strategy_host_gateway.zig").OrderIntent = .{
        .strategy_identity = 40,
        .intent_sequence = cleanup_sequence,
        .strategy_cursor = owner.shard.authoritativeBarrier(),
        .config_version = 1,
        .activation_identity = 50,
        .portfolio_identity = 1,
        .exchange_account_identity = 2,
        .instrument_identity = okx.btc_usdt_spot,
        .side = .sell,
        .order_type = .limit,
        .time_in_force = .immediate_or_cancel,
        .portfolio_reduce_only = true,
        .quantity = 19_999,
        .limit_price_micros = 50_000_000,
    };
    const cleanup = (try owner.apply(.{ .core = .{
        .identity = cleanup_sequence,
        .monotonic_time = 3,
        .time_presence = .{ .monotonic = true },
        .payload = .{ .external_order_intent = cleanup_intent },
    } })) orelse return error.MissingDemoCommand;
    if (fail_persistence) {
        // This fresh qualified command is still pending-submit. The execution
        // store and transport remain healthy when the decision append fails.
        const source = try owner.source();
        try gateway.observeAuthorityFromShard(source, .{
            .account = source.exchange_account_identity,
            .effective_trading_authority = source.operational_state.effectiveTradingAuthority(),
            .reservation_identity = cleanup.reservation_identity,
            .reservation = cleanup.reservation,
            .primary_lease_expires_at_monotonic_ns = guard.lease.expires_at_ns,
            .fencing_token = guard.lease.token,
            .exchange_position = source.currentNetExchangePosition(cleanup.instrument).?,
            .authority_barrier = source.authoritativeBarrier(),
        });
        const healthy_digest = source.canonicalStateDigest();
        const healthy_economics = source.economicSummary();
        memory.injectFault(.eio);
        try std.testing.expectError(error.DecisionLogUnavailable, owner.apply(.{ .core = .{ .identity = source.authoritativeBarrier() + 1, .payload = .{ .mark_price = .{ .instrument = okx.btc_usdt_spot, .price_atoms = 50_000_000 } } } }));
        try std.testing.expectError(error.DecisionLogUnavailable, owner.source());
        try std.testing.expectEqual(durable.GateState.open, dispatch_memory.interface().safetyGate());
        try std.testing.expectEqualSlices(u8, &healthy_digest, &owner.shard.canonicalStateDigest());
        try std.testing.expectEqualDeep(healthy_economics, owner.shard.economicSummary());
        try std.testing.expectError(error.NotSent, gateway.sendFromShard(&owner.shard, cleanup.command_id, 3));
        try std.testing.expectEqual(@as(u64, 1), spy.sends);
        return;
    }
    try std.testing.expectEqual(venue.SendResult.accepted, try owner.send(gateway, &guard, cleanup.command_id, 3));
    try std.testing.expect(cleanup.portfolio_reduce_only);
    try std.testing.expectEqual(@as(u64, 2), spy.sends);
}

test "Demo policy drives buy and fault cleanup through one durable Gateway" {
    try checkDemoPolicyGateway(false);
    try checkDemoPolicyGateway(true);
}

test "optimization checkpoint scratch rejects short storage and owner alias before publication" {
    const allocator = std.testing.allocator;
    const fixture = @import("../../testing/support/trading_shard_fixture.zig");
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
