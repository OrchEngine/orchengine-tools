//! Turns sampled readings into consumption intervals, grouped into pools.
//!
//! A series is one row of one login (`row_id` + `credential_id`). Consecutive readings of a
//! series inside one reset epoch pair into intervals of percent consumed; a reading without a
//! reset time never pairs. A pool is every series of one provider, model family and login.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const calibrate = @import("allowance_calibrate.zig");

const Interval = calibrate.Interval;

/// Reset times of one epoch jitter between fetches (providers compute them from a countdown);
/// readings whose resets differ by less than this are the same epoch.
pub const epoch_tolerance_ms: i64 = 120_000;

/// Row-id segments that name a window itself rather than a pool inside the provider.
const window_words = [_][]const u8{
    "five_hour", "hour",   "hourly",  "day",  "daily",   "week",
    "weekly",    "month",  "monthly", "year", "yearly",  "rolling",
    "session",   "rpm",
};

pub const PoolKey = struct {
    provider_id: []const u8,
    family: []const u8,
    credential_id: ?[]const u8,
};

pub const WindowIntervals = calibrate.WindowIntervals;

pub const Pool = struct {
    key: PoolKey,
    windows: []const WindowIntervals,
};

const SeriesEntry = struct {
    key: PoolKey,
    window: types.Window,
    intervals: []const Interval,
};

/// The pool discriminator of a quota row: `google-agy.gemini.weekly` is "gemini",
/// `anthropic.weekly_fable` is "weekly_fable", `opencode-go.five_hour` is "" (the segment
/// names the window, not a pool).
pub fn familyOfRow(provider_id: []const u8, row_id: []const u8, window: types.Window) []const u8 {
    var rest = row_id;
    if (rest.len > provider_id.len and std.mem.startsWith(u8, rest, provider_id) and rest[provider_id.len] == '.') {
        rest = rest[provider_id.len + 1 ..];
    }
    if (std.mem.lastIndexOfScalar(u8, rest, '.')) |dot| return rest[0..dot];
    if (rest.len == 0 or std.mem.eql(u8, rest, @tagName(window))) return "";
    for (window_words) |word| {
        if (std.mem.eql(u8, rest, word)) return "";
    }
    return rest;
}

fn sameEpoch(a: ?i64, b: ?i64) bool {
    const left = a orelse return false;
    const right = b orelse return false;
    return @abs(left - right) <= epoch_tolerance_ms;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn optionalOrder(a: ?[]const u8, b: ?[]const u8) std.math.Order {
    if (a == null or b == null) return std.math.order(@intFromBool(a != null), @intFromBool(b != null));
    return std.mem.order(u8, a.?, b.?);
}

fn seriesOrder(_: void, a: types.Reading, b: types.Reading) bool {
    const by_provider = std.mem.order(u8, a.provider_id, b.provider_id);
    if (by_provider != .eq) return by_provider == .lt;
    const by_row = std.mem.order(u8, a.row_id, b.row_id);
    if (by_row != .eq) return by_row == .lt;
    const by_login = optionalOrder(a.credential_id, b.credential_id);
    if (by_login != .eq) return by_login == .lt;
    return a.t_ms < b.t_ms;
}

fn sameSeries(a: types.Reading, b: types.Reading) bool {
    return std.mem.eql(u8, a.provider_id, b.provider_id) and
        std.mem.eql(u8, a.row_id, b.row_id) and
        optionalEql(a.credential_id, b.credential_id);
}

fn usable(reading: types.Reading, only: ?[]const u8) bool {
    const window = reading.window orelse return false;
    if (calibrate.windowRank(window) == null) return false;
    if (!std.math.isFinite(reading.percent_remaining)) return false;
    if (only) |provider| return std.mem.eql(u8, provider, reading.provider_id);
    return true;
}

/// One series' readings (oldest first) reduced to the points that can bound an interval:
/// a later reading at the same instant replaces the earlier one, and a reading repeating the
/// previous percent in the same epoch is dropped, so a duplicate appended later by another
/// process cannot shrink the interval that follows.
fn reduce(arena: Allocator, run: []const types.Reading) ![]types.Reading {
    var kept: std.ArrayList(types.Reading) = .empty;
    for (run) |reading| {
        if (kept.items.len > 0) {
            const last = &kept.items[kept.items.len - 1];
            if (last.t_ms == reading.t_ms) {
                last.* = reading;
                continue;
            }
            if (last.percent_remaining == reading.percent_remaining and
                sameEpoch(last.resets_at_ms, reading.resets_at_ms)) continue;
        }
        try kept.append(arena, reading);
    }
    return kept.items;
}

/// The burn between two consecutive kept readings of one series, when it is attributable.
fn intervalBetween(prev: types.Reading, cur: types.Reading) ?Interval {
    if (sameEpoch(prev.resets_at_ms, cur.resets_at_ms)) {
        const delta = prev.percent_remaining - cur.percent_remaining;
        if (delta <= 0) return null;
        return .{ .from_ms = prev.t_ms, .to_ms = cur.t_ms, .delta = delta };
    }
    return epochStart(prev, cur);
}

/// A new epoch's first reading already shows burn since the reset (the window restarted at
/// 100%): count it from the previous epoch's reset instant, so that burn is not lost.
fn epochStart(prev: types.Reading, cur: types.Reading) ?Interval {
    const reset_ms = prev.resets_at_ms orelse return null;
    if (cur.resets_at_ms == null) return null;
    if (reset_ms <= prev.t_ms or reset_ms >= cur.t_ms) return null;
    if (cur.percent_remaining >= 100) return null;
    return .{ .from_ms = reset_ms, .to_ms = cur.t_ms, .delta = 100 - cur.percent_remaining };
}

fn pairIntervals(arena: Allocator, kept: []const types.Reading) ![]Interval {
    var list: std.ArrayList(Interval) = .empty;
    for (1..kept.len) |index| {
        if (intervalBetween(kept[index - 1], kept[index])) |interval| try list.append(arena, interval);
    }
    return list.items;
}

fn entryFor(arena: Allocator, run: []const types.Reading) !?SeriesEntry {
    const last = run[run.len - 1];
    const window = last.window orelse return null;
    const kept = try reduce(arena, run);
    return .{
        .key = .{
            .provider_id = last.provider_id,
            .family = familyOfRow(last.provider_id, last.row_id, window),
            .credential_id = last.credential_id,
        },
        .window = window,
        .intervals = try pairIntervals(arena, kept),
    };
}

fn keyOrder(a: PoolKey, b: PoolKey) std.math.Order {
    const by_provider = std.mem.order(u8, a.provider_id, b.provider_id);
    if (by_provider != .eq) return by_provider;
    const by_family = std.mem.order(u8, a.family, b.family);
    if (by_family != .eq) return by_family;
    return optionalOrder(a.credential_id, b.credential_id);
}

fn entryLess(_: void, a: SeriesEntry, b: SeriesEntry) bool {
    const by_key = keyOrder(a.key, b.key);
    if (by_key != .eq) return by_key == .lt;
    return calibrate.windowRank(a.window).? < calibrate.windowRank(b.window).?;
}

/// Every series of the readings (filtered to `only` provider), as one entry per series.
fn seriesEntries(arena: Allocator, readings: []const types.Reading, only: ?[]const u8) ![]SeriesEntry {
    var sorted: std.ArrayList(types.Reading) = .empty;
    for (readings) |reading| {
        if (usable(reading, only)) try sorted.append(arena, reading);
    }
    std.mem.sort(types.Reading, sorted.items, {}, seriesOrder);
    var entries: std.ArrayList(SeriesEntry) = .empty;
    var start: usize = 0;
    while (start < sorted.items.len) {
        var end = start + 1;
        while (end < sorted.items.len and sameSeries(sorted.items[start], sorted.items[end])) end += 1;
        if (try entryFor(arena, sorted.items[start..end])) |entry| try entries.append(arena, entry);
        start = end;
    }
    std.mem.sort(SeriesEntry, entries.items, {}, entryLess);
    return entries.items;
}

/// Pools in key order. When one pool has several series on the same window the one with the
/// most intervals wins, so a window is never counted twice.
pub fn buildPools(arena: Allocator, readings: []const types.Reading, only: ?[]const u8) ![]Pool {
    const entries = try seriesEntries(arena, readings, only);
    var pools: std.ArrayList(Pool) = .empty;
    var start: usize = 0;
    while (start < entries.len) {
        var end = start + 1;
        while (end < entries.len and keyOrder(entries[start].key, entries[end].key) == .eq) end += 1;
        try pools.append(arena, .{
            .key = entries[start].key,
            .windows = try windowsOf(arena, entries[start..end]),
        });
        start = end;
    }
    return pools.items;
}

fn windowsOf(arena: Allocator, group: []const SeriesEntry) ![]WindowIntervals {
    var windows: std.ArrayList(WindowIntervals) = .empty;
    for (group) |entry| {
        const item: WindowIntervals = .{ .window = entry.window, .intervals = entry.intervals };
        const last = if (windows.items.len > 0) &windows.items[windows.items.len - 1] else null;
        if (last == null or last.?.window != entry.window) {
            try windows.append(arena, item);
        } else if (entry.intervals.len > last.?.intervals.len) {
            last.?.* = item;
        }
    }
    return windows.items;
}

/// How many distinct logins (a missing credential id counts as one) a provider has readings for.
pub fn accountCount(readings: []const types.Reading, provider_id: []const u8) usize {
    var count: usize = 0;
    for (readings, 0..) |reading, index| {
        if (!std.mem.eql(u8, reading.provider_id, provider_id)) continue;
        if (!firstOfLogin(readings[0..index], reading)) continue;
        count += 1;
    }
    return count;
}

fn firstOfLogin(earlier: []const types.Reading, reading: types.Reading) bool {
    for (earlier) |other| {
        if (!std.mem.eql(u8, other.provider_id, reading.provider_id)) continue;
        if (optionalEql(other.credential_id, reading.credential_id)) return false;
    }
    return true;
}

test "familyOfRow separates pools from window names" {
    try std.testing.expectEqualStrings("gemini", familyOfRow("google-agy", "google-agy.gemini.weekly", .weekly));
    try std.testing.expectEqualStrings("weekly_fable", familyOfRow("anthropic", "anthropic.weekly_fable", .weekly));
    try std.testing.expectEqualStrings("", familyOfRow("opencode-go", "opencode-go.five_hour", .five_hour));
    try std.testing.expectEqualStrings("", familyOfRow("openai", "openai.weekly", .weekly));
    try std.testing.expectEqualStrings("allowance", familyOfRow("copilot", "copilot.allowance", .monthly));
}

test "accountCount counts distinct logins per provider" {
    const rows = [_]types.Reading{
        .{ .t_ms = 1, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "a", .percent_remaining = 1 },
        .{ .t_ms = 2, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "a", .percent_remaining = 1 },
        .{ .t_ms = 3, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "b", .percent_remaining = 1 },
        .{ .t_ms = 4, .row_id = "anthropic.weekly", .provider_id = "anthropic", .percent_remaining = 1 },
    };
    try std.testing.expectEqual(@as(usize, 2), accountCount(&rows, "openai"));
    try std.testing.expectEqual(@as(usize, 1), accountCount(&rows, "anthropic"));
    try std.testing.expectEqual(@as(usize, 0), accountCount(&rows, "nobody"));
}
