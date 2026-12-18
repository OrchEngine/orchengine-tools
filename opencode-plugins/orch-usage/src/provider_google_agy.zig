//! Google AGY (Antigravity) quota: the `gemini` and `claude_gpt` pools.
//!
//! Source: `POST https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary`
//! (`opencode-plugins/opencode-quota/src/lib/google-agy.ts`,
//! `google-oauth-quota.ts`, `agy-cli-quota.ts`). Two kinds of account:
//!
//! 1. OpenCode logins, integration ids `google-agy`, `opencode-agy-auth`,
//!    `google-agy-auth`, and `google` when `methodID` is `antigravity`. `value`
//!    fields used: `access`, `expires` (epoch ms), `refresh` (may be packed as
//!    `refreshToken|projectId|managedProjectId`), `managedProjectId`,
//!    `quotaProjectId`, `projectId`/`projectID`, `email`/`accountEmail`/`login`.
//!    The request body is `{"project": <project id>}`.
//! 2. The Antigravity CLI's own login, read read-only from the desktop secret
//!    service (`secret-tool lookup service gemini username antigravity`); the
//!    request body is `{}`.
//!
//! Row ids: `google-agy.<pool>.<window>` (`gemini.weekly`,
//! `claude_gpt.five_hour`, ...), matching the TypeScript keys. When more than
//! one account is checked, every id gains the account key:
//! `google-agy.<account key>.<pool>.<window>` (`cli` for the CLI login). Rows
//! carry no `credential_id`: the pools are shared quota, not per OpenCode login.
//!
//! The binary never refreshes tokens, so an expired access token is reported as
//! such. Not ported: refreshing through the companion plugin's OAuth client,
//! running `agy models` to refresh the CLI token, the `google` pool-file check
//! for legacy `methodID: oauth` imports, and project ids from the environment
//! or OpenCode config.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const http = @import("http_json.zig");
const rows_mod = @import("rows.zig");

pub const provider_id = "google-agy";
pub const provider_name = "Google AGY";
pub const quota_url = "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary";
const user_agent = "antigravity/cli/1.5.8 darwin/amd64";

/// Integration ids in the TypeScript's `AGY_AUTH_KEYS` order.
const auth_keys = [_][]const u8{ "google", "google-agy", "opencode-agy-auth", "google-agy-auth" };

pub fn handles(integration_id: []const u8) bool {
    for (auth_keys) |key| if (std.mem.eql(u8, key, integration_id)) return true;
    return false;
}

pub const Account = struct {
    /// `Credential.id` of an OpenCode login; null for the CLI login.
    credential_id: ?[]const u8,
    /// Email or login name, when known.
    label: ?[]const u8,
    access: ?[]const u8,
    expires_ms: ?i64,
    /// Required for OpenCode logins, absent for the CLI login.
    project_id: ?[]const u8,
    is_cli: bool,
};

/// One account per Antigravity OpenCode login, in auth-key order. Logins that
/// share a token and project are one account.
pub fn accountsFromCredentials(arena: Allocator, creds: []const types.Credential) Allocator.Error![]const Account {
    var accounts: std.ArrayList(Account) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (auth_keys) |auth_key| {
        for (creds) |cred| {
            if (!std.mem.eql(u8, cred.integration_id, auth_key)) continue;
            if (http.credentialMethod(cred.value) != .oauth) continue;
            if (std.mem.eql(u8, auth_key, "google")) {
                // `google` also holds Gemini CLI logins; only Antigravity's are ours.
                const method = http.credentialStr(cred.value, "methodID") orelse continue;
                if (!std.mem.eql(u8, method, "antigravity")) continue;
            }
            const packed_refresh = http.credentialStr(cred.value, "refresh") orelse "";
            var parts = std.mem.splitScalar(u8, packed_refresh, '|');
            const refresh_token = std.mem.trim(u8, parts.next() orelse "", " \t");
            const packed_project = nonEmptyText(parts.next());
            const packed_managed = nonEmptyText(parts.next());
            const access = http.credentialStr(cred.value, "access");
            const project_id = http.credentialStr(cred.value, "managedProjectId") orelse
                http.credentialStr(cred.value, "quotaProjectId") orelse
                packed_managed orelse
                http.credentialStr(cred.value, "projectId") orelse
                http.credentialStr(cred.value, "projectID") orelse
                packed_project;

            const identity = if (refresh_token.len > 0) refresh_token else access orelse cred.id;
            const dedupe_key = try std.fmt.allocPrint(arena, "{s}\n{s}", .{ identity, project_id orelse "" });
            if (containsText(seen.items, dedupe_key)) continue;
            try seen.append(arena, dedupe_key);

            const expires: ?i64 = if (http.credentialNum(cred.value, "expires")) |e| @intFromFloat(e) else null;
            try accounts.append(arena, .{
                .credential_id = cred.id,
                .label = http.credentialStr(cred.value, "email") orelse
                    http.credentialStr(cred.value, "accountEmail") orelse
                    http.credentialStr(cred.value, "login"),
                .access = access,
                .expires_ms = expires,
                .project_id = project_id,
                .is_cli = false,
            });
        }
    }
    return accounts.toOwnedSlice(arena);
}

fn nonEmptyText(text: ?[]const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text orelse return null, " \t");
    return if (trimmed.len == 0) null else trimmed;
}

fn containsText(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

/// The Antigravity CLI login from the secret service, or null when
/// `secret-tool` is missing, the entry is absent or unreadable. Read-only.
pub fn readCliAccount(arena: Allocator, io: Io) Allocator.Error!?Account {
    const result = std.process.run(arena, io, .{
        .argv = &.{ "secret-tool", "lookup", "service", "gemini", "username", "antigravity" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return parseCliCredential(arena, result.stdout);
}

/// Parse the secret-service payload `{"token":{"access_token","refresh_token","expiry"},"id_token_email"}`.
pub fn parseCliCredential(arena: Allocator, text: []const u8) Allocator.Error!?Account {
    const root = try http.parseJson(arena, std.mem.trim(u8, text, " \t\r\n")) orelse return null;
    const token = http.get(root, "token") orelse return null;
    if (http.asObject(token) == null) return null;
    const access = http.str(token, "access_token");
    const refresh = http.str(token, "refresh_token");
    if (access == null and refresh == null) return null;
    const expires_ms = if (http.str(token, "expiry")) |expiry| rows_mod.parseIsoMs(expiry) else null;
    return .{
        .credential_id = null,
        .label = http.str(root, "id_token_email"),
        .access = access,
        .expires_ms = expires_ms,
        .project_id = null,
        .is_cli = true,
    };
}

/// Check one account. `id_prefix` is `google-agy` or `google-agy.<account key>`.
pub fn fetchAccount(arena: Allocator, io: Io, account: Account, now_ms: i64, id_prefix: []const u8) Allocator.Error!rows_mod.Outcome {
    const access = account.access orelse return .{ .failure = if (account.is_cli)
        "Antigravity CLI token expired; run `agy` to refresh it"
    else
        http.login_expired_text };
    if (account.expires_ms) |expires| {
        if (expires <= now_ms) return .{ .failure = if (account.is_cli)
            "Antigravity CLI token expired; run `agy` to refresh it"
        else
            http.login_expired_text };
    }

    var body: []const u8 = "{}";
    if (!account.is_cli) {
        const project = account.project_id orelse
            return .{ .failure = "Antigravity login has no project id" };
        var out: std.Io.Writer.Allocating = .init(arena);
        // An allocating writer only fails when allocation does.
        std.json.Stringify.value(.{ .project = project }, .{}, &out.writer) catch return error.OutOfMemory;
        body = out.written();
    }
    const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{access});
    const request_id = try uuidV4(arena, io);
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = user_agent },
        .{ .name = "x-activity-request-id", .value = request_id },
    };
    const reply = http.send(arena, io, .{
        .method = .POST,
        .url = quota_url,
        .headers = &headers,
        .payload = body,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = http.sendFailureText(err) },
    };
    if (!reply.ok()) return .{ .failure = try http.failureText(arena, provider_name, reply.status) };

    const context: rows_mod.RowContext = .{
        .id_prefix = id_prefix,
        .provider_id = provider_id,
        .account = account.label orelse if (account.is_cli) "CLI" else null,
        .now_ms = now_ms,
    };
    const rows = parseQuota(arena, reply.body, context) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return .{ .failure = "Google AGY returned a reply that is not JSON" },
        error.NoQuotaData => return .{ .failure = "Quota summary API unavailable" },
    };
    return .{ .rows = rows };
}

fn uuidV4(arena: Allocator, io: Io) Allocator.Error![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(arena, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

const BucketWindow = enum { five_hour, weekly };

const Bucket = struct {
    family: []const u8,
    window: BucketWindow,
    bucket_id: ?[]const u8,
    bucket_label: ?[]const u8,
    remaining_fraction: f64,
    resets_at_ms: ?i64,

    fn identityEql(a: Bucket, b: Bucket) bool {
        if (!std.mem.eql(u8, a.family, b.family) or a.window != b.window) return false;
        const left = a.bucket_id orelse a.bucket_label orelse @tagName(a.window);
        const right = b.bucket_id orelse b.bucket_label orelse @tagName(b.window);
        return std.mem.eql(u8, left, right);
    }
};

fn normalizeWindow(arena: Allocator, value: ?std.json.Value) Allocator.Error!?BucketWindow {
    const text = http.nonEmpty(value orelse return null) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    var pending_separator = false;
    for (text) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '-') {
            pending_separator = true;
            continue;
        }
        if (pending_separator) try out.append(arena, '_');
        pending_separator = false;
        try out.append(arena, std.ascii.toUpper(byte));
    }
    if (pending_separator) try out.append(arena, '_');
    if (std.mem.eql(u8, out.items, "WEEKLY")) return .weekly;
    if (std.mem.eql(u8, out.items, "FIVE_HOUR") or std.mem.eql(u8, out.items, "5H")) return .five_hour;
    return null;
}

/// Only the two shared pools get canonical names; a model-specific group keeps
/// its own name.
fn normalizeFamily(arena: Allocator, value: ?std.json.Value) Allocator.Error!?[]const u8 {
    const display_name = http.nonEmpty(value orelse return null) orelse return null;
    const lower = try std.ascii.allocLowerString(arena, display_name);
    var collapsed: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (lower) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') {
            pending_space = true;
            continue;
        }
        if (pending_space) try collapsed.append(arena, ' ');
        pending_space = false;
        try collapsed.append(arena, byte);
    }
    if (std.mem.eql(u8, collapsed.items, "gemini") or std.mem.eql(u8, collapsed.items, "gemini models")) return "Gemini Models";
    if (std.mem.find(u8, collapsed.items, "claude") != null and std.mem.find(u8, collapsed.items, "gpt") != null) {
        return "Claude and GPT models";
    }
    return display_name;
}

fn familyRank(family: []const u8) u8 {
    if (std.mem.eql(u8, family, "Gemini Models")) return 0;
    if (std.mem.eql(u8, family, "Claude and GPT models")) return 1;
    return 2;
}

/// Gemini before Claude/GPT before other families, then weekly before 5h.
fn bucketLessThan(_: void, left: Bucket, right: Bucket) bool {
    const left_rank = familyRank(left.family);
    const right_rank = familyRank(right.family);
    if (left_rank != right_rank) return left_rank < right_rank;
    const family_order = std.mem.order(u8, left.family, right.family);
    if (family_order != .eq) return family_order == .lt;
    if (left.window != right.window) return left.window == .weekly;
    const label_order = std.mem.order(u8, left.bucket_label orelse "", right.bucket_label orelse "");
    if (label_order != .eq) return label_order == .lt;
    return std.mem.order(u8, left.bucket_id orelse "", right.bucket_id orelse "") == .lt;
}

fn toBucket(arena: Allocator, bucket: std.json.Value, family: []const u8) Allocator.Error!?Bucket {
    if (http.asObject(bucket) == null or http.truthy(bucket, "disabled")) return null;
    const window = try normalizeWindow(arena, http.get(bucket, "window")) orelse return null;
    const fraction = http.num(bucket, "remainingFraction") orelse return null;
    const reset = if (http.str(bucket, "resetTime")) |text| rows_mod.parseIsoMs(text) else null;
    return .{
        .family = family,
        .window = window,
        .bucket_id = http.str(bucket, "bucketId"),
        .bucket_label = http.str(bucket, "displayName"),
        .remaining_fraction = fraction,
        .resets_at_ms = reset,
    };
}

fn addBuckets(arena: Allocator, out: *std.ArrayList(Bucket), buckets: ?[]const std.json.Value, family: ?[]const u8) Allocator.Error!void {
    const family_name = family orelse return;
    for (buckets orelse return) |bucket| {
        if (try toBucket(arena, bucket, family_name)) |parsed| try out.append(arena, parsed);
    }
}

fn formatFamilyLabel(family: []const u8) []const u8 {
    if (std.mem.eql(u8, family, "Gemini Models")) return "Gemini";
    if (std.mem.eql(u8, family, "Claude and GPT models")) return "Claude/GPT";
    return family;
}

pub const ParseError = error{ InvalidJson, NoQuotaData, OutOfMemory };

/// Parse a quota-summary reply into rows (grouped summary first, else the
/// top-level buckets; duplicates keep the most constrained). Pure.
pub fn parseQuota(arena: Allocator, body: []const u8, context: rows_mod.RowContext) ParseError![]const types.Row {
    const root = try http.parseJson(arena, body) orelse return error.InvalidJson;
    if (http.asObject(root) == null) return error.InvalidJson;

    var found: std.ArrayList(Bucket) = .empty;
    if (http.array(root, "groups")) |groups| {
        for (groups) |group| {
            if (http.asObject(group) == null) continue;
            try addBuckets(arena, &found, http.array(group, "buckets"), try normalizeFamily(arena, http.get(group, "displayName")));
        }
    }
    if (found.items.len == 0) {
        const family = try normalizeFamily(arena, http.get(root, "description")) orelse "Quota Summary";
        try addBuckets(arena, &found, http.array(root, "buckets"), family);
    }

    var unique: std.ArrayList(Bucket) = .empty;
    for (found.items) |bucket| {
        var merged = false;
        for (unique.items) |*existing| {
            if (!existing.identityEql(bucket)) continue;
            if (bucket.remaining_fraction < existing.remaining_fraction) existing.* = bucket;
            merged = true;
            break;
        }
        if (!merged) try unique.append(arena, bucket);
    }
    if (unique.items.len == 0) return error.NoQuotaData;
    std.mem.sort(Bucket, unique.items, {}, bucketLessThan);

    var out: std.ArrayList(types.Row) = .empty;
    for (unique.items) |bucket| {
        const family_label = formatFamilyLabel(bucket.family);
        const pool = try rows_mod.keySlug(arena, family_label);
        if (pool.len == 0) continue;
        const window_key = @tagName(bucket.window);
        const window_label = if (bucket.window == .weekly) "Weekly" else "5h";
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ pool, window_key }),
            .label = try std.fmt.allocPrint(arena, "{s} {s}", .{ family_label, window_label }),
            .window = if (bucket.window == .weekly) .weekly else .five_hour,
            .percent_remaining = std.math.clamp(bucket.remaining_fraction, 0, 1) * 100,
            .resets_at_ms = bucket.resets_at_ms,
        }));
    }
    const rows = try out.toOwnedSlice(arena);
    try rows_mod.uniqueIds(arena, rows);
    return rows;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const test_now_ms: i64 = 1_766_000_000_000;

fn testContext() rows_mod.RowContext {
    return .{ .id_prefix = "google-agy", .provider_id = provider_id, .account = "me@example.com", .now_ms = test_now_ms };
}

test "grouped summary produces gemini and claude_gpt pools in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"groups":[
        \\ {"displayName":"Claude and GPT models","buckets":[
        \\   {"bucketId":"cg-5h","window":"FIVE_HOUR","remainingFraction":0.5,"resetTime":"2025-12-18T20:00:00Z"},
        \\   {"bucketId":"cg-wk","window":"WEEKLY","remainingFraction":0.25,"resetTime":"2025-12-20T20:00:00Z","remainingAmount":"120"}]},
        \\ {"displayName":"Gemini","buckets":[
        \\   {"bucketId":"g-5h","window":"five-hour","remainingFraction":1,"resetTime":"2025-12-18T22:00:00Z"},
        \\   {"bucketId":"g-wk","window":"weekly","remainingFraction":0.8},
        \\   {"bucketId":"g-off","window":"weekly","remainingFraction":0.1,"disabled":true},
        \\   {"bucketId":"g-bad","window":"monthly","remainingFraction":0.1}]}]}
    ;
    const rows = try parseQuota(arena, body, testContext());
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("google-agy.gemini.weekly", rows[0].id);
    try testing.expectEqualStrings("Gemini Weekly", rows[0].label);
    try testing.expectEqual(@as(f64, 80), rows[0].percent_remaining.?);
    try testing.expectEqual(types.Window.weekly, rows[0].window.?);
    try testing.expectEqualStrings("google-agy.gemini.five_hour", rows[1].id);
    try testing.expectEqualStrings("Gemini 5h", rows[1].label);
    try testing.expectEqualStrings("100% left", rows[1].value_text);
    try testing.expectEqualStrings("google-agy.claude_gpt.weekly", rows[2].id);
    try testing.expectEqualStrings("Claude/GPT Weekly", rows[2].label);
    try testing.expectEqualStrings("25% left", rows[2].value_text);
    try testing.expectEqualStrings("google-agy.claude_gpt.five_hour", rows[3].id);
    try testing.expectEqual(@as(i64, 1_766_088_000_000), rows[3].resets_at_ms.?);
    try testing.expectEqualStrings("me@example.com", rows[3].account.?);
    try testing.expect(rows[3].credential_id == null);
}

test "duplicates keep the most constrained; top-level buckets and unknown families" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dup =
        \\{"groups":[{"displayName":"Gemini Models","buckets":[
        \\ {"bucketId":"a","window":"WEEKLY","remainingFraction":0.9},
        \\ {"bucketId":"a","window":"WEEKLY","remainingFraction":0.3}]}]}
    ;
    const rows = try parseQuota(arena, dup, testContext());
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(@as(f64, 30), rows[0].percent_remaining.?);

    const flat =
        \\{"description":"Gemini 4 Argon","buckets":[
        \\ {"bucketId":"x","window":"5H","remainingFraction":0.6},
        \\ {"bucketId":"y","window":"5H","remainingFraction":0.7}]}
    ;
    const flat_rows = try parseQuota(arena, flat, testContext());
    try testing.expectEqual(@as(usize, 2), flat_rows.len);
    try testing.expectEqualStrings("google-agy.gemini_4_argon.five_hour", flat_rows[0].id);
    try testing.expectEqualStrings("google-agy.gemini_4_argon.five_hour_2", flat_rows[1].id);

    try testing.expectError(error.NoQuotaData, parseQuota(arena, "{\"groups\":[]}", testContext()));
    try testing.expectError(error.InvalidJson, parseQuota(arena, "nope", testContext()));
}

test "accounts: project id sources, google filter, dedupe" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        .{ .id = "c1", .integration_id = "google-agy", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"a1\",\"refresh\":\"r1|packed-proj|packed-managed\",\"expires\":1766999999999,\"email\":\"me@example.com\"}")).? },
        .{ .id = "c2", .integration_id = "google-agy", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"a1b\",\"refresh\":\"r1|packed-proj|packed-managed\"}")).? },
        .{ .id = "c3", .integration_id = "google", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"g\",\"refresh\":\"r3|p3\",\"methodID\":\"oauth\"}")).? },
        .{ .id = "c4", .integration_id = "google", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"g4\",\"refresh\":\"r4\",\"methodID\":\"antigravity\",\"metadata\":{\"projectId\":\"meta-proj\"}}")).? },
        .{ .id = "c5", .integration_id = "openai", .value = .null },
    };
    const accounts = try accountsFromCredentials(arena, &creds);
    try testing.expectEqual(@as(usize, 2), accounts.len);
    // auth-key order: `google` (c4) before `google-agy` (c1)
    try testing.expectEqualStrings("c4", accounts[0].credential_id.?);
    try testing.expectEqualStrings("meta-proj", accounts[0].project_id.?);
    try testing.expectEqualStrings("c1", accounts[1].credential_id.?);
    try testing.expectEqualStrings("packed-managed", accounts[1].project_id.?);
    try testing.expectEqualStrings("me@example.com", accounts[1].label.?);
}

test "CLI credential parsing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const account = (try parseCliCredential(arena, "{\"token\":{\"access_token\":\"at\",\"refresh_token\":\"rt\",\"expiry\":\"2025-12-18T20:00:00Z\"},\"id_token_email\":\"cli@example.com\"}\n")).?;
    try testing.expect(account.is_cli);
    try testing.expectEqualStrings("cli@example.com", account.label.?);
    try testing.expectEqual(@as(i64, 1_766_088_000_000), account.expires_ms.?);
    try testing.expect((try parseCliCredential(arena, "{\"token\":{}}")) == null);
    try testing.expect((try parseCliCredential(arena, "garbage")) == null);
}

test "expired and unusable accounts make no request" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expired: Account = .{ .credential_id = "c", .label = null, .access = "tok", .expires_ms = 5, .project_id = "p", .is_cli = false };
    try testing.expectEqualStrings(http.login_expired_text, (try fetchAccount(arena, testing.io, expired, test_now_ms, "google-agy")).failure);
    const cli: Account = .{ .credential_id = null, .label = null, .access = null, .expires_ms = null, .project_id = null, .is_cli = true };
    try testing.expect(std.mem.find(u8, (try fetchAccount(arena, testing.io, cli, test_now_ms, "google-agy")).failure, "agy") != null);
    const no_project: Account = .{ .credential_id = "c", .label = null, .access = "tok", .expires_ms = null, .project_id = null, .is_cli = false };
    try testing.expectEqualStrings("Antigravity login has no project id", (try fetchAccount(arena, testing.io, no_project, test_now_ms, "google-agy")).failure);
}
