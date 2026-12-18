//! Quota checks for each provider: turns OpenCode credentials into one
//! `types.Snapshot`.
//!
//! Work is split into units (one per login for OpenAI, Claude and Google AGY
//! accounts; one for OpenCode Go). Units run concurrently under one deadline;
//! each owns a private arena (arenas are not thread safe), and its rows are
//! copied into the caller's arena afterwards. A failing unit never fails the
//! call: it becomes `ok = false` with a scrubbed `error_text` on its provider.
//!
//! A provider with several logins reports `ok = false` when any login failed,
//! but still returns the rows of the logins that worked.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const http = @import("http_json.zig");
const rows_mod = @import("rows.zig");
const openai = @import("provider_openai.zig");
const anthropic = @import("provider_anthropic.zig");
const google_agy = @import("provider_google_agy.zig");
const opencode_go = @import("provider_opencode_go.zig");

/// `std.http.Client.fetch` has no timeout, so every unit shares one deadline,
/// enforced by cancelling the units still running (`runAll`). Units run
/// concurrently, so this also bounds the whole call.
pub const deadline_ms: i64 = 15_000;

/// Every OpenCode integration id a provider reads, from the providers' own lists.
pub const integration_ids = openai.integration_ids ++ anthropic.integration_ids ++
    google_agy.integration_ids ++ opencode_go.integration_ids;

const Provider = enum {
    openai,
    anthropic,
    google_agy,
    opencode_go,

    fn id(provider: Provider) []const u8 {
        return switch (provider) {
            .openai => openai.provider_id,
            .anthropic => anthropic.provider_id,
            .google_agy => google_agy.provider_id,
            .opencode_go => opencode_go.provider_id,
        };
    }

    fn name(provider: Provider) []const u8 {
        return switch (provider) {
            .openai => openai.provider_name,
            .anthropic => anthropic.provider_name,
            .google_agy => google_agy.provider_name,
            .opencode_go => opencode_go.provider_name,
        };
    }
};

const Source = union(enum) {
    login: types.Credential,
    claude: anthropic.Login,
    agy_account: google_agy.Account,
    go: []const types.Credential,
};

/// One piece of work. Lives in the caller's arena; `arena_state` is private to
/// the task that runs the unit until the run ends.
const Unit = struct {
    provider: Provider,
    source: Source,
    /// Names the login in failure messages when a provider has several.
    label: []const u8,
    arena_state: std.heap.ArenaAllocator,
    finished: std.atomic.Value(bool) = .init(false),
    outcome: rows_mod.Outcome = .{ .failure = "no answer" },
    timed_out: bool = false,
};

/// Check every provider that has a usable credential (or only `only`). `env`
/// locates Claude Code's credentials file (`CLAUDE_CONFIG_DIR`, `HOME`).
/// A failing provider becomes `ok = false` with `error_text`; it never fails the call.
/// Everything returned lives in `arena`.
pub fn fetchAll(arena: Allocator, io: Io, env: *const std.process.Environ.Map, creds: []const types.Credential, now_ms: i64, only: ?[]const u8) !types.Snapshot {
    const units = try buildUnits(arena, io, env, creds, only);
    defer for (units) |*unit| unit.arena_state.deinit();
    // One client for the whole call: its connection pool and CA bundle are
    // thread safe, so the concurrent units share one TLS setup. Its allocator
    // must be thread safe too, which an arena is not.
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = io };
    defer client.deinit();
    runAll(arena, &client, units, now_ms, deadline_ms, runUnit);
    return .{ .generated_at_ms = now_ms, .providers = try collect(arena, creds, units) };
}

fn wanted(only: ?[]const u8, provider: Provider) bool {
    const filter = only orelse return true;
    return mem.eql(u8, filter, provider.id());
}

fn newUnit(provider: Provider, source: Source, label: []const u8) Unit {
    return .{
        .provider = provider,
        .source = source,
        .label = label,
        .arena_state = .init(std.heap.smp_allocator),
    };
}

fn buildUnits(arena: Allocator, io: Io, env: *const std.process.Environ.Map, creds: []const types.Credential, only: ?[]const u8) Allocator.Error![]Unit {
    var units: std.ArrayList(Unit) = .empty;
    errdefer for (units.items) |*unit| unit.arena_state.deinit();

    if (wanted(only, .openai)) {
        const logins = try select(arena, creds, openai.handles);
        try appendLogins(arena, &units, .openai, logins);
    }
    if (wanted(only, .anthropic)) {
        const file_path = try anthropic.credentialsPath(arena, env.get("CLAUDE_CONFIG_DIR"), env.get("HOME"));
        for (try anthropic.selectLogins(arena, creds, file_path)) |login| {
            const label = if (login.credential) |cred|
                rows_mod.aliasOf(cred.label, anthropic.provider_name) orelse rows_mod.shortTail(try rows_mod.credentialKey(arena, cred.id), 8)
            else
                "Claude Code";
            try units.append(arena, newUnit(.anthropic, .{ .claude = login }, label));
        }
    }
    if (wanted(only, .google_agy)) {
        var accounts: std.ArrayList(google_agy.Account) = .empty;
        try accounts.appendSlice(arena, try google_agy.accountsFromCredentials(arena, creds));
        if (try google_agy.readCliAccount(arena, io)) |cli| try accounts.append(arena, cli);
        try appendAgyAccounts(arena, &units, accounts.items);
    }
    if (wanted(only, .opencode_go)) {
        if (opencode_go.selectConsole(creds) != null or (try opencode_go.selectKeys(arena, creds)).len > 0) {
            try units.append(arena, newUnit(.opencode_go, .{ .go = creds }, opencode_go.provider_name));
        }
    }
    return units.toOwnedSlice(arena);
}

fn select(arena: Allocator, creds: []const types.Credential, comptime handles: fn ([]const u8) bool) Allocator.Error![]const types.Credential {
    var out: std.ArrayList(types.Credential) = .empty;
    for (creds) |cred| {
        if (handles(cred.integration_id)) try out.append(arena, cred);
    }
    return out.toOwnedSlice(arena);
}

fn appendLogins(arena: Allocator, units: *std.ArrayList(Unit), provider: Provider, logins: []const types.Credential) Allocator.Error!void {
    for (logins) |login| {
        const key = try rows_mod.credentialKey(arena, login.id);
        const label = rows_mod.aliasOf(login.label, provider.name()) orelse rows_mod.shortTail(key, 8);
        try units.append(arena, newUnit(provider, .{ .login = login }, label));
    }
}

/// Each account's rows carry its own key in their ids, so accounts never
/// collide and adding one renames nothing.
fn appendAgyAccounts(arena: Allocator, units: *std.ArrayList(Unit), accounts: []const google_agy.Account) Allocator.Error!void {
    for (accounts) |account| {
        const label = account.label orelse rows_mod.shortTail(account.key, 8);
        try units.append(arena, newUnit(.google_agy, .{ .agy_account = account }, label));
    }
}

fn runUnit(client: *std.http.Client, unit: *Unit, now_ms: i64) void {
    const arena = unit.arena_state.allocator();
    unit.outcome = dispatch(arena, client, unit.source, now_ms) catch |err| switch (err) {
        error.OutOfMemory => .{ .failure = "out of memory" },
    };
    unit.finished.store(true, .release);
}

fn dispatch(arena: Allocator, client: *std.http.Client, source: Source, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    return switch (source) {
        .login => |cred| openai.fetchLogin(arena, client, cred, now_ms),
        .claude => |login| anthropic.fetchLogin(arena, client, login, now_ms),
        .agy_account => |account| google_agy.fetchAccount(arena, client, account, now_ms),
        .go => |creds| opencode_go.fetch(arena, client, creds, now_ms),
    };
}

const Event = union(enum) { unit: void, deadline: void };

fn sleepDeadline(io: Io, milliseconds: i64) void {
    io.sleep(.fromMilliseconds(milliseconds), .awake) catch {};
}

/// Run every unit concurrently and wait until all finish or `deadline` (ms) passes;
/// units still running then are cancelled and marked `timed_out`. If the `Io`
/// cannot run tasks concurrently, units run one after the other without a
/// deadline.
fn runAll(arena: Allocator, client: *std.http.Client, units: []Unit, now_ms: i64, deadline: i64, comptime run: fn (*std.http.Client, *Unit, i64) void) void {
    if (units.len == 0) return;
    const io = client.io;
    const buffer = arena.alloc(Event, units.len + 1) catch {
        for (units) |*unit| run(client, unit, now_ms);
        return;
    };
    var group: Io.Select(Event) = .init(io, buffer);
    group.concurrent(.deadline, sleepDeadline, .{ io, deadline }) catch {};
    for (units) |*unit| group.async(.unit, run, .{ client, unit, now_ms });

    var pending = units.len;
    while (pending > 0) {
        const event = group.await() catch break;
        switch (event) {
            .unit => pending -= 1,
            .deadline => {
                for (units) |*unit| unit.timed_out = !unit.finished.load(.acquire);
                break;
            },
        }
    }
    group.cancelDiscard();
}

fn collect(arena: Allocator, creds: []const types.Credential, units: []const Unit) Allocator.Error![]const types.ProviderResult {
    var secrets: std.ArrayList([]const u8) = .empty;
    for (creds) |cred| try collectSecrets(arena, &secrets, cred.value, 0);

    var results: std.ArrayList(types.ProviderResult) = .empty;
    for (std.enums.values(Provider)) |provider| {
        if (try providerResult(arena, creds, units, provider, secrets.items)) |result| try results.append(arena, result);
    }
    return results.toOwnedSlice(arena);
}

fn providerResult(
    arena: Allocator,
    creds: []const types.Credential,
    units: []const Unit,
    provider: Provider,
    secrets: []const []const u8,
) Allocator.Error!?types.ProviderResult {
    var unit_count: usize = 0;
    for (units) |unit| unit_count += @intFromBool(unit.provider == provider);
    if (unit_count == 0) return null;

    var rows: std.ArrayList(types.Row) = .empty;
    var failures: std.ArrayList(u8) = .empty;
    var failure_count: usize = 0;
    for (units) |unit| {
        if (unit.provider != provider) continue;
        const outcome: rows_mod.Outcome = if (unit.timed_out)
            .{ .failure = "timed out waiting for the provider" }
        else
            unit.outcome;
        switch (outcome) {
            .skip => {},
            .rows => |found| for (found) |row| try rows.append(arena, try rows_mod.cloneRow(arena, row)),
            .failure => |text| {
                const clean = try http.scrub(arena, text, secrets, 200);
                if (failure_count > 0) try failures.appendSlice(arena, "; ");
                if (unit_count > 1) {
                    const label = try http.scrub(arena, unit.label, secrets, 40);
                    try failures.print(arena, "{s}: ", .{label});
                }
                try failures.appendSlice(arena, clean);
                failure_count += 1;
            },
        }
    }
    if (rows.items.len == 0 and failure_count == 0) return null;

    try finishAccounts(arena, creds, rows.items);
    return .{
        .id = provider.id(),
        .name = provider.name(),
        .ok = failure_count == 0,
        .error_text = if (failure_count == 0) null else try failures.toOwnedSlice(arena),
        .rows = try rows.toOwnedSlice(arena),
    };
}

/// Make account names tell logins apart: repeats get a number, unnamed logins
/// of a multi-login provider get "Login n", and the login OpenCode uses is
/// marked "(active)" when there are several.
fn finishAccounts(arena: Allocator, creds: []const types.Credential, rows: []types.Row) Allocator.Error!void {
    var groups: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        const id = row.credential_id orelse continue;
        if (!containsText(groups.items, id)) try groups.append(arena, id);
    }
    if (groups.items.len < 2) return;

    const names = try arena.alloc(?[]const u8, groups.items.len);
    for (groups.items, names, 0..) |id, *name, index| {
        var base: ?[]const u8 = null;
        for (rows) |row| {
            if (row.credential_id != null and mem.eql(u8, row.credential_id.?, id)) {
                base = row.account;
                break;
            }
        }
        var repeats: usize = 0;
        if (base) |text| {
            for (groups.items[0..index], names[0..index]) |_, earlier| {
                if (earlier != null and sameBase(earlier.?, text)) repeats += 1;
            }
        }
        name.* = if (base) |text|
            (if (repeats == 0) text else try arena.print("{s} {d}", .{ text, repeats + 1 }))
        else
            try arena.print("Login {d}", .{index + 1});
        if (isActive(creds, id)) name.* = try arena.print("{s} (active)", .{name.*.?});
    }
    for (rows) |*row| {
        const id = row.credential_id orelse continue;
        for (groups.items, names) |group_id, name| {
            if (mem.eql(u8, group_id, id)) row.account = name;
        }
    }
}

/// Whether `candidate` is `base` or `base` plus a repeat number / active mark.
fn sameBase(candidate: []const u8, base: []const u8) bool {
    if (!mem.startsWith(u8, candidate, base)) return false;
    const rest = candidate[base.len..];
    if (rest.len == 0) return true;
    var index: usize = 0;
    if (rest[0] == ' ') {
        index = 1;
        while (index < rest.len and std.ascii.isDigit(rest[index])) index += 1;
    }
    return mem.eql(u8, rest[index..], "") or mem.eql(u8, rest[index..], " (active)");
}

fn isActive(creds: []const types.Credential, id: []const u8) bool {
    for (creds) |cred| if (mem.eql(u8, cred.id, id)) return cred.active;
    return false;
}

fn containsText(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (mem.eql(u8, item, needle)) return true;
    return false;
}

/// Every string in a credential value (depth-limited), for scrubbing error text.
fn collectSecrets(arena: Allocator, out: *std.ArrayList([]const u8), value: std.json.Value, depth: u8) Allocator.Error!void {
    if (depth > 4) return;
    switch (value) {
        .string => |text| if (text.len >= 6) try out.append(arena, text),
        .object => |object| for (object.values()) |child| try collectSecrets(arena, out, child, depth + 1),
        .array => |items| for (items.items) |child| try collectSecrets(arena, out, child, depth + 1),
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn credential(arena: Allocator, id: []const u8, integration_id: []const u8, label: []const u8, active: bool, json: []const u8) !types.Credential {
    return .{
        .id = id,
        .integration_id = integration_id,
        .label = label,
        .active = active,
        .value = (try http.parseJson(arena, json)).?,
    };
}

test "no credentials gives an empty snapshot without network" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    // `only` names a provider with no Google AGY lookup, so no process is spawned.
    const snapshot = try fetchAll(arena_state.allocator(), testing.io, &env, &.{}, 1234, "openai");
    try testing.expectEqual(@as(i64, 1234), snapshot.generated_at_ms);
    try testing.expectEqual(@as(usize, 0), snapshot.providers.len);
}

test "logins that cannot be queried become scrubbed provider errors, no network" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        try credential(arena, "con_aaaaaaaa", "openai", "", false, "{\"type\":\"oauth\",\"access\":\"expired-secret-token\",\"expires\":10}"),
        try credential(arena, "con_bbbbbbbb", "openai", "Work", true, "{\"type\":\"key\",\"key\":\"sk-placeholder-key\"}"),
        try credential(arena, "con_cccccccc", "anthropic", "", false, "{\"type\":\"oauth\",\"access\":\"another-token\",\"expires\":10}"),
        try credential(arena, "con_dddddddd", "anthropic", "", false, "{\"type\":\"oauth\",\"access\":\"fake\",\"commonAuthPlaceholder\":true}"),
    };
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const snapshot = try fetchAll(arena, testing.io, &env, &creds, 1_766_000_000_000, "openai");
    try testing.expectEqual(@as(usize, 1), snapshot.providers.len);
    const result = snapshot.providers[0];
    try testing.expectEqualStrings("openai", result.id);
    try testing.expect(!result.ok);
    try testing.expectEqualStrings("aaaaaaaa: " ++ http.login_expired_text, result.error_text.?);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqualStrings("openai.con_bbbbbbbb.status", result.rows[0].id);
    try testing.expectEqualStrings("con_bbbbbbbb", result.rows[0].credential_id.?);

    const anthropic_snapshot = try fetchAll(arena, testing.io, &env, &creds, 1_766_000_000_000, "anthropic");
    try testing.expectEqual(@as(usize, 1), anthropic_snapshot.providers.len);
    try testing.expectEqualStrings(http.login_expired_text, anthropic_snapshot.providers[0].error_text.?);
}

test "error text never contains a credential secret" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{try credential(arena, "c", "openai", "", false, "{\"type\":\"oauth\",\"access\":\"super-secret-access\"}")};
    var secrets: std.ArrayList([]const u8) = .empty;
    for (creds) |cred| try collectSecrets(arena, &secrets, cred.value, 0);
    const clean = try http.scrub(arena, "request with super-secret-access failed", secrets.items, 200);
    try testing.expectEqualStrings("request with [redacted] failed", clean);
}

test "accounts of several logins are numbered, named and marked active" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        try credential(arena, "a", "openai", "", false, "null"),
        try credential(arena, "b", "openai", "", true, "null"),
        try credential(arena, "c", "openai", "", false, "null"),
    };
    var rows = [_]types.Row{
        .{ .id = "openai.a.weekly", .provider_id = "openai", .account = "Plus", .credential_id = "a", .label = "Weekly", .value_text = "" },
        .{ .id = "openai.b.weekly", .provider_id = "openai", .account = "Plus", .credential_id = "b", .label = "Weekly", .value_text = "" },
        .{ .id = "openai.c.status", .provider_id = "openai", .account = null, .credential_id = "c", .label = "Status", .value_text = "" },
    };
    try finishAccounts(arena, &creds, &rows);
    try testing.expectEqualStrings("Plus", rows[0].account.?);
    try testing.expectEqualStrings("Plus 2 (active)", rows[1].account.?);
    try testing.expectEqualStrings("Login 3", rows[2].account.?);
}

fn finishInstantly(_: *std.http.Client, unit: *Unit, _: i64) void {
    unit.outcome = .skip;
    unit.finished.store(true, .release);
}

fn hang(client: *std.http.Client, unit: *Unit, _: i64) void {
    client.io.sleep(.fromSeconds(30), .awake) catch return;
    unit.outcome = .skip;
    unit.finished.store(true, .release);
}

fn testUnit() Unit {
    return newUnit(.openai, .{ .login = .{ .id = "x", .integration_id = "openai" } }, "x");
}

test "runAll waits for quick units" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = testing.io };
    defer client.deinit();
    var units = [_]Unit{ testUnit(), testUnit() };
    defer for (&units) |*unit| unit.arena_state.deinit();
    runAll(arena_state.allocator(), &client, &units, 0, 5_000, finishInstantly);
    for (units) |unit| {
        try testing.expect(!unit.timed_out);
        try testing.expect(unit.outcome == .skip);
    }
}

test "runAll cancels units past the deadline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = testing.io };
    defer client.deinit();
    var units = [_]Unit{ testUnit(), testUnit() };
    defer for (&units) |*unit| unit.arena_state.deinit();
    const started = Io.Clock.awake.now(testing.io);
    runAll(arena_state.allocator(), &client, &units, 0, 100, hang);
    const elapsed = started.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expect(elapsed.toMilliseconds() < 10_000);
    for (units) |unit| try testing.expect(unit.timed_out);
}

test "integration ids come from the providers" {
    var seen = std.StringHashMap(void).init(testing.allocator);
    defer seen.deinit();
    for (integration_ids) |id| try seen.put(id, {});
    try testing.expectEqual(integration_ids.len, seen.count());
    for ([_][]const u8{ "openai", "codex", "chatgpt", "anthropic", "google-agy", "opencode-agy-auth", "google-agy-auth", "google", "opencode", "opencode-go" }) |id| {
        try testing.expect(seen.contains(id));
    }
}

var stalled_url: []const u8 = "";

fn stalledRequest(client: *std.http.Client, unit: *Unit, _: i64) void {
    const arena = unit.arena_state.allocator();
    const reply = http.send(arena, client, .{ .url = stalled_url }) catch {
        unit.outcome = .{ .failure = "cancelled" };
        unit.finished.store(true, .release);
        return;
    };
    unit.outcome = if (reply.ok()) .skip else .{ .failure = "unexpected reply" };
    unit.finished.store(true, .release);
}

test "a real HTTP request that never answers is cancelled at the deadline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A listener that accepts connections in the kernel but never replies.
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{});
    defer server.deinit(testing.io);
    stalled_url = try arena.print("http://127.0.0.1:{d}/usage", .{server.socket.address.getPort()});

    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = testing.io };
    defer client.deinit();
    var units = [_]Unit{ testUnit(), testUnit() };
    defer for (&units) |*unit| unit.arena_state.deinit();
    const started = Io.Clock.awake.now(testing.io);
    runAll(arena, &client, &units, 0, 300, stalledRequest);
    const elapsed = started.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expect(elapsed.toMilliseconds() < 5_000);
    for (units) |unit| try testing.expect(unit.timed_out);
}

test "claude agent credential reads Claude Code's file located by CLAUDE_CONFIG_DIR" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".credentials.json", .data = "{\"claudeAiOauth\":{\"accessToken\":\"file-secret-token\",\"expiresAt\":5,\"subscriptionType\":\"max\"}}" });
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("CLAUDE_CONFIG_DIR", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));

    const creds = [_]types.Credential{try credential(arena, "agent-1", "claude-agent", "", true, "{\"type\":\"external\",\"methodID\":\"claude\"}")};
    const snapshot = try fetchAll(arena, testing.io, &env, &creds, 1_766_000_000_000, "anthropic");
    try testing.expectEqual(@as(usize, 1), snapshot.providers.len);
    try testing.expect(!snapshot.providers[0].ok);
    try testing.expectEqualStrings("login expired — open Claude Code to refresh it", snapshot.providers[0].error_text.?);

    // No OpenCode credential and no file: nothing to report, not an error.
    var empty_env = std.process.Environ.Map.init(testing.allocator);
    defer empty_env.deinit();
    try empty_env.put("CLAUDE_CONFIG_DIR", "/nonexistent-orch-usage-test");
    const none = try fetchAll(arena, testing.io, &empty_env, &.{}, 1_766_000_000_000, "anthropic");
    try testing.expectEqual(@as(usize, 0), none.providers.len);
}
