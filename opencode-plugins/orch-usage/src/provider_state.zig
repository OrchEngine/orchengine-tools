//! Per-source rate-limit cooldown and last-good rows, kept in the history
//! database (`provider_state`). The binary is stateless otherwise, so this is
//! what stops a 5-minute poller from hammering a provider that said 429.
//!
//! A source is one fetch unit, named by a key that holds no secret:
//! `<provider_id>.<sanitized credential id | account key>`.
//!
//! - Every success stores the unit's rows as JSON and clears the cooldown.
//! - A 429 (or 503 with `Retry-After`) sets `retry_after_ms`: the server's
//!   delay when it gave one, else 5, 10, 20, 40, then 60 minutes (cap) for
//!   each consecutive rate limit. `strikes` counts them.
//! - While `retry_after_ms` is in the future the unit makes no request and
//!   shows the stored rows, marked `stale`.
//!
//! All functions open and close the database inside one call and never keep it
//! (`sqlite.zig`). Callers treat any error as "no cooldown".
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const history = @import("history.zig");
const rows_mod = @import("rows.zig");
const types = @import("types.zig");

pub const min_backoff_ms: i64 = 5 * std.time.ms_per_min;
pub const max_backoff_ms: i64 = 60 * std.time.ms_per_min;
/// A server `Retry-After` is trusted within these bounds.
const min_server_delay_ms: i64 = std.time.ms_per_s;
const max_server_delay_ms: i64 = 24 * std.time.ms_per_hour;

pub const Error = history.Error;

/// What is stored for one source.
pub const State = struct {
    /// Do not call the provider before this time; null when not rate limited.
    retry_after_ms: ?i64 = null,
    /// Consecutive rate limits since the last success.
    strikes: u32 = 0,
    last_ok_ms: ?i64 = null,
    /// `[]types.Row` of the last success, as JSON.
    last_rows_json: ?[]const u8 = null,

    /// Whether the cooldown is still running at `now_ms`.
    pub fn cooling(state: State, now_ms: i64) bool {
        return if (state.retry_after_ms) |until| until > now_ms else false;
    }
};

pub const Update = struct {
    key: []const u8,
    state: State,
};

/// How long to wait after the `strikes`-th consecutive rate limit
/// without a server hint: 5, 10, 20, 40, 60, 60, ... minutes.
pub fn backoffMs(strikes: u32) i64 {
    if (strikes <= 1) return min_backoff_ms;
    const shift: u6 = @intCast(@min(strikes - 1, 20));
    return @min(min_backoff_ms << shift, max_backoff_ms);
}

/// The state after a rate limit at `now_ms`: one more strike, a new
/// `retry_after_ms`, and the last good rows kept.
pub fn rateLimited(previous: State, server_delay_ms: ?i64, now_ms: i64) State {
    const strikes = previous.strikes +| 1;
    const wait = if (server_delay_ms) |delay|
        std.math.clamp(delay, min_server_delay_ms, max_server_delay_ms)
    else
        backoffMs(strikes);
    var next = previous;
    next.strikes = strikes;
    next.retry_after_ms = now_ms + wait;
    return next;
}

/// The state after a good answer: no cooldown, `rows_json` kept for later.
pub fn succeeded(rows_json: []const u8, now_ms: i64) State {
    return .{ .last_ok_ms = now_ms, .last_rows_json = rows_json };
}

pub fn rowsToJson(arena: Allocator, rows: []const types.Row) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, rows, .{});
}

/// Rows from `rowsToJson`; null when the stored text does not parse (an older
/// or damaged cache is no cache). Every row comes back `stale`.
pub fn rowsFromJson(arena: Allocator, json: []const u8) Allocator.Error!?[]types.Row {
    const rows = std.json.parseFromSliceLeaky([]types.Row, arena, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    for (rows) |*row| row.stale = true;
    return rows;
}

/// What a rate-limited source shows at `now_ms`: its last good rows with
/// `detail_text` "cached 12m ago · rate limited, retry in 8m", or, with no
/// cache, a failure "Claude is rate limiting quota checks, retry in 8m".
pub fn cooldownOutcome(arena: Allocator, name: []const u8, state: State, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    const retry = try rows_mod.durationText(arena, (state.retry_after_ms orelse now_ms) - now_ms);
    if (state.last_rows_json) |json| {
        if (try rowsFromJson(arena, json)) |cached| {
            const age = try rows_mod.durationText(arena, now_ms - (state.last_ok_ms orelse now_ms));
            const detail = try arena.print("cached {s} ago · rate limited, retry in {s}", .{ age, retry });
            for (cached) |*row| row.detail_text = detail;
            return .{ .rows = cached };
        }
    }
    return .{ .failure = try arena.print("{s} is rate limiting quota checks, retry in {s}", .{ name, retry }) };
}

/// What a source shows when its last success is younger than the minimum
/// fetch spacing: those rows, `stale`, with "cached 3m ago" and no request.
/// Null when it has no usable cache (then the caller fetches).
pub fn spacingOutcome(arena: Allocator, state: State, spacing_ms: i64, now_ms: i64) Allocator.Error!?rows_mod.Outcome {
    const last_ok = state.last_ok_ms orelse return null;
    const age = now_ms - last_ok;
    if (age < 0 or age >= spacing_ms) return null;
    const json = state.last_rows_json orelse return null;
    const cached = try rowsFromJson(arena, json) orelse return null;
    const detail = try arena.print("cached {s} ago", .{try rows_mod.durationText(arena, age)});
    for (cached) |*row| row.detail_text = detail;
    return .{ .rows = cached };
}

// --- database --------------------------------------------------------------

/// The state of each key, in order; a key with no stored state, and every key
/// when the file does not exist yet, gets the default. Never creates the file.
pub fn load(arena: Allocator, io: Io, db_path: []const u8, keys: []const []const u8) Error![]State {
    const states = try arena.alloc(State, keys.len);
    @memset(states, .{});
    Io.Dir.cwd().access(io, db_path, .{}) catch return states;

    var db = try history.openForWrite(arena, io, db_path);
    defer db.deinit();
    var stmt = try db.prepare(
        "SELECT retry_after_ms, strikes, last_ok_ms, last_rows_json FROM provider_state WHERE source_key = ?1",
    );
    defer stmt.deinit();
    for (keys, states) |key, *state| {
        try stmt.bindText(1, key);
        if (try stmt.step()) {
            state.* = .{
                .retry_after_ms = stmt.columnOptionalInt(0),
                .strikes = std.math.cast(u32, stmt.columnInt(1)) orelse 0,
                .last_ok_ms = stmt.columnOptionalInt(2),
                .last_rows_json = if (stmt.columnText(3)) |json| try arena.dupe(u8, json) else null,
            };
        }
        try stmt.reset();
    }
    return states;
}

/// Store each update in one write transaction (replacing the key's state).
/// Creates the file and its directory on first use.
pub fn save(arena: Allocator, io: Io, db_path: []const u8, updates: []const Update) Error!void {
    if (updates.len == 0) return;
    var db = try history.openForWrite(arena, io, db_path);
    defer db.deinit();
    try db.beginImmediate();
    errdefer db.rollback();
    var stmt = try db.prepare(
        "INSERT OR REPLACE INTO provider_state(source_key, retry_after_ms, strikes, last_ok_ms, last_rows_json)" ++
            " VALUES (?1, ?2, ?3, ?4, ?5)",
    );
    defer stmt.deinit();
    for (updates) |update| {
        try stmt.bindText(1, update.key);
        try stmt.bindOptionalInt(2, update.state.retry_after_ms);
        try stmt.bindInt(3, update.state.strikes);
        try stmt.bindOptionalInt(4, update.state.last_ok_ms);
        try stmt.bindOptionalText(5, update.state.last_rows_json);
        _ = try stmt.step();
        try stmt.reset();
    }
    try db.commit();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "backoff doubles from 5 minutes and caps at 60" {
    const minute = std.time.ms_per_min;
    try testing.expectEqual(5 * minute, backoffMs(1));
    try testing.expectEqual(10 * minute, backoffMs(2));
    try testing.expectEqual(20 * minute, backoffMs(3));
    try testing.expectEqual(40 * minute, backoffMs(4));
    try testing.expectEqual(60 * minute, backoffMs(5));
    try testing.expectEqual(60 * minute, backoffMs(6));
    try testing.expectEqual(60 * minute, backoffMs(4_000_000_000));
}

test "consecutive rate limits escalate and a success resets" {
    const now: i64 = 1_000_000;
    var state: State = .{};
    var waits: [4]i64 = undefined;
    for (&waits) |*wait| {
        state = rateLimited(state, null, now);
        wait.* = state.retry_after_ms.? - now;
    }
    const minute = std.time.ms_per_min;
    try testing.expectEqualSlices(i64, &.{ 5 * minute, 10 * minute, 20 * minute, 40 * minute }, &waits);
    try testing.expectEqual(@as(u32, 4), state.strikes);
    try testing.expect(state.cooling(now + 39 * minute));
    try testing.expect(!state.cooling(now + 40 * minute));

    state = succeeded("[]", now);
    try testing.expectEqual(@as(?i64, null), state.retry_after_ms);
    try testing.expectEqual(@as(u32, 0), state.strikes);
    try testing.expectEqual(5 * minute, rateLimited(state, null, now).retry_after_ms.? - now);
}

test "a server delay beats the backoff but is bounded; the cache survives" {
    const now: i64 = 5_000;
    const previous = succeeded("[]", 1_000);
    const hinted = rateLimited(previous, 90_000, now);
    try testing.expectEqual(now + 90_000, hinted.retry_after_ms.?);
    try testing.expectEqualStrings("[]", hinted.last_rows_json.?);
    try testing.expectEqual(@as(?i64, 1_000), hinted.last_ok_ms);
    try testing.expectEqual(now + max_server_delay_ms, rateLimited(.{}, 30 * std.time.ms_per_day, now).retry_after_ms.?);
}

fn sampleRows() [2]types.Row {
    return .{
        .{ .id = "anthropic.c1.five_hour", .provider_id = "anthropic", .account = "Max", .credential_id = "c1", .plan = "max", .label = "5h", .window = .five_hour, .percent_remaining = 88.5, .resets_at_ms = 99, .value_text = "89% left", .detail_text = "resets in 1h 0m" },
        .{ .id = "anthropic.c1.weekly_fable", .provider_id = "anthropic", .pool = "weekly_fable", .label = "Fable", .window = .weekly, .value_text = "70% left" },
    };
}

test "cooldown serves the cached rows, stale and annotated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = sampleRows();
    const minute = std.time.ms_per_min;
    const stored = rateLimited(succeeded(try rowsToJson(arena, &rows), 0), null, 12 * minute);
    const outcome = try cooldownOutcome(arena, "Claude", stored, 12 * minute + 1000);
    const cached = outcome.rows;
    try testing.expectEqual(@as(usize, 2), cached.len);
    for (cached) |row| try testing.expect(row.stale);
    try testing.expectEqualStrings("cached 13m ago · rate limited, retry in 5m", cached[0].detail_text);
    try testing.expectEqualStrings("anthropic.c1.five_hour", cached[0].id);
    try testing.expectEqualStrings("c1", cached[0].credential_id.?);
    try testing.expectEqual(types.Window.five_hour, cached[0].window.?);
    try testing.expectEqual(@as(f64, 88.5), cached[0].percent_remaining.?);
    try testing.expectEqualStrings("weekly_fable", cached[1].pool);
}

test "cooldown without a usable cache is a failure that says when to retry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const none = rateLimited(.{}, null, 0);
    const outcome = try cooldownOutcome(arena, "Claude", none, 60_000);
    try testing.expectEqualStrings("Claude is rate limiting quota checks, retry in 4m", outcome.failure);

    var damaged = none;
    damaged.last_rows_json = "{not json";
    const again = try cooldownOutcome(arena, "Claude", damaged, 60_000);
    try testing.expect(again == .failure);
}

test "state round trips through the history database" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "state", "history.sqlite" });

    // No file yet: defaults, and nothing is created.
    const keys = [_][]const u8{ "anthropic.c1", "openai.c2" };
    const empty = try load(arena, testing.io, db_path, &keys);
    try testing.expectEqual(@as(?i64, null), empty[0].retry_after_ms);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, db_path, .{}));

    const rows = sampleRows();
    const limited = rateLimited(succeeded(try rowsToJson(arena, &rows), 100), 60_000, 1_000);
    try save(arena, testing.io, db_path, &.{
        .{ .key = "anthropic.c1", .state = limited },
        .{ .key = "openai.c2", .state = succeeded("[]", 200) },
    });

    const loaded = try load(arena, testing.io, db_path, &keys);
    try testing.expectEqual(@as(?i64, 61_000), loaded[0].retry_after_ms);
    try testing.expectEqual(@as(u32, 1), loaded[0].strikes);
    try testing.expectEqual(@as(?i64, 100), loaded[0].last_ok_ms);
    try testing.expectEqualStrings(limited.last_rows_json.?, loaded[0].last_rows_json.?);
    try testing.expectEqual(@as(?i64, null), loaded[1].retry_after_ms);
    try testing.expectEqual(@as(?i64, 200), loaded[1].last_ok_ms);

    // A later success replaces the cooldown.
    try save(arena, testing.io, db_path, &.{.{ .key = "anthropic.c1", .state = succeeded("[]", 300) }});
    const reset = try load(arena, testing.io, db_path, &keys);
    try testing.expectEqual(@as(?i64, null), reset[0].retry_after_ms);
    try testing.expectEqual(@as(u32, 0), reset[0].strikes);
}

test "inside the minimum spacing the last good rows are served, stale, with their age" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = sampleRows();
    const minute = std.time.ms_per_min;
    const state = succeeded(try rowsToJson(arena, &rows), 10 * minute);
    const outcome = (try spacingOutcome(arena, state, 5 * minute, 12 * minute)).?;
    try testing.expectEqual(@as(usize, 2), outcome.rows.len);
    for (outcome.rows) |row| {
        try testing.expect(row.stale);
        try testing.expectEqualStrings("cached 2m ago", row.detail_text);
    }
    // Old enough, never succeeded, clock went backwards, or no usable cache: fetch.
    try testing.expect(try spacingOutcome(arena, state, 5 * minute, 15 * minute) == null);
    try testing.expect(try spacingOutcome(arena, .{}, 5 * minute, 12 * minute) == null);
    try testing.expect(try spacingOutcome(arena, state, 5 * minute, 9 * minute) == null);
    try testing.expect(try spacingOutcome(arena, succeeded("{bad", 10 * minute), 5 * minute, 12 * minute) == null);
}
