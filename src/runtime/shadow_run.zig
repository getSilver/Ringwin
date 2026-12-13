//! RunManifest shared by the formal Engine and simulation Gateway.
const std = @import("std");
const canonical = @import("../model/canonical_event.zig");
const streams = @import("../model/shadow_stream.zig");
const trading = @import("../trading/trading_shard.zig");
const Owner = @import("decision_writer.zig").Owner;
const journal = @import("../persistence/journal.zig");

pub const RunManifest = struct {
    run_mode: enum { shadow_simulation },
    simulation_run_identity: canonical.SimulationRunIdentity,
    portfolio: u128,
    strategy_instance: u128,
    strategy_manifest_sha256: []const u8,
    input_dataset: []const u8,
    execution_model: enum { deterministic_ioc_at_limit_v1, live_book_ioc_v1 },
    public_books: []const PublicBook = &.{},
    max_book_age_ns: u64 = 0,
    accounts: []const Account,
    ioc_fee_atoms: i128,
    reducing_ioc_rebate_atoms: i128,
    latency_profile: LatencyProfile = .{},
    funding_schedule: ?FundingSchedule = null,

    pub const LatencyProfile = struct {
        version: u32 = 1,
        venue_arrival_ns: u64 = 0,
        receipt_visibility_ns: u64 = 0,
    };
    pub const FundingSchedule = struct {
        instrument: u128,
        first_utc_ns: u64,
        period_ns: u64,
        slot_count: u32,
        settlements: []const Settlement,

        pub const Settlement = struct {
            slot: u32,
            rate: []const u8,
            mark_ticks: u64,
            evidence_sha256: []const u8,
        };

        pub fn at(self: FundingSchedule, slot: u32) u64 {
            return self.first_utc_ns + slot * self.period_ns;
        }
    };

    pub const Account = struct {
        identity: u128,
        venue: u64,
        settlement_asset: u64,
        opening_balance_atoms: i128,
        portfolio_opening_atoms: i128,
        risk_budget_atoms: i128,
        rules: []const Rule,
        fee_schedule: ?FeeSchedule = null,
    };
    pub const FeeSchedule = struct {
        maker_ppm: u32,
        taker_ppm: u32,
    };
    pub const Rule = struct { instrument: u128, version: u64 };
    pub const PublicBook = struct {
        venue: u64,
        instrument: u128,
        version: u64,
        stream: u64,
        symbol: []const u8,
        lot: []const u8,
        tick: []const u8,
        minimum_lots: u64,
        minimum_notional_atoms: u64 = 0,
    };

    pub fn decisionStream(self: RunManifest) u64 {
        return streams.decision(self.simulation_run_identity);
    }

    pub fn dispatchStream(self: RunManifest) u64 {
        return streams.dispatch(self.simulation_run_identity);
    }

    pub fn factStream(self: RunManifest, account: u128) !canonical.StreamIdentity {
        for (self.accounts, 0..) |entry, index| {
            if (entry.identity == account) return canonical.FactOrigin.simulatedStream(self.simulation_run_identity, @intCast(index));
        }
        return error.RunManifestMismatch;
    }

    pub fn permitsRoute(self: RunManifest, portfolio: u128, account: u128, venue: u64, instrument: u128, version: u64) bool {
        if (portfolio != self.portfolio) return false;
        for (self.accounts) |entry| {
            if (entry.identity != account or entry.venue != venue) continue;
            for (entry.rules) |rule| if (rule.instrument == instrument and rule.version == version) return true;
        }
        return false;
    }
};

pub const Loaded = struct {
    parsed: std.json.Parsed(RunManifest),
    deployment_identity: u128,
    strategy_digest: [32]u8,

    pub fn read(init: std.process.Init, dir: std.Io.Dir) !Loaded {
        const bytes = try dir.readFileAlloc(init.io, "run-manifest.json", init.gpa, .limited(16 * 1024));
        defer init.gpa.free(bytes);
        const parsed = try std.json.parseFromSlice(RunManifest, init.gpa, bytes, .{ .allocate = .alloc_always });
        errdefer parsed.deinit();
        const run = parsed.value;
        if (run.simulation_run_identity == 0 or run.portfolio == 0 or run.strategy_instance == 0 or
            run.input_dataset.len == 0 or run.accounts.len == 0 or run.accounts.len > @import("../trading/deployment_allocation.zig").max_accounts or
            run.ioc_fee_atoms < 0 or run.reducing_ioc_rebate_atoms < 0)
            return error.InvalidRunManifest;
        if (run.latency_profile.version != 1 or run.latency_profile.venue_arrival_ns > run.max_book_age_ns or
            run.latency_profile.receipt_visibility_ns > run.max_book_age_ns)
            return error.InvalidRunManifest;
        var strategy_digest: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&strategy_digest, run.strategy_manifest_sha256);
        for (run.accounts, 0..) |account, index| {
            if (account.identity == 0 or account.venue == 0 or account.settlement_asset == 0 or
                account.opening_balance_atoms <= 0 or account.portfolio_opening_atoms <= 0 or
                account.portfolio_opening_atoms > account.opening_balance_atoms or account.risk_budget_atoms <= 0 or account.rules.len == 0)
                return error.InvalidRunManifest;
            if ((account.fee_schedule == null) != (run.accounts[0].fee_schedule == null)) return error.InvalidRunManifest;
            if (account.fee_schedule) |fees| {
                if (run.execution_model != .live_book_ioc_v1 or fees.maker_ppm > 1_000_000 or fees.taker_ppm > 1_000_000 or
                    run.ioc_fee_atoms != 0 or run.reducing_ioc_rebate_atoms != 0) return error.InvalidRunManifest;
            }
            for (run.accounts[0..index]) |prior| if (prior.identity == account.identity) return error.InvalidRunManifest;
            for (account.rules, 0..) |rule, rule_index| {
                if (rule.instrument == 0 or rule.version == 0) return error.InvalidRunManifest;
                for (account.rules[0..rule_index]) |prior| if (prior.instrument == rule.instrument) return error.InvalidRunManifest;
            }
        }
        switch (run.execution_model) {
            .deterministic_ioc_at_limit_v1 => if (run.public_books.len != 0 or run.max_book_age_ns != 0)
                return error.InvalidRunManifest,
            .live_book_ioc_v1 => {
                if (run.public_books.len != 2 or run.max_book_age_ns == 0) return error.InvalidRunManifest;
                for (run.public_books, 0..) |book, index| {
                    if ((book.venue != 1 and book.venue != 21) or book.stream == 0 or book.symbol.len == 0 or book.minimum_lots == 0)
                        return error.InvalidRunManifest;
                    for (run.accounts) |account| {
                        if (run.permitsRoute(run.portfolio, account.identity, book.venue, book.instrument, book.version)) break;
                    } else return error.InvalidRunManifest;
                    for (run.public_books[0..index]) |prior| {
                        if (prior.instrument == book.instrument or prior.stream == book.stream) return error.InvalidRunManifest;
                    }
                }
            },
        }
        if (run.funding_schedule) |schedule| {
            if (schedule.first_utc_ns == 0 or schedule.period_ns == 0 or schedule.slot_count == 0)
                return error.InvalidRunManifest;
            _ = try std.math.add(u64, schedule.first_utc_ns, try std.math.mul(u64, schedule.slot_count, schedule.period_ns));
            const book_version = for (run.public_books) |book| {
                if (book.venue == 21 and book.instrument == schedule.instrument) break book.version;
            } else return error.InvalidRunManifest;
            var scope_count: usize = 0;
            for (run.accounts) |account| {
                if (run.permitsRoute(run.portfolio, account.identity, 21, schedule.instrument, book_version)) scope_count += 1;
            }
            if (scope_count != 1) return error.InvalidRunManifest;
            for (schedule.settlements, 0..) |row, index| {
                const rate = try canonical.Decimal.parse(row.rate);
                var digest: [32]u8 = undefined;
                _ = try std.fmt.hexToBytes(&digest, row.evidence_sha256);
                if (row.slot >= schedule.slot_count or (index != 0 and row.slot <= schedule.settlements[index - 1].slot) or
                    row.mark_ticks == 0 or @abs(rate.coefficient) > std.math.pow(u128, 10, rate.scale) or
                    std.mem.allEqual(u8, &digest, 0)) return error.InvalidRunManifest;
            }
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return .{
            .parsed = parsed,
            .deployment_identity = std.mem.readInt(u128, digest[0..16], .little),
            .strategy_digest = strategy_digest,
        };
    }

    pub fn validateDeployment(self: Loaded, shard: *const trading.TradingShard) !void {
        const run = self.parsed.value;
        const deployment = &shard.deployment;
        const domain = deployment.domain(shard.decision_domain_identity) orelse return error.RunManifestMismatch;
        if (deployment.header.?.identity != self.deployment_identity or domain.stream != run.decisionStream() or
            deployment.domain_count != 1 or deployment.portfolio_count != 0 or domain.portfolio != run.portfolio or
            deployment.account_count != run.accounts.len or shard.strategyAuthority(run.strategy_instance).portfolio_identity != run.portfolio)
            return error.RunManifestMismatch;
        var rule_count: usize = 0;
        const assets = shard.activatedAssets();
        for (run.accounts, deployment.accounts[0..deployment.account_count]) |account, deployed| {
            const state = shard.accountState(account.identity) orelse return error.RunManifestMismatch;
            if (deployed.identity != account.identity or deployed.environment != .simulation or deployed.venue != account.venue or
                state.economic_projection.settlement_asset != account.settlement_asset or
                deployment.portfolioSliceLimit(account.identity, account.settlement_asset, run.portfolio) != account.risk_budget_atoms)
                return error.RunManifestMismatch;
            for (account.rules) |rule| {
                if (deployment.owner(account.identity, rule.instrument) != domain.identity) return error.RunManifestMismatch;
                const instrument = shard.pairInstrument(account.identity, rule.instrument) orelse return error.RunManifestMismatch;
                if (instrument.rules.version != rule.version) return error.RunManifestMismatch;
                if (account.fee_schedule) |fees|
                    if (instrument.margin.fee_ppm != fees.taker_ppm) return error.RunManifestMismatch;
                for (run.public_books) |book| {
                    if (book.instrument != rule.instrument) continue;
                    if ((book.venue == 1 and instrument.product != .spot) or (book.venue == 21 and instrument.product != .isolated_linear))
                        return error.RunManifestMismatch;
                    try state.instrument_registry.validateVenueUnits(&assets, book.instrument, book.version, try canonical.Decimal.parse(book.lot), try canonical.Decimal.parse(book.tick));
                }
                rule_count += 1;
            }
        }
        if (rule_count != deployment.ownership_count) return error.RunManifestMismatch;
    }

    pub fn validateOpening(self: Loaded, shard: *const trading.TradingShard) !void {
        try self.validateDeployment(shard);
        const run = self.parsed.value;
        for (run.accounts) |account| {
            const state = shard.accountState(account.identity) orelse return error.RunManifestMismatch;
            const economics = &state.economic_projection;
            const portfolio = economics.portfolioLayer(run.portfolio) orelse return error.RunManifestMismatch;
            if (economics.settlement_asset != account.settlement_asset or state.risk_lease_atoms != account.risk_budget_atoms or
                economics.exchange.settlement_balance_atoms != account.opening_balance_atoms or
                portfolio.settlement_balance_atoms != account.portfolio_opening_atoms)
                return error.RunManifestMismatch;
        }
    }

    pub fn verifyOpeningFacts(self: Loaded, owner: *const Owner) !void {
        var evidence: OpeningEvidence = .{ .run = self.parsed.value };
        owner.replayCommittedSegments(.{ .ptr = &evidence, .consume_fn = OpeningEvidence.consume }) catch |err| switch (err) {
            error.OpeningEvidenceComplete => return,
            else => return err,
        };
        return error.RunManifestMismatch;
    }
};

const OpeningEvidence = struct {
    run: RunManifest,
    opened: u8 = 0,
    funded: u8 = 0,

    fn consume(context: *anyopaque, bytes: []const u8) !void {
        const evidence: *OpeningEvidence = @ptrCast(@alignCast(context));
        const expected: u8 = (@as(u8, 1) << @intCast(evidence.run.accounts.len)) - 1;
        var reader = try journal.Reader.init(bytes);
        while (true) switch (try reader.next()) {
            .end => return,
            .record => |record| {
                if (record.flags & journal.input_flag == 0) continue;
                const input = try trading.decodeStableInput(record);
                if (input != .core) continue;
                if (input.core.payload == .host_activated) return error.RunManifestMismatch;
                const scope = input.core.account_scope orelse continue;
                for (evidence.run.accounts, 0..) |account, index| {
                    if (scope != account.identity) continue;
                    const bit = @as(u8, 1) << @intCast(index);
                    switch (input.core.payload) {
                        .opening_balance => |balance| {
                            if (balance.cash_atoms != account.opening_balance_atoms) return error.RunManifestMismatch;
                            evidence.opened |= bit;
                        },
                        .portfolio_transfer => |transfer| {
                            if (evidence.funded & bit != 0) break;
                            if (transfer.portfolio_identity != evidence.run.portfolio or transfer.amount_atoms != account.portfolio_opening_atoms)
                                return error.RunManifestMismatch;
                            evidence.funded |= bit;
                        },
                        else => {},
                    }
                    break;
                }
                if (evidence.opened == expected and evidence.funded == expected) return error.OpeningEvidenceComplete;
            },
        };
    }
};
