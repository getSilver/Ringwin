//! Execution role for committed DecisionDomain commands in a simulation deployment.
const std = @import("std");
const trace = @import("hot_path_trace.zig");
const canonical = @import("../model/canonical_event.zig");
const writer = @import("decision_writer.zig");
const assets_registry = @import("../trading/asset_registry.zig");
const instruments = @import("../trading/instrument_registry.zig");
const durable = @import("../persistence/durable_store.zig");
const execution = @import("../execution/execution_gateway.zig");
const venue = @import("../execution/venue_adapter.zig");
const shard_event = @import("../trading/trading_shard_event.zig");
const simulated = @import("../adapters/simulated/simulated_venue.zig");
const SimulatedVenue = simulated.SimulatedVenue;
const okx = @import("../adapters/okx/okx_venue_adapter.zig");
const okx_order = @import("../adapters/okx/okx_order_entry.zig");
const okx_auth = @import("../adapters/okx/okx_rest_auth.zig");
const shadow_stream = @import("../model/shadow_stream.zig");
const shadow_run = @import("shadow_run.zig");

const WireCapture = struct {
    instrument: u128,
    symbol: okx_order.Instrument,
    tick: []const u8,
    lot: []const u8,
};
const Config = struct {
    environment: enum { simulation },
    deployment_digest: []const u8,
    dispatch_stream: u64,
    initialize_dispatch: bool = false,
    ioc_fee_atoms: i128 = 0,
    reducing_ioc_rebate_atoms: i128 = 0,
    okx_wire_capture: ?WireCapture = null,
};

pub const GatewayRole = struct {
    store: durable.LinuxFileAdapter,
    gateway: execution.Gateway,
    adapters: [execution.max_routes]SimulatedVenue = undefined,
    accounts: [execution.max_routes]u128 = @splat(0),
    count: usize = 0,
    barrier: u64 = 0,
    digest: [32]u8,
    ioc_fee_atoms: i128,
    reducing_ioc_rebate_atoms: i128,
    wire_capture: ?struct { symbol: okx_order.Instrument, rules: okx.InstrumentRules },
    fixture_credentials: ?okx_auth.Credentials,
    shadow: ?shadow_run.Loaded,
    io: std.Io,
    started_at: u64,
    started_at_utc: u64,
    liquidity: [2]?simulated.Liquidity,

    pub fn open(init: std.process.Init, dir: std.Io.Dir, path: []const u8) !?*GatewayRole {
        var buffer: [1024]u8 = undefined;
        const bytes = dir.readFile(init.io, "gateway.json", &buffer) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (bytes.len == buffer.len) return error.InvalidGatewayConfiguration;
        const parsed = try std.json.parseFromSlice(Config, init.gpa, bytes, .{});
        defer parsed.deinit();
        if (parsed.value.dispatch_stream == 0 or parsed.value.ioc_fee_atoms < 0 or parsed.value.reducing_ioc_rebate_atoms < 0)
            return error.InvalidGatewayConfiguration;
        const shadow = if (shadow_stream.dispatchRun(parsed.value.dispatch_stream) != null) blk: {
            if (parsed.value.okx_wire_capture != null or parsed.value.ioc_fee_atoms != 0 or parsed.value.reducing_ioc_rebate_atoms != 0)
                return error.InvalidGatewayConfiguration;
            const manifest = try shadow_run.Loaded.read(init, dir);
            errdefer manifest.parsed.deinit();
            if (manifest.parsed.value.dispatchStream() != parsed.value.dispatch_stream) return error.RunManifestMismatch;
            break :blk manifest;
        } else null;
        errdefer if (shadow) |manifest| manifest.parsed.deinit();
        const role = try init.gpa.create(GatewayRole);
        errdefer init.gpa.destroy(role);
        role.count = 0;
        role.barrier = 0;
        role.shadow = shadow;
        role.ioc_fee_atoms = if (shadow) |manifest| manifest.parsed.value.ioc_fee_atoms else parsed.value.ioc_fee_atoms;
        role.reducing_ioc_rebate_atoms = if (shadow) |manifest| manifest.parsed.value.reducing_ioc_rebate_atoms else parsed.value.reducing_ioc_rebate_atoms;
        role.io = init.io;
        role.started_at = @intCast(std.Io.Clock.awake.now(init.io).nanoseconds);
        role.started_at_utc = @intCast(std.Io.Clock.real.now(init.io).nanoseconds);
        role.liquidity = @splat(null);
        role.wire_capture = if (parsed.value.okx_wire_capture) |capture| .{
            .symbol = capture.symbol,
            .rules = .{
                .identity = capture.instrument,
                .tick_size = try canonical.Decimal.parse(capture.tick),
                .lot_size = try canonical.Decimal.parse(capture.lot),
            },
        } else null;
        role.fixture_credentials = if (role.wire_capture != null)
            try okx_auth.Credentials.init("fixture-only-api-key", "fixture-only-secret", "fixture-only-passphrase")
        else
            null;
        errdefer if (role.fixture_credentials) |*credentials| credentials.deinit();
        _ = try std.fmt.hexToBytes(&role.digest, parsed.value.deployment_digest);
        role.store = .{ .dir = undefined };
        if (@import("builtin").os.tag == .windows)
            try role.store.initWindowsVerification(init.io, path)
        else
            try role.store.initLinux(init.io, path);
        errdefer role.store.close(init.io);
        role.gateway.init();
        try role.gateway.pinDeploymentDigest(role.digest);
        const stream: durable.StreamIdentity = .{ .domain = .control, .id = parsed.value.dispatch_stream };
        // Recovery preserves sent command identities. An unavailable or
        // inconsistent dispatch store cannot be used as a new origin.
        if (parsed.value.initialize_dispatch) {
            const marker = dir.createFile(init.io, "dispatch-initialized", .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => null,
                else => return err,
            };
            if (marker) |file| {
                defer file.close(init.io);
                try file.sync(init.io);
                try role.gateway.bootstrapDurableDispatch(role.store.interface(), init.io, stream);
                return role;
            }
        }
        if (shadow) |manifest| {
            const run = manifest.parsed.value;
            var accounts: [execution.max_routes]u128 = undefined;
            for (run.accounts, accounts[0..run.accounts.len]) |entry, *account| account.* = entry.identity;
            try role.gateway.attachRecoveredShadowDispatch(role.store.interface(), init.io, stream, .{
                .decision_stream = run.decisionStream(),
                .portfolio = run.portfolio,
                .accounts = accounts[0..run.accounts.len],
            });
        } else try role.gateway.attachRecoveredDurableDispatch(role.store.interface(), init.io, stream);
        return role;
    }

    pub fn close(self: *GatewayRole, init: std.process.Init) void {
        if (self.shadow) |manifest| manifest.parsed.deinit();
        if (self.fixture_credentials) |*credentials| credentials.deinit();
        self.store.close(init.io);
        init.gpa.destroy(self);
    }

    pub fn acceptDispatchGroup(self: *GatewayRole, group: *const writer.DispatchGroup) !usize {
        if (group.barrier == 0 or group.barrier < self.barrier or group.domain == 0 or
            group.stream == 0 or !std.mem.eql(u8, &group.deployment_digest, &self.digest))
            return error.InvalidDispatchEvidence;
        try self.validateDecisionStream(group.stream);
        if (self.shadow) |manifest| {
            if (group.deployment != manifest.deployment_identity) return error.RunManifestMismatch;
        }
        var count: usize = 0;
        for (group.members, 0..) |row, index| {
            const member = row orelse continue;
            if (index != count or member.command_id == 0) return error.InvalidDispatchBatch;
            for (group.members[0..index]) |prior|
                if (prior.?.command_id == member.command_id) return error.InvalidDispatchBatch;
            if (member.evidence) |evidence| {
                const source = &evidence.source;
                if (source.domain != group.domain or source.barrier != group.barrier or
                    !std.mem.eql(u8, &source.deployment_digest, &group.deployment_digest) or
                    source.origin.decision_stream != group.stream or source.history_origin.decision_stream != group.stream or
                    source.origin.test_shard != 0 or source.command.command_id != member.command_id)
                    return error.InvalidDispatchEvidence;
            }
            count += 1;
        }
        if (count == 0) return error.InvalidDispatchBatch;
        self.barrier = group.barrier;
        return count;
    }

    pub fn dispatch(self: *GatewayRole, io: std.Io, member: *const writer.SimulationDispatchEvidence) !canonical.AdapterOutputBatch {
        const source = &member.source;
        const route_start = trace.stamp(io);
        const instrument = source.instrument;
        const capability = instrument.capability orelse return error.InvalidDispatchEvidence;
        if (capability.environment != .simulation or capability.venue != member.venue or
            instrument.venue != member.venue or instrument.strategy_authorization_count > instrument.strategy_authorizations.len)
            return error.InvalidDispatchEvidence;
        try self.validateShadowRoute(source.origin, source.command.strategy_instance, member.venue, source.command.instrument, instrument.rules.version);
        var assets: assets_registry.Registry = .{};
        for (member.assets) |entry| {
            if (entry) |active| {
                assets.entries[assets.count] = active;
                assets.count += 1;
            }
        }
        try assets.validate();
        var definitions: instruments.Registry = .{};
        definitions.entries[0] = instrument;
        definitions.count = 1;
        const account = source.origin.account;
        const index = self.routeIndex(account) orelse
            try self.addRoute(.{
                .environment = .simulation,
                .venue = member.venue,
                .exchange_account = account,
                .adapter_session = capability.adapter_session,
                .request_capacity = 1,
                .output_capacity = 1,
                .asset_definitions = assets,
                .instrument_definitions = definitions,
                .native_settlement_atoms = instrument.margin.native_settlement_atoms,
            }, capability, @enumFromInt(@intFromEnum(instrument.product)));
        const adapter = &self.adapters[index];
        adapter.asset_definitions = assets;
        adapter.instrument_definitions = definitions;
        adapter.native_settlement_atoms = instrument.margin.native_settlement_atoms;
        adapter.next_event_identity = @max(adapter.next_event_identity, try std.math.add(u64, member.ingress_sequence, 1));
        trace.record(io, "gateway_route_authority", route_start, source.command.command_id);
        const monotonic = self.setReceiptTimes(io, index);
        adapter.liquidity = self.liveLiquidity(member, adapter, monotonic, adapter.receipt_times.receive_utc_ns.?);
        defer adapter.liquidity = null;
        const first_sequence = adapter.next_event_identity;
        if (adapter.live_ioc and source.command.operation == .place and self.gateway.committedCommandNeverAttempted(source)) {
            const delay = self.shadow.?.parsed.value.latency_profile.venue_arrival_ns;
            const admitted_at = source.command.authority.dispatch_deadline_monotonic_ns -| capability.max_dispatch_age_ns;
            if (delay != 0 and monotonic < admitted_at +| delay) return error.SimulationArrivalPending;
            const cause: ?canonical.CanonicalRejectReason = if (monotonic >= source.command.authority.dispatch_deadline_monotonic_ns)
                .deadline_expired
            else if (adapter.liquidity == null or !source.market_healthy)
                .venue_unavailable
            else
                null;
            if (cause) |reason| return adapter.dispatchDisposition(first_sequence, .{
                .command = source.command.command_id,
                .client_order_id = source.command.client_order_id,
                .state = .not_sent,
                .reason = reason,
            });
        }
        const result = self.gateway.sendCommittedSimulation(source, monotonic) catch |err|
            return self.dispatchUnknown(adapter, source, first_sequence, err);
        if (result != .accepted) return self.dispatchUnknown(adapter, source, first_sequence, error.DispatchNotAccepted);
        var batch = (try adapter.adapter().tryDrain()) orelse
            return self.dispatchUnknown(adapter, source, first_sequence, error.MissingVenueResult);
        const visibility = if (self.shadow) |manifest| manifest.parsed.value.latency_profile.receipt_visibility_ns else 0;
        for (batch.events[0..batch.len]) |*record| {
            if (record.event == .fill) record.event.fill.venue_fill_time_utc_ns = adapter.receipt_times.source_utc_ns;
            if (visibility != 0) {
                record.envelope.times.monotonic_ns = record.envelope.times.monotonic_ns.? +| visibility;
                record.envelope.times.receive_utc_ns = record.envelope.times.receive_utc_ns.? +| visibility;
                record.envelope.times.audit_utc_ns = record.envelope.times.receive_utc_ns;
            }
        }
        return batch;
    }

    fn liveLiquidity(self: *GatewayRole, member: *const writer.SimulationDispatchEvidence, adapter: *SimulatedVenue, now: u64, utc: u64) ?*simulated.Liquidity {
        const manifest = self.shadow orelse return null;
        const run = manifest.parsed.value;
        const book = member.book orelse return null;
        const envelope = book.envelope;
        const received = envelope.times.monotonic_ns orelse return null;
        const source_time = envelope.times.source_utc_ns orelse return null;
        if (received < self.started_at or received > now or now - received > run.max_book_age_ns or
            source_time < self.started_at_utc or source_time > utc or utc - source_time > run.max_book_age_ns or
            book.snapshot.depth == null or book.snapshot.best_bid.rules_version != member.source.instrument.rules.version) return null;
        for (run.public_books, 0..) |scope, index| {
            if (scope.venue != member.venue or envelope.venue != scope.venue or
                scope.instrument != member.source.command.instrument or book.snapshot.instrument != scope.instrument or
                envelope.identity.stream != scope.stream or scope.version != book.snapshot.best_bid.rules_version) continue;
            adapter.minimum_lots = scope.minimum_lots;
            adapter.minimum_notional_atoms = scope.minimum_notional_atoms;
            const slot = &self.liquidity[index];
            if (slot.*) |*prior| {
                const previous = prior.book.envelope;
                if (envelope.identity.sequence < previous.identity.sequence) return null;
                if (envelope.identity.sequence == previous.identity.sequence or
                    (previous.adapter_session == envelope.adapter_session and previous.source_stream == envelope.source_stream and
                        previous.source_sequence == envelope.source_sequence)) return prior;
                if (source_time < previous.times.source_utc_ns.?) return null;
                if (source_time == previous.times.source_utc_ns.? and
                    std.meta.eql(prior.book.snapshot.depth.?.bids, book.snapshot.depth.?.bids) and
                    std.meta.eql(prior.book.snapshot.depth.?.asks, book.snapshot.depth.?.asks)) return prior;
                prior.update(book);
                return prior;
            }
            slot.* = simulated.Liquidity.init(book);
            return &slot.*.?;
        }
        return null;
    }

    fn dispatchUnknown(self: *GatewayRole, adapter: *SimulatedVenue, source: *const execution.CommittedCommand, first_sequence: u64, cause: anyerror) !canonical.AdapterOutputBatch {
        const client_order_id = self.gateway.missingReceiptClientOrderId(source) orelse return cause;
        return adapter.unknownDispatch(first_sequence, source.command.command_id, client_order_id);
    }

    pub fn queryCycleOrder(self: *GatewayRole, io: std.Io, evidence: *const writer.SimulationOrderQuery) !canonical.AdapterOutputBatch {
        const index = try self.prepareQueryRoute(&evidence.order, evidence.capability);
        const adapter = &self.adapters[index];
        adapter.next_event_identity = @max(adapter.next_event_identity, try std.math.add(u64, evidence.ingress_sequence, 1));
        _ = self.setReceiptTimes(io, index);
        if (try self.gateway.queryCommittedOrder(&evidence.order, evidence.identity, evidence.venue_order) != .accepted)
            return error.QueryNotAccepted;
        self.barrier = evidence.order.barrier;
        const batch = (try adapter.adapter().tryDrain()) orelse return error.MissingVenueResult;
        self.gateway.observeAdapterOutput(batch);
        return batch;
    }

    pub fn settleCycleQuery(self: *GatewayRole, evidence: *const writer.SimulationOrderConfirmation) !void {
        try self.validateDecisionStream(evidence.order.origin.decision_stream);
        if (evidence.order.barrier < self.barrier) return error.InvalidOrderQueryEvidence;
        try self.gateway.settleCommittedOrder(&evidence.order, evidence.reconciliation);
        self.barrier = evidence.order.barrier;
    }

    fn prepareQueryRoute(self: *GatewayRole, source: *const execution.CommittedCycleOrder, capability: shard_event.CapabilityProfileActivation) !usize {
        try self.validateDecisionStream(source.origin.decision_stream);
        try self.validateShadowRoute(source.origin, source.command.strategy_instance, source.venue, source.command.instrument, capability.rules_version);
        if (source.barrier < self.barrier or capability.instrument != source.command.instrument or
            capability.exchange_account != source.origin.account or capability.environment != .simulation or
            capability.venue != source.venue or capability.adapter_session != source.session)
            return error.InvalidOrderQueryEvidence;
        const account = source.origin.account;
        if (self.routeIndex(account)) |index| return index;
        return self.addRoute(.{
            .environment = .simulation,
            .venue = source.venue,
            .exchange_account = account,
            .adapter_session = source.session,
            .request_capacity = 1,
            .output_capacity = 1,
        }, capability, @enumFromInt(@intFromEnum(capability.product)));
    }

    fn validateDecisionStream(self: *const GatewayRole, stream: u64) !void {
        if (self.shadow) |manifest| {
            if (stream != manifest.parsed.value.decisionStream()) return error.RunManifestMismatch;
        } else if (shadow_stream.decisionRun(stream) != null) return error.RunManifestMismatch;
    }

    fn validateShadowRoute(self: *const GatewayRole, origin: execution.DispatchOrigin, strategy: u128, venue_id: u64, instrument: u128, rules_version: u64) !void {
        if (self.shadow) |manifest| {
            if (manifest.parsed.value.strategy_instance != strategy or
                !manifest.parsed.value.permitsRoute(origin.portfolio, origin.account, venue_id, instrument, rules_version))
                return error.RunManifestMismatch;
        }
    }

    fn routeIndex(self: *const GatewayRole, account: u128) ?usize {
        return std.mem.indexOfScalar(u128, self.accounts[0..self.count], account);
    }

    fn setReceiptTimes(self: *GatewayRole, io: std.Io, index: usize) u64 {
        const monotonic: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
        const utc: u64 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
        self.adapters[index].receipt_times = .{
            .receive_utc_ns = utc,
            .monotonic_ns = monotonic,
            .audit_utc_ns = utc,
            .source_utc_ns = utc,
        };
        return monotonic;
    }

    fn captureOrder(context: *anyopaque, command: canonical.OrderCommand) !void {
        const self: *GatewayRole = @ptrCast(@alignCast(context));
        const capture = self.wire_capture.?;
        if (command.instrument != capture.rules.identity or command.operation != .place) return;
        const encode_start = trace.stamp(self.io);
        const encoded = try okx.encodePlaceRequest(command, capture.symbol, capture.rules);
        trace.record(self.io, "okx_order_body_ready", encode_start, @intCast(command.identity));
        const signing_start = trace.stamp(self.io);
        var headers = try okx_auth.headers(&self.fixture_credentials.?, "2026-12-02T00:00:00.000Z", "POST", encoded.path(), encoded.bytes());
        defer headers.clear();
        trace.record(self.io, "okx_fixture_request_ready", signing_start, @intCast(command.identity));
        std.debug.print("okx_order_body {d} {s} {s}\n", .{ command.identity, encoded.path(), encoded.bytes() });
    }

    fn addRoute(self: *GatewayRole, config: venue.VenueConfig, capability: shard_event.CapabilityProfileActivation, product: canonical.Product) !usize {
        if (self.count == self.adapters.len) return error.GatewayRouteCapacity;
        const index = self.count;
        const adapter = &self.adapters[index];
        adapter.* = .{
            .fact_stream = if (self.shadow) |manifest| try manifest.parsed.value.factStream(config.exchange_account) else 1,
            .ioc_fee_atoms = self.ioc_fee_atoms,
            .reducing_ioc_rebate_atoms = self.reducing_ioc_rebate_atoms,
            .live_ioc = if (self.shadow) |manifest| manifest.parsed.value.execution_model == .live_book_ioc_v1 else false,
            .order_observer = if (config.venue == 1 and self.wire_capture != null) .{
                .context = self,
                .observe = captureOrder,
            } else null,
        };
        if (adapter.live_ioc) {
            adapter.live_clock = self.io;
            const run = self.shadow.?.parsed.value;
            adapter.max_book_age_ns = run.max_book_age_ns;
            for (run.accounts) |account| {
                if (account.identity != config.exchange_account) continue;
                if (account.fee_schedule) |fees| adapter.live_taker_ppm = fees.taker_ppm;
                break;
            }
        }
        const interface = adapter.adapter();
        try interface.start(config);
        try self.gateway.add(.{
            .account = config.exchange_account,
            .adapter = interface,
            .venue_identity = config.venue,
            .supported_products = execution.productMask(product),
            .capability = .{
                .version = capability.version,
                .rules_version = capability.rules_version,
                .config_version = capability.config_version,
                .session = capability.adapter_session,
                .supports_place = capability.supports_place,
                .supports_cancel = capability.supports_cancel,
                .supports_native_amend = capability.supports_native_amend,
                .supports_venue_reduce_only = capability.supports_venue_reduce_only,
                .supports_post_only = capability.supports_post_only,
                .supports_market_protection = capability.supports_market_protection,
            },
        });
        self.accounts[index] = config.exchange_account;
        self.count += 1;
        return index;
    }
};
