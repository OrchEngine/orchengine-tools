//! Row construction and display formatting shared by the provider modules:
//! percent and reset text, timestamp parsing, row-id keys and the per-login
//! `Outcome` every provider returns.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

/// What checking one login (or one provider-level source) produced.
pub const Outcome = union(enum) {
    /// Display-ready rows. Allocated in the unit's arena.
    rows: []const types.Row,
    /// Nothing to show and nothing wrong (not set up, not subscribed).
    skip,
    /// Scrubbed, user-facing reason.
    failure: []const u8,
};

// ---------------------------------------------------------------------------
// Percent and time text
// ---------------------------------------------------------------------------

pub fn clampPercent(percent: f64) f64 {
    return std.math.clamp(percent, 0, 100);
}

/// "42% left".
pub fn percentLeftText(arena: Allocator, percent_remaining: f64) Allocator.Error![]const u8 {
    const rounded: i64 = @intFromFloat(@round(clampPercent(percent_remaining)));
    return std.fmt.allocPrint(arena, "{d}% left", .{rounded});
}

/// "resets in 3h 12m" relative to `now_ms`; "" without a reset time.
pub fn resetsInText(arena: Allocator, resets_at_ms: ?i64, now_ms: i64) Allocator.Error![]const u8 {
    const at = resets_at_ms orelse return "";
    const remaining_ms = at - now_ms;
    if (remaining_ms <= 0) return "resets now";
    const total_minutes = @divTrunc(remaining_ms + std.time.ms_per_min - 1, std.time.ms_per_min);
    const days = @divTrunc(total_minutes, 24 * 60);
    const hours = @divTrunc(@mod(total_minutes, 24 * 60), 60);
    const minutes = @mod(total_minutes, 60);
    if (days > 0) return std.fmt.allocPrint(arena, "resets in {d}d {d}h", .{ days, hours });
    if (hours > 0) return std.fmt.allocPrint(arena, "resets in {d}h {d}m", .{ hours, minutes });
    return std.fmt.allocPrint(arena, "resets in {d}m", .{minutes});
}

fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn digits(text: []const u8, start: usize, len: usize) ?i64 {
    if (start + len > text.len) return null;
    return std.fmt.parseInt(i64, text[start..][0..len], 10) catch null;
}

/// Parse an RFC 3339 timestamp (`2026-12-18T20:00:00.123Z`, `...+02:00`) to
/// epoch milliseconds. Null for anything else, including impossible dates.
pub fn parseIsoMs(text: []const u8) ?i64 {
    if (text.len < 20) return null;
    const year = digits(text, 0, 4) orelse return null;
    if (text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != 't' and text[10] != ' ')) return null;
    const month = digits(text, 5, 2) orelse return null;
    const day = digits(text, 8, 2) orelse return null;
    const hour = digits(text, 11, 2) orelse return null;
    if (text[13] != ':') return null;
    const minute = digits(text, 14, 2) orelse return null;
    if (text[16] != ':') return null;
    const second = digits(text, 17, 2) orelse return null;
    if (month < 1 or month > 12 or day < 1 or hour > 23 or minute > 59 or second > 60) return null;
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const month_days = [_]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > month_days[@intCast(month - 1)]) return null;

    var index: usize = 19;
    var millis: i64 = 0;
    if (text[index] == '.') {
        index += 1;
        var scale: i64 = 100;
        const fraction_start = index;
        while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {
            if (scale > 0) millis += @as(i64, text[index] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
        if (index == fraction_start) return null;
    }
    if (index >= text.len) return null;
    var offset_minutes: i64 = 0;
    switch (text[index]) {
        'Z', 'z' => if (index + 1 != text.len) return null,
        '+', '-' => {
            if (index + 6 != text.len or text[index + 3] != ':') return null;
            const offset_hour = digits(text, index + 1, 2) orelse return null;
            const offset_minute = digits(text, index + 4, 2) orelse return null;
            if (offset_hour > 23 or offset_minute > 59) return null;
            offset_minutes = offset_hour * 60 + offset_minute;
            if (text[index] == '-') offset_minutes = -offset_minutes;
        },
        else => return null,
    }
    const days = daysFromCivil(year, month, day);
    const seconds = days * 86400 + hour * 3600 + minute * 60 + second - offset_minutes * 60;
    return seconds * 1000 + millis;
}

// ---------------------------------------------------------------------------
// Keys and labels
// ---------------------------------------------------------------------------

/// Lower-case text with `_` for runs of anything else: "Claude/GPT" -> "claude_gpt".
pub fn keySlug(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_separator = false;
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            if (pending_separator and out.items.len > 0) try out.append(arena, '_');
            pending_separator = false;
            try out.append(arena, std.ascii.toLower(byte));
        } else {
            pending_separator = true;
        }
    }
    return out.toOwnedSlice(arena);
}

fn sanitizeId(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, id.len);
    for (id, out) |byte, *slot| {
        slot.* = if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_') byte else '_';
    }
    return out;
}

const short_key_len = 8;

/// A short, stable, row-id-safe key per credential id: the last
/// `short_key_len` characters of the sanitized id (the random tail of OpenCode's
/// ids), or the whole sanitized id for every credential involved in a clash.
pub fn credentialKeys(arena: Allocator, ids: []const []const u8) Allocator.Error![]const []const u8 {
    const keys = try arena.alloc([]const u8, ids.len);
    for (ids, keys) |id, *key| {
        const clean = try sanitizeId(arena, id);
        key.* = if (clean.len > short_key_len) clean[clean.len - short_key_len ..] else clean;
    }
    for (keys, 0..) |key, i| {
        for (keys[0..i]) |other| {
            if (!std.mem.eql(u8, key, other)) continue;
            for (ids, keys) |id, *replace| replace.* = try sanitizeId(arena, id);
            return keys;
        }
    }
    return keys;
}

/// A credential label that names the account, or null for the generic labels
/// OpenCode assigns when the user never named the login.
pub fn aliasOf(label: []const u8, provider_name: []const u8) ?[]const u8 {
    const alias = std.mem.trim(u8, label, " \t\r\n");
    if (alias.len == 0) return null;
    const generic = [_][]const u8{ "default", "oauth", "api key", "openai", "anthropic", "claude" };
    for (generic) |name| if (std.ascii.eqlIgnoreCase(alias, name)) return null;
    if (std.ascii.eqlIgnoreCase(alias, provider_name)) return null;
    return alias;
}

// ---------------------------------------------------------------------------
// Row builders
// ---------------------------------------------------------------------------

pub const RowContext = struct {
    /// Row-id prefix: `<provider_id>` or `<provider_id>.<credential key>`.
    id_prefix: []const u8,
    provider_id: []const u8,
    account: ?[]const u8 = null,
    credential_id: ?[]const u8 = null,
    now_ms: i64,
};

pub const PercentSpec = struct {
    key: []const u8,
    label: []const u8,
    window: ?types.Window,
    /// Percent left; clamped to 0..100.
    percent_remaining: f64,
    resets_at_ms: ?i64 = null,
};

pub fn rowId(arena: Allocator, context: RowContext, key: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ context.id_prefix, key });
}

pub fn percentRow(arena: Allocator, context: RowContext, spec: PercentSpec) Allocator.Error!types.Row {
    const percent = clampPercent(spec.percent_remaining);
    return .{
        .id = try rowId(arena, context, spec.key),
        .provider_id = context.provider_id,
        .account = context.account,
        .credential_id = context.credential_id,
        .label = spec.label,
        .window = spec.window,
        .percent_remaining = percent,
        .resets_at_ms = spec.resets_at_ms,
        .value_text = try percentLeftText(arena, percent),
        .detail_text = try resetsInText(arena, spec.resets_at_ms, context.now_ms),
    };
}

/// A row without a percent: a balance or a status line.
pub fn textRow(
    arena: Allocator,
    context: RowContext,
    key: []const u8,
    label: []const u8,
    window: ?types.Window,
    value_text: []const u8,
) Allocator.Error!types.Row {
    return .{
        .id = try rowId(arena, context, key),
        .provider_id = context.provider_id,
        .account = context.account,
        .credential_id = context.credential_id,
        .label = label,
        .window = window,
        .value_text = value_text,
    };
}

/// A deep copy of `row` in `arena`.
pub fn cloneRow(arena: Allocator, row: types.Row) Allocator.Error!types.Row {
    var copy = row;
    copy.id = try arena.dupe(u8, row.id);
    copy.provider_id = try arena.dupe(u8, row.provider_id);
    if (row.account) |account| copy.account = try arena.dupe(u8, account);
    if (row.credential_id) |id| copy.credential_id = try arena.dupe(u8, id);
    copy.label = try arena.dupe(u8, row.label);
    copy.value_text = try arena.dupe(u8, row.value_text);
    copy.detail_text = try arena.dupe(u8, row.detail_text);
    return copy;
}

/// Make every row id unique by suffixing `_2`, `_3`, ... on repeats.
pub fn uniqueIds(arena: Allocator, rows: []types.Row) Allocator.Error!void {
    for (rows, 0..) |*row, i| {
        var attempt: usize = 1;
        var candidate = row.id;
        while (idTaken(rows[0..i], candidate)) {
            attempt += 1;
            candidate = try std.fmt.allocPrint(arena, "{s}_{d}", .{ row.id, attempt });
        }
        row.id = candidate;
    }
}

fn idTaken(rows: []const types.Row, id: []const u8) bool {
    for (rows) |row| if (std.mem.eql(u8, row.id, id)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseIsoMs handles offsets, fractions and bad input" {
    try testing.expectEqual(@as(?i64, 0), parseIsoMs("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_000), parseIsoMs("2025-12-18T20:00:00Z"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_123), parseIsoMs("2025-12-18T20:00:00.123456+00:00"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_000), parseIsoMs("2025-12-18T22:00:00+02:00"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_000), parseIsoMs("2025-12-18T15:30:00-04:30"));
    try testing.expectEqual(@as(?i64, 951_782_400_000), parseIsoMs("2000-02-29T00:00:00Z"));
    try testing.expect(parseIsoMs("2001-02-29T00:00:00Z") == null);
    try testing.expect(parseIsoMs("2025-13-01T00:00:00Z") == null);
    try testing.expect(parseIsoMs("2025-12-18T20:00:00") == null);
    try testing.expect(parseIsoMs("tomorrow") == null);
}

test "resets and percent text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const now: i64 = 1_000_000_000;
    try testing.expectEqualStrings("", try resetsInText(arena, null, now));
    try testing.expectEqualStrings("resets now", try resetsInText(arena, now - 5, now));
    try testing.expectEqualStrings("resets in 1m", try resetsInText(arena, now + 1, now));
    try testing.expectEqualStrings("resets in 42m", try resetsInText(arena, now + 42 * 60_000, now));
    try testing.expectEqualStrings("resets in 3h 12m", try resetsInText(arena, now + (3 * 60 + 12) * 60_000, now));
    try testing.expectEqualStrings("resets in 2d 5h", try resetsInText(arena, now + (53 * 60) * 60_000, now));
    try testing.expectEqualStrings("42% left", try percentLeftText(arena, 41.6));
    try testing.expectEqualStrings("0% left", try percentLeftText(arena, -4));
}

test "credential keys are short, safe and unique" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const keys = try credentialKeys(arena, &.{ "con_01HABCDEFGH", "con_01HXYZ12/34" });
    try testing.expectEqualStrings("01HABCDEFGH"[3..], keys[0]);
    try testing.expectEqualStrings("XYZ12_34", keys[1]);

    const clash = try credentialKeys(arena, &.{ "a-12345678", "b-12345678" });
    try testing.expectEqualStrings("a-12345678", clash[0]);
    try testing.expectEqualStrings("b-12345678", clash[1]);
    try testing.expectEqualStrings("claude_gpt", try keySlug(arena, "Claude/GPT"));
}

test "aliasOf drops generic labels" {
    try testing.expect(aliasOf("default", "OpenAI") == null);
    try testing.expect(aliasOf(" OpenAI ", "OpenAI") == null);
    try testing.expectEqualStrings("Work", aliasOf(" Work ", "OpenAI").?);
}

test "uniqueIds suffixes repeats" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var rows = [_]types.Row{
        .{ .id = "a.x", .provider_id = "a", .label = "x", .value_text = "" },
        .{ .id = "a.x", .provider_id = "a", .label = "x", .value_text = "" },
        .{ .id = "a.x", .provider_id = "a", .label = "x", .value_text = "" },
    };
    try uniqueIds(arena, &rows);
    try testing.expectEqualStrings("a.x", rows[0].id);
    try testing.expectEqualStrings("a.x_2", rows[1].id);
    try testing.expectEqualStrings("a.x_3", rows[2].id);
}
