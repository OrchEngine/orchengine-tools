//! Which messages draw on which subscription pool, and for which login.
const std = @import("std");
const Allocator = std.mem.Allocator;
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

/// The quota provider and model family a message burns from.
pub const Route = struct {
    provider_id: []const u8,
    family: []const u8,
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

/// What a pool looks like to the messages: its provider, family, login and how many logins
/// the provider has in the readings.
pub const Scope = struct {
    provider_id: []const u8,
    family: []const u8,
    credential_id: ?[]const u8,
    accounts_in_provider: usize,
};

const gemini_families = [_][]const u8{ "gemini", "claude_gpt" };
const anthropic_families = [_][]const u8{ "", "weekly_fable" };

/// The subscription pool a message burns from, by its provider and model.
pub fn poolOfModel(provider_id: []const u8, model_id: []const u8) Route {
    if (eql(provider_id, "antigravity") or eql(provider_id, "opencode-agy-auth") or eql(provider_id, "google-agy")) {
        const family = if (std.mem.startsWith(u8, model_id, "gemini")) "gemini" else "claude_gpt";
        return .{ .provider_id = "google-agy", .family = family };
    }
    if (eql(provider_id, "github-copilot")) return .{ .provider_id = "copilot", .family = "" };
    if (eql(provider_id, "codex") or eql(provider_id, "chatgpt")) return .{ .provider_id = "openai", .family = "" };
    if (eql(provider_id, "anthropic") and std.mem.indexOf(u8, model_id, "fable") != null) {
        return .{ .provider_id = provider_id, .family = "weekly_fable" };
    }
    return .{ .provider_id = provider_id, .family = "" };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Families a provider routes by model; null when it has no explicit routing, and a pool then
/// sees the provider's whole message list.
fn explicitFamilies(provider_id: []const u8) ?[]const []const u8 {
    if (eql(provider_id, "google-agy")) return &gemini_families;
    if (eql(provider_id, "anthropic")) return &anthropic_families;
    return null;
}

fn routesFamily(provider_id: []const u8, family: []const u8) bool {
    const families = explicitFamilies(provider_id) orelse return false;
    for (families) |known| {
        if (eql(known, family)) return true;
    }
    return false;
}

/// How `message` relates to a pool: not at all, or burning it (own), or possibly burning it
/// through a login the message does not name (unassigned).
pub fn relation(scope: Scope, priced: PricedMessage) Relation {
    const message = priced.message;
    if (priced.free or isFreeModel(message)) return .skip;
    const route = poolOfModel(message.provider_id, message.model_id);
    if (!eql(route.provider_id, scope.provider_id)) return .skip;
    if (routesFamily(scope.provider_id, scope.family) and !eql(route.family, scope.family)) return .skip;
    const pool_login = scope.credential_id orelse return .own;
    const login = message.credential_id orelse {
        return if (scope.accounts_in_provider == 1) .own else .unassigned;
    };
    return if (eql(login, pool_login)) .own else .skip;
}

/// Zen provider or a `-free` model, in case the caller did not flag it.
fn isFreeModel(message: types.Message) bool {
    return eql(message.provider_id, "opencode") or std.mem.endsWith(u8, message.model_id, "-free");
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
    std.mem.sort(PoolMessage, list.items, {}, byTime);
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

test "antigravity models route by family and unknown providers pass through" {
    const gemini = poolOfModel("antigravity", "gemini-4-hydrogen");
    try std.testing.expectEqualStrings("google-agy", gemini.provider_id);
    try std.testing.expectEqualStrings("gemini", gemini.family);
    try std.testing.expectEqualStrings("claude_gpt", poolOfModel("antigravity", "claude-sonnet-5-5").family);
    try std.testing.expectEqualStrings("copilot", poolOfModel("github-copilot", "gpt-5").provider_id);
    try std.testing.expectEqualStrings("openai", poolOfModel("codex", "gpt-5").provider_id);
    try std.testing.expectEqualStrings("weekly_fable", poolOfModel("anthropic", "claude-fable-5-2").family);
}
