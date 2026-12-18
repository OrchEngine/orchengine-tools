//! Anthropic Claude quota, one row set per OpenCode Claude login.
//!
//! Source: `GET https://api.anthropic.com/api/oauth/usage` with the login's
//! OAuth access token and `anthropic-beta: oauth-2025-04-20`
//! (`opencode-plugins/opencode-quota/src/lib/anthropic.ts`).
//!
//! Credentials: integration id `anthropic`, `type: oauth`. `value` fields used:
//! `access` (bearer token), `expires` (epoch ms), `commonAuthPlaceholder`
//! (an auth plugin's fake token: such a login is skipped).
//!
//! Row ids: `anthropic.<credential key>.<key>` with `<key>` one of `five_hour`,
//! `weekly`, `extra_usage` (Usage Credits, monthly) and `weekly_fable`. A plan
//! without a 5-hour limit (Ultra) or weekly limit (Enterprise) has no such row.
//! Every row carries `credential_id`.
//!
//! The binary never refreshes tokens. Not ported: the Claude CLI /
//! `~/.claude` credentials fallback and the in-process 429 cooldown (this
//! process is stateless).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const http = @import("http_json.zig");
const rows_mod = @import("rows.zig");

pub const provider_id = "anthropic";
pub const provider_name = "Claude";
pub const usage_url = "https://api.anthropic.com/api/oauth/usage";
const beta_header = "oauth-2025-04-20";

pub fn handles(integration_id: []const u8) bool {
    return std.mem.eql(u8, integration_id, provider_id);
}

/// Whether the credential is an OAuth login that holds a real token. An auth
/// plugin's placeholder login and API keys are not checked.
pub fn isCheckable(cred: types.Credential) bool {
    if (http.credentialMethod(cred.value) != .oauth) return false;
    if (http.get(cred.value, "commonAuthPlaceholder")) |flag| {
        if (flag == .bool and flag.bool) return false;
    }
    return true;
}

pub fn fetchLogin(arena: Allocator, io: Io, cred: types.Credential, now_ms: i64, id_prefix: []const u8) Allocator.Error!rows_mod.Outcome {
    const access = http.credentialStr(cred.value, "access") orelse
        return .{ .failure = "login has no access token, sign in again" };
    if (http.credentialNum(cred.value, "expires")) |expires| {
        if (expires <= @as(f64, @floatFromInt(now_ms))) return .{ .failure = http.login_expired_text };
    }
    const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{access});
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "anthropic-beta", .value = beta_header },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = "orch-usage/1" },
    };
    const reply = http.send(arena, io, .{ .url = usage_url, .headers = &headers }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = http.sendFailureText(err) },
    };
    if (!reply.ok()) return .{ .failure = try http.failureText(arena, "Anthropic", reply.status) };

    const context: rows_mod.RowContext = .{
        .id_prefix = id_prefix,
        .provider_id = provider_id,
        .account = rows_mod.aliasOf(cred.label, provider_name),
        .credential_id = cred.id,
        .now_ms = now_ms,
    };
    const rows = parseUsage(arena, reply.body, context) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return .{ .failure = "Anthropic returned a reply that is not JSON" },
        error.UnexpectedShape => return .{ .failure = "Unexpected Anthropic quota response shape" },
    };
    return .{ .rows = rows };
}

const QuotaWindow = struct {
    percent_remaining: f64,
    resets_at_ms: ?i64,
};

const used_percent_keys = [_][]const u8{
    "utilization",     "used_percentage", "usedPercentage", "used_percent",
    "usedPercent",     "percent_used",    "percentUsed",
};
const nested_usage_keys = [_][]const u8{ "quota", "usage", "rate_limits", "rateLimits", "oauth_usage", "oauthUsage" };
const reset_keys = [_][]const u8{ "resets_at", "resetsAt", "reset_at", "resetAt" };

fn parseQuotaWindow(window: std.json.Value) ?QuotaWindow {
    if (http.asObject(window) == null) return null;
    var used: ?f64 = null;
    for (used_percent_keys) |key| {
        const field = http.get(window, key) orelse continue;
        if (http.numOrNumericString(field)) |number| {
            used = number;
            break;
        }
    }
    const used_percent = used orelse return null;

    var resets_at_ms: ?i64 = null;
    for (reset_keys) |key| {
        const field = http.get(window, key) orelse continue;
        if (field == .null) continue;
        // A present key decides, like the TypeScript `??` chain; an unparseable
        // value simply gives no reset time.
        if (http.nonEmpty(field)) |text| resets_at_ms = rows_mod.parseIsoMs(text);
        break;
    }
    return .{
        .percent_remaining = rows_mod.clampPercent(100 - used_percent),
        .resets_at_ms = resets_at_ms,
    };
}

/// A usage window under its snake_case or camelCase key.
const WindowState = union(enum) {
    /// An explicit `null`: the plan has no such limit.
    absent,
    /// Missing or malformed.
    unknown,
    window: QuotaWindow,
};

fn readWindow(candidate: std.json.Value, snake: []const u8, camel: []const u8) WindowState {
    if (http.isNull(candidate, snake) or http.isNull(candidate, camel)) return .absent;
    const field = http.get(candidate, snake) orelse http.get(candidate, camel) orelse return .unknown;
    const parsed = parseQuotaWindow(field) orelse return .unknown;
    return .{ .window = parsed };
}

const Windows = struct {
    root: std.json.Value,
    five_hour: ?QuotaWindow,
    seven_day: ?QuotaWindow,
};

/// The first of the response root and its nested usage objects that has the 5h
/// and 7d windows. A plan without one limit sends it as `null` and keeps the
/// other; a missing or malformed window is an unknown shape.
fn findUsageWindows(root: std.json.Value) ?Windows {
    if (http.asObject(root) == null) return null;
    var candidates: [1 + nested_usage_keys.len]?std.json.Value = undefined;
    candidates[0] = root;
    for (nested_usage_keys, 1..) |key, i| candidates[i] = http.get(root, key);
    for (candidates) |maybe| {
        const candidate = maybe orelse continue;
        if (http.asObject(candidate) == null) continue;
        const five = readWindow(candidate, "five_hour", "fiveHour");
        const seven = readWindow(candidate, "seven_day", "sevenDay");
        if (five == .unknown or seven == .unknown) continue;
        if (five == .absent and seven == .absent) continue;
        return .{
            .root = candidate,
            .five_hour = if (five == .window) five.window else null,
            .seven_day = if (seven == .window) seven.window else null,
        };
    }
    return null;
}

/// Share of Usage Credits used: `utilization`, or `used_credits` over
/// `monthly_limit`, which an Enterprise login gets with a null `utilization`.
fn extraUsagePercentRemaining(extra: std.json.Value) ?f64 {
    if (http.asObject(extra) == null) return null;
    const enabled = http.get(extra, "is_enabled") orelse return null;
    if (enabled != .bool or !enabled.bool) return null;
    const used = http.num(extra, "utilization") orelse blk: {
        const credits = http.num(extra, "used_credits") orelse return null;
        const limit = http.num(extra, "monthly_limit") orelse return null;
        if (limit <= 0) return null;
        break :blk credits / limit * 100;
    };
    if (used < 0 or used > 100) return null;
    return 100 - used;
}

/// The `weekly_scoped` limit for the Fable model in the `limits` list.
fn fableWeekly(root: std.json.Value) ?QuotaWindow {
    const limits = http.array(root, "limits") orelse return null;
    for (limits) |limit| {
        const kind = http.str(limit, "kind") orelse continue;
        if (!std.mem.eql(u8, kind, "weekly_scoped")) continue;
        const scope = http.get(limit, "scope") orelse continue;
        const model = http.get(scope, "model") orelse continue;
        const name = http.str(model, "display_name") orelse continue;
        if (!std.mem.eql(u8, name, "Fable")) continue;
        const percent = http.num(limit, "percent") orelse continue;
        const reset = if (http.str(limit, "resets_at")) |text| rows_mod.parseIsoMs(text) else null;
        return .{ .percent_remaining = rows_mod.clampPercent(100 - percent), .resets_at_ms = reset };
    }
    return null;
}

pub const ParseError = error{ InvalidJson, UnexpectedShape, OutOfMemory };

/// Parse a usage reply into rows. Pure.
pub fn parseUsage(arena: Allocator, body: []const u8, context: rows_mod.RowContext) ParseError![]const types.Row {
    const root = try http.parseJson(arena, body) orelse return error.InvalidJson;
    const windows = findUsageWindows(root) orelse return error.UnexpectedShape;

    var out: std.ArrayList(types.Row) = .empty;
    if (windows.five_hour) |w| {
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = "five_hour",
            .label = "5h",
            .window = .five_hour,
            .percent_remaining = w.percent_remaining,
            .resets_at_ms = w.resets_at_ms,
        }));
    }
    if (windows.seven_day) |w| {
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = "weekly",
            .label = "Weekly",
            .window = .weekly,
            .percent_remaining = w.percent_remaining,
            .resets_at_ms = w.resets_at_ms,
        }));
    }
    if (http.get(windows.root, "extra_usage")) |extra| {
        if (extraUsagePercentRemaining(extra)) |remaining| {
            try out.append(arena, try rows_mod.percentRow(arena, context, .{
                .key = "extra_usage",
                .label = "Extra usage",
                .window = .monthly,
                .percent_remaining = remaining,
            }));
        }
    }
    if (fableWeekly(windows.root)) |w| {
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = "weekly_fable",
            .label = "Fable",
            .window = .weekly,
            .percent_remaining = w.percent_remaining,
            .resets_at_ms = w.resets_at_ms,
        }));
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const test_now_ms: i64 = 1_766_000_000_000;

fn testContext() rows_mod.RowContext {
    return .{ .id_prefix = "anthropic.k1", .provider_id = provider_id, .account = "Work", .credential_id = "con_k1", .now_ms = test_now_ms };
}

test "max plan: 5h, weekly, extra usage and Fable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"five_hour":{"utilization":35,"resets_at":"2025-12-17T20:00:00.123456+00:00"},
        \\ "seven_day":{"utilization":"10.5","resets_at":"2025-12-20T08:00:00+00:00"},
        \\ "seven_day_opus":null,
        \\ "extra_usage":{"is_enabled":true,"monthly_limit":5000,"used_credits":1250,"utilization":null},
        \\ "limits":[{"kind":"weekly_scoped","scope":{"model":{"display_name":"Other"}},"percent":1},
        \\           {"kind":"weekly_scoped","scope":{"model":{"display_name":"Fable"}},"percent":80,"resets_at":"2025-12-19T00:00:00Z"}]}
    ;
    const rows = try parseUsage(arena, body, testContext());
    try testing.expectEqual(@as(usize, 4), rows.len);

    try testing.expectEqualStrings("anthropic.k1.five_hour", rows[0].id);
    try testing.expectEqual(@as(f64, 65), rows[0].percent_remaining.?);
    try testing.expectEqualStrings("65% left", rows[0].value_text);
    try testing.expectEqual(@as(i64, 1_766_001_600_123), rows[0].resets_at_ms.?);
    try testing.expectEqualStrings("Work", rows[0].account.?);

    try testing.expectEqualStrings("anthropic.k1.weekly", rows[1].id);
    try testing.expectEqualStrings("90% left", rows[1].value_text);

    try testing.expectEqualStrings("anthropic.k1.extra_usage", rows[2].id);
    try testing.expectEqual(types.Window.monthly, rows[2].window.?);
    try testing.expectEqual(@as(f64, 75), rows[2].percent_remaining.?);
    try testing.expectEqualStrings("", rows[2].detail_text);

    try testing.expectEqualStrings("anthropic.k1.weekly_fable", rows[3].id);
    try testing.expectEqual(@as(f64, 20), rows[3].percent_remaining.?);
    try testing.expectEqual(@as(i64, 1_766_102_400_000), rows[3].resets_at_ms.?);
}

test "ultra plan has no five hour window; nested and camelCase shapes work" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ultra = try parseUsage(arena, "{\"five_hour\":null,\"seven_day\":{\"utilization\":20,\"resets_at\":\"2025-12-20T08:00:00Z\"}}", testContext());
    try testing.expectEqual(@as(usize, 1), ultra.len);
    try testing.expectEqualStrings("anthropic.k1.weekly", ultra[0].id);

    const nested = try parseUsage(arena, "{\"usage\":{\"fiveHour\":{\"usedPercent\":50,\"resetsAt\":\"2025-12-17T20:00:00Z\"},\"sevenDay\":{\"usedPercent\":60}}}", testContext());
    try testing.expectEqual(@as(usize, 2), nested.len);
    try testing.expectEqualStrings("50% left", nested[0].value_text);
    try testing.expectEqualStrings("40% left", nested[1].value_text);
}

test "unknown shapes and disabled extra usage" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.UnexpectedShape, parseUsage(arena, "{\"five_hour\":null,\"seven_day\":null}", testContext()));
    try testing.expectError(error.UnexpectedShape, parseUsage(arena, "{\"five_hour\":{\"utilization\":1}}", testContext()));
    try testing.expectError(error.UnexpectedShape, parseUsage(arena, "[1]", testContext()));
    try testing.expectError(error.InvalidJson, parseUsage(arena, "oops", testContext()));

    const rows = try parseUsage(arena, "{\"five_hour\":{\"utilization\":120},\"seven_day\":{\"utilization\":0},\"extra_usage\":{\"is_enabled\":false,\"utilization\":10}}", testContext());
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(f64, 0), rows[0].percent_remaining.?);
}

test "placeholder and expired logins" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const placeholder: types.Credential = .{ .id = "a", .integration_id = "anthropic", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"fake\",\"commonAuthPlaceholder\":true}")).? };
    try testing.expect(!isCheckable(placeholder));
    const key: types.Credential = .{ .id = "b", .integration_id = "anthropic", .value = (try http.parseJson(arena, "{\"type\":\"key\",\"key\":\"sk\"}")).? };
    try testing.expect(!isCheckable(key));

    const expired: types.Credential = .{ .id = "c", .integration_id = "anthropic", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"tok\",\"expires\":5}")).? };
    try testing.expect(isCheckable(expired));
    const outcome = try fetchLogin(arena, testing.io, expired, test_now_ms, "anthropic.c");
    try testing.expectEqualStrings(http.login_expired_text, outcome.failure);
}
