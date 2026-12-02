//! Formal engine delivery of committed Writer records to a locally provisioned StrategyHost.
const std = @import("std");
const trace = @import("hot_path_trace.zig");
const lifecycle = @import("../strategy/strategy_host_lifecycle.zig");
const bridge = @import("../strategy/strategy_host_gateway.zig");
const checkpoints = @import("../strategy/strategy_host_recovery.zig");
const journal = @import("../persistence/journal.zig");
const trading = @import("../trading/trading_shard.zig");
const Owner = @import("demo/demo_authority.zig").Owner;
const cycles = @import("production_cycle_projection.zig");
const funds = @import("production_route_funds.zig");
const execution = @import("../execution/execution_gateway.zig");

const checkpoint_limit = 8 * 1024 * 1024 + 192;
const event_capacity = 16 * 1024;
const input_capacity = event_capacity + funds.capacity;
const output_limit = 16;

pub const Config = struct {
    python: []const u8,
    script: []const u8,
    request: []const u8,
    checkpoint: []const u8,
    checkpoint_sha256: []const u8,
    manual_fees: ?[]const u8 = null,
};

const Request = struct {
    binding: struct {
        strategy_identity: []const u8,
        definition_identity: []const u8,
        decision_domain: []const u8,
        portfolio_identity: []const u8,
        config_version: u64,
        scopes: []const struct { exchange_account: []const u8, instrument: []const u8 } = &.{},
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

pub const Host = struct {
    process: lifecycle.ManagedHost,
    gateway: bridge.Gateway,
    replay: *Replay,
    cursor: u64,
    delivered_events: u64 = 0,
    activation_ack: ?u64 = null,
    opening_fees_configured: bool = false,
    opening_receipts: bool = false,
    order_queries_declared: bool = false,
    order_cancels_declared: bool = false,
    maker_intents_declared: bool = false,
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
        for ([_][]const u8{ config.python, config.script, config.request, config.checkpoint }) |path|
            if (!std.fs.path.isAbsolute(path)) return error.InvalidStrategyHostPath;
        const request_bytes = try readBounded(init, config.request, 1024 * 1024);
        defer init.gpa.free(request_bytes);
        const parsed = try std.json.parseFromSlice(Request, init.gpa, request_bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const request = parsed.value;
        if (request.manifest.limits.max_output_frames_per_event > output_limit or
            (config.manual_fees != null and request.manifest.limits.max_output_frames_per_event != 1 and
                !declares(request.manifest.output_kinds, "maker_intent")))
            return error.InvalidFormalHostOutputCapacity;
        const checkpoint = try readBounded(init, config.checkpoint, checkpoint_limit);
        defer init.gpa.free(checkpoint);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(checkpoint, &digest, .{});
        if (!std.mem.eql(u8, &digest, &try parseDigest(config.checkpoint_sha256)) or !request.recover or checkpoint.len < 192)
            return error.InvalidStrategyHostCheckpoint;
        var plan = lifecycle.developmentPlan(0, generation, request.manifest.compatibility.python_abi);
        const metadata: checkpoints.Metadata = .{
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
        plan.compatibility.strategy_manifest = try parseDigest(request.strategy_manifest);
        plan.compatibility.checkpoint_manifest = try parseDigest(request.checkpoint_manifest);
        plan.input_capacity = input_capacity;
        const activation_identity = if (authority.host_activation_seen)
            try shard.nextHostActivationIdentityForStrategy(metadata.strategy_instance)
        else
            authority.strategy_activation_identity;
        const activation: bridge.Authorization = .{
            .strategy_identity = metadata.strategy_instance,
            .config_version = metadata.strategy_config_version,
            .activation_identity = activation_identity,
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
        host.* = .{
            .replay = replay,
            .process = try lifecycle.ManagedHost.start(init, config.python, config.script, plan, "candidate", args[0..if (fee_scopes == null) @as(usize, 4) else 7]),
            .gateway = gateway,
            .cursor = metadata.strategy_cursor,
            .opening_fees_configured = fee_scopes != null,
            .opening_receipts = request.manifest.opening_receipts,
            .order_queries_declared = declares(request.manifest.output_kinds, "order_query"),
            .order_cancels_declared = declares(request.manifest.output_kinds, "order_cancel"),
            .maker_intents_declared = declares(request.manifest.output_kinds, "maker_intent"),
        };
        errdefer host.process.deinit(init.io);
        try host.process.sendPlan(init.io);
        if (try host.process.receive(init.io, now(init.io)) != .accepted) return error.StrategyHostHandshake;
        const storage = try init.gpa.alloc(u8, checkpoint_limit + 128);
        defer init.gpa.free(storage);
        try host.process.beginRecovery(init.io, recovery_barrier, checkpoint, storage);
        host.process.last_input_cursor = metadata.strategy_cursor;
        _ = try host.process.receiveBatchAck(init.io, now(init.io), 0);
        // Recover the Writer view at each historical transaction cutoff.
        try host.deliver(owner, 0, recovery_barrier, true);
        if (try host.process.receive(init.io, now(init.io)) != .accepted) return error.StrategyHostRecovery;
        const recovered = host.process.supervisor.last_recovered orelse return error.StrategyHostRecovery;
        if (recovered.cursor != recovery_barrier or recovered.strategy_identity != metadata.strategy_instance or
            recovered.config_version != metadata.strategy_config_version or recovered.state_schema_identity != metadata.state_schema or
            recovered.state_schema_version != metadata.state_schema_version or recovered.next_intent_sequence < metadata.next_intent_sequence)
            return error.StrategyHostRecoveryMismatch;
        var expected = metadata;
        expected.strategy_cursor = recovered.cursor;
        expected.next_intent_sequence = recovered.next_intent_sequence;
        try host.process.requestCheckpoint(init.io, 1, expected);
        const content = try host.process.receiveCheckpoint(init.io, storage);
        const verified = try checkpoints.decodePayloadCheckpoint(content, expected);
        if (!std.mem.eql(u8, &verified.state_digest, &recovered.state_digest)) return error.StrategyHostRecoveryMismatch;
        std.debug.print("strategy_host_recovery: generation={d} checkpoint={d} replay_through={d} subscribed_events={d} next_intent={d}\n", .{
            generation, metadata.strategy_cursor, recovery_barrier, host.delivered_events, recovered.next_intent_sequence,
        });

        const core_digest = (try owner.source()).canonicalStateDigest();
        _ = try owner.apply(.{ .core = .{
            .identity = activation.activation_barrier,
            .payload = .{ .host_activated = .{
                .strategy_identity = activation.strategy_identity,
                .config_version = activation.config_version,
                .activation_identity = activation.activation_identity,
                .session = plan.session,
                .activation_barrier = activation.activation_barrier,
                .state_digest = core_digest,
            } },
        } });
        errdefer revoke(owner, activation) catch |err| std.log.err("strategy_host_revoke: {s}", .{@errorName(err)});
        const applied = try (try owner.source()).appliedHostActivationForStrategy(&owner.decision_journal, activation.strategy_identity);
        if (applied.fact_sequence != activation.activation_barrier or !std.meta.eql(applied.authorization, activation) or
            !std.meta.eql(applied.session, plan.session)) return error.StrategyHostActivationMismatch;
        try host.process.activate(init.io, .{
            .strategy_identity = activation.strategy_identity,
            .activation_identity = activation.activation_identity,
            .barrier = applied.fact_sequence,
            .state_digest = applied.state_digest,
        });
        // The activation cutoff may carry read-only queries for recovered
        // orders. Trading output remains forbidden until after its ACK.
        try host.deliver(owner, recovery_barrier, applied.fact_sequence, true);
        host.activation_ack = applied.fact_sequence;
        std.debug.print("strategy_host_activation: generation={d} committed={d} ack={d} outputs_before_ack=0\n", .{
            generation, applied.fact_sequence, host.activation_ack.?,
        });
        try host.pump(owner);
        return host;
    }

    pub fn pump(self: *Host, owner: *Owner) !void {
        if (self.activation_ack == null) return error.StrategyHostActivationMissing;
        errdefer {
            self.activation_ack = null;
            self.gateway.beginRecovery();
            revoke(owner, self.gateway.config.authorization) catch |err|
                std.log.err("strategy_host_revoke: {s}", .{@errorName(err)});
        }
        while (self.cursor < (try owner.source()).authoritativeBarrier()) {
            try self.deliver(owner, self.cursor, (try owner.source()).authoritativeBarrier(), false);
        }
    }

    pub fn readyStrategy(self: *const Host, owner: *const Owner) !?u128 {
        const acknowledged = self.activation_ack orelse return null;
        const authorization = self.gateway.config.authorization;
        const shard = try owner.source();
        const current = shard.strategyAuthority(authorization.strategy_identity);
        if (current.host_activation_fact_sequence != acknowledged or
            current.host_activation_identity != authorization.activation_identity or
            !std.meta.eql(current.host_activation_session, self.process.supervisor.plan.session)) return null;
        return authorization.strategy_identity;
    }

    pub fn close(self: *Host, init: std.process.Init) void {
        self.process.deinit(init.io);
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

    fn deliver(self: *Host, owner: *Owner, after: u64, through: u64, suppress: bool) !void {
        if (after == through) return;
        var delivery: Delivery = .{ .host = self, .owner = owner, .io = owner.io, .seen = after, .through = through, .suppress = suppress };
        while (delivery.seen < through) {
            owner.store.replaySegmentsAfter(owner.io, owner.stream, delivery.seen, std.math.maxInt(usize), .{
                .ptr = &delivery,
                .consume_fn = Delivery.segment,
            }) catch |err| switch (err) {
                error.HostOutputPending => {
                    // Writing the decision may perform store reads of its own.
                    // Leave the replay consumer before mutating Writer state.
                    for (delivery.outputs[0..delivery.output_count]) |payload| {
                        const shard = try owner.source();
                        const seq = try std.math.add(u64, shard.authoritativeBarrier(), 1);
                        const utc: u64 = @intCast(std.Io.Clock.real.now(owner.io).nanoseconds);
                        _ = try owner.apply(.{ .core = .{
                            .identity = seq,
                            .source_time = utc,
                            .receive_time = utc,
                            .monotonic_time = @intCast(now(owner.io)),
                            .wall_time = utc,
                            .time_presence = .{ .source = true, .receive = true, .monotonic = true, .wall = true },
                            .payload = payload,
                        } });
                    }
                    delivery.output_count = 0;
                    continue;
                },
                else => return err,
            };
            break;
        }
        if (delivery.seen != through or self.cursor != through) return error.StrategyHostSequenceGap;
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
    io: std.Io,
    seen: u64,
    through: u64,
    suppress: bool,
    outputs: [output_limit]trading.CorePayload = undefined,
    output_count: usize = 0,

    fn segment(context: *anyopaque, bytes: []const u8) !void {
        const self: *Delivery = @ptrCast(@alignCast(context));
        var reader = try journal.Reader.init(bytes);
        const replay = self.host.replay;
        const committed = try self.owner.source();
        while (true) {
            const record = switch (try reader.next()) {
                .end => return,
                .record => |record| record,
            };
            if (record.sequence <= self.seen) continue;
            if (record.sequence > self.through) return;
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
            } else if (try trading.replayFactGroup(&reader, &replay.shard, &replay.candidate, record, input) != null) {
                return error.StrategyHostSequenceGap;
            }
            const sequence = replay.shard.authoritativeBarrier();
            if (sequence > self.through) return error.StrategyHostSequenceGap;
            self.seen = sequence;
            if (sequence <= self.host.cursor) continue;
            var payload: [event_capacity]u8 = undefined;
            var event = try self.project(record, input, instrument, had_depth, sequence, &payload);
            // The read view belongs only to the current committed cutoff.
            // Historical replay must never receive the latest order state.
            const activation_cutoff = self.suppress and
                sequence == self.host.gateway.config.authorization.activation_barrier;
            if (event == null and (!self.suppress or activation_cutoff) and sequence == self.through and self.subscribed(.cycle_projection)) {
                const shard = try self.owner.source();
                if (sequence == shard.authoritativeBarrier()) {
                    if (try cycles.encode(shard, self.host.gateway.config.authorization.strategy_identity, activation_cutoff, payload[0 .. payload.len - 192])) |projection_bytes| {
                        event = .{
                            .event_type = .cycle_projection,
                            .shard_sequence = sequence,
                            .time_presence = 0x10,
                            .source_time_ns = 0,
                            .receive_time_ns = 0,
                            .monotonic_time_ns = 0,
                            .wall_time_utc_ns = @intCast(std.Io.Clock.real.now(self.io).nanoseconds),
                            .payload = projection_bytes,
                        };
                    }
                }
            }
            var funds_storage: [funds.capacity]u8 = undefined;
            if (!self.suppress and self.host.opening_fees_configured) {
                if (event) |*item| {
                    const shard = try self.owner.source();
                    const strategy = self.host.gateway.config.authorization.strategy_identity;
                    if (shard.pairTradingScopeBound(strategy) or shard.pair_authorizations.hasHistory(strategy)) {
                        item.route_funds = try funds.encode(shard, strategy, sequence, self.host.opening_receipts, &funds_storage);
                    }
                }
            }
            const events: []const bridge.EventEnvelope = if (event) |item| &.{item} else &.{};
            try self.send(@max(previous, self.host.cursor) + 1, sequence, events);
            if (self.output_count != 0) return error.HostOutputPending;
        }
    }

    fn bookInstrument(input: trading.CanonicalEvent) ?u128 {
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
        if (book_updated and book.depthAvailable() and depth_subscribed)
            return try bridge.depthSnapshotInput(projection, identity, sequence, payload, monotonic, wall);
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
        var bytes: [input_capacity]u8 = undefined;
        const timestamp = now(self.io);
        const batch = try self.host.gateway.encodeBatch(&bytes, self.host.process.next_input_batch, first, sequence, timestamp, events);
        const publish = trace.stamp(self.io);
        try self.host.process.sendInput(self.io, batch, timestamp);
        try self.host.gateway.recordPublished(self.host.process.next_input_batch - 1, sequence, timestamp);
        const cycle_event = events.len == 1 and events[0].event_type == .cycle_projection;
        const outputs = try self.host.process.receiveBatchAck(self.io, now(self.io), if (self.suppress and !cycle_event) 0 else output_limit);
        trace.record(self.io, "host_pipe_ack", publish, outputs);
        if (self.suppress and sequence == self.host.gateway.config.authorization.activation_barrier)
            try self.host.gateway.activate(&self.owner.shard, &self.owner.decision_journal);
        self.output_count = 0;
        for (0..outputs) |_| {
            var storage: [1024]u8 = undefined;
            const frame = try self.host.process.receiveOutput(self.io, now(self.io), &storage);
            if (bridge.Gateway.isOrderQuery(frame)) {
                if (!cycle_event or !self.host.order_queries_declared) return error.InvalidOrderQuerySource;
                const request = (try self.host.gateway.authorizeCycleOrderReference(frame, now(self.io))).request;
                try self.host.queueQuery(try self.owner.source(), request);
            } else if (bridge.Gateway.isOrderCancel(frame)) {
                if (self.suppress or !cycle_event or !self.host.order_cancels_declared) return error.InvalidOrderCancelSource;
                const request = (try self.host.gateway.authorizeCycleOrderReference(frame, now(self.io))).request;
                self.outputs[self.output_count] = (try Host.cancelPayload(try self.owner.source(), request, frame)) orelse continue;
                self.output_count += 1;
            } else {
                if (self.suppress) return error.PrematureTradingOutput;
                const decision = self.host.gateway.ingest(frame, now(self.io));
                self.outputs[self.output_count] = try self.host.writerPayload(try self.owner.source(), decision);
                self.output_count += 1;
            }
        }
        if (self.output_count != 0)
            trace.record(self.io, "python_decision", publish, self.output_count);
        self.host.gateway.retainLatestPublication();
        self.host.delivered_events += events.len;
        self.host.cursor = sequence;
    }
};

fn revoke(owner: *Owner, auth: bridge.Authorization) !void {
    const shard = try owner.source();
    if (shard.strategyAuthority(auth.strategy_identity).host_activation_identity != auth.activation_identity) return;
    const seq = try std.math.add(u64, shard.authoritativeBarrier(), 1);
    _ = try owner.apply(.{ .core = .{ .identity = seq, .payload = .{ .host_activation_revoked = .{
        .strategy_identity = auth.strategy_identity,
        .activation_identity = auth.activation_identity,
        .reason = .control,
    } } } });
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
