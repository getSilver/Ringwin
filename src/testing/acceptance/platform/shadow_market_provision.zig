//! Initialize an isolated Writer for local live-market acceptance.
const std = @import("std");
const trading = @import("../../../trading/trading_shard.zig");
const allocation = @import("../../../trading/deployment_allocation.zig");
const writer = @import("../../../runtime/decision_writer.zig");
const shadow = @import("../../../runtime/shadow_run.zig");
const fixtures = @import("../../support/trading_shard_fixture.zig");
const canonical = trading.canonical;

const Opening = struct {
    base_asset: u64,
    asset_definitions: [3]canonical.AssetDefinition,
    strategy_config_version: u64,
};

fn commit(owner: *writer.Owner, account: ?u128, payload: trading.CorePayload) !void {
    const opening_time: u64 = if (payload == .opening_balance)
        @intCast(std.Io.Clock.real.now(owner.io).nanoseconds)
    else
        0;
    _ = try owner.apply(.{ .core = .{
        .identity = owner.shard.authoritativeBarrier() + 1,
        .account_scope = account,
        .source_time = opening_time,
        .time_presence = .{ .source = opening_time != 0 },
        .payload = payload,
    } });
}

pub fn provision(init: std.process.Init, dir: std.Io.Dir, owner: *writer.Owner, loaded: shadow.Loaded) !void {
    const run = loaded.parsed.value;
    const bytes = try dir.readFileAlloc(init.io, "shadow-opening.json", init.gpa, .limited(16 * 1024));
    defer init.gpa.free(bytes);
    const parsed = try std.json.parseFromSlice(Opening, init.gpa, bytes, .{});
    defer parsed.deinit();
    const opening = parsed.value;
    if (run.accounts.len != 2 or run.accounts[0].venue != 1 or run.accounts[1].venue != 21 or
        run.accounts[0].rules.len != 1 or run.accounts[1].rules.len != 1) return error.InvalidShadowOpening;
    const shared_settlement = run.accounts[0].settlement_asset == run.accounts[1].settlement_asset;

    var deployment: allocation.Configuration = .{};
    try deployment.apply(.{ .begin = .{
        .identity = loaded.deployment_identity,
        .epoch = 1,
        .domain_count = 1,
        .account_count = 2,
        .asset_count = if (shared_settlement) 1 else 2,
        .account_limit_count = 2,
        .ownership_count = 2,
        .slice_count = 2,
        .expected_digest = @splat(1),
    } });
    try deployment.apply(.{ .domain = .{ .identity = 1, .stream = run.decisionStream(), .portfolio = run.portfolio } });
    if (shared_settlement) {
        try deployment.apply(.{ .asset_limit = .{
            .asset = run.accounts[0].settlement_asset,
            .atoms = try std.math.add(i128, run.accounts[0].risk_budget_atoms, run.accounts[1].risk_budget_atoms),
        } });
    }
    for (run.accounts) |account| {
        try deployment.apply(.{ .account = .{ .identity = account.identity, .venue = account.venue } });
        if (!shared_settlement)
            try deployment.apply(.{ .asset_limit = .{ .asset = account.settlement_asset, .atoms = account.risk_budget_atoms } });
        try deployment.apply(.{ .account_limit = .{ .account = account.identity, .asset = account.settlement_asset, .atoms = account.risk_budget_atoms } });
        try deployment.apply(.{ .slice = .{ .account = account.identity, .asset = account.settlement_asset, .domain = 1, .atoms = account.risk_budget_atoms } });
        try deployment.apply(.{ .ownership = .{ .account = account.identity, .instrument = account.rules[0].instrument, .domain = 1 } });
    }
    const digest = deployment.contentDigest();
    deployment.header.?.expected_digest = digest;
    try deployment.apply(.seal);
    try owner.pinDeploymentDigest(digest);
    try owner.installDeployment(&deployment);
    try commit(owner, null, .{ .decision_domain_bound = .{ .domain = 1, .stream = run.decisionStream() } });
    for (opening.asset_definitions) |definition| try commit(owner, null, .{ .asset_definition_activated = definition });

    for (run.accounts) |account| {
        const rule = account.rules[0];
        const book = for (run.public_books) |book| {
            if (book.instrument == rule.instrument and book.venue == account.venue) break book;
        } else return error.InvalidShadowOpening;
        const quote = owner.shard.activatedAssets().get(account.settlement_asset) orelse return error.InvalidShadowOpening;
        const tick = try (try canonical.Decimal.parse(book.tick)).exactAtoms(quote.definition.atomic_scale);
        const lot = try canonical.Decimal.parse(book.lot);
        const unit = try (canonical.Decimal{ .coefficient = 1, .scale = 0 }).exactAtoms(lot.scale);
        const divisor = std.math.gcd(@as(u128, @intCast(lot.coefficient)), @as(u128, @intCast(unit)));
        const spot = account.venue == 1;
        try commit(owner, account.identity, .{ .instrument_rules_activated = .{
            .version = @intCast(rule.version),
            .instrument_identity = rule.instrument,
            .venue = account.venue,
            .product = if (spot) .spot else .isolated_linear,
            .reservation_model = if (spot) .cash else .leveraged,
            .settlement_asset = account.settlement_asset,
            .base_asset = opening.base_asset,
            .quantity_numerator = @intCast(@divExact(lot.coefficient, @as(i128, @intCast(divisor)))),
            .quantity_denominator = @intCast(@divExact(unit, @as(i128, @intCast(divisor)))),
        } });
        try commit(owner, account.identity, .{ .margin_rules_activated = .{
            .version = 1,
            .instrument = rule.instrument,
            .native_settlement_atoms = true,
            .price_tick_atoms = tick,
            .fee_ppm = if (account.fee_schedule) |fees| fees.taker_ppm else 750,
        } });
        try commit(owner, account.identity, .{ .account_configuration = .{ .exchange_account_identity = account.identity, .settlement_asset = account.settlement_asset } });
        try commit(owner, account.identity, .{ .exchange_balance = .{ .cash_atoms = account.opening_balance_atoms } });
        try commit(owner, account.identity, .exchange_positions);
        try commit(owner, account.identity, .{ .opening_balance = .{ .cash_atoms = account.opening_balance_atoms } });
        try commit(owner, account.identity, .{ .virtual_portfolio_activated = .{ .portfolio_identity = run.portfolio } });
        try commit(owner, account.identity, .{ .portfolio_transfer = .{ .portfolio_identity = run.portfolio, .amount_atoms = account.portfolio_opening_atoms } });
    }
    try commit(owner, null, .{ .strategy_activated = .{
        .strategy_identity = run.strategy_instance,
        .portfolio_identity = run.portfolio,
        .config_version = opening.strategy_config_version,
        .activation_identity = 1,
    } });
    for (run.accounts) |account| {
        const rule = account.rules[0];
        const spot = account.venue == 1;
        try commit(owner, account.identity, .{ .capability_profile_activation = .{
            .exchange_account = account.identity,
            .instrument = rule.instrument,
            .venue = account.venue,
            .environment = .simulation,
            .product = if (spot) .spot else .isolated_linear,
            .version = 1,
            .rules_version = rule.version,
            .config_version = opening.strategy_config_version,
            .adapter_session = 1,
            .max_dispatch_age_ns = run.max_book_age_ns,
            .supports_place = true,
            .supports_cancel = true,
            .supports_native_amend = false,
            .supports_venue_reduce_only = !spot,
            .supports_post_only = false,
            .supports_market_protection = false,
        } });
    }
    try commit(owner, null, .{ .primary_lease_granted = .{ .fencing_token = 1 } });
    for (run.accounts) |account| {
        try commit(owner, account.identity, .{ .risk_lease_granted = .{
            .amount_atoms = account.risk_budget_atoms,
            .allocation = .{ .configuration_digest = digest, .account = account.identity, .asset = account.settlement_asset, .domain = 1, .stream = run.decisionStream() },
        } });
        const stream = try run.factStream(account.identity);
        const zero: canonical.AssetAmount = .{ .asset = account.settlement_asset, .atoms = 0 };
        const balance: canonical.AssetAmount = .{ .asset = account.settlement_asset, .atoms = account.opening_balance_atoms };
        var snapshot: canonical.AccountBootstrapSnapshot = .{
            .identity = account.identity,
            .exchange_account = account.identity,
            .source_stream = stream,
            .source_sequence = 1,
            .scope = .{ .balances_complete = true, .positions_complete = true, .margins_complete = true },
            .balance_count = 1,
            .position_count = 0,
            .margin_count = 1,
        };
        snapshot.balances[0] = .{ .asset = account.settlement_asset, .total = balance, .available = balance, .held = zero, .cash_balance = balance, .liability = zero, .isolated_liability = zero, .cross_liability = zero };
        snapshot.margins[0] = .{ .instrument = account.rules[0].instrument, .amount = zero, .initial_margin = zero, .maintenance_margin = zero, .isolated_equity = zero };
        var event = fixtures.canonicalAt(1, 1, .{ .account_bootstrap_snapshot = snapshot });
        event.venue.envelope.exchange_account = account.identity;
        event.venue.envelope.venue = account.venue;
        event.venue.envelope.identity.stream = stream;
        event.venue.envelope.source_stream = stream;
        event.venue.envelope.raw_evidence.stream = stream;
        _ = try owner.apply(event);
    }
    try owner.sealBootstrap();
    try loaded.validateOpening(try owner.source());
    try commit(owner, null, .{ .control_command = .{
        .command_identity = 1,
        .content_hash = 1,
        .target_identity = 1,
        .expected_version = 0,
        .expires_at = std.math.maxInt(u64),
        .kind = .start_recovery,
    } });
    try commit(owner, null, .recovery_completed);
    if (run.accounts[0].fee_schedule != null and run.accounts[1].fee_schedule != null)
        try writeOpeningFees(init.io, dir, run, opening.base_asset);
}

fn writeOpeningFees(io: std.Io, dir: std.Io.Dir, run: shadow.RunManifest, base_asset: u64) !void {
    const Row = struct {
        venue: []const u8,
        account: []const u8,
        product: []const u8,
        fee_asset: []const u8,
        maker_percent: []const u8,
        taker_percent: []const u8,
    };
    var rows: [2]Row = undefined;
    var strings: [2][5][40]u8 = undefined;
    for (run.accounts, &rows, &strings) |account, *row, *storage| {
        const fees = account.fee_schedule.?;
        const spot = account.venue == 1;
        row.* = .{
            .venue = try std.fmt.bufPrint(&storage[0], "{d}", .{account.venue}),
            .account = try std.fmt.bufPrint(&storage[1], "{d}", .{account.identity}),
            .product = if (spot) "spot" else "linear",
            .fee_asset = try std.fmt.bufPrint(&storage[2], "{d}", .{if (spot) base_asset else account.settlement_asset}),
            .maker_percent = try std.fmt.bufPrint(&storage[3], "{d}.{d:0>4}", .{ fees.maker_ppm / 10_000, fees.maker_ppm % 10_000 }),
            .taker_percent = try std.fmt.bufPrint(&storage[4], "{d}.{d:0>4}", .{ fees.taker_ppm / 10_000, fees.taker_ppm % 10_000 }),
        };
    }
    const file = try dir.createFile(io, "manual-fees.json", .{ .exclusive = true });
    defer file.close(io);
    var buffer: [1024]u8 = undefined;
    var output = file.writer(io, &buffer);
    try std.json.Stringify.value(.{ .schema = "manual_fee_schedules_v1", .version = "1", .revisions = .{rows} }, .{}, &output.interface);
    try output.interface.flush();
}
