//! OpenCode Go subscription windows (5h, weekly, monthly).
//!
//! Two sources, tried in this order (`opencode-quota/src/lib/opencode-go.ts`,
//! `opencode-console-auth.ts`):
//!
//! 1. The OpenCode Console sign-in: the active credential of integration `opencode`
//!    with `type: oauth`. `GET <server>/api/go/status` (default server
//!    `https://opencode.ai/console`) with `Authorization: Bearer <access>` and
//!    `x-org-id: <orgID>`. `value` fields: `access`, `expires` (epoch ms),
//!    `metadata.server`, `metadata.orgID`, `metadata.orgName`, `metadata.email`.
//! 2. Go API keys: credentials of integration `opencode-go` (or, when there are
//!    none, the legacy alias `opencode`) with `type: key`/`api`, `value.key`.
//!    `GET https://opencode.ai/zen/go/v1/usage` with `Authorization: Bearer <key>`.
//!
//! Row ids: `opencode-go.five_hour`, `opencode-go.weekly`, `opencode-go.monthly`.
//! With more than one Go API key every id gains the key's credential key:
//! `opencode-go.<credential key>.<window>`. Rows carry no `credential_id`: Go
//! quota is one pool for the subscription, whichever login reads it.
//!
//! A Console 404 or an API-key 403 `EntitlementError` means "not subscribed":
//! the provider shows nothing. When the Console fails for any other reason the
//! keys are tried, and without a usable key the Console failure is the result.
//! The binary never refreshes the Console token.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const http = @import("http_json.zig");
const rows_mod = @import("rows.zig");

pub const provider_id = "opencode-go";
pub const provider_name = "OpenCode Go";
pub const usage_url = "https://opencode.ai/zen/go/v1/usage";
pub const default_console_url = "https://opencode.ai/console";

pub fn handles(integration_id: []const u8) bool {
    return std.mem.eql(u8, integration_id, "opencode") or std.mem.eql(u8, integration_id, "opencode-go");
}

pub const Console = struct {
    access: ?[]const u8,
    expires_ms: ?i64,
    server: []const u8,
    org_id: ?[]const u8,
    /// Organisation name or email, for display.
    account: ?[]const u8,
};

pub const ApiKey = struct {
    credential_id: []const u8,
    key: []const u8,
    alias: ?[]const u8,
};

/// The Console sign-in OpenCode uses: the active `opencode` credential (else the
/// first one) when it is an OAuth login.
pub fn selectConsole(creds: []const types.Credential) ?Console {
    var chosen: ?types.Credential = null;
    for (creds) |cred| {
        if (!std.mem.eql(u8, cred.integration_id, "opencode")) continue;
        if (chosen == null or (cred.active and !chosen.?.active)) chosen = cred;
    }
    const cred = chosen orelse return null;
    if (http.credentialMethod(cred.value) != .oauth) return null;
    const expires: ?i64 = if (http.credentialNum(cred.value, "expires")) |e| @intFromFloat(e) else null;
    return .{
        .access = http.credentialStr(cred.value, "access"),
        .expires_ms = expires,
        .server = safeServer(http.credentialStr(cred.value, "server")) orelse default_console_url,
        .org_id = http.credentialStr(cred.value, "orgID"),
        .account = http.credentialStr(cred.value, "orgName") orelse http.credentialStr(cred.value, "email"),
    };
}

/// A Console server is trusted with the bearer token, so only https (or
/// loopback http for local development) is used.
fn safeServer(server: ?[]const u8) ?[]const u8 {
    const url = std.mem.trimEnd(u8, server orelse return null, "/");
    if (std.mem.startsWith(u8, url, "https://")) return url;
    if (std.mem.startsWith(u8, url, "http://localhost") or std.mem.startsWith(u8, url, "http://127.0.0.1")) return url;
    return null;
}

/// Go API keys: logins under `opencode-go`, else the legacy `opencode` alias,
/// without duplicates of the same key.
pub fn selectKeys(arena: Allocator, creds: []const types.Credential) Allocator.Error![]const ApiKey {
    var primary: std.ArrayList(ApiKey) = .empty;
    var alias: std.ArrayList(ApiKey) = .empty;
    for (creds) |cred| {
        const is_primary = std.mem.eql(u8, cred.integration_id, "opencode-go");
        if (!is_primary and !std.mem.eql(u8, cred.integration_id, "opencode")) continue;
        if (http.credentialMethod(cred.value) != .key) continue;
        const key = http.credentialStr(cred.value, "key") orelse continue;
        const list = if (is_primary) &primary else &alias;
        var duplicate = false;
        for (list.items) |existing| duplicate = duplicate or std.mem.eql(u8, existing.key, key);
        if (duplicate) continue;
        try list.append(arena, .{
            .credential_id = cred.id,
            .key = key,
            .alias = rows_mod.aliasOf(cred.label, provider_name),
        });
    }
    return if (primary.items.len > 0) primary.toOwnedSlice(arena) else alias.toOwnedSlice(arena);
}

/// Check Go: Console first, then API keys. `creds` are all credentials; the
/// ones that are not Go's are ignored.
pub fn fetch(arena: Allocator, io: Io, creds: []const types.Credential, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    var console_failure: ?[]const u8 = null;
    if (selectConsole(creds)) |console| {
        switch (try fetchConsole(arena, io, console, now_ms)) {
            .rows => |rows| return .{ .rows = rows },
            .skip => return .skip,
            .failure => |text| console_failure = text,
        }
    }

    const keys = try selectKeys(arena, creds);
    if (keys.len == 0) return if (console_failure) |text| .{ .failure = text } else .skip;
    const ids = try arena.alloc([]const u8, keys.len);
    for (keys, ids) |key, *id| id.* = key.credential_id;
    const credential_keys = try rows_mod.credentialKeys(arena, ids);

    var rows: std.ArrayList(types.Row) = .empty;
    var first_failure: ?[]const u8 = null;
    for (keys, credential_keys) |key, credential_key| {
        const prefix = if (keys.len == 1)
            provider_id
        else
            try std.fmt.allocPrint(arena, "{s}.{s}", .{ provider_id, credential_key });
        switch (try fetchKey(arena, io, key, now_ms, prefix)) {
            .rows => |found| try rows.appendSlice(arena, found),
            .skip => {},
            .failure => |text| first_failure = first_failure orelse text,
        }
    }
    if (rows.items.len > 0) return .{ .rows = try rows.toOwnedSlice(arena) };
    if (first_failure orelse console_failure) |text| return .{ .failure = text };
    return .skip;
}

fn fetchConsole(arena: Allocator, io: Io, console: Console, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    const access = console.access orelse return .{ .failure = "OpenCode Console login has no access token, sign in again" };
    if (console.expires_ms) |expires| {
        if (expires <= now_ms) return .{ .failure = "OpenCode Console sign-in expired — open OpenCode to refresh it" };
    }
    const url = try std.fmt.allocPrint(arena, "{s}/api/go/status", .{console.server});
    const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{access});
    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.append(arena, .{ .name = "Authorization", .value = bearer });
    try headers.append(arena, .{ .name = "Accept", .value = "application/json" });
    if (console.org_id) |org| try headers.append(arena, .{ .name = "x-org-id", .value = org });
    const reply = http.send(arena, io, .{ .url = url, .headers = headers.items }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = http.sendFailureText(err) },
    };
    // 404 on this member-scoped route is read as "no Go subscription"; 403 stays
    // an ordinary failure (it may be a permission problem, not a plan state).
    if (reply.status == 404) return .skip;
    if (!reply.ok()) return .{ .failure = try http.failureText(arena, "OpenCode Console", reply.status) };

    const context: rows_mod.RowContext = .{
        .id_prefix = provider_id,
        .provider_id = provider_id,
        .account = console.account,
        .now_ms = now_ms,
    };
    const rows = parseConsole(arena, reply.body, context) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotSubscribed => return .skip,
        error.InvalidJson => return .{ .failure = "OpenCode Console returned a reply that is not JSON" },
        error.InvalidResponse => return .{ .failure = "Invalid OpenCode Go API response" },
    };
    return .{ .rows = rows };
}

fn fetchKey(arena: Allocator, io: Io, key: ApiKey, now_ms: i64, id_prefix: []const u8) Allocator.Error!rows_mod.Outcome {
    const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{key.key});
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "Accept", .value = "application/json" },
    };
    const reply = http.send(arena, io, .{ .url = usage_url, .headers = &headers }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = http.sendFailureText(err) },
    };
    if (!reply.ok()) {
        if (try isNotSubscribed(arena, reply)) return .skip;
        return .{ .failure = try http.failureText(arena, provider_name, reply.status) };
    }
    const context: rows_mod.RowContext = .{
        .id_prefix = id_prefix,
        .provider_id = provider_id,
        .account = key.alias,
        .now_ms = now_ms,
    };
    const rows = parseUsage(arena, reply.body, context) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return .{ .failure = "OpenCode Go returned a reply that is not JSON" },
        error.InvalidResponse => return .{ .failure = "Invalid OpenCode Go API response" },
    };
    return .{ .rows = rows };
}

/// 403 with `{"type":"error","error":{"type":"EntitlementError"}}`.
fn isNotSubscribed(arena: Allocator, reply: http.Reply) Allocator.Error!bool {
    if (reply.status != 403) return false;
    const root = try http.parseJson(arena, reply.body) orelse return false;
    const kind = http.str(root, "type") orelse return false;
    const err = http.get(root, "error") orelse return false;
    const err_kind = http.str(err, "type") orelse return false;
    return std.mem.eql(u8, kind, "error") and std.mem.eql(u8, err_kind, "EntitlementError");
}

const Slot = struct { json_key: []const u8, meter_key: []const u8, row_key: []const u8, label: []const u8, window: types.Window };
const slots = [_]Slot{
    .{ .json_key = "rolling", .meter_key = "fiveHour", .row_key = "five_hour", .label = "5h", .window = .five_hour },
    .{ .json_key = "weekly", .meter_key = "week", .row_key = "weekly", .label = "Weekly", .window = .weekly },
    .{ .json_key = "monthly", .meter_key = "month", .row_key = "monthly", .label = "Monthly", .window = .monthly },
};

pub const ParseError = error{ InvalidJson, InvalidResponse, NotSubscribed, OutOfMemory };

/// Parse the API-key usage reply `{"usage":{"rolling","weekly","monthly"}}`.
/// All three windows must be valid. Pure.
pub fn parseUsage(arena: Allocator, body: []const u8, context: rows_mod.RowContext) error{ InvalidJson, InvalidResponse, OutOfMemory }![]const types.Row {
    const root = try http.parseJson(arena, body) orelse return error.InvalidJson;
    const usage = http.get(root, "usage") orelse return error.InvalidResponse;
    if (http.asObject(usage) == null) return error.InvalidResponse;

    var out: std.ArrayList(types.Row) = .empty;
    for (slots) |slot| {
        const window = http.get(usage, slot.json_key) orelse return error.InvalidResponse;
        if (http.asObject(window) == null) return error.InvalidResponse;
        const status = http.str(window, "status") orelse return error.InvalidResponse;
        const exhausted = std.mem.eql(u8, status, "rate-limited");
        if (!exhausted and !std.mem.eql(u8, status, "ok")) return error.InvalidResponse;
        const percent = http.num(window, "percent") orelse return error.InvalidResponse;
        if (percent < 0 or percent > 100) return error.InvalidResponse;
        const reset_text = http.str(window, "resetsAt") orelse return error.InvalidResponse;
        const resets_at = rows_mod.parseIsoMs(reset_text) orelse return error.InvalidResponse;
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = slot.row_key,
            .label = slot.label,
            .window = slot.window,
            .percent_remaining = if (exhausted) 0 else 100 - percent,
            .resets_at_ms = resets_at,
        }));
    }
    return out.toOwnedSlice(arena);
}

fn microCents(value: ?std.json.Value) ?f64 {
    const number = http.numOrNumericString(value orelse return null) orelse return null;
    return if (number >= 0) number else null;
}

/// Parse the Console `/api/go/status` reply. No `access` object (or a null
/// root) means no subscription. Pure.
pub fn parseConsole(arena: Allocator, body: []const u8, context: rows_mod.RowContext) ParseError![]const types.Row {
    const root = try http.parseJson(arena, body) orelse return error.InvalidJson;
    if (root != .null and http.asObject(root) == null) return error.InvalidResponse;
    const access = http.get(root, "access") orelse return error.NotSubscribed;
    if (http.asObject(access) == null) return error.NotSubscribed;
    const meters = http.get(access, "meters") orelse return error.InvalidResponse;
    if (http.asObject(meters) == null) return error.InvalidResponse;
    const ends_at = if (http.str(access, "endsAt")) |text| rows_mod.parseIsoMs(text) else null;

    var out: std.ArrayList(types.Row) = .empty;
    for (slots) |slot| {
        const meter = http.get(meters, slot.meter_key) orelse return error.InvalidResponse;
        if (http.asObject(meter) == null) return error.InvalidResponse;
        const limit = microCents(http.get(meter, "limitMicroCents")) orelse return error.InvalidResponse;
        const used = microCents(http.get(meter, "usedMicroCents")) orelse return error.InvalidResponse;
        const percent: f64 = if (limit == 0)
            (if (used > 0) 100 else 0)
        else
            std.math.clamp(@round(used / limit * 100), 0, 100);
        const own_reset = if (http.str(meter, "resetsAt")) |text| rows_mod.parseIsoMs(text) else null;
        const resets_at = own_reset orelse ends_at orelse return error.InvalidResponse;
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = slot.row_key,
            .label = slot.label,
            .window = slot.window,
            .percent_remaining = 100 - percent,
            .resets_at_ms = resets_at,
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
    return .{ .id_prefix = "opencode-go", .provider_id = provider_id, .now_ms = test_now_ms };
}

test "API key usage reply" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"usage":{
        \\ "rolling":{"status":"ok","percent":30,"resetsAt":"2025-12-18T20:00:00Z"},
        \\ "weekly":{"status":"ok","percent":55.5,"resetsAt":"2025-12-20T20:00:00+00:00"},
        \\ "monthly":{"status":"rate-limited","percent":100,"resetsAt":"2026-01-01T00:00:00Z"}}}
    ;
    const rows = try parseUsage(arena, body, testContext());
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("opencode-go.five_hour", rows[0].id);
    try testing.expectEqualStrings("70% left", rows[0].value_text);
    try testing.expectEqual(types.Window.five_hour, rows[0].window.?);
    try testing.expectEqual(@as(i64, 1_766_088_000_000), rows[0].resets_at_ms.?);
    try testing.expectEqual(@as(f64, 44.5), rows[1].percent_remaining.?);
    try testing.expectEqualStrings("0% left", rows[2].value_text);
    try testing.expectEqual(types.Window.monthly, rows[2].window.?);
}

test "API key usage reply rejects malformed windows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.InvalidResponse, parseUsage(arena, "{\"usage\":{\"rolling\":{\"status\":\"ok\",\"percent\":1,\"resetsAt\":\"2025-12-18T20:00:00Z\"}}}", testContext()));
    try testing.expectError(error.InvalidResponse, parseUsage(arena, "{\"usage\":{\"rolling\":{\"status\":\"weird\",\"percent\":1,\"resetsAt\":\"2025-12-18T20:00:00Z\"},\"weekly\":{},\"monthly\":{}}}", testContext()));
    try testing.expectError(error.InvalidResponse, parseUsage(arena, "{}", testContext()));
    try testing.expectError(error.InvalidJson, parseUsage(arena, "x", testContext()));
}

test "console status reply" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"access":{"endsAt":"2026-01-18T00:00:00Z","meters":{
        \\ "fiveHour":{"limitMicroCents":"1000000","usedMicroCents":"250000","resetsAt":"2025-12-18T20:00:00Z"},
        \\ "week":{"limitMicroCents":5000000,"usedMicroCents":5000000},
        \\ "month":{"limitMicroCents":0,"usedMicroCents":0}}}}
    ;
    const rows = try parseConsole(arena, body, testContext());
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("75% left", rows[0].value_text);
    try testing.expectEqual(@as(i64, 1_766_088_000_000), rows[0].resets_at_ms.?);
    try testing.expectEqualStrings("0% left", rows[1].value_text);
    // Missing per-meter reset falls back to the plan's endsAt.
    try testing.expectEqual(@as(i64, 1_768_694_400_000), rows[1].resets_at_ms.?);
    try testing.expectEqualStrings("100% left", rows[2].value_text);
}

test "console reply without access means not subscribed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.NotSubscribed, parseConsole(arena, "{\"access\":null}", testContext()));
    try testing.expectError(error.NotSubscribed, parseConsole(arena, "null", testContext()));
    try testing.expectError(error.InvalidResponse, parseConsole(arena, "{\"access\":{\"meters\":{}}}", testContext()));
    try testing.expectError(error.InvalidResponse, parseConsole(arena, "[]", testContext()));
}

test "selecting the console login and the go keys" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        .{ .id = "c1", .integration_id = "opencode", .active = false, .value = (try http.parseJson(arena, "{\"type\":\"key\",\"key\":\"zen-key-1\"}")).? },
        .{ .id = "c2", .integration_id = "opencode", .active = true, .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"tok\",\"expires\":1766999999999,\"metadata\":{\"orgID\":\"org_1\",\"orgName\":\"Acme\",\"server\":\"https://console.example.com/\"}}")).? },
        .{ .id = "c3", .integration_id = "opencode-go", .value = (try http.parseJson(arena, "{\"type\":\"key\",\"key\":\"go-key-1\"}")).? },
        .{ .id = "c4", .integration_id = "opencode-go", .value = (try http.parseJson(arena, "{\"type\":\"api\",\"key\":\"go-key-1\"}")).? },
        .{ .id = "c5", .integration_id = "openai", .value = .null },
    };
    const console = selectConsole(&creds).?;
    try testing.expectEqualStrings("tok", console.access.?);
    try testing.expectEqualStrings("org_1", console.org_id.?);
    try testing.expectEqualStrings("Acme", console.account.?);
    try testing.expectEqualStrings("https://console.example.com", console.server);

    const keys = try selectKeys(arena, &creds);
    try testing.expectEqual(@as(usize, 1), keys.len);
    try testing.expectEqualStrings("go-key-1", keys[0].key);

    // Without `opencode-go` keys the legacy alias is used.
    const alias_only = try selectKeys(arena, creds[0..2]);
    try testing.expectEqual(@as(usize, 1), alias_only.len);
    try testing.expectEqualStrings("zen-key-1", alias_only[0].key);

    // Insecure servers are not trusted with the token.
    const insecure = [_]types.Credential{.{ .id = "x", .integration_id = "opencode", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"t\",\"metadata\":{\"server\":\"http://evil.example.com\"}}")).? }};
    try testing.expectEqualStrings(default_console_url, selectConsole(&insecure).?.server);
}

test "not subscribed detection and expired console" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try isNotSubscribed(arena, .{ .status = 403, .body = "{\"type\":\"error\",\"error\":{\"type\":\"EntitlementError\"}}" }));
    try testing.expect(!(try isNotSubscribed(arena, .{ .status = 403, .body = "{\"type\":\"error\",\"error\":{\"type\":\"Other\"}}" })));
    try testing.expect(!(try isNotSubscribed(arena, .{ .status = 401, .body = "{}" })));

    const creds = [_]types.Credential{.{ .id = "c", .integration_id = "opencode", .active = true, .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"t\",\"expires\":10}")).? }};
    const outcome = try fetch(arena, testing.io, &creds, test_now_ms);
    try testing.expect(std.mem.find(u8, outcome.failure, "expired") != null);
}
