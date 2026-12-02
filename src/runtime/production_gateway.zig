//! Execution role for committed DecisionDomain commands in a simulation deployment.
const std = @import("std");
const trace = @import("hot_path_trace.zig");
const canonical = @import("../model/canonical_event.zig");
const durable = @import("../persistence/durable_store.zig");
const execution = @import("../execution/execution_gateway.zig");
const trading = @import("../trading/trading_shard.zig");
const shard_event = @import("../trading/trading_shard_event.zig");
const SimulatedVenue = @import("../adapters/simulated/simulated_venue.zig").SimulatedVenue;
const okx = @import("../adapters/okx/okx_venue_adapter.zig");
const okx_order = @import("../adapters/okx/okx_order_entry.zig");
const okx_auth = @import("../adapters/okx/okx_rest_auth.zig");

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
    shard: trading.TradingShard,
    view: trading.TradingShard,
    adapters: [execution.max_routes]SimulatedVenue = undefined,
    accounts: [execution.max_routes]u128 = @splat(0),
    count: usize = 0,
    barrier: u64 = 0,
    digest: [32]u8,
    ioc_fee_atoms: i128,
    reducing_ioc_rebate_atoms: i128,
    wire_capture: ?struct { symbol: okx_order.Instrument, rules: okx.InstrumentRules },
    fixture_credentials: ?okx_auth.Credentials,
    io: std.Io,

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
        const role = try init.gpa.create(GatewayRole);
        errdefer init.gpa.destroy(role);
        role.count = 0;
        role.barrier = 0;
        role.ioc_fee_atoms = parsed.value.ioc_fee_atoms;
        role.reducing_ioc_rebate_atoms = parsed.value.reducing_ioc_rebate_atoms;
        role.io = init.io;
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
        try role.gateway.attachRecoveredDurableDispatch(role.store.interface(), init.io, stream);
        return role;
    }

    pub fn close(self: *GatewayRole, init: std.process.Init) void {
        if (self.fixture_credentials) |*credentials| credentials.deinit();
        self.store.close(init.io);
        init.gpa.destroy(self);
    }

    pub fn dispatch(self: *GatewayRole, io: std.Io, snapshot: []const u8, id: u64) !canonical.AdapterOutputBatch {
        const restore_start = trace.stamp(io);
        const barrier = try self.restoreCommitted(snapshot);
        trace.record(io, "gateway_restore", restore_start, snapshot.len);
        const command = self.shard.oms.findCommand(id) orelse return error.UnknownCommand;
        const account = command.authority.exchange_account;
        const route_start = trace.stamp(io);
        const index = try self.prepareRoute(command);
        const pos = self.view.currentNetExchangePosition(command.instrument) orelse return error.InvalidDispatchSnapshot;
        const monotonic = self.setReceiptTimes(io, index);
        if (monotonic > command.authority.dispatch_deadline_monotonic_ns) return error.CommittedDispatchExpired;
        try self.gateway.observeAuthorityFromShard(&self.shard, .{
            .account = account,
            .effective_trading_authority = self.view.operational_state.effectiveTradingAuthority(),
            .reservation_identity = command.reservation_identity,
            .reservation = command.reservation,
            .primary_lease_expires_at_monotonic_ns = command.authority.dispatch_deadline_monotonic_ns,
            .fencing_token = self.shard.fencing_token,
            .exchange_position = pos,
            .authority_barrier = barrier,
        });
        trace.record(io, "gateway_route_authority", route_start, id);
        if (try self.gateway.sendFromShard(&self.shard, id, monotonic) != .accepted) return error.DispatchNotAccepted;
        var batch = (try self.adapters[index].adapter().tryDrain()) orelse return error.MissingVenueResult;
        for (batch.events[0..batch.len]) |*record| {
            if (record.event == .fill) record.event.fill.venue_fill_time_utc_ns = self.adapters[index].receipt_times.source_utc_ns;
        }
        return batch;
    }

    pub fn queryCycleOrder(self: *GatewayRole, io: std.Io, snapshot: []const u8, query: @import("../strategy/strategy_host_gateway.zig").OrderQuery) !canonical.AdapterOutputBatch {
        const barrier = try self.restoreCommitted(snapshot);
        if (query.cursor == 0 or query.cursor > barrier) return error.InvalidQueryCursor;
        const authority = self.shard.strategyAuthority(query.strategy);
        if (authority.host_activation_identity == 0 or query.cursor < authority.host_activation_fact_sequence)
            return .{};
        const command = execution.Gateway.cycleOrderCommand(&self.shard, query.strategy, query.first_sequence, query.intent_sequence) catch |err| switch (err) {
            error.UnknownCycle, error.UnknownCycleOrder => return .{},
        };
        const order = self.shard.oms.orderById(command.order_id) orelse return error.UnknownOrder;
        if (!(try @import("production_cycle_projection.zig").orderView(&self.shard, order)).queryable) return .{};
        const index = try self.prepareRoute(command);
        const capability = self.shard.pairInstrument(order.exchange_account, order.instrument).?.capability.?;
        if (self.gateway.routes[index].capability.session != capability.adapter_session) return error.StaleQueryRoute;
        _ = self.setReceiptTimes(io, index);
        const identity = @max(query.cursor, try std.math.add(u64, order.last_reconciliation_id, 1));
        if (try self.gateway.queryCycleOrder(&self.shard, query.strategy, query.first_sequence, query.intent_sequence, identity) != .accepted)
            return error.QueryNotAccepted;
        const batch = (try self.adapters[index].adapter().tryDrain()) orelse return error.MissingVenueResult;
        self.gateway.observeAdapterOutput(batch);
        return batch;
    }

    /// Close only a durable Unknown supported by the Writer's committed result.
    pub fn settleCycleQuery(self: *GatewayRole, snapshot: []const u8, query: @import("../strategy/strategy_host_gateway.zig").OrderQuery) !void {
        const barrier = try self.restoreCommitted(snapshot);
        if (query.cursor == 0 or query.cursor > barrier) return error.InvalidQueryCursor;
        const command = execution.Gateway.cycleOrderCommand(&self.shard, query.strategy, query.first_sequence, query.intent_sequence) catch return;
        self.gateway.reconcileRecoveredDispatch(&self.shard, command.command_id) catch |err| switch (err) {
            error.UnknownDispatch, error.UnreconciledDispatch => {},
            else => return err,
        };
    }

    fn restoreCommitted(self: *GatewayRole, snapshot: []const u8) !u64 {
        const barrier = try trading.TradingShard.restoreSnapshotInto(&self.shard, snapshot);
        const deployment = self.shard.deployment.header orelse return error.DeploymentConfigurationRequired;
        if (barrier < self.barrier or !self.shard.deployment.sealed or self.shard.decision_domain_identity == 0 or
            !std.mem.eql(u8, &deployment.expected_digest, &self.digest)) return error.InvalidDispatchSnapshot;
        self.barrier = barrier;
        return barrier;
    }

    fn prepareRoute(self: *GatewayRole, command: trading.oms.Command) !usize {
        const account = command.authority.exchange_account;
        const deployed = self.shard.deployment.account(account) orelse return error.InvalidDispatchSnapshot;
        if (deployed.environment != .simulation) return error.UnsupportedExecutionEnvironment;
        const instrument = self.shard.pairInstrument(account, command.instrument) orelse return error.InvalidDispatchSnapshot;
        const capability = instrument.capability orelse return error.InvalidDispatchSnapshot;
        try self.shard.copyAccountViewInto(&self.view, account);
        const index = for (self.accounts[0..self.count], 0..) |known, index| {
            if (known == account) break index;
        } else try self.addRoute(account, deployed.venue, instrument, capability);
        for (self.shard.canonical_ingress_cursors[0..self.shard.canonical_ingress_cursor_count]) |cursor| {
            if (cursor.scope.venue == deployed.venue and cursor.scope.account == account and cursor.identity.stream == 1)
                self.adapters[index].next_event_identity = @max(self.adapters[index].next_event_identity, try std.math.add(u64, cursor.identity.sequence, 1));
        }
        return index;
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

    fn addRoute(self: *GatewayRole, account: u128, venue: u64, instrument: trading.InstrumentEntry, capability: shard_event.CapabilityProfileActivation) !usize {
        if (self.count == self.adapters.len) return error.GatewayRouteCapacity;
        const index = self.count;
        const adapter = &self.adapters[index];
        adapter.* = .{
            .ioc_fee_atoms = self.ioc_fee_atoms,
            .reducing_ioc_rebate_atoms = self.reducing_ioc_rebate_atoms,
            .order_observer = if (venue == 1 and self.wire_capture != null) .{
                .context = self,
                .observe = captureOrder,
            } else null,
        };
        const interface = adapter.adapter();
        try interface.start(.{
            .environment = .simulation,
            .venue = venue,
            .exchange_account = account,
            .adapter_session = capability.adapter_session,
            .request_capacity = 1,
            .output_capacity = 1,
            .asset_definitions = self.view.activatedAssets(),
            .instrument_definitions = self.view.instrument_registry,
            .native_settlement_atoms = instrument.margin.native_settlement_atoms,
        });
        try self.gateway.add(.{
            .account = account,
            .adapter = interface,
            .venue_identity = venue,
            .supported_products = execution.productMask(@enumFromInt(@intFromEnum(instrument.product))),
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
        self.accounts[index] = account;
        self.count += 1;
        return index;
    }
};
