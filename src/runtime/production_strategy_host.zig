//! Formal engine delivery of committed Writer records to a locally provisioned StrategyHost.
const std = @import("std");
const trace = @import("hot_path_trace.zig");
const lifecycle = @import("../strategy/strategy_host_lifecycle.zig");
const bridge = @import("../strategy/strategy_host_gateway.zig");
const checkpoints = @import("../strategy/strategy_host_recovery.zig");
const durable = @import("../persistence/durable_store.zig");
const journal = @import("../persistence/journal.zig");
const trading = @import("../trading/trading_shard.zig");
const HostRevocationReason = @import("../trading/trading_shard_event.zig").HostRevocationReason;
const Owner = @import("decision_writer.zig").Owner;
const cycles = @import("production_cycle_projection.zig");
const funds = @import("production_route_funds.zig");
const execution = @import("../execution/execution_gateway.zig");

const checkpoint_file = @import("production_host_checkpoint.zig");
const checkpoint_limit = checkpoint_file.content_limit;
const checkpoint_interval_ns = 60 * std.time.ns_per_s;
pub const CheckpointScope = checkpoint_file.Scope;
const event_capacity = 16 * 1024;
const input_capacity = event_capacity + funds.capacity;
const output_limit = 16;
const max_pending_facts = 1024;

pub const Config = struct {
    python: []const u8,
    script: []const u8,
    request: []const u8,
    checkpoint: []const u8,
    checkpoint_sha256: []const u8,
    manual_fees: ?[]const u8 = null,
    expected_strategy_manifest: ?[32]u8 = null,
};

const Request = struct {
    binding: struct {
        strategy_identity: []const u8,
        definition_identity: []const u8,
        decision_domain: []const u8,
        portfolio_identity: []const u8,
        config_version: u64,
        scopes: []const struct { exchange_account: []const u8, instrument: []const u8 } = &.{},
        config_json: ?[]const u8 = null,
    },
    manifest: struct {
        state_schema: struct { identity: []const u8, version: u32 },
        compatibility: struct { python_abi: u32 },
        subscriptions: []const struct { event_type: bridge.EventType, schema_version: u16 },
        output_kinds: []const []const u8 = &.{},
        opening_receipts: bool = false,
        limits: struct { max_output_frames_per_event: u8 },
    },
    recover: bool,
    checkpoint_cursor: u64,
    strategy_manifest: []const u8,
    checkpoint_manifest: []const u8,
};

pub const ShadowPair = struct {
    direction: i8,
    base_scale: u8,
    legs: [2]struct {
        venue: u64,
        account: u128,
        instrument: u128,
        rules_version: u32,
        product: @FieldType(trading.InstrumentEntry, "product"),
        base_asset: u64,
        quote_asset: u64,
        minimum_lots: u64,
        minimum_notional_atoms: u64,
        quote_scale: u8,
        quote_atoms_per_base_atom: Fraction,
        base_atoms_per_lot: Fraction,
    },

    const Fraction = struct {
        numerator: i128,
        denominator: i128 = 1,

        fn parse(value: std.json.Value) !Fraction {
            if (value == .integer) return .{ .numerator = value.integer };
            if (value != .string) return error.InvalidShadowPairUnits;
            if (std.mem.indexOfScalar(u8, value.string, '/')) |slash| {
                const denominator = try std.fmt.parseInt(i128, value.string[slash + 1 ..], 10);
                if (denominator <= 0) return error.InvalidShadowPairUnits;
                return .{ .numerator = try std.fmt.parseInt(i128, value.string[0..slash], 10), .denominator = denominator };
            }
            const decimal = try trading.canonical.Decimal.parse(value.string);
            return .{ .numerator = decimal.coefficient, .denominator = std.math.pow(i128, 10, decimal.scale) };
        }

        pub fn matches(self: Fraction, numerator: i384, denominator: i384) bool {
            return @as(i384, self.numerator) * denominator == numerator * self.denominator;
        }
    };

    fn fromConfig(gpa: std.mem.Allocator, config: []const u8) !ShadowPair {
        const parsed = try std.json.parseFromSlice(struct {
            direction: i8,
            base_scale: u8,
            legs: [2]struct {
                venue: u64,
                account: []const u8,
                product: enum { spot, linear },
                rules: struct {
                    instrument: []const u8,
                    version: u32,
                    base_asset: u64,
                    quote_asset: u64,
                    min_lots: u64,
                    min_notional_atoms: u64,
                    quote_unit: struct { []const u8, u8 },
                    tick_quote_atoms_per_base_atom: std.json.Value,
                    base_atoms_per_lot: std.json.Value,
                },
            },
        }, gpa, config, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (parsed.value.base_scale > trading.canonical.Decimal.max_scale) return error.InvalidShadowPairUnits;
        var result: ShadowPair = .{ .direction = parsed.value.direction, .base_scale = parsed.value.base_scale, .legs = undefined };
        for (parsed.value.legs, &result.legs) |leg, *out| out.* = .{
            .venue = leg.venue,
            .account = try parseIdentity(leg.account),
            .instrument = try parseIdentity(leg.rules.instrument),
            .rules_version = leg.rules.version,
            .product = if (leg.product == .spot) .spot else .isolated_linear,
            .base_asset = leg.rules.base_asset,
            .quote_asset = leg.rules.quote_asset,
            .minimum_lots = leg.rules.min_lots,
            .minimum_notional_atoms = leg.rules.min_notional_atoms,
            .quote_scale = leg.rules.quote_unit[1],
            .quote_atoms_per_base_atom = try Fraction.parse(leg.rules.tick_quote_atoms_per_base_atom),
            .base_atoms_per_lot = try Fraction.parse(leg.rules.base_atoms_per_lot),
        };
        return result;
    }
};

pub const Host = struct {
    pipe: Pipe,
    session: @FieldType(bridge.Config, "session"),
    metadata: checkpoints.Metadata,
    checkpoint: []const u8,
    recovery_barrier: u64,
    started_ns: i96,
    replay_descriptor_opens: usize = 0,
    replay_payload_reads: usize = 0,
    replay_ns: i96 = 0,
    checkpoint_publication: ?checkpoint_file.Publication,
    checkpoint_due_ns: i96,
    checkpoint_snapshot: []u8 = &.{},
    phase: enum { begin, replay, verify, catch_up, activation, active, saving_checkpoint, stopped } = .begin,
    fault: ?anyerror = null,
    next_batch: u64 = 1,
    publication: struct {
        sequence: u64,
        trace_start: ?i96,
        cycle_event: bool,
        suppress: bool,
    } = undefined,
    gateway: bridge.Gateway,
    replay: *Replay,
    cursor: u64,
    history: ?durable.ReplayCursor = null,
    reader: ?journal.Reader = null,
    delivered_events: u64 = 0,
    activation_ack: ?u64 = null,
    opening_fees_configured: bool = false,
    opening_receipts: bool = false,
    order_queries_declared: bool = false,
    order_cancels_declared: bool = false,
    maker_intents_declared: bool = false,
    shadow_pair: ?ShadowPair = null,
    queries: [trading.oms.max_orders]PendingQuery = undefined,
    query_count: usize = 0,

    const Replay = struct {
        shard: trading.TradingShard = .{},
        candidate: trading.TradingShard = undefined,
    };

    const PendingQuery = struct {
        request: bridge.OrderQuery,
        order: cycles.Order,
        pending: bool = true,
    };

    pub fn start(init: std.process.Init, owner: *Owner, generation: u64, config: Config) !*Host {
        const host = try startAsync(init, owner, generation, config, null);
        errdefer host.close(init);
        try host.pump(owner);
        return host;
    }

    pub fn startAsync(init: std.process.Init, owner: *Owner, generation: u64, config: Config, checkpoint_scope: ?CheckpointScope) !*Host {
        const started_ns = now(init.io);
        for ([_][]const u8{ config.python, config.script, config.request, config.checkpoint }) |path|
            if (!std.fs.path.isAbsolute(path)) return error.InvalidStrategyHostPath;
        const request_bytes = try readBounded(init, config.request, 1024 * 1024);
        defer init.gpa.free(request_bytes);
        const parsed = try std.json.parseFromSlice(Request, init.gpa, request_bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const request = parsed.value;
        const strategy_manifest = try parseDigest(request.strategy_manifest);
        if (config.expected_strategy_manifest) |expected| {
            if (!std.mem.eql(u8, &expected, &strategy_manifest)) return error.RunManifestMismatch;
        }
        if (request.manifest.limits.max_output_frames_per_event > output_limit or
            (config.manual_fees != null and request.manifest.limits.max_output_frames_per_event != 1 and
                !declares(request.manifest.output_kinds, "maker_intent")))
            return error.InvalidFormalHostOutputCapacity;
        var checkpoint: []const u8 = try readBounded(init, config.checkpoint, checkpoint_limit);
        errdefer init.gpa.free(checkpoint);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(checkpoint, &digest, .{});
        if (!std.mem.eql(u8, &digest, &try parseDigest(config.checkpoint_sha256)) or !request.recover or checkpoint.len < 192)
            return error.InvalidStrategyHostCheckpoint;
        var plan = lifecycle.developmentPlan(0, generation, request.manifest.compatibility.python_abi);
        var metadata: checkpoints.Metadata = .{
            .schema_registry = plan.compatibility.schema_registry,
            .strategy_instance = try parseIdentity(request.binding.strategy_identity),
            .strategy_definition = try parseIdentity(request.binding.definition_identity),
            .state_schema = try parseIdentity(request.manifest.state_schema.identity),
            .state_schema_version = request.manifest.state_schema.version,
            .strategy_config_version = request.binding.config_version,
            .strategy_cursor = std.mem.readInt(u64, checkpoint[96..104], .little),
            .next_intent_sequence = std.mem.readInt(u64, checkpoint[104..112], .little),
        };
        if (metadata.strategy_cursor < request.checkpoint_cursor) return error.InvalidStrategyHostCheckpoint;
        _ = try checkpoints.decodePayloadCheckpoint(checkpoint, metadata);
        const shard = try owner.source();
        const authority = shard.strategyAuthority(metadata.strategy_instance);
        const recovery_barrier = shard.authoritativeBarrier();
        if (!authority.strategy_active or shard.strategyFenced(metadata.strategy_instance) or
            authority.strategy_config_version != metadata.strategy_config_version or
            authority.portfolio_identity != try parseIdentity(request.binding.portfolio_identity) or
            shard.decision_domain_identity != try parseIdentity(request.binding.decision_domain) or
            shard.fencing_token == 0 or metadata.strategy_cursor > recovery_barrier)
            return error.InvalidStrategyHostBinding;
        var subscription: bridge.Subscription = .{ .strategy_identity = metadata.strategy_instance, .event_mask = 0 };
        for (request.manifest.subscriptions) |entry| {
            if (entry.schema_version != 1 or (entry.event_type != .depth_snapshot and entry.event_type != .market_trade and entry.event_type != .cycle_projection and entry.event_type != .book_health))
                return error.UnsupportedFormalHostSubscription;
            subscription.event_mask |= bridge.Subscription.of(metadata.strategy_instance, &.{entry.event_type}).event_mask;
        }
        plan.session.fencing = shard.fencing_token;
        plan.decision_domain = shard.decision_domain_identity;
        plan.compatibility.strategy_manifest = strategy_manifest;
        plan.compatibility.checkpoint_manifest = try parseDigest(request.checkpoint_manifest);
        plan.input_capacity = input_capacity;
        const activation: bridge.Authorization = .{
            .strategy_identity = metadata.strategy_instance,
            .config_version = metadata.strategy_config_version,
            .activation_identity = authority.strategy_activation_identity,
            .activation_barrier = try std.math.add(u64, recovery_barrier, 1),
        };
        const gateway = try bridge.Gateway.init(.{
            .schema_registry = plan.compatibility.schema_registry,
            .decision_domain = plan.decision_domain,
            .session = plan.session,
            .authorization = activation,
        }, &.{subscription});
        var fencing_text: [20]u8 = undefined;
        var generation_text: [20]u8 = undefined;
        var args: [7][]const u8 = undefined;
        args[0..4].* = .{
            config.request,
            "--engine-session",
            try std.fmt.bufPrint(&fencing_text, "{d}", .{plan.session.fencing}),
            try std.fmt.bufPrint(&generation_text, "{d}", .{generation}),
        };
        const fee_scopes = if (config.manual_fees) |path| blk: {
            if (!std.fs.path.isAbsolute(path)) return error.InvalidStrategyHostPath;
            break :blk try encodeFeeScopes(init.gpa, shard, request.binding);
        } else null;
        defer if (fee_scopes) |bytes| init.gpa.free(bytes);
        if (fee_scopes) |bytes| args[4..7].* = .{ "--opening-fees", config.manual_fees.?, bytes };
        const host = try init.gpa.create(Host);
        errdefer init.gpa.destroy(host);
        const replay = try init.gpa.create(Replay);
        errdefer init.gpa.destroy(replay);
        replay.* = .{};
        var publication: ?checkpoint_file.Publication = if (checkpoint_scope) |scope| .init(scope, request_bytes, digest) else null;
        if (publication) |*store| {
            if (try store.restore(init, owner, &metadata, &replay.shard, &replay.candidate)) |saved| {
                init.gpa.free(checkpoint);
                checkpoint = saved;
            }
        }
        host.* = .{
            .replay = replay,
            .pipe = .{
                .process = try lifecycle.ManagedHost.start(init, config.python, config.script, plan, "candidate", args[0..if (fee_scopes == null) @as(usize, 4) else 7]),
                .allocator = init.gpa,
            },
            .session = plan.session,
            .metadata = metadata,
            .checkpoint = checkpoint,
            .recovery_barrier = recovery_barrier,
            .started_ns = started_ns,
            .checkpoint_publication = publication,
            .checkpoint_due_ns = started_ns,
            .gateway = gateway,
            .cursor = metadata.strategy_cursor,
            .opening_fees_configured = fee_scopes != null,
            .opening_receipts = request.manifest.opening_receipts,
            .order_queries_declared = declares(request.manifest.output_kinds, "order_query"),
            .order_cancels_declared = declares(request.manifest.output_kinds, "order_cancel"),
            .maker_intents_declared = declares(request.manifest.output_kinds, "maker_intent"),
            .shadow_pair = if (config.expected_strategy_manifest != null and request.manifest.opening_receipts and
                declares(request.manifest.output_kinds, "intent_group") and request.binding.config_json != null)
                ShadowPair.fromConfig(init.gpa, request.binding.config_json.?) catch null
            else
                null,
        };
        errdefer host.pipe.process.deinit(init.io);
        try host.pipe.submit(init.io, .{ .begin = .{
            .checkpoint = checkpoint,
            .cursor = metadata.strategy_cursor,
            .barrier = recovery_barrier,
        } });
        return host;
    }

    // Existing in-process callers can explicitly synchronize at this boundary.
    pub fn pump(self: *Host, owner: *Owner) !void {
        while (true) {
            try self.poll(owner);
            if (self.fault) |err| return err;
            if (!self.pending()) return;
            self.pipe.job.?.await(owner.io) catch {};
        }
    }

    pub fn readCheckpoint(self: *Host, io: std.Io, identity: u64, metadata: checkpoints.Metadata, storage: []u8) ![]const u8 {
        if (self.phase != .active or self.pending()) return error.InvalidState;
        try self.pipe.process.requestCheckpoint(io, identity, metadata);
        return self.pipe.process.receiveCheckpoint(io, storage);
    }

    pub fn pending(self: *const Host) bool {
        return self.pipe.job != null;
    }

    pub fn checkpointDeadline(self: *const Host) ?i96 {
        if (self.phase != .active or self.pending() or self.checkpoint_publication == null or
            self.cursor <= self.metadata.strategy_cursor) return null;
        return self.checkpoint_due_ns;
    }

    pub fn idleOutput(self: *const Host) ?std.Io.File {
        if (self.phase != .active or self.pending()) return null;
        return self.pipe.process.child.stdout;
    }

    pub fn disconnected(self: *Host, owner: *Owner) !void {
        try self.fail(owner, error.StrategyHostDisconnected);
    }

    pub fn stop(self: *Host, owner: *Owner) !void {
        try self.revokeSession(owner, .control);
    }

    fn revokeSession(self: *Host, owner: *Owner, reason: HostRevocationReason) !void {
        self.releaseHistory(owner.io);
        self.phase = .stopped;
        self.activation_ack = null;
        self.gateway.beginRecovery();
        try revoke(owner, self.gateway.config.authorization, self.session, reason);
    }

    pub fn poll(self: *Host, owner: *Owner) !void {
        self.advance(owner) catch |err| try self.fail(owner, err);
    }

    fn fail(self: *Host, owner: *Owner, err: anyerror) !void {
        self.fault = err;
        std.log.warn("strategy_host_failure: generation={d} cursor={d} committed={d} error={s}", .{
            self.session.generation, self.cursor, (try owner.source()).authoritativeBarrier(), @errorName(err),
        });
        try self.revokeSession(owner, .fault);
        if (!self.pending()) self.pipe.retire(owner.io);
    }

    fn advance(self: *Host, owner: *Owner) !void {
        const io = owner.io;
        if (self.phase == .stopped) {
            if (self.pending() and self.pipe.finished.load(.acquire))
                self.pipe.finish(io) catch {};
            if (!self.pending()) {
                self.releaseCheckpoint();
                self.releaseCheckpointSnapshot();
                self.pipe.retire(io);
            }
            return;
        }
        const barrier = (try owner.source()).authoritativeBarrier();
        if (barrier - @max(self.cursor, self.recovery_barrier) > max_pending_facts) return error.StrategyHostBackpressure;
        if ((self.phase == .active or self.phase == .saving_checkpoint) and try self.readyStrategy(owner) == null) {
            try self.stop(owner);
            if (!self.pending()) self.pipe.retire(io);
            return;
        }
        if (self.pending()) {
            if (!self.pipe.finished.load(.acquire)) return;
            try self.pipe.finish(io);
            switch (self.phase) {
                .begin => {
                    self.releaseCheckpoint();
                    self.phase = .replay;
                },
                .verify => {
                    const recovered = self.pipe.process.supervisor.last_recovered.?;
                    std.debug.print("strategy_host_recovery: generation={d} checkpoint={d} replay_through={d} subscribed_events={d} next_intent={d} descriptor_opens={d} payload_reads={d} host_committed_replay_ns={d}\n", .{
                        self.session.generation, self.metadata.strategy_cursor, self.recovery_barrier, self.delivered_events, recovered.next_intent_sequence, self.replay_descriptor_opens, self.replay_payload_reads, self.replay_ns,
                    });
                    self.metadata.next_intent_sequence = recovered.next_intent_sequence;
                    self.phase = .catch_up;
                },
                .saving_checkpoint => {
                    self.releaseCheckpointSnapshot();
                    if (self.pipe.saved_next_intent) |sequence| {
                        self.metadata.strategy_cursor = self.cursor;
                        self.metadata.next_intent_sequence = sequence;
                        self.checkpoint_publication.?.slot ^= 1;
                    }
                    self.phase = .active;
                },
                .replay, .catch_up, .activation, .active => try self.consume(owner),
                .stopped => unreachable,
            }
        }
        const committed = (try owner.source()).authoritativeBarrier();
        switch (self.phase) {
            .replay => if (self.cursor == self.recovery_barrier) {
                self.releaseHistory(io);
                try self.pipe.submit(io, .{ .verify = .{ .metadata = self.metadata, .barrier = self.recovery_barrier } });
                self.phase = .verify;
            } else try self.deliver(owner, self.recovery_barrier, true, null),
            .catch_up => if (self.cursor == committed) {
                try self.activate(owner);
            } else try self.deliver(owner, committed, true, null),
            .active => if (self.checkpointDeadline()) |deadline| {
                if (now(io) >= deadline) {
                    try self.saveCheckpoint(owner);
                } else if (self.cursor < committed) {
                    try self.deliver(owner, committed, false, null);
                }
            } else if (self.cursor < committed) try self.deliver(owner, committed, false, null),
            else => unreachable,
        }
    }

    fn saveCheckpoint(self: *Host, owner: *Owner) !void {
        const shard = &self.replay.shard;
        const storage = try self.pipe.allocator.alloc(u8, try shard.snapshotEncodedSize());
        errdefer self.pipe.allocator.free(storage);
        const snapshot = try shard.snapshotAtCommittedBarrier(self.cursor, storage);
        var expected = self.metadata;
        expected.strategy_cursor = self.cursor;
        expected.next_intent_sequence = @max(expected.next_intent_sequence, cycles.nextIntentSequence(shard, expected.strategy_instance));
        const boundary = try owner.committedBoundaryDigest(self.cursor);
        try self.pipe.submit(owner.io, .{ .save = .{
            .publication = self.checkpoint_publication.?,
            .snapshot = snapshot,
            .boundary = boundary,
            .expected = expected,
        } });
        self.checkpoint_snapshot = storage;
        self.checkpoint_due_ns = now(owner.io) + checkpoint_interval_ns;
        self.phase = .saving_checkpoint;
    }

    fn releaseCheckpointSnapshot(self: *Host) void {
        self.pipe.allocator.free(self.checkpoint_snapshot);
        self.checkpoint_snapshot = &.{};
    }

    fn activate(self: *Host, owner: *Owner) !void {
        const shard = try owner.source();
        const auth = &self.gateway.config.authorization;
        const current = shard.strategyAuthority(auth.strategy_identity);
        if (!current.strategy_active or shard.strategyFenced(auth.strategy_identity) or
            current.strategy_config_version != auth.config_version or shard.fencing_token != self.session.fencing)
            return error.InvalidStrategyHostBinding;
        auth.activation_identity = if (current.host_activation_seen)
            try shard.nextHostActivationIdentityForStrategy(auth.strategy_identity)
        else
            current.strategy_activation_identity;
        auth.activation_barrier = try std.math.add(u64, self.cursor, 1);
        _ = try owner.apply(.{ .core = .{
            .identity = auth.activation_barrier,
            .payload = .{ .host_activated = .{
                .strategy_identity = auth.strategy_identity,
                .config_version = auth.config_version,
                .activation_identity = auth.activation_identity,
                .session = self.session,
                .activation_barrier = auth.activation_barrier,
                .state_digest = shard.canonicalStateDigest(),
            } },
        } });
        const applied = try owner.appliedHostActivation(auth.strategy_identity);
        if (applied.fact_sequence != auth.activation_barrier or !std.meta.eql(applied.authorization, auth.*) or
            !std.meta.eql(applied.session, self.session)) return error.StrategyHostActivationMismatch;
        self.phase = .activation;
        try self.deliver(owner, applied.fact_sequence, true, .{
            .strategy_identity = auth.strategy_identity,
            .activation_identity = auth.activation_identity,
            .barrier = applied.fact_sequence,
            .state_digest = applied.state_digest,
        });
    }

    pub fn readyStrategy(self: *const Host, owner: *const Owner) !?u128 {
        const acknowledged = self.activation_ack orelse return null;
        const authorization = self.gateway.config.authorization;
        const shard = try owner.source();
        const current = shard.strategyAuthority(authorization.strategy_identity);
        if (!current.strategy_active or shard.strategyFenced(authorization.strategy_identity) or
            current.strategy_config_version != authorization.config_version or shard.fencing_token != self.session.fencing or
            current.host_activation_fact_sequence != acknowledged or
            current.host_activation_identity != authorization.activation_identity or
            !std.meta.eql(current.host_activation_session, self.session)) return null;
        return authorization.strategy_identity;
    }

    fn releaseCheckpoint(self: *Host) void {
        self.pipe.allocator.free(self.checkpoint);
        self.checkpoint = &.{};
    }

    fn releaseHistory(self: *Host, io: std.Io) void {
        self.reader = null;
        if (self.history) |*history| {
            if (self.phase == .replay) {
                self.replay_descriptor_opens += history.descriptor_reads;
                self.replay_payload_reads += history.payload_reads;
            }
            history.close(io);
            self.history = null;
        }
    }

    pub fn close(self: *Host, init: std.process.Init) void {
        self.releaseHistory(init.io);
        if (self.pipe.job) |*job| job.cancel(init.io) catch {};
        self.pipe.process.deinit(init.io);
        self.releaseCheckpoint();
        self.releaseCheckpointSnapshot();
        init.gpa.destroy(self.replay);
        init.gpa.destroy(self);
    }

    fn queueQuery(self: *Host, shard: *const trading.TradingShard, request: bridge.OrderQuery) !void {
        if (request.cursor != shard.authoritativeBarrier()) return error.StaleCycleProjection;
        const command = shard.cycleOrderCommand(request.strategy, request.first_sequence, request.intent_sequence) catch |err| switch (err) {
            error.UnknownCycleOrder, error.UnknownCycle => return,
        };
        const order = try cycles.orderView(shard, shard.oms.orderById(command.order_id) orelse return error.UnknownOrder);
        if (!order.queryable) return;
        var index: usize = 0;
        while (index < self.query_count) {
            const previous = &self.queries[index];
            if (previous.order.order_id == order.order_id) {
                if (!std.meta.eql(previous.order, order)) previous.* = .{ .request = request, .order = order };
                return;
            }
            if (shard.cycles.find(previous.request.strategy, previous.request.first_sequence) == null) {
                self.query_count -= 1;
                previous.* = self.queries[self.query_count];
            } else index += 1;
        }
        if (self.query_count == self.queries.len) return error.HostQueryCapacity;
        self.queries[self.query_count] = .{ .request = request, .order = order };
        self.query_count += 1;
    }

    fn cancelPayload(shard: *const trading.TradingShard, request: bridge.OrderQuery, frame: []const u8) !?trading.CorePayload {
        if (request.cursor != shard.authoritativeBarrier()) return error.StaleCycleProjection;
        const place = shard.cycleOrderCommand(request.strategy, request.first_sequence, request.intent_sequence) catch |err| switch (err) {
            error.UnknownCycleOrder, error.UnknownCycle => return null,
        };
        if (place.order_type != .post_only) return error.InvalidCycleCancelTarget;
        const order = shard.oms.orderById(place.order_id) orelse return error.UnknownOrder;
        if (order.state != .live and order.state != .partially_filled) return null;
        var candidate: bridge.GroupCandidate = .{ .len = @intCast(frame.len) };
        @memcpy(candidate.bytes[0..frame.len], frame);
        return .{ .external_intent_group = candidate };
    }

    pub fn takeOrderQuery(self: *Host, owner: *const Owner) !?bridge.OrderQuery {
        if (try self.readyStrategy(owner) == null) return null;
        const shard = try owner.source();
        for (self.queries[0..self.query_count]) |*entry| {
            if (!entry.pending) continue;
            entry.pending = false;
            const request = entry.request;
            const command = execution.Gateway.cycleOrderCommand(shard, request.strategy, request.first_sequence, request.intent_sequence) catch continue;
            const order = try cycles.orderView(shard, shard.oms.orderById(command.order_id) orelse continue);
            if (order.queryable and std.meta.eql(entry.order, order)) return request;
        }
        return null;
    }

    fn deliver(self: *Host, owner: *Owner, through: u64, suppress: bool, activation: ?lifecycle.Activation) !void {
        const replay_start = trace.stamp(owner.io);
        const recovering = self.phase == .replay;
        const started = if (recovering) now(owner.io) else 0;
        defer {
            if (recovering) self.replay_ns += now(owner.io) - started;
            trace.record(owner.io, "host_committed_replay", replay_start, through - self.cursor);
        }
        var delivery: Delivery = .{
            .host = self,
            .owner = owner,
            .seen = self.replay.shard.authoritativeBarrier(),
            .through = through,
            .suppress = suppress,
            .activation = activation,
        };
        if (self.history == null and (self.phase == .replay or self.phase == .catch_up))
            self.history = try owner.openCommittedReplay(self.pipe.allocator, delivery.seen, through);
        if (self.history) |*history| {
            while (true) {
                if (self.reader == null) self.reader = try history.next(owner.io) orelse break;
                if (try delivery.read(&self.reader.?)) {
                    if (delivery.seen == history.through) self.releaseHistory(owner.io);
                    return;
                }
                self.reader = null;
            }
            return error.StrategyHostSequenceGap;
        }
        owner.replayCommittedSegmentsAfter(delivery.seen, std.math.maxInt(usize), .{
            .ptr = &delivery,
            .consume_fn = Delivery.segment,
        }) catch |err| switch (err) {
            error.HostBatchPrepared => return,
            else => return err,
        };
        return error.StrategyHostSequenceGap;
    }

    fn consume(self: *Host, owner: *Owner) !void {
        const publication = self.publication;
        const io = owner.io;
        const received_ns = now(io);
        trace.record(io, "host_pipe_ack", publication.trace_start, self.pipe.output_count);
        const shard = try owner.source();
        const caught_up = publication.sequence == shard.authoritativeBarrier();
        if (self.phase == .activation) {
            try owner.activateHostGateway(&self.gateway);
            self.activation_ack = publication.sequence;
            self.phase = .active;
            std.debug.print("strategy_host_activation: generation={d} committed={d} ack={d} outputs_before_ack=0 ready_ns={d}\n", .{
                self.session.generation, publication.sequence, publication.sequence, received_ns - self.started_ns,
            });
        }

        var outputs: [output_limit]trading.CorePayload = undefined;
        var output_count: usize = 0;
        for (self.pipe.outputs[0..self.pipe.output_count]) |*output| {
            const frame = output.bytes[0..output.len];
            const payload: ?trading.CorePayload = if (bridge.Gateway.isOrderQuery(frame)) blk: {
                if (!publication.cycle_event or !self.order_queries_declared) return error.InvalidOrderQuerySource;
                const reference = self.gateway.authorizeCycleOrderReference(frame, received_ns) catch |err| switch (err) {
                    error.Stale => break :blk null,
                    else => return err,
                };
                // Bind the query to the delivered view. takeOrderQuery rechecks
                // that the same order is still queryable in the current Writer.
                try self.queueQuery(&self.replay.shard, reference.request);
                break :blk null;
            } else if (bridge.Gateway.isOrderCancel(frame)) blk: {
                if (publication.suppress or !publication.cycle_event or !self.order_cancels_declared) return error.InvalidOrderCancelSource;
                if (!caught_up) break :blk null;
                const reference = self.gateway.authorizeCycleOrderReference(frame, received_ns) catch |err| switch (err) {
                    error.Stale => break :blk null,
                    else => return err,
                };
                break :blk try cancelPayload(shard, reference.request, frame);
            } else blk: {
                if (publication.suppress) return error.PrematureTradingOutput;
                var decision = self.gateway.ingest(frame, received_ns);
                if (!caught_up and decision == .accepted_group)
                    decision.accepted_group.rejection = .invalid_cursor;
                if (!caught_up and decision == .accepted) {
                    const intent = decision.accepted;
                    decision = .{ .rejected = .{
                        .reason = .invalid_cursor,
                        .strategy_identity = intent.strategy_identity,
                        .intent_sequence = intent.intent_sequence,
                    } };
                }
                break :blk try self.writerPayload(shard, decision);
            };
            if (payload) |candidate| {
                outputs[output_count] = candidate;
                output_count += 1;
            }
        }
        if (output_count != 0) trace.record(io, "python_decision", publication.trace_start, output_count);
        self.cursor = publication.sequence;
        for (outputs[0..output_count]) |payload| {
            const shard_before = try owner.source();
            const seq = try std.math.add(u64, shard_before.authoritativeBarrier(), 1);
            const utc: u64 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
            var input: trading.CoreEvent = .{
                .identity = seq,
                .source_time = utc,
                .receive_time = utc,
                .monotonic_time = @intCast(received_ns),
                .wall_time = utc,
                .time_presence = .{ .source = true, .receive = true, .monotonic = true, .wall = true },
                .payload = payload,
            };
            _ = owner.apply(.{ .core = input }) catch |err| {
                if (err != error.AdmissionCapacity or payload != .external_intent_group or
                    payload.external_intent_group.isCycleCancel() or
                    @import("../model/shadow_stream.zig").decisionRun(shard_before.decision_stream_identity) == null) return err;
                try owner.checkpoint();
                input.identity = (try owner.source()).authoritativeBarrier() + 1;
                input.payload.external_intent_group.rejection = .invalid_cursor;
                _ = try owner.apply(.{ .core = input });
                continue;
            };
        }
    }

    fn writerPayload(self: *const Host, shard: *const trading.TradingShard, decision: bridge.Decision) !trading.CorePayload {
        // The joint Writer consumes single-member reductions via the
        // versioned group envelope. Legacy singles cannot enter admission.
        if (shard.decision_domain_identity != 0 and decision == .accepted) {
            const intent = decision.accepted;
            return .{ .strategy_intent_rejected = .{
                .reason = .unknown_schema,
                .strategy_identity = intent.strategy_identity,
                .intent_sequence = intent.intent_sequence,
            } };
        }
        if (decision == .accepted_group) {
            const identity = self.gateway.config.authorization.strategy_identity;
            const group = try bridge.decodeIntentGroup(decision.accepted_group.frame());
            if (group.maker_route != null and (!self.maker_intents_declared or !self.opening_fees_configured))
                return error.UndeclaredMakerIntent;
            if (!self.opening_fees_configured and (shard.pairTradingScopeBound(identity) or shard.pair_authorizations.hasHistory(identity))) {
                if (!group.members[0].portfolio_reduce_only) return .{ .strategy_intent_rejected = .{
                    .reason = .unauthorized,
                    .strategy_identity = identity,
                    .intent_sequence = group.members[0].intent_sequence,
                } };
            }
        }
        return decision.corePayload();
    }
};

fn declares(kinds: []const []const u8, name: []const u8) bool {
    for (kinds) |kind| if (std.mem.eql(u8, kind, name)) return true;
    return false;
}

fn encodeFeeScopes(gpa: std.mem.Allocator, shard: *const trading.TradingShard, binding: @FieldType(Request, "binding")) ![]const u8 {
    const Scope = struct { venue: u64, account: u128, instrument: u128, product: []const u8 };
    var scopes: [256]Scope = undefined;
    if (binding.scopes.len == 0 or binding.scopes.len > scopes.len) return error.InvalidStrategyFeeScopes;
    for (binding.scopes, scopes[0..binding.scopes.len]) |scope, *result| {
        const account = try parseIdentity(scope.exchange_account);
        const instrument = try parseIdentity(scope.instrument);
        const entry = shard.pairInstrument(account, instrument) orelse return error.InvalidStrategyFeeScopes;
        if (shard.deployment.owner(account, instrument) != shard.decision_domain_identity)
            return error.InvalidStrategyFeeScopes;
        result.* = .{ .venue = entry.venue, .account = account, .instrument = instrument, .product = switch (entry.product) {
            .spot => "spot",
            .isolated_linear => "linear",
        } };
    }
    return std.json.Stringify.valueAlloc(gpa, scopes[0..binding.scopes.len], .{});
}

const Delivery = struct {
    host: *Host,
    owner: *Owner,
    seen: u64,
    through: u64,
    suppress: bool,
    activation: ?lifecycle.Activation,

    fn segment(context: *anyopaque, bytes: []const u8) !void {
        const self: *Delivery = @ptrCast(@alignCast(context));
        var reader = try journal.Reader.init(bytes);
        if (try self.read(&reader)) return error.HostBatchPrepared;
    }

    fn read(self: *Delivery, reader: *journal.Reader) !bool {
        const replay = self.host.replay;
        const committed = try self.owner.source();
        while (true) {
            const record = switch (try reader.next()) {
                .end => return false,
                .record => |record| record,
            };
            if (record.sequence <= self.seen) continue;
            if (record.sequence > self.through) return false;
            if (record.sequence != self.seen + 1) return error.StrategyHostSequenceGap;
            const previous = self.seen;
            if (record.flags & 0xff != journal.input_flag) return error.OrphanDerivedFact;
            const input = try trading.decodeStableInput(record);
            const instrument = bookInstrument(input);
            const previous_book = if (instrument) |identity| replay.shard.canonical_market.get(identity) else null;
            const had_depth = if (previous_book) |book| book.depthAvailable() else false;
            // A single fact at the current cutoff is already available directly
            // from the Writer. Earlier cutoffs use its semantic replay path.
            if (record.sequence == committed.authoritativeBarrier()) {
                @memcpy(std.mem.asBytes(&replay.shard), std.mem.asBytes(committed));
            } else if (try trading.replayFactGroup(reader, &replay.shard, &replay.candidate, record, input) != null) {
                return error.StrategyHostSequenceGap;
            }
            const sequence = replay.shard.authoritativeBarrier();
            if (sequence > self.through) return error.StrategyHostSequenceGap;
            self.seen = sequence;
            if (sequence <= self.host.cursor) continue;
            var payload: [event_capacity]u8 = undefined;
            var event = try self.project(record, input, instrument, had_depth, sequence, &payload);
            // Cycle views describe the current cutoff, including all decisions
            // committed from the previous ACK. Book observations keep every cutoff.
            const shadow = @import("../model/shadow_stream.zig").decisionRun(replay.shard.decision_stream_identity) != null;
            if (event == null and sequence == self.through and (!self.suppress or self.activation != null or shadow) and
                self.subscribed(.cycle_projection))
            {
                if (try cycles.encode(&replay.shard, self.host.gateway.config.authorization.strategy_identity, self.activation != null, payload[0 .. payload.len - 192])) |projection_bytes| {
                    event = .{
                        .event_type = .cycle_projection,
                        .shard_sequence = sequence,
                        .time_presence = 0x10,
                        .source_time_ns = 0,
                        .receive_time_ns = 0,
                        .monotonic_time_ns = 0,
                        .wall_time_utc_ns = @intCast(std.Io.Clock.real.now(self.owner.io).nanoseconds),
                        .payload = projection_bytes,
                    };
                }
            }
            var funds_storage: [funds.capacity]u8 = undefined;
            if (!self.suppress and self.host.opening_fees_configured and (!shadow or sequence == self.through)) {
                if (event) |*item| {
                    const strategy = self.host.gateway.config.authorization.strategy_identity;
                    if (replay.shard.pairTradingScopeBound(strategy) or replay.shard.pair_authorizations.hasHistory(strategy)) {
                        item.route_funds = try funds.encode(&replay.shard, strategy, sequence, self.host.opening_receipts, &funds_storage);
                    }
                }
            }
            const events: []const bridge.EventEnvelope = if (event) |item| &.{item} else &.{};
            try self.send(@max(previous, self.host.cursor) + 1, sequence, events);
            return true;
        }
    }

    const bookInstrument = @import("../strategy/native_instance.zig").bookInstrument;

    fn project(self: *Delivery, record: journal.Record, input: trading.CanonicalEvent, instrument: ?u128, had_depth: bool, sequence: u64, payload: []u8) !?bridge.EventEnvelope {
        if (input == .venue and input.venue.event == .market_trade and self.subscribed(.market_trade))
            return try bridge.marketTradeInput(input.venue, sequence, payload);

        const projection = &self.host.replay.shard.canonical_market;
        const identity = instrument orelse return null;
        const book = projection.get(identity) orelse return null;
        const depth_subscribed = self.subscribed(.depth_snapshot);
        const health_subscribed = self.subscribed(.book_health);
        if (!depth_subscribed and !health_subscribed) return null;

        const book_updated = input == .venue and (input.venue.event == .l2_book_snapshot or input.venue.event == .l2_book_delta);
        const monotonic = std.math.cast(i64, record.monotonic_time) orelse return error.InvalidMarketTime;
        const wall = std.math.cast(i64, record.wall_time) orelse return error.InvalidMarketTime;
        if (book_updated and book.depthAvailable() and depth_subscribed) {
            const stream = self.host.replay.shard.decision_stream_identity;
            // Live shadow evaluation uses the original receive monotonic clock.
            // The canonical book and its UTC capture evidence stay in the Writer.
            const receive_monotonic = if (@import("../model/shadow_stream.zig").decisionRun(stream) != null)
                input.venue.envelope.times.monotonic_ns
            else
                null;
            return try bridge.depthSnapshotInputAt(projection, identity, sequence, payload, monotonic, wall, receive_monotonic);
        }
        if (health_subscribed)
            return bridge.bookHealthInput(book, sequence, payload, monotonic, wall);
        if (had_depth and !book.depthAvailable())
            return error.StrategyHostBookHealthSubscriptionRequired;
        return null;
    }

    fn subscribed(self: *const Delivery, event_type: bridge.EventType) bool {
        const mask = bridge.Subscription.of(self.host.gateway.config.authorization.strategy_identity, &.{event_type}).event_mask;
        return self.host.gateway.subscription_mask & mask != 0;
    }

    fn send(self: *Delivery, first: u64, sequence: u64, events: []const bridge.EventEnvelope) !void {
        const host = self.host;
        const io = self.owner.io;
        const timestamp = now(io);
        const batch = try host.gateway.encodeBatch(&host.pipe.input, host.next_batch, first, sequence, timestamp, events);
        const cycle_event = events.len == 1 and events[0].event_type == .cycle_projection;
        host.publication = .{
            .sequence = sequence,
            .trace_start = trace.stamp(io),
            .cycle_event = cycle_event,
            .suppress = self.suppress,
        };
        try host.gateway.recordPublished(host.next_batch, sequence, timestamp);
        // Each ACK owns outputs from exactly this publication.
        host.gateway.retainLatestPublication();
        try host.pipe.submit(io, .{ .input = .{
            .len = batch.len,
            .sent_ns = timestamp,
            .max_outputs = if (self.suppress and !cycle_event) 0 else output_limit,
            .activation = self.activation,
        } });
        host.next_batch += 1;
        host.delivered_events += events.len;
    }
};

// One bounded exchange at a time. The worker receives only owned wire bytes
// and lifecycle data. The Writer keeps the Gateway and committed replay state.
const Pipe = struct {
    process: lifecycle.ManagedHost,
    allocator: std.mem.Allocator,
    job: ?std.Io.Future(anyerror!void) = null,
    finished: std.atomic.Value(bool) = .init(false),
    retired: bool = false,
    input: [input_capacity]u8 = undefined,
    outputs: [output_limit]Output = undefined,
    output_count: usize = 0,
    saved_next_intent: ?u64 = null,

    const Output = struct { bytes: [1024]u8, len: usize };
    const Work = union(enum) {
        begin: struct { checkpoint: []const u8, cursor: u64, barrier: u64 },
        verify: struct { metadata: checkpoints.Metadata, barrier: u64 },
        save: struct {
            publication: checkpoint_file.Publication,
            snapshot: []const u8,
            boundary: [32]u8,
            expected: checkpoints.Metadata,
        },
        input: struct { len: usize, sent_ns: i64, max_outputs: u64, activation: ?lifecycle.Activation },
        stop,
    };

    fn submit(self: *Pipe, io: std.Io, work: Work) !void {
        self.finished.store(false, .release);
        self.job = try io.concurrent(run, .{ self, io, work });
    }

    fn finish(self: *Pipe, io: std.Io) !void {
        const result = self.job.?.await(io);
        self.job = null;
        return result;
    }

    fn retire(self: *Pipe, io: std.Io) void {
        if (self.retired) return;
        self.retired = true;
        self.submit(io, .stop) catch |err|
            std.log.warn("strategy_host_stop: {s}", .{@errorName(err)});
    }

    fn run(self: *Pipe, io: std.Io, work: Work) anyerror!void {
        defer self.finished.store(true, .release);
        switch (work) {
            .begin => |begin| {
                try self.process.sendPlan(io);
                if (try self.process.receive(io, now(io)) != .accepted) return error.StrategyHostHandshake;
                const storage = try self.allocator.alloc(u8, begin.checkpoint.len + 128);
                defer self.allocator.free(storage);
                try self.process.beginRecovery(io, begin.barrier, begin.checkpoint, storage);
                self.process.last_input_cursor = begin.cursor;
                _ = try self.process.receiveBatchAck(io, now(io), 0);
            },
            .verify => |verify| {
                if (try self.process.receive(io, now(io)) != .accepted) return error.StrategyHostRecovery;
                const recovered = self.process.supervisor.last_recovered orelse return error.StrategyHostRecovery;
                var expected = verify.metadata;
                if (recovered.cursor != verify.barrier or recovered.strategy_identity != expected.strategy_instance or
                    recovered.config_version != expected.strategy_config_version or recovered.state_schema_identity != expected.state_schema or
                    recovered.state_schema_version != expected.state_schema_version or recovered.next_intent_sequence < expected.next_intent_sequence)
                    return error.StrategyHostRecoveryMismatch;
                expected.strategy_cursor = recovered.cursor;
                expected.next_intent_sequence = recovered.next_intent_sequence;
                const storage = try self.allocator.alloc(u8, checkpoint_limit + 128);
                defer self.allocator.free(storage);
                try self.process.requestCheckpoint(io, 1, expected);
                const content = try self.process.receiveCheckpoint(io, storage);
                const verified = try checkpoints.decodePayloadCheckpoint(content, expected);
                if (!std.mem.eql(u8, &verified.state_digest, &recovered.state_digest)) return error.StrategyHostRecoveryMismatch;
            },
            .save => |save| {
                const identity = try std.math.add(u64, self.process.last_checkpoint_request, 1);
                const storage = try self.allocator.alloc(u8, checkpoint_limit + 128);
                defer self.allocator.free(storage);
                try self.process.requestCurrentCheckpoint(io, identity, save.expected);
                const content = try self.process.receiveCheckpoint(io, storage);
                self.saved_next_intent = null;
                save.publication.publish(io, self.allocator, content, save.snapshot, save.boundary) catch |err| {
                    std.log.warn("strategy_host_checkpoint_publish: cursor={d} error={s}", .{ save.expected.strategy_cursor, @errorName(err) });
                    return;
                };
                self.saved_next_intent = std.mem.readInt(u64, content[104..112], .little);
                std.debug.print("strategy_host_checkpoint: cursor={d} slot={d} next_intent={d}\n", .{
                    save.expected.strategy_cursor, save.publication.slot, self.saved_next_intent.?,
                });
            },
            .input => |input| {
                if (input.activation) |activation| try self.process.activate(io, activation);
                try self.process.sendInput(io, self.input[0..input.len], input.sent_ns);
                const outputs = try self.process.receiveBatchAck(io, now(io), input.max_outputs);
                for (self.outputs[0..@intCast(outputs)]) |*output| {
                    var storage: [1024]u8 = undefined;
                    const frame = try self.process.receiveOutput(io, now(io), &storage);
                    @memcpy(output.bytes[0..frame.len], frame);
                    output.len = frame.len;
                }
                self.output_count = @intCast(outputs);
            },
            .stop => self.process.deinit(io),
        }
    }
};

fn revoke(owner: *Owner, auth: bridge.Authorization, session: @FieldType(bridge.Config, "session"), reason: HostRevocationReason) !void {
    const shard = try owner.source();
    const current = shard.strategyAuthority(auth.strategy_identity);
    if (current.host_activation_identity == 0 or current.host_activation_identity != auth.activation_identity or
        !std.meta.eql(current.host_activation_session, session)) return;
    const seq = try std.math.add(u64, shard.authoritativeBarrier(), 1);
    _ = try owner.apply(.{ .core = .{
        .identity = seq,
        .monotonic_time = @intCast(now(owner.io)),
        .time_presence = .{ .monotonic = true },
        .payload = .{ .host_activation_revoked = .{
            .strategy_identity = auth.strategy_identity,
            .activation_identity = auth.activation_identity,
            .reason = reason,
            .session = if (reason == .fault) session else null,
        } },
    } });
}

fn readBounded(init: std.process.Init, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(limit));
}

fn parseIdentity(value: []const u8) !u128 {
    if (value.len != 32) return error.InvalidStrategyHostIdentity;
    const identity = try std.fmt.parseInt(u128, value, 16);
    if (identity == 0) return error.InvalidStrategyHostIdentity;
    return identity;
}

fn parseDigest(value: []const u8) ![32]u8 {
    if (value.len != 64) return error.InvalidStrategyHostDigest;
    var bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, value);
    return bytes;
}

fn now(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}
