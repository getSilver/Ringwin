const canonical = @import("canonical_event.zig");

const decision_namespace: u64 = 0x5344;
const dispatch_namespace: u64 = 0x5347;

pub fn decision(run: canonical.SimulationRunIdentity) u64 {
    return (decision_namespace << 48) | @as(u64, run);
}

pub fn dispatch(run: canonical.SimulationRunIdentity) u64 {
    return (dispatch_namespace << 48) | @as(u64, run);
}

pub fn decisionRun(stream: u64) ?canonical.SimulationRunIdentity {
    return if (stream >> 48 == decision_namespace) @truncate(stream) else null;
}

pub fn dispatchRun(stream: u64) ?canonical.SimulationRunIdentity {
    return if (stream >> 48 == dispatch_namespace) @truncate(stream) else null;
}

pub fn validateFact(stream: u64, expected_fact_stream: ?canonical.StreamIdentity, envelope: canonical.EventEnvelope) !void {
    const origin = canonical.FactOrigin.fromStream(envelope.identity.stream);
    const run = decisionRun(stream);
    const account_fact = envelope.exchange_account != null or envelope.scope == .account;
    if (origin) |fact| {
        const fact_run = fact.simulated_venue;
        if (!account_fact or run != fact_run or fact_run == 0 or expected_fact_stream != envelope.identity.stream or
            envelope.source_stream != envelope.identity.stream or envelope.raw_evidence.stream != envelope.identity.stream)
            return error.FactOriginMismatch;
    } else if ((run != null and account_fact) or
        canonical.FactOrigin.fromStream(envelope.source_stream) != null or
        canonical.FactOrigin.fromStream(envelope.raw_evidence.stream) != null)
        return error.FactOriginMismatch;
}
