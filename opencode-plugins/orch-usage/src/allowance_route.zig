//! Which messages draw on which subscription pool, and for which login.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const types = @import("types.zig");

/// A message with its real-API price already worked out, so the estimator does not depend on
/// the price table. `message` strings must outlive the estimate.
pub const PricedMessage = struct {
    message: types.Message,
    /// What the message would cost at the public API price; null when the model has no price.
    api_usd: ?f64 = null,
    /// Free or Zen models never draw on a subscription pool.
    free: bool = false,
};

/// The quota provider a message burns from, and the named pool of it the model is routed to
/// ("" when the model has none). Every message also burns the provider's general pool.
pub const Route = struct {
    provider_id: []const u8,
    pool: []const u8,
};

/// A message as the tally sees it: time-ordered, no longer tied to its source record.
pub const PoolMessage = struct {
    time_ms: i64,
    provider_id: []const u8,
    model_id: []const u8,
    api_usd: ?f64,
    tokens: u64,
    /// False for a message of unknown login in a multi-login provider: it may have burned this
    /// pool, so it blocks attribution, but it can never be credited to a model.
    own: bool,
};

pub const Relation = enum { skip, own, unassigned };

/// What a pool looks like to the messages: its provider, pool name, login and how many logins
/// the provider has in the readings.
pub const Scope = struct {
    provider_id: []const u8,
    pool: []const u8,
    credential_id: ?[]const u8,
    accounts_in_provider: usize,
};

const antigravity_pools = [_][]const u8{ "gemini", "claude_gpt" };
const anthropic_pools = [_][]const u8{"weekly_fable"};

/// The subscription pool a message burns from, by its provider and model.
pub fn poolOfModel(provider_id: []const u8, model_id: []const u8) Route {
    if (eql(provider_id, "antigravity") or eql(provider_id, "opencode-agy-auth") or eql(provider_id, "google-agy")) {
        const pool = if (mem.startsWith(u8, model_id, "gemini")) "gemini" else "claude_gpt";
        return .{ .provider_id = "google-agy", .pool = pool };
    }
    if (eql(provider_id, "github-copilot")) return .{ .provider_id = "copilot", .pool = "" };
    if (eql(provider_id, "codex") or eql(provider_id, "chatgpt")) return .{ .provider_id = "openai", .pool = "" };
    if (eql(provider_id, "anthropic") and mem.find(u8, model_id, "fable") != null) {
        return .{ .provider_id = provider_id, .pool = "weekly_fable" };
    }
    return .{ .provider_id = provider_id, .pool = "" };
}

fn eql(a: []const u8, b: []const u8) bool {
    return mem.eql(u8, a, b);
}

/// Named pools a provider routes by model; none for a provider without explicit routing, whose
/// pools then see the provider's whole message list.
fn namedPools(provider_id: []const u8) []const []const u8 {
    if (eql(provider_id, "google-agy")) return &antigravity_pools;
    if (eql(provider_id, "anthropic")) return &anthropic_pools;
    return &.{};
}

fn routesPool(provider_id: []const u8, pool: []const u8) bool {
    for (namedPools(provider_id)) |known| {
        if (eql(known, pool)) return true;
    }
    return false;
}

/// How `priced` relates to a pool: not at all, burning it (own), or possibly burning it through
/// a login it does not name (unassigned). A provider's general pool ("") sees every message of
/// the provider, so one message can burn the general pool and a named pool (Fable usage counts
/// against both the weekly limit and the Fable-only one); a named pool the provider routes by
/// model sees only the models routed to it.
pub fn relation(scope: Scope, priced: PricedMessage) Relation {
    if (priced.free) return .skip;
    const message = priced.message;
    const model_route = poolOfModel(message.provider_id, message.model_id);
    if (!eql(model_route.provider_id, scope.provider_id)) return .skip;
    if (routesPool(scope.provider_id, scope.pool) and !eql(model_route.pool, scope.pool)) return .skip;
    const pool_login = scope.credential_id orelse return .own;
    const login = message.credential_id orelse {
        return if (scope.accounts_in_provider == 1) .own else .unassigned;
    };
    return if (eql(login, pool_login)) .own else .skip;
}

fn tokenTotal(tokens: types.Tokens) u64 {
    return tokens.input + tokens.output + tokens.reasoning + tokens.cache_read + tokens.cache_write;
}

fn byTime(_: void, a: PoolMessage, b: PoolMessage) bool {
    return a.time_ms < b.time_ms;
}

/// The messages that can burn the pool described by `scope`, oldest first.
pub fn poolMessages(arena: Allocator, scope: Scope, messages: []const PricedMessage) ![]PoolMessage {
    var list: std.ArrayList(PoolMessage) = .empty;
    for (messages) |priced| {
        const how = relation(scope, priced);
        if (how == .skip) continue;
        const message = priced.message;
        try list.append(arena, .{
            .time_ms = message.time_ms,
            .provider_id = message.provider_id,
            .model_id = message.model_id,
            .api_usd = priced.api_usd,
            .tokens = tokenTotal(message.tokens),
            .own = how == .own,
        });
    }
    mem.sort(PoolMessage, list.items, {}, byTime);
    return list.items;
}

/// The first message at or after `from_ms` (messages sorted by time).
pub fn firstAtOrAfter(messages: []const PoolMessage, from_ms: i64) usize {
    var lo: usize = 0;
    var hi: usize = messages.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (messages[mid].time_ms < from_ms) lo = mid + 1 else hi = mid;
    }
    return lo;
}

test "antigravity models route by pool and unknown providers pass through" {
    const gemini = poolOfModel("antigravity", "gemini-4-hydrogen");
    try std.testing.expectEqualStrings("google-agy", gemini.provider_id);
    try std.testing.expectEqualStrings("gemini", gemini.pool);
    try std.testing.expectEqualStrings("claude_gpt", poolOfModel("antigravity", "claude-sonnet-5-5").pool);
    try std.testing.expectEqualStrings("copilot", poolOfModel("github-copilot", "gpt-5").provider_id);
    try std.testing.expectEqualStrings("openai", poolOfModel("codex", "gpt-5").provider_id);
    try std.testing.expectEqualStrings("weekly_fable", poolOfModel("anthropic", "claude-fable-5-2").pool);
}
