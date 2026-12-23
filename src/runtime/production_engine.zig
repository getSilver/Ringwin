//! Durable decision owner for the formal Linux engine role.
const std = @import("std");
const durable = @import("../persistence/durable_store.zig");
const journal = @import("../persistence/journal.zig");
const codec = @import("../persistence/canonical_event_codec.zig");
const trading = @import("../trading/trading_shard.zig");
const strategy_authority = @import("../strategy/strategy_package_authority.zig");
const strategy_gateway = @import("../strategy/strategy_host_gateway.zig");
const strategy_host = @import("production_strategy_host.zig");
const Owner = @import("decision_writer.zig").Owner;
const native_registry = @import("../strategy/native_registry.zig");
const dynamic_strategy = @import("../strategy/native_strategy_process.zig");
const control = @import("control_channel.zig");
const pair = @import("../trading/pair_trading_authorization.zig");
const shadow_stream = @import("../model/shadow_stream.zig");
const shadow_run = @import("shadow_run.zig");
const canonical = @import("../model/canonical_event.zig");
const LiveBook = @import("../adapters/simulated/simulated_venue.zig").LiveBook;
const HostRevocationReason = @import("../trading/trading_shard_event.zig").HostRevocationReason;

pub const max_input_bytes = codec.max_encoded_len - 1;
pub const max_record_bytes = journal.max_payload_size;

pub const RecoverySource = struct {
    venue: u64,
    raw_stream: u64,
    session: u64,

    pub fn valid(self: RecoverySource) bool {
        return self.venue != 0 and self.raw_stream != 0 and self.session != 0;
    }
};

const max_recovery_sources = 32;

const Config = struct {
    decision_stream: u64,
    deployment_digest: []const u8,
    recovery_sources: []const RecoverySource = &.{},
    strategy_host: ?strategy_host.Config = null,
    native_strategy: ?struct { identity: u128, shard: u32 } = null,
};

pub const Engine = struct {
    owner: *Owner,
    file_store: *durable.LinuxFileAdapter,
    sources: [max_recovery_sources]RecoverySource = undefined,
    source_count: usize = 0,
    recovered_sources: u32 = 0,
    config: std.json.Parsed(Config),
    shadow_strategy_manifest: ?[32]u8 = null,
    public_manifest: ?shadow_run.Loaded = null,
    public_book_age_ns: u64 = 0,
    latest_public: [2]?canonical.EventEnvelope = @splat(null),
    latest_depth: [2]?canonical.EventEnvelope = @splat(null),
    newest_receive: u64 = 0,
    funding_row: usize = 0,
    host: ?*strategy_host.Host = null,
    native: ?*NativeAuthority = null,
    dynamic: std.ArrayList(*dynamic_strategy.Process) = .empty,
    dynamic_generation: u64 = 0,
    dynamic_cutover: ?DynamicCutover = null,

    const DynamicCutover = struct {
        candidate: *dynamic_strategy.Process,
        predecessor: *dynamic_strategy.Process,
        operation: u128,
        checkpointed: bool = false,
        discarded: bool = false,
    };

    const NativeAuthority = struct {
        authority: strategy_authority.Authority,
        key: [control.key_len]u8,
    };

    pub fn open(init: std.process.Init, dir: std.Io.Dir, state_path: []const u8, generation: u64) !Engine {
        var config_buffer: [4097]u8 = undefined;
        const bytes = try dir.readFile(init.io, "engine.json", &config_buffer);
        if (bytes.len == config_buffer.len) return error.InvalidEngineConfiguration;
        const parsed = try std.json.parseFromSlice(Config, init.gpa, bytes, .{ .allocate = .alloc_always });
        errdefer parsed.deinit();
        const config = parsed.value;
        if (config.decision_stream == 0 or config.deployment_digest.len != 64 or
            (config.strategy_host != null and config.native_strategy != null))
            return error.InvalidEngineConfiguration;
        var digest: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&digest, config.deployment_digest);

        const file_store = try init.gpa.create(durable.LinuxFileAdapter);
        errdefer init.gpa.destroy(file_store);
        file_store.* = .{ .dir = undefined };
        try file_store.initLinux(init.io, state_path);
        errdefer file_store.close(init.io);
        const owner = try init.gpa.create(Owner);
        errdefer init.gpa.destroy(owner);
        try recover(owner, file_store.interface(), init.io, config.decision_stream, digest);
        var shadow_strategy_manifest: ?[32]u8 = null;
        var public_manifest: ?shadow_run.Loaded = null;
        errdefer if (public_manifest) |manifest| manifest.parsed.deinit();
        var public_book_age_ns: u64 = 0;
        if (shadow_stream.decisionRun(config.decision_stream) != null) {
            const manifest = try shadow_run.Loaded.read(init, dir);
            defer if (public_manifest == null) manifest.parsed.deinit();
            const shard = try owner.source();
            try manifest.validateDeployment(shard);
            try manifest.verifyOpeningFacts(owner);
            if (config.native_strategy != null) return error.InvalidEngineConfiguration;
            shadow_strategy_manifest = manifest.strategy_digest;
            if (manifest.parsed.value.execution_model == .live_book_ioc_v1) {
                if (config.recovery_sources.len != 0 or config.strategy_host == null) return error.InvalidEngineConfiguration;
                public_manifest = manifest;
                public_book_age_ns = manifest.parsed.value.max_book_age_ns;
                // End the prior capture generations at the recovered Writer cutoff.
                // Unacknowledged public frames cannot authorize a new order.
                for (manifest.parsed.value.public_books) |scope| {
                    if (shard.canonical_market.get(scope.instrument) == null) continue;
                    const sequence = (try owner.source()).authoritativeBarrier() + 1;
                    const event: canonical.Payload = .{ .market_data_health_changed = .{ .instrument = scope.instrument, .health = .gap } };
                    try commitCanonical(owner, .{ .envelope = .{
                        .event_type = @intFromEnum(canonical.eventType(event)),
                        .schema_version = canonical.schema_version,
                        .identity = .{ .stream = scope.stream, .sequence = sequence },
                        .source_fact_identity = sequence,
                        .scope = .instrument,
                        .venue = scope.venue,
                        .instrument = scope.instrument,
                        .source_stream = scope.stream,
                        .source_sequence = sequence,
                        .times = .{},
                        .raw_evidence = .{ .stream = 0, .sequence = 0, .digest = @splat(0) },
                    }, .event = event });
                }
                try owner.completeIngressRecovery();
                if (generation > 1) try owner.checkpointCommittedTail();
                const current = try owner.source();
                if (current.operational_state.trading_authorized) {
                    const strategy = manifest.parsed.value.strategy_instance;
                    try commitStrategyFact(owner, .{ .host_activation_revoked = .{
                        .strategy_identity = strategy,
                        .activation_identity = current.strategyAuthority(strategy).host_activation_identity,
                        .reason = .shadow_recovery,
                    } });
                }
            }
            const strategy = manifest.parsed.value.strategy_instance;
            if (!shard.pairTradingScopeBound(strategy))
                try commitStrategyFact(owner, .{ .pair_trading_scope_bound = strategy });
        }
        if (public_book_age_ns == 0 and (config.strategy_host != null or config.native_strategy != null) and config.recovery_sources.len == 0)
            return error.InvalidEngineConfiguration;
        try revokeHosts(owner);
        var engine: Engine = .{
            .owner = owner,
            .file_store = file_store,
            .config = parsed,
            .shadow_strategy_manifest = shadow_strategy_manifest,
            .public_manifest = public_manifest,
            .public_book_age_ns = public_book_age_ns,
        };
        for (config.recovery_sources) |source| {
            if (!source.valid() or engine.source_count == engine.sources.len) return error.InvalidEngineConfiguration;
            for (engine.sources[0..engine.source_count]) |previous|
                if (previous.raw_stream == source.raw_stream or previous.session == source.session)
                    return error.InvalidEngineConfiguration;
            engine.sources[engine.source_count] = source;
            engine.source_count += 1;
        }
        if (config.native_strategy) |native_config| {
            const shard = try owner.source();
            const binding = shard.strategyAuthority(native_config.identity);
            if (native_config.identity == 0 or !binding.strategy_active or shard.strategyFenced(native_config.identity))
                return error.InvalidNativeStrategyConfiguration;
            const executable = try std.Io.Dir.cwd().readFileAlloc(init.io, "/proc/self/exe", init.gpa, .limited(256 * 1024 * 1024));
            defer init.gpa.free(executable);
            var digest_bytes: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(executable, &digest_bytes, .{});
            var key_storage: [control.key_len + 1]u8 = undefined;
            defer std.crypto.secureZero(u8, &key_storage);
            const key = try dir.readFile(init.io, "native-control.key", &key_storage);
            if (key.len != control.key_len) return error.InvalidNativeControlKey;
            const committed_tail = try owner.committedTail();
            const authority = try init.gpa.create(NativeAuthority);
            authority.* = .{
                .key = key[0..control.key_len].*,
                .authority = .{
                    .shard = &owner.shard,
                    .journal = committed_tail,
                    .context = owner,
                    .commit = commitStrategyFact,
                    .writer = owner,
                    .strategy = native_config.identity,
                    .config_version = binding.strategy_config_version,
                    .schema_registry = @import("production_contract.zig").schema_registry_identity,
                    .decision_domain = shard.decision_domain_identity,
                    .fencing = shard.fencing_token,
                    .shard_id = native_config.shard,
                    .max_outputs = 0,
                    .running_binary_sha256 = std.fmt.bytesToHex(digest_bytes, .lower),
                    .native_generation = generation,
                },
            };
            engine.native = authority;
        }
        return engine;
    }

    pub fn ingestFrame(self: *Engine, frame: []const u8) !u64 {
        var record = try codec.decode(frame);
        const market_event = switch (record.event) {
            .instrument_definition_observed, .market_data_health_changed, .l2_book_snapshot, .l2_book_delta, .reference_price => true,
            else => false,
        };
        if (self.public_book_age_ns == 0 or !market_event and record.envelope.scope == .account) {
            if (self.public_manifest != null and canonical.FactOrigin.fromStream(record.envelope.identity.stream) != null) {
                const awake: u64 = @intCast(std.Io.Clock.awake.now(self.owner.io).nanoseconds);
                if ((record.envelope.times.monotonic_ns orelse 0) > awake) return error.SimulationReceiptPending;
            }
            try commitCanonical(self.owner, record);
            return (try self.owner.source()).authoritativeBarrier();
        }
        const envelope = &record.envelope;
        if (envelope.scope != .instrument or envelope.exchange_account != null) return error.InvalidPublicBookFrame;
        const raw = envelope.raw_evidence;
        const received = envelope.times.monotonic_ns orelse return error.InvalidPublicBookFrame;
        const local_gap = record.event == .market_data_health_changed and record.event.market_data_health_changed.health != .healthy and
            raw.sequence == 0 and raw.stream == 0 and std.mem.allEqual(u8, &raw.digest, 0);
        if (received < self.newest_receive or envelope.identity.stream != envelope.adapter_session or (!local_gap and
            (raw.sequence == 0 or raw.stream != envelope.adapter_session or std.mem.allEqual(u8, &raw.digest, 0)))) return error.InvalidPublicBookFrame;
        for (self.public_manifest.?.parsed.value.public_books, 0..) |scope, index| {
            if (envelope.venue != scope.venue or envelope.instrument != scope.instrument) continue;
            const instrument = switch (record.event) {
                .instrument_definition_observed => |definition| definition.instrument,
                .market_data_health_changed => |health| health.instrument,
                .l2_book_snapshot => |book| book.instrument,
                .l2_book_delta => |book| book.instrument,
                .reference_price => |price| price.instrument,
                else => return error.InvalidPublicBookFrame,
            };
            if (instrument != scope.instrument) return error.InvalidPublicBookFrame;
            if (self.latest_public[index]) |previous| {
                if (envelope.adapter_session == previous.adapter_session) {
                    if (envelope.identity.sequence != previous.identity.sequence + 1 or !local_gap and raw.sequence < previous.raw_evidence.sequence)
                        return error.InvalidPublicBookFrame;
                } else self.latest_depth[index] = null;
            }
            // Public book and reference facts also consume the resident Writer trace.
            if ((try self.owner.source()).trace.len >= 192) try self.owner.checkpoint();
            const shard = try self.owner.source();
            const market = shard.canonical_market.get(instrument);
            const version: ?u64 = switch (record.event) {
                .instrument_definition_observed => |definition| definition.rules_version,
                .l2_book_snapshot => |book| book.best_bid.rules_version,
                .l2_book_delta => |book| book.best_bid.rules_version,
                .reference_price => |price| price.price.rules_version,
                else => null,
            };
            self.latest_public[index] = envelope.*;
            self.newest_receive = received;
            envelope.identity = .{ .stream = scope.stream, .sequence = shard.authoritativeBarrier() + 1 };
            if (version != null and version != scope.version) {
                self.latest_depth[index] = null;
                if (market == null) return shard.authoritativeBarrier();
                record.event = .{ .market_data_health_changed = .{ .instrument = instrument, .health = .gap } };
                envelope.event_type = @intFromEnum(canonical.eventType(record.event));
            }
            if (record.event == .market_data_health_changed and market == null) return shard.authoritativeBarrier();
            if (record.event == .l2_book_delta and self.latest_depth[index] == null) return shard.authoritativeBarrier();
            try commitCanonical(self.owner, record);
            switch (record.event) {
                .l2_book_snapshot, .l2_book_delta => {
                    self.latest_depth[index] = envelope.*;
                    if (scope.venue == 1) {
                        const projection = (try self.owner.source()).canonical_market.get(instrument).?;
                        if (projection.depthAvailable()) {
                            const book = projection.last_book.?;
                            var price = book.best_bid;
                            price.ticks += @divTrunc(book.best_ask.ticks - price.ticks, 2);
                            var mark = envelope.*;
                            mark.event_type = @intFromEnum(canonical.EventType.reference_price);
                            mark.identity.sequence = (try self.owner.source()).authoritativeBarrier() + 1;
                            try commitCanonical(self.owner, .{ .envelope = mark, .event = .{ .reference_price = .{
                                .instrument = instrument,
                                .kind = .mark,
                                .price = price,
                            } } });
                        }
                    }
                },
                .market_data_health_changed => |health| if (health.health != .healthy) {
                    self.latest_depth[index] = null;
                },
                else => {},
            }
            return (try self.owner.source()).authoritativeBarrier();
        }
        return error.PublicBookOutsideRunManifest;
    }

    fn currentBooks(self: *const Engine) ![2]?LiveBook {
        var books: [2]?LiveBook = @splat(null);
        if (self.public_book_age_ns == 0) return books;
        const shard = try self.owner.source();
        const now: u64 = @intCast(std.Io.Clock.awake.now(self.owner.io).nanoseconds);
        const utc: u64 = @intCast(std.Io.Clock.real.now(self.owner.io).nanoseconds);
        for (self.public_manifest.?.parsed.value.public_books, 0..) |scope, index| {
            for (shard.oms.orders[0..shard.oms.order_count]) |order| {
                if (order.instrument == scope.instrument and order.state == .unknown) break;
            } else {
                books[index] = self.currentBook(shard, scope, self.latest_depth[index], now, utc);
            }
        }
        return books;
    }

    fn currentBook(self: *const Engine, shard: *const trading.TradingShard, scope: shadow_run.RunManifest.PublicBook, latest: ?canonical.EventEnvelope, now: u64, utc: u64) ?LiveBook {
        const entry = shard.canonical_market.get(scope.instrument) orelse return null;
        if (!entry.depthAvailable() or entry.active_rules_version != scope.version) return null;
        const envelope = latest orelse return null;
        const received = envelope.times.monotonic_ns orelse return null;
        const source_time = envelope.times.source_utc_ns orelse return null;
        if (received > now or now - received > self.public_book_age_ns or source_time > utc or utc - source_time > self.public_book_age_ns)
            return null;
        return .{ .snapshot = entry.last_book.?, .envelope = envelope };
    }

    pub fn dispatchEvidence(self: *Engine, ids: []const u64, storage: []u8) ![]const u8 {
        if (self.public_manifest != null and !(try self.owner.source()).operational_state.effectiveTradingAuthority())
            return error.TradingNotAuthorized;
        const books = try self.currentBooks();
        return self.owner.committedSimulationDispatch(ids, books, storage);
    }

    fn commitStrategyFact(context: *anyopaque, payload: trading.CorePayload) !void {
        const owner: *Owner = @ptrCast(@alignCast(context));
        return commitScopedStrategyFact(owner, null, payload);
    }

    fn commitScopedStrategyFact(owner: *Owner, account: ?u128, payload: trading.CorePayload) !void {
        const utc: u64 = @intCast(std.Io.Clock.real.now(owner.io).nanoseconds);
        const now: u64 = @intCast(std.Io.Clock.awake.now(owner.io).nanoseconds);
        _ = try owner.apply(.{ .core = .{
            .identity = (try owner.source()).authoritativeBarrier() + 1,
            .source_time = utc,
            .receive_time = utc,
            .wall_time = utc,
            .monotonic_time = now,
            .time_presence = .{ .source = true, .receive = true, .wall = true, .monotonic = true },
            .account_scope = account,
            .payload = payload,
        } });
    }

    pub fn nativeRequest(self: *Engine, gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
        if (self.owner.ingressRecoveryPending()) return error.VenueRecoveryIncomplete;
        if (self.shadow_strategy_manifest != null) return self.shadowControl(gpa, bytes);
        const Request = struct {
            operation: enum { native_prepare, native_catchup, control, status, fault, restart, native_dynamic_bind, native_dynamic_status, native_dynamic_recover, native_dynamic_stage, native_dynamic_cutover, native_dynamic_resolve, native_dynamic_restore },
            strategy_identity: []const u8,
            definition_identity: []const u8 = "",
            decision_domain: []const u8 = "",
            portfolio_identity: []const u8 = "",
            operation_identity: []const u8 = "",
            predecessor: ?[]const u8 = null,
            require_closure: bool = false,
        };
        const parsed = try std.json.parseFromSlice(Request, gpa, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const request = parsed.value;
        const identity = @import("../strategy/native_definition.zig").identity;
        const strategy = try identity(request.strategy_identity);
        switch (request.operation) {
            .native_dynamic_bind, .native_dynamic_stage, .native_dynamic_restore => return self.bindDynamic(
                gpa,
                bytes,
                strategy,
                request.operation == .native_dynamic_stage,
                request.operation == .native_dynamic_restore,
            ),
            .native_dynamic_cutover => return self.advanceDynamicCutover(gpa, strategy, try identity(request.operation_identity)),
            .native_dynamic_resolve => return self.resolveDynamicCutover(gpa, strategy, try identity(request.predecessor orelse return error.InvalidSuccessorTransition), try identity(request.operation_identity)),
            .native_dynamic_recover => return self.recoverDynamic(gpa, strategy, request.require_closure),
            .native_dynamic_status => {
                for (self.dynamic.items) |process| {
                    if (process.instance.strategy == strategy) return process.view(gpa, try self.owner.source());
                }
                return error.NativeStrategyUnavailable;
            },
            .control => for (self.dynamic.items) |process| {
                if (process.instance.strategy == strategy) return self.controlDynamic(gpa, process, bytes);
            },
            else => {},
        }
        const native = self.native orelse return error.NativeStrategyUnavailable;
        if (strategy != native.authority.strategy) return error.StrategyIdentityMismatch;
        const static_portfolio = (try self.owner.source()).strategyAuthority(strategy).portfolio_identity;
        for (self.dynamic.items) |process| {
            if (process.portfolio == static_portfolio) return error.DynamicStrategyHasNoTradingAuthority;
        }
        switch (request.operation) {
            .native_prepare => {
                const shard = try self.owner.source();
                const binding = shard.strategyAuthority(native.authority.strategy);
                if (try identity(request.decision_domain) != shard.decision_domain_identity or
                    try identity(request.portfolio_identity) != binding.portfolio_identity) return error.StrategyBindingMismatch;
                const definition = native_registry.find(try identity(request.definition_identity)) orelse return error.NativeDefinitionNotRegistered;
                if (definition.output != .intent_group) return error.UnsupportedNativeEntrypoint;
            },
            .control => if (self.owner.native_book_pair == null) return error.NativeNotReady,
            else => {},
        }
        return native.authority.request(gpa, bytes, &native.key, self.owner.io);
    }

    fn shadowControl(self: *Engine, gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
        const run = if (self.public_manifest) |manifest| manifest.parsed.value else return error.InvalidEngineConfiguration;
        const Request = struct { operation: enum { control }, strategy_identity: []const u8, envelope: []const u8 };
        const parsed = try std.json.parseFromSlice(Request, gpa, bytes, .{});
        defer parsed.deinit();
        if (try @import("../strategy/native_definition.zig").identity(parsed.value.strategy_identity) != run.strategy_instance)
            return error.StrategyIdentityMismatch;
        var envelope: [control.envelope_len]u8 = undefined;
        if (parsed.value.envelope.len != envelope.len * 2) return error.InvalidEnvelope;
        _ = try std.fmt.hexToBytes(&envelope, parsed.value.envelope);
        var key_buffer: [control.key_len + 1]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_buffer);
        const key = try self.file_store.dir.readFile(self.owner.io, "native-control.key", &key_buffer);
        if (key.len != control.key_len) return error.InvalidNativeControlKey;
        const command = try control.verify(&envelope, key_buffer[0..control.key_len]);
        const shard = try self.owner.source();
        if (command.target_identity != shard.decision_domain_identity) return error.WrongDecisionDomain;
        switch (command.kind) {
            .enable_trading => {
                const host = self.host orelse return error.StrategyNotReady;
                if (try host.readyStrategy(self.owner) != run.strategy_instance) return error.StrategyNotReady;
                const books = try self.currentBooks();
                if (books[0] == null or books[1] == null) return error.TradingSafetyGateClosed;
                for (run.public_books) |book| {
                    const market = shard.canonical_market.get(book.instrument) orelse return error.TradingSafetyGateClosed;
                    if (market.mark == null) return error.TradingSafetyGateClosed;
                }
            },
            .trading_pause => {},
            else => return error.InvalidShadowControl,
        }
        const previous = shard.authority_control_barrier;
        try commitStrategyFact(self.owner, .{ .control_command = command });
        const committed = try self.owner.source();
        if (committed.authority_control_barrier == previous) return error.TradingSafetyGateClosed;
        return std.json.Stringify.valueAlloc(gpa, .{
            .barrier = committed.authoritativeBarrier(),
            .trading_authorized = committed.operational_state.effectiveTradingAuthority(),
        }, .{});
    }

    fn bindDynamic(self: *Engine, gpa: std.mem.Allocator, bytes: []const u8, strategy: u128, staging: bool, restoring: bool) ![]u8 {
        if (comptime @import("builtin").os.tag != .linux) return error.NativeStrategyUnavailable;
        const Request = struct {
            definition_identity: []const u8,
            decision_domain: []const u8,
            portfolio_identity: []const u8,
            config_version: u64,
            config_json: []const u8,
            scopes: []const strategy_authority.Authority.BookPairScope,
            shard: u32,
            package_manifest_sha256: [64]u8,
            library_sha256: [64]u8,
            library_path: []const u8,
            predecessor: ?[]const u8 = null,
            operation_identity: []const u8 = "",
            release_identity: u64 = 0,
            state_schema_version: u32 = 0,
            require_closure: bool = false,
        };
        const parsed = try std.json.parseFromSlice(Request, gpa, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const request = parsed.value;
        const identity = @import("../strategy/native_definition.zig").identity;
        const definition = try identity(request.definition_identity);
        const portfolio = try identity(request.portfolio_identity);
        const shard = try self.owner.source();
        if (!restoring and staging != (request.predecessor != null)) return error.InvalidSuccessorTransition;
        const predecessor = if (request.predecessor) |value| try identity(value) else strategy;
        const bound_strategy = if (staging) predecessor else strategy;
        const binding = shard.strategyAuthority(bound_strategy);
        if (!binding.strategy_active or binding.strategy_identity != bound_strategy or shard.strategyFenced(bound_strategy) or
            binding.portfolio_identity != portfolio or
            binding.strategy_config_version != request.config_version or
            shard.decision_domain_identity != try identity(request.decision_domain))
            return error.StrategyBindingMismatch;
        if (!staging and binding.host_activation_identity != 0) return error.StrategyBindingMismatch;
        if (restoring and request.require_closure) try shard.requireSuccessorClosure(strategy);
        if (self.owner.native_book_pair) |instance| {
            if (shard.strategyAuthority(instance.strategy).portfolio_identity == portfolio)
                return error.NativeWriterOccupied;
        }
        if (self.host) |host| {
            const hosted = host.gateway.config.authorization.strategy_identity;
            if (shard.strategyAuthority(hosted).portfolio_identity == portfolio)
                return error.NativeWriterOccupied;
        }
        const instance = try strategy_authority.Authority.bookPairBinding(shard, gpa, strategy, predecessor, request.config_json, request.scopes);
        var initial_retry: ?usize = null;
        var previous: ?*dynamic_strategy.Process = null;
        const operation = if (staging) try identity(request.operation_identity) else 0;
        if (staging and (self.dynamic_cutover != null or shard.strategyAuthority(strategy).strategy_active or
            shard.strategyFenced(strategy) or request.release_identity == 0 or request.state_schema_version == 0))
            return error.InvalidSuccessorTransition;
        for (self.dynamic.items, 0..) |process, index| {
            if (process.portfolio != portfolio or shard.strategyFenced(process.instance.strategy)) continue;
            if (staging) {
                if (process.instance.strategy == predecessor and process.status() == .Ready and
                    !process.failed() and process.definition != definition and
                    std.meta.eql(process.instance.config, instance.config) and std.meta.eql(process.instance.accounts, instance.accounts))
                    previous = process;
                continue;
            }
            const phase = process.status();
            if (phase == .Stopped and !process.restoring_binding and process.cursor < process.barrier) {
                initial_retry = index;
                break;
            }
            if (process.instance.strategy != strategy or process.definition != definition or
                process.config_version != request.config_version or
                !std.mem.eql(u8, &process.package_digest, &request.package_manifest_sha256) or
                !std.mem.eql(u8, &process.library_digest, &request.library_sha256) or
                !std.meta.eql(process.instance.config, instance.config) or
                !std.meta.eql(process.instance.accounts, instance.accounts))
                return error.NativeWriterOccupied;
            return process.view(gpa, shard);
        }
        if (staging and previous == null) return error.NativeNotReady;
        const process = try gpa.create(dynamic_strategy.Process);
        errdefer gpa.destroy(process);
        const path = try gpa.dupe(u8, request.library_path);
        errdefer gpa.free(path);
        process.* = .{
            .io = self.owner.io,
            .gpa = gpa,
            .history = undefined,
            .instance = instance,
            .portfolio = portfolio,
            .definition = definition,
            .package_digest = request.package_manifest_sha256,
            .library_digest = request.library_sha256,
            .config_version = request.config_version,
            .release = request.release_identity,
            .schema = request.state_schema_version,
            .predecessor = if (request.predecessor != null) predecessor else null,
            .restoring_binding = restoring,
            .library_path = path,
            .barrier = undefined,
            .session = .{ .fencing = shard.fencing_token, .shard = request.shard, .generation = 0 },
        };
        const response = try self.launchDynamic(process, initial_retry);
        if (previous) |old| self.dynamic_cutover = .{
            .candidate = process,
            .predecessor = old,
            .operation = operation,
        };
        return response;
    }

    fn advanceDynamicCutover(self: *Engine, gpa: std.mem.Allocator, strategy: u128, operation: u128) ![]u8 {
        const cutover = if (self.dynamic_cutover) |*value| value else return error.InvalidSuccessorTransition;
        const candidate = cutover.candidate;
        const previous = cutover.predecessor;
        if (strategy != candidate.instance.strategy or operation != cutover.operation or cutover.discarded)
            return error.InvalidSuccessorTransition;
        const shard = try self.owner.source();
        if (candidate.cutover_barrier) |barrier| {
            if (candidate.cursor >= barrier or candidate.failed()) {
                const response = try candidate.view(gpa, shard);
                self.dynamic_cutover = null;
                return response;
            }
        } else if (candidate.status() == .Ready and !candidate.failed()) {
            const predecessor = previous.instance.strategy;
            if (shard.strategyFenced(predecessor) or shard.fencing_token != candidate.session.fencing)
                return error.StrategyBindingMismatch;
            const barrier = shard.authoritativeBarrier();
            if (candidate.cursor < barrier) {
                candidate.enqueue(.{ .cursor = barrier });
            } else if (!candidate.cutover_draining) {
                if (previous.status() != .Ready or previous.failed()) return error.NativeNotReady;
                try shard.requireSuccessorClosure(predecessor);
                try commitStrategyFact(self.owner, .{ .control_command = .{
                    .command_identity = operation,
                    .content_hash = operation,
                    .target_identity = shard.decision_domain_identity,
                    .expected_version = shard.operational_state.version,
                    .expires_at = std.math.maxInt(u64),
                    .kind = .trading_pause,
                } });
                if (shard.operational_state.active_operation_identity != operation) return error.CutoverPauseNotApplied;
                candidate.cutover_draining = true;
            } else if (shard.operational_state.active_operation_identity == 0) {
                try shard.requireSuccessorClosure(predecessor);
                if (shard.operational_state.effectiveTradingAuthority() or shard.strategyAuthority(predecessor).host_activation_identity != 0)
                    return error.ConfigTransitionNotQuiesced;
                if (!cutover.checkpointed) {
                    // Keep the committed history and release the old journal tail's admission budget.
                    try self.owner.checkpointCommittedTail();
                    cutover.checkpointed = true;
                    candidate.enqueue(.{ .cursor = shard.authoritativeBarrier() });
                    return candidate.view(gpa, shard);
                }
                const selected = if (shard.active_strategy_instance == 0) shard.strategy_identity else shard.active_strategy_instance;
                if (selected != predecessor) {
                    // Use the existing Keep selection for a non-current portfolio.
                    var bytes: [16]u8 = undefined;
                    std.mem.writeInt(u128, &bytes, operation, .little);
                    var hash = std.crypto.hash.sha2.Sha256.init(.{});
                    hash.update("RingWin/StrategyTargetSelection/v1\x00");
                    hash.update(&bytes);
                    const digest = hash.finalResult();
                    try self.commitDynamicVersion(previous, std.mem.readInt(u128, digest[0..16], .little), .keep);
                    candidate.enqueue(.{ .cursor = shard.authoritativeBarrier() });
                } else {
                    try self.commitDynamicVersion(candidate, operation, .rebuild);
                    candidate.cutover_barrier = shard.authoritativeBarrier();
                    candidate.enqueue(.{ .cursor = candidate.cutover_barrier.? });
                    previous.cancel();
                }
            }
        }
        return candidate.view(gpa, shard);
    }

    fn resolveDynamicCutover(self: *Engine, gpa: std.mem.Allocator, successor: u128, predecessor: u128, operation: u128) ![]u8 {
        const shard = try self.owner.source();
        const binding = shard.strategyAuthority(successor);
        const barrier = if (binding.strategy_active and binding.strategy_identity == successor) blk: {
            const fact = shard.trace.factAt(binding.strategy_activation_fact_sequence) orelse
                return error.CutoverEvidenceUnavailable;
            if (binding.strategy_activation_identity != operation or fact.kind != .version_activated or
                !shard.strategyFenced(predecessor) or binding.portfolio_identity != shard.strategyAuthority(predecessor).portfolio_identity)
                return error.CutoverEvidenceUnavailable;
            break :blk fact.sequence;
        } else null;
        if (barrier == null and shard.strategyFenced(predecessor)) return error.CutoverEvidenceUnavailable;
        const draining = barrier != null or try self.owner.committedCutoverPause(operation);
        if (self.dynamic_cutover) |*cutover| {
            if (cutover.operation == operation and cutover.candidate.instance.strategy == successor and
                cutover.predecessor.instance.strategy == predecessor)
            {
                if (draining) cutover.predecessor.cancel();
                if (barrier) |committed| {
                    const candidate = cutover.candidate;
                    candidate.cutover_barrier = committed;
                    if (!candidate.failed() and candidate.cursor < committed)
                        candidate.enqueue(.{ .cursor = committed });
                    self.dynamic_cutover = null;
                } else {
                    cutover.candidate.cancel();
                    cutover.discarded = true;
                }
            }
        }
        return std.json.Stringify.valueAlloc(gpa, .{
            .cutover_draining = draining,
            .cutover_barrier = barrier,
        }, .{ .emit_nonportable_numbers_as_strings = true });
    }

    fn commitDynamicVersion(self: *Engine, process: *const dynamic_strategy.Process, operation: u128, transition: @FieldType(trading.VersionActivationEvent, "transition")) !void {
        const shard = try self.owner.source();
        const generation = shard.release_generation + 1;
        try commitStrategyFact(self.owner, .{ .version_activation = .{
            .activation_identity = operation,
            .generation = generation,
            .old_release = shard.active_release,
            .new_release = if (transition == .keep and shard.active_release != 0) shard.active_release else process.release,
            .old_strategy_instance = shard.active_strategy_instance,
            .new_strategy_instance = process.instance.strategy,
            .strategy_definition = process.definition,
            .parameter_version = process.config_version,
            .state_schema_version = process.schema,
            .transition = transition,
            .barrier = shard.authoritativeBarrier() + 1,
            .canonical_state_digest = shard.canonicalStateDigest(),
        } });
        if (shard.release_generation != generation or shard.active_strategy_instance != process.instance.strategy)
            return error.VersionActivationNotApplied;
    }

    fn recoverDynamic(self: *Engine, gpa: std.mem.Allocator, strategy: u128, require_closure: bool) ![]u8 {
        if (comptime @import("builtin").os.tag != .linux) return error.NativeStrategyUnavailable;
        for (self.dynamic.items, 0..) |previous, index| {
            if (previous.instance.strategy != strategy) continue;
            if (self.dynamic_cutover) |cutover|
                if (cutover.predecessor == previous or cutover.candidate == previous) return error.CutoverInProgress;
            if (previous.status() != .Stopped) return error.NativeStrategyNotStopped;
            try self.revokeInactiveDynamic(previous);
            const shard = try self.owner.source();
            if (require_closure) try shard.requireSuccessorClosure(strategy);
            const binding = shard.strategyAuthority(strategy);
            if (!binding.strategy_active or shard.strategyFenced(strategy) or binding.host_activation_identity != 0 or
                binding.portfolio_identity != previous.portfolio or binding.strategy_config_version != previous.config_version)
                return error.StrategyBindingMismatch;

            const process = try gpa.create(dynamic_strategy.Process);
            errdefer gpa.destroy(process);
            const path = try gpa.dupe(u8, previous.library_path);
            errdefer gpa.free(path);
            process.* = .{
                .io = previous.io,
                .gpa = gpa,
                .history = undefined,
                .instance = previous.instance,
                .portfolio = previous.portfolio,
                .definition = previous.definition,
                .package_digest = previous.package_digest,
                .library_digest = previous.library_digest,
                .config_version = previous.config_version,
                .release = previous.release,
                .schema = previous.schema,
                .predecessor = previous.predecessor,
                .library_path = path,
                .barrier = undefined,
                .session = .{ .fencing = shard.fencing_token, .shard = previous.session.shard, .generation = 0 },
                .restoring_binding = true,
            };
            return self.launchDynamic(process, index);
        }
        return error.NativeStrategyUnavailable;
    }

    fn launchDynamic(self: *Engine, process: *dynamic_strategy.Process, replace: ?usize) ![]u8 {
        const shard = try self.owner.source();
        const barrier = shard.authoritativeBarrier();
        process.history = try self.file_store.pinCommittedReplay(self.owner.io, self.owner.stream, barrier);
        process.barrier = barrier;
        process.queued_cursor = barrier;
        process.session.generation = @max(barrier, self.dynamic_generation + 1);
        const gpa = process.gpa;
        const response = try process.view(gpa, shard);
        errdefer gpa.free(response);
        if (replace == null) try self.dynamic.ensureUnusedCapacity(gpa, 1);
        try process.start();
        if (replace) |index| {
            const previous = self.dynamic.items[index];
            self.dynamic.items[index] = process;
            previous.close();
        } else self.dynamic.appendAssumeCapacity(process);
        self.dynamic_generation = process.session.generation;
        self.owner.committed_observer = .{ .context = self, .notify = observeDynamic };
        return response;
    }

    fn observeDynamic(context: *anyopaque, shard: *const trading.TradingShard, input: *const trading.CanonicalEvent) void {
        const self: *Engine = @ptrCast(@alignCast(context));
        for (self.dynamic.items) |process| process.observe(shard, input);
    }

    fn controlDynamic(self: *Engine, gpa: std.mem.Allocator, process: *dynamic_strategy.Process, bytes: []const u8) ![]u8 {
        const parsed = try std.json.parseFromSlice(struct { envelope: []const u8 }, gpa, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        var envelope: [control.envelope_len]u8 = undefined;
        if (parsed.value.envelope.len != envelope.len * 2) return error.InvalidEnvelope;
        _ = try std.fmt.hexToBytes(&envelope, parsed.value.envelope);
        var key_buffer: [control.key_len + 1]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_buffer);
        const key = try self.file_store.dir.readFile(self.owner.io, "native-control.key", &key_buffer);
        if (key.len != control.key_len) return error.InvalidNativeControlKey;
        const command = try control.verify(&envelope, key[0..control.key_len]);
        const shard = try self.owner.source();
        if (command.target_identity != shard.decision_domain_identity) return error.WrongDecisionDomain;
        switch (command.kind) {
            .enable_trading => {
                if (self.dynamic_cutover) |cutover|
                    if (cutover.candidate == process or (cutover.candidate.cutover_draining and !cutover.discarded))
                        return error.CutoverInProgress;
                if (process.status() != .Ready or process.failed() or process.activation != null or
                    process.cursor < (process.cutover_barrier orelse 0))
                    return error.NativeNotReady;
                const strategy = process.instance.strategy;
                const binding = shard.strategyAuthority(strategy);
                if (!binding.strategy_active or shard.strategyFenced(strategy) or binding.portfolio_identity != process.portfolio or
                    binding.strategy_config_version != process.config_version or binding.host_activation_identity != 0 or
                    shard.fencing_token != process.session.fencing) return error.StrategyBindingMismatch;
                // A recovered strategy can still have the previous session's full journal tail.
                if (process.restoring_binding) try self.owner.checkpointCommittedTail();
                if (!shard.pairTradingScopeBound(strategy))
                    try commitStrategyFact(self.owner, .{ .pair_trading_scope_bound = strategy });
                if (process.predecessor) |predecessor| {
                    // Retain only the predecessor's enabled instrument scope. Pair approval
                    // and Host activation still require the successor's own identities.
                    for (process.instance.accounts, [_]u128{ process.instance.config.buy.instrument, process.instance.config.sell.instrument }) |account, instrument| {
                        const entry = shard.pairInstrument(account, instrument).?;
                        const scope = entry.tradingAuthorization(strategy);
                        if (scope.version != 1 or scope.enabled or !entry.tradingAuthorization(predecessor).enabled) continue;
                        try commitScopedStrategyFact(self.owner, account, .{ .instrument_trading_authorization = .{
                            .strategy_identity = strategy,
                            .exchange_account = account,
                            .instrument = instrument,
                            .strategy_activation_identity = binding.strategy_activation_identity,
                            .config_version = binding.strategy_config_version,
                            .expected_version = scope.version,
                            .enabled = true,
                        } });
                    }
                }
                const previous_control = shard.authority_control_barrier;
                try commitStrategyFact(self.owner, .{ .control_command = command });
                if (shard.authority_control_barrier == previous_control or !shard.operational_state.effectiveTradingAuthority())
                    return error.TradingSafetyGateClosed;
                const identity = if (binding.host_activation_seen)
                    try shard.nextHostActivationIdentityForStrategy(strategy)
                else
                    binding.strategy_activation_identity;
                try commitStrategyFact(self.owner, .{ .host_activated = .{
                    .strategy_identity = strategy,
                    .config_version = process.config_version,
                    .activation_identity = identity,
                    .activation_barrier = shard.authoritativeBarrier(),
                    .session = process.session,
                    .state_digest = shard.canonicalStateDigest(),
                } });
                const activation = try self.owner.appliedHostActivation(strategy);
                process.activation = activation;
                process.enqueue(.{ .cursor = activation.fact_sequence });
            },
            .trading_pause, .stop_keep_positions, .kill_switch => {
                try commitStrategyFact(self.owner, .{ .control_command = command });
                try self.revokeInactiveDynamic(process);
            },
            else => return error.UnsupportedNativeControl,
        }
        return process.view(gpa, shard);
    }

    fn revokeInactiveDynamic(self: *Engine, process: *dynamic_strategy.Process) !void {
        const activation = process.activation orelse return;
        const strategy = process.instance.strategy;
        const shard = try self.owner.source();
        const binding = shard.strategyAuthority(strategy);
        if (binding.host_activation_identity != activation.authorization.activation_identity or
            !std.meta.eql(binding.host_activation_session, process.session))
        {
            process.activation = null;
            return;
        }
        const reason: HostRevocationReason = if (process.failed())
            .strategy_process_fault
        else if (shard.fencing_token != process.session.fencing or !binding.strategy_active or shard.strategyFenced(strategy) or
            binding.strategy_config_version != process.config_version or !shard.operational_state.effectiveTradingAuthority())
            .control
        else
            return;
        try commitStrategyFact(self.owner, .{ .host_activation_revoked = .{
            .strategy_identity = strategy,
            .activation_identity = activation.authorization.activation_identity,
            .reason = reason,
        } });
        process.activation = null;
    }

    fn pumpDynamic(self: *Engine, process: *dynamic_strategy.Process) !void {
        try self.revokeInactiveDynamic(process);
        if (process.status() != .Ready or process.backlog_full) return;
        const completed = process.take() orelse return;
        if (process.failed()) return self.revokeInactiveDynamic(process);
        if (completed.sequence == 0) return;
        const activation = process.activation orelse {
            process.suppressed_candidates += 1;
            return;
        };
        if (completed.delivery.cursor <= activation.fact_sequence) {
            process.suppressed_candidates += 1;
            return;
        }
        const shard = try self.owner.source();
        if (completed.delivery.cursor > shard.authoritativeBarrier()) return;
        var instance = process.instance;
        instance.cursor = completed.delivery.cursor;
        instance.activation = activation.authorization.activation_identity;
        const prices = [2]@import("../model/canonical_event.zig").InstrumentPrice{ completed.delivery.prices[0].?, completed.delivery.prices[1].? };
        var payload = (try instance.candidate(shard, .{ .sequence = completed.sequence, .prices = prices })) orelse return;
        if (std.Io.Clock.awake.now(self.owner.io).nanoseconds - completed.delivery.published_ns > strategy_gateway.stale_intent_ns)
            payload.external_intent_group.rejection = .stale;
        try self.owner.submitNativeCandidate(payload, completed.delivery.times.?);
    }

    pub fn sourceIndex(self: *const Engine, source: RecoverySource) ?u5 {
        for (self.sources[0..self.source_count], 0..) |expected, index|
            if (std.meta.eql(source, expected)) return @intCast(index);
        return null;
    }

    pub fn finishSource(self: *Engine, index: u5, sweep: RecoverySweep) !void {
        if (sweep.last_event == 0 or sweep.last_raw > sweep.raw_barrier or sweep.raw_barrier == 0)
            return error.IncompleteVenueRecovery;
        // A regressed or incomplete replay must not exclude an already committed event.
        const shard = try self.owner.source();
        for (shard.canonical_ingress_cursors[0..shard.canonical_ingress_cursor_count]) |cursor| {
            if (cursor.identity.stream == sweep.source.session and cursor.identity.sequence > sweep.last_event)
                return error.IncompleteVenueRecovery;
        }
        const recovered_sources = self.recovered_sources | (@as(u32, 1) << index);
        if (@popCount(recovered_sources) == self.source_count) {
            if (self.owner.hasPendingCheckpoint()) return error.IncompleteVenueRecovery;
            try self.owner.completeIngressRecovery();
        }
        self.recovered_sources = recovered_sources;
    }

    pub fn startHost(self: *Engine, init: std.process.Init, generation: u64) void {
        if (self.config.value.strategy_host) |configured| {
            var config = configured;
            config.expected_strategy_manifest = self.shadow_strategy_manifest;
            const checkpoints: ?strategy_host.CheckpointScope = if (self.public_manifest) |manifest|
                .{ .files = self.file_store.hostCheckpoints(), .deployment = manifest.deployment_identity }
            else
                null;
            self.host = strategy_host.Host.startAsync(init, self.owner, generation, config, checkpoints) catch |err| {
                std.log.warn("strategy_host_start: generation={d} error={s}", .{ generation, @errorName(err) });
                return;
            };
        }
    }

    pub fn pumpHost(self: *Engine) !void {
        while (true) {
            const previous = self.funding_row;
            try self.settleShadowFunding();
            if (previous == self.funding_row) break;
        }
        try self.closeShadowCycle();
        if (self.host) |host| try host.poll(self.owner);
        for (self.dynamic.items) |process| self.pumpDynamic(process) catch |err|
            std.log.err("native strategy at decision barrier {d}: {s}", .{ self.owner.shard.authoritativeBarrier(), @errorName(err) });
        if (self.dynamic_cutover) |cutover| {
            if (cutover.discarded and cutover.candidate.status() == .Stopped) {
                const index = std.mem.indexOfScalar(*dynamic_strategy.Process, self.dynamic.items, cutover.candidate).?;
                _ = self.dynamic.swapRemove(index);
                self.dynamic_cutover = null;
                cutover.candidate.close();
            }
        }
        if ((self.native != null or self.dynamic.items.len != 0) and !self.owner.ingressRecoveryPending()) {
            if ((try self.owner.source()).tradingPauseProgress()) |progress|
                try commitStrategyFact(self.owner, .{ .lifecycle_progress = progress });
        }
    }

    fn closeShadowCycle(self: *Engine) !void {
        const manifest = self.public_manifest orelse return;
        const shard = try self.owner.source();
        if (self.owner.hasPendingCheckpoint()) return;
        if (manifest.parsed.value.funding_schedule) |schedule| {
            const utc: u64 = @intCast(std.Io.Clock.real.now(self.owner.io).nanoseconds);
            if (self.funding_row < schedule.settlements.len and utc >= schedule.at(schedule.settlements[self.funding_row].slot)) return;
        }
        const strategy = manifest.parsed.value.strategy_instance;
        for (shard.oms.orders[0..shard.oms.order_count]) |order| {
            if (order.strategy_instance == strategy and order.state != .filled and
                order.state != .canceled and order.state != .rejected) return;
        }
        for (shard.cycles.records[0..shard.cycles.count]) |cycle| {
            if (cycle.strategy != strategy) continue;
            for (cycle.members[0..cycle.count]) |member| {
                const account = shard.accountState(member.account) orelse return error.RunManifestMismatch;
                const portfolio = account.economic_projection.portfolioLayer(cycle.portfolio) orelse return error.RunManifestMismatch;
                if (portfolio.instrumentPosition(member.instrument)) |position| {
                    if (position.position.quantity != 0 or position.spot_asset_atoms != 0) break;
                }
            } else {
                const proof = shard.qualifyCycleClosure(strategy, cycle.first_sequence) catch |err| switch (err) {
                    error.CycleNotClosed, error.CycleResidual => continue,
                    else => return err,
                };
                try commitStrategyFact(self.owner, .{ .cycle_closed = proof });
                break;
            }
        }
    }

    fn settleShadowFunding(self: *Engine) !void {
        const manifest = self.public_manifest orelse return;
        const run = manifest.parsed.value;
        const schedule = run.funding_schedule orelse return;
        if (self.funding_row == schedule.settlements.len) return;
        const row = schedule.settlements[self.funding_row];
        const utc: u64 = @intCast(std.Io.Clock.real.now(self.owner.io).nanoseconds);
        const settlement_time = schedule.at(row.slot);
        if (utc < settlement_time) return;
        const shard = try self.owner.source();
        const configured = for (run.accounts) |account| {
            if (account.venue != 21) continue;
            for (account.rules) |rule| {
                if (rule.instrument == schedule.instrument) break;
            } else continue;
            break account;
        } else unreachable;
        const account = shard.accountState(configured.identity).?;
        const economics = &account.economic_projection;
        const instrument = shard.pairInstrument(configured.identity, schedule.instrument).?;
        if (account.economic_baseline_utc_ns == 0) return;
        if (settlement_time <= account.economic_baseline_utc_ns) {
            self.funding_row += 1;
            return;
        }
        // Use the settlement's original time after all potentially competing IOC
        // reports and fills are known. An unresolved order leaves this slot open.
        for (shard.oms.orders[0..shard.oms.order_count]) |order| {
            if (order.instrument != schedule.instrument) continue;
            const view = try @import("production_cycle_projection.zig").orderView(shard, order);
            if (view.reserved_atoms != 0 or view.possible_lots != 0 or
                (view.state != .filled and view.state != .canceled and view.state != .rejected)) return;
        }
        const identity = (@as(u64, 1) << 63) | @as(u64, row.slot);
        for (economics.applied_fundings[0..economics.applied_funding_count]) |funding| {
            if (funding.funding.identity == identity) {
                self.funding_row += 1;
                return;
            }
        }
        var lots: i128 = 0;
        for (economics.applied_fills[0..economics.applied_fill_count]) |fill| {
            const source = fill.source.canonical_fill orelse continue;
            if (source.instrument != schedule.instrument) continue;
            const fill_time = source.venue_fill_time_utc_ns orelse return;
            if (fill_time >= settlement_time) continue;
            lots = try std.math.add(i128, lots, if (source.side == .buy) source.quantity.lots else -source.quantity.lots);
        }
        if (lots != 0) {
            const units = instrument.rules;
            const rate = try canonical.Decimal.parse(row.rate);
            const numerator = -@as(i512, lots) * @as(i512, row.mark_ticks) * instrument.margin.price_tick_atoms * units.quantity_numerator * rate.coefficient;
            const denominator = @as(i512, units.quantity_denominator) * std.math.pow(i512, 10, rate.scale);
            const amount = std.math.cast(i128, @divFloor(numerator, denominator)) orelse return error.InvalidFundingAmount;
            const stream = try run.factStream(configured.identity);
            const sequence = shard.authoritativeBarrier() + 1;
            var digest: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&digest, row.evidence_sha256);
            try commitCanonical(self.owner, .{
                .envelope = .{
                    .event_type = @intFromEnum(canonical.EventType.funding_settlement),
                    .schema_version = canonical.schema_version,
                    .identity = .{ .stream = stream, .sequence = sequence },
                    .source_fact_identity = identity,
                    .scope = .account,
                    .venue = configured.venue,
                    .exchange_account = configured.identity,
                    .instrument = schedule.instrument,
                    .asset = configured.settlement_asset,
                    .source_stream = stream,
                    .source_sequence = sequence,
                    .adapter_session = instrument.capability.?.adapter_session,
                    .times = .{
                        .source_utc_ns = settlement_time,
                        .receive_utc_ns = utc,
                        .audit_utc_ns = utc,
                        .monotonic_ns = @intCast(std.Io.Clock.awake.now(self.owner.io).nanoseconds),
                    },
                    .raw_evidence = .{ .stream = stream, .sequence = @as(u64, row.slot) + 1, .digest = digest },
                },
                .event = .{ .funding_settlement = .{
                    .identity = identity,
                    .exchange_account = configured.identity,
                    .instrument = schedule.instrument,
                    .rules_version = instrument.rules.version,
                    .venue_bill_id = identity,
                    .amount = .{ .asset = configured.settlement_asset, .atoms = amount },
                    .settlement_time_utc_ns = settlement_time,
                } },
            });
        }
        self.funding_row += 1;
    }

    pub fn dynamicPending(self: *const Engine) bool {
        for (self.dynamic.items) |process| {
            if (process.status() != .Stopped or process.activation != null) return true;
        }
        return false;
    }

    pub fn readAuthority(self: *const Engine, gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
        const Selector = struct { operation: []const u8 };
        const request = try std.json.parseFromSlice(Selector, gpa, bytes, .{ .ignore_unknown_fields = true });
        defer request.deinit();
        if (std.mem.eql(u8, request.value.operation, "preview_shadow_pair"))
            return approvePairScoped(self.owner, gpa, bytes, self, true);
        if (std.mem.eql(u8, request.value.operation, "shadow_market")) {
            if (self.public_book_age_ns == 0) return error.LiveBookRunRequired;
            const books = try self.currentBooks();
            const shard = try self.owner.source();
            const run = self.public_manifest.?.parsed.value;
            const utc: u64 = @intCast(std.Io.Clock.real.now(self.owner.io).nanoseconds);
            const schedule = run.funding_schedule;
            const due = if (schedule) |funding| if (utc < funding.first_utc_ns) 0 else @min(funding.slot_count, (utc - funding.first_utc_ns) / funding.period_ns + 1) else 0;
            return std.json.Stringify.valueAlloc(gpa, .{
                .barrier = shard.authoritativeBarrier(),
                .trading_control_version = shard.operational_state.version,
                .scope = run.public_books,
                .books = books,
                .status = if (books[0] != null and books[1] != null) "ready" else "awaiting_fresh_depth",
                .latency_profile = run.latency_profile,
                .funding = .{
                    .first_utc_ns = if (schedule) |funding| funding.first_utc_ns else null,
                    .through_utc_ns = if (schedule) |funding| funding.at(funding.slot_count) else null,
                    .due_slots = due,
                    .covered_due_slots = self.funding_row,
                    .status = if (schedule == null or utc < schedule.?.first_utc_ns or utc >= schedule.?.at(schedule.?.slot_count))
                        "outside_coverage"
                    else if (self.funding_row < due)
                        "incomplete"
                    else
                        "covered_through_current_slot",
                },
            }, .{ .emit_nonportable_numbers_as_strings = true });
        }
        if (std.mem.eql(u8, request.value.operation, "shadow_dispatch")) {
            if (self.public_book_age_ns == 0) return error.LiveBookRunRequired;
            const shard = try self.owner.source();
            const latency = self.public_manifest.?.parsed.value.latency_profile;
            const now: u64 = @intCast(std.Io.Clock.awake.now(self.owner.io).nanoseconds);
            const books = try self.currentBooks();
            if (books[0] == null or books[1] == null)
                return std.json.Stringify.valueAlloc(gpa, .{ .command_ids = [_]u64{}, .status = "awaiting_fresh_depth" }, .{});
            if (!shard.operational_state.effectiveTradingAuthority())
                return std.json.Stringify.valueAlloc(gpa, .{ .command_ids = [_]u64{}, .status = "trading_disabled" }, .{});
            var ids: [canonical.max_order_commands_per_batch]u64 = undefined;
            var instruments: [canonical.max_order_commands_per_batch]u128 = undefined;
            var count: usize = 0;
            for (shard.oms.command_history[0..shard.oms.command_history_count]) |command| {
                const order = shard.oms.orderById(command.order_id) orelse continue;
                if (order.revision != command.revision or order.dispatch_submitted) continue;
                if (order.state != switch (command.operation) {
                    .place => trading.oms.OrderState.pending_submit,
                    .amend => trading.oms.OrderState.pending_amend,
                    .cancel => trading.oms.OrderState.pending_cancel,
                }) continue;
                if (latency.venue_arrival_ns != 0 and command.operation == .place) {
                    const instrument = shard.pairInstrument(order.exchange_account, order.instrument) orelse continue;
                    const capability = instrument.capability orelse continue;
                    const admitted_at = command.authority.dispatch_deadline_monotonic_ns -| capability.max_dispatch_age_ns;
                    if (now < admitted_at +| latency.venue_arrival_ns) continue;
                }
                if (std.mem.indexOfScalar(u128, instruments[0..count], command.instrument) != null) continue;
                ids[count] = command.command_id;
                instruments[count] = command.instrument;
                count += 1;
                if (count == ids.len) break;
            }
            return std.json.Stringify.valueAlloc(gpa, .{
                .command_ids = ids[0..count],
                .receipt_visibility_ns = latency.receipt_visibility_ns,
            }, .{});
        }
        const ready_strategy = if (self.host) |host| try host.readyStrategy(self.owner) else null;
        if (self.public_manifest != null and std.mem.eql(u8, request.value.operation, "strategy_instances"))
            return readStrategyInstances(gpa, try self.owner.source(), ready_strategy, self.public_manifest);
        return readStrategyAuthorityScoped(self.owner, gpa, bytes, ready_strategy, self.public_manifest);
    }

    pub fn mutatePairApproval(self: *Engine, gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
        return changePairApprovalScoped(self.owner, gpa, bytes, self);
    }

    pub fn close(self: Engine, init: std.process.Init) void {
        if (self.public_manifest) |manifest| manifest.parsed.deinit();
        if (self.host) |host| host.close(init);
        for (self.dynamic.items) |process| process.close();
        init.gpa.free(self.dynamic.allocatedSlice());
        if (self.native) |native| {
            std.crypto.secureZero(u8, &native.key);
            init.gpa.destroy(native);
        }
        self.config.deinit();
        init.gpa.destroy(self.owner);
        self.file_store.close(init.io);
        init.gpa.destroy(self.file_store);
    }
};

pub fn recover(owner: *Owner, store: durable.Store, io: std.Io, decision_stream: u64, digest: [32]u8) !void {
    try Owner.recoverInto(owner, store, io, .{ .domain = .decision_log, .id = decision_stream });
    errdefer owner.closeAdmission();
    const shard = try owner.source();
    if (!shard.deployment.sealed or shard.decision_domain_identity == 0) return error.DeploymentConfigurationRequired;
    try owner.pinDeploymentDigest(digest);
    if (owner.hasPendingCheckpoint()) try owner.checkpoint();
}

pub const RecoverySweep = struct {
    source: RecoverySource,
    raw_barrier: u64,
    last_raw: u64 = 0,
    last_event: u64 = 0,

    committed: std.AutoHashMapUnmanaged(u64, [32]u8) = .empty,

    pub fn deinit(self: *RecoverySweep, allocator: std.mem.Allocator) void {
        self.committed.deinit(allocator);
    }

    pub fn loadCommitted(self: *RecoverySweep, owner: *const Owner, allocator: std.mem.Allocator) !void {
        const shard = try owner.source();
        for (shard.canonical_ingress_cursors[0..shard.canonical_ingress_cursor_count]) |cursor| {
            if (cursor.identity.stream == self.source.session) break;
        } else return;

        const Index = struct {
            sweep: *RecoverySweep,
            allocator: std.mem.Allocator,

            fn segment(ptr: *anyopaque, segment_reader: journal.Reader) !void {
                const index: *@This() = @ptrCast(@alignCast(ptr));
                var reader = segment_reader;
                while (true) switch (try reader.next()) {
                    .end => return,
                    .record => |record| {
                        if (record.flags & journal.input_flag == 0) continue;
                        const input = try trading.decodeStableInput(record);
                        if (input != .venue or input.venue.envelope.identity.stream != index.sweep.source.session) continue;
                        var buffer: [codec.max_encoded_len]u8 = undefined;
                        const hash = frameDigest(try codec.encode(&buffer, input.venue));
                        const entry = try index.sweep.committed.getOrPut(index.allocator, input.venue.envelope.identity.sequence);
                        if (entry.found_existing and !std.mem.eql(u8, entry.value_ptr, &hash))
                            return error.ConflictingCanonicalIdentity;
                        entry.value_ptr.* = hash;
                    },
                };
            }
        };
        var index: Index = .{ .sweep = self, .allocator = allocator };
        try owner.replayCommittedSegments(.{ .ptr = &index, .consume_fn = Index.segment });
    }

    pub fn apply(self: *RecoverySweep, owner: *Owner, frame: []const u8) !void {
        const event = try codec.decode(frame);
        const envelope = event.envelope;
        const raw = envelope.raw_evidence;
        if (envelope.venue != self.source.venue or envelope.identity.stream != self.source.session or
            envelope.adapter_session != self.source.session or raw.stream != self.source.raw_stream or
            raw.sequence == 0 or raw.sequence < self.last_raw or raw.sequence > self.raw_barrier or
            std.mem.allEqual(u8, &raw.digest, 0) or
            envelope.identity.sequence != try std.math.add(u64, self.last_event, 1))
            return error.InvalidVenueRecoveryFrame;
        if (self.committed.get(envelope.identity.sequence)) |hash| {
            if (!std.mem.eql(u8, &hash, &frameDigest(frame))) return error.ConflictingCanonicalIdentity;
        } else try commitCanonical(owner, event);
        self.last_raw = raw.sequence;
        self.last_event = envelope.identity.sequence;
    }
};

fn frameDigest(frame: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(frame, &digest, .{});
    return digest;
}

fn commitCanonical(owner: *Owner, event: @import("../model/canonical_event.zig").EventRecord) !void {
    const before = (try owner.source()).authoritativeBarrier();
    _ = owner.apply(.{ .venue = event }) catch |err| {
        const shard = owner.source() catch return err;
        for (shard.trace.factsAfter(before) catch return err) |fact| {
            if (fact.kind == .canonical_market_invalidated) return;
        }
        return err;
    };
}

/// The upstream role retains the input in its durable capture until this
/// operation returns a committed decision barrier.
pub fn ingest(owner: *Owner, frame: []const u8) !u64 {
    if (frame.len == 0 or frame.len > max_input_bytes) return error.InvalidCanonicalFrame;
    const event = try codec.decode(frame);
    try commitCanonical(owner, event);
    return (try owner.source()).authoritativeBarrier();
}

pub fn revokeHosts(owner: *Owner) !void {
    const shard = try owner.source();
    var cursor: usize = 0;
    while (cursor <= shard.portfolio_authority_count) : (cursor += 1) {
        const authority = if (cursor == 0)
            shard.strategyAuthority(shard.strategy_identity)
        else
            shard.portfolio_authorities[cursor - 1];
        if (authority.host_activation_identity == 0) continue;
        _ = try owner.apply(.{ .core = .{
            .identity = try std.math.add(u64, shard.authoritativeBarrier(), 1),
            .payload = .{ .host_activation_revoked = .{
                .strategy_identity = authority.strategy_identity,
                .activation_identity = authority.host_activation_identity,
                .reason = .control,
            } },
        } });
    }
}

pub const max_authority_bytes = 256 * 1024;

const PairApproval = struct {
    operation: enum { approve_pair, preview_shadow_pair },
    identity: u128,
    strategy: u128,
    portfolio: u128,
    expected_version: u64,
    legs: [2]struct {
        venue: u64,
        environment: @FieldType(pair.Leg, "environment"),
        instrument: u128,
        product: @FieldType(trading.InstrumentEntry, "product"),
        base_asset: u64,
        settlement_asset: u64,
        account: ?u128 = null,
        base_scale: ?u8 = null,
        settlement_scale: ?u8 = null,
        rules_version: ?u32 = null,
    },
    direction: i8,
    mode: pair.Mode,
    shadow: ?struct {
        run: canonical.SimulationRunIdentity,
        deployment: u128,
        config_version: u64,
    } = null,
};

fn validateShadowPair(engine: ?*const Engine, shard: *const trading.TradingShard, selection: PairApproval, request: pair.Request) !void {
    const target = selection.shadow orelse return error.ShadowDeploymentRequired;
    const active = engine orelse return error.ShadowDeploymentRequired;
    const manifest = active.public_manifest orelse return error.LiveBookRunRequired;
    const run = manifest.parsed.value;
    if (target.run != run.simulation_run_identity or target.deployment != manifest.deployment_identity or
        request.strategy != run.strategy_instance or request.portfolio != run.portfolio or
        request.config_version != target.config_version) return error.ShadowDeploymentMismatch;
    if (request.mode != .taker_taker) return error.ShadowGatewayRequiresDualIoc;
    const host = active.host orelse return error.ShadowStrategyRouteUnavailable;
    const configured = host.shadow_pair orelse return error.ShadowStrategyRouteUnavailable;
    if (host.metadata.strategy_instance != request.strategy or host.metadata.strategy_config_version != request.config_version or
        configured.direction != request.direction) return error.ShadowStrategyRouteMismatch;
    for (request.legs, configured.legs, selection.legs, 0..) |leg, scope, selected, index| {
        if (leg.environment != .simulation or !run.permitsRoute(request.portfolio, leg.account, leg.venue, leg.instrument, leg.rules_version))
            return if (index == 0) error.ShadowGatewayFirstLegMismatch else error.ShadowGatewaySecondLegMismatch;
        const book = for (run.public_books) |book| {
            if (book.venue == leg.venue and book.instrument == leg.instrument and book.version == leg.rules_version) break book;
        } else return if (index == 0) error.ShadowGatewayFirstLegMismatch else error.ShadowGatewaySecondLegMismatch;
        const rules = shard.pairInstrument(leg.account, leg.instrument).?;
        const unit = std.math.pow(i128, 10, configured.base_scale);
        if (leg.venue != scope.venue or leg.account != scope.account or leg.instrument != scope.instrument or
            leg.rules_version != scope.rules_version or selected.product != scope.product or
            selected.base_asset != scope.base_asset or selected.settlement_asset != scope.quote_asset or
            selected.base_scale != configured.base_scale or selected.settlement_scale != scope.quote_scale or
            !scope.quote_atoms_per_base_atom.matches(rules.margin.price_tick_atoms, unit) or
            !scope.base_atoms_per_lot.matches(@as(i384, rules.rules.quantity_numerator) * unit, rules.rules.quantity_denominator) or
            book.minimum_lots != scope.minimum_lots or book.minimum_notional_atoms != scope.minimum_notional_atoms)
            return if (index == 0) error.ShadowStrategyFirstLegMismatch else error.ShadowStrategySecondLegMismatch;
    }
}

fn resolvePairApproval(shard: *const trading.TradingShard, selection: PairApproval) !pair.Request {
    const authority = shard.strategyAuthority(selection.strategy);
    if (!authority.strategy_active or authority.strategy_identity != selection.strategy or
        authority.portfolio_identity != selection.portfolio or shard.strategyFenced(selection.strategy))
        return error.InvalidPairStrategy;
    var legs: [2]pair.Leg = undefined;
    const assets = shard.activatedAssets();
    for (selection.legs, &legs, 0..) |selected, *leg, index| {
        var match: ?pair.Leg = null;
        for (shard.deployment.accounts[0..shard.deployment.account_count]) |account| {
            if (account.venue != selected.venue or account.environment != selected.environment or
                (selected.account != null and selected.account != account.identity) or
                shard.deployment.owner(account.identity, selected.instrument) != shard.decision_domain_identity) continue;
            const entry = shard.pairInstrument(account.identity, selected.instrument) orelse continue;
            if (entry.venue != selected.venue or entry.product != selected.product or entry.rules.base_asset != selected.base_asset or
                entry.rules.settlement_asset != selected.settlement_asset or
                (selected.rules_version != null and selected.rules_version != entry.rules.version) or
                shard.deployment.portfolioSliceLimit(account.identity, entry.rules.settlement_asset, selection.portfolio) == null) continue;
            if (selected.base_scale) |scale| {
                const asset = assets.get(selected.base_asset) orelse continue;
                if (asset.definition.atomic_scale != scale) continue;
            }
            if (selected.settlement_scale) |scale| {
                const asset = assets.get(selected.settlement_asset) orelse continue;
                if (asset.definition.atomic_scale != scale) continue;
            }
            if (match != null) return if (index == 0) error.AmbiguousPairFirstLeg else error.AmbiguousPairSecondLeg;
            match = .{ .venue = account.venue, .environment = account.environment, .account = account.identity, .instrument = entry.instrument, .rules_version = entry.rules.version };
        }
        leg.* = match orelse return if (index == 0) error.UnmappedPairFirstLeg else error.UnmappedPairSecondLeg;
    }
    return .{
        .identity = selection.identity,
        .strategy = selection.strategy,
        .portfolio = selection.portfolio,
        .activation = authority.strategy_activation_identity,
        .config_version = authority.strategy_config_version,
        .expected_version = selection.expected_version,
        .legs = legs,
        .direction = selection.direction,
        .mode = selection.mode,
        .enabled = true,
    };
}

fn pairOutcome(gpa: std.mem.Allocator, identity: u128, status: []const u8, reason: ?[]const u8) ![]u8 {
    var id: [39]u8 = undefined;
    return std.json.Stringify.valueAlloc(gpa, .{ .identity = try std.fmt.bufPrint(&id, "{d}", .{identity}), .status = status, .reason = reason }, .{});
}

fn pairReceipt(gpa: std.mem.Allocator, record: pair.Record, manifest: ?shadow_run.Loaded) ![]u8 {
    var id: [39]u8 = undefined;
    var version: [20]u8 = undefined;
    var barrier: [20]u8 = undefined;
    var deployment: [39]u8 = undefined;
    var config: [20]u8 = undefined;
    var run: [20]u8 = undefined;
    const scope: ?struct { run: []const u8, deployment: []const u8, config_version: []const u8 } = if (manifest) |loaded| .{
        .run = try std.fmt.bufPrint(&run, "{d}", .{loaded.parsed.value.simulation_run_identity}),
        .deployment = try std.fmt.bufPrint(&deployment, "{d}", .{loaded.deployment_identity}),
        .config_version = try std.fmt.bufPrint(&config, "{d}", .{record.request.config_version}),
    } else null;
    return std.json.Stringify.valueAlloc(gpa, .{
        .identity = try std.fmt.bufPrint(&id, "{d}", .{record.request.identity}),
        .status = "accepted",
        .core_version = try std.fmt.bufPrint(&version, "{d}", .{record.version}),
        .barrier = try std.fmt.bufPrint(&barrier, "{d}", .{record.barrier}),
        .pair = strategy_authority.pairListEntry(record.request),
        .shadow = scope,
    }, .{});
}

const PairMutation = enum { approve_pair, revoke_pair };
const PairRevocation = struct {
    operation: PairMutation,
    identity: u128,
    strategy: u128,
    portfolio: u128,
};

fn revocationRecord(shard: *const trading.TradingShard, index: usize) ?pair.Record {
    const receipt = shard.pairRevocationReceipt(index) orelse return null;
    return .{
        .request = shard.pair_authorizations.records[index].request,
        .version = receipt.version,
        .barrier = receipt.barrier,
    };
}

pub fn changePairApproval(owner: *Owner, gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    return changePairApprovalScoped(owner, gpa, bytes, null);
}

fn changePairApprovalScoped(owner: *Owner, gpa: std.mem.Allocator, bytes: []const u8, engine: ?*const Engine) ![]u8 {
    const header = try std.json.parseFromSlice(struct { operation: PairMutation }, gpa, bytes, .{ .ignore_unknown_fields = true });
    defer header.deinit();
    return switch (header.value.operation) {
        .approve_pair => approvePairScoped(owner, gpa, bytes, engine, false),
        .revoke_pair => revokePair(owner, gpa, bytes),
    };
}

fn revokePair(owner: *Owner, gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(PairRevocation, gpa, bytes, .{});
    defer parsed.deinit();
    const request: pair.Revocation = .{ .identity = parsed.value.identity, .strategy = parsed.value.strategy, .portfolio = parsed.value.portfolio };
    const shard = try owner.source();
    const index = shard.pairRevocationIndex(request) catch |err|
        return pairOutcome(gpa, request.identity, "rejected", @errorName(err));
    if (revocationRecord(shard, index)) |record| return pairReceipt(gpa, record, null);
    if (shard.currentPairApproval(request.strategy, index) == null)
        return pairOutcome(gpa, request.identity, "rejected", "PairApprovalSuperseded");
    const event_identity = try std.math.add(u64, shard.authoritativeBarrier(), 1);
    _ = owner.apply(.{ .core = .{ .identity = event_identity, .payload = .{ .pair_trading_revocation = request } } }) catch |err|
        return pairOutcome(gpa, request.identity, "unknown", @errorName(err));
    const record = revocationRecord(try owner.source(), index) orelse return error.PairConfirmationUnavailable;
    return pairReceipt(gpa, record, null);
}

/// Resolve the selected legs against the Writer's deployment and acknowledge committed approval.
pub fn approvePair(owner: *Owner, gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    return approvePairScoped(owner, gpa, bytes, null, false);
}

fn approvePairScoped(owner: *Owner, gpa: std.mem.Allocator, bytes: []const u8, engine: ?*const Engine, preview: bool) ![]u8 {
    const parsed = try std.json.parseFromSlice(PairApproval, gpa, bytes, .{});
    defer parsed.deinit();
    const selection = parsed.value;
    if (preview != (selection.operation == .preview_shadow_pair)) return error.InvalidAuthorityFrame;
    const shard = try owner.source();
    const request = resolvePairApproval(shard, selection) catch |err|
        return pairOutcome(gpa, selection.identity, "rejected", @errorName(err));
    if (preview or selection.shadow != null) validateShadowPair(engine, shard, selection, request) catch |err|
        return pairOutcome(gpa, selection.identity, "rejected", @errorName(err));
    if (!preview) if (shard.pair_authorizations.receipt(request.identity)) |record| {
        if (!std.meta.eql(record.request, request))
            return pairOutcome(gpa, request.identity, "rejected", "PairAuthorizationIdentityConflict");
        return pairReceipt(gpa, record, if (engine) |active| active.public_manifest else null);
    };
    shard.validatePairAuthorization(request) catch |err| return pairOutcome(gpa, request.identity, "rejected", @errorName(err));
    if (request.expected_version != shard.pair_authorizations.version)
        return pairOutcome(gpa, request.identity, "rejected", "PairAuthorizationVersionConflict");
    if (shard.pair_authorizations.count == shard.pair_authorizations.records.len)
        return pairOutcome(gpa, request.identity, "rejected", "PairAuthorizationCapacity");
    if (preview) {
        const books = try engine.?.currentBooks();
        return std.json.Stringify.valueAlloc(gpa, .{
            .status = "applicable",
            .pair = strategy_authority.pairListEntry(request),
            .fresh_depth = books[0] != null and books[1] != null,
            .trading_authorized = shard.operational_state.effectiveTradingAuthority() and
                shard.strategyAuthority(request.strategy).host_activation_identity != 0,
        }, .{});
    }
    const event_identity = try std.math.add(u64, shard.authoritativeBarrier(), 1);
    _ = owner.apply(.{ .core = .{ .identity = event_identity, .payload = .{ .pair_trading_authorization = request } } }) catch |err|
        return pairOutcome(gpa, request.identity, "unknown", @errorName(err));
    const record = (try owner.source()).pair_authorizations.receipt(request.identity) orelse return error.PairConfirmationUnavailable;
    return pairReceipt(gpa, record, if (engine) |active| active.public_manifest else null);
}

pub fn readStrategyAuthority(owner: *const Owner, gpa: std.mem.Allocator, bytes: []const u8, ready_strategy: ?u128) ![]u8 {
    return readStrategyAuthorityScoped(owner, gpa, bytes, ready_strategy, null);
}

fn readStrategyAuthorityScoped(owner: *const Owner, gpa: std.mem.Allocator, bytes: []const u8, ready_strategy: ?u128, manifest: ?shadow_run.Loaded) ![]u8 {
    const Request = struct {
        operation: enum { pair_trading_list, strategy_instances, pair_authorization_version, pair_approval_status, pair_revocation_status, shadow_order },
        strategy_identity: ?[]const u8 = null,
        scope_accounts: ?[]const []const u8 = null,
        identity: ?u128 = null,
        portfolio: ?u128 = null,
    };
    const shard = try owner.source();
    const parsed = try std.json.parseFromSlice(Request, gpa, bytes, .{});
    defer parsed.deinit();
    const request = parsed.value;
    if (request.operation == .shadow_order) {
        if (request.strategy_identity != null or request.scope_accounts != null or request.portfolio != null) return error.InvalidAuthorityFrame;
        const order = std.math.cast(u64, request.identity orelse return error.InvalidAuthorityFrame) orelse return error.InvalidAuthorityFrame;
        return @import("production_cycle_projection.zig").shadowOrder(gpa, owner, order);
    }
    if (request.operation == .strategy_instances) {
        if (request.strategy_identity != null or request.scope_accounts != null or request.identity != null or request.portfolio != null)
            return error.InvalidAuthorityFrame;
        return readStrategyInstances(gpa, shard, ready_strategy, null);
    }
    const id = request.strategy_identity orelse return error.StrategyIdentityMismatch;
    if (id.len != 32) return error.StrategyIdentityMismatch;
    const identity = try std.fmt.parseInt(u128, id, 16);
    if (identity == 0) return error.StrategyIdentityMismatch;
    if (request.operation == .pair_approval_status or request.operation == .pair_revocation_status) {
        if (request.scope_accounts != null) return error.InvalidAuthorityFrame;
        const approval = request.identity orelse return error.InvalidAuthorityFrame;
        const portfolio = request.portfolio orelse return error.InvalidAuthorityFrame;
        if (request.operation == .pair_revocation_status) {
            const index = shard.pairRevocationIndex(.{ .identity = approval, .strategy = identity, .portfolio = portfolio }) catch
                return pairOutcome(gpa, approval, "unknown", null);
            if (revocationRecord(shard, index)) |record| return pairReceipt(gpa, record, null);
        } else if (shard.pair_authorizations.receipt(approval)) |record| {
            if (record.request.strategy == identity and record.request.portfolio == portfolio)
                return pairReceipt(gpa, record, manifest);
        }
        return pairOutcome(gpa, approval, "unknown", null);
    }
    if (request.identity != null or request.portfolio != null) return error.InvalidAuthorityFrame;
    if (!shard.strategyAuthority(identity).strategy_active) return error.StrategyIdentityMismatch;
    if (request.operation == .pair_authorization_version) {
        if (request.scope_accounts != null) return error.InvalidAuthorityFrame;
        var version: [20]u8 = undefined;
        return std.json.Stringify.valueAlloc(gpa, .{ .core_version = try std.fmt.bufPrint(&version, "{d}", .{shard.pair_authorizations.version}) }, .{});
    }
    return strategy_authority.pairTradingList(gpa, shard, identity, request.scope_accounts orelse return error.InvalidAuthorityFrame);
}

fn readStrategyInstances(gpa: std.mem.Allocator, shard: *const trading.TradingShard, ready_strategy: ?u128, manifest: ?shadow_run.Loaded) ![]u8 {
    const ShadowAccount = struct {
        identity: u128,
        venue: u64,
        settlement_asset: u64,
        rules: []const shadow_run.RunManifest.Rule,
    };
    const Instance = struct {
        binding: struct {
            strategy_identity: [32]u8,
            decision_domain: [32]u8,
            portfolio_identity: [32]u8,
            config_version: u64,
        },
        status: []const u8,
        trading_authorized: bool = false,
        pair_trading_list: []strategy_authority.PairListEntry,
        pair_trading_list_empty: bool,
        inactive_pair_approvals: []strategy_authority.PairListEntry,
        shadow: ?struct {
            run: canonical.SimulationRunIdentity,
            deployment: []const u8,
            decision_stream: []const u8,
            execution_model: @FieldType(shadow_run.RunManifest, "execution_model"),
            books: []const shadow_run.RunManifest.PublicBook,
            accounts: []const ShadowAccount,
        } = null,
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var instances: std.ArrayList(Instance) = .empty;
    for (0..shard.portfolio_authority_count + 1) |index| {
        const authority = if (index == 0) shard.strategyAuthority(shard.strategy_identity) else shard.portfolio_authorities[index - 1];
        const identity = authority.strategy_identity;
        if (identity == 0 or !authority.strategy_active or shard.strategyFenced(identity)) continue;
        const pairs = try strategy_authority.effectivePairList(arena.allocator(), shard, identity);
        var inactive: std.ArrayList(strategy_authority.PairListEntry) = .empty;
        for (0..shard.pair_authorizations.count) |pair_index| {
            const record = shard.currentPairApproval(identity, pair_index) orelse continue;
            shard.validatePairAuthorization(record.request) catch {
                try inactive.append(arena.allocator(), strategy_authority.pairListEntry(record.request));
            };
        }
        const authorized = manifest != null and identity == ready_strategy and authority.host_activation_identity != 0 and
            shard.operational_state.effectiveTradingAuthority();
        var instance: Instance = .{
            .binding = .{
                .strategy_identity = undefined,
                .decision_domain = undefined,
                .portfolio_identity = undefined,
                .config_version = authority.strategy_config_version,
            },
            .status = if (authorized) "Trading" else if (identity == ready_strategy) "Ready" else "Stopped",
            .trading_authorized = authorized,
            .pair_trading_list = pairs,
            .pair_trading_list_empty = pairs.len == 0,
            .inactive_pair_approvals = inactive.items,
        };
        _ = try std.fmt.bufPrint(&instance.binding.strategy_identity, "{x:0>32}", .{identity});
        _ = try std.fmt.bufPrint(&instance.binding.decision_domain, "{x:0>32}", .{shard.decision_domain_identity});
        _ = try std.fmt.bufPrint(&instance.binding.portfolio_identity, "{x:0>32}", .{authority.portfolio_identity});
        if (manifest) |loaded| {
            const run = loaded.parsed.value;
            if (identity == run.strategy_instance) {
                const accounts = try arena.allocator().alloc(ShadowAccount, run.accounts.len);
                for (run.accounts, accounts) |account, *scope| scope.* = .{
                    .identity = account.identity,
                    .venue = account.venue,
                    .settlement_asset = account.settlement_asset,
                    .rules = account.rules,
                };
                instance.shadow = .{
                    .run = run.simulation_run_identity,
                    .deployment = try std.fmt.allocPrint(arena.allocator(), "{d}", .{loaded.deployment_identity}),
                    .decision_stream = try std.fmt.allocPrint(arena.allocator(), "{d}", .{run.decisionStream()}),
                    .execution_model = run.execution_model,
                    .books = run.public_books,
                    .accounts = accounts,
                };
            }
        }
        try instances.append(arena.allocator(), instance);
    }
    return std.json.Stringify.valueAlloc(gpa, .{ .instances = instances.items }, .{ .emit_nonportable_numbers_as_strings = true });
}
