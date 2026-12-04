//! Node-owned package admission. The embedding single Writer commits every
//! fact through its existing durable owner; package IPC never owns this state.
const std = @import("std");
const trading = @import("../trading/trading_shard.zig");
const gateway = @import("strategy_host_gateway.zig");
const ipc = @import("strategy_host_ipc.zig");
const channel = @import("../runtime/control_channel.zig");
const cutover = @import("../runtime/recovery_cutover.zig");
const Owner = @import("../runtime/decision_writer.zig").Owner;
const native = @import("native_instance.zig");
const pair_authorization = @import("../trading/pair_trading_authorization.zig");

pub const PairListEntry = struct {
    identity: [32]u8,
    direction: i8,
    mode: pair_authorization.Mode,
    legs: [2]struct {
        venue: u64,
        environment: @FieldType(pair_authorization.Leg, "environment"),
        account: [32]u8,
        instrument: [32]u8,
    },
};

/// The node supplies these bindings from its sealed deployment, never from Web input.
pub const AuthoritySet = struct {
    members: []*Authority,

    pub fn request(self: AuthoritySet, gpa: std.mem.Allocator, bytes: []const u8, key: *const [32]u8, io: std.Io) ![]u8 {
        if (self.members.len == 0 or self.members.len > 16) return error.InvalidAuthorityPlacement;
        for (self.members, 0..) |member, index| {
            for (self.members[0..index]) |previous| {
                if (member.strategy == previous.strategy) return error.InvalidAuthorityPlacement;
            }
        }
        const parsed = try std.json.parseFromSlice(Authority.Request, gpa, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const identity = try nativeIdentity(parsed.value.strategy_identity);
        for (self.members) |member| {
            if (member.strategy != identity and member.native_candidate_strategy != identity) continue;
            const result = try member.request(gpa, bytes, key, io);
            const beginning = std.mem.eql(u8, parsed.value.operation, "begin_config") or std.mem.eql(u8, parsed.value.operation, "begin_successor");
            if (beginning) {
                defer gpa.free(result);
                for (self.members) |peer| {
                    if (peer != member and peer.shard == member.shard) try peer.revokeFor(.control);
                }
                const evidence = parsed.value.evidence orelse return error.ReadyEvidenceRequired;
                return member.configBatch(gpa, evidence.host_generation, evidence.next_input_batch, evidence.cursor, io);
            }
            return result;
        }
        // The existing successor validator owns new native candidates.
        if (self.members.len == 1) return self.members[0].request(gpa, bytes, key, io);
        return error.StrategyIdentityMismatch;
    }

    fn nativeIdentity(value: []const u8) !u128 {
        if (value.len != 32) return error.StrategyIdentityMismatch;
        const identity = try std.fmt.parseInt(u128, value, 16);
        if (identity == 0) return error.StrategyIdentityMismatch;
        return identity;
    }
};

pub const Authority = struct {
    shard: *trading.TradingShard,
    journal: *const trading.journal.Journal,
    context: *anyopaque,
    commit: *const fn (*anyopaque, trading.CorePayload) anyerror!void,
    strategy: u128,
    config_version: u64,
    schema_registry: u128,
    decision_domain: u128,
    fencing: u64,
    shard_id: u32,
    max_outputs: u64,
    bridge: ?gateway.Gateway = null,
    applied: bool = false,
    last_cursor: u64 = 0,
    reconciliation: ?*const fn (*anyopaque) anyerror!cutover.VenueEvidence = null,
    running_binary_sha256: ?[64]u8 = null,
    native_generation: ?u64 = null,
    writer: ?*Owner = null,
    native_instance: ?NativeInstance = null,
    native_candidate: ?NativeInstance = null,
    native_candidate_strategy: u128 = 0,
    native_candidate_release: u64 = 0,
    native_candidate_config: u64 = 0,

    const NativeInstance = struct {
        definition: u128,
        runtime: union(enum) { observer: native.Observer, book_pair: native.BookPair },

        fn sameConfig(a: NativeInstance, b: NativeInstance) bool {
            if (a.definition != b.definition) return false;
            return switch (a.runtime) {
                .observer => |instance| std.meta.eql(instance.config, b.runtime.observer.config),
                .book_pair => |instance| std.meta.eql(instance.config, b.runtime.book_pair.config) and
                    std.meta.eql(instance.accounts, b.runtime.book_pair.accounts),
            };
        }
    };

    const Request = struct {
        operation: []const u8,
        strategy_identity: []const u8,
        envelope: []const u8 = "",
        batch: []const u8 = "",
        frame: []const u8 = "",
        cursor: u64 = 0,
        config_version: u64 = 0,
        definition_identity: []const u8 = "",
        state_schema_version: u32 = 0,
        transition: []const u8 = "",
        operation_identity: []const u8 = "",
        successor_identity: []const u8 = "",
        release_identity: u64 = 0,
        current_release_identity: u64 = 0,
        current_definition_identity: []const u8 = "",
        current_state_schema_version: u32 = 0,
        build_inventory: []const u8 = "",
        binary_sha256: []const u8 = "",
        config_json: []const u8 = "",
        pair_request: ?@import("../trading/pair_trading_authorization.zig").Request = null,
        scope_accounts: []const []const u8 = &.{},
        scopes: []const BookPairScope = &.{},
        cycle_first_sequence: u64 = 0,
        evidence: ?struct { host_generation: u64, cursor: u64, next_input_batch: u64 } = null,
    };

    pub const BookPairScope = struct { exchange_account: []const u8, instrument: []const u8 };

    pub fn request(self: *Authority, gpa: std.mem.Allocator, bytes: []const u8, key: *const [32]u8, io: std.Io) ![]u8 {
        if (self.journal.last_sequence != self.shard.authoritativeBarrier()) return error.DecisionLogUnavailable;
        if (self.decision_domain != self.shard.operational_state.target_identity or self.fencing != self.shard.fencing_token)
            return error.NodeAuthorityMismatch;
        const parsed = try std.json.parseFromSlice(Request, gpa, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const value = parsed.value;
        if (std.mem.eql(u8, value.operation, "native_prepare")) {
            const binary = self.running_binary_sha256 orelse return error.NativeRunningIdentityUnavailable;
            if (!std.mem.eql(u8, &binary, value.binary_sha256)) return error.NativeRunningBinaryMismatch;
            try native.verifyBuild(gpa, value.build_inventory);
            const definition = try @import("native_definition.zig").identity(value.definition_identity);
            const strategy = try @import("native_definition.zig").identity(value.strategy_identity);
            if (value.release_identity == 0 or value.config_version == 0 or self.shard.strategyFenced(strategy)) return error.StrategyBindingMismatch;
            const descriptor = @import("native_registry.zig").find(definition) orelse return error.NativeDefinitionNotRegistered;
            var instance: NativeInstance = .{ .definition = definition, .runtime = switch (descriptor.output) {
                .none => .{ .observer = try native.Observer.create(gpa, definition, value.config_json) },
                .intent_group => .{ .book_pair = try self.bindBookPair(gpa, value, strategy) },
            } };
            if (instance.runtime == .observer and self.shard.registryInstrument(instance.runtime.observer.config.instrument) == null)
                return error.StrategyBindingMismatch;
            const recovered_activation = try self.catchUpNative(gpa, &instance);
            if (strategy == self.strategy) {
                if (self.applied or value.config_version != self.config_version) return error.StrategyBindingMismatch;
                if (self.shard.active_release != 0 and self.shard.active_release != value.release_identity) return error.StrategyBindingMismatch;
                const binding = self.shard.strategyAuthority(strategy);
                if (!binding.strategy_active or binding.strategy_config_version != value.config_version or
                    binding.host_activation_identity != 0 or (self.shard.operational_state.effectiveTradingAuthority() and
                    (self.native_generation == null or self.shard.active_release == 0))) return error.StrategyBindingMismatch;
                if (self.native_instance) |current| {
                    if (!current.sameConfig(instance)) return error.StrategyBindingMismatch;
                }
                if (self.shard.active_release == 0) {
                    try self.commit(self.context, .{ .version_activation = .{
                        .activation_identity = value.release_identity,
                        .generation = self.shard.release_generation + 1,
                        .old_release = 0,
                        .new_release = value.release_identity,
                        .old_strategy_instance = self.shard.active_strategy_instance,
                        .new_strategy_instance = strategy,
                        .strategy_definition = definition,
                        .parameter_version = value.config_version,
                        .state_schema_version = descriptor.state_schema.version,
                        .transition = .rebuild,
                        .barrier = self.shard.authoritativeBarrier() + 1,
                        .canonical_state_digest = self.shard.canonicalStateDigest(),
                    } });
                    switch (instance.runtime) {
                        .observer => |*observer| try observer.catchUp(self.journal, self.shard.authoritativeBarrier()),
                        .book_pair => |*book_pair| book_pair.cursor = self.shard.authoritativeBarrier(),
                    }
                } else if (instance.runtime == .book_pair) {
                    const fact = recovered_activation orelse return error.StrategyBindingMismatch;
                    if (fact.new_strategy_instance != strategy or fact.strategy_definition != definition or
                        fact.new_release != value.release_identity or fact.parameter_version != value.config_version or
                        fact.state_schema_version != descriptor.state_schema.version) return error.StrategyBindingMismatch;
                } else {
                    var reader = try trading.journal.Reader.init(self.journal.bytes());
                    var matched = false;
                    while (true) switch (try reader.next()) {
                        .record => |record| {
                            if (record.flags & trading.journal.input_flag == 0) continue;
                            const input = try trading.decodeStableInput(record);
                            if (input == .core and input.core.payload == .version_activation) {
                                const activation = input.core.payload.version_activation;
                                matched = activation.new_strategy_instance == strategy and activation.strategy_definition == definition and
                                    activation.new_release == value.release_identity and activation.parameter_version == value.config_version;
                            }
                        },
                        .end => break,
                    };
                    if (!matched) return error.StrategyBindingMismatch;
                }
                self.installNative(instance);
            } else {
                if (self.shard.strategyAuthority(strategy).strategy_active) return error.StrategyBindingMismatch;
                self.native_candidate = instance;
                self.native_candidate_strategy = strategy;
                self.native_candidate_release = value.release_identity;
                self.native_candidate_config = value.config_version;
            }
            return self.nativeSnapshot(gpa, instance);
        }
        if (std.mem.eql(u8, value.operation, "native_catchup")) {
            const strategy = try @import("native_definition.zig").identity(value.strategy_identity);
            const instance = if (strategy == self.strategy) current: {
                break :current if (self.native_instance) |*n| n else return error.NativeNotReady;
            } else candidate: {
                if (strategy != self.native_candidate_strategy) return error.StrategyIdentityMismatch;
                break :candidate if (self.native_candidate) |*n| n else return error.NativeNotReady;
            };
            if (strategy == self.strategy and instance.runtime == .book_pair) {
                return self.nativeSnapshot(gpa, .{
                    .definition = instance.definition,
                    .runtime = .{ .book_pair = self.writer.?.native_book_pair.? },
                });
            }
            if (instance.runtime == .observer or instance.runtime.book_pair.cursor != self.shard.authoritativeBarrier()) {
                _ = try self.catchUpNative(gpa, instance);
            }
            return self.nativeSnapshot(gpa, instance.*);
        }
        if (value.strategy_identity.len != 32 or try std.fmt.parseInt(u128, value.strategy_identity, 16) != self.strategy)
            return error.StrategyIdentityMismatch;
        const op = value.operation;
        if (std.mem.eql(u8, op, "cycle_fx_projection")) {
            var projected = try @import("../runtime/strategy_fx_projection.zig").project(
                gpa,
                self.shard,
                self.journal,
                self.strategy,
                value.cycle_first_sequence,
            );
            defer projected.deinit(gpa);
            return projected.json(gpa);
        }
        if (std.mem.eql(u8, op, "pair_trading_list")) {
            return pairTradingList(gpa, self.shard, self.strategy, value.scope_accounts);
        }
        if (std.mem.eql(u8, op, "pair_authorization_version")) {
            const version = try std.fmt.allocPrint(gpa, "{d}", .{self.shard.pair_authorizations.version});
            defer gpa.free(version);
            return std.json.Stringify.valueAlloc(gpa, .{ .core_version = version }, .{});
        }
        if (std.mem.eql(u8, op, "pair_authorize") or std.mem.eql(u8, op, "pair_authorization_status")) {
            const request_value = value.pair_request orelse return error.InvalidPairAuthorization;
            if (request_value.strategy != self.strategy) return error.StrategyIdentityMismatch;
            const identity = try std.fmt.allocPrint(gpa, "{d}", .{request_value.identity});
            defer gpa.free(identity);
            if (self.shard.pair_authorizations.receipt(request_value.identity)) |record| {
                if (!std.meta.eql(record.request, request_value)) return error.PairAuthorizationIdentityConflict;
                const version = try std.fmt.allocPrint(gpa, "{d}", .{record.version});
                defer gpa.free(version);
                const barrier = try std.fmt.allocPrint(gpa, "{d}", .{record.barrier});
                defer gpa.free(barrier);
                return std.json.Stringify.valueAlloc(gpa, .{ .identity = identity, .status = "accepted", .core_version = version, .barrier = barrier }, .{});
            }
            if (std.mem.eql(u8, op, "pair_authorization_status"))
                return std.json.Stringify.valueAlloc(gpa, .{ .identity = identity, .status = "unknown" }, .{});
            self.shard.validatePairAuthorization(request_value) catch |err|
                return std.json.Stringify.valueAlloc(gpa, .{ .identity = identity, .status = "rejected", .reason = @errorName(err) }, .{});
            if (request_value.expected_version != self.shard.pair_authorizations.version)
                return std.json.Stringify.valueAlloc(gpa, .{ .identity = identity, .status = "rejected", .reason = "PairAuthorizationVersionConflict" }, .{});
            self.commit(self.context, .{ .pair_trading_authorization = request_value }) catch |err|
                return std.json.Stringify.valueAlloc(gpa, .{ .identity = identity, .status = "unknown", .reason = @errorName(err) }, .{});
            const record = self.shard.pair_authorizations.receipt(request_value.identity) orelse return error.PairConfirmationUnavailable;
            const version = try std.fmt.allocPrint(gpa, "{d}", .{record.version});
            defer gpa.free(version);
            const barrier = try std.fmt.allocPrint(gpa, "{d}", .{record.barrier});
            defer gpa.free(barrier);
            return std.json.Stringify.valueAlloc(gpa, .{ .identity = identity, .status = "accepted", .core_version = version, .barrier = barrier }, .{});
        }
        const successor = std.mem.eql(u8, op, "begin_successor") or std.mem.eql(u8, op, "commit_successor");
        if (successor or std.mem.eql(u8, op, "begin_config") or std.mem.eql(u8, op, "commit_config")) {
            if (self.native_instance != null and !successor) return error.UnsupportedNativeConfigTransition;
            if (self.native_instance != null) {
                const candidate = self.native_candidate orelse return error.NativeNotReady;
                if (value.successor_identity.len != 32 or try std.fmt.parseInt(u128, value.successor_identity, 16) != self.native_candidate_strategy or
                    value.release_identity != self.native_candidate_release or value.config_version != self.native_candidate_config or
                    value.state_schema_version != (@import("native_registry.zig").find(candidate.definition) orelse return error.NativeDefinitionNotRegistered).state_schema.version or
                    try std.fmt.parseInt(u128, value.definition_identity, 16) != candidate.definition)
                    return error.NativeBuildMismatch;
            }
            if ((!successor and value.config_version <= self.config_version) or value.config_version == 0 or value.state_schema_version == 0 or
                (!std.mem.eql(u8, value.transition, "Keep") and !std.mem.eql(u8, value.transition, "Rebuild"))) return error.InvalidConfigTransition;
            const next_strategy = if (successor) blk: {
                if (value.successor_identity.len != 32 or value.release_identity == 0 or !std.mem.eql(u8, value.transition, "Rebuild")) return error.InvalidSuccessorTransition;
                const next = try std.fmt.parseInt(u128, value.successor_identity, 16);
                if (next == 0 or next == self.strategy or self.shard.strategyAuthority(next).strategy_active or self.shard.strategyFenced(next)) return error.InvalidSuccessorTransition;
                try self.shard.requireSuccessorClosure(self.strategy);
                break :blk next;
            } else self.strategy;
            const evidence = value.evidence orelse return error.ReadyEvidenceRequired;
            if (evidence.host_generation == 0 or evidence.next_input_batch == 0 or evidence.cursor != self.shard.authoritativeBarrier()) return error.ReadyBarrierMismatch;
            const reconcile = self.reconciliation orelse return error.VenueReconciliationUnavailable;
            if (value.operation_identity.len != 32 or value.definition_identity.len != 32) return error.InvalidConfigTransition;
            const identity = try std.fmt.parseInt(u128, value.operation_identity, 16);
            const definition = try std.fmt.parseInt(u128, value.definition_identity, 16);
            if (identity == 0 or definition == 0) return error.InvalidConfigTransition;
            const beginning = std.mem.eql(u8, op, "begin_config") or std.mem.eql(u8, op, "begin_successor");
            if (beginning) {
                try self.commit(self.context, .{ .control_command = .{
                    .command_identity = identity,
                    .content_hash = identity,
                    .target_identity = self.decision_domain,
                    .expected_version = self.shard.operational_state.version,
                    .expires_at = std.math.maxInt(u64),
                    .kind = .trading_pause,
                } });
                try self.revokeFor(.control);
            }
            if (self.applied or self.shard.strategyAuthority(self.strategy).host_activation_identity != 0 or
                self.shard.operational_state.effectiveTradingAuthority()) return error.ConfigTransitionNotQuiesced;
            var drain: cutover.Cutover = .{ .phase = .quiescing };
            const venue = try reconcile(self.context);
            try drain.drain(self.shard, venue);
            if (beginning) {
                try self.commit(self.context, .{ .lifecycle_progress = .{
                    .operation_identity = identity,
                    .target_identity = self.decision_domain,
                    .open_orders_closed = true,
                    .reconciliation_complete = true,
                    .position_quantity = venue.portfolio_quantity,
                } });
            }
            if (!beginning) {
                if (self.native_candidate) |*candidate| {
                    if (candidate.runtime == .book_pair and candidate.runtime.book_pair.cursor != self.shard.authoritativeBarrier())
                        _ = try self.catchUpNative(gpa, candidate);
                }
                const selected = if (self.shard.active_strategy_instance == 0) self.shard.strategy_identity else self.shard.active_strategy_instance;
                if (selected != self.strategy) {
                    if (value.current_release_identity == 0 or value.current_state_schema_version == 0)
                        return error.StrategyBindingMismatch;
                    const current_definition = try AuthoritySet.nativeIdentity(value.current_definition_identity);
                    var operation_bytes: [16]u8 = undefined;
                    std.mem.writeInt(u128, &operation_bytes, identity, .little);
                    var hash = std.crypto.hash.sha2.Sha256.init(.{});
                    hash.update("RingWin/StrategyTargetSelection/v1\x00");
                    hash.update(&operation_bytes);
                    var digest: [32]u8 = undefined;
                    hash.final(&digest);
                    // Keep selects the target without fencing or changing any other instance.
                    try self.commit(self.context, .{ .version_activation = .{
                        .activation_identity = std.mem.readInt(u128, digest[0..16], .little),
                        .generation = self.shard.release_generation + 1,
                        .old_release = self.shard.active_release,
                        .new_release = if (self.shard.active_release == 0) value.current_release_identity else self.shard.active_release,
                        .old_strategy_instance = self.shard.active_strategy_instance,
                        .new_strategy_instance = self.strategy,
                        .strategy_definition = current_definition,
                        .parameter_version = self.config_version,
                        .state_schema_version = value.current_state_schema_version,
                        .transition = .keep,
                        .barrier = self.shard.authoritativeBarrier() + 1,
                        .canonical_state_digest = self.shard.canonicalStateDigest(),
                    } });
                }
                try self.commit(self.context, .{ .version_activation = .{
                    .activation_identity = identity,
                    .generation = self.shard.release_generation + 1,
                    .old_release = self.shard.active_release,
                    .new_release = if (successor) value.release_identity else if (self.shard.active_release == 0) 1 else self.shard.active_release,
                    .old_strategy_instance = self.shard.active_strategy_instance,
                    .new_strategy_instance = next_strategy,
                    .strategy_definition = definition,
                    .parameter_version = value.config_version,
                    .state_schema_version = value.state_schema_version,
                    .transition = if (std.mem.eql(u8, value.transition, "Keep")) .keep else .rebuild,
                    .barrier = self.shard.authoritativeBarrier() + 1,
                    .canonical_state_digest = self.shard.canonicalStateDigest(),
                } });
                self.config_version = value.config_version;
                self.strategy = next_strategy;
                self.bridge = null;
                if (self.native_candidate_strategy == next_strategy) {
                    var instance = self.native_candidate.?;
                    switch (instance.runtime) {
                        .observer => {},
                        .book_pair => |*book_pair| book_pair.cursor = self.shard.authoritativeBarrier(),
                    }
                    self.installNative(instance);
                    self.native_candidate = null;
                    self.native_candidate_strategy = 0;
                }
            }
            return self.configBatch(gpa, evidence.host_generation, evidence.next_input_batch, evidence.cursor, io);
        } else if (std.mem.eql(u8, op, "control")) {
            var envelope: [channel.envelope_len]u8 = undefined;
            if (value.envelope.len != envelope.len * 2) return error.InvalidEnvelope;
            _ = try std.fmt.hexToBytes(&envelope, value.envelope);
            const command = try channel.verify(&envelope, key);
            if (command.target_identity != self.decision_domain) return error.WrongDecisionDomain;
            if (command.kind == .enable_trading) {
                const evidence = value.evidence orelse return error.ReadyEvidenceRequired;
                const ready_cursor = if (self.native_generation != null)
                    self.writer.?.native_book_pair.?.cursor
                else
                    evidence.cursor;
                if (ready_cursor != self.shard.authoritativeBarrier() or evidence.host_generation == 0 or evidence.next_input_batch == 0 or self.applied)
                    return error.ReadyBarrierMismatch;
                const strategy = self.shard.strategyAuthority(self.strategy);
                if (strategy.strategy_config_version != self.config_version or !strategy.strategy_active)
                    return error.StrategyBindingMismatch;
                const native_pair = if (self.native_instance) |instance| instance.runtime == .book_pair else false;
                if ((native_pair or try crossesVenues(self.shard, value.scope_accounts)) and !self.shard.pairTradingScopeBound(self.strategy))
                    try self.commit(self.context, .{ .pair_trading_scope_bound = self.strategy });
                try self.commit(self.context, .{ .control_command = command });
                if (!self.shard.operational_state.effectiveTradingAuthority()) return error.TradingSafetyGateClosed;
                const barrier = self.shard.authoritativeBarrier();
                const digest = self.shard.canonicalStateDigest();
                const identity = if (strategy.host_activation_seen)
                    try self.shard.nextHostActivationIdentityForStrategy(self.strategy)
                else
                    strategy.strategy_activation_identity;
                const session: ipc.Session = .{ .fencing = self.fencing, .shard = self.shard_id, .generation = self.native_generation orelse evidence.host_generation };
                try self.commit(self.context, .{ .host_activated = .{
                    .strategy_identity = self.strategy,
                    .config_version = self.config_version,
                    .activation_identity = identity,
                    .activation_barrier = barrier,
                    .session = session,
                    .state_digest = digest,
                } });
                if (self.native_generation != null) {
                    const applied = try self.writer.?.appliedHostActivation(self.strategy);
                    const instance = &self.writer.?.native_book_pair.?;
                    if (applied.authorization.activation_identity != identity or applied.fact_sequence != instance.cursor or
                        !std.meta.eql(applied.session, session)) return error.ActivationBarrierNotApplied;
                    instance.activation = identity;
                    self.applied = true;
                    return self.status(gpa);
                }
                self.bridge = try gateway.Gateway.init(.{
                    .schema_registry = self.schema_registry,
                    .decision_domain = self.decision_domain,
                    .session = session,
                    .authorization = .{ .strategy_identity = self.strategy, .config_version = self.config_version, .activation_identity = identity, .activation_barrier = barrier },
                }, &.{gateway.Subscription.of(self.strategy, &.{ .mark_price, .l2_snapshot, .l2_delta, .timer, .account, .fill, .depth_snapshot })});
                self.last_cursor = evidence.cursor;
                const now_ns: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
                if (evidence.next_input_batch > 1) try self.bridge.?.recordPublished(evidence.next_input_batch - 1, evidence.cursor, now_ns);
                var batch_storage: [128]u8 = undefined;
                const batch = try self.bridge.?.encodeBatch(&batch_storage, evidence.next_input_batch, evidence.cursor + 1, self.shard.authoritativeBarrier(), now_ns, &.{});
                try self.bridge.?.recordPublished(evidence.next_input_batch, self.shard.authoritativeBarrier(), now_ns);
                const hex = try std.fmt.allocPrint(gpa, "{x}", .{batch});
                defer gpa.free(hex);
                const identity_text = try std.fmt.allocPrint(gpa, "{x:0>32}", .{identity});
                defer gpa.free(identity_text);
                const digest_text = std.fmt.bytesToHex(digest, .lower);
                return std.json.Stringify.valueAlloc(gpa, .{ .host_command = .{
                    .activation = .{ .identity = identity_text, .barrier = barrier, .state_digest = digest_text[0..] },
                    .batch = hex,
                    .max_outputs = self.max_outputs,
                } }, .{});
            }
            if (command.kind != .trading_pause and command.kind != .stop_keep_positions and command.kind != .kill_switch)
                return error.UnsupportedInstanceCommand;
            try self.commit(self.context, .{ .control_command = command });
            try self.revoke();
        } else if (std.mem.eql(u8, op, "applied")) {
            const bridge = if (self.bridge) |*b| b else return error.NoHostActivation;
            if (self.applied or value.cursor != self.shard.authoritativeBarrier()) return error.ActivationBarrierNotApplied;
            try bridge.activate(self.shard, self.journal);
            self.last_cursor = value.cursor;
            self.applied = true;
            if (self.native_instance) |instance| if (instance.runtime == .book_pair) {
                self.writer.?.native_book_pair.?.activation = bridge.config.authorization.activation_identity;
            };
        } else if (std.mem.eql(u8, op, "publish")) {
            if (!self.applied) {
                const evidence = value.evidence orelse return error.ReadyEvidenceRequired;
                if (self.shard.strategyAuthority(self.strategy).host_activation_identity != 0 or
                    evidence.host_generation == 0 or evidence.next_input_batch == 0) return error.ActivationBarrierNotApplied;
                self.bridge = try gateway.Gateway.init(.{
                    .schema_registry = self.schema_registry,
                    .decision_domain = self.decision_domain,
                    .session = .{ .fencing = self.fencing, .shard = self.shard_id, .generation = evidence.host_generation },
                    .authorization = .{ .strategy_identity = self.strategy, .config_version = self.config_version, .activation_identity = 0, .activation_barrier = 0 },
                }, &.{gateway.Subscription.of(self.strategy, &.{ .mark_price, .l2_snapshot, .l2_delta, .timer, .account, .fill, .depth_snapshot })});
                self.last_cursor = evidence.cursor;
                if (evidence.next_input_batch > 1) try self.bridge.?.recordPublished(evidence.next_input_batch - 1, evidence.cursor, @intCast(std.Io.Clock.awake.now(io).nanoseconds));
            }
            const bridge = if (self.bridge) |*b| b else return error.NoHostActivation;
            if (self.applied and !self.shard.operational_state.effectiveTradingAuthority()) return error.TradingSafetyGateClosed;
            if (value.batch.len > 2 * 1048576 or value.batch.len < 256) return error.InvalidInputBatch;
            const batch = try gpa.alloc(u8, value.batch.len / 2);
            defer gpa.free(batch);
            _ = try std.fmt.hexToBytes(batch, value.batch);
            const number = if (bridge.published_count == 0) 1 else try std.math.add(u64, bridge.published[bridge.published_count - 1].sequence, 1);
            const now_ns: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
            // Only the node supplies these bytes; authority stamps the real session and batch.
            std.mem.writeInt(u64, batch[48..56], bridge.config.session.fencing, .little);
            std.mem.writeInt(u32, batch[56..60], bridge.config.session.shard, .little);
            std.mem.writeInt(u64, batch[64..72], bridge.config.session.generation, .little);
            std.mem.writeInt(u64, batch[72..80], number, .little);
            std.mem.writeInt(i64, batch[96..104], now_ns, .little);
            var crc = std.hash.crc.Crc32Iscsi.init();
            crc.update(batch[0..124]);
            crc.update(batch[128..]);
            std.mem.writeInt(u32, batch[124..128], crc.final(), .little);
            if (std.mem.readInt(u128, batch[16..32], .little) != self.schema_registry or
                std.mem.readInt(u128, batch[32..48], .little) != self.decision_domain or
                ipc.validateBatchAt(batch, bridge.config.session, number, self.last_cursor, now_ns).status != .ok)
                return error.InvalidInputBatch;
            const cursor = std.mem.readInt(u64, batch[88..96], .little);
            if (cursor > self.shard.authoritativeBarrier()) return error.UncommittedInput;
            try bridge.recordPublished(number, cursor, now_ns);
            self.last_cursor = cursor;
            const hex = try std.fmt.allocPrint(gpa, "{x}", .{batch});
            defer gpa.free(hex);
            return std.json.Stringify.valueAlloc(gpa, .{ .host_command = .{ .batch = hex, .max_outputs = self.max_outputs } }, .{});
        } else if (std.mem.eql(u8, op, "output")) {
            if (self.native_instance != null) return error.UnsupportedNativeOutput;
            const bridge = if (self.bridge) |*b| b else return error.NoHostActivation;
            if (value.frame.len > 2 * gateway.max_group_frame_len or value.frame.len < 256) return error.InvalidOutputFrame;
            var storage: [gateway.max_group_frame_len]u8 = undefined;
            const frame = try std.fmt.hexToBytes(&storage, value.frame);
            const decision = bridge.ingest(frame, @intCast(std.Io.Clock.awake.now(io).nanoseconds));
            try self.commit(self.context, decision.corePayload());
        } else if (std.mem.eql(u8, op, "fault")) {
            try self.revoke();
        } else if (std.mem.eql(u8, op, "restart")) {
            try self.revokeFor(.control);
        } else if (!std.mem.eql(u8, op, "status")) return error.UnknownOperation;
        return self.status(gpa);
    }

    pub fn revoke(self: *Authority) !void {
        try self.revokeFor(.fault);
    }

    fn revokeFor(self: *Authority, reason: @import("../trading/trading_shard_event.zig").HostRevocationReason) !void {
        const authority = self.shard.strategyAuthority(self.strategy);
        if (authority.host_activation_identity != 0) try self.commit(self.context, .{ .host_activation_revoked = .{
            .strategy_identity = self.strategy,
            .activation_identity = authority.host_activation_identity,
            .reason = reason,
        } });
        if (self.bridge) |*bridge| bridge.beginRecovery();
        if (self.native_instance) |instance| if (instance.runtime == .book_pair) {
            self.writer.?.native_book_pair.?.activation = 0;
        };
        self.applied = false;
    }

    fn configBatch(self: *Authority, gpa: std.mem.Allocator, generation: u64, number: u64, cursor: u64, io: std.Io) ![]u8 {
        self.bridge = try gateway.Gateway.init(.{
            .schema_registry = self.schema_registry,
            .decision_domain = self.decision_domain,
            .session = .{ .fencing = self.fencing, .shard = self.shard_id, .generation = generation },
            .authorization = .{ .strategy_identity = self.strategy, .config_version = self.config_version, .activation_identity = 0, .activation_barrier = 0 },
        }, &.{gateway.Subscription.of(self.strategy, &.{ .mark_price, .l2_snapshot, .l2_delta, .timer, .account, .fill, .depth_snapshot })});
        var storage: [128]u8 = undefined;
        if (number > 1) try self.bridge.?.recordPublished(number - 1, cursor, @intCast(std.Io.Clock.awake.now(io).nanoseconds));
        const batch = try self.bridge.?.encodeBatch(&storage, number, cursor + 1, self.shard.authoritativeBarrier(), @intCast(std.Io.Clock.awake.now(io).nanoseconds), &.{});
        const hex = try std.fmt.allocPrint(gpa, "{x}", .{batch});
        defer gpa.free(hex);
        return std.json.Stringify.valueAlloc(gpa, .{ .host_command = .{ .batch = hex, .max_outputs = self.max_outputs } }, .{});
    }

    fn status(self: *Authority, gpa: std.mem.Allocator) ![]u8 {
        const authority = self.shard.strategyAuthority(self.strategy);
        const native_authorized = if (self.native_instance) |instance| switch (instance.runtime) {
            .observer => true,
            .book_pair => self.writer.?.native_book_pair.?.activation != 0,
        } else true;
        return std.json.Stringify.valueAlloc(gpa, .{
            .trading_authorized = self.applied and native_authorized and authority.host_activation_identity != 0 and self.shard.operational_state.effectiveTradingAuthority(),
            .operational_version = self.shard.operational_state.version,
            .cursor = self.shard.authoritativeBarrier(),
            .orders = self.shard.oms.order_count,
            .commands = self.shard.oms.command_history_count,
            .last_rejection = @tagName(self.shard.last_reject_reason),
            .config_version = authority.strategy_config_version,
        }, .{});
    }

    fn bindBookPair(self: *Authority, gpa: std.mem.Allocator, request_value: Request, strategy: u128) !native.BookPair {
        const writer = self.writer orelse return error.NativeWriterRequired;
        if (self.shard != &writer.shard or self.shard.decision_domain_identity != self.decision_domain or
            request_value.scopes.len != 2) return error.StrategyBindingMismatch;
        if (writer.native_book_pair != null) {
            const current = self.native_instance orelse return error.NativeWriterOccupied;
            if (current.runtime != .book_pair or writer.native_book_pair.?.strategy != self.strategy)
                return error.NativeWriterOccupied;
        }
        return bookPairBinding(self.shard, gpa, strategy, self.strategy, request_value.config_json, request_value.scopes);
    }

    pub fn bookPairBinding(shard: *const trading.TradingShard, gpa: std.mem.Allocator, strategy: u128, portfolio_strategy: u128, config_json: []const u8, scopes: []const BookPairScope) !native.BookPair {
        const pair = @import("native_book_pair.zig");
        if (scopes.len != 2) return error.StrategyBindingMismatch;
        const parsed = try std.json.parseFromSlice(pair.Config, gpa, config_json, .{});
        defer parsed.deinit();
        const config = parsed.value;
        const state = try pair.create(config);
        var accounts: [2]u128 = @splat(0);
        for (scopes) |scope| {
            const instrument = try AuthoritySet.nativeIdentity(scope.instrument);
            const index: usize = if (instrument == config.buy.instrument) 0 else if (instrument == config.sell.instrument) 1 else return error.StrategyBindingMismatch;
            if (accounts[index] != 0) return error.StrategyBindingMismatch;
            const account = try AuthoritySet.nativeIdentity(scope.exchange_account);
            if (shard.deployment.owner(account, instrument) != shard.decision_domain_identity) return error.StrategyBindingMismatch;
            const entry = shard.pairInstrument(account, instrument) orelse return error.StrategyBindingMismatch;
            const leg = if (index == 0) config.buy else config.sell;
            const portfolio = shard.strategyAuthority(portfolio_strategy).portfolio_identity;
            if (entry.rules.version != leg.rules_version or
                shard.deployment.portfolioSliceLimit(account, entry.rules.settlement_asset, portfolio) == null)
                return error.StrategyBindingMismatch;
            accounts[index] = account;
        }
        if (shard.deployment.account(accounts[0]).?.venue == shard.deployment.account(accounts[1]).?.venue)
            return error.StrategyBindingMismatch;
        return .{ .strategy = strategy, .config = config, .accounts = accounts, .state = state };
    }

    fn installNative(self: *Authority, instance: NativeInstance) void {
        if (instance.runtime == .book_pair) {
            self.writer.?.native_book_pair = instance.runtime.book_pair;
        } else if (self.native_instance) |previous| {
            if (previous.runtime == .book_pair) self.writer.?.native_book_pair = null;
        }
        self.native_instance = instance;
    }

    fn catchUpNative(self: *Authority, gpa: std.mem.Allocator, instance: *NativeInstance) !?@import("../trading/trading_shard_event.zig").VersionActivationEvent {
        const barrier = self.shard.authoritativeBarrier();
        switch (instance.runtime) {
            .observer => |*observer| try observer.catchUp(self.journal, barrier),
            .book_pair => |*book_pair| {
                const replay = try gpa.create(native.Replay);
                defer gpa.destroy(replay);
                replay.* = .{ .instance = book_pair.* };
                replay.instance.state = try @import("native_book_pair.zig").create(book_pair.config);
                replay.instance.cursor = 0;
                try self.writer.?.replayCommittedSegments(.{ .ptr = replay, .consume_fn = native.Replay.segment });
                if (replay.instance.cursor != barrier) return error.NativeRecoveryLogUnavailable;
                try @import("native_book_pair.zig").validate(replay.instance.config, replay.instance.state);
                book_pair.* = replay.instance;
                return replay.activation;
            },
        }
        return null;
    }

    fn nativeSnapshot(self: *Authority, gpa: std.mem.Allocator, instance: NativeInstance) ![]u8 {
        return switch (instance.runtime) {
            .observer => |observer| snapshot(gpa, observer.cursor, 1, "native_observer_v1", observer.state, observer.state),
            .book_pair => |book_pair| snapshot(gpa, book_pair.cursor, book_pair.state.next_intent_sequence, "native_book_pair_v1", book_pair.state, .{
                .definition = instance.definition,
                .strategy = book_pair.strategy,
                .config_version = if (book_pair.strategy == self.strategy) self.config_version else self.native_candidate_config,
                .config = book_pair.config,
                .accounts = book_pair.accounts,
                .cursor = book_pair.cursor,
                .state = book_pair.state,
            }),
        };
    }

    fn snapshot(gpa: std.mem.Allocator, cursor: u64, next_intent_sequence: u64, encoding: []const u8, state: anytype, digest_fields: anytype) ![]u8 {
        const encoded = try std.json.Stringify.valueAlloc(gpa, digest_fields, .{});
        defer gpa.free(encoded);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(encoded, &digest, .{});
        return std.json.Stringify.valueAlloc(gpa, .{
            .cursor = cursor,
            .next_input_batch = 1,
            .next_intent_sequence = next_intent_sequence,
            .state_digest = std.fmt.bytesToHex(digest, .lower),
            .trading_authorized = false,
            .checkpoint = .{ .cursor = cursor, .state = state, .encoding = encoding },
        }, .{});
    }
};

pub fn pairTradingList(gpa: std.mem.Allocator, shard: *const trading.TradingShard, strategy: u128, accounts: []const []const u8) ![]u8 {
    const applies = shard.pairTradingScopeBound(strategy) or try crossesVenues(shard, accounts);
    if (!applies) return std.json.Stringify.valueAlloc(gpa, .{ .pairs = null }, .{});
    const pairs = try effectivePairList(gpa, shard, strategy);
    defer gpa.free(pairs);
    return std.json.Stringify.valueAlloc(gpa, .{ .pairs = pairs }, .{});
}

/// Project a pair selector without rounding its canonical identities in JSON clients.
pub fn pairListEntry(request: pair_authorization.Request) PairListEntry {
    var entry: PairListEntry = .{
        .identity = undefined,
        .direction = request.direction,
        .mode = request.mode,
        .legs = undefined,
    };
    _ = std.fmt.bufPrint(&entry.identity, "{x:0>32}", .{request.identity}) catch unreachable;
    for (request.legs, &entry.legs) |leg, *projected| {
        projected.venue = leg.venue;
        projected.environment = leg.environment;
        _ = std.fmt.bufPrint(&projected.account, "{x:0>32}", .{leg.account}) catch unreachable;
        _ = std.fmt.bufPrint(&projected.instrument, "{x:0>32}", .{leg.instrument}) catch unreachable;
    }
    return entry;
}

pub fn effectivePairList(gpa: std.mem.Allocator, shard: *const trading.TradingShard, strategy: u128) ![]PairListEntry {
    var pairs: [@typeInfo(@FieldType(pair_authorization.State, "records")).array.len]PairListEntry = undefined;
    var count: usize = 0;
    for (0..shard.pair_authorizations.count) |index| {
        const record = shard.effectivePairAuthorization(strategy, index) orelse continue;
        pairs[count] = pairListEntry(record.request);
        count += 1;
    }
    return gpa.dupe(PairListEntry, pairs[0..count]);
}

fn crossesVenues(shard: *const trading.TradingShard, accounts: []const []const u8) !bool {
    if (accounts.len < 2) return false;
    if (accounts.len > shard.deployment.accounts.len) return error.InvalidAuthorityPlacement;
    var first: ?u64 = null;
    var crosses = false;
    for (accounts) |identity| {
        const account = shard.deployment.account(try AuthoritySet.nativeIdentity(identity)) orelse
            return error.InvalidAuthorityPlacement;
        if (first) |venue| {
            crosses = crosses or account.venue != venue;
        } else first = account.venue;
    }
    return crosses;
}
